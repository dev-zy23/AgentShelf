import AppKit
import SwiftUI
import AgentShelfGitHub
import AgentShelfWebsite

struct GitHubBinding: Codable, Equatable {
    let id: Int64
    let login: String
}

/// Keeps permissions, selections and caches scoped to one explicitly bound account.
@MainActor
final class GitHubBrowserModel: ObservableObject {
    @Published private(set) var boundAccount: GitHubBinding?
    @Published private(set) var repositories: [GitHubRepository] = []
    @Published private(set) var branches: [GitHubBranch] = []
    @Published private(set) var selectedRepository: String?
    @Published private(set) var selectedBranch: String?
    @Published private(set) var snapshot: GitHubSnapshot?
    @Published var selectedCommit: String?
    @Published private(set) var commitDetail: CommitDetail?
    @Published private(set) var bindingLoading = false
    @Published private(set) var repositoriesLoading = false
    @Published private(set) var branchesLoading = false
    @Published private(set) var githubLoading = false
    @Published private(set) var detailLoading = false
    @Published private(set) var bindingError: String?
    @Published private(set) var repositoryError: String?
    @Published private(set) var branchError: String?
    @Published private(set) var githubError: String?
    @Published private(set) var detailError: String?
    @Published private(set) var identityMismatch = false
    @Published private(set) var showingCached = false
    @Published private(set) var connection = "尚未绑定 GitHub 账号"
    @Published private(set) var deviceCode: String?
    @Published private(set) var deviceURL: URL?
    @Published var detailRevision = 0
    @Published var installPrompt = false
    @Published var bindingAfterInstallPrompt = false
    @Published private(set) var installingCLI = false
    @Published private(set) var installError: String?
    @Published private(set) var selectionIsReady = false
    @Published private(set) var selectionRevision = 0
    @Published private(set) var startupRestoring = false
    @Published private(set) var requestProgress: WebsiteLoadProgress?
    @Published private(set) var requestStartedAt: Date?
    let requestTimeout: TimeInterval = 20

    let service: GitHubService
    private let defaults: UserDefaults
    private let authentication: GitHubAuthentication
    private let openURL: @MainActor (URL) -> Void
    private let loadsCommitHistory: Bool
    private let installCLIAction: @Sendable () async throws -> URL
    private var restored = false
    private var terminating = false
    private var identityGeneration = 0
    private var repositoryGeneration = 0
    private var branchGeneration = 0
    private var commitGeneration = 0
    private var detailGeneration = 0
    private var installationGeneration = 0
    private var selectionGeneration = 0
    private var progressGeneration = 0
    private var startupGeneration = 0
    private var startupTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var bindingTask: Task<Void, Never>?
    private var repositoriesTask: Task<Void, Never>?
    private var branchesTask: Task<Void, Never>?
    private var commitsTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var installationTask: Task<Void, Never>?
    private let bindingKey = "github.binding.v1"

    private struct Selection: Codable { let repository: String; let branch: String? }

    init(service: GitHubService = GitHubService(), defaults: UserDefaults = .standard,
         authentication: GitHubAuthentication = GitHubAuthentication(),
         openURL: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
         installCLIAction: (@Sendable () async throws -> URL)? = nil, loadsCommitHistory: Bool = false) {
        self.service = service; self.defaults = defaults
        self.authentication = authentication; self.openURL = openURL
        self.loadsCommitHistory = loadsCommitHistory
        self.installCLIAction = installCLIAction ?? { try await GitHubCLIInstaller().install() }
        prepareSavedSelection()
    }

    var detailRequestID: String {
        "\(boundAccount?.id ?? 0)|\(selectedRepository ?? "")|\(selectedBranch ?? "")|\(selectedCommit ?? "")|\(detailRevision)"
    }

    var phaseMessage: String? { requestProgress?.stage.title }

    /// Restoring preferences is deliberately local: no gh process, cache or catalog read.
    func restore() async { prepareSavedSelection() }

    private func prepareSavedSelection() {
        guard !restored, !terminating else { return }
        restored = true
        guard let data = defaults.data(forKey: bindingKey),
              let binding = try? JSONDecoder().decode(GitHubBinding.self, from: data) else { return }
        boundAccount = binding
        if let selection = savedSelection(binding.id) {
            selectedRepository = selection.repository
            selectedBranch = selection.branch
        }
        connection = "已保存 @\(binding.login)，开始加载时核对连接"
    }

    /// Only a user's Start Loading action validates a saved selection for website loading.
    /// Picker actions may fetch catalogs, but never open website contents themselves.
    @discardableResult func startLoadingSelection() async -> Bool {
        guard !terminating, !bindingLoading, !identityMismatch, let binding = boundAccount else { return false }
        if let startupTask {
            let operation = startupGeneration
            await startupTask.value
            guard !Task.isCancelled, !terminating, operation == startupGeneration else { return false }
            if selectionIsReady { return true }
            return await startLoadingSelection()
        }
        startupRestoring = true
        startupGeneration += 1
        let operation = startupGeneration
        selectionIsReady = false
        let generation = identityGeneration
        let requestedRepository = selectedRepository
        let requestedBranch = selectedBranch
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            defer {
                if generation == identityGeneration, operation == startupGeneration {
                    startupRestoring = false
                    self.startupTask = nil
                }
            }
            guard !Task.isCancelled else { return }
            connection = "正在核对 @\(binding.login) 的连接…"
            await restoreSavedCache(binding: binding, generation: generation)
            guard matches(binding, generation), !Task.isCancelled else { return }
            await refreshRepositories(requireSelectedBranch: true)
            guard matches(binding, generation), !Task.isCancelled else { return }
            if let requestedRepository, let requestedBranch,
               selectedRepository == requestedRepository, selectionIsReady, selectedBranch != requestedBranch {
                selectionIsReady = false
                branchError = "之前选择的分支已不存在，请选择分支后再开始加载。"
            }
        }
        startupTask = task
        await wait(task)
        return !Task.isCancelled && operation == startupGeneration && matches(binding, generation) && selectionIsReady
    }

    func cancelLoadingSelection() {
        invalidateRequests(clearSelection: false)
        if selectedBranch == nil, let binding = boundAccount, let saved = savedSelection(binding.id),
           selectedRepository == saved.repository { selectedBranch = saved.branch }
        connection = boundAccount.map { "已取消加载，保留 @\($0.login) 的来源选择" } ?? "已取消加载"
    }

    /// A button press explicitly adopts the existing gh identity or starts web authorization.
    func bindAccount(forceAuthorization: Bool = false) async {
        guard !installingCLI, !terminating else { return }
        restored = true
        startupRestoring = false
        installPrompt = false; bindingAfterInstallPrompt = false
        invalidateRequests(clearSelection: true)
        identityGeneration += 1
        let generation = identityGeneration
        identityMismatch = false; bindingError = nil; bindingLoading = true
        deviceCode = nil; deviceURL = nil
        connection = "正在连接 GitHub…"
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await performBinding(generation: generation, forceAuthorization: forceAuthorization)
        }
        bindingTask = task
        await wait(task)
    }

    private func performBinding(generation: Int, forceAuthorization: Bool) async {
        do {
            let account: GitHubAccount
            if forceAuthorization {
                account = try await authorizeInBrowser(generation: generation)
            } else {
                do { account = try await service.authenticatedAccount() }
                catch GitHubError.authentication { account = try await authorizeInBrowser(generation: generation) }
            }
            try Task.checkCancellation()
            guard generation == identityGeneration else { return }
            let binding = GitHubBinding(id: account.id, login: account.login)
            boundAccount = binding
            defaults.set(try JSONEncoder().encode(binding), forKey: bindingKey)
            bindingLoading = false; deviceCode = nil; deviceURL = nil
            connection = "已绑定 @\(binding.login)"
            await restoreSavedCache(binding: binding, generation: generation)
            guard matches(binding, generation) else { return }
            await refreshRepositories()
        } catch {
            guard generation == identityGeneration else { return }
            bindingLoading = false; deviceCode = nil; deviceURL = nil
            if error is CancellationError { connection = "绑定已取消" }
            else {
                bindingError = displayError(error); connection = "未能完成绑定"
                if error as? GitHubError == .missingCLI { installPrompt = true }
            }
            if let binding = boundAccount { await restoreSavedCache(binding: binding, generation: generation) }
        }
    }

    private func authorizeInBrowser(generation: Int) async throws -> GitHubAccount {
        for try await event in await authentication.start() {
            try Task.checkCancellation()
            guard generation == identityGeneration else { throw CancellationError() }
            switch event {
            case .started: connection = "正在准备浏览器授权…"
            case .deviceCode(let code, _):
                // Never open an arbitrary URL supplied by process output.
                let official = URL(string: "https://github.com/login/device")!
                deviceCode = code; deviceURL = official
                connection = "在浏览器输入验证码并完成授权"
                openURL(official)
            case .completed: connection = "授权完成，正在核对账号…"
            }
        }
        try Task.checkCancellation()
        guard generation == identityGeneration else { throw CancellationError() }
        return try await service.authenticatedAccount()
    }

    func cancelBinding() {
        identityGeneration += 1
        startupGeneration += 1
        startupTask?.cancel(); startupTask = nil; startupRestoring = false
        bindingTask?.cancel(); bindingTask = nil
        bindingLoading = false; deviceCode = nil; deviceURL = nil
        connection = "绑定已取消，可重新尝试"
        endRequest()
    }

    func unbind() {
        restored = true
        cancelBinding()
        cancelInstallation()
        invalidateRequests(clearSelection: true)
        boundAccount = nil; identityMismatch = false; bindingError = nil
        defaults.removeObject(forKey: bindingKey)
        connection = "已解除这台 Mac 上的账号绑定"
    }

    /// Invoked only by the explicit installation confirmation in the view.
    func installCLI() async {
        guard !installingCLI, !terminating else { return }
        installationGeneration += 1
        let revision = installationGeneration
        installPrompt = false; bindingAfterInstallPrompt = false; installError = nil; bindingError = nil; installingCLI = true
        connection = "正在安装 GitHub CLI…"
        let action = installCLIAction
        let task = Task<Void, Never> { [weak self] in
            do {
                _ = try await action()
                try Task.checkCancellation()
                guard let self, revision == installationGeneration else { return }
                installingCLI = false; bindingError = nil
                connection = "GitHub CLI 已安装，可以绑定账号"
                bindingAfterInstallPrompt = true
            } catch {
                guard let self, revision == installationGeneration else { return }
                installingCLI = false
                if error is CancellationError { connection = "安装已取消，可以稍后重试" }
                else { installError = error.localizedDescription; connection = "GitHub CLI 安装失败，可以重试" }
            }
        }
        installationTask = task
        await wait(task)
    }

    func cancelInstallation() {
        installationGeneration += 1
        let wasInstalling = installingCLI
        installationTask?.cancel()
        installingCLI = false; installPrompt = false; bindingAfterInstallPrompt = false
        if wasInstalling { connection = "安装已取消，可以稍后重试" }
    }

    func prepareForTermination() async {
        guard !terminating else { return }
        terminating = true
        let pending = [startupTask, bindingTask, repositoriesTask, branchesTask, selectionTask, commitsTask, detailTask, installationTask].compactMap { $0 }
        cancelBinding(); cancelInstallation()
        invalidateRequests(clearSelection: true)
        await authentication.cancel()
        for task in pending { await task.value }
    }

    func refreshRepositories(requireSelectedBranch: Bool = false) async {
        guard let binding = boundAccount, !identityMismatch, !bindingLoading, !terminating else { return }
        repositoriesTask?.cancel()
        branchesTask?.cancel(); selectionTask?.cancel(); commitsTask?.cancel(); detailTask?.cancel()
        branchGeneration += 1; commitGeneration += 1; detailGeneration += 1; selectionGeneration += 1
        selectionIsReady = false
        branchesLoading = false; githubLoading = false; detailLoading = false
        repositoryGeneration += 1
        let revision = repositoryGeneration, generation = identityGeneration
        repositoriesLoading = true; repositoryError = nil
        let selection = selectedRepository.map { Selection(repository: $0, branch: selectedBranch) } ?? savedSelection(binding.id)
        let choiceRevision = selectionGeneration
        let progress = beginRequest(.loadingRepositories, detail: "核对 @\(binding.login) 的权限并读取仓库")
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                // The service verifies /user before and after the catalog request.
                let values = try await service.repositories(accountID: binding.id)
                try Task.checkCancellation()
                guard matches(binding, generation), revision == repositoryGeneration else { return }
                repositories = values
                repositoriesLoading = false
                connection = "已连接 @\(binding.login) · \(values.count) 个可访问仓库"
                if let selection, choiceRevision == selectionGeneration,
                   values.contains(where: { $0.fullName == selection.repository }) {
                    await chooseRepository(selection.repository, preferredBranch: selection.branch, requirePreferredBranch: requireSelectedBranch)
                } else if let selection, !values.contains(where: { $0.fullName == selection.repository }) {
                    clearRepositorySelection()
                    repositoryError = "之前选择的仓库不在当前账号的可访问列表中，请重新选择。"
                }
                endRequest(progress)
            } catch {
                guard matches(binding, generation), revision == repositoryGeneration else { return }
                repositoriesLoading = false
                endRequest(progress)
                if !handleIdentityChange(error) && !(error is CancellationError) {
                    repositoryError = displayError(error); connection = "连接未确认，保留本账号缓存"
                    showingCached = snapshot != nil
                }
            }
        }
        repositoriesTask = task
        await wait(task)
    }

    func chooseRepository(_ fullName: String?) async { await chooseRepository(fullName, preferredBranch: nil) }

    private func chooseRepository(_ fullName: String?, preferredBranch: String?, requirePreferredBranch: Bool = false) async {
        guard let binding = boundAccount, !identityMismatch, !repositoriesLoading, !terminating else { return }
        branchesTask?.cancel(); selectionTask?.cancel(); commitsTask?.cancel(); detailTask?.cancel()
        branchGeneration += 1; commitGeneration += 1; detailGeneration += 1; selectionGeneration += 1
        selectionIsReady = false
        branches = []; selectedBranch = nil; snapshot = nil; selectedCommit = nil; commitDetail = nil
        branchError = nil; githubError = nil; detailError = nil
        githubLoading = false; detailLoading = false; showingCached = false
        guard let fullName, let repository = repositories.first(where: { $0.fullName == fullName }) else {
            selectedRepository = nil; branchesLoading = false; endRequest(); return
        }
        selectedRepository = fullName
        // Persist only a fully validated repository/branch pair, so cancellation
        // cannot erase a user's last non-default branch preference.
        let preferred = preferredBranch ?? savedSelection(binding.id).flatMap { $0.repository == fullName ? $0.branch : nil }
        let generation = identityGeneration, revision = branchGeneration
        branchesLoading = true
        let progress = beginRequest(.loadingBranches, detail: fullName)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let values = try await service.branches(repository: fullName, accountID: binding.id)
                try Task.checkCancellation()
                guard matches(binding, generation), selectedRepository == fullName, revision == branchGeneration else { return }
                branches = values; branchesLoading = false
                if requirePreferredBranch, let preferred, !values.contains(where: { $0.name == preferred }) {
                    branchError = "之前选择的分支已不存在，请选择分支后再开始加载。"
                    endRequest(progress)
                    return
                }
                let selected = values.first(where: { $0.name == preferred })?.name
                    ?? values.first(where: { $0.name == repository.defaultBranch })?.name ?? values.first?.name
                if let selected {
                    await activateBranch(selected, repository: fullName, binding: binding, generation: generation)
                } else {
                    connection = "这个仓库还没有可用分支；请先在 GitHub 创建首个提交。"
                }
                endRequest(progress)
            } catch {
                guard matches(binding, generation), selectedRepository == fullName, revision == branchGeneration else { return }
                branchesLoading = false
                endRequest(progress)
                if !handleIdentityChange(error) && !(error is CancellationError) { branchError = displayError(error) }
            }
        }
        branchesTask = task
        await wait(task)
    }

    func chooseBranch(_ name: String?) async {
        guard let binding = boundAccount, !identityMismatch, !repositoriesLoading, !branchesLoading, !terminating else { return }
        selectionTask?.cancel(); commitsTask?.cancel(); detailTask?.cancel()
        selectionGeneration += 1
        selectionIsReady = false
        commitGeneration += 1; detailGeneration += 1
        snapshot = nil; selectedCommit = nil; commitDetail = nil; githubError = nil; detailError = nil
        detailLoading = false; showingCached = false
        guard let name, branches.contains(where: { $0.name == name }), let repo = selectedRepository else {
            selectedBranch = nil; githubLoading = false; endRequest(); return
        }
        let generation = identityGeneration, revision = selectionGeneration
        let progress = beginRequest(.checkingAccount, detail: "确认 @\(binding.login) 可使用分支 \(name)")
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await verifyIdentity(binding, generation: generation)
                guard matches(binding, generation), revision == selectionGeneration, selectedRepository == repo else { return }
                await activateBranch(name, repository: repo, binding: binding, generation: generation)
                endRequest(progress)
            } catch {
                guard matches(binding, generation), revision == selectionGeneration, selectedRepository == repo else { return }
                endRequest(progress)
                if !handleIdentityChange(error) && !(error is CancellationError) { branchError = displayError(error) }
            }
        }
        selectionTask = task
        await wait(task)
    }

    private func activateBranch(_ name: String, repository repo: String, binding: GitHubBinding, generation: Int) async {
        guard matches(binding, generation), selectedRepository == repo, branches.contains(where: { $0.name == name }), !Task.isCancelled else { return }
        selectedBranch = name
        branchError = nil
        persistSelection()
        selectionIsReady = true
        selectionRevision += 1
        guard loadsCommitHistory else { return }
        let revision = commitGeneration
        let cached = await service.cached(repository: repo, branch: name, accountID: binding.id)
        guard matches(binding, generation), revision == commitGeneration, selectedRepository == repo, selectedBranch == name else { return }
        snapshot = cached; showingCached = cached != nil
        selectedCommit = cached?.commits.first?.sha
        await refreshCommits()
    }

    func refreshCommits() async {
        guard let binding = boundAccount, !identityMismatch, !terminating, let repo = selectedRepository, let branch = selectedBranch else { return }
        commitsTask?.cancel()
        commitGeneration += 1
        let revision = commitGeneration, generation = identityGeneration
        githubLoading = true; githubError = nil
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                try await verifyIdentity(binding, generation: generation)
                let result = try await service.recent(repository: repo, branch: branch, accountID: binding.id)
                try Task.checkCancellation()
                guard matches(binding, generation), revision == commitGeneration, selectedRepository == repo, selectedBranch == branch else { return }
                snapshot = result; showingCached = false; githubLoading = false
                connection = "已连接 @\(binding.login)"
                if !result.commits.contains(where: { $0.sha == self.selectedCommit }) { selectedCommit = result.commits.first?.sha }
                else { detailRevision += 1 }
            } catch {
                guard matches(binding, generation), revision == commitGeneration, selectedRepository == repo, selectedBranch == branch else { return }
                githubLoading = false
                if !handleIdentityChange(error) && !(error is CancellationError) {
                    githubError = displayError(error); showingCached = snapshot != nil
                    connection = "刷新失败，保留 @\(binding.login) 的缓存"
                }
            }
        }
        commitsTask = task
        await wait(task)
    }

    func loadCommit(_ sha: String?) async {
        guard !terminating else { return }
        detailTask?.cancel()
        detailGeneration += 1
        let revision = detailGeneration, generation = identityGeneration
        commitDetail = nil; detailError = nil
        guard let binding = boundAccount, !identityMismatch, let repo = selectedRepository, let sha, !sha.isEmpty else { detailLoading = false; return }
        detailLoading = true
        let task = Task { [weak self] in
            guard let self else { return }
            let cached = await service.cachedDetail(repository: repo, sha: sha, accountID: binding.id)
            guard matches(binding, generation), revision == detailGeneration, selectedRepository == repo, !Task.isCancelled else { return }
            commitDetail = cached
            do {
                try await verifyIdentity(binding, generation: generation)
                let detail = try await service.detail(repository: repo, sha: sha, accountID: binding.id)
                try Task.checkCancellation()
                guard matches(binding, generation), revision == detailGeneration, selectedRepository == repo else { return }
                commitDetail = detail; detailLoading = false
            } catch {
                guard matches(binding, generation), revision == detailGeneration, selectedRepository == repo else { return }
                detailLoading = false
                if !handleIdentityChange(error) && !(error is CancellationError) { detailError = displayError(error) }
            }
        }
        detailTask = task
        await wait(task)
    }

    func retryDetail() { detailRevision += 1 }

    private func wait(_ task: Task<Void, Never>) async {
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }

    private func verifyIdentity(_ binding: GitHubBinding, generation: Int) async throws {
        let current = try await service.authenticatedAccount()
        try Task.checkCancellation()
        guard matches(binding, generation) else { throw CancellationError() }
        guard current.id == binding.id else { throw GitHubError.authorizationChanged }
    }

    private func matches(_ binding: GitHubBinding, _ generation: Int) -> Bool {
        generation == identityGeneration && boundAccount?.id == binding.id && !identityMismatch
    }

    @discardableResult private func handleIdentityChange(_ error: Error) -> Bool {
        guard error as? GitHubError == .authorizationChanged else { return false }
        restored = true
        identityGeneration += 1
        invalidateRequests(clearSelection: true)
        identityMismatch = true
        bindingError = "GitHub 当前账号与已绑定账号不一致。请重新绑定，再选择仓库和分支。"
        connection = "账号已变化，需要重新绑定"
        return true
    }

    private func invalidateRequests(clearSelection: Bool) {
        startupGeneration += 1
        startupTask?.cancel(); startupTask = nil; startupRestoring = false
        bindingTask?.cancel(); repositoriesTask?.cancel(); branchesTask?.cancel(); selectionTask?.cancel(); commitsTask?.cancel(); detailTask?.cancel()
        repositoryGeneration += 1; branchGeneration += 1; commitGeneration += 1; detailGeneration += 1; selectionGeneration += 1
        selectionIsReady = false
        endRequest()
        repositories = []; branches = []; snapshot = nil; commitDetail = nil; selectedCommit = nil
        repositoriesLoading = false; branchesLoading = false; githubLoading = false; detailLoading = false
        showingCached = false; repositoryError = nil; branchError = nil; githubError = nil; detailError = nil
        if clearSelection { selectedRepository = nil; selectedBranch = nil }
    }

    private func clearRepositorySelection() {
        branchesTask?.cancel(); selectionTask?.cancel(); commitsTask?.cancel(); detailTask?.cancel()
        branchGeneration += 1; commitGeneration += 1; detailGeneration += 1; selectionGeneration += 1
        selectionIsReady = false
        selectedRepository = nil; selectedBranch = nil; branches = []; snapshot = nil; commitDetail = nil; selectedCommit = nil
        branchesLoading = false; githubLoading = false; detailLoading = false; showingCached = false
    }

    private func selectionKey(_ id: Int64) -> String { "github.selection.v1.\(id)" }

    private func savedSelection(_ id: Int64) -> Selection? {
        guard let data = defaults.data(forKey: selectionKey(id)) else { return nil }
        return try? JSONDecoder().decode(Selection.self, from: data)
    }

    @discardableResult private func beginRequest(_ stage: WebsiteLoadProgress.Stage, detail: String? = nil) -> Int {
        progressGeneration += 1
        requestProgress = WebsiteLoadProgress(stage: stage, detail: detail)
        requestStartedAt = Date()
        return progressGeneration
    }

    private func endRequest(_ generation: Int? = nil) {
        guard generation == nil || generation == progressGeneration else { return }
        progressGeneration += 1
        requestProgress = nil; requestStartedAt = nil
    }

    private func displayError(_ error: Error) -> String {
        switch error as? GitHubError {
        case .missingCLI: return "尚未安装 GitHub CLI。可以自动安装后继续绑定账号。"
        case .authentication: return "GitHub 登录已失效，请重新绑定账号以恢复访问。"
        default: return error.localizedDescription
        }
    }

    private func persistSelection() {
        guard let binding = boundAccount, let repository = selectedRepository,
              let data = try? JSONEncoder().encode(Selection(repository: repository, branch: selectedBranch)) else { return }
        defaults.set(data, forKey: selectionKey(binding.id))
    }

    private func restoreSavedCache(binding: GitHubBinding, generation: Int) async {
        guard loadsCommitHistory, let selection = savedSelection(binding.id) else { return }
        let cached: GitHubSnapshot?
        if let branch = selection.branch { cached = await service.cached(repository: selection.repository, branch: branch, accountID: binding.id) }
        else { cached = nil }
        guard matches(binding, generation) else { return }
        // Cache is display-only. Saved preferences are not a validated website selection.
        snapshot = cached; showingCached = cached != nil
        selectedCommit = cached?.commits.first?.sha
    }
}
