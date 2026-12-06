import Foundation

/// Stable machine-readable errors shared by CLI and MCP. Only code is aggregated in usage.
public struct AgentFailure: Error, Codable, Sendable, LocalizedError {
    public let code: String
    public let message: String
    public let result: MediaJSON?
    public var errorDescription: String? { message }
    public init(_ error: Error) {
        if let failure = error as? AgentFailure { self = failure; return }
        var result: MediaJSON?
        let code: String
        switch error {
        case is CancellationError: code = "cancelled"
        case let error as AgentServiceError:
            code = error.code
            if case .partialFailure(_, let value) = error { result = value }
        case let error as MediaEditingAgentError: code = error.code
        case let error as MediaError:
            switch error {
            case .invalid: code = "invalid_arguments"
            case .unsupported: code = "unsupported"
            case .notFound: code = "not_found"
            case .conflict: code = "conflict"
            case .disk: code = "disk_error"
            case .cancelled: code = "cancelled"
            }
        default: code = "operation_failed"
        }
        self.code = code; self.result = result
        self.message = code == "cancelled" ? "已取消处理。" : (error as? LocalizedError)?.errorDescription ?? "操作失败，请检查输入、文件权限和可用磁盘空间。"
    }
}

public actor AgentGateway {
    private let service: CreativeAgentService
    private let exchange: AgentExchangeService
    private let usage: AgentUsageStore
    private let editing: MediaEditingAgentService
    private let rendering: MediaRenderAgentService
    public private(set) var lastUsageRecordingError: String?
    public init(service: CreativeAgentService = CreativeAgentService(), exchange: AgentExchangeService? = nil,
                usage: AgentUsageStore? = nil, editing: MediaEditingAgentService? = nil,
                rendering: MediaRenderAgentService? = nil) {
        self.service = service
        self.exchange = exchange ?? AgentExchangeService(library: service.library, projects: service.projects,
            publications: service.publications, directory: service.directory)
        self.usage = usage ?? AgentUsageStore(directory: service.directory.deletingLastPathComponent().appendingPathComponent("AgentUsage"))
        self.editing = editing ?? MediaEditingAgentService(library: service.library, projects: service.projects,
            publications: service.publications, directory: service.directory)
        self.rendering = rendering ?? MediaRenderAgentService(library: service.library, projects: service.projects,
            publications: service.publications, directory: service.directory)
    }
    public nonisolated static func tools() -> [AgentToolDefinition] {
        (CreativeAgentService.tools() + AgentExchangeService.tools() + MediaEditingAgentService.tools() + MediaRenderAgentService.tools()).sorted { $0.name < $1.name }
    }
    public func invoke(_ name: String, arguments: MediaJSON, transport: String) async throws -> MediaJSON {
        guard ["cli", "mcp", "gui"].contains(transport) else { throw AgentServiceError.invalidArguments("调用来源需要 cli、mcp 或 gui。") }
        guard Self.tools().contains(where: { $0.name == name }) else { throw AgentServiceError.unknownTool(name) }
        let started = ContinuousClock.now
        do {
            try Task.checkCancellation()
            var result: MediaJSON
            if AgentExchangeService.tools().contains(where: { $0.name == name }) {
                result = try await exchange.invoke(name, arguments: arguments)
            } else if MediaEditingAgentService.tools().contains(where: { $0.name == name }) {
                result = try await editing.invoke(name, arguments: arguments)
            } else if MediaRenderAgentService.tools().contains(where: { $0.name == name }) {
                result = try await rendering.invoke(name, arguments: arguments)
            } else { result = try await service.invoke(name, arguments: arguments) }
            if name == "get_capabilities", case .object(var capabilities) = result {
                capabilities["tools"] = try MediaJSON(Self.tools())
                capabilities["transports"] = .array([.string("cli"), .string("mcp_stdio"), .string("gui")])
                capabilities["mcp_protocol_versions"] = .array([.string("2025-11-25"), .string("2025-03-26")])
                capabilities["usage_enabled"] = .bool((try? await usage.snapshot(tools: Self.tools().map(\.name)).enabled) ?? false)
                result = .object(capabilities)
            }
            // A finished write must be returned even if cancellation arrived after its commit point.
            let recorded = await record(tool: name, transport: transport, outcome: "succeeded", duration: Self.seconds(since: started))
            if !recorded, case .object(var object) = result {
                object["usage_warning"] = .string("usage_recording_failed")
                result = .object(object)
            }
            return result
        } catch {
            let failure = AgentFailure(error)
            _ = await record(tool: name, transport: transport,
                outcome: failure.code == "cancelled" ? "cancelled" : "failed",
                duration: Self.seconds(since: started), errorCode: failure.code)
            throw error
        }
    }
    private func record(tool: String, transport: String, outcome: String, duration: Double, errorCode: String? = nil) async -> Bool {
        do {
            try await usage.record(tool: tool, transport: transport, outcome: outcome, duration: duration, errorCode: errorCode)
            lastUsageRecordingError = nil; return true
        } catch { lastUsageRecordingError = "usage_recording_failed"; return false }
    }
    private nonisolated static func seconds(since start: ContinuousClock.Instant) -> Double {
        let parts = start.duration(to: .now).components
        return max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }
}
