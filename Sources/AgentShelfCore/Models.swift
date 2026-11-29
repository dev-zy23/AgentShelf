import Foundation

public struct NoteSummary: Identifiable, Sendable, Codable, Equatable {
    public let id: String
    public let title: String
    public let preview: String
    public let updatedAt: Date
    public let followUpCount: Int
    public init(id: String, title: String, preview: String, updatedAt: Date, followUpCount: Int) {
        self.id = id; self.title = title; self.preview = preview
        self.updatedAt = updatedAt; self.followUpCount = followUpCount
    }
}

public struct FollowUp: Identifiable, Sendable, Codable, Equatable {
    public let id: String
    public let body: String
    public let sourceURL: String?
    public let createdAt: Date
    public init(id: String, body: String, sourceURL: String?, createdAt: Date) {
        self.id = id; self.body = body; self.sourceURL = sourceURL; self.createdAt = createdAt
    }
}

public struct NoteRecord: Identifiable, Sendable, Codable, Equatable {
    public let id: String
    public let title: String
    public let body: String
    public let sourceURL: String?
    public let createdAt: Date
    public let updatedAt: Date
    public let followUps: [FollowUp]
    public init(id: String, title: String, body: String, sourceURL: String?, createdAt: Date, updatedAt: Date, followUps: [FollowUp]) {
        self.id = id; self.title = title; self.body = body; self.sourceURL = sourceURL
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.followUps = followUps
    }
}

public enum NoteError: Error, LocalizedError, Equatable {
    case emptyText, textTooLarge, invalidSourceURL, notFound, conflict, unsupportedSchema(Int32), database(Int32)
    public static let maximumTextBytes = 10 * 1024 * 1024
    public var errorDescription: String? {
        switch self {
        case .emptyText: return "内容不能为空。"
        case .textTooLarge: return "单次保存的文本不能超过 10 MiB。"
        case .invalidSourceURL: return "来源链接需为有效的 http 或 https 地址，也可以留空。"
        case .notFound: return "这条记录已不存在，请刷新列表。"
        case .conflict: return "这条记录已被其他窗口或 CLI 修改。请先重新读取最新内容，再保存修改，以免覆盖新内容。"
        case .unsupportedSchema: return "数据库由更新版本创建，请使用新版应用打开。"
        case .database(let code): return "本机数据库操作失败（代码 \(code)），请检查磁盘空间和目录权限后重试。"
        }
    }
}
