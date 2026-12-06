import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import XCTest
@testable import AgentShelfMedia

final class VideoRendererTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-VideoRenderer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func movie(_ directory: URL, name: String, seconds: Double = 1.2,
                       color: (UInt8, UInt8, UInt8) = (0, 0, 0), splitBlue: Bool = false, portrait: Bool = false) async throws -> URL {
        let url = directory.appendingPathComponent(name + ".mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 160, AVVideoHeightKey: 120])
        if portrait { input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 120])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<Int(seconds * 20) {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &buffer), kCVReturnSuccess)
            let pixel = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<120 {
                for x in 0..<160 {
                    let offset = y * CVPixelBufferGetBytesPerRow(pixel) + x * 4
                    let value = splitBlue && x >= 80 ? (UInt8(0), UInt8(0), UInt8(255)) : color
                    base[offset] = value.2; base[offset + 1] = value.1; base[offset + 2] = value.0; base[offset + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            XCTAssertTrue(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(index), timescale: 20)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "Expected a generated fixture movie")
        return url
    }

    private func wave(_ directory: URL, name: String, seconds: Double, amplitude: Double) throws -> URL {
        let sampleRate = 48_000, count = Int(seconds * Double(sampleRate)), dataSize = count * 2
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(UInt32(36 + dataSize)); text("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16); text("data"); u32(UInt32(dataSize))
        for index in 0..<count {
            let sample = Int16(sin(Double(index) * 2 * .pi * 440 / Double(sampleRate)) * amplitude * 32_000)
            u16(UInt16(bitPattern: sample))
        }
        let url = directory.appendingPathComponent(name + ".wav")
        try data.write(to: url)
        return url
    }

    private func image(_ url: URL, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    private func pixels(_ image: CGImage) throws -> [UInt8] {
        var result = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try result.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return result
    }

    func testTwoTrimmedClipsApplySpeedAndOrderAndPreserveOriginalBytes() async throws {
        let root = try directory()
        let red = try await movie(root, name: "red", color: (255, 0, 0))
        let green = try await movie(root, name: "green", color: (0, 255, 0))
        let before = try Data(contentsOf: red)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "red", trimStart: 0.2, trimEnd: 0.8, speed: 2),
            VideoClip(assetID: "green", trimEnd: 0.6, speed: 0.5)], width: 160, height: 120, frameRate: 20)
        let output = try await VideoRenderer().export(recipe: recipe, assets: ["red": red, "green": green], to: root.appendingPathComponent("joined.mp4"))
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        XCTAssertEqual(duration, 1.5, accuracy: 0.08)
        let first = try pixels(try await image(output, at: 0.15)), second = try pixels(try await image(output, at: 0.8))
        let center = (60 * 160 + 80) * 4
        XCTAssertGreaterThan(first[center], 180); XCTAssertLessThan(first[center + 1], 50)
        XCTAssertGreaterThan(second[center + 1], 180); XCTAssertLessThan(second[center], 50)
        XCTAssertEqual(try Data(contentsOf: red), before)
        XCTAssertTrue(try JSONDecoder().decode(VideoRecipe.self, from: JSONEncoder().encode(recipe)) == recipe)
    }

    func testSourceCropAndQuarterTurnBurnOnlyTheSelectedHalfIntoPortraitOutput() async throws {
        let root = try directory(), source = try await movie(root, name: "halves", color: (255, 0, 0), splitBlue: true)
        let clip = VideoClip(assetID: "source", trimEnd: 0.6, rotation: 90,
            crop: MediaRect(x: 0, y: 0, width: 0.5, height: 1), contentMode: .fill)
        let output = try await VideoRenderer().export(recipe: VideoRecipe(clips: [clip], width: 120, height: 160, frameRate: 20),
            assets: ["source": source], to: root.appendingPathComponent("cropped.mp4"))
        let frame = try await image(output, at: 0.2), bytes = try pixels(frame)
        XCTAssertEqual(frame.width, 120); XCTAssertEqual(frame.height, 160)
        var red = 0, blue = 0
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            if bytes[offset] > 150 && bytes[offset + 2] < 80 { red += 1 }
            if bytes[offset + 2] > 150 && bytes[offset] < 80 { blue += 1 }
        }
        XCTAssertGreaterThan(red, frame.width * frame.height * 8 / 10)
        XCTAssertLessThan(blue, frame.width * frame.height / 100)
    }

    func testTimedCaptionIsBurnedOnlyDuringItsIntervalAndCoverMatchesTheComposedMovie() async throws {
        let root = try directory(), source = try await movie(root, name: "black")
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "source", trimEnd: 1)],
            texts: [VideoTextOverlay(text: "中文标题", start: 0.1, end: 0.55, x: 0.1, y: 0.2,
                width: 0.8, fontSize: 24, backgroundHex: nil)], width: 160, height: 120, frameRate: 20)
        let renderer = VideoRenderer()
        let output = try await renderer.export(recipe: recipe, assets: ["source": source], to: root.appendingPathComponent("caption.mp4"))
        func bright(_ bytes: [UInt8]) -> Int { stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0] > 100 && bytes[$0 + 1] > 100 && bytes[$0 + 2] > 100 }.count }
        let active = try pixels(try await image(output, at: 0.3)), absent = try pixels(try await image(output, at: 0.8))
        XCTAssertGreaterThan(bright(active), 80, "Text must be encoded into real exported video frames")
        XCTAssertLessThan(bright(absent), 10, "Timed captions must disappear after their end time")
        let cover = try await renderer.exportCover(videoURL: output, time: 0.3, to: root.appendingPathComponent("cover.png"))
        let coverSource = try XCTUnwrap(CGImageSourceCreateWithURL(cover as CFURL, nil))
        let coverImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(coverSource, 0, nil))
        XCTAssertEqual(coverImage.width, 160); XCTAssertGreaterThan(bright(try pixels(coverImage)), 80)
    }

    func testPhoneOrientationAndCropUseTheDisplayedSourceRatherThanRawSensorCoordinates() async throws {
        let root = try directory()
        let source = try await movie(root, name: "phone", color: (255, 0, 0), splitBlue: true, portrait: true)
        // The stored frame is red on the left; its preferred 90-degree display
        // transform places that red half at the top of the portrait image.
        let clip = VideoClip(assetID: "phone", trimEnd: 0.6,
            crop: MediaRect(x: 0, y: 0, width: 1, height: 0.5), contentMode: .fill)
        let output = try await VideoRenderer().export(recipe: VideoRecipe(clips: [clip], width: 120, height: 160, frameRate: 20),
            assets: ["phone": source], to: root.appendingPathComponent("upright.mp4"))
        let frame = try await image(output, at: 0.2), bytes = try pixels(frame)
        let red = stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0] > 150 && bytes[$0 + 2] < 80 }.count
        XCTAssertEqual(frame.width, 120); XCTAssertEqual(frame.height, 160)
        XCTAssertGreaterThan(red, frame.width * frame.height * 8 / 10)
    }

    func testOriginalAudioFollowsTheTrimmedAndAcceleratedClipAndCanBeMutedIndependently() async throws {
        let root = try directory(), video = try await movie(root, name: "silent", seconds: 2)
        let wave = try wave(root, name: "original", seconds: 2, amplitude: 0.35)
        let composition = AVMutableComposition(), videoAsset = AVURLAsset(url: video), audioAsset = AVURLAsset(url: wave)
        let videos = try await videoAsset.loadTracks(withMediaType: .video), audios = try await audioAsset.loadTracks(withMediaType: .audio)
        let videoTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let audioTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let range = CMTimeRange(start: .zero, duration: CMTime(seconds: 2, preferredTimescale: 600))
        try videoTrack.insertTimeRange(range, of: XCTUnwrap(videos.first), at: .zero)
        try audioTrack.insertTimeRange(range, of: XCTUnwrap(audios.first), at: .zero)
        let muxed = root.appendingPathComponent("with-original.mov")
        let muxer = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality))
        muxer.outputURL = muxed; muxer.outputFileType = .mov
        await muxer.export()
        XCTAssertEqual(muxer.status, .completed)
        var recipe = VideoRecipe(clips: [VideoClip(assetID: "source", trimStart: 0.2, trimEnd: 1.8, speed: 2, originalVolume: 0.5)],
            width: 160, height: 120, frameRate: 20)
        let renderer = VideoRenderer()
        let audible = try await renderer.export(recipe: recipe, assets: ["source": muxed], to: root.appendingPathComponent("audible.mp4"))
        let duration = try await AVURLAsset(url: audible).load(.duration).seconds
        XCTAssertEqual(duration, 0.8, accuracy: 0.08)
        let level = try await rms(audible, range: 0.15...0.65)
        XCTAssertGreaterThan(level, 0.05); XCTAssertLessThan(level, 0.18)
        recipe.clips[0].originalVolume = 0
        let muted = try await renderer.export(recipe: recipe, assets: ["source": muxed], to: root.appendingPathComponent("muted.mp4"))
        let tracks = try await AVURLAsset(url: muted).loadTracks(withMediaType: .audio)
        XCTAssertTrue(tracks.isEmpty)
    }

    func testIndependentMusicNarrationAndAmbienceMixWithAudibleFadesAndDucking() async throws {
        let root = try directory(), source = try await movie(root, name: "video", seconds: 2)
        let music = try wave(root, name: "music", seconds: 2, amplitude: 0.35)
        let voice = try wave(root, name: "voice-window", seconds: 1, amplitude: 0)
        let ambience = try wave(root, name: "ambience", seconds: 2, amplitude: 0)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "video", trimEnd: 2, originalVolume: 0)],
            audioClips: [VideoAudioClip(assetID: "music", role: .music, trimEnd: 2, volume: 0.8, fadeIn: 0.2, fadeOut: 0.2),
                VideoAudioClip(assetID: "voice", role: .narration, start: 0.5, trimEnd: 1),
                VideoAudioClip(assetID: "ambience", role: .ambience, trimEnd: 2, volume: 0.5)],
            width: 160, height: 120, frameRate: 20, duckMusic: true, duckedMusicVolume: 0.1)
        let output = try await VideoRenderer().export(recipe: recipe,
            assets: ["video": source, "music": music, "voice": voice, "ambience": ambience], to: root.appendingPathComponent("mixed.mp4"))
        let baseline = try await rms(output, range: 0.23...0.33), ducked = try await rms(output, range: 0.8...1.2)
        let beginning = try await rms(output, range: 0.01...0.05), restored = try await rms(output, range: 1.8...1.84)
        XCTAssertGreaterThan(baseline, 0.03)
        XCTAssertLessThan(ducked, baseline * 0.3, "Narration windows must actually lower encoded music samples")
        XCTAssertLessThan(beginning, baseline * 0.5, "A fade-in must be audible in the rendered PCM samples")
        XCTAssertGreaterThan(restored, ducked * 3)
    }

    func testSpeechWAVKeepsTimelineSilenceAndNarrationButDoesNotReadOrIncludeMusicAndAmbience() async throws {
        let root = try directory(), source = try await movie(root, name: "speech-video", seconds: 2)
        let voice = try wave(root, name: "narration", seconds: 1, amplitude: 0.35)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "video", trimEnd: 2)],
            audioClips: [VideoAudioClip(assetID: "voice", role: .narration, start: 0.5, trimEnd: 0.5, volume: 0.5),
                VideoAudioClip(assetID: "music-unavailable", role: .music, trimEnd: 2),
                VideoAudioClip(assetID: "ambience-unavailable", role: .ambience, trimEnd: 2)], width: 160, height: 120)
        let output = try await VideoRenderer().exportSpeechAudio(recipe: recipe, assets: ["video": source, "voice": voice],
            to: root.appendingPathComponent("speech.wav"))
        let file = try AVAudioFile(forReading: output)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.length, 32_000, "Leading and trailing silence must retain the complete edited video's duration")
        let before = try await rms(output, range: 0.1...0.3), spoken = try await rms(output, range: 0.6...0.8)
        let after = try await rms(output, range: 1.5...1.8)
        XCTAssertLessThan(before, 0.0001, "Background music/ambience cannot enter the ASR audio")
        XCTAssertGreaterThan(spoken, 0.05)
        XCTAssertLessThan(after, 0.0001)
    }

    private func rms(_ url: URL, range: ClosedRange<Double>) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        reader.add(output); XCTAssertTrue(reader.startReading())
        var squares = 0.0, count = 0
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample),
                  let basic = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { continue }
            let channels = Int(basic.pointee.mChannelsPerFrame), rate = basic.pointee.mSampleRate
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let byteCount = CMBlockBufferGetDataLength(block)
            var bytes = Data(count: byteCount)
            _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: $0.baseAddress!) }
            bytes.withUnsafeBytes { raw in
                let values = raw.bindMemory(to: Float.self)
                for index in 0..<values.count {
                    let time = start + Double(index / channels) / rate
                    if range.contains(time) { squares += Double(values[index] * values[index]); count += 1 }
                }
            }
        }
        XCTAssertEqual(reader.status, .completed)
        XCTAssertGreaterThan(count, 0)
        return sqrt(squares / Double(max(1, count)))
    }

    func testCancellationAfterExporterStartupRemovesPartialOutputAndNeverOverwritesExistingFiles() async throws {
        let root = try directory(), source = try await movie(root, name: "source", seconds: 3)
        let output = root.appendingPathComponent("cancelled.mp4")
        let barrier = VideoRendererCancellationBarrier()
        let renderer = VideoRenderer()
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "source", trimEnd: 3)], width: 1280, height: 720)
        let task = Task { try await renderer.export(recipe: recipe, assets: ["source": source], to: output) { _ in barrier.tick() } }
        barrier.attach(task)
        do { _ = try await task.value; XCTFail("Expected cancellation at actual export startup") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertGreaterThanOrEqual(barrier.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".agentshelf-video-") })
        let existing = root.appendingPathComponent("existing.mp4"), kept = Data("keep existing export".utf8)
        try kept.write(to: existing)
        do { _ = try await renderer.export(recipe: recipe, assets: ["source": source], to: existing); XCTFail("Expected no overwrite") }
        catch { XCTAssertEqual(error as? VideoRenderError, .outputExists) }
        XCTAssertEqual(try Data(contentsOf: existing), kept)
    }

    func testEnvelopeCombinesIndependentGainFadesAndOverlappingNarrationWindowsWithoutVolumeJumps() {
        let points = VideoRenderer.envelope(start: 0, duration: 4, volume: 0.8, fadeIn: 0.2, fadeOut: 0.4,
            ducking: [1...2, 1.5...2.5], duckFactor: 0.25)
        XCTAssertEqual(points.first?.volume, 0)
        XCTAssertEqual(points.last?.volume, 0)
        XCTAssertEqual(points.first { $0.time == 1 }?.volume ?? -1, 0.2, accuracy: 0.001)
        XCTAssertEqual(points.first { $0.time == 2.5 }?.volume ?? -1, 0.2, accuracy: 0.001)
        XCTAssertTrue(points.allSatisfy { (0...0.8).contains($0.volume) })
        XCTAssertEqual(points.map(\.time), points.map(\.time).sorted())
    }

    func testInvalidRecipeAndTrimCannotReadOutsideTheSelectedMedia() async throws {
        var recipe = VideoRecipe(clips: [VideoClip(assetID: "missing")])
        recipe.clips[0].crop.width = 2
        XCTAssertThrowsError(try recipe.validate())
        recipe.clips[0].crop = MediaRect(); recipe.texts = [VideoTextOverlay(text: "", start: 0, end: 1)]
        XCTAssertThrowsError(try recipe.validate())
        XCTAssertThrowsError(try VideoRenderer.trim(start: 1, end: 3, duration: 2))
        recipe.texts = []
        let root = try directory()
        do { _ = try await VideoRenderer().export(recipe: recipe, assets: [:], to: root.appendingPathComponent("missing.mp4")); XCTFail("Expected missing source") }
        catch { XCTAssertEqual(error as? VideoRenderError, .missingAsset("missing")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("missing.mp4").path))
    }
}

private final class VideoRendererCancellationBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<URL, Error>?
    private var calls = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    func attach(_ value: Task<URL, Error>) {
        lock.lock(); task = value; let cancel = calls >= 2; lock.unlock()
        if cancel { value.cancel() }
    }
    func tick() {
        lock.lock(); calls += 1; let value = calls >= 2 ? task : nil; lock.unlock()
        value?.cancel()
    }
}
