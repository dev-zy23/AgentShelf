// SPDX-License-Identifier: GPL-3.0-only
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import QuartzCore
import XCTest
@testable import AgentShelfMedia

@MainActor
final class VideoPreviewTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-VideoPreview-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func movie(_ root: URL, name: String, seconds: Double = 2,
                       color: (UInt8, UInt8, UInt8) = (255, 255, 255), splitBlue: Bool = false) async throws -> URL {
        let url = root.appendingPathComponent(name + ".mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 160, AVVideoHeightKey: 120])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 120])
        writer.add(input)
        guard writer.startWriting() else { throw MediaError.disk }
        writer.startSession(atSourceTime: .zero)
        let frames = Int((seconds * 20).rounded())
        for index in 0..<frames {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            guard input.isReadyForMoreMediaData else { throw MediaError.disk }
            var optional: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA, nil, &optional) == kCVReturnSuccess,
                  let buffer = optional else { throw MediaError.disk }
            CVPixelBufferLockBaseAddress(buffer, [])
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<120 { for x in 0..<160 {
                let offset = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
                let value = splitBlue && x >= 80 ? (UInt8(0), UInt8(0), UInt8(255)) : color
                bytes[offset] = value.2; bytes[offset + 1] = value.1; bytes[offset + 2] = value.0; bytes[offset + 3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 20)) else { throw MediaError.disk }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: 20))
        input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw MediaError.disk }
        return url
    }

    private func wave(_ root: URL, name: String, seconds: Double, amplitude: Double) throws -> URL {
        let rate = 48_000, count = Int(seconds * Double(rate)), size = count * 2
        var data = Data()
        func u32(_ value: UInt32) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        data.append(Data("RIFF".utf8)); u32(UInt32(36 + size)); data.append(Data("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(UInt32(size))
        for index in 0..<count {
            let value = Int16(sin(Double(index) * 2 * .pi * 440 / Double(rate)) * amplitude * 32_000)
            u16(UInt16(bitPattern: value))
        }
        let url = root.appendingPathComponent(name + ".wav"); try data.write(to: url); return url
    }

    private struct Frame {
        let width: Int, height: Int
        let rgba: [UInt8]
        var brightness: Double {
            var sum = 0.0, count = 0
            for y in height / 4..<height * 3 / 4 { for x in width / 4..<width * 3 / 4 {
                let at = (y * width + x) * 4
                sum += (Double(rgba[at]) + Double(rgba[at + 1]) + Double(rgba[at + 2])) / 3; count += 1
            } }
            return sum / Double(max(1, count))
        }
    }

    private func pixels(_ image: CGImage) throws -> Frame {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return Frame(width: image.width, height: image.height, rgba: bytes)
    }

    private func decodedFrame(_ plan: VideoPreviewComposition, at seconds: Double) async throws -> Frame {
        let tracks = try await plan.asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: plan.asset)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks,
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.videoComposition = plan.videoComposition
        reader.timeRange = CMTimeRange(start: CMTime(seconds: seconds, preferredTimescale: 600),
            duration: CMTime(seconds: min(0.1, plan.duration - seconds), preferredTimescale: 600))
        reader.add(output); XCTAssertTrue(reader.startReading(), reader.error?.localizedDescription ?? "Preview reader did not start")
        defer { reader.cancelReading() }
        let sample = try XCTUnwrap(output.copyNextSampleBuffer(), reader.error?.localizedDescription ?? "No composed preview frame")
        let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
        CVPixelBufferLockBaseAddress(buffer, .readOnly); defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height { for x in 0..<width {
            let input = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4, output = (y * width + x) * 4
            rgba[output] = base[input + 2]; rgba[output + 1] = base[input + 1]
            rgba[output + 2] = base[input]; rgba[output + 3] = base[input + 3]
        } }
        return Frame(width: width, height: height, rgba: rgba)
    }

    private func mixedRMS(_ plan: VideoPreviewComposition, range: ClosedRange<Double>) async throws -> Double {
        let tracks = try await plan.asset.loadTracks(withMediaType: .audio)
        XCTAssertFalse(tracks.isEmpty)
        let reader = try AVAssetReader(asset: plan.asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        output.audioMix = plan.audioMix; reader.add(output)
        XCTAssertTrue(reader.startReading(), reader.error?.localizedDescription ?? "Preview audio reader did not start")
        var sum = 0.0, count = 0
        while let sample = output.copyNextSampleBuffer() {
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let basic = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(format)).pointee
            let channels = Int(basic.mChannelsPerFrame), rate = basic.mSampleRate
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            var data = Data(count: CMBlockBufferGetDataLength(block))
            let size = data.count
            _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!) }
            data.withUnsafeBytes { raw in
                let values = raw.bindMemory(to: Float.self)
                for index in 0..<values.count where range.contains(start + Double(index / channels) / rate) {
                    sum += Double(values[index] * values[index]); count += 1
                }
            }
        }
        XCTAssertEqual(reader.status, .completed, reader.error?.localizedDescription ?? "Audio reading failed")
        XCTAssertGreaterThan(count, 0, "The requested preview window must contain actual mixed PCM")
        return sqrt(sum / Double(max(1, count)))
    }

    private func captionRecipe(_ text: VideoTextOverlay) -> VideoRecipe {
        VideoRecipe(clips: [VideoClip(assetID: "source", trimEnd: 1)], texts: [text], width: 320, height: 240, frameRate: 20)
    }

    private func ink(_ frame: Frame) -> (count: Int, minX: Int, maxX: Int, meanX: Double) {
        var count = 0, sum = 0.0, minX = frame.width, maxX = -1
        for y in 0..<frame.height { for x in 0..<frame.width {
            let offset = (y * frame.width + x) * 4
            if frame.rgba[offset + 3] > 80 && max(frame.rgba[offset], frame.rgba[offset + 1], frame.rgba[offset + 2]) > 100 {
                count += 1; sum += Double(x); minX = min(minX, x); maxX = max(maxX, x)
            }
        } }
        return (count, minX, maxX, sum / Double(max(1, count)))
    }

    func testPreparedCompositionIsPlayableWithoutAnOfflineAnimationToolOrFilesystemWrites() async throws {
        let root = try directory(), source = try await movie(root, name: "source")
        let before = try Data(contentsOf: source), files = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        let text = VideoTextOverlay(text: "即时预览", start: 0.1, end: 0.8, x: 0.1, y: 0.2, width: 0.72, fontSize: 24)
        let plan = try await VideoRenderer().preparePreview(recipe: captionRecipe(text), assets: ["source": source])
        guard plan.videoComposition.animationTool == nil else { XCTFail("AVPlayerItem rejects CoreAnimationTool; preview captions belong in the synchronized overlay"); return }
        let item = AVPlayerItem(asset: plan.asset)
        item.videoComposition = plan.videoComposition; item.audioMix = plan.audioMix
        let player = AVPlayer(playerItem: item)
        defer { player.pause(); player.replaceCurrentItem(with: nil) }
        let deadline = Date().addingTimeInterval(6)
        while item.status == .unknown, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(item.status, .readyToPlay, item.error?.localizedDescription ?? "Composition did not become playable")
        let completed = await player.seek(to: CMTime(seconds: 0.4, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(completed); XCTAssertEqual(player.currentTime().seconds, 0.4, accuracy: 0.025)
        XCTAssertEqual(plan.duration, 1, accuracy: 0.01); XCTAssertEqual(plan.canvasSize, CGSize(width: 320, height: 240))
        XCTAssertEqual(plan.captions.count, 1)
        XCTAssertEqual(try Data(contentsOf: source), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), files,
            "Preparing playback must not export a movie, save a project, or mutate original media")
    }

    func testPreviewReaderAppliesTrimSpeedClipOrderCropAndVisualFade() async throws {
        let root = try directory(), red = try await movie(root, name: "red", color: (255, 0, 0), splitBlue: true)
        let green = try await movie(root, name: "green", color: (0, 255, 0))
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "red", trimStart: 0.4, trimEnd: 1.6, speed: 2,
            crop: MediaRect(x: 0, y: 0, width: 0.5, height: 1), contentMode: .fill, fadeOut: 0.3),
            VideoClip(assetID: "green", trimStart: 0.2, trimEnd: 1, speed: 0.5)], width: 160, height: 120, frameRate: 20)
        let plan = try await VideoRenderer().preparePreview(recipe: recipe, assets: ["red": red, "green": green])
        XCTAssertEqual(plan.duration, 2.2, accuracy: 0.01)
        let first = try await decodedFrame(plan, at: 0.15), faded = try await decodedFrame(plan, at: 0.55)
        let next = try await decodedFrame(plan, at: 0.6), last = try await decodedFrame(plan, at: 2.1)
        let center = (60 * 160 + 80) * 4
        XCTAssertGreaterThan(first.rgba[center], 220); XCTAssertLessThan(first.rgba[center + 2], 25,
            "Cropping must remove the source's blue half from the live composition")
        XCTAssertLessThan(faded.brightness, first.brightness * 0.75)
        XCTAssertGreaterThan(next.rgba[center + 1], 220, "The next clip must reset opacity at its edited timeline start")
        XCTAssertGreaterThan(last.rgba[center + 1], 220)
    }

    func testPreviewAudioMixActuallyAppliesGainFadesAndNarrationDucking() async throws {
        let root = try directory(), source = try await movie(root, name: "video")
        let music = try wave(root, name: "music", seconds: 2, amplitude: 0.4)
        let narration = try wave(root, name: "silent-voice", seconds: 0.6, amplitude: 0)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "video", trimEnd: 2, originalVolume: 0)],
            audioClips: [VideoAudioClip(assetID: "music", trimEnd: 2, volume: 0.6, fadeIn: 0.2, fadeOut: 0.2),
                VideoAudioClip(assetID: "voice", role: .narration, start: 0.6, trimEnd: 0.6)],
            width: 160, height: 120, frameRate: 20, duckMusic: true, duckedMusicVolume: 0.1)
        let assets = ["video": source, "music": music, "voice": narration], renderer = VideoRenderer()
        let plan = try await renderer.preparePreview(recipe: recipe, assets: assets)
        let steady = try await mixedRMS(plan, range: 0.25...0.35), fadedIn = try await mixedRMS(plan, range: 0.02...0.05)
        let ducked = try await mixedRMS(plan, range: 0.8...1), fadedOut = try await mixedRMS(plan, range: 1.94...1.98)
        XCTAssertGreaterThan(steady, 0.08)
        XCTAssertLessThan(fadedIn, steady * 0.4); XCTAssertLessThan(fadedOut, steady * 0.4)
        XCTAssertLessThan(ducked, steady * 0.2)
        var quieter = recipe; quieter.audioClips[0].volume = 0.3
        let changed = try await renderer.preparePreview(recipe: quieter, assets: assets)
        let quieterSteady = try await mixedRMS(changed, range: 0.25...0.35)
        XCTAssertEqual(quieterSteady / steady, 0.5, accuracy: 0.04, "Volume changes must affect actual playback PCM without an MP4 export")
    }

    func testCaptionAlignmentMovesActualGlyphsWithinTheSameWideTextBox() throws {
        var text = VideoTextOverlay(text: "中文 AB", start: 0, end: 1, x: 0.1, y: 0.2, width: 0.72,
            fontSize: 22, backgroundHex: nil, alignment: .left)
        let left = try XCTUnwrap(try VideoCaptionRenderer.layout(recipe: captionRecipe(text), duration: 1).first)
        text.alignment = .center
        let middle = try XCTUnwrap(try VideoCaptionRenderer.layout(recipe: captionRecipe(text), duration: 1).first)
        text.alignment = .right
        let right = try XCTUnwrap(try VideoCaptionRenderer.layout(recipe: captionRecipe(text), duration: 1).first)
        let a = ink(try pixels(left.image)), b = ink(try pixels(middle.image)), c = ink(try pixels(right.image))
        XCTAssertGreaterThan(a.count, 80); XCTAssertGreaterThan(b.count, 80); XCTAssertGreaterThan(c.count, 80)
        XCTAssertEqual(left.frame, middle.frame); XCTAssertEqual(middle.frame, right.frame)
        XCTAssertGreaterThan(b.meanX, a.meanX + 35); XCTAssertGreaterThan(c.meanX, b.meanX + 35)
        XCTAssertEqual(Double(a.maxX - a.minX), Double(c.maxX - c.minX), accuracy: 3)
    }

    func testCaptionFontSizeTypefaceAndColorChangeRealRasterizedPixels() throws {
        var text = VideoTextOverlay(text: "iii WWW", start: 0, end: 1, x: 0.05, y: 0.2, width: 0.9,
            fontSize: 20, colorHex: "#FF0000", backgroundHex: nil, alignment: .left, fontName: "Helvetica")
        let small = try XCTUnwrap(try VideoCaptionRenderer.layout(recipe: captionRecipe(text), duration: 1).first)
        text.fontSize = 32
        let big = try XCTUnwrap(try VideoCaptionRenderer.layout(recipe: captionRecipe(text), duration: 1).first)
        XCTAssertGreaterThan(ink(try pixels(big.image)).count, ink(try pixels(small.image)).count * 3 / 2)
        text.fontName = "Courier-Bold"; text.colorHex = "#00FF00"
        let changed = try XCTUnwrap(try VideoCaptionRenderer.layout(recipe: captionRecipe(text), duration: 1).first)
        let red = try pixels(big.image), green = try pixels(changed.image)
        func targetColorCoverage(_ frame: Frame, color: CGColor) throws -> Double {
            // The renderer's GenericRGB color is color-managed into DeviceRGB.
            // Produce an independent reference through that same bitmap space
            // instead of assuming a red selection is device bytes 255,0,0.
            let swatch = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            swatch.setFillColor(color); swatch.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            let reference = try pixels(try XCTUnwrap(swatch.makeImage())).rgba
            let visible = stride(from: 0, to: frame.rgba.count, by: 4).filter { frame.rgba[$0 + 3] > 80 }
            XCTAssertFalse(visible.isEmpty, "The selected font must produce real visible glyphs")
            // Account for antialias coverage using premultiplied alpha; two
            // byte levels permit the 8-bit bitmap's round-trip quantization.
            let matching = visible.filter { offset in
                let alpha = Double(frame.rgba[offset + 3])
                return (0..<3).allSatisfy { component in
                    let expected = Double(reference[component]) * alpha / 255
                    return abs(Double(frame.rgba[offset + component]) - expected) <= 2
                }
            }
            return Double(matching.count) / Double(max(1, visible.count))
        }
        XCTAssertGreaterThan(try targetColorCoverage(red, color: CGColor(red: 1, green: 0, blue: 0, alpha: 1)), 0.95)
        XCTAssertGreaterThan(try targetColorCoverage(green, color: CGColor(red: 0, green: 1, blue: 0, alpha: 1)), 0.95)
        XCTAssertNotEqual(ink(red).maxX, ink(green).maxX, "Changing the typeface must alter glyph geometry, not only a stored name")
    }

    func testUpdatingCaptionsKeepsUnderlyingCompositionMixAndOriginalBytes() async throws {
        let root = try directory(), source = try await movie(root, name: "source")
        var text = VideoTextOverlay(text: "旧文案", start: 0.1, end: 0.8, x: 0.1, y: 0.2, width: 0.72, fontSize: 22, backgroundHex: nil)
        let original = try Data(contentsOf: source), files = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        let plan = try await VideoRenderer().preparePreview(recipe: captionRecipe(text), assets: ["source": source])
        text.text = "新文案\n第二行"; text.fontSize = 28; text.colorHex = "#1234FF"; text.alignment = .right
        // Edit the existing recipe as the UI does. Recreating captionRecipe
        // also creates a fresh clip UUID and would change the video timeline.
        var edited = plan.recipe; edited.texts = [text]
        let updated = try plan.updatingCaptions(recipe: edited)
        XCTAssertNotEqual(plan.id, updated.id)
        XCTAssertTrue(plan.asset === updated.asset); XCTAssertTrue(plan.videoComposition === updated.videoComposition)
        XCTAssertTrue(plan.audioMix === updated.audioMix)
        XCTAssertEqual(plan.duration, updated.duration); XCTAssertEqual(plan.canvasSize, updated.canvasSize)
        let before = try XCTUnwrap(plan.captions.first), after = try XCTUnwrap(updated.captions.first)
        XCTAssertEqual(before.id, after.id); XCTAssertGreaterThan(after.frame.height, before.frame.height)
        XCTAssertNotEqual(try pixels(before.image).rgba, try pixels(after.image).rgba)
        XCTAssertEqual(try Data(contentsOf: source), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), files)
        var coverOnly = updated.recipe; coverOnly.coverTime = 0.6
        let coverUpdate = try updated.updatingCaptions(recipe: coverOnly)
        XCTAssertEqual(coverUpdate.recipe.coverTime, 0.6)
        XCTAssertTrue(coverUpdate.asset === plan.asset)
        var changedTimeline = coverOnly; changedTimeline.clips[0].speed = 2
        XCTAssertThrowsError(try updated.updatingCaptions(recipe: changedTimeline), "Caption-only refresh must not silently retain stale video instructions")
        var changedAudio = coverOnly; changedAudio.clips[0].originalVolume = 0
        XCTAssertThrowsError(try updated.updatingCaptions(recipe: changedAudio), "Audio edits require a new live composition/mix")
    }

    func testPreviewCaptionLayoutAndTimingMatchTheOfflineEncodedCaption() async throws {
        let root = try directory(), source = try await movie(root, name: "black", color: (0, 0, 0))
        let text = VideoTextOverlay(text: "对齐 ABC", start: 0.1, end: 0.8, x: 0.1, y: 0.2, width: 0.72,
            fontSize: 24, backgroundHex: nil, alignment: .right, fontName: "Helvetica")
        let recipe = captionRecipe(text), renderer = VideoRenderer()
        let plan = try await renderer.preparePreview(recipe: recipe, assets: ["source": source])
        let caption = try XCTUnwrap(plan.captions.first), layer = caption.makeLayer()
        XCTAssertEqual(layer.frame, caption.frame); XCTAssertNotNil(layer.contents)
        let animation = try XCTUnwrap(layer.animationKeys()?.compactMap { layer.animation(forKey: $0) }
            .first { ($0 as? CAPropertyAnimation)?.keyPath == "opacity" })
        XCTAssertEqual(animation.beginTime, AVCoreAnimationBeginTimeAtZero + caption.start, accuracy: 0.000_001)
        XCTAssertEqual(animation.duration, caption.end - caption.start, accuracy: 0.000_001)
        XCTAssertFalse(animation.isRemovedOnCompletion)
        let context = try XCTUnwrap(CGContext(data: nil, width: recipe.width, height: recipe.height,
            bitsPerComponent: 8, bytesPerRow: recipe.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0, alpha: 1)); context.fill(CGRect(origin: .zero, size: plan.canvasSize))
        context.draw(caption.image, in: caption.frame)
        let expected = try pixels(try XCTUnwrap(context.makeImage()))
        let output = try await renderer.export(recipe: recipe, assets: ["source": source], to: root.appendingPathComponent("caption.mp4"))
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: output))
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let frame = try await generator.image(at: CMTime(seconds: 0.3, preferredTimescale: 600)).image
        let actual = try pixels(frame)
        XCTAssertEqual(actual.width, expected.width); XCTAssertEqual(actual.height, expected.height)
        func brightIndices(_ frame: Frame) -> Set<Int> {
            Set(stride(from: 0, to: frame.rgba.count, by: 4).filter { frame.rgba[$0] > 130 && frame.rgba[$0 + 1] > 130 && frame.rgba[$0 + 2] > 130 })
        }
        let expectedInk = brightIndices(expected), actualInk = brightIndices(actual)
        XCTAssertGreaterThan(expectedInk.count, 100); XCTAssertGreaterThan(actualInk.count, 100)
        let common = expectedInk.intersection(actualInk).count
        XCTAssertGreaterThan(Double(common) / Double(max(1, expectedInk.count)), 0.8,
            "Live caption bitmaps and offline captions must occupy the same real output pixels")
        XCTAssertGreaterThan(Double(common) / Double(max(1, actualInk.count)), 0.8)
    }
}
