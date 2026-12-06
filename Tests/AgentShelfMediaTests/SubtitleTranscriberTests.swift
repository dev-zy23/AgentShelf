// SPDX-License-Identifier: GPL-3.0-only
import XCTest
import Foundation
import Darwin
@testable import AgentShelfMedia

final class SubtitleTranscriberTests: XCTestCase {
    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfASRTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func wave(in root: URL) throws -> URL {
        var data = Data()
        func ascii(_ value: String) { data.append(contentsOf: value.utf8) }
        func u16(_ value: UInt16) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32) { var little = value.littleEndian; withUnsafeBytes(of: &little) { data.append(contentsOf: $0) } }
        let bytes: UInt32 = 17_640 // 0.1 s, 44.1 kHz stereo PCM.
        ascii("RIFF"); u32(bytes + 36); ascii("WAVEfmt "); u32(16); u16(1); u16(2)
        u32(44_100); u32(176_400); u16(4); u16(16); ascii("data"); u32(bytes)
        data.append(Data(repeating: 0, count: Int(bytes)))
        let url = root.appendingPathComponent("original 中文.wav"); try data.write(to: url); return url
    }
    private func engine(in root: URL, behavior: String) throws -> URL {
        let url = root.appendingPathComponent("whisper-cli")
        let script = """
        #!/bin/sh
        asr_wave=''
        asr_output=''
        asr_language=''
        while [ "$#" -gt 0 ]; do
          case "$1" in
            -f) shift; asr_wave="$1" ;;
            -of) shift; asr_output="$1" ;;
            -l) shift; asr_language="$1" ;;
          esac
          shift
        done
        [ "$asr_language" = 'zh' ] || exit 81
        [ -f "$asr_wave" ] || exit 82
        /bin/cp "$asr_wave" "${0%/*}/captured.wav"
        \(behavior)
        """
        try Data(script.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
    private func model(in root: URL) throws -> URL {
        let url = root.appendingPathComponent("ggml-small.bin"); try Data([1,2,3]).write(to: url); return url
    }
    private func read32(_ bytes: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(bytes[offset + $1]) << UInt32(8 * $1) }
    }
    private func read16(_ bytes: Data, _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    func testSRTChineseMultilineBOMCRLFAndWhitespaceArePreserved() throws {
        let raw = "\u{FEFF}1\r\n00:00:01,250 --> 00:00:04,005\r\n  第一行，保留缩进\r\n第二行 ☀️  \r\n\r\n2\r\n01:02:03,004 --> 01:02:05,006\r\n小时级时间\r\n"
        let cues = try SubtitleSRT.parse(raw)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].start, 1.25, accuracy: 0.0001)
        XCTAssertEqual(cues[0].end, 4.005, accuracy: 0.0001)
        XCTAssertEqual(cues[0].text, "  第一行，保留缩进\n第二行 ☀️  ")
        XCTAssertEqual(cues[1].start, 3723.004, accuracy: 0.0001)
        let encoded = try SubtitleSRT.encode(cues)
        XCTAssertTrue(encoded.contains("01:02:03,004 --> 01:02:05,006"))
        let roundTrip = try SubtitleSRT.parse(encoded)
        XCTAssertEqual(roundTrip.map(\.text), cues.map(\.text))
        XCTAssertEqual(roundTrip.map(\.start), cues.map(\.start))
    }

    func testSRTRejectsBrokenTimesAndAmbiguousEmptyParagraphs() throws {
        for raw in ["1\n00:70:00,000 --> 00:71:00,000\ntext", "1\n00:00:02,000 --> 00:00:01,000\ntext", "1\n00:00:00,000 --> 00:00:01,000\n", "1\nnot a timestamp\ntext"] {
            XCTAssertThrowsError(try SubtitleSRT.parse(raw))
        }
        XCTAssertThrowsError(try SubtitleSRT.encode([TranscriptCue(start: -.infinity, end: 1, text: "中文")]))
        XCTAssertThrowsError(try SubtitleSRT.encode([TranscriptCue(start: 0, end: 1, text: "段落一\n\n段落二")]))
        XCTAssertThrowsError(try SubtitleSRT.encode([TranscriptCue(start: 0.0001, end: 0.0002, text: "不足毫秒")]))
        XCTAssertEqual(try SubtitleSRT.parse("\n\n"), [])
        XCTAssertEqual(try SubtitleSRT.encode([]), "")
    }

    func testSRTFileRoundTripDoesNotAlterImportedFile() throws {
        let root = try workspace(), original = root.appendingPathComponent("import.srt"), exported = root.appendingPathComponent("export.srt")
        let source = Data("1\n00:00:00,000 --> 00:00:01,500\n中文\n第二行\n".utf8)
        try source.write(to: original)
        let cues = try SubtitleSRT.read(from: original)
        try SubtitleSRT.write(cues, to: exported)
        XCTAssertEqual(try Data(contentsOf: original), source)
        XCTAssertEqual(try SubtitleSRT.read(from: exported).map(\.text), ["中文\n第二行"])
    }

    func testNativeExtractionAndFakeEngineReceiveReal16kMonoPCMAndChineseArguments() async throws {
        let root = try workspace(), input = try wave(in: root), model = try model(in: root)
        let original = try Data(contentsOf: input)
        let binary = try engine(in: root, behavior: """
        printf 'whisper_print_progress_callback: progress = 50%%\\n' >&2
        printf '1\\n00:00:00,000 --> 00:00:00,090\\n中文识别结果\\n第二行\\n' > "$asr_output.srt"
        """)
        let result = try await SubtitleTranscriber(binaryURL: binary, modelURL: model).transcribe(mediaURL: input)
        XCTAssertEqual(result.map(\.text), ["中文识别结果\n第二行"])
        let captured = try Data(contentsOf: root.appendingPathComponent("captured.wav"))
        XCTAssertEqual(String(decoding: captured.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(read32(captured, 24), 16_000)
        XCTAssertEqual(read16(captured, 22), 1)
        XCTAssertEqual(read16(captured, 34), 16)
        XCTAssertEqual(Int(read32(captured, 40)), captured.count - 44)
        XCTAssertGreaterThan(captured.count, 100)
        XCTAssertLessThan(captured.count, 5_000)
        XCTAssertEqual(try Data(contentsOf: input), original)
    }

    func testUnconfiguredEngineOrEnglishModelFailsWithoutRunningAnyProcess() async throws {
        let root = try workspace(), input = try wave(in: root), model = try model(in: root)
        do {
            _ = try await SubtitleTranscriber(binaryURL: root.appendingPathComponent("missing"), modelURL: model).transcribe(mediaURL: input)
            XCTFail()
        } catch { XCTAssertEqual(error as? SubtitleError, .missingEngine) }
        let binary = try engine(in: root, behavior: "exit 0")
        let english = root.appendingPathComponent("ggml-small.en.bin"); try Data([1]).write(to: english)
        do { _ = try await SubtitleTranscriber(binaryURL: binary, modelURL: english).transcribe(mediaURL: input); XCTFail() }
        catch { XCTAssertEqual(error as? SubtitleError, .missingModel) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("captured.wav").path))
    }

    func testEngineDiagnosticsAreBoundedAndZeroExitStillNeedsAnOutputFile() async throws {
        let root = try workspace(), input = try wave(in: root), model = try model(in: root)
        let binary = try engine(in: root, behavior: """
        asr_i=0
        while [ "$asr_i" -lt 5000 ]; do printf 'bounded diagnostic payload\\n' >&2; asr_i=$((asr_i+1)); done
        printf 'final failure reason\\n' >&2
        exit 7
        """)
        do { _ = try await SubtitleTranscriber(binaryURL: binary, modelURL: model).transcribe(mediaURL: input); XCTFail() }
        catch {
            guard let subtitleError = error as? SubtitleError, case .engineFailed(let code, let detail) = subtitleError else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertEqual(code, 7); XCTAssertLessThanOrEqual(detail.count, 4000)
            XCTAssertTrue(detail.contains("final failure reason"))
        }
        _ = try engine(in: root, behavior: "exit 0")
        do { _ = try await SubtitleTranscriber(binaryURL: binary, modelURL: model).transcribe(mediaURL: input); XCTFail() }
        catch { XCTAssertEqual(error as? SubtitleError, .missingOutput) }
    }

    func testConcurrentCancellationWaitsForTERMResistantChildToExit() async throws {
        let root = try workspace(), input = try wave(in: root), model = try model(in: root)
        let binary = try engine(in: root, behavior: """
        trap '' TERM
        printf '%s' "$$" > "${0%/*}/pid"
        while :; do :; done
        """)
        let transcriber = SubtitleTranscriber(binaryURL: binary, modelURL: model, timeout: 10)
        let running = Task { try await transcriber.transcribe(mediaURL: input) }
        let pidFile = root.appendingPathComponent("pid"), deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: pidFile.path), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        guard let raw = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(raw) else {
            await transcriber.cancel(); return XCTFail("Fake process never reached its TERM-ready state")
        }
        let start = Date()
        async let first: Void = transcriber.cancel()
        async let second: Void = transcriber.cancel()
        _ = await (first, second)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.2)
        XCTAssertEqual(kill(pid, 0), -1)
        XCTAssertEqual(errno, ESRCH)
        do { _ = try await running.value; XCTFail() }
        catch { XCTAssertEqual(error as? SubtitleError, .cancelled) }
    }

    func testTimeoutTerminatesAndReapsEngine() async throws {
        let root = try workspace(), input = try wave(in: root), model = try model(in: root)
        let binary = try engine(in: root, behavior: """
        trap '' TERM
        printf '%s' "$$" > "${0%/*}/pid"
        while :; do :; done
        """)
        do {
            _ = try await SubtitleTranscriber(binaryURL: binary, modelURL: model, timeout: 0.2).transcribe(mediaURL: input)
            XCTFail()
        } catch { XCTAssertEqual(error as? SubtitleError, .timeout) }
        if let raw = try? String(contentsOf: root.appendingPathComponent("pid"), encoding: .utf8), let pid = Int32(raw) {
            XCTAssertEqual(kill(pid, 0), -1); XCTAssertEqual(errno, ESRCH)
        }
    }
}
