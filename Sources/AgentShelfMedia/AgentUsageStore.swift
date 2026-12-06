import Foundation
import AgentShelfCore

public struct AgentTransportUsage: Codable, Sendable, Equatable {
    public let transport: String
    public var calls = 0
    public var succeeded = 0
    public var failed = 0
    public var cancelled = 0
    public var totalDuration: Double = 0
    public var minDuration: Double = 0
    public var maxDuration: Double = 0
    public var lastUsed: Date?
    public var errorCodeCounts: [String: Int] = [:]
}

public struct AgentToolUsage: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public var calls: Int
    public var succeeded: Int
    public var failed: Int
    public var cancelled: Int
    public var totalDuration: Double
    public var minDuration: Double
    public var maxDuration: Double
    public var lastUsed: Date?
    public var errorCodeCounts: [String: Int]
    public var transports: [AgentTransportUsage]
}

public struct AgentUsageSnapshot: Codable, Sendable, Equatable {
    public let enabled: Bool
    public let startedAt: Date
    public let resetAt: Date?
    public let tools: [AgentToolUsage]
}

/// Only aggregate identifiers, outcomes and durations are persisted. Arguments and errors' text never enter this store.
public actor AgentUsageStore {
    public nonisolated let directory: URL
    private struct State: Codable {
        var version = 1
        var enabled = true
        var startedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        var resetAt: Date?
        var rows: [String: [String: AgentTransportUsage]] = [:]
    }
    public init(directory: URL? = nil) {
        self.directory = directory ?? AppPaths.applicationSupport.appendingPathComponent("AgentUsage", isDirectory: true)
    }
    public func snapshot(tools: [String]) throws -> AgentUsageSnapshot {
        try MediaFiles.withLock(directory: directory) { try makeSnapshot(read(createIfMissing: true), tools: tools) }
    }
    public func setEnabled(_ enabled: Bool) throws {
        try MediaFiles.withLock(directory: directory) {
            var state = try read(); state.enabled = enabled; try write(state)
        }
    }
    public func clear() throws {
        try MediaFiles.withLock(directory: directory) {
            var state = try read(); state.rows.removeAll(); state.resetAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)); try write(state)
        }
    }
    public func exportJSON(tools: [String]) throws -> Data { try encode(snapshot(tools: tools)) }

    public func record(tool: String, transport: String, outcome: String, duration: Double, errorCode: String? = nil) throws {
        guard Self.identifier(tool), ["cli", "mcp", "gui"].contains(transport),
              ["succeeded", "failed", "cancelled"].contains(outcome), duration.isFinite, duration >= 0,
              errorCode.map(Self.identifier) ?? true else { throw MediaError.invalid("使用统计标识无效。") }
        try MediaFiles.withLock(directory: directory) {
            var state = try read()
            guard state.enabled else { return }
            guard state.rows[tool] != nil || state.rows.count < 1_024 else { throw MediaError.invalid("使用统计工具数量超出限制。") }
            var row = state.rows[tool]?[transport] ?? AgentTransportUsage(transport: transport)
            row.minDuration = row.calls == 0 ? duration : min(row.minDuration, duration)
            row.maxDuration = max(row.maxDuration, duration); row.totalDuration += duration
            row.calls += 1; row.lastUsed = Date()
            switch outcome {
            case "succeeded": row.succeeded += 1
            case "cancelled": row.cancelled += 1
            default: row.failed += 1
            }
            if let errorCode { row.errorCodeCounts[errorCode, default: 0] += 1 }
            state.rows[tool, default: [:]][transport] = row
            try write(state)
        }
    }
    private static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45,46,95].contains($0)
        }
    }
    private func read(createIfMissing: Bool = false) throws -> State {
        let file = directory.appendingPathComponent("usage.json")
        do {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let state = try decoder.decode(State.self, from: MediaFiles.read(file))
            guard state.version == 1 else { throw MediaError.invalid("使用统计版本不受支持。") }
            return state
        } catch MediaError.notFound {
            let state = State()
            if createIfMissing { try write(state) }
            return state
        }
    }
    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(value)
        guard bytes.count <= MediaLimits.jsonBytes else { throw MediaError.invalid("使用统计超过大小限制。") }
        return bytes
    }
    private func write(_ state: State) throws { try MediaFiles.atomicWrite(encode(state), to: directory.appendingPathComponent("usage.json")) }
    private func makeSnapshot(_ state: State, tools: [String]) -> AgentUsageSnapshot {
        let names = Set(tools).union(state.rows.keys).sorted()
        return AgentUsageSnapshot(enabled: state.enabled, startedAt: state.startedAt, resetAt: state.resetAt, tools: names.map { name in
            let rows = (state.rows[name] ?? [:]).values.sorted { $0.transport < $1.transport }
            var errors: [String: Int] = [:]
            for row in rows { for (code, count) in row.errorCodeCounts { errors[code, default: 0] += count } }
            return AgentToolUsage(name: name, calls: rows.reduce(0) { $0 + $1.calls },
                succeeded: rows.reduce(0) { $0 + $1.succeeded }, failed: rows.reduce(0) { $0 + $1.failed },
                cancelled: rows.reduce(0) { $0 + $1.cancelled }, totalDuration: rows.reduce(0) { $0 + $1.totalDuration },
                minDuration: rows.filter { $0.calls > 0 }.map(\.minDuration).min() ?? 0,
                maxDuration: rows.map(\.maxDuration).max() ?? 0, lastUsed: rows.compactMap(\.lastUsed).max(),
                errorCodeCounts: errors, transports: rows)
        })
    }
}
