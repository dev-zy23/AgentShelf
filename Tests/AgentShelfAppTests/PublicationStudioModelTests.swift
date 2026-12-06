// SPDX-License-Identifier: GPL-3.0-only
import XCTest
import Foundation
import AgentShelfMedia
@testable import AgentShelfApp

final class PublicationStudioModelTests: XCTestCase {
    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfPublicationModelTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    @MainActor
    func testTerminationWaitsForLatestInputAndMakesItReopenable() async throws {
        let root = try workspace(), store = PublicationStore(directory: root.appendingPathComponent("drafts"))
        let library = MediaLibrary(directory: root.appendingPathComponent("library"), cacheDirectory: root.appendingPathComponent("cache"))
        let model = PublicationStudioModel(library: library, store: store)
        await model.start()
        model.draft?.body = "最新输入\n最后一行，没有等待自动保存"
        let id = try XCTUnwrap(model.draft?.id)
        try await model.prepareForTermination()
        XCTAssertFalse(model.isDirty)
        let reopened = try await store.load(id: id)
        XCTAssertEqual(reopened.body, "最新输入\n最后一行，没有等待自动保存")
    }
    @MainActor
    func testConflictPreventsTerminationAndSwitchWithoutLosingLocalText() async throws {
        let root = try workspace(), store = PublicationStore(directory: root.appendingPathComponent("drafts"))
        let library = MediaLibrary(directory: root.appendingPathComponent("library"), cacheDirectory: root.appendingPathComponent("cache"))
        let model = PublicationStudioModel(library: library, store: store)
        let original = try await model.create(body: "base")
        var agent = original; agent.body = "Agent 新版本"
        _ = try await store.save(agent, expectedRevision: original.revision)
        let another = try await store.create(body: "另一个项目")
        model.draft?.body = "当前用户尚未保存的输入"
        do { try await model.prepareForTermination(); XCTFail("A conflict must veto application termination") }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }
        do { try await model.selectDraft(id: another.id); XCTFail("A conflict must veto workspace replacement") }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }
        XCTAssertEqual(model.draft?.id, original.id)
        XCTAssertEqual(model.draft?.body, "当前用户尚未保存的输入")
        XCTAssertTrue(model.isDirty)
        let saved = try await store.load(id: original.id)
        XCTAssertEqual(saved.body, "Agent 新版本")
    }
    @MainActor
    func testWorkspaceSelectBeforeMountIsNotOverwrittenByInitialLoad() async throws {
        let root = try workspace(), store = PublicationStore(directory: root.appendingPathComponent("drafts"))
        let library = MediaLibrary(directory: root.appendingPathComponent("library"), cacheDirectory: root.appendingPathComponent("cache"))
        let selected = try await store.create(body: "所属项目")
        _ = try await store.create(body: "较新的其他草稿")
        let model = PublicationStudioModel(library: library, store: store)
        try await model.selectDraft(id: selected.id)
        await model.start()
        XCTAssertEqual(model.draft?.id, selected.id)
        XCTAssertEqual(model.draft?.body, "所属项目")
    }
    @MainActor
    func testExternalCreateReturnsPersistedIDForWorkspaceAssociation() async throws {
        let root = try workspace(), store = PublicationStore(directory: root.appendingPathComponent("drafts"))
        let library = MediaLibrary(directory: root.appendingPathComponent("library"), cacheDirectory: root.appendingPathComponent("cache"))
        let model = PublicationStudioModel(library: library, store: store)
        let created = try await model.create(platform: .douyin, format: .videoPost, title: "新创作", body: "工作区文案")
        XCTAssertEqual(created.id, model.draft?.id)
        XCTAssertEqual(created.revision, 1)
        let persisted = try await store.load(id: created.id)
        XCTAssertEqual(created, persisted)
        await model.start()
        XCTAssertEqual(model.draft?.id, created.id)
        try await model.preserveBeforeLeaving()
    }
}
