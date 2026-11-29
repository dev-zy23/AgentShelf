import XCTest
@testable import AgentShelfApp
import AgentShelfWebsite

@MainActor
final class WebsiteEditorModelTests: XCTestCase {
    private let content = #"{"schemaVersion":1,"site":{"name":"Test","navigation":[{"page":"home","label":"首页","path":""},{"page":"works","label":"作品","path":"works/"},{"page":"solutions","label":"方案","path":"solutions/"},{"page":"notes","label":"随笔","path":"notes/"},{"page":"about","label":"关于","path":"about/"}]},"pages":{"home":{"title":"原始标题"},"works":{"entries":[]},"solutions":{"entries":[]},"notes":{"entries":[]},"about":{"intro":"介绍"}}}"#

    private func setup(loadTimeout: TimeInterval = 60) throws -> (URL, WebsiteDraftStore, WebsiteEditorModel) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WebsiteModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "WebsiteModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let store = WebsiteDraftStore(directory: directory.appendingPathComponent("drafts"))
        return (directory, store, WebsiteEditorModel(drafts: store, defaults: defaults, loadTimeout: loadTimeout))
    }

    private func edit(_ model: WebsiteEditorModel, title: String) throws {
        model.applyEdit(id: "/pages/home/title", value: title, nonce: try XCTUnwrap(model.preview?.nonce))
    }

    private func encoded(_ title: String) throws -> String {
        var document = try WebsiteDocument(content: content)
        try document.setValue(title, for: "/pages/home/title")
        return try document.encodedContent()
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for model operation")
    }

    func testFolderCandidatesAndSourceSwitchesNeverReadTheWebsite() async throws {
        let (directory, store, _) = try setup()
        let suite = "WebsiteManualStartTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let missingFolder = directory.appendingPathComponent("not-opened-yet")
        defaults.set("folder", forKey: "website.sourceChoice")
        defaults.set(missingFolder.path, forKey: "website.folderPath")
        let model = WebsiteEditorModel(drafts: store, defaults: defaults)
        XCTAssertEqual(model.selectedFolderURL, missingFolder)
        XCTAssertTrue(model.canStartFolderLoading)
        await model.restoreFolder()
        await model.chooseSource(.github)
        await model.chooseSource(.folder)
        XCTAssertNil(model.snapshot)
        XCTAssertNil(model.preview)
        XCTAssertNil(model.location)
        XCTAssertNil(model.error)
        XCTAssertNil(model.loadFailure, "A missing candidate path must not fail before Start Loading")
        XCTAssertFalse(model.loading)
        await model.startFolderLoading()
        XCTAssertNotNil(model.loadFailure, "Only an explicit start should attempt to read the missing path")
    }

    func testSelectingFolderWaitsForStartAndChangingSelectionPreservesDraft() async throws {
        let (directory, store, model) = try setup()
        let project = directory.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let contentURL = project.appendingPathComponent("content.json")
        try content.write(to: contentURL, atomically: true, encoding: .utf8)
        try "<html><head></head><body><!-- ZYAI_SITE_CONTENT --></body></html>"
            .write(to: project.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let selected = await model.selectFolder(project)
        XCTAssertTrue(selected)
        XCTAssertNil(model.preview)
        XCTAssertNil(model.document)
        XCTAssertNil(model.location)
        let changedBeforeStart = try encoded("选择后、开始前更新的正式文案")
        try changedBeforeStart.write(to: contentURL, atomically: true, encoding: .utf8)
        await model.startFolderLoading()
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "选择后、开始前更新的正式文案")
        let openedLocation = try XCTUnwrap(model.location)
        try edit(model, title: "应保留的未提交草稿")
        let newSelection = await model.selectFolder(directory.appendingPathComponent("different-project"))
        XCTAssertTrue(newSelection)
        XCTAssertNil(model.preview, "A previous website must not be presented as the new selection")
        XCTAssertNil(model.document)
        XCTAssertNil(model.location)
        XCTAssertNil(model.loadFailure)
        XCTAssertFalse(model.canSubmit)
        let summaries = try await store.list()
        let saved = try await store.draft(id: try XCTUnwrap(summaries.first(where: { $0.location == openedLocation })?.id))
        XCTAssertTrue(saved.content.contains("应保留的未提交草稿"))
        XCTAssertEqual(try String(contentsOf: contentURL, encoding: .utf8), changedBeforeStart)
    }

    func testInlineEditingPreservesRenderAndSavesCurrentDraft() async throws {
        let (directory, _, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        let renderID = model.renderID
        try edit(model, title: "新的中文\n第二行")
        XCTAssertEqual(model.renderID, renderID, "Keystrokes must preserve the DOM and caret")
        XCTAssertFalse(model.draftIsCurrent)
        XCTAssertEqual(model.publication?.state, .draft)
        await model.saveDraft()
        XCTAssertTrue(model.draftIsCurrent)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.renderID, renderID, "Saving in the active editor must preserve the caret")
        let canLeave = await model.preserveForSourceChange()
        XCTAssertTrue(canLeave)
        XCTAssertTrue(model.preview?.html.contains("新的中文") == true, "A replacement web view must load the latest saved text")
        await model.selectPage("works")
        XCTAssertNotEqual(model.renderID, renderID)
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "新的中文\n第二行")
    }

    func testAgentReceiptRebasesNewWindowEditsWithoutLosingThem() async throws {
        let (directory, store, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        try edit(model, title: "Agent 提交的版本")
        await model.saveDraft()
        let original = try XCTUnwrap(model.draft)
        let receipt = WebsiteSaveReceipt(location: original.location, revision: "revision-2")
        _ = try await store.markSubmitted(id: original.id, expectedContent: original.content, receipt: receipt)
        try edit(model, title: "窗口随后新增的文字")
        await model.synchronizeSavedReceipt()
        XCTAssertEqual(model.snapshot?.revision, receipt.revision)
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "窗口随后新增的文字")
        XCTAssertTrue(model.hasChanges)
        await model.saveDraft()
        XCTAssertNil(model.error)
        XCTAssertTrue(model.draftIsCurrent)
        let persisted = try await store.draft(id: original.id)
        XCTAssertEqual(persisted.baseContent, original.content)
        XCTAssertEqual(persisted.content, try encoded("窗口随后新增的文字"))
        XCTAssertEqual(persisted.receipt, receipt)
    }

    func testFreshOfficialRevisionAdoptsOnlyAnUnchangedSubmittedDraft() async throws {
        let (directory, _, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        try edit(model, title: "已提交的版本")
        await model.submit(message: "docs: update copy")
        XCTAssertFalse(model.hasChanges)
        XCTAssertNotNil(model.receipt)
        await source.setContent(try encoded("外部编辑器的新正式文案"), revision: "revision-3")
        await model.reloadSource()
        XCTAssertEqual(model.snapshot?.revision, "revision-3")
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "外部编辑器的新正式文案")
        await model.saveDraft()
        XCTAssertNil(model.error)
        XCTAssertTrue(model.draftIsCurrent)
    }

    func testSubmissionKeepsOtherWindowEditsAsPendingAgainstSuccessfulBase() async throws {
        let (directory, store, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        let initial = try XCTUnwrap(model.snapshot)
        try edit(model, title: "本次提交")
        await model.saveDraft()
        await source.setSaveDelay(100_000_000)
        let submitting = Task { await model.submit(message: "docs: update copy") }
        try await waitFor { await source.isSaving }
        let newer = try encoded("另一窗口新增的草稿")
        _ = try await store.save(snapshot: initial, content: newer)
        await submitting.value
        let current = try XCTUnwrap(model.draft)
        XCTAssertEqual(current.content, newer)
        XCTAssertTrue(current.hasChanges)
        XCTAssertEqual(current.baseRevision, model.receipt?.revision)
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "另一窗口新增的草稿")
        XCTAssertEqual(model.publication?.state, .draft)
        XCTAssertTrue(model.notice?.contains("未提交") == true)
        let persisted = try await store.draft(id: current.id)
        XCTAssertEqual(persisted, current)
    }

    func testDraftFailureStopsSourceChangeAndUnbindStopsSubmission() async throws {
        let (directory, _, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        try edit(model, title: "需要保留的文案")
        let drafts = directory.appendingPathComponent("drafts")
        try FileManager.default.removeItem(at: drafts)
        try "not a directory".write(to: drafts, atomically: true, encoding: .utf8)
        let preserved = await model.preserveForSourceChange()
        XCTAssertFalse(preserved)
        let other = MockWebsiteSource(directory: directory.appendingPathComponent("other"), content: content)
        await model.open(other)
        XCTAssertEqual(model.location, source.location)
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "需要保留的文案")
        await model.clearGitHubSelection()
        XCTAssertFalse(model.canSubmit)
        await model.submit(message: "must not write")
        let writes = await source.saveCount
        XCTAssertEqual(writes, 0)
    }

    func testLatePublicationStatusCannotOverwriteNewProject() async throws {
        let (directory, _, model) = try setup()
        let first = MockWebsiteSource(directory: directory, content: content)
        await model.open(first)
        try edit(model, title: "完成提交")
        await model.submit(message: "docs: update")
        await first.setStatusDelay(100_000_000)
        let oldStatus = Task { await model.checkPublication() }
        try await waitFor { await first.isCheckingStatus }
        let second = MockWebsiteSource(directory: directory.appendingPathComponent("second"), content: content)
        await model.open(second)
        await oldStatus.value
        XCTAssertEqual(model.location, second.location)
        XCTAssertNil(model.publication)
    }

    func testRefreshPreservesPreviousRenderAndReportsActualStageFailure() async throws {
        let (directory, _, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        let previous = try XCTUnwrap(model.preview), renderID = model.renderID
        await source.setLoadDelay(80_000_000)
        await source.setLoadFailure(.missingResource)
        let refresh = Task { await model.retryLoading() }
        try await waitFor { model.loading && model.loadProgress?.stage == .downloadingResources }
        XCTAssertEqual(model.preview, previous)
        XCTAssertEqual(model.renderID, renderID)
        XCTAssertNotNil(model.document)
        XCTAssertNotNil(model.loadStartedAt)
        XCTAssertEqual(model.loadProgress?.completed, 0)
        XCTAssertEqual(model.loadProgress?.total, 1)
        await refresh.value
        XCTAssertFalse(model.loading)
        XCTAssertTrue(model.loadFailure?.contains(WebsiteLoadProgress.Stage.downloadingResources.title) == true)
        XCTAssertEqual(model.preview, previous)
        await source.setLoadDelay(0); await source.setLoadFailure(nil)
        model.notice = "当前显示已缓存的网站，重新连接后才能提交。"
        await model.retryLoading()
        XCTAssertNil(model.loadFailure)
        XCTAssertNil(model.error)
        XCTAssertNil(model.notice, "A successful refresh must clear an earlier offline warning")
    }

    func testOverallLoadDeadlineIsFiniteAndAllowsRetry() async throws {
        let (directory, _, model) = try setup(loadTimeout: 0.08)
        let source = MockWebsiteSource(directory: directory, content: content)
        await source.setLoadDelay(5_000_000_000)
        let started = Date()
        await model.open(source)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertFalse(model.loading)
        XCTAssertNotNil(model.loadFailure)
        XCTAssertTrue(model.loadFailure?.contains("超时") == true)
        XCTAssertNil(model.preview)
        await source.setLoadDelay(0)
        await model.retryLoading()
        XCTAssertNotNil(model.preview)
        XCTAssertNil(model.loadFailure)
    }

    func testCancelRefreshKeepsExistingContentWithoutFailureAlert() async throws {
        let (directory, _, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        let original = model.preview
        await source.setLoadDelay(5_000_000_000)
        let refresh = Task { await model.retryLoading() }
        try await waitFor { model.loading }
        model.cancelLoading()
        await refresh.value
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.loadFailure)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.preview, original)
    }

    func testCancelledOldSourceCannotOverwriteNewSourceOrShowEarlyFailure() async throws {
        let (directory, _, model) = try setup()
        let first = MockWebsiteSource(directory: directory, content: content)
        await first.setLoadDelay(5_000_000_000)
        let old = Task { await model.open(first) }
        try await waitFor { model.loading }
        let second = MockWebsiteSource(directory: directory.appendingPathComponent("second"), content: content)
        await model.open(second)
        await old.value
        XCTAssertEqual(model.location, second.location)
        XCTAssertNotNil(model.preview)
        XCTAssertFalse(model.loading)
        XCTAssertNil(model.loadFailure)
        XCTAssertNil(model.error)
    }
}

private actor MockWebsiteSource: WebsiteProjectSource {
    nonisolated let location: WebsiteLocation
    private var content: String
    private var revision = "revision-1"
    private var saveDelay: UInt64 = 0
    private var statusDelay: UInt64 = 0
    private var loadDelay: UInt64 = 0
    private var loadFailure: WebsiteSourceError?
    private(set) var isSaving = false
    private(set) var isCheckingStatus = false
    private(set) var saveCount = 0
    init(directory: URL, content: String) { location = .folder(directory); self.content = content }
    func load() async throws -> WebsiteSnapshot {
        if loadDelay > 0 { try await Task.sleep(nanoseconds: loadDelay) }
        if let loadFailure { throw loadFailure }
        return WebsiteSnapshot(location: location, contentPath: "content.json", resourceRoot: "", revision: revision, content: content,
            resources: ["index.html": Data("<html><head></head><body><!-- ZYAI_SITE_CONTENT --></body></html>".utf8)])
    }
    func load(progress: WebsiteLoadProgressHandler?) async throws -> WebsiteSnapshot {
        await progress?(WebsiteLoadProgress(stage: .downloadingResources, completed: 0, total: 1))
        let result = try await load()
        await progress?(WebsiteLoadProgress(stage: .downloadingResources, completed: 1, total: 1))
        return result
    }
    func save(content: String, expectedRevision: String, message: String) async throws -> WebsiteSaveReceipt {
        guard expectedRevision == revision else { throw WebsiteSourceError.changed }
        isSaving = true
        if saveDelay > 0 { try await Task.sleep(nanoseconds: saveDelay) }
        self.content = content; revision = "revision-2"; saveCount += 1; isSaving = false
        return WebsiteSaveReceipt(location: location, revision: revision)
    }
    func publicationStatus(receipt: WebsiteSaveReceipt) async throws -> WebsitePublicationStatus {
        isCheckingStatus = true
        if statusDelay > 0 { try await Task.sleep(nanoseconds: statusDelay) }
        isCheckingStatus = false
        return WebsitePublicationStatus(state: .succeeded, message: "Mock publication completed")
    }
    func setContent(_ content: String, revision: String) { self.content = content; self.revision = revision }
    func setSaveDelay(_ value: UInt64) { saveDelay = value }
    func setStatusDelay(_ value: UInt64) { statusDelay = value }
    func setLoadDelay(_ value: UInt64) { loadDelay = value }
    func setLoadFailure(_ value: WebsiteSourceError?) { loadFailure = value }
}
