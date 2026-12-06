import Foundation
import Darwin
import AgentShelfCore
import AgentShelfMedia

/// Local stdio only: no listener, shell, authentication proxy or diagnostic text on stdout.
actor MCPServer {
    static let supportedVersions = ["2025-11-25", "2025-03-26"]
    static let maximumMessageBytes = 4 * 1024 * 1024
    typealias Invoke = @Sendable (String, MediaJSON) async throws -> MediaJSON
    private let definitions: [AgentToolDefinition]
    private let invoke: Invoke
    private let writer: MCPWriter
    private var version: String?
    private var initialized = false
    private var closing = false
    private var usedIDs = Set<String>()
    private var pending: [String: Task<Void, Never>] = [:]
    private var cancelled = Set<String>()
    private var progressTokens = Set<String>()

    init(gateway: AgentGateway = AgentGateway(), output: FileHandle = .standardOutput) {
        definitions = AgentGateway.tools(); writer = MCPWriter(output)
        invoke = { try await gateway.invoke($0, arguments: $1, transport: "mcp") }
    }
    init(tools: [AgentToolDefinition], output: FileHandle, invoke: @escaping Invoke) {
        definitions = tools; writer = MCPWriter(output); self.invoke = invoke
    }

    nonisolated func run(input: FileHandle = .standardInput) async throws {
        let reader = Task.detached {
                do {
                var buffer = Data(); var discarding = false
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                let descriptor = input.fileDescriptor
                while !Task.isCancelled {
                    // Foundation's read(upToCount:) may wait to fill a pipe buffer. A single
                    // POSIX read returns available bytes, so initialize works before EOF.
                    var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&event, 1, 250)
                    if ready < 0, errno == EINTR { continue }
                    guard ready >= 0 else { throw MediaError.disk }
                    if ready == 0 { continue }
                    if Task.isCancelled { break }
                    let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else { throw MediaError.disk }
                    if count == 0 { break }
                    for byte in chunk.prefix(count) {
                        if byte == 10 {
                            if !discarding {
                                if buffer.last == 13 { buffer.removeLast() }
                                await self.receive(buffer)
                            }
                            buffer.removeAll(keepingCapacity: true); discarding = false
                        } else if !discarding {
                            buffer.append(byte)
                            if buffer.count > Self.maximumMessageBytes {
                                buffer.removeAll(keepingCapacity: true); discarding = true
                                await self.parseError("消息超过 4 MiB 限制。")
                            }
                        }
                    }
                }
                if !buffer.isEmpty, !discarding { await self.parseError("stdio 消息必须以换行结束。") }
                await self.finish()
                } catch {
                    await self.finish()
                    throw error
                }
            }
        try await withTaskCancellationHandler {
            try await reader.value
        } onCancel: { reader.cancel() }
    }

    private func receive(_ data: Data) async {
        guard !closing else { return }
        let value: MediaJSON
        do { value = try JSONDecoder().decode(MediaJSON.self, from: data) }
        catch { await parseError("无效的 JSON 消息。"); return }
        if case .array(let values) = value {
            // Receiving batches is required by the March specification and removed in later versions.
            let initializesMarch = values.contains { item in
                guard case .object(let object) = item, object["method"] == .string("initialize"),
                      case .object(let params) = object["params"] else { return false }
                return params["protocolVersion"] == .string("2025-03-26")
            }
            guard version == "2025-03-26" || (version == nil && initializesMarch), !values.isEmpty, values.count <= 128 else {
                await writer.send(Self.error(id: .null, code: -32600, message: "当前协议不接受此批量请求。")); return
            }
            let count = values.filter { item in
                guard case .object(let object) = item, case .string = object["method"], object["jsonrpc"] == .string("2.0") else { return true }
                return object["id"] != nil
            }.count
            let batch = MCPBatchResponder(count: count, writer: writer)
            for item in values { await handle(item, respond: { await batch.receive($0) }) }
        } else { await handle(value, respond: { [writer] value in if let value { await writer.send(value) } }) }
    }

    private func handle(_ value: MediaJSON, respond: @escaping @Sendable (MediaJSON?) async -> Void) async {
        guard case .object(let object) = value, object["jsonrpc"] == .string("2.0"),
              case .string(let method) = object["method"] else {
            await respond(Self.error(id: .null, code: -32600, message: "无效的 JSON-RPC 请求。")); return
        }
        let params: [String: MediaJSON]
        if let value = object["params"] {
            guard case .object(let parsed) = value else {
                if let id = object["id"] { await respond(Self.error(id: Self.requestID(id) == nil ? .null : id, code: -32602, message: "params 必须是对象。")) }
                return
            }; params = parsed
        } else { params = [:] }
        guard let id = object["id"] else {
            if method == "notifications/initialized", version != nil { initialized = true }
            else if method == "notifications/cancelled", let raw = params["requestId"], let key = Self.requestID(raw), let task = pending[key] {
                cancelled.insert(key); task.cancel()
            }
            return
        }
        guard let key = Self.requestID(id) else { await respond(Self.error(id: .null, code: -32600, message: "请求 ID 必须是字符串或安全整数。")); return }
        guard !usedIDs.contains(key) else { await respond(Self.error(id: id, code: -32600, message: "请求 ID 已在此会话使用。")); return }
        guard usedIDs.count < 100_000 else { await respond(Self.error(id: id, code: -32000, message: "会话请求数已达上限，请重新连接。")); return }
        usedIDs.insert(key)
        switch method {
        case "ping": await respond(Self.result(id: id, .object([:])))
        case "initialize":
            guard version == nil, case .string(let requested) = params["protocolVersion"],
                  case .object = params["capabilities"], case .object(let client) = params["clientInfo"],
                  case .string = client["name"], case .string = client["version"] else {
                await respond(Self.error(id: id, code: -32602, message: "初始化参数无效，或已初始化。")); return
            }
            let negotiated = Self.supportedVersions.contains(requested) ? requested : Self.supportedVersions[0]
            version = negotiated
            await respond(Self.result(id: id, .object([
                "protocolVersion": .string(negotiated), "capabilities": .object(["tools": .object([:])]),
                "serverInfo": .object(["name": .string("agentshelf"), "version": .string(ProductInfo.version)])
            ])))
        case "tools/list":
            guard initialized else { await respond(Self.error(id: id, code: -32002, message: "请先完成 initialize 和 notifications/initialized。")); return }
            guard params["cursor"] == nil else { await respond(Self.error(id: id, code: -32602, message: "工具清单已完整返回，不接受 cursor。")); return }
            do { await respond(Self.result(id: id, .object(["tools": try MediaJSON(definitions)]))) }
            catch { await respond(Self.error(id: id, code: -32603, message: "无法编码工具清单。")) }
        case "tools/call":
            guard initialized else { await respond(Self.error(id: id, code: -32002, message: "请先完成初始化。")); return }
            guard case .string(let name) = params["name"], definitions.contains(where: { $0.name == name }), params["task"] == nil else {
                await respond(Self.error(id: id, code: -32602, message: "工具不存在或请求了不支持的任务模式。")); return
            }
            let arguments = params["arguments"] ?? .object([:])
            guard case .object = arguments else { await respond(Self.error(id: id, code: -32602, message: "arguments 必须是对象。")); return }
            guard pending.count < 8 else { await respond(Self.error(id: id, code: -32000, message: "同时执行的工具已达 8 个，请等待现有请求完成。")); return }
            var token: MediaJSON?
            if let meta = params["_meta"] {
                guard case .object(let metadata) = meta else { await respond(Self.error(id: id, code: -32602, message: "_meta 必须是对象。")); return }
                if let value = metadata["progressToken"] {
                    guard let tokenKey = Self.requestID(value), !progressTokens.contains(tokenKey) else {
                        await respond(Self.error(id: id, code: -32602, message: "progressToken 无效或正在使用。")); return
                    }
                    token = value; progressTokens.insert(tokenKey)
                }
            }
            let progressToken = token
            pending[key] = Task {
                if let progressToken { await self.progress(progressToken, value: 0, message: "正在执行工具。") }
                let response: MediaJSON
                do {
                    let output = try await invoke(name, arguments)
                    response = Self.result(id: id, try self.toolResult(output, isError: false))
                } catch {
                    let failure = AgentFailure(error)
                    let payload = (try? MediaJSON(failure)) ?? .object(["code": .string("operation_failed"), "message": .string("操作失败。")])
                    response = Self.result(id: id, (try? self.toolResult(payload, isError: true)) ?? .object(["isError": .bool(true), "content": .array([])]))
                }
                await self.complete(key: key, response: response, token: progressToken, respond: respond)
            }
        default: await respond(Self.error(id: id, code: -32601, message: "未实现此方法。"))
        }
    }
    private func toolResult(_ value: MediaJSON, isError: Bool) throws -> MediaJSON {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= Self.maximumMessageBytes else { throw MediaError.invalid("工具结果超过 4 MiB，请通过文件导出读取。") }
        var result: [String: MediaJSON] = ["content": .array([.object(["type": .string("text"), "text": .string(String(decoding: bytes, as: UTF8.self))])]), "isError": .bool(isError)]
        if version == "2025-11-25" {
            if case .object = value { result["structuredContent"] = value }
            else { result["structuredContent"] = .object(["result": value]) }
        }
        return .object(result)
    }
    private func complete(key: String, response: MediaJSON, token: MediaJSON?, respond: @escaping @Sendable (MediaJSON?) async -> Void) async {
        pending.removeValue(forKey: key)
        let suppressed = cancelled.remove(key) != nil || closing
        if let token {
            if !suppressed { await progress(token, value: 1, message: "工具处理结束。") }
            if let key = Self.requestID(token) { progressTokens.remove(key) }
        }
        await respond(suppressed ? nil : response)
    }
    private func progress(_ token: MediaJSON, value: Double, message: String) async {
        guard !closing else { return }
        await writer.send(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/progress"), "params": .object([
            "progressToken": token, "progress": .number(value), "total": .number(1), "message": .string(message)
        ])]))
    }
    private func parseError(_ message: String) async { await writer.send(Self.error(id: .null, code: -32700, message: message)) }
    private func finish() async {
        closing = true
        let tasks = Array(pending.values)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }
    private static func requestID(_ value: MediaJSON) -> String? {
        switch value {
        case .string(let text): return text.utf8.count <= 256 ? "s:" + text : nil
        case .number(let n): return n.isFinite && n.rounded() == n && abs(n) <= 9_007_199_254_740_991 ? "n:" + (n == 0 ? "0" : String(format: "%.0f", n)) : nil
        default: return nil
        }
    }
    private static func result(id: MediaJSON, _ result: MediaJSON) -> MediaJSON { .object(["jsonrpc": .string("2.0"), "id": id, "result": result]) }
    private static func error(id: MediaJSON, code: Int, message: String) -> MediaJSON {
        .object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(Double(code)), "message": .string(message)])])
    }
}

private actor MCPWriter {
    private let output: FileHandle
    init(_ output: FileHandle) { self.output = output }
    func send(_ value: MediaJSON) {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var bytes = try? encoder.encode(value), bytes.count <= 16 * 1024 * 1024 else { return }
        bytes.append(10)
        try? output.write(contentsOf: bytes)
    }
}

private actor MCPBatchResponder {
    private var remaining: Int
    private var responses: [MediaJSON] = []
    private var responseBytes = 0
    private let writer: MCPWriter
    init(count: Int, writer: MCPWriter) { remaining = count; self.writer = writer }
    func receive(_ value: MediaJSON?) async {
        if let value {
            let size = (try? JSONEncoder().encode(value).count) ?? Int.max
            if size <= 8 * 1024 * 1024 - responseBytes {
                responses.append(value); responseBytes += size
            } else {
                let id: MediaJSON
                if case .object(let object) = value { id = object["id"] ?? .null } else { id = .null }
                responses.append(.object(["jsonrpc": .string("2.0"), "id": id, "error": .object([
                    "code": .number(-32001), "message": .string("批量结果过大。工具可能已完成，请单独读取项目核对，不要直接重试写入。")
                ])]))
            }
        }
        remaining -= 1
        if remaining == 0, !responses.isEmpty { await writer.send(.array(responses)) }
    }
}
