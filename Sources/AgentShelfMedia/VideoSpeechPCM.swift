@preconcurrency import AVFoundation
import Foundation

/// Streams at most one decoded sample buffer plus a 16K-frame PCM chunk. The
/// complete movie/audio is never loaded into Data or one giant AVAudioBuffer.
enum VideoSpeechPCM {
    static func write(composition: AVMutableComposition, mix: AVAudioMix, duration: Double,
                      to outputURL: URL, timeout: TimeInterval) async throws {
        let tracks = composition.tracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw VideoRenderError.missingAudio }
        let reader = try AVAssetReader(asset: composition)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        output.audioMix = mix; output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw VideoRenderError.missingAudio }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 60_000))
        let box = VideoSpeechReaderBox(reader: reader, output: output)
        let worker = Task.detached(priority: .userInitiated) {
            try stream(box, duration: duration, to: outputURL, timeout: timeout)
        }
        try await withTaskCancellationHandler { try await worker.value }
            onCancel: { worker.cancel(); box.reader.cancelReading() }
    }

    private static func stream(_ box: VideoSpeechReaderBox, duration: Double, to url: URL, timeout: TimeInterval) throws {
        try Task.checkCancellation()
        let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false],
            commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384),
              let destination = chunk.floatChannelData?[0], box.reader.startReading() else { throw VideoRenderError.missingAudio }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let total = Int64((duration * 16_000).rounded())
        var written: Int64 = 0
        func append(_ source: UnsafePointer<Float>?, frames: Int) throws {
            var offset = 0
            while offset < frames {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else { box.reader.cancelReading(); throw VideoRenderError.timedOut }
                let count = min(16_384, frames - offset)
                if let source { destination.update(from: source.advanced(by: offset), count: count) }
                else { destination.update(repeating: 0, count: count) }
                chunk.frameLength = AVAudioFrameCount(count)
                try file.write(from: chunk)
                written += Int64(count); offset += count
            }
        }
        while let sample = box.output.copyNextSampleBuffer(), written < total {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw VideoRenderError.unreadableMedia }
            let frames = CMSampleBufferGetNumSamples(sample), timestamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard frames > 0, frames <= 1_048_576, timestamp.isFinite,
                  CMBlockBufferGetDataLength(block) >= frames * MemoryLayout<Float>.size else { throw VideoRenderError.unreadableMedia }
            let start = Int64((timestamp * 16_000).rounded())
            if start > written { try append(nil, frames: Int(min(total, start) - written)) }
            let skip = Int(max(0, written - start)), count = min(frames - skip, Int(total - written))
            if count > 0 {
                let byteCount = frames * MemoryLayout<Float>.size
                var data = Data(count: byteCount)
                let status = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount, destination: $0.baseAddress!) }
                guard status == kCMBlockBufferNoErr else { throw VideoRenderError.unreadableMedia }
                try data.withUnsafeBytes { bytes in
                    try append(bytes.bindMemory(to: Float.self).baseAddress!.advanced(by: skip), frames: count)
                }
            }
        }
        try Task.checkCancellation()
        guard box.reader.status == .completed || written == total else { throw VideoRenderError.unreadableMedia }
        if written < total { try append(nil, frames: Int(total - written)) }
        if box.reader.status == .reading { box.reader.cancelReading() }
        // Returning closes AVAudioFile before the caller installs/opens the WAV.
    }
}

private final class VideoSpeechReaderBox: @unchecked Sendable {
    let reader: AVAssetReader
    let output: AVAssetReaderAudioMixOutput
    init(reader: AVAssetReader, output: AVAssetReaderAudioMixOutput) { self.reader = reader; self.output = output }
}
