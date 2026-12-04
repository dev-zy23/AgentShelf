import Foundation
import CryptoKit

public struct WebsiteLocation: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case github, folder }
    public let kind: Kind
    public let accountID: Int64?
    public let repository: String?
    public let branch: String?
    public let directoryPath: String?
    public static func github(accountID: Int64, repository: String, branch: String) -> Self {
        Self(kind: .github, accountID: accountID, repository: repository, branch: branch, directoryPath: nil)
    }
    public static func folder(_ directory: URL) -> Self {
        Self(kind: .folder, accountID: nil, repository: nil, branch: nil, directoryPath: directory.standardizedFileURL.resolvingSymlinksInPath().path)
    }
    public var id: String {
        let key = [kind.rawValue, accountID.map(String.init) ?? "", repository?.lowercased() ?? "", branch ?? "", directoryPath ?? ""].joined(separator: "\n")
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public var displayName: String {
        kind == .github ? "\(repository ?? "") · \(branch ?? "")" : URL(fileURLWithPath: directoryPath ?? "").lastPathComponent
    }
}

public enum WebsiteLimits {
    public static let contentBytes = 1_024 * 1_024
    public static let resourceBytes = 5 * 1_024 * 1_024
    public static let totalResourceBytes = 32 * 1_024 * 1_024
    public static let resourceCount = 128
    public static let resourceExtensions: Set<String> = ["html", "htm", "css", "js", "mjs", "json", "svg", "jpg", "jpeg", "png", "webp", "gif", "ico", "woff", "woff2", "ttf"]
}

public struct WebsiteSnapshot: Codable, Sendable, Equatable {
    public let location: WebsiteLocation
    public let contentPath: String
    public let resourceRoot: String
    public let revision: String
    public let headRevision: String?
    public let content: String
    /// Paths are relative to resourceRoot, never absolute native file URLs.
    public let resources: [String: Data]
    public let loadedAt: Date
    public let websiteURL: URL?
    public init(location: WebsiteLocation, contentPath: String, resourceRoot: String, revision: String, headRevision: String? = nil, content: String, resources: [String: Data], loadedAt: Date = Date(), websiteURL: URL? = nil) {
        self.location = location; self.contentPath = contentPath; self.resourceRoot = resourceRoot
        self.revision = revision; self.headRevision = headRevision; self.content = content
        self.resources = resources; self.loadedAt = loadedAt; self.websiteURL = websiteURL
    }
}

public struct WebsiteSaveReceipt: Codable, Sendable, Equatable {
    public let location: WebsiteLocation
    public let revision: String
    public let commitSHA: String?
    public let commitURL: URL?
    public let savedAt: Date
    public let writeBaseline: WebsiteWriteBaseline?
    public init(location: WebsiteLocation, revision: String, commitSHA: String? = nil, commitURL: URL? = nil, savedAt: Date = Date(), writeBaseline: WebsiteWriteBaseline? = nil) {
        self.location = location; self.revision = revision; self.commitSHA = commitSHA; self.commitURL = commitURL; self.savedAt = savedAt
        self.writeBaseline = writeBaseline
    }
}

/// The rendered resources are part of the edit's baseline, not only its text file.
public struct WebsiteWriteBaseline: Codable, Sendable, Equatable {
    public let headRevision: String?
    public let resourceDigests: [String: String]
    public init(headRevision: String?, resourceDigests: [String: String]) {
        self.headRevision = headRevision; self.resourceDigests = resourceDigests
    }
    public init(snapshot: WebsiteSnapshot) {
        headRevision = snapshot.headRevision
        resourceDigests = snapshot.resources.mapValues { data in
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
    }
}

public struct WebsitePublicationStatus: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case draft, notConfigured, pending, running, succeeded, failed, unknown }
    public let state: State
    public let message: String
    public let detailsURL: URL?
    public init(state: State, message: String, detailsURL: URL? = nil) { self.state = state; self.message = message; self.detailsURL = detailsURL }
}

public protocol WebsiteProjectSource: Sendable {
    var location: WebsiteLocation { get }
    func load() async throws -> WebsiteSnapshot
    func load(progress: WebsiteLoadProgressHandler?) async throws -> WebsiteSnapshot
    func save(content: String, expectedRevision: String, message: String) async throws -> WebsiteSaveReceipt
    func save(content: String, expectedRevision: String, baseline: WebsiteWriteBaseline?, message: String) async throws -> WebsiteSaveReceipt
    func publicationStatus(receipt: WebsiteSaveReceipt) async throws -> WebsitePublicationStatus
}

public extension WebsiteProjectSource {
    func save(content: String, expectedRevision: String, baseline: WebsiteWriteBaseline?, message: String) async throws -> WebsiteSaveReceipt {
        try await save(content: content, expectedRevision: expectedRevision, message: message)
    }
    func load(progress: WebsiteLoadProgressHandler?) async throws -> WebsiteSnapshot {
        try Task.checkCancellation()
        await progress?(WebsiteLoadProgress(stage: .readingContent))
        let snapshot = try await load()
        try Task.checkCancellation()
        await progress?(WebsiteLoadProgress(stage: .validating))
        return snapshot
    }

    func publicationStatus(receipt: WebsiteSaveReceipt) async throws -> WebsitePublicationStatus {
        WebsitePublicationStatus(state: .notConfigured, message: "已保存到本地项目；Git 提交和网站发布由 Agent 或项目工具继续处理。")
    }
}

public enum WebsiteSourceError: Error, LocalizedError, Equatable, Sendable {
    case unsupported, invalidContent, oversized, missingResource, invalidPath, changed, notWritable, disk, badDraft, notFound, unconfirmedSave
    public var errorDescription: String? {
        switch self {
        case .unsupported: return "这个项目的网页结构暂时无法接入编辑。请提供可运行的 HTML/静态构建产物，原文件已保留。"
        case .invalidContent: return "文案内容格式无效，请检查必填标题，文字以外的页面结构需要保持原样。"
        case .oversized: return "网站文案或预览资源超过本版大小限制，未写入任何内容。"
        case .missingResource: return "缺少网页预览资源，请检查项目内的 index.html、样式和脚本。"
        case .invalidPath: return "项目文件路径无效或超出了选定的网站目录。"
        case .changed: return "原文件已被其他操作修改。草稿已保留，请先重新读取并核对，避免覆盖其他改动。"
        case .notWritable: return "无法写入该来源，请检查仓库分支权限或本地文件权限。"
        case .disk: return "草稿或项目文件无法保存，请检查磁盘空间和目录权限。"
        case .badDraft: return "草稿已更新或内容不完整，请重新读取草稿后再提交。"
        case .notFound: return "没有找到所选网站文件或草稿。"
        case .unconfirmedSave: return "无法确认远端提交结果。草稿已保留，请先检查远端状态，再决定是否重试。"
        }
    }
}
