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
        session.timeRange = CMTimeRange(start: .zero, duration: Self.time(plan.duration))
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
        let duration: Double
    }
    private struct AudioPart {
        let track: AVMutableCompositionTrack
        let start: Double
        let duration: Double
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

    private func build(recipe: VideoRecipe, assets: [String: URL]) async throws -> Plan {
        var sources: [String: Loaded] = [:]
        for id in recipe.assetIDs {
            guard let url = assets[id] else { throw VideoRenderError.missingAsset(id) }
            sources[id] = try await load(url)
        }
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw VideoRenderError.exportFailed }
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = CGSize(width: recipe.width, height: recipe.height)
        videoComposition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(recipe.frameRate))
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var audioParts: [AudioPart] = [], voices: [ClosedRange<Double>] = []
        var cursor = 0.0
        for clip in recipe.clips {
            try Task.checkCancellation()
            let source = sources[clip.assetID]!
            guard let track = source.video else { throw VideoRenderError.missingVideo }
            let range = try Self.trim(start: clip.trimStart, end: clip.trimEnd, duration: source.duration)
            let duration = range.duration.seconds / clip.speed
            let inserted = CMTimeRange(start: Self.time(cursor), duration: range.duration)
            do { try videoTrack.insertTimeRange(range, of: track, at: inserted.start) }
            catch { throw VideoRenderError.unreadableMedia }
            videoTrack.scaleTimeRange(inserted, toDuration: Self.time(duration))
            guard let size = source.videoSize, let preferred = source.videoTransform else { throw VideoRenderError.missingVideo }
            let geometry = try Self.geometry(size: size, preferred: preferred, clip: clip, output: videoComposition.renderSize)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
            layer.setCropRectangle(geometry.crop, at: Self.time(cursor))
            layer.setTransform(geometry.transform, at: Self.time(cursor))
            // Fades are measured in the edited clip's timeline seconds, just
            // like its original audio. A fresh layer explicitly resets opacity
            // for every clip, including silent or muted sources.
            let opacity = Self.envelope(start: cursor, duration: duration, volume: 1,
                fadeIn: clip.fadeIn, fadeOut: clip.fadeOut, ducking: [], duckFactor: 1)
            layer.setOpacity(Float(opacity.first?.volume ?? 1), at: Self.time(cursor))
            for pair in zip(opacity, opacity.dropFirst()) {
                layer.setOpacityRamp(fromStartOpacity: Float(pair.0.volume), toEndOpacity: Float(pair.1.volume),
                    timeRange: CMTimeRange(start: Self.time(pair.0.time), duration: Self.time(pair.1.time - pair.0.time)))
            }
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: Self.time(cursor), duration: Self.time(duration))
            instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)
            if let audio = source.audio, let available = source.audioRange, clip.originalVolume > 0,
               let part = try insertAudio(source: audio, available: available, requested: range, at: cursor, speed: clip.speed,
                    maximumDuration: duration, composition: composition, volume: clip.originalVolume,
                    fadeIn: clip.fadeIn, fadeOut: clip.fadeOut, music: false) {
                audioParts.append(part)
                if recipe.duckOriginalAudio { voices.append(part.start...(part.start + part.duration)) }
            }
            cursor += duration
            guard cursor.isFinite, cursor <= 86_400 else { throw VideoRenderError.invalidRecipe("时间线超过可处理范围。") }
        }
        for clip in recipe.audioClips {
            try Task.checkCancellation()
            guard clip.start < cursor else { throw VideoRenderError.invalidRecipe("音轨的时间线起点必须位于视频结束前。") }
            let source = sources[clip.assetID]!
            guard let track = source.audio, let available = source.audioRange else { throw VideoRenderError.missingAudio }
            let range = try Self.trim(start: clip.trimStart, end: clip.trimEnd, duration: source.duration)
            if let part = try insertAudio(source: track, available: available, requested: range, at: clip.start, speed: 1,
                maximumDuration: cursor - clip.start, composition: composition, volume: clip.volume,
                fadeIn: clip.fadeIn, fadeOut: clip.fadeOut, music: clip.role == .music) {
                audioParts.append(part)
                if clip.role == .narration, clip.volume > 0 { voices.append(part.start...(part.start + part.duration)) }
            }
        }
        videoComposition.instructions = instructions
        if !recipe.texts.isEmpty { videoComposition.animationTool = try Self.textTool(recipe: recipe, duration: cursor) }
        let mix = AVMutableAudioMix()
        mix.inputParameters = audioParts.map { part in
            let parameters = AVMutableAudioMixInputParameters(track: part.track)
            parameters.audioTimePitchAlgorithm = .spectral
            let points = Self.envelope(start: part.start, duration: part.duration, volume: part.volume,
                fadeIn: part.fadeIn, fadeOut: part.fadeOut,
                ducking: recipe.duckMusic && part.music ? voices : [], duckFactor: recipe.duckedMusicVolume)
            parameters.setVolume(0, at: .zero)
            for pair in zip(points, points.dropFirst()) {
                parameters.setVolumeRamp(fromStartVolume: Float(pair.0.volume), toEndVolume: Float(pair.1.volume),
                    timeRange: CMTimeRange(start: Self.time(pair.0.time), duration: Self.time(pair.1.time - pair.0.time)))
            }
            parameters.setVolume(0, at: Self.time(part.start + part.duration))
            return parameters
        }
        return Plan(composition: composition, video: videoComposition, audio: mix, duration: cursor)
    }

    private func insertAudio(source: AVAssetTrack, available: CMTimeRange, requested: CMTimeRange, at start: Double, speed: Double,
                             maximumDuration: Double, composition: AVMutableComposition, volume: Double,
                             fadeIn: Double, fadeOut: Double, music: Bool) throws -> AudioPart? {
        let intersection = CMTimeRangeGetIntersection(requested, otherRange: available)
        guard intersection.isValid, intersection.duration.seconds > 0 else { return nil }
        let offset = (intersection.start - requested.start).seconds / speed
        let duration = min(intersection.duration.seconds / speed, maximumDuration - offset)
        guard duration > 0 else { return nil }
        guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw VideoRenderError.exportFailed }
        let range = CMTimeRange(start: intersection.start, duration: Self.time(duration * speed))
        let position = Self.time(start + offset)
        do { try track.insertTimeRange(range, of: source, at: position) }
        catch { throw VideoRenderError.unreadableMedia }
        track.scaleTimeRange(CMTimeRange(start: position, duration: range.duration), toDuration: Self.time(duration))
        return AudioPart(track: track, start: start + offset, duration: duration, volume: volume,
            fadeIn: fadeIn, fadeOut: fadeOut, music: music)
    }

    static func trim(start: Double, end: Double?, duration: Double) throws -> CMTimeRange {
        let end = end ?? duration
        guard start >= 0, end > start, end <= duration + 0.02 else { throw VideoRenderError.unreadableMedia }
        return CMTimeRange(start: time(start), duration: time(min(end, duration) - start))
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
        for value in recipe.texts {
            guard value.start < duration else { throw VideoRenderError.invalidRecipe("文字显示时间必须位于时间线内。") }
            let end = min(value.end, duration), font = CTFontCreateWithName(value.resolvedFontName as CFString, value.fontSize, nil)
            var alignment: CTTextAlignment = value.alignment == .left ? .left : value.alignment == .right ? .right : .center
            let paragraph = withUnsafePointer(to: &alignment) { pointer in
                let setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: pointer)
                return CTParagraphStyleCreate([setting], 1)
            }
            let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(value.colorHex),
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph]
            let attributed = NSAttributedString(string: value.text, attributes: attributes)
            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let width = value.width * Double(recipe.width)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil,
                CGSize(width: width, height: .greatestFiniteMagnitude), nil)
            let height = min(Double(recipe.height) * (1 - value.y), max(value.fontSize * 1.4, ceil(measured.height) + value.fontSize * 0.35))
            guard let bitmap = CGContext(data: nil, width: max(1, Int(ceil(width))), height: max(1, Int(ceil(height))),
                bitsPerComponent: 8, bytesPerRow: max(1, Int(ceil(width))) * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw VideoRenderError.exportFailed }
            bitmap.textMatrix = .identity
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(), path, nil), bitmap)
            guard let textImage = bitmap.makeImage() else { throw VideoRenderError.exportFailed }
            let layer = CALayer()
            layer.frame = CGRect(x: value.x * Double(recipe.width), y: Double(recipe.height) * (1 - value.y) - height, width: width, height: height)
            layer.contents = textImage; layer.backgroundColor = value.backgroundHex.map(color)
            layer.contentsScale = 1; layer.opacity = 0
            let animation = CAKeyframeAnimation(keyPath: "opacity")
            let length = end - value.start, edge = min(0.01, length / 4) / length
            animation.values = [0, 1, 1, 0]; animation.keyTimes = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
            animation.beginTime = AVCoreAnimationBeginTimeAtZero + value.start
            animation.duration = length; animation.fillMode = .both; animation.isRemovedOnCompletion = false
            layer.add(animation, forKey: "timed-caption"); parent.addSublayer(layer)
        }
        return AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: video, in: parent)
    }

    private static func color(_ value: String) -> CGColor {
        let digits = String(value.dropFirst()), number = UInt64(digits, radix: 16) ?? 0
        let hasAlpha = digits.count == 8
        let r = (number >> (hasAlpha ? 24 : 16)) & 255, g = (number >> (hasAlpha ? 16 : 8)) & 255
        let b = (number >> (hasAlpha ? 8 : 0)) & 255, a = hasAlpha ? number & 255 : 255
        return CGColor(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, alpha: Double(a) / 255)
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
