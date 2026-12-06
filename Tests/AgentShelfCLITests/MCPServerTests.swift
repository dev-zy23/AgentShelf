import XCTest
import Foundation
import Darwin
@testable import AgentShelfCLI
import AgentShelfMedia

final class MCPServerTests: XCTestCase {
    func testAdvertisesOnlyImplementedProtocolVersions() {
        XCTAssertEqual(MCPServer.supportedVersions, ["2025-11-25", "2025-03-26"])
    }

    func testInitializeRespondsOnRealPipesWhileInputRemainsOpen() async throws {
        let input = Pipe(), output = Pipe()
        let server = MCPServer(tools: [], output: output.fileHandleForWriting) { _, _ in .object([:]) }
        let running = Task { try await server.run(input: input.fileHandleForReading) }
        defer {
            try? input.fileHandleForWriting.close(); running.cancel()
            try? output.fileHandleForWriting.close(); try? output.fileHandleForReading.close()
        }
        let request: MediaJSON = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"), "params": .object([
            "protocolVersion": .string("2025-11-25"), "capabilities": .object([:]), "clientInfo": .object(["name": .string("pipe-test"), "version": .string("1")])
        ])])
        var data = try JSONEncoder().encode(request); data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
        // The input writer intentionally stays open until the response has arrived.
        let descriptor = output.fileHandleForReading.fileDescriptor
        let line = try await Task.detached {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while ContinuousClock.now < deadline {
                var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&event, 1, 100)
                if ready < 0, errno == EINTR { continue }
                if ready > 0 {
                    let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                    guard count > 0 else { throw MediaError.invalid("MCP output closed before initialize response") }
                    result.append(contentsOf: buffer.prefix(count))
                    if result.last == 10 { return result }
                }
            }
            throw MediaError.invalid("MCP pipe initialize blocked waiting for EOF")
        }.value
        let response = try JSONDecoder().decode(MediaJSON.self, from: line)
        XCTAssertEqual(response["result"]?["protocolVersion"], .string("2025-11-25"))
        try input.fileHandleForWriting.close()
        try await running.value
    }

    func testNegotiationToolListingAndMarchBatchCompatibility() async throws {
        let march = try Session(); defer { march.removeFiles() }
        try await march.initialize(version: "2025-03-26")
        try march.send(.array([request(2, "ping"), .object(["jsonrpc": .string("2.0"), "method": .string("notifications/unknown")]), request(3, "tools/list")]))
        let list = try await march.response(3)
        XCTAssertEqual(list["result"]?["tools"]?.array?.count, 2)
        XCTAssertTrue(try march.messages().contains { if case .array = $0 { return true }; return false })
        try await march.stop()

        let latest = try Session(); defer { latest.removeFiles() }
        try await latest.initialize(version: "2026-01-01")
        let initialized = try await latest.response(1)
        XCTAssertEqual(initialized["result"]?["protocolVersion"], .string("2025-11-25"))
        try latest.send(.array([request(2, "ping")]))
        try await latest.wait { try latest.messages().count >= 2 }
        XCTAssertEqual(try latest.messages().last?["error"]?["code"], .number(-32600))
        try await latest.stop()
    }

    func testMalformedUnknownAndDuplicateRequestsAreProtocolErrors() async throws {
        let session = try Session(); defer { session.removeFiles() }
        try await session.initialize()
        try session.send(request(2, "ping")); _ = try await session.response(2)
        try session.send(request(2, "ping"))
        try session.send(request(3, "unknown"))
        try session.send(request(4, "tools/call", ["name": .string("echo"), "arguments": .array([])]))
        try session.send(request(5, "tools/call", ["name": .string("not_real")]))
        try session.raw(Data("{not-json}\n".utf8))
        try await session.wait { try session.messages().count >= 7 }
        let messages = try session.messages()
        XCTAssertEqual(messages.filter { $0["id"] == .number(2) }.last?["error"]?["code"], .number(-32600))
        let unknown = try await session.response(3)
        let malformed = try await session.response(4)
        let unknownTool = try await session.response(5)
        XCTAssertEqual(unknown["error"]?["code"], .number(-32601))
        XCTAssertEqual(malformed["error"]?["code"], .number(-32602))
        XCTAssertEqual(unknownTool["error"]?["code"], .number(-32602))
        XCTAssertEqual(messages.last?["error"]?["code"], .number(-32700))
        try await session.stop()
    }

    func testStructuredSuccessAndRecoverablePartialFailureWithProgress() async throws {
        let session = try Session { name, _ in
            if name == "partial" { throw AgentServiceError.partialFailure(message: "关联冲突，登记结果已保留。", result: .object(["attached": .bool(false), "id": .string("saved-id")])) }
            return .object(["ok": .bool(true)])
        }; defer { session.removeFiles() }
        try await session.initialize()
        try session.send(request(2, "tools/call", ["name": .string("echo"), "_meta": .object(["progressToken": .string("phase")])]))
        let success = try await session.response(2)
        XCTAssertEqual(success["result"]?["structuredContent"]?["ok"], .bool(true))
        XCTAssertEqual(success["result"]?["isError"], .bool(false))
        let phases = try session.messages().filter { $0["method"] == .string("notifications/progress") }
        XCTAssertEqual(phases.map { $0["params"]?["progress"] }, [.number(0), .number(1)])
        try session.send(request(3, "tools/call", ["name": .string("partial")]))
        let failed = try await session.response(3)
        XCTAssertEqual(failed["result"]?["isError"], .bool(true))
        XCTAssertEqual(failed["result"]?["structuredContent"]?["code"], .string("partial_failure"))
        XCTAssertEqual(failed["result"]?["structuredContent"]?["result"]?["attached"], .bool(false))
        let text = try XCTUnwrap(failed["result"]?["content"]?.array?.first?["text"]?.string)
        let decoded = try JSONDecoder().decode(MediaJSON.self, from: Data(text.utf8))
        XCTAssertEqual(decoded, failed["result"]?["structuredContent"])
        try await session.stop()
    }

    func testCancellationStopsOperationAndSuppressesItsLateResponse() async throws {
        let state = OperationState()
        let session = try Session { _, _ in
            await state.start()
            do { try await Task.sleep(for: .seconds(30)); return .object([:]) }
            catch { await state.cancel(); throw error }
        }; defer { session.removeFiles() }
        try await session.initialize()
        try session.send(request(2, "tools/call", ["name": .string("echo")]))
        try await session.wait { await state.started }
        try session.send(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/cancelled"), "params": .object(["requestId": .number(2)])]))
        try session.send(request(3, "ping")); _ = try await session.response(3)
        try await session.wait { await state.cancelled }
        try await session.stop()
        XCTAssertFalse(try session.messages().contains { $0["id"] == .number(2) })
    }

    func testEOFCancelsInFlightOperationAndExitsWithoutExtraOutput() async throws {
        let state = OperationState()
        let session = try Session { _, _ in
            await state.start()
            do { try await Task.sleep(for: .seconds(30)); return .object([:]) }
            catch { await state.cancel(); throw error }
        }; defer { session.removeFiles() }
        try await session.initialize()
        try session.send(request(2, "tools/call", ["name": .string("echo")]))
        try await session.wait { await state.started }
        try await session.stop()
        let cancelled = await state.cancelled
        XCTAssertTrue(cancelled)
        XCTAssertEqual(try session.messages().count, 1)
    }

    func testOversizedLineIsBoundedAndNextLineStillWorks() async throws {
        let session = try Session(); defer { session.removeFiles() }
        var bytes = Data(repeating: 65, count: MCPServer.maximumMessageBytes + 128); bytes.append(10)
        try session.raw(bytes); try session.send(request(1, "ping"))
        let response = try await session.response(1)
        XCTAssertEqual(response["result"], .object([:]))
        XCTAssertEqual(try session.messages().first?["error"]?["code"], .number(-32700))
        try await session.stop()
    }

    private func request(_ id: Int, _ method: String, _ params: [String: MediaJSON] = [:]) -> MediaJSON {
        .object(["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method), "params": .object(params)])
    }
}

private actor OperationState {
    var started = false
    var cancelled = false
    func start() { started = true }
    func cancel() { cancelled = true }
}

private final class Session: @unchecked Sendable {
    private let folder: URL
    private let outputURL: URL
    private let output: FileHandle
    private let pipe = Pipe()
    private let running: Task<Void, Error>
    init(invoke: @escaping MCPServer.Invoke = { _, _ in .object([:]) }) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        outputURL = folder.appendingPathComponent("stdout.jsonl")
        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        output = try FileHandle(forWritingTo: outputURL)
        let schema: MediaJSON = .object(["type": .string("object")])
        let server = MCPServer(tools: [AgentToolDefinition(name: "echo", description: "test", inputSchema: schema), AgentToolDefinition(name: "partial", description: "test", inputSchema: schema)], output: output, invoke: invoke)
        let input = pipe.fileHandleForReading
        running = Task { try await server.run(input: input) }
    }
    func initialize(version: String = "2025-11-25") async throws {
        try send(.object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"), "params": .object([
            "protocolVersion": .string(version), "capabilities": .object([:]), "clientInfo": .object(["name": .string("tests"), "version": .string("1")])
        ])]))
        _ = try await response(1)
        try send(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/initialized")]))
    }
    func raw(_ data: Data) throws { try pipe.fileHandleForWriting.write(contentsOf: data) }
    func send(_ value: MediaJSON) throws { var bytes = try JSONEncoder().encode(value); bytes.append(10); try raw(bytes) }
    func messages() throws -> [MediaJSON] {
        try Data(contentsOf: outputURL).split(separator: 10).map { try JSONDecoder().decode(MediaJSON.self, from: Data($0)) }
    }
    func flattened() throws -> [MediaJSON] { try messages().flatMap { $0.array ?? [$0] } }
    func response(_ id: Int) async throws -> MediaJSON {
        try await wait { try self.flattened().contains { $0["id"] == .number(Double(id)) } }
        return try XCTUnwrap(flattened().first { $0["id"] == .number(Double(id)) })
    }
    func wait(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(try await condition()) {
            guard ContinuousClock.now < deadline else { throw MediaError.invalid("MCP fixture did not reach expected state") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func stop() async throws {
        try? pipe.fileHandleForWriting.close()
        try await running.value
        try? output.close()
    }
    func removeFiles() { try? pipe.fileHandleForWriting.close(); running.cancel(); try? output.close(); try? FileManager.default.removeItem(at: folder) }
}

private extension MediaJSON {
    subscript(_ key: String) -> MediaJSON? { if case .object(let fields) = self { return fields[key] }; return nil }
    var array: [MediaJSON]? { if case .array(let values) = self { return values }; return nil }
    var string: String? { if case .string(let value) = self { return value }; return nil }
}
