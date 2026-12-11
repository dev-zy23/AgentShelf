@preconcurrency import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import QuartzCore
import UniformTypeIdentifiers

/// Offline AVFoundation composition. Inputs are immutable private library
/// originals; an incomplete output is removed on failure or cancellation.
public actor VideoRenderer {
    private let timeout: TimeInterval
    private let readTimeout: TimeInterval
    public init(timeout: TimeInterval = 1_800, readTimeout: TimeInterval = 15) {
        self.timeout = timeout.isFinite ? max(0.05, timeout) : 1_800
        self.readTimeout = readTimeout.isFinite ? max(0.05, min(60, readTimeout)) : 15
    }

    public func export(recipe: VideoRecipe, assets: [String: URL], to destination: URL,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        try Task.checkCancellation()
        try recipe.validate()
        guard destination.isFileURL else { throw VideoRenderError.disk }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw VideoRenderError.outputExists }
        progress(0)
        let plan = try await build(recipe: recipe, assets: assets)
        defer { withExtendedLifetime(plan.resourceLease) {} }
        try Task.checkCancellation()
        let directory = destination.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        catch { throw VideoRenderError.disk }
        let temporary = directory.appendingPathComponent(".agentshelf-video-" + UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let session = AVAssetExportSession(asset: plan.composition, presetName: AVAssetExportPresetHighestQuality),
              session.supportedFileTypes.contains(.mp4) else { throw VideoRenderError.unsupportedExport }
        session.outputURL = temporary; session.outputFileType = .mp4
        session.videoComposition = plan.video; session.audioMix = plan.audio
        session.timeRange = plan.timeRange
        session.shouldOptimizeForNetworkUse = true
        try await run(session, progress: progress)
        try Task.checkCancellation()
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw VideoRenderError.outputExists }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch { throw VideoRenderError.disk }
        progress(1)
        return destination
    }

    /// Builds an in-memory editing preview. CoreAnimationTool is deliberately
    /// absent: AVPlayer only supports video/audio composition and uses the
    /// shared caption layouts in its synchronized content overlay instead.
    public func preparePreview(recipe: VideoRecipe, assets: [String: URL]) async throws -> VideoPreviewComposition {
        try Task.checkCancellation(); try recipe.validate()
        let limit = min(30, timeout)
        return try await withThrowingTaskGroup(of: VideoPreviewComposition.self) { group in
            group.addTask { try await self.makePreview(recipe: recipe, assets: assets) }
            group.addTask {
                try await Task.sleep(for: .seconds(limit))
                throw VideoRenderError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func makePreview(recipe: VideoRecipe, assets: [String: URL]) async throws -> VideoPreviewComposition {
        try Task.checkCancellation()
        let plan = try await build(recipe: recipe, assets: assets, includesText: false)
        try Task.checkCancellation()
        let captions = try VideoCaptionRenderer.layout(recipe: recipe, duration: plan.duration)
        let asset = plan.composition.copy() as! AVComposition
        // AVPlayerItem may retain only the public immutable asset, after its
        // preview value has gone away. The asset must retain backing files too.
        plan.resourceLease?.attach(to: asset)
        return VideoPreviewComposition(asset: asset,
            videoComposition: plan.video.copy() as! AVVideoComposition,
            audioMix: plan.audio.copy() as! AVAudioMix, duration: plan.duration, recipe: recipe, captions: captions,
            resourceLease: plan.resourceLease)
    }

    /// Speech recognition receives the edited timeline, never background music
    /// or ambience. Silent gaps remain in place so cue times stay aligned.
    public func exportSpeechAudio(recipe: VideoRecipe, assets: [String: URL], to destination: URL) async throws -> URL {
        try Task.checkCancellation()
        var speech = recipe
        speech.audioClips.removeAll { $0.role != .narration }
        speech.texts = []; speech.duckMusic = false
        try speech.validate()
        guard destination.isFileURL else { throw VideoRenderError.disk }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw VideoRenderError.outputExists }
        let plan = try await build(recipe: speech, assets: assets)
        defer { withExtendedLifetime(plan.resourceLease) {} }
        let directory = destination.deletingLastPathComponent()
        do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        catch { throw VideoRenderError.disk }
        let temporary = directory.appendingPathComponent(".agentshelf-speech-" + UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await VideoSpeechPCM.write(composition: plan.composition, mix: plan.audio,
            duration: plan.duration, to: temporary, timeout: timeout)
        try Task.checkCancellation()
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw VideoRenderError.outputExists }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch { throw VideoRenderError.disk }
        return destination
    }

    /// Extracts the selected cover from the already composed movie, including
    /// burned titles/captions. PNG keeps it independent of MP4 container tags.
    public func exportCover(videoURL: URL, time: Double, to destination: URL) async throws -> URL {
        guard time.isFinite, time >= 0, videoURL.isFileURL, destination.isFileURL else { throw VideoRenderError.invalidRecipe("封面时间无效。") }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw VideoRenderError.outputExists }
        let media = try await load(videoURL)
        guard media.video != nil else { throw VideoRenderError.missingVideo }
        let generator = AVAssetImageGenerator(asset: media.asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let timestamp = Self.time(min(time, max(0, media.duration - 1.0 / 60)))
        let image: CGImage, limit = readTimeout
        do {
            image = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: GeneratedFrame.self) { group in
                    group.addTask { try Task.checkCancellation(); return GeneratedFrame(image: try await generator.image(at: timestamp).image) }
                    group.addTask {
                        try await Task.sleep(for: .seconds(limit)); generator.cancelAllCGImageGeneration()
                        throw VideoRenderError.timedOut
                    }
                    defer { group.cancelAll() }
                    return try await group.next()!.image
                }
            } onCancel: { generator.cancelAllCGImageGeneration() }
        } catch is CancellationError { throw CancellationError() }
        catch let known as VideoRenderError { throw known }
        catch { try Task.checkCancellation(); throw VideoRenderError.unreadableMedia }
        try Task.checkCancellation()
        let bytes = NSMutableData()
        guard let encoder = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil) else { throw VideoRenderError.disk }
        CGImageDestinationAddImage(encoder, image, nil)
        guard CGImageDestinationFinalize(encoder) else { throw VideoRenderError.disk }
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw VideoRenderError.outputExists }
            try (bytes as Data).write(to: destination, options: .withoutOverwriting)
        } catch let known as VideoRenderError { throw known }
        catch { throw VideoRenderError.disk }
        return destination
    }

    private struct Loaded: @unchecked Sendable {
        let asset: AVURLAsset
        let duration: Double
        let video: AVAssetTrack?
        let audio: AVAssetTrack?
        let videoSize: CGSize?
        let videoTransform: CGAffineTransform?
        let audioRange: CMTimeRange?
    }
    private struct GeneratedFrame: @unchecked Sendable { let image: CGImage }
    private struct Plan {
        let composition: AVMutableComposition
        let video: AVMutableVideoComposition
        let audio: AVMutableAudioMix
        let timeRange: CMTimeRange
        let resourceLease: VideoTemporaryResourceLease?
        var duration: Double { timeRange.duration.seconds }
    }
    private struct AudioPart {
        let track: AVMutableCompositionTrack
        let start: CMTime
        let duration: CMTime
        let volume: Double
        let fadeIn: Double
        let fadeOut: Double
        let music: Bool
    }

    private func load(_ url: URL) async throws -> Loaded {
        try Task.checkCancellation()
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({ $0.isRegularFile == true && $0.isSymbolicLink != true }) == true
        else { throw VideoRenderError.unreadableMedia }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let limit = readTimeout
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Loaded.self) { group in
                group.addTask {
                    try Task.checkCancellation()
                    let duration = try await asset.load(.duration).seconds
                    guard duration.isFinite, duration > 0, duration < 86_400 else { throw VideoRenderError.unreadableMedia }
                    let video = try await asset.loadTracks(withMediaType: .video).first
                    let audio = try await asset.loadTracks(withMediaType: .audio).first
                    var size: CGSize?, transform: CGAffineTransform?, audioRange: CMTimeRange?
                    if let video { (size, transform) = try await video.load(.naturalSize, .preferredTransform) }
                    if let audio { audioRange = try await audio.load(.timeRange) }
                    return Loaded(asset: asset, duration: duration, video: video, audio: audio,
                        videoSize: size, videoTransform: transform, audioRange: audioRange)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(limit))
                    asset.cancelLoading()
                    throw VideoRenderError.timedOut
                }
                defer { group.cancelAll() }
                do { return try await group.next()! }
                catch { try Task.checkCancellation(); throw error }
            }
        } onCancel: { asset.cancelLoading() }
    }

    private func build(recipe: VideoRecipe, assets: [String: URL], includesText: Bool = true) async throws -> Plan {
        let imageIDs = Set(recipe.clips.filter { $0.resolvedSourceKind == .image }.map(\.assetID))
        guard !recipe.clips.contains(where: { imageIDs.contains($0.assetID) && $0.resolvedSourceKind != .image }) else {
            throw VideoRenderError.invalidRecipe("同一素材不能同时作为图片和视频片段使用。")
        }
        let lease: VideoTemporaryResourceLease? = imageIDs.isEmpty ? nil : try VideoTemporaryResourceLease()
        var sources: [String: Loaded] = [:]
        for id in recipe.assetIDs {
            guard let url = assets[id] else { throw VideoRenderError.missingAsset(id) }
            if imageIDs.contains(id), let lease {
                let still = try await VideoStillSource.make(source: url, lease: lease, timeout: readTimeout)
                sources[id] = try await load(still)
            } else { sources[id] = try await load(url) }
        }
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw VideoRenderError.exportFailed }
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: recipe.width, height: recipe.height)
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(recipe.frameRate))
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var audioParts: [AudioPart] = [], voices: [ClosedRange<Double>] = []
        var cursor = CMTime.zero
        for clip in recipe.clips {
            try Task.checkCancellation()
            let source = sources[clip.assetID]!
            guard let track = source.video else { throw VideoRenderError.missingVideo }
            let range: CMTimeRange
            let editedSourceDuration: CMTime
            if clip.resolvedSourceKind == .image {
                guard let end = clip.trimEnd else { throw VideoRenderError.invalidRecipe("图片片段需要设置结束时间。") }
                editedSourceDuration = Self.time(end - clip.trimStart)
                range = CMTimeRange(start: .zero, duration: Self.time(source.duration))
            } else {
                range = try Self.trim(start: clip.trimStart, end: clip.trimEnd, duration: source.duration)
                editedSourceDuration = range.duration
            }
            // Quantize each edited duration once, then accumulate the exact
            // same CMTime for segments and instructions. Accumulating Doubles
            // separately can leave a one-tick gap after fractional speeds;
            // AVFoundation rejects the entire video composition for that gap.
            let scaledDuration = Self.time(editedSourceDuration.seconds / clip.speed)
            guard scaledDuration.isNumeric, scaledDuration > .zero else {
                throw VideoRenderError.invalidRecipe("片段变速后的时长过短，请增加剪切范围或降低倍速。")
            }
            let inserted = CMTimeRange(start: cursor, duration: range.duration)
            do { try videoTrack.insertTimeRange(range, of: track, at: inserted.start) }
            catch { throw VideoRenderError.unreadableMedia }
            videoTrack.scaleTimeRange(inserted, toDuration: scaledDuration)
            guard let size = source.videoSize, let preferred = source.videoTransform else { throw VideoRenderError.missingVideo }
            let geometry = try Self.geometry(size: size, preferred: preferred, clip: clip, output: videoComposition.renderSize)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            layer.setCropRectangle(geometry.crop, at: cursor)
            Self.applyMotion(clip.motion, geometry: geometry, layer: layer, start: cursor,
                duration: scaledDuration, output: videoComposition.renderSize)
            // Fades are measured in the edited clip's timeline seconds, just
            // like its original audio. A fresh layer explicitly resets opacity
            // for every clip, including silent or muted sources.
            let opacity = Self.timedEnvelope(start: cursor, duration: scaledDuration, volume: 1,
                fadeIn: clip.fadeIn, fadeOut: clip.fadeOut, ducking: [], duckFactor: 1)
            layer.setOpacity(Float(opacity.first?.volume ?? 1), at: cursor)
            for pair in zip(opacity, opacity.dropFirst()) {
                layer.setOpacityRamp(fromStartOpacity: Float(pair.0.volume), toEndOpacity: Float(pair.1.volume),
                    timeRange: CMTimeRange(start: pair.0.time, end: pair.1.time))
            }
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: scaledDuration)
            instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)
            if let audio = source.audio, let available = source.audioRange, clip.originalVolume > 0,
               let part = try insertAudio(source: audio, available: available, requested: range, at: cursor, speed: clip.speed,
                    maximumDuration: scaledDuration, composition: composition, volume: clip.originalVolume,
                    fadeIn: clip.fadeIn, fadeOut: clip.fadeOut, music: false) {
                audioParts.append(part)
                if recipe.duckOriginalAudio { voices.append(part.start.seconds...(part.start + part.duration).seconds) }
            }
            cursor = cursor + scaledDuration
            guard cursor.isNumeric, cursor.seconds <= 86_400 else { throw VideoRenderError.invalidRecipe("时间线超过可处理范围。") }
        }
        for clip in recipe.audioClips {
            try Task.checkCancellation()
            let start = Self.time(clip.start)
            guard start < cursor else { throw VideoRenderError.invalidRecipe("音轨的时间线起点必须位于视频结束前。") }
            let source = sources[clip.assetID]!
            guard let track = source.audio, let available = source.audioRange else { throw VideoRenderError.missingAudio }
            let range = try Self.trim(start: clip.trimStart, end: clip.trimEnd, duration: source.duration)
            if let part = try insertAudio(source: track, available: available, requested: range, at: start, speed: 1,
                maximumDuration: cursor - start, composition: composition, volume: clip.volume,
                fadeIn: clip.fadeIn, fadeOut: clip.fadeOut, music: clip.role == .music) {
                audioParts.append(part)
                if clip.role == .narration, clip.volume > 0 { voices.append(part.start.seconds...(part.start + part.duration).seconds) }
            }
        }
        videoComposition.instructions = instructions
        if includesText, !recipe.texts.isEmpty { videoComposition.animationTool = try Self.textTool(recipe: recipe, duration: cursor.seconds) }
        let mix = AVMutableAudioMix()
        mix.inputParameters = audioParts.map { part in
            let parameters = AVMutableAudioMixInputParameters(track: part.track)
            parameters.audioTimePitchAlgorithm = .spectral
            let points = Self.timedEnvelope(start: part.start, duration: part.duration, volume: part.volume,
                fadeIn: part.fadeIn, fadeOut: part.fadeOut,
                ducking: recipe.duckMusic && part.music ? voices : [], duckFactor: recipe.duckedMusicVolume)
            parameters.setVolume(0, at: .zero)
            for pair in zip(points, points.dropFirst()) {
                parameters.setVolumeRamp(fromStartVolume: Float(pair.0.volume), toEndVolume: Float(pair.1.volume),
                    timeRange: CMTimeRange(start: pair.0.time, end: pair.1.time))
            }
            parameters.setVolume(0, at: part.start + part.duration)
            return parameters
        }
        let timeRange = CMTimeRange(start: .zero, duration: cursor)
        // These are already materialized in-memory tracks, so validation does
        // not decode media or perform another file/network read.
        let valid: Bool
        if #available(macOS 15, *) {
            valid = videoComposition.isValid(for: composition.tracks, assetDuration: cursor,
                timeRange: timeRange, validationDelegate: nil)
        } else {
            valid = try await videoComposition.isValid(for: composition, timeRange: timeRange, validationDelegate: nil)
        }
        try Task.checkCancellation()
        guard valid else { throw VideoRenderError.invalidRecipe("视频时间线合成无效，无法准备画面。") }
        return Plan(composition: composition, video: videoComposition, audio: mix, timeRange: timeRange, resourceLease: lease)
    }

    private func insertAudio(source: AVAssetTrack, available: CMTimeRange, requested: CMTimeRange, at start: CMTime, speed: Double,
                             maximumDuration: CMTime, composition: AVMutableComposition, volume: Double,
                             fadeIn: Double, fadeOut: Double, music: Bool) throws -> AudioPart? {
        let intersection = CMTimeRangeGetIntersection(requested, otherRange: available)
        guard intersection.isValid, intersection.duration.seconds > 0 else { return nil }
        let offset = Self.time((intersection.start - requested.start).seconds / speed)
        let duration = CMTimeMinimum(Self.time(intersection.duration.seconds / speed), maximumDuration - offset)
        guard duration > .zero else { return nil }
        let range = CMTimeRange(start: intersection.start, duration: CMTimeMinimum(intersection.duration, Self.time(duration.seconds * speed)))
        guard range.duration.isNumeric, range.duration > .zero else { return nil }
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw VideoRenderError.exportFailed }
        let position = start + offset
        do { try track.insertTimeRange(range, of: source, at: position) }
        catch { throw VideoRenderError.unreadableMedia }
        track.scaleTimeRange(CMTimeRange(start: position, duration: range.duration), toDuration: duration)
        return AudioPart(track: track, start: position, duration: duration, volume: volume,
            fadeIn: fadeIn, fadeOut: fadeOut, music: music)
    }

    static func trim(start: Double, end: Double?, duration: Double) throws -> CMTimeRange {
        let end = end ?? duration
        guard start.isFinite, end.isFinite, duration.isFinite, start >= 0, end > start, end <= duration + 0.02 else {
            throw VideoRenderError.unreadableMedia
        }
        let range = CMTimeRange(start: time(start), duration: time(min(end, duration) - start))
        guard range.start.isNumeric, range.duration.isNumeric, range.duration > .zero else {
            throw VideoRenderError.invalidRecipe("片段剪切后的时长过短，请增加剪切范围。")
        }
        return range
    }

    struct Geometry { let transform: CGAffineTransform; let crop: CGRect }
    static func geometry(size: CGSize, preferred: CGAffineTransform, clip: VideoClip, output: CGSize) throws -> Geometry {
        guard size.width > 0, size.height > 0 else { throw VideoRenderError.unreadableMedia }
        let displayed = CGRect(origin: .zero, size: size).applying(preferred).standardized
        let upright = preferred.concatenating(CGAffineTransform(translationX: -displayed.minX, y: -displayed.minY))
        let c = clip.crop
        let cropped = CGRect(x: c.x * displayed.width, y: c.y * displayed.height, width: c.width * displayed.width, height: c.height * displayed.height)
        let rawCrop = cropped.applying(upright.inverted()).standardized
        let rotation = CGAffineTransform(rotationAngle: CGFloat(clip.rotation) * .pi / 180)
        let rotated = CGRect(origin: .zero, size: cropped.size).applying(rotation).standardized
        let scale = clip.contentMode == .fill ? max(output.width / rotated.width, output.height / rotated.height) : min(output.width / rotated.width, output.height / rotated.height)
        let transform = upright.concatenating(CGAffineTransform(translationX: -cropped.minX, y: -cropped.minY))
            .concatenating(rotation).concatenating(CGAffineTransform(translationX: -rotated.minX, y: -rotated.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: (output.width - rotated.width * scale) / 2, y: (output.height - rotated.height * scale) / 2))
        return Geometry(transform: transform, crop: rawCrop)
    }

    /// Motion operates after the existing orientation/crop/fit/rotation map, in
    /// canvas coordinates. It is identical for a movie frame and a still frame.
    private static func applyMotion(_ motion: VideoClipMotion?, geometry: Geometry,
                                    layer: AVMutableVideoCompositionLayerInstruction,
                                    start: CMTime, duration: CMTime, output: CGSize) {
        guard let motion, duration.value >= 4 else { layer.setTransform(geometry.transform, at: start); return }
        func transform(_ scale: CGFloat, _ x: CGFloat = 0) -> CGAffineTransform {
            geometry.transform.concatenating(CGAffineTransform(translationX: -output.width / 2, y: -output.height / 2))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: output.width / 2 + x, y: output.height / 2))
        }
        let values: [(Double, CGAffineTransform)]
        switch motion {
        case .zoomIn: values = [(0, transform(1)), (1, transform(1.12))]
        case .zoomOut: values = [(0, transform(1.12)), (1, transform(1))]
        case .panLeft: values = [(0, transform(1.12, output.width * 0.06)), (1, transform(1.12, -output.width * 0.06))]
        case .panRight: values = [(0, transform(1.12, -output.width * 0.06)), (1, transform(1.12, output.width * 0.06))]
        case .pop: values = [(0, transform(0.85)), (0.18, transform(1.06)), (0.32, transform(1)), (1, transform(1))]
        }
        var points: [(CMTime, CGAffineTransform)] = []
        for (fraction, value) in values {
            let offset = fraction == 1 ? duration : CMTime(value: Int64((Double(duration.value) * fraction).rounded(.towardZero)), timescale: duration.timescale)
            let timestamp = start + offset
            if points.last?.0 == timestamp { points[points.count - 1] = (timestamp, value) }
            else { points.append((timestamp, value)) }
        }
        layer.setTransform(points[0].1, at: start)
        for pair in zip(points, points.dropFirst()) where pair.1.0 > pair.0.0 {
            layer.setTransformRamp(fromStart: pair.0.1, toEnd: pair.1.1,
                timeRange: CMTimeRange(start: pair.0.0, end: pair.1.0))
        }
    }

    struct TimedEnvelopePoint { let time: CMTime; let volume: Double }

    /// AVFoundation raises an Objective-C exception for overlapping opacity
    /// ramps. Quantize endpoints once and derive durations from those exact
    /// endpoints: separately rounding a Double start and duration can overlap
    /// the next ramp by a tick, even for ordinary decimal fade values.
    static func timedEnvelope(start: CMTime, duration: CMTime, volume: Double, fadeIn: Double, fadeOut: Double,
                              ducking: [ClosedRange<Double>], duckFactor: Double) -> [TimedEnvelopePoint] {
        guard start.isNumeric, duration.isNumeric, duration > .zero else { return [] }
        let end = start + duration
        // A sub-tick fade has no representable interval. Treat it as zero
        // before evaluating gains, so collapsed boundaries cannot dim a clip.
        let points = envelope(start: start.seconds, duration: duration.seconds, volume: volume,
            fadeIn: time(min(fadeIn, duration.seconds)).seconds,
            fadeOut: time(min(fadeOut, duration.seconds)).seconds, ducking: ducking, duckFactor: duckFactor)
        var result: [TimedEnvelopePoint] = []
        for (index, point) in points.enumerated() {
            let timestamp: CMTime
            if index == 0 { timestamp = start }
            else if index == points.count - 1 { timestamp = end }
            else { timestamp = CMTimeMinimum(end, CMTimeMaximum(start, time(point.time))) }
            let quantized = TimedEnvelopePoint(time: timestamp, volume: point.volume)
            if let last = result.last, timestamp == last.time {
                result[result.count - 1] = quantized
            } else if result.last.map({ timestamp > $0.time }) ?? true {
                result.append(quantized)
            }
        }
        return result
    }

    struct EnvelopePoint { let time: Double; let volume: Double }
    static func envelope(start: Double, duration: Double, volume: Double, fadeIn: Double, fadeOut: Double,
                         ducking: [ClosedRange<Double>], duckFactor: Double) -> [EnvelopePoint] {
        let end = start + duration, fadeIn = min(fadeIn, duration), fadeOut = min(fadeOut, duration)
        var times = [start, end, start + fadeIn, end - fadeOut]
        if fadeIn > 0, fadeOut > 0, fadeIn + fadeOut > duration {
            // min(fadeInGain, fadeOutGain) changes slope where the ramps
            // intersect. Without this point two overlong fades become 0→0.
            times.append(start + duration * fadeIn / (fadeIn + fadeOut))
        }
        for range in ducking { times += [range.lowerBound - 0.15, range.lowerBound, range.upperBound, range.upperBound + 0.3] }
        return Array(Set(times.filter { $0 >= start && $0 <= end })).sorted().map { time in
            let fade = min(fadeIn > 0 ? min(1, (time - start) / fadeIn) : 1,
                fadeOut > 0 ? min(1, (end - time) / fadeOut) : 1)
            var duck = 1.0
            for range in ducking {
                let factor: Double
                if range.contains(time) { factor = duckFactor }
                else if time >= range.lowerBound - 0.15, time < range.lowerBound {
                    factor = 1 - (1 - duckFactor) * (time - (range.lowerBound - 0.15)) / 0.15
                } else if time > range.upperBound, time <= range.upperBound + 0.3 {
                    factor = duckFactor + (1 - duckFactor) * (time - range.upperBound) / 0.3
                } else { factor = 1 }
                duck = min(duck, factor)
            }
            return EnvelopePoint(time: time, volume: max(0, min(1, volume * fade * duck)))
        }
    }

    private static func textTool(recipe: VideoRecipe, duration: Double) throws -> AVVideoCompositionCoreAnimationTool {
        let frame = CGRect(x: 0, y: 0, width: recipe.width, height: recipe.height)
        let parent = CALayer(), video = CALayer()
        parent.frame = frame; video.frame = frame; parent.addSublayer(video)
        for caption in try VideoCaptionRenderer.layout(recipe: recipe, duration: duration) {
            parent.addSublayer(caption.makeLayer())
        }
        return AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: video, in: parent)
    }

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60_000) }

    private func run(_ session: AVAssetExportSession, progress: @escaping @Sendable (Double) -> Void) async throws {
        let box = VideoExportSessionBox(session), limit = timeout
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                        if box.didTimeOut { continuation.resume(throwing: VideoRenderError.timedOut); return }
                        do { try box.startExport {
                            if box.didTimeOut { continuation.resume(throwing: VideoRenderError.timedOut) }
                            else if box.session.status == .completed { continuation.resume() }
                            else if box.session.status == .cancelled { continuation.resume(throwing: CancellationError()) }
                            else { continuation.resume(throwing: VideoRenderError.exportFailed) }
                        } } catch { continuation.resume(throwing: error); return }
                        if Task.isCancelled { box.cancel() }
                    }
                }
                group.addTask {
                    let started = ProcessInfo.processInfo.systemUptime
                    while true {
                        try Task.checkCancellation()
                        if ProcessInfo.processInfo.systemUptime - started > limit {
                            box.timeOut(); throw VideoRenderError.timedOut
                        }
                        progress(Double(box.session.progress))
                        try await Task.sleep(for: .milliseconds(100))
                    }
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } onCancel: { box.cancel() }
    }
}

private final class VideoExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession
    private let lock = NSRecursiveLock()
    private var expired = false
    private var cancelled = false
    private var started = false
    init(_ session: AVAssetExportSession) { self.session = session }
    var didTimeOut: Bool { lock.lock(); defer { lock.unlock() }; return expired }
    // AVFoundation cannot start a session already cancelled before its first export.
    // Serialize startup with cancellation; a pre-start cancellation only sets a flag.
    func startExport(completion: @escaping @Sendable () -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        if expired { throw VideoRenderError.timedOut }
        if cancelled { throw CancellationError() }
        guard !started else { throw VideoRenderError.exportFailed }
        started = true
        session.exportAsynchronously(completionHandler: completion)
    }
    func cancel() {
        lock.lock()
        cancelled = true
        let shouldCancel = started
        lock.unlock()
        // cancelExport may invoke the completion handler synchronously.
        if shouldCancel { session.cancelExport() }
    }
    func timeOut() {
        lock.lock()
        expired = true
        let shouldCancel = started
        lock.unlock()
        if shouldCancel { session.cancelExport() }
    }
}
