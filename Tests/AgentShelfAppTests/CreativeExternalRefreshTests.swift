// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class CreativeExternalRefreshTests: XCTestCase {
    private func setup(create: Bool = true) async throws -> CreativeWorkspaceTestSupport.Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfExternalRefresh-" + UUID().uuidString)
        let f = try CreativeWorkspaceTestSupport.fixture(in: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        addTeardownBlock { try? await f.workspace.prepareForTermination() }
        if create { await f.workspace.create(); XCTAssertNil(f.workspace.error) }
        return f
    }
    private func waitUntil(_ label: String, timeout: TimeInterval = 8, _ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate(), label)
    }
    private func service(_ f: CreativeWorkspaceTestSupport.Fixture) -> CreativeAgentService {
        CreativeAgentService(library: f.library, projects: f.store, publications: f.publications,
                             directory: f.directory.appendingPathComponent("Agent"))
    }

    func testDirectoryAtomicRenameMakesExternalVideoVisibleAndCreatesOnlyOneMissingTimeline() async throws {
        let f = try await setup(), movie = try await CreativeWorkspaceTestSupport.movie(in: f.directory)
        let original = try Data(contentsOf: movie)
        await f.workspace.startExternalMonitoring()
        let asset = try await f.library.importAsset(from: movie)
        var project = try XCTUnwrap(f.workspace.current)
        project.assetIDs.append(asset.id)
        _ = try await f.store.save(project, expectedRevision: project.revision) // fsync + atomic rename
        try await waitUntil("Actual directory notification must replace the empty video state") {
            f.workspace.videos.count == 1 && f.workspace.video.project != nil && !f.workspace.busy && !f.workspace.externalUpdatePending
        }
        XCTAssertNil(f.workspace.error)
        XCTAssertEqual(f.workspace.video.recipe.clips.map(\.assetID), [asset.id])
        let timelineID = try XCTUnwrap(f.workspace.current?.videoProjectID), revision = try XCTUnwrap(f.workspace.current?.revision)
        for _ in 0..<5 { f.workspace.requestExternalRefresh() }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(f.workspace.current?.videoProjectID, timelineID)
        XCTAssertEqual(f.workspace.current?.revision, revision)
        let documents = try await f.library.listProjects(kind: .video)
        XCTAssertEqual(documents.count, 1)
        XCTAssertEqual(try Data(contentsOf: movie), original)
    }

    func testNewVideoOriginalRefreshesCatalogButDoesNotAppendToExistingEditedTimeline() async throws {
        let f = try await setup()
        let first = try await CreativeWorkspaceTestSupport.movie(in: f.directory, name: "第一段")
        await f.workspace.importFiles([first])
        f.workspace.video.recipe.clips[0].trimStart = 0.1
        f.workspace.video.recipe.clips[0].speed = 2
        try await f.workspace.flush()
        let edited = f.workspace.video.recipe
        await f.workspace.startExternalMonitoring()
        let second = try await CreativeWorkspaceTestSupport.movie(in: f.directory, name: "新素材", red: 130)
        let project = try XCTUnwrap(f.workspace.current)
        _ = try await service(f).invoke("import_asset", arguments: .object([
            "project_id": .string(project.id), "expected_revision": .number(Double(project.revision)), "path": .string(second.path)
        ]))
        try await waitUntil("New source should become available without changing existing cuts") {
            f.workspace.videos.count == 2 && f.workspace.video.assets.filter { $0.kind == .video }.count == 2 && !f.workspace.busy
        }
        XCTAssertEqual(f.workspace.video.recipe, edited)
        XCTAssertEqual(f.workspace.video.recipe.clips.count, 1)
    }

    func testChildOnlyRevisionsReloadWithoutChangingTabImageOrDraftSelection() async throws {
        let f = try await setup()
        let first = try CreativeWorkspaceTestSupport.png(in: f.directory, name: "第一张", red: 0.8, blue: 0.1)
        let second = try CreativeWorkspaceTestSupport.png(in: f.directory, name: "第二张", red: 0.1, blue: 0.8)
        await f.workspace.importFiles([first, second])
        let selectedImage = try XCTUnwrap(f.workspace.images.last)
        await f.workspace.selectImage(selectedImage)
        f.workspace.page = .publication
        let parentRevision = try XCTUnwrap(f.workspace.current?.revision), draftID = try XCTUnwrap(f.workspace.publication.draft?.id)
        await f.workspace.startExternalMonitoring()
        var image = try XCTUnwrap(f.workspace.image.project)
        var recipe = try image.decodeRecipe(ImageRecipe.self); recipe.adjustments.exposure = 0.35
        try image.setRecipe(recipe); _ = try await f.library.saveProject(image, expectedRevision: image.revision)
        var draft = try await f.publications.load(id: draftID); draft.body = "外部 Agent 新正文"
        _ = try await f.publications.save(draft, expectedRevision: draft.revision)
        try await waitUntil("Child revisions must be checked even when parent revision did not change") {
            f.workspace.publication.draft?.body == "外部 Agent 新正文" && f.workspace.image.recipe.adjustments.exposure == 0.35
        }
        XCTAssertEqual(f.workspace.current?.revision, parentRevision)
        XCTAssertEqual(f.workspace.page, .publication)
        XCTAssertEqual(f.workspace.selectedImageID, selectedImage.id)
        XCTAssertEqual(f.workspace.publication.draft?.id, draftID)
    }

    func testManualTitleDefersRefreshUntilExplicitSaveWithoutAutomaticallySavingIt() async throws {
        let f = try await setup(), draftID = try XCTUnwrap(f.workspace.publication.draft?.id)
        let projectID = try XCTUnwrap(f.workspace.current?.id), originalTitle = f.workspace.title
        f.workspace.title = "尚未保存的项目名"
        await f.workspace.startExternalMonitoring()
        var draft = try await f.publications.load(id: draftID); draft.body = "Agent 更新"
        _ = try await f.publications.save(draft, expectedRevision: draft.revision)
        try await waitUntil("Dirty title must defer automatic adoption") { f.workspace.externalUpdatePending }
        XCTAssertEqual(f.workspace.title, "尚未保存的项目名")
        XCTAssertNotEqual(f.workspace.publication.draft?.body, "Agent 更新")
        let beforeSave = try await f.store.load(id: projectID)
        XCTAssertEqual(beforeSave.title, originalTitle)
        await f.workspace.rename()
        try await waitUntil("Idle retry should apply a pending external revision after explicit save") {
            f.workspace.publication.draft?.body == "Agent 更新" && !f.workspace.externalUpdatePending
        }
        XCTAssertEqual(f.workspace.title, "尚未保存的项目名")
    }

    func testBusyAgentOperationDefersAndIdleRetryAppliesWithoutAnotherFileEvent() async throws {
        let f = try await setup(), draftID = try XCTUnwrap(f.workspace.publication.draft?.id)
        await f.workspace.startExternalMonitoring()
        f.workspace.agentWorking = true
        var draft = try await f.publications.load(id: draftID); draft.body = "等待处理中结束"
        _ = try await f.publications.save(draft, expectedRevision: draft.revision)
        try await waitUntil("Busy operation must retain a pending update") { f.workspace.externalUpdatePending }
        XCTAssertNotEqual(f.workspace.publication.draft?.body, draft.body)
        f.workspace.agentWorking = false
        try await waitUntil("Pending retry must work without another file write") { f.workspace.publication.draft?.body == draft.body }
        XCTAssertNil(f.workspace.error)
    }

    func testImageDirtyInputAndItsAutosavedConflictCopyAreNeverOverwrittenByProbe() async throws {
        let f = try await setup(), source = try CreativeWorkspaceTestSupport.png(in: f.directory, name: "原图", red: 0.7, blue: 0.2)
        await f.workspace.importFiles([source])
        let base = try XCTUnwrap(f.workspace.image.project)
        await f.workspace.startExternalMonitoring()
        f.workspace.image.change("手工编辑") { $0.adjustments.exposure = 0.8 }
        var agent = base, recipe = try base.decodeRecipe(ImageRecipe.self); recipe.adjustments.exposure = -0.3
        try agent.setRecipe(recipe); _ = try await f.library.saveProject(agent, expectedRevision: base.revision)
        try await waitUntil("Local image edits must hold the external update") { f.workspace.externalUpdatePending }
        XCTAssertEqual(f.workspace.image.recipe.adjustments.exposure, 0.8, accuracy: 0.001)
        // Existing image autosave may intentionally preserve a conflict copy.
        // The refresh must not replace it before the workspace links that copy.
        try await waitUntil("Image autosave should settle") { !f.workspace.image.hasUnsavedChanges && !f.workspace.image.saving }
        XCTAssertEqual(f.workspace.image.recipe.adjustments.exposure, 0.8, accuracy: 0.001)
        try await f.workspace.flush()
        f.workspace.requestExternalRefresh()
        try await waitUntil("Explicit workspace save should clear the pending comparison") { !f.workspace.externalUpdatePending && !f.workspace.busy }
        XCTAssertEqual(f.workspace.image.recipe.adjustments.exposure, 0.8, accuracy: 0.001)
        let retainedAgent = try await f.library.project(id: base.id)
        XCTAssertEqual(try retainedAgent.decodeRecipe(ImageRecipe.self).adjustments.exposure, -0.3, accuracy: 0.001)
    }

    func testExternalNewProjectIsDiscoveredAndStoppedMonitorCannotApplyLateChanges() async throws {
        let f = try await setup(create: false)
        await f.workspace.start()
        await f.workspace.startExternalMonitoring()
        let result = try await service(f).invoke("create_project", arguments: .object(["title": .string("外部新项目")]))
        guard case .object(let fields) = result, let raw = fields["project"] else { return XCTFail() }
        let project = try raw.decode(CreativeProject.self)
        try await waitUntil("An already-open empty app must discover an external project") { f.workspace.current?.id == project.id }
        let draftID = try XCTUnwrap(f.workspace.publication.draft?.id), oldText = f.workspace.publication.draft?.body
        f.workspace.stopExternalMonitoring()
        var draft = try await f.publications.load(id: draftID); draft.body = "停止后外部修改"
        _ = try await f.publications.save(draft, expectedRevision: draft.revision)
        f.workspace.requestExternalRefresh()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(f.workspace.publication.draft?.body, oldText)
    }

    func testExternalNewDraftDoesNotChangeTheUsersCurrentDraftSelection() async throws {
        let f = try await setup(), project = try XCTUnwrap(f.workspace.current), selected = f.workspace.publication.draft?.id
        await f.workspace.startExternalMonitoring()
        _ = try await service(f).invoke("create_draft", arguments: .object([
            "project_id": .string(project.id), "expected_revision": .number(Double(project.revision)),
            "platform": .string("douyin"), "format": .string("videoPost")
        ]))
        try await waitUntil("The new draft should enter this project's picker") { f.workspace.publicationChoices.count == 2 && !f.workspace.busy }
        XCTAssertEqual(f.workspace.publication.draft?.id, selected)
        XCTAssertNotEqual(f.workspace.current?.publicationDraftID, selected)
    }

    func testVideoRefreshProtectionDistinguishesEmptyDraftFromRecordingAndUncommittedWork() {
        XCTAssertFalse(StudioRefreshProtection.videoBlocks(projectExists: false, dirty: true, working: false,
            recording: false, uncommittedRecording: false, switching: false), "The empty initial video model reports dirty but must not prevent discovery")
        for blocked in [
            StudioRefreshProtection.videoBlocks(projectExists: true, dirty: true, working: false, recording: false, uncommittedRecording: false, switching: false),
            StudioRefreshProtection.videoBlocks(projectExists: false, dirty: false, working: true, recording: false, uncommittedRecording: false, switching: false),
            StudioRefreshProtection.videoBlocks(projectExists: false, dirty: false, working: false, recording: true, uncommittedRecording: false, switching: false),
            StudioRefreshProtection.videoBlocks(projectExists: false, dirty: false, working: false, recording: false, uncommittedRecording: true, switching: false),
            StudioRefreshProtection.videoBlocks(projectExists: false, dirty: false, working: false, recording: false, uncommittedRecording: false, switching: true)
        ] { XCTAssertTrue(blocked) }
    }
}
