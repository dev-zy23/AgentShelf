import AppKit
import Foundation
import SwiftUI
import AgentShelfCore
import AgentShelfWebsite
import AgentShelfGitHub
import CryptoKit

enum WebsiteSourceChoice: String, CaseIterable, Identifiable {
    case github, folder
    var id: String { rawValue }
    var label: String { self == .github ? "GitHub 仓库" : "本地文件夹" }
}

private enum WebsiteImageImportError: Error, LocalizedError {
    case registryLimit, previewBudget
    var errorDescription: String? {
        switch self {
        case .registryLimit: return "本次编辑登记的图片已达上限。请先保存草稿，再点“重新读取仓库 / 文件夹”释放未使用的图片登记。"
        case .previewBudget: return "加入这张图片会超出网站资源预算（32 MiB / 128 个文件）。原图和草稿仍保留，请使用更小的图片或减少项目资源。"
        }
    }
}

@MainActor
final class WebsiteEditorModel: ObservableObject {
    @Published private(set) var sourceChoice: WebsiteSourceChoice
    @Published private(set) var selectedFolderURL: URL?
    @Published private(set) var snapshot: WebsiteSnapshot?
    @Published private(set) var document: WebsiteDocument?
    @Published private(set) var preview: WebsitePreview?
    @Published private(set) var selectedPageID = "home"
    @Published private(set) var loading = false
    @Published private(set) var loadProgress: WebsiteLoadProgress?
    @Published private(set) var loadStartedAt: Date?
    @Published private(set) var loadFailure: String?
    let loadTimeout: TimeInterval
    @Published private(set) var publishing = false
    @Published private(set) var savingDraft = false
    @Published private(set) var draft: WebsiteDraft?
    @Published private(set) var receipt: WebsiteSaveReceipt?
    @Published private(set) var publication: WebsitePublicationStatus?
    @Published private(set) var hasConflict = false
    @Published private(set) var offline = false
    @Published private(set) var unresolvedEditCount = 0
    @Published var editing = true
    @Published var error: String?
    @Published var notice: String?
    @Published var reviewing = false
    @Published private(set) var renderID = UUID().uuidString
    let webView = WebsiteWebViewController()
    let drafts: WebsiteDraftStore
    let assetStore: WebsiteAssetStore
    private var previewAssets: [String: Data] = [:]
    private let defaults: UserDefaults
    private var source: (any WebsiteProjectSource)?
    private var generation = 0
    private var draftTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var loadDeadlineTask: Task<Void, Never>?
    private var timedOutGeneration: Int?
    private var publishTask: Task<Void, Never>?
    private var publicationTask: Task<Void, Never>?
    private var folderAccess: URL?
    private var terminating = false
    private var renderNonce = UUID().uuidString
    private var sourceAuthorized = true
    private var draftWrites = 0
    private var preservationConflict = false
    private var pageGeneration = 0

    init(drafts: WebsiteDraftStore = WebsiteDraftStore(), defaults: UserDefaults = .standard, loadTimeout: TimeInterval = 60,
         assetStore: WebsiteAssetStore = WebsiteAssetStore()) {
        self.drafts = drafts; self.defaults = defaults; self.assetStore = assetStore
        self.loadTimeout = loadTimeout.isFinite ? max(0.05, min(120, loadTimeout)) : 60
        sourceChoice = WebsiteSourceChoice(rawValue: defaults.string(forKey: "website.sourceChoice") ?? "github") ?? .github
        if let path = defaults.string(forKey: "website.folderPath") { selectedFolderURL = URL(fileURLWithPath: path) }
    }

    var pages: [WebsitePage] { document?.pages ?? [] }
    var changes: [WebsiteTextChange] { document?.changes() ?? [] }
    var hasChanges: Bool { document?.isChanged ?? false }
    var location: WebsiteLocation? { snapshot?.location ?? source?.location }
    var canSubmit: Bool { hasChanges && source != nil && sourceAuthorized && !publishing && !loading && !hasConflict && !offline && !terminating }
    var draftIsCurrent: Bool { guard let document, let draft else { return false }; return (try? document.encodedContent()) == draft.content }
    var submissionLabel: String { location?.kind == .folder ? "保存到本地项目" : "提交文案到分支" }
    var canStartFolderLoading: Bool { selectedFolderURL != nil || defaults.data(forKey: "website.folderBookmark") != nil }
    var folderDisplayName: String? { selectedFolderURL?.path ?? (canStartFolderLoading ? "上次选择的网站文件夹" : nil) }

    /// Saving a different selection is separate from opening its contents.
    /// A previous preview is released only after its pending edits are preserved.
    @discardableResult func prepareForSelectionChange() async -> Bool {
        guard !publishing, !terminating else { return false }
        generation += 1
        let request = generation
        loadTask?.cancel(); loadDeadlineTask?.cancel()
        loading = false; loadProgress = nil; loadStartedAt = nil
        do { try await preserveCurrentDraft(); try Task.checkCancellation() }
        catch { if request == generation, !(error is CancellationError) { self.error = error.localizedDescription }; return false }
        guard request == generation, !terminating else { return false }
        draftTask?.cancel(); publicationTask?.cancel()
        webView.release()
        source = nil; snapshot = nil; document = nil; preview = nil; draft = nil; previewAssets = [:]
        receipt = nil; publication = nil; error = nil; notice = nil; loadFailure = nil
        hasConflict = false; offline = false; preservationConflict = false; sourceAuthorized = false
        if let folderAccess { folderAccess.stopAccessingSecurityScopedResource(); self.folderAccess = nil }
        return true
    }

    func chooseSource(_ choice: WebsiteSourceChoice) async {
        guard choice != sourceChoice, !publishing, !terminating else { return }
        guard await prepareForSelectionChange() else { return }
        sourceChoice = choice
        defaults.set(choice.rawValue, forKey: "website.sourceChoice")
    }

    func openFolder() {
        guard !publishing, !terminating else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.message = "选择网站项目文件夹，或项目内的 public 文件夹。"
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        Task {
            guard !publishing, !terminating else { return }
            await selectFolder(directory)
        }
    }

    @discardableResult func selectFolder(_ directory: URL) async -> Bool {
        guard await prepareForSelectionChange() else { return false }
        let hasAccess = directory.startAccessingSecurityScopedResource()
        defer { if hasAccess { directory.stopAccessingSecurityScopedResource() } }
        if let bookmark = try? directory.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(bookmark, forKey: "website.folderBookmark")
        } else { defaults.removeObject(forKey: "website.folderBookmark") }
        selectedFolderURL = directory
        defaults.set(directory.path, forKey: "website.folderPath")
        sourceChoice = .folder
        defaults.set(sourceChoice.rawValue, forKey: "website.sourceChoice")
        return true
    }

    /// Compatibility entry point: restoring a folder never resolves bookmarks or reads files.
    func restoreFolder() async {
        guard sourceChoice == .folder, !terminating else { return }
        if selectedFolderURL == nil, let path = defaults.string(forKey: "website.folderPath") {
            selectedFolderURL = URL(fileURLWithPath: path)
        }
    }

    func startFolderLoading() async {
        guard sourceChoice == .folder, !loading, !publishing, !terminating else { return }
        var directory: URL?
        if let data = defaults.data(forKey: "website.folderBookmark") {
            var stale = false
            directory = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
        }
        if directory == nil { directory = selectedFolderURL }
        guard let directory else { return }
        if let folderAccess { folderAccess.stopAccessingSecurityScopedResource(); self.folderAccess = nil }
        if directory.startAccessingSecurityScopedResource() { folderAccess = directory }
        selectedFolderURL = directory
        await open(LocalFolderWebsiteSource(directory: directory), force: true)
    }

    func openGitHub(browser: GitHubBrowserModel) async {
        guard sourceChoice == .github, browser.selectionIsReady, !browser.identityMismatch,
              let account = browser.boundAccount, let repo = browser.selectedRepository, let branch = browser.selectedBranch else { return }
        await open(GitHubWebsiteSource(service: browser.service, accountID: account.id, repository: repo, branch: branch))
    }

    func clearGitHubSelection() async {
        guard sourceChoice == .github else { return }
        sourceAuthorized = false
        guard !publishing else { return }
        guard await prepareForSelectionChange() else { source = nil; return }
        notice = "已保留本机草稿。选择账号、仓库与分支后，点击“开始加载”继续。"
    }

    func open(_ newSource: any WebsiteProjectSource, force: Bool = false, restoreDraft: Bool = true,
              allowCachedFallback: Bool = true) async {
        guard !terminating, !publishing else { return }
        if !force, source?.location == newSource.location, document != nil, preview != nil,
           sourceAuthorized, loadFailure == nil, webView.errorMessage == nil { return }
        let sameSource = snapshot?.location == newSource.location && preview != nil
        generation += 1
        let request = generation
        loadTask?.cancel(); loadDeadlineTask?.cancel()
        loading = false; loadFailure = nil; timedOutGeneration = nil
        do { try await preserveCurrentDraft(); try Task.checkCancellation() }
        catch { if request == generation, !(error is CancellationError) { self.error = error.localizedDescription }; return }
        guard request == generation, !terminating else { return }
        draftTask?.cancel()
        publicationTask?.cancel()
        webView.resignEditingFocus()
        if !sameSource {
            webView.release()
            snapshot = nil; document = nil; preview = nil; draft = nil; receipt = nil; publication = nil
            hasConflict = false; offline = false; preservationConflict = false
        }
        source = newSource
        error = nil; notice = nil; loading = true
        loadStartedAt = Date()
        loadProgress = WebsiteLoadProgress(stage: newSource.location.kind == .github ? .checkingAccount : .readingContent)
        let report: WebsiteLoadProgressHandler = { [weak self] progress in
            await self?.acceptLoadProgress(progress, generation: request)
        }
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if request == generation {
                    loading = false
                    loadDeadlineTask?.cancel(); loadDeadlineTask = nil
                    if timedOutGeneration != request { loadProgress = nil; loadStartedAt = nil }
                }
            }
            do {
                let loaded: WebsiteSnapshot
                var fallbackFailure: String?
                var usedCachedFallback = false
                do { loaded = try await newSource.load(progress: report) }
                catch {
                    try Task.checkCancellation()
                    let recoverable = (error as? GitHubError) == .network || (error as? GitHubError) == .timeout || (error as? GitHubError) == .serviceUnavailable
                    if allowCachedFallback, recoverable, let github = newSource as? GitHubWebsiteSource, let cached = await github.cached() {
                        loaded = cached
                        guard request == generation, timedOutGeneration != request, !Task.isCancelled else { return }
                        usedCachedFallback = true
                        fallbackFailure = "\(loadProgress?.stage.title ?? "读取网站")失败：\(error.localizedDescription) 当前保留上次缓存，可重试刷新。"
                        notice = "当前显示已缓存的网站，草稿仍可保存；重新连接后才能提交。"
                    } else { throw error }
                }
                try Task.checkCancellation()
                guard request == generation, timedOutGeneration != request else { return }
                acceptLoadProgress(WebsiteLoadProgress(stage: .validating), generation: request)
                if sameSource, let original = snapshot, let preserved = draft, preserved.hasChanges,
                   original.contentPath != loaded.contentPath || original.resourceRoot != loaded.resourceRoot {
                    hasConflict = true
                    error = "来源中的文案位置已变化。已保留原网页与草稿，未改变草稿基准。请核对来源后再继续。"
                    notice = "可继续保留当前草稿；若要采用最新来源，请在“下一步”中明确确认放弃草稿。"
                    return
                }
                var content = loaded.content, baseline = loaded.content, baseRevision = loaded.revision
                var restoredDraft: WebsiteDraft?, restoredReceipt: WebsiteSaveReceipt?
                var conflict = false
                if restoreDraft, let saved = try await drafts.list().first(where: { $0.location == loaded.location && $0.contentPath == loaded.contentPath }) {
                    let value = try await drafts.draft(id: saved.id)
                    try Task.checkCancellation()
                    guard request == generation, timedOutGeneration != request else { return }
                    restoredDraft = value; restoredReceipt = value.receipt
                    if value.hasChanges {
                        content = value.content; baseline = value.baseContent; baseRevision = value.baseRevision
                        conflict = value.baseRevision != loaded.revision && value.baseContent != loaded.content
                    } else if value.baseRevision != loaded.revision || value.baseContent != loaded.content ||
                                (value.baseWriteBaseline != nil && value.baseWriteBaseline != WebsiteWriteBaseline(snapshot: loaded)) {
                        restoredDraft = try await drafts.adoptSnapshot(loaded, id: value.id, expectedContent: value.content, expectedReceipt: value.receipt)
                        restoredReceipt = nil
                    }
                }
                try Task.checkCancellation()
                guard request == generation, timedOutGeneration != request else { return }
                if sameSource, conflict {
                    hasConflict = true; offline = usedCachedFallback
                    error = "来源中的正式文案已更新。当前仍显示原草稿页面，草稿和原基准均已保留，提交已暂停。"
                    notice = "可继续保留草稿并核对修改；若要采用最新来源，请在“下一步”中明确确认放弃草稿。"
                    return
                }
                acceptLoadProgress(WebsiteLoadProgress(stage: .preparingPreview), generation: request)
                let value = try WebsiteDocument(content: content, originalContent: baseline)
                let preparedSnapshot = copy(loaded, content: baseline, revision: baseRevision)
                let pageID = value.pages.contains(where: { $0.id == self.selectedPageID }) ? selectedPageID : value.pages.first?.id ?? "home"
                let nonce = UUID().uuidString
                let imported = try await loadPreviewAssets(document: value, snapshot: preparedSnapshot)
                let preparedPreview = try WebsitePreviewBuilder.build(snapshot: preparedSnapshot, document: value, pageID: pageID, editing: editing, nonce: nonce, assetResources: imported)
                guard request == generation, timedOutGeneration != request, !Task.isCancelled else { return }
                // Commit a complete, validated replacement together. A refresh
                // leaves the previous DOM and document visible until this point.
                snapshot = preparedSnapshot; document = value; draft = restoredDraft; receipt = restoredReceipt
                previewAssets = imported
                selectedPageID = pageID; hasConflict = conflict; offline = usedCachedFallback
                sourceAuthorized = true; preservationConflict = false
                error = conflict ? WebsiteSourceError.changed.localizedDescription : fallbackFailure
                if !conflict, restoredDraft?.hasChanges == true { notice = "已恢复这个来源尚未提交的本机草稿。" }
                renderNonce = nonce; preview = preparedPreview; renderID = UUID().uuidString
                loadFailure = fallbackFailure
            } catch {
                guard request == generation, timedOutGeneration != request else { return }
                if !(error is CancellationError), !Task.isCancelled {
                    let stage = loadProgress?.stage.title ?? "读取网站"
                    let message = "\(stage)失败：\(error.localizedDescription) 可重新尝试，草稿会保留。"
                    self.error = message; loadFailure = message
                    if let authError = error as? GitHubError, [.authorizationChanged, .authentication, .forbidden].contains(authError) {
                        sourceAuthorized = false
                        webView.release(); preview = nil
                    }
                }
            }
        }
        loadTask = task
        loadDeadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(self?.loadTimeout ?? 60)) }
            catch { return }
            guard let self, request == generation, loading else { return }
            timedOutGeneration = request
            let stage = loadProgress?.stage.title ?? "读取网站"
            let message = "\(stage)超时（最长 \(Int(ceil(loadTimeout))) 秒）。请检查连接并重试，已有网页和草稿会保留。"
            error = message; loadFailure = message; loading = false
            loadTask?.cancel()
        }
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }

    private func acceptLoadProgress(_ progress: WebsiteLoadProgress, generation request: Int) {
        guard request == generation, loading, timedOutGeneration != request else { return }
        loadProgress = progress
    }

    func cancelLoading() {
        generation += 1
        loadTask?.cancel(); loadDeadlineTask?.cancel()
        loadDeadlineTask = nil; timedOutGeneration = nil
        loading = false; loadProgress = nil; loadStartedAt = nil; loadFailure = nil
        notice = "已取消读取网站，已有网页和草稿仍保留。"
    }

    func retryLoading() async {
        guard !loading, !publishing, let source else { return }
        await open(source, force: true, allowCachedFallback: preview == nil)
    }

    func retryPreview() async {
        guard !loading, !publishing, !terminating else { return }
        do { try rebuildPreview(); error = nil }
        catch { self.error = error.localizedDescription }
    }

    func applyEdit(id: String, value: String, nonce: String) {
        guard !publishing, !loading, nonce == renderNonce, var document else { return }
        guard document.value(for: id) != value else { return }
        do {
            try document.setValue(value, for: id)
            self.document = document
            publication = hasChanges ? WebsitePublicationStatus(state: .draft, message: "当前草稿尚未写回来源，之前的发布结果不代表这些修改。") : nil
            error = hasConflict ? WebsiteSourceError.changed.localizedDescription : nil
            draftTask?.cancel()
            let request = generation
            draftTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(450))
                    guard !Task.isCancelled, let self, request == generation else { return }
                    try await persistDraft(flush: false, cancelPending: false)
                } catch is CancellationError { }
                catch { if let self, request == generation { self.error = error.localizedDescription } }
            }
        } catch { self.error = error.localizedDescription }
    }

    func selectPage(_ pageID: String) async {
        guard pageID != selectedPageID, pages.contains(where: { $0.id == pageID }), !publishing, !terminating else { return }
        pageGeneration += 1
        let pageRequest = pageGeneration, request = generation
        do {
            try await preserveCurrentDraft()
            guard request == generation, pageRequest == pageGeneration else { return }
            selectedPageID = pageID; try rebuildPreview()
        }
        catch { self.error = error.localizedDescription }
    }

    func toggleEditing() async {
        guard !publishing, !terminating else { return }
        let request = generation
        do { try await synchronizeEdits(); guard request == generation else { return }; editing.toggle(); try rebuildPreview() }
        catch { self.error = error.localizedDescription }
    }

    func refreshPreview() async {
        guard !publishing, !terminating else { return }
        let request = generation
        do { try await preserveCurrentDraft(); guard request == generation else { return }; try rebuildPreview(); notice = "已用当前草稿刷新预览。" }
        catch { self.error = error.localizedDescription }
    }

    func reloadSource() async { await refreshWebsite() }

    func discardDraftAndReload() async {
        guard let source, !publishing else { return }
        draftTask?.cancel()
        do {
            if let draft { try await drafts.remove(id: draft.id) }
            document = nil; preview = nil; snapshot = nil; self.draft = nil; webView.release()
            await open(source, force: true, restoreDraft: false)
        } catch { self.error = error.localizedDescription }
    }

    func saveDraft() async {
        do { try await persistDraft(flush: true); notice = "草稿已保存在本机。现在可以告诉 Agent：改好了，帮我提交。" }
        catch { self.error = error.localizedDescription }
    }

    func beginReview() async {
        do {
            try await persistDraft(flush: true)
            try document?.validateForSaving()
            guard canSubmit else { return }
            reviewing = true
        } catch { self.error = error.localizedDescription }
    }

    func submit(message: String) async {
        guard canSubmit else { return }
        do { try await synchronizeEdits() }
        catch { self.error = error.localizedDescription; return }
        guard let source, canSubmit, let document, let snapshot else { return }
        webView.resignEditingFocus()
        reviewing = false; publishing = true; error = nil
        draftTask?.cancel(); draftTask = nil
        let request = generation
        do {
            let content = try document.encodedContent()
            try document.validateForSaving()
            let saved = try await drafts.save(snapshot: snapshot, content: content)
            guard request == generation else { publishing = false; return }
            draft = saved
            let task = Task { [weak self] in
                guard let self else { return }
                do {
                    let result = try await source.save(content: content, expectedRevision: saved.baseRevision, baseline: saved.baseWriteBaseline, message: message)
                    var stored: WebsiteDraft?
                    do { stored = try await drafts.markSubmitted(id: saved.id, expectedContent: content, receipt: result) }
                    catch {
                        if let latest = try? await drafts.draft(id: saved.id) {
                            stored = try? await drafts.rebasePendingAfterSubmission(id: saved.id, expectedContent: latest.content,
                                expectedBaseRevision: saved.baseRevision, submittedContent: content, receipt: result)
                        }
                    }
                    guard request == generation else { return }
                    receipt = result
                    self.snapshot = copy(snapshot, content: content, revision: result.revision, writeBaseline: result.writeBaseline)
                    if let stored {
                        draft = stored
                        var advanced = try WebsiteDocument(content: stored.content, originalContent: content)
                        if let current = self.document { try advanced.inheritUniversalCatalog(from: current) }
                        self.document = advanced
                        if stored.hasChanges {
                            notice = "来源已保存；保存期间新增的文案已保留为未提交草稿。"
                            publication = WebsitePublicationStatus(state: .draft, message: "新的草稿尚未写回，不能视为已经发布。")
                            try rebuildPreview()
                        } else {
                            notice = result.commitSHA == nil ? "已保存到本地项目。Agent 可以继续处理 Git 提交和网站发布。" : "文案已提交到所选分支，网站发布状态需要继续检查。"
                        }
                    } else {
                        hasConflict = true
                        preservationConflict = true
                        notice = "来源已保存，但草稿基准随后又有变化。磁盘上的新草稿仍保留，请核对后继续。"
                    }
                    publishing = false
                    if !hasChanges, !hasConflict { await checkPublication() }
                } catch {
                    guard request == generation else { return }
                    publishing = false
                    hasConflict = error as? WebsiteSourceError == .changed
                    self.error = error.localizedDescription
                    if let authError = error as? GitHubError, [.authorizationChanged, .authentication, .forbidden].contains(authError) { sourceAuthorized = false }
                }
            }
            publishTask = task
            await task.value
        } catch { if request == generation { publishing = false; self.error = error.localizedDescription } }
    }

    func checkPublication() async {
        if hasChanges {
            publication = WebsitePublicationStatus(state: .draft, message: "当前草稿尚未写回，之前的提交或发布结果不代表这些文字。")
            return
        }
        guard sourceAuthorized, let source, let receipt else { return }
        let request = generation, location = source.location
        do {
            let value = try await source.publicationStatus(receipt: receipt)
            guard request == generation, self.source?.location == location, self.receipt == receipt, !hasChanges else { return }
            publication = value
        } catch { if request == generation, self.receipt == receipt { self.error = error.localizedDescription } }
    }

    func refreshWebsite() async {
        guard !publishing, !loading, !terminating, document != nil else { return }
        guard let source else {
            error = "当前来源尚未连接。草稿仍保留，请重新选择来源并点击“开始加载”。"
            return
        }
        let request = generation
        await synchronizeSavedReceipt()
        guard request == generation else { return }
        // A source refresh always reads the latest source. Local draft-only
        // rendering remains a separate, explicitly named menu action.
        await open(source, force: true, allowCachedFallback: false)
        guard generation == request + 1, self.source?.location == source.location,
              !loading, loadFailure == nil, error == nil,
              !hasConflict, !offline, sourceAuthorized else { return }
        notice = hasChanges ? "已重新读取最新网页资源，未提交草稿与原基准仍保留。" : "已重新读取来源并刷新最新页面。"
        if !hasChanges {
            publicationTask?.cancel()
            publicationTask = Task { [weak self] in await self?.checkPublication() }
        }
    }

    func preserveForSourceChange() async -> Bool {
        guard !publishing, !terminating else { return false }
        let request = generation
        do {
            try await preserveCurrentDraft()
            guard request == generation else { return false }
            // These callers are leaving the web view. Keep its replacement HTML
            // current so a newly mounted WKWebView does not resurrect old text.
            try rebuildPreview()
            return true
        }
        catch is CancellationError { return false }
        catch { self.error = error.localizedDescription; return false }
    }

    func copyHandoff() async {
        do {
            try await persistDraft(flush: true)
            guard let draft else { return }
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agentshelf").path
            let dataPrefix = ProcessInfo.processInfo.environment["AGENTSHELF_DATA_DIRECTORY"].map { "AGENTSHELF_DATA_DIRECTORY=\(shellQuote($0)) " } ?? ""
            let text = "我已保存网站文案草稿，请检查修改、写回来源并跟进网站发布。\n\n来源：\(draft.location.displayName)\n草稿 ID：\(draft.id)\n\n读取草稿：\n\(dataPrefix)\(shellQuote(helper)) website show \(draft.id) --json\n\n先核对修改和基准版本，再提交；本地文件夹项目还需按项目配置完成 Git 提交与发布。"
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            notice = "已保存并复制 Agent 接手信息，粘贴到聊天即可。"
        } catch { self.error = error.localizedDescription }
    }

    func synchronizeSavedReceipt() async {
        guard !loading, !publishing else { return }
        do { try await adoptSavedReceipt() }
        catch is CancellationError { }
        catch { self.error = error.localizedDescription }
    }

    private func adoptSavedReceipt() async throws {
        guard let known = draft, let snapshot else { return }
        let request = generation
        let current = try await drafts.draft(id: known.id)
        try Task.checkCancellation()
        guard request == generation, self.draft?.id == known.id, self.snapshot?.location == snapshot.location,
              let result = current.receipt, result != receipt, let document = self.document else { return }
        let body = try document.encodedContent()
        guard !current.hasChanges || current.content == body else {
            hasConflict = true
            throw WebsiteSourceError.badDraft
        }
        var rebased = try WebsiteDocument(content: body, originalContent: current.baseContent)
        try rebased.inheritUniversalCatalog(from: document)
        draft = current; receipt = result
        self.snapshot = copy(snapshot, content: current.baseContent, revision: current.baseRevision, writeBaseline: current.baseWriteBaseline)
        self.document = rebased
        hasConflict = false
        publication = rebased.isChanged ? WebsitePublicationStatus(state: .draft, message: "Agent 已保存上一版，当前新文字仍为未提交草稿。") : nil
        notice = rebased.isChanged ? "已同步 Agent 写回后的版本，窗口中的新文字仍保留。" : "已读到 Agent 写回的结果。可以检查发布状态或刷新网站。"
    }

    func prepareForTermination() async throws {
        terminating = true
        loadTask?.cancel(); loadDeadlineTask?.cancel(); draftTask?.cancel(); publicationTask?.cancel()
        loading = false; loadProgress = nil; loadStartedAt = nil; loadFailure = nil
        loadDeadlineTask = nil; timedOutGeneration = nil
        if publishing {
            // The write task also checks publication after its receipt is saved.
            // Await only the write phase; even a cancelled OS read can remain
            // blocked indefinitely. This independent watcher keeps an outer
            // cancellation from abandoning an in-flight write receipt.
            let writeFinished = Task { @MainActor [self] in
                for await active in $publishing.values {
                    if !active { return }
                }
            }
            await writeFinished.value
        }
        generation += 1; pageGeneration += 1
        // Once publishing is false, this task can only be checking read-only
        // publication status; its source write and receipt handling are done.
        publishTask?.cancel(); publicationTask?.cancel()
        loadTask = nil; publicationTask = nil
        do { try await preserveCurrentDraft() }
        catch { terminating = false; throw error }
        webView.release()
        if let folderAccess { folderAccess.stopAccessingSecurityScopedResource() }
    }

    private func preserveCurrentDraft() async throws {
        guard document != nil, snapshot != nil else { return }
        try await persistDraft(flush: true)
    }

    private func synchronizeEdits() async throws {
        guard preview != nil, webView.isReady else { return }
        let request = generation, nonce = renderNonce
        let edits = try await webView.flush()
        try Task.checkCancellation()
        guard request == generation, nonce == renderNonce, var current = document else { throw WebsiteSourceError.changed }
        for edit in edits {
            guard edit.nonce == nonce else { throw WebsiteSourceError.changed }
            if current.value(for: edit.id) == edit.value { continue }
            try current.setValue(edit.value, for: edit.id)
        }
        document = current
        if current.isChanged { publication = WebsitePublicationStatus(state: .draft, message: "当前草稿尚未写回来源。") }
    }

    private func persistDraft(flush: Bool, cancelPending: Bool = true) async throws {
        if flush { try await synchronizeEdits() }
        if cancelPending { draftTask?.cancel(); draftTask = nil }
        try Task.checkCancellation()
        let request = generation
        try await adoptSavedReceipt()
        guard request == generation, let snapshot, let document else { return }
        guard !preservationConflict else { throw WebsiteSourceError.badDraft }
        let content = try document.encodedContent()
        draftWrites += 1; savingDraft = true
        defer { draftWrites -= 1; savingDraft = draftWrites > 0 }
        let value = try await drafts.save(snapshot: snapshot, content: content)
        guard request == generation, self.snapshot?.location == snapshot.location,
              self.snapshot?.revision == snapshot.revision, !Task.isCancelled else { return }
        draft = value
    }

    private func rebuildPreview() throws {
        guard let snapshot, let document else { return }
        unresolvedEditCount = 0
        renderNonce = UUID().uuidString
        let paths = Set(document.persistentUniversalManifest.assets.map(\.path))
        preview = try WebsitePreviewBuilder.build(snapshot: snapshot, document: document, pageID: selectedPageID, editing: editing, nonce: renderNonce,
            assetResources: previewAssets.filter { paths.contains($0.key) })
        renderID = UUID().uuidString
    }

    private func copy(_ snapshot: WebsiteSnapshot, content: String, revision: String, writeBaseline: WebsiteWriteBaseline? = nil) -> WebsiteSnapshot {
        WebsiteSnapshot(location: snapshot.location, contentPath: snapshot.contentPath, resourceRoot: snapshot.resourceRoot, revision: revision, headRevision: writeBaseline?.headRevision ?? snapshot.headRevision, content: content, resources: snapshot.resources, loadedAt: snapshot.loadedAt, websiteURL: snapshot.websiteURL)
    }

    private func loadPreviewAssets(document: WebsiteDocument, snapshot: WebsiteSnapshot) async throws -> [String: Data] {
        var result: [String: Data] = [:]
        for asset in document.universalManifest.assets {
            if let data = snapshot.resources[asset.path] {
                guard data.count == asset.byteCount,
                      SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == asset.id else { throw WebsiteSourceError.changed }
            } else { result[asset.path] = try await assetStore.data(for: asset) }
        }
        return result
    }

    func navigateUniversalRoute(_ path: String, nonce: String) async {
        guard nonce == renderNonce, !loading, !publishing, !terminating,
              let active = preview, active.isUniversal, let value = document else { return }
        let request = generation
        pageGeneration += 1
        let pageRequest = pageGeneration
        do {
            if value.isChanged { try await persistDraft(flush: false) }
            guard request == generation, pageRequest == pageGeneration, nonce == renderNonce, var latest = document else { return }
            let routePath = URLComponents(string: path)?.path ?? path
            let entry = active.pageEntries[path] ?? active.pageEntries[routePath] ?? active.entryPath
            try latest.discoverUniversalPage(.init(path: path, entryPath: entry, title: path))
            document = latest; selectedPageID = path
            try rebuildPreview()
        } catch { self.error = "这个页面的路由暂时无法接入编辑，已有草稿保留。" }
    }

    func reportUniversalStatus(_ count: Int, nonce: String) {
        guard nonce == renderNonce else { return }
        unresolvedEditCount = max(0, min(2_048, count))
    }

    func importUniversalImage(dataURL: String, requestID: String, nonce: String) async {
        guard WebsiteEditorCapabilities.images, nonce == renderNonce, !loading, !publishing, !terminating else { return }
        let request = generation
        do {
            guard dataURL.utf8.count <= 7 * 1_024 * 1_024,
                  let comma = dataURL.firstIndex(of: ","), dataURL.hasPrefix("data:"),
                  dataURL[..<comma].hasSuffix(";base64"),
                  let bytes = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) else { throw WebsiteSourceError.invalidContent }
            let type = String(dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<comma]).replacingOccurrences(of: ";base64", with: "")
            let asset = try await assetStore.importImage(data: bytes, mimeType: type)
            guard request == generation, nonce == renderNonce, !terminating, var value = document else { return }
            let registered = value.universalManifest.assets
            if !registered.contains(where: { $0.id == asset.id }),
               registered.count >= WebsiteLimits.resourceCount || registered.reduce(0, { $0 + $1.byteCount }) + asset.byteCount > WebsiteLimits.totalResourceBytes {
                throw WebsiteImageImportError.registryLimit
            }
            var required = snapshot?.resources ?? [:]
            for prior in value.persistentUniversalManifest.assets {
                if let cached = previewAssets[prior.path] { required[prior.path] = cached }
            }
            required[asset.path] = bytes
            guard required.count <= WebsiteLimits.resourceCount,
                  required.values.reduce(0, { $0 + $1.count }) <= WebsiteLimits.totalResourceBytes else { throw WebsiteImageImportError.previewBudget }
            try value.registerUniversalAsset(asset)
            document = value; previewAssets[asset.path] = bytes
            try await webView.deliverUniversalAsset(requestID: requestID, asset: asset, dataURL: dataURL, nonce: nonce)
            try await persistDraft(flush: true)
        } catch {
            guard request == generation, nonce == renderNonce, !terminating else { return }
            let message: String
            if error as? WebsiteSourceError == .invalidContent { message = "请选择有效的 PNG、JPEG 或 WebP 静态图片，边长不超过 8192 像素、总计不超过 1600 万像素。原图保持不变。" }
            else if error as? WebsiteSourceError == .oversized { message = "图片超过 5 MiB 大小限制，原图保持不变。" }
            else { message = error.localizedDescription }
            self.error = message
            await webView.rejectUniversalAsset(requestID: requestID, message: message, nonce: nonce)
        }
    }

    private func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
