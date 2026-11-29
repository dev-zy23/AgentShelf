import Foundation

/// Counts describe completed work in this stage, never an estimated duration.
public struct WebsiteLoadProgress: Sendable, Equatable {
    public enum Stage: String, Sendable, Equatable {
        case checkingAccount, loadingRepositories, loadingBranches, resolvingBranch
        case listingFiles, readingContent, downloadingResources, validating, preparingPreview

        public var title: String {
            switch self {
            case .checkingAccount: return "正在核对 GitHub 账号"
            case .loadingRepositories: return "正在读取可访问的仓库"
            case .loadingBranches: return "正在读取仓库分支"
            case .resolvingBranch: return "正在读取所选分支"
            case .listingFiles: return "正在读取网站文件目录"
            case .readingContent: return "正在读取网页文案"
            case .downloadingResources: return "正在读取网页样式与配图"
            case .validating: return "正在检查网页资源"
            case .preparingPreview: return "正在呈现网页"
            }
        }
    }

    public let stage: Stage
    public let completed: Int?
    public let total: Int?
    public let detail: String?

    public init(stage: Stage, completed: Int? = nil, total: Int? = nil, detail: String? = nil) {
        self.stage = stage; self.completed = completed; self.total = total; self.detail = detail
    }

    public var fractionCompleted: Double? {
        guard let completed, let total, total > 0 else { return nil }
        return min(1, max(0, Double(completed) / Double(total)))
    }
}

public typealias WebsiteLoadProgressHandler = @Sendable (WebsiteLoadProgress) async -> Void
