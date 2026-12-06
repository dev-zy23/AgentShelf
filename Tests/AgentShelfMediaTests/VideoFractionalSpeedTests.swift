import AVFoundation
import CoreGraphics
import CryptoKit
import XCTest
@testable import AgentShelfMedia

final class VideoFractionalSpeedTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-FractionalSpeed-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func movie(in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("original.mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 160, AVVideoHeightKey: 120])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 120])
        writer.add(input)
        XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        for index in 0..<40 {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA,
                nil, &buffer), kCVReturnSuccess)
            let pixel = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<120 { for x in 0..<160 {
                let offset = y * CVPixelBufferGetBytesPerRow(pixel) + x * 4
                bytes[offset] = 70; bytes[offset + 1] = 180; bytes[offset + 2] = 240; bytes[offset + 3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            XCTAssertTrue(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(index), timescale: 20)))
        }
        input.markAsFinished(); await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "Generated movie failed")
        return url
    }

    private func wave(in directory: URL) throws -> URL {
        let rate = 48_000, count = rate * 2
        var bytes = Data()
        func text(_ value: String) { bytes.append(contentsOf: value.utf8) }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) } }
        text("RIFF"); u32(UInt32(36 + count * 2)); text("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16); text("data"); u32(UInt32(count * 2))
        for index in 0..<count {
            u16(UInt16(bitPattern: Int16(sin(Double(index) * 2 * .pi * 440 / Double(rate)) * 8_000)))
        }
        let url = directory.appendingPathComponent("original.wav")
        try bytes.write(to: url); return url
    }

    private func recipe() -> VideoRecipe {
        // Independently rounded Double cursor/durations previously left a
        // 1/60000-second hole before the third instruction in this short case.
        VideoRecipe(clips: [VideoClip(assetID: "movie", trimEnd: 0.72, speed: 0.9),
            VideoClip(assetID: "movie", trimStart: 0.13, trimEnd: 1.54, speed: 0.8275),
            VideoClip(assetID: "movie", trimStart: 0.21, trimEnd: 0.956),
            VideoClip(assetID: "movie", trimStart: 0.4, trimEnd: 1.56)],
            width: 160, height: 120, frameRate: 20)
    }

    private func addingOriginalAudio(video: URL, audio: URL, in directory: URL) async throws -> URL {
        let composition = AVMutableComposition(), source = AVURLAsset(url: video), sound = AVURLAsset(url: audio)
        let videos = try await source.loadTracks(withMediaType: .video), audios = try await sound.loadTracks(withMediaType: .audio)
        let videoTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let audioTrack = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let range = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1))
        try videoTrack.insertTimeRange(range, of: XCTUnwrap(videos.first), at: .zero)
        try audioTrack.insertTimeRange(range, of: XCTUnwrap(audios.first), at: .zero)
        let output = directory.appendingPathComponent("with-original-audio.mov")
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality))
        session.outputURL = output; session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed)
        return output
    }

    private func assertComplete(_ plan: VideoPreviewComposition, file: StaticString = #filePath, line: UInt = #line) async throws {
        let duration = try await plan.asset.load(.duration)
        let valid = try await plan.videoComposition.isValid(for: plan.asset,
            timeRange: CMTimeRange(start: .zero, duration: duration), validationDelegate: nil)
        XCTAssertTrue(valid, "The actual AVFoundation composition must be valid", file: file, line: line)
        var end = CMTime.zero
        for instruction in plan.videoComposition.instructions {
            XCTAssertEqual(instruction.timeRange.start, end, "No gap or overlap between instructions", file: file, line: line)
            end = instruction.timeRange.end
        }
        XCTAssertEqual(end, duration, file: file, line: line)
        XCTAssertEqual(end.seconds, plan.duration, accuracy: 0.000_000_001, file: file, line: line)
        for track in try await plan.asset.loadTracks(withMediaType: .video) {
            let segments = try await track.load(.segments)
            XCTAssertFalse(segments.contains(where: \.isEmpty), "Fractional speeds must not insert empty video segments", file: file, line: line)
        }
    }

    private func assertNonblack(asset: AVAsset, composition: AVVideoComposition? = nil, at time: Double,
                                file: StaticString = #filePath, line: UInt = #line) async throws {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition; generator.appliesPreferredTrackTransform = composition == nil
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        var bytes = [UInt8](repeating: 0, count: 16 * 16 * 4)
        let brightness = try bytes.withUnsafeMutableBytes { raw -> Double in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: 16, height: 16, bitsPerComponent: 8,
                bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            let pixels = raw.bindMemory(to: UInt8.self)
            return stride(from: 0, to: pixels.count, by: 4).reduce(0.0) { $0 + Double(pixels[$1]) } / 256
        }
        XCTAssertGreaterThan(brightness, 180, "Decoded frame must contain the generated orange source, not a black screen", file: file, line: line)
    }

    private func rms(_ url: URL, from start: Double, duration: Double) async throws -> Double {
        let asset = AVURLAsset(url: url), reader = try AVAssetReader(asset: asset)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        reader.add(output)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration, preferredTimescale: 600))
        XCTAssertTrue(reader.startReading())
        var squares = 0.0, count = 0
        while let sample = output.copyNextSampleBuffer() {
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample)), length = CMBlockBufferGetDataLength(block)
            var bytes = Data(count: length)
            _ = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
            bytes.withUnsafeBytes { raw in
                for value in raw.bindMemory(to: Float.self) { squares += Double(value * value); count += 1 }
            }
        }
        XCTAssertEqual(reader.status, .completed); XCTAssertGreaterThan(count, 0)
        return sqrt(squares / Double(max(1, count)))
    }

    func testFractionalPreviewHasContiguousInstructionsAndDecodesEveryClip() async throws {
        let root = try directory(), source = try await movie(in: root)
        let plan = try await VideoRenderer().preparePreview(recipe: recipe(), assets: ["movie": source])
        try await assertComplete(plan)
        for time in [0.3, 1.1, 2.7, 3.6] { try await assertNonblack(asset: plan.asset, composition: plan.videoComposition, at: time) }
    }

    func testFractionalMovieAndSpeechDecodeWithOverlappingIndependentAudioTracks() async throws {
        let root = try directory(), video = try await movie(in: root), audio = try wave(in: root)
        let source = try await addingOriginalAudio(video: video, audio: audio, in: root)
        let originalVideo = SHA256.hash(data: try Data(contentsOf: source)), originalAudio = SHA256.hash(data: try Data(contentsOf: audio))
        var value = recipe()
        value.audioClips = [VideoAudioClip(assetID: "audio", role: .narration, start: 0.3, trimStart: 0.2, trimEnd: 1.7),
            VideoAudioClip(assetID: "audio", role: .music, trimEnd: 2, volume: 0.3),
            VideoAudioClip(assetID: "audio", role: .ambience, start: 1.1, trimEnd: 1.8, volume: 0.2)]
        let assets = ["movie": source, "audio": audio], renderer = VideoRenderer(timeout: 30)
        let plan = try await renderer.preparePreview(recipe: value, assets: assets)
        try await assertComplete(plan)
        let tracks = try await plan.asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 7); XCTAssertEqual(plan.audioMix.inputParameters.count, 7)
        for track in tracks {
            let range = try await track.load(.timeRange)
            XCTAssertLessThanOrEqual(range.end.seconds, plan.duration + 0.000_001)
        }
        let encoded = try await renderer.export(recipe: value, assets: assets, to: root.appendingPathComponent("output.mp4"))
        for time in [0.3, 1.1, 2.7, 3.6] { try await assertNonblack(asset: AVURLAsset(url: encoded), at: time) }
        let encodedDuration = try await AVURLAsset(url: encoded).load(.duration).seconds
        XCTAssertEqual(encodedDuration, plan.duration, accuracy: 1.0 / 20)
        let mixed = try await rms(encoded, from: 0.6, duration: 0.4)
        XCTAssertGreaterThan(mixed, 0.04)
        var speechRecipe = value
        for index in speechRecipe.clips.indices { speechRecipe.clips[index].originalVolume = 0 }
        let speech = try await renderer.exportSpeechAudio(recipe: speechRecipe, assets: assets, to: root.appendingPathComponent("speech.wav"))
        let speechDuration = try await AVURLAsset(url: speech).load(.duration).seconds
        XCTAssertEqual(speechDuration, plan.duration, accuracy: 0.002)
        let spoken = try await rms(speech, from: 0.6, duration: 0.4), silent = try await rms(speech, from: 3.5, duration: 0.3)
        XCTAssertGreaterThan(spoken, 0.04); XCTAssertLessThan(silent, 0.0001)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: source)), originalVideo)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: audio)), originalAudio)
    }

    func testRepeatedFractionalSpeedsAndUntrimmedSourceRemainGapless() async throws {
        let root = try directory(), source = try await movie(in: root)
        var value = recipe()
        value.clips = [VideoClip(assetID: "movie", speed: 0.8275)]
        let speeds = [0.9, 0.8275, 1.3333, 3.7]
        value.clips += (0..<32).map { VideoClip(assetID: "movie", trimStart: 0.13, trimEnd: 0.54, speed: speeds[$0 % speeds.count]) }
        let plan = try await VideoRenderer().preparePreview(recipe: value, assets: ["movie": source])
        try await assertComplete(plan)
        try await assertNonblack(asset: plan.asset, composition: plan.videoComposition, at: plan.duration - 0.1)
    }
}
