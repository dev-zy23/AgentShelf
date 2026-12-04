import XCTest
import CryptoKit
@testable import AgentShelfApp
import AgentShelfWebsite
import AgentShelfGitHub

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

    func testExplicitRefreshReadsNewCodeAndKeepsTheDraftBaseAndSelectedPage() async throws {
        let (directory, store, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        try edit(model, title: "未提交的中文草稿")
        await model.selectPage("works")
        let originalDraft = try XCTUnwrap(model.draft)
        let originalRender = model.renderID
        await source.setResources([
            "index.html": Data("<html><head></head><body><!-- ZYAI_SITE_CONTENT --></body></html>".utf8),
            "style.css": Data("body{color:#123456}".utf8),
            "space.js": Data("window.sourceVersion=2;".utf8)
        ], headRevision: "head-2")

        await model.refreshWebsite()

        let loads = await source.loadCount
        XCTAssertEqual(loads, 2, "An explicit refresh must read the source even with pending edits")
        XCTAssertEqual(model.snapshot?.resources["style.css"], Data("body{color:#123456}".utf8))
        XCTAssertEqual(model.preview?.resources["space.js"], Data("window.sourceVersion=2;".utf8))
        XCTAssertEqual(model.snapshot?.headRevision, "head-2")
        XCTAssertEqual(model.selectedPageID, "works")
        XCTAssertNotEqual(model.renderID, originalRender)
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "未提交的中文草稿")
        XCTAssertEqual(model.draft?.baseRevision, originalDraft.baseRevision)
        XCTAssertEqual(model.draft?.baseContent, originalDraft.baseContent)
        XCTAssertTrue(model.hasChanges)
        XCTAssertFalse(model.hasConflict)
        XCTAssertTrue(model.canSubmit)
        let persisted = try await store.draft(id: originalDraft.id)
        XCTAssertEqual(persisted.content, model.draft?.content)
        XCTAssertEqual(persisted.baseRevision, originalDraft.baseRevision)
        let writes = await source.saveCount
        XCTAssertEqual(writes, 0)
    }

    func testExplicitFolderRefreshRereadsStylesAndScriptsWithoutWritingOfficialContent() async throws {
        let (directory, store, model) = try setup()
        let project = directory.appendingPathComponent("refresh-project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let contentURL = project.appendingPathComponent("content.json")
        try content.write(to: contentURL, atomically: true, encoding: .utf8)
        try "<html><head></head><body><!-- ZYAI_SITE_CONTENT --></body></html>"
            .write(to: project.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "body{color:black}".write(to: project.appendingPathComponent("style.css"), atomically: true, encoding: .utf8)
        try "window.version=1;".write(to: project.appendingPathComponent("space.js"), atomically: true, encoding: .utf8)
        await model.open(LocalFolderWebsiteSource(directory: project, lockDirectory: directory.appendingPathComponent("locks")))
        let originalRevision = try XCTUnwrap(model.snapshot?.revision)
        try edit(model, title: "文件夹中的待提交草稿")
        try "body{color:blue}".write(to: project.appendingPathComponent("style.css"), atomically: true, encoding: .utf8)
        try "window.version=2;".write(to: project.appendingPathComponent("space.js"), atomically: true, encoding: .utf8)

        await model.refreshWebsite()

        XCTAssertEqual(model.preview?.resources["style.css"], Data("body{color:blue}".utf8))
        XCTAssertEqual(model.preview?.resources["space.js"], Data("window.version=2;".utf8))
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "文件夹中的待提交草稿")
        XCTAssertEqual(model.draft?.baseRevision, originalRevision)
        let draft = try await store.draft(id: try XCTUnwrap(model.draft?.id))
        XCTAssertEqual(draft.baseRevision, originalRevision)
        XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(try String(contentsOf: contentURL, encoding: .utf8), content)
    }

    func testExplicitRefreshWithChangedOfficialTextKeepsOldPageAndOriginalDraftBase() async throws {
        let (directory, store, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        try edit(model, title: "必须保留的窗口文字")
        await model.saveDraft()
        let originalSnapshot = model.snapshot, originalPreview = model.preview, originalRender = model.renderID
        let originalDraft = try XCTUnwrap(model.draft)
        await source.setContent(try encoded("外部已修改的正式文字"), revision: "revision-3")

        await model.refreshWebsite()

        XCTAssertEqual(model.snapshot, originalSnapshot)
        XCTAssertEqual(model.preview, originalPreview)
        XCTAssertEqual(model.renderID, originalRender)
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "必须保留的窗口文字")
        XCTAssertEqual(model.draft?.baseRevision, originalDraft.baseRevision)
        XCTAssertEqual(model.draft?.baseContent, originalDraft.baseContent)
        XCTAssertTrue(model.hasConflict)
        XCTAssertFalse(model.canSubmit)
        XCTAssertNil(model.loadFailure, "A detected conflict is a user decision, not a failed network read")
        XCTAssertTrue(model.error?.contains("提交已暂停") == true)
        XCTAssertTrue(model.notice?.contains("继续保留") == true)
        let persisted = try await store.draft(id: originalDraft.id)
        XCTAssertEqual(persisted.baseRevision, originalDraft.baseRevision)
        XCTAssertEqual(persisted.content, originalDraft.content)
        let writes = await source.saveCount
        XCTAssertEqual(writes, 0)
    }

    func testExplicitRefreshAdoptsFreshOfficialTextWhenThereAreNoPendingEdits() async throws {
        let (directory, _, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        await model.selectPage("works")
        await source.setContent(try encoded("最新正式标题"), revision: "revision-4")

        await model.refreshWebsite()

        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "最新正式标题")
        XCTAssertEqual(model.snapshot?.revision, "revision-4")
        XCTAssertEqual(model.selectedPageID, "works")
        XCTAssertFalse(model.hasChanges)
        XCTAssertFalse(model.hasConflict)
        XCTAssertNil(model.error)
        XCTAssertNil(model.loadFailure)
    }

    func testFailedOrCancelledExplicitRefreshDoesNotClearAnExistingConflictOrReplaceItsPage() async throws {
        let (directory, store, model) = try setup()
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        try edit(model, title: "发生冲突后仍须保留")
        await source.setContent(try encoded("另外一方的正式文案"), revision: "revision-3")
        await model.refreshWebsite()
        XCTAssertTrue(model.hasConflict)
        let originalPreview = model.preview, originalRender = model.renderID
        let originalDraft = try XCTUnwrap(model.draft)

        await source.setLoadFailure(.missingResource)
        await model.refreshWebsite()
        XCTAssertTrue(model.hasConflict)
        XCTAssertFalse(model.canSubmit)
        XCTAssertEqual(model.preview, originalPreview)
        XCTAssertEqual(model.renderID, originalRender)
        XCTAssertNotNil(model.loadFailure)

        await source.setLoadFailure(nil)
        await source.setLoadDelay(5_000_000_000)
        let refresh = Task { await model.refreshWebsite() }
        try await waitFor { model.loading }
        model.cancelLoading()
        await refresh.value
        XCTAssertTrue(model.hasConflict)
        XCTAssertFalse(model.canSubmit)
        XCTAssertEqual(model.preview, originalPreview)
        XCTAssertEqual(model.renderID, originalRender)
        XCTAssertNil(model.loadFailure)
        XCTAssertTrue(model.notice?.contains("已取消") == true, "Cancellation must not become a success message")
        let persisted = try await store.draft(id: originalDraft.id)
        XCTAssertEqual(persisted.baseRevision, originalDraft.baseRevision)
        XCTAssertEqual(persisted.content, originalDraft.content)
    }

    func testExplicitRefreshTimeoutKeepsPendingDraftAndPreviousRender() async throws {
        let (directory, store, model) = try setup(loadTimeout: 0.08)
        let source = MockWebsiteSource(directory: directory, content: content)
        await model.open(source)
        try edit(model, title: "超时后不能丢的文字")
        let originalPreview = model.preview, originalRender = model.renderID
        await source.setLoadDelay(5_000_000_000)
        await model.refreshWebsite()
        XCTAssertFalse(model.loading)
        XCTAssertTrue(model.loadFailure?.contains("超时") == true)
        XCTAssertEqual(model.preview, originalPreview)
        XCTAssertEqual(model.renderID, originalRender)
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "超时后不能丢的文字")
        let draft = try await store.draft(id: try XCTUnwrap(model.draft?.id))
        XCTAssertTrue(draft.hasChanges)
        XCTAssertEqual(draft.baseRevision, "revision-1")
        XCTAssertTrue(draft.content.contains("超时后不能丢的文字"))
    }

    func testExplicitGitHubRefreshFailureKeepsDisplayedPageInsteadOfReplacingItWithCachedSnapshot() async throws {
        let (directory, _, model) = try setup()
        let fixture = try githubSource(directory: directory)
        await model.open(fixture.source)
        XCTAssertNotNil(model.preview)
        let cached = await fixture.source.cached()
        XCTAssertNotNil(cached)
        try edit(model, title: "联网失败前的待提交文字")
        let originalSnapshot = model.snapshot, originalPreview = model.preview, originalRender = model.renderID
        try Data().write(to: fixture.failureFlag)

        await model.refreshWebsite()

        XCTAssertNotNil(model.loadFailure, "A deliberate fresh read must report its failure instead of presenting a cache as fresh")
        XCTAssertEqual(model.snapshot, originalSnapshot)
        XCTAssertEqual(model.preview, originalPreview)
        XCTAssertEqual(model.renderID, originalRender)
        XCTAssertFalse(model.offline, "The displayed page is retained, not replaced by the cache fallback")
        XCTAssertEqual(model.document?.value(for: "/pages/home/title"), "联网失败前的待提交文字")
        XCTAssertTrue(model.draft?.hasChanges == true)
    }

    private func githubSource(directory: URL) throws -> (source: GitHubWebsiteSource, failureFlag: URL) {
        let root = directory.appendingPathComponent("fake-github")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let head = String(repeating: "1", count: 40), tree = String(repeating: "2", count: 40)
        var responses: [String: Any] = [
            "user": ["id": 123],
            "repos/fixture/site/commits/main": ["sha": head, "commit": ["tree": ["sha": tree]]],
            "repos/fixture/site/pages": ["html_url": "https://example.com/"]
        ]
        var entries: [[String: Any]] = []
        let files = ["content.json": Data(content.utf8),
            "index.html": Data("<html><head></head><body><!-- ZYAI_SITE_CONTENT --></body></html>".utf8)]
        for (path, data) in files {
            var object = Data("blob \(data.count)\0".utf8); object.append(data)
            let sha = Insecure.SHA1.hash(data: object).map { String(format: "%02x", $0) }.joined()
            entries.append(["path": path, "mode": "100644", "type": "blob", "sha": sha, "size": data.count])
            responses["repos/fixture/site/git/blobs/" + sha] = ["sha": sha, "size": data.count,
                "encoding": "base64", "content": data.base64EncodedString()]
        }
        responses["repos/fixture/site/git/trees/" + tree] = ["truncated": false, "tree": entries]
        try JSONSerialization.data(withJSONObject: responses).write(to: root.appendingPathComponent("responses.json"))
        let executable = root.appendingPathComponent("fake-gh")
        try #"""
        #!/usr/bin/python3
        import json, pathlib, sys
        root = pathlib.Path(__file__).parent
        if (root/'fail').exists():
            print('error connecting to api.github.com', file=sys.stderr)
            sys.exit(1)
        args = sys.argv[1:]
        if '--method' not in args or args[args.index('--method')+1] != 'GET':
            print('HTTP 403 unexpected write', file=sys.stderr)
            sys.exit(1)
        endpoint = args[args.index('--method')+2]
        responses = json.loads((root/'responses.json').read_text())
        if endpoint not in responses:
            print('HTTP 404 Not Found', file=sys.stderr)
            sys.exit(1)
        print(json.dumps(responses[endpoint]))
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let service = GitHubService(cacheDirectory: root, executableURL: executable)
        return (GitHubWebsiteSource(service: service, accountID: 123, repository: "fixture/site", branch: "main", cacheDirectory: root),
            root.appendingPathComponent("fail"))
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
    private var resources = ["index.html": Data("<html><head></head><body><!-- ZYAI_SITE_CONTENT --></body></html>".utf8)]
    private var headRevision = "head-1"
    private(set) var isSaving = false
    private(set) var isCheckingStatus = false
    private(set) var saveCount = 0
    private(set) var loadCount = 0
    init(directory: URL, content: String) { location = .folder(directory); self.content = content }
    func load() async throws -> WebsiteSnapshot {
        loadCount += 1
        if loadDelay > 0 { try await Task.sleep(nanoseconds: loadDelay) }
        if let loadFailure { throw loadFailure }
        return WebsiteSnapshot(location: location, contentPath: "content.json", resourceRoot: "", revision: revision, headRevision: headRevision,
            content: content, resources: resources)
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
    func setResources(_ value: [String: Data], headRevision: String) { resources = value; self.headRevision = headRevision }
}
