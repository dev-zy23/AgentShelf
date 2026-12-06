// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public struct AgentToolDefinition: Codable, Sendable, Equatable {
    public let name:String
    public let description:String
    public let inputSchema:MediaJSON
    public init(name:String,description:String,inputSchema:MediaJSON) {
        self.name=name;self.description=description;self.inputSchema=inputSchema
    }
}

public enum AgentArtifactRole:String,Codable,Sendable,CaseIterable {
    case image,video,audio,cover,subtitle
}

/// SRT subtitles are immutable UTF-8 attachments, not playable media assets.
public struct AgentAttachment:Codable,Sendable,Equatable,Identifiable {
    public let id:String
    public let projectID:String
    public let projectRevision:Int
    public let role:AgentArtifactRole
    public let displayName:String
    public let relativePath:String
    public let sha256:String
    public let byteCount:Int64
    public let createdAt:Date
    public init(id:String=UUID().uuidString,projectID:String,projectRevision:Int,role:AgentArtifactRole = .subtitle,
                displayName:String,relativePath:String,sha256:String,byteCount:Int64,createdAt:Date=Date()) {
        self.id=id;self.projectID=projectID;self.projectRevision=projectRevision;self.role=role
        self.displayName=displayName;self.relativePath=relativePath;self.sha256=sha256;self.byteCount=byteCount;self.createdAt=createdAt
    }
}

public enum AgentServiceError:Error,LocalizedError,Sendable,Equatable {
    case invalidArguments(String),unknownTool(String),idempotencyConflict,operationInProgress,previousFailure(String)
    /// The recoverable result describes complete files/records already saved.
    /// Gateways must count this as failure and return the result to the caller.
    case partialFailure(message:String,result:MediaJSON)
    public var code:String {
        switch self {
        case .invalidArguments:return "invalid_arguments"
        case .unknownTool:return "unknown_tool"
        case .idempotencyConflict:return "idempotency_conflict"
        case .operationInProgress:return "operation_in_progress"
        case .previousFailure:return "previous_failure"
        case .partialFailure:return "partial_failure"
        }
    }
    public var errorDescription:String? {
        switch self {
        case .invalidArguments(let message):return message
        case .unknownTool(let name):return "不支持 Agent 工具：\(name)。"
        case .idempotencyConflict:return "此幂等键已用于不同的请求，请使用新键。"
        case .operationInProgress:return "同一请求正在处理，或上次处理结果尚未确认；请先读取项目核对，不要重复写入。"
        case .previousFailure(let message):return message
        case .partialFailure(let message,_):return message
        }
    }
}
