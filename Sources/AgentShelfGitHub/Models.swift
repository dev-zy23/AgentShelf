import Foundation

public struct GitHubAccount: Codable, Identifiable, Sendable, Equatable {
    public let id: Int64
    public let login: String
    public let name: String?
    public let htmlURL: String

    public init(id: Int64, login: String, name: String?, htmlURL: String) {
        self.id = id; self.login = login; self.name = name; self.htmlURL = htmlURL
    }
}

public struct GitHubRepository: Codable, Identifiable, Sendable, Equatable {
    public let id: Int64
    public let fullName: String
    public let name: String
    public let isPrivate: Bool
    public let defaultBranch: String?
    public let htmlURL: String

    public init(id: Int64, fullName: String, name: String, isPrivate: Bool, defaultBranch: String?, htmlURL: String) {
        self.id = id; self.fullName = fullName; self.name = name
        self.isPrivate = isPrivate; self.defaultBranch = defaultBranch; self.htmlURL = htmlURL
    }
}

public struct GitHubBranch: Codable, Identifiable, Sendable, Equatable {
    public var id: String { name }
    public let name: String
    public let isProtected: Bool

    public init(name: String, isProtected: Bool) {
        self.name = name; self.isProtected = isProtected
    }
}

public struct CommitSummary: Codable, Identifiable, Sendable, Equatable {
    public var id: String { sha }
    public let sha: String
    public let message: String
    public let authorName: String
    public let date: Date
    public let htmlURL: String
    public var title: String { message.components(separatedBy: .newlines).first ?? message }
    public var shortSHA: String { String(sha.prefix(7)) }

    public init(sha: String, message: String, authorName: String, date: Date, htmlURL: String) {
        self.sha = sha; self.message = message; self.authorName = authorName
        self.date = date; self.htmlURL = htmlURL
    }
}

public struct GitHubSnapshot: Codable, Sendable, Equatable {
    public let repository: String
    public let branch: String
    public let commits: [CommitSummary]
    public let refreshedAt: Date

    public init(repository: String, branch: String, commits: [CommitSummary], refreshedAt: Date) {
        self.repository = repository; self.branch = branch
        self.commits = commits; self.refreshedAt = refreshedAt
    }
}

public struct ChangedFile: Codable, Identifiable, Sendable, Equatable {
    public var id: String { filename }
    public let filename: String
    public let status: String
    public let additions: Int
    public let deletions: Int

    public init(filename: String, status: String, additions: Int, deletions: Int) {
        self.filename = filename; self.status = status
        self.additions = additions; self.deletions = deletions
    }
}

public struct CommitDetail: Codable, Sendable, Equatable {
    public let summary: CommitSummary
    public let files: [ChangedFile]
    public let filesTruncated: Bool

    public init(summary: CommitSummary, files: [ChangedFile], filesTruncated: Bool) {
        self.summary = summary; self.files = files; self.filesTruncated = filesTruncated
    }
}

public struct GitHubConnection: Sendable, Equatable {
    public let isConnected: Bool
    public let message: String
    public init(isConnected: Bool, message: String) {
        self.isConnected = isConnected; self.message = message
    }
}

public enum GitHubError: Error, LocalizedError, Equatable, Sendable {
    case missingCLI, authentication, network, timeout, notFound, serviceUnavailable
    case invalidInput, invalidResponse, commandFailed
    case forbidden, catalogLimit, authorizationChanged

    public var errorDescription: String? {
        switch self {
        case .missingCLI: return "未找到 GitHub CLI。请在应用内安装后绑定 GitHub 账号。"
        case .authentication: return "GitHub 尚未登录或认证已失效。请在应用内重新绑定 GitHub 账号。"
        case .network: return "无法连接 GitHub。请检查网络后重试；已保存的缓存仍可查看。"
        case .timeout: return "GitHub 请求超时，请检查网络后重试。"
        case .serviceUnavailable: return "GitHub 服务暂时不可用，请稍后重试；已保存的网页和草稿仍然保留。"
        case .notFound: return "找不到该仓库、分支或提交，或当前账号无权访问。"
        case .invalidInput: return "请填写 owner/repository 格式的仓库、有效分支或 7–40 位提交 SHA。"
        case .invalidResponse: return "GitHub 返回的数据无法读取。请稍后刷新。"
        case .commandFailed: return "GitHub 请求失败，请检查 gh auth status 后重试。"
        case .forbidden: return "当前 GitHub 授权无法访问此资源，或 API 请求受限。请检查仓库权限、组织授权或稍后重试。"
        case .catalogLimit: return "仓库或分支目录超过 10000 项，无法完整载入。请缩小 GitHub 授权范围后重试。"
        case .authorizationChanged: return "GitHub CLI 当前账号已改变。请重新连接账号，再选择仓库与分支。"
        }
    }
}
