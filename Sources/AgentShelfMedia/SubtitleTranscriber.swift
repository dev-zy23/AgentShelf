// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AVFoundation
import CoreMedia
import AudioToolbox
import Darwin

public struct TranscriptCue: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var start: Double
    public var end: Double
    public var text: String
    public init(id: String = UUID().uuidString, start: Double, end: Double, text: String) {
        self.id = id; self.start = start; self.end = end; self.text = text
    }
}

public enum SubtitleError: Error, LocalizedError, Sendable, Equatable {
    case invalidSRT(Int), invalidCue, missingEngine, missingModel, noAudio, unsupportedInput
    case busy, timeout, cancelled, engineFailed(Int32, String), missingOutput
    public var errorDescription: String? {
        switch self {
        case .invalidSRT(let line): return "SRT 第 \(line) 行附近格式无效，请检查序号、时间码与字幕分段。"
        case .invalidCue: return "字幕需要有效的起止时间和非空文字；每条内部不能包含空白分段。"
        case .missingEngine: return "请先选择已安装的 whisper-cli 可执行文件；应用不会自动安装或下载。"
        case .missingModel: return "请选择本机已下载的多语言 Whisper 模型；英文专用 .en 模型不能识别中文。"
        case .noAudio: return "此素材没有可读取的音轨，请选择含声音的视频或音频。"
        case .unsupportedInput: return "无法将此本机音视频转换为识别用音频，请检查格式与文件权限。"
        case .busy: return "已有字幕识别任务，请等待或先取消。"
        case .timeout: return "字幕识别已达到等待上限并停止；可以缩短素材后重试。"
        case .cancelled: return "已取消字幕识别，已有字幕和原件保持不变。"
        case .engineFailed(let code, let detail): return "本机识别引擎退出（\(code)）。" + (detail.isEmpty ? "" : "\n" + detail)
        case .missingOutput: return "识别引擎未生成有效字幕，请检查多语言模型与引擎版本。"
        }
    }
}

public enum SubtitleSRT {
    public static let maximumBytes = 8 * 1024 * 1024
    public static func parse(_ raw: String) throws -> [TranscriptCue] {
        guard raw.utf8.count <= maximumBytes else { throw SubtitleError.invalidSRT(1) }
        var value = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if value.hasPrefix("\u{FEFF}") { value.removeFirst() }
        let lines = value.components(separatedBy: "\n")
        let expression = try NSRegularExpression(pattern: #"^\s*(\d{2,}):([0-5]\d):([0-5]\d)[,.](\d{3})\s+-->\s+(\d{2,}):([0-5]\d):([0-5]\d)[,.](\d{3})(?:\s+[^\r\n]*)?$"#)
        var result: [TranscriptCue] = [], cursor = 0
        func isBlank(_ line: String) -> Bool { line.trimmingCharacters(in: .whitespaces).isEmpty }
        while cursor < lines.count {
            while cursor < lines.count, isBlank(lines[cursor]) { cursor += 1 }
            if cursor == lines.count { break }
            if !lines[cursor].isEmpty, lines[cursor].allSatisfy({ $0.isNumber }) { cursor += 1 }
            guard cursor < lines.count else { throw SubtitleError.invalidSRT(cursor) }
            let lineNumber = cursor + 1, timing = lines[cursor]
            guard let match = expression.firstMatch(in: timing, range: NSRange(timing.startIndex..., in: timing)) else {
                throw SubtitleError.invalidSRT(lineNumber)
            }
            func timestamp(_ first: Int) throws -> Double {
                var parts: [Double] = []
                for index in first..<(first + 4) {
                    guard let range = Range(match.range(at: index), in: timing), let number = Double(timing[range]) else {
                        throw SubtitleError.invalidSRT(lineNumber)
                    }
                    parts.append(number)
                }
                return parts[0] * 3600 + parts[1] * 60 + parts[2] + parts[3] / 1000
            }
            let start = try timestamp(1), end = try timestamp(5)
            guard start.isFinite, end.isFinite, start >= 0, end > start, end < 1e12 else { throw SubtitleError.invalidSRT(lineNumber) }
            cursor += 1; var text: [String] = []
            while cursor < lines.count, !isBlank(lines[cursor]) { text.append(lines[cursor]); cursor += 1 }
            guard !text.isEmpty else { throw SubtitleError.invalidSRT(lineNumber) }
            result.append(TranscriptCue(start: start, end: end, text: text.joined(separator: "\n")))
        }
        return result
    }
    public static func encode(_ cues: [TranscriptCue]) throws -> String {
        func time(_ value: Double) throws -> String {
            guard value.isFinite, value >= 0, value < 1e12 else { throw SubtitleError.invalidCue }
            let milliseconds = Int64((value * 1000).rounded())
            return String(format: "%02lld:%02lld:%02lld,%03lld", milliseconds / 3_600_000,
                          (milliseconds / 60_000) % 60, (milliseconds / 1000) % 60, milliseconds % 1000)
        }
        let sections = try cues.enumerated().map { index, cue -> String in
            let text = cue.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            guard cue.start.isFinite, cue.end.isFinite, cue.start >= 0, cue.end > cue.start,
                  (cue.end * 1000).rounded() > (cue.start * 1000).rounded(),
                  !text.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
                throw SubtitleError.invalidCue
            }
            return "\(index + 1)\n\(try time(cue.start)) --> \(try time(cue.end))\n\(text)"
        }
        let result = sections.isEmpty ? "" : sections.joined(separator: "\n\n") + "\n"
        guard result.utf8.count <= maximumBytes else { throw SubtitleError.invalidCue }
        return result
    }
    public static func read(from url: URL) throws -> [TranscriptCue] {
        let data = try MediaFiles.read(url, limit: maximumBytes)
        guard let text = String(data: data, encoding: .utf8) else { throw SubtitleError.invalidSRT(1) }
        return try parse(text)
    }
    public static func write(_ cues: [TranscriptCue], to url: URL) throws {
        try MediaFiles.atomicWrite(Data(encode(cues).utf8), to: url)
    }
}

public struct SubtitleTranscriptionProgress: Sendable, Equatable {
    public enum Stage: String, Sendable { case extractingAudio, recognizing, readingSubtitles }
    public let stage: Stage
    public let fractionCompleted: Double?
    public init(stage: Stage, fractionCompleted: Double? = nil) {
        self.stage = stage; self.fractionCompleted = fractionCompleted
    }
}

/// Calls only an explicitly configured local whisper.cpp CLI and model.
/// Native extraction is streaming 16 kHz / mono / signed 16-bit PCM WAV.
public actor SubtitleTranscriber {
    private let binaryURL: URL
    private let modelURL: URL
    private let timeout: TimeInterval
    private var active: (UUID, SubtitleOperation, Task<[TranscriptCue], Error>)?
    public init(binaryURL: URL, modelURL: URL, timeout: TimeInterval = 600) {
        self.binaryURL = binaryURL.resolvingSymlinksInPath(); self.modelURL = modelURL.resolvingSymlinksInPath()
        self.timeout = timeout.isFinite ? min(3600, max(0.05, timeout)) : 600
    }
    public func transcribe(mediaURL: URL,
        progress: @escaping @Sendable (SubtitleTranscriptionProgress) -> Void = { _ in }) async throws -> [TranscriptCue] {
        guard active == nil else { throw SubtitleError.busy }
        guard binaryURL.isFileURL, (try? binaryURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              FileManager.default.isExecutableFile(atPath: binaryURL.path) else { throw SubtitleError.missingEngine }
        guard modelURL.isFileURL, (try? modelURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              FileManager.default.isReadableFile(atPath: modelURL.path), !modelURL.lastPathComponent.lowercased().contains(".en.") else { throw SubtitleError.missingModel }
        guard mediaURL.isFileURL, (try? mediaURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
            throw SubtitleError.unsupportedInput
        }
        let token = UUID(), control = SubtitleOperation(timeout: timeout)
        let binary = binaryURL, model = modelURL
        let worker = Task.detached(priority: .userInitiated) {
            try await Self.perform(mediaURL: mediaURL, binary: binary, model: model, control: control, progress: progress)
        }
        active = (token, control, worker)
        defer { if active?.0 == token { active = nil } }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: {
            control.stop(); worker.cancel()
        })
    }
    public func cancel() async {
        guard let operation = active else { return }
        operation.1.stop(); operation.2.cancel()
        _ = try? await operation.2.value
        if active?.0 == operation.0 { active = nil }
    }

    private static func perform(mediaURL: URL, binary: URL, model: URL, control: SubtitleOperation,
        progress: @escaping @Sendable (SubtitleTranscriptionProgress) -> Void) async throws -> [TranscriptCue] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfASR-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try control.check()
            progress(.init(stage: .extractingAudio, fractionCompleted: 0))
            let wave = folder.appendingPathComponent("audio.wav")
            try await extractWave(from: mediaURL, to: wave, control: control, progress: progress)
            try control.check()
            progress(.init(stage: .recognizing))
            let output = folder.appendingPathComponent("transcript")
            // Official whisper.cpp examples/cli/cli.cpp: -m/-f/-l/-osrt/-of/-pp.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try run(binary: binary, model: model, wave: wave, output: output, control: control, progress: progress)
                        continuation.resume()
                    } catch { continuation.resume(throwing: error) }
                }
            }
            try control.check(); progress(.init(stage: .readingSubtitles))
            let resultURL = output.appendingPathExtension("srt")
            guard FileManager.default.fileExists(atPath: resultURL.path) else { throw SubtitleError.missingOutput }
            let cues = try SubtitleSRT.read(from: resultURL)
            try control.check(); progress(.init(stage: .readingSubtitles, fractionCompleted: 1))
            return cues
        } catch is CancellationError { throw control.stopReason ?? SubtitleError.cancelled }
    }

    private static func extractWave(from source: URL, to target: URL, control: SubtitleOperation,
        progress: @escaping @Sendable (SubtitleTranscriptionProgress) -> Void) async throws {
        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        try control.check()
        guard let track = tracks.first else { throw SubtitleError.noAudio }
        let duration = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw SubtitleError.unsupportedInput }
        reader.add(output); control.reader(reader)
        defer { reader.cancelReading(); control.reader(nil) }
        guard reader.startReading() else { throw reader.error ?? SubtitleError.unsupportedInput }
        guard FileManager.default.createFile(atPath: target.path, contents: waveHeader(bytes: 0), attributes: [.posixPermissions: 0o600]) else { throw MediaError.disk }
        let file = try FileHandle(forWritingTo: target); defer { try? file.close() }
        try file.seekToEnd(); var bytes = 0, lastReported = -1
        while let sample = output.copyNextSampleBuffer() {
            try control.check()
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw SubtitleError.unsupportedInput }
            let count = CMBlockBufferGetDataLength(block)
            guard count >= 0, bytes + count <= Int(UInt32.max) - 36 else { throw SubtitleError.unsupportedInput }
            if count == 0 { continue }
            var data = Data(count: count)
            let status = data.withUnsafeMutableBytes { buffer in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: buffer.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { throw SubtitleError.unsupportedInput }
            try file.write(contentsOf: data); bytes += count
            let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if duration.isFinite, duration > 0, seconds.isFinite {
                let percent = Int(min(1, max(0, seconds / duration)) * 100)
                if percent >= lastReported + 2 { lastReported = percent; progress(.init(stage: .extractingAudio, fractionCompleted: Double(percent) / 100)) }
            }
        }
        try control.check()
        guard reader.status == .completed, bytes > 0 else { throw reader.error ?? SubtitleError.unsupportedInput }
        try file.seek(toOffset: 0); try file.write(contentsOf: waveHeader(bytes: UInt32(bytes)))
        try file.synchronize()
        progress(.init(stage: .extractingAudio, fractionCompleted: 1))
    }

    private static func waveHeader(bytes: UInt32) -> Data {
        var data = Data()
        func string(_ text: String) { data.append(contentsOf: text.utf8) }
        func u16(_ value: UInt16) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of: &value) { data.append(contentsOf: $0) } }
        string("RIFF"); u32(bytes + 36); string("WAVEfmt "); u32(16); u16(1); u16(1)
        u32(16_000); u32(32_000); u16(2); u16(16); string("data"); u32(bytes)
        return data
    }

    private static func run(binary: URL, model: URL, wave: URL, output: URL, control: SubtitleOperation,
        progress: @escaping @Sendable (SubtitleTranscriptionProgress) -> Void) throws {
        let process = Process(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = binary
        process.arguments = ["-m", model.path, "-f", wave.path, "-l", "zh", "-osrt", "-of", output.path, "-pp"]
        process.currentDirectoryURL = wave.deletingLastPathComponent()
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8", "TMPDIR": wave.deletingLastPathComponent().path]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = stdout; process.standardError = stderr
        let handles = [stdout.fileHandleForReading, stderr.fileHandleForReading]
        for handle in handles { _ = fcntl(handle.fileDescriptor, F_SETFL, O_NONBLOCK) }
        defer {
            for handle in handles { try? handle.close() }
            try? stdout.fileHandleForWriting.close(); try? stderr.fileHandleForWriting.close()
            control.process(nil)
        }
        try control.launch(process)
        var diagnostic = Data(), lineBuffer = "", lastPercent = -1
        let pattern = try NSRegularExpression(pattern: #"progress\s*=\s*(\d{1,3})\s*%"#)
        func drain() {
            for handle in handles {
                for _ in 0..<64 {
                    control.enforceDeadline()
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
                    guard count > 0 else { break }
                    diagnostic.append(contentsOf: buffer.prefix(count))
                    if diagnostic.count > 32_768 { diagnostic.removeFirst(diagnostic.count - 32_768) }
                    lineBuffer += String(decoding: buffer.prefix(count), as: UTF8.self)
                    if lineBuffer.utf8.count > 8192 { lineBuffer = String(lineBuffer.suffix(4096)) }
                    for match in pattern.matches(in: lineBuffer, range: NSRange(lineBuffer.startIndex..., in: lineBuffer)) {
                        if let range = Range(match.range(at: 1), in: lineBuffer), let percent = Int(lineBuffer[range]),
                           percent <= 100, percent > lastPercent {
                            lastPercent = percent; progress(.init(stage: .recognizing, fractionCompleted: Double(percent) / 100))
                        }
                    }
                    if let newline = lineBuffer.lastIndex(of: "\n") { lineBuffer = String(lineBuffer[lineBuffer.index(after: newline)...]) }
                }
            }
        }
        while process.isRunning {
            control.enforceDeadline(); drain(); usleep(20_000)
        }
        process.waitUntilExit(); drain()
        try control.check()
        guard process.terminationStatus == 0 else {
            throw SubtitleError.engineFailed(process.terminationStatus, String(String(decoding: diagnostic, as: UTF8.self).suffix(4000)))
        }
    }
}

private final class SubtitleOperation: @unchecked Sendable {
    private let lock = NSLock()
    private let deadline: Date
    private var reason: SubtitleError?
    private var child: Process?
    private var audioReader: AVAssetReader?
    init(timeout: TimeInterval) { deadline = Date().addingTimeInterval(timeout) }
    var stopReason: SubtitleError? { lock.lock(); defer { lock.unlock() }; return reason }
    func enforceDeadline() { if Date() >= deadline { stop(timedOut: true) } }
    func check() throws {
        enforceDeadline()
        if let reason = stopReason { throw reason }
        try Task.checkCancellation()
    }
    func reader(_ reader: AVAssetReader?) {
        lock.lock(); audioReader = reader; let stopped = reason != nil; lock.unlock()
        if stopped { reader?.cancelReading() }
    }
    func process(_ process: Process?) { lock.lock(); child = process; lock.unlock() }
    func launch(_ process: Process) throws {
        try check(); lock.lock(); defer { lock.unlock() }
        if let reason { throw reason }
        child = process
        try process.run()
    }
    func stop(timedOut: Bool = false) {
        lock.lock()
        guard reason == nil else { lock.unlock(); return }
        reason = timedOut ? .timeout : .cancelled
        let process = child, reader = audioReader; lock.unlock()
        reader?.cancelReading()
        guard let process, process.isRunning else { return }
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
