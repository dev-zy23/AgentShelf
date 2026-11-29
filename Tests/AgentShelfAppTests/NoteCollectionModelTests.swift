import XCTest
import Combine
import AgentShelfCore
@testable import AgentShelfApp

@MainActor
final class NoteCollectionModelTests: XCTestCase {
    private struct Fixture {
        let databaseURL: URL
        let store: NoteStore
        let model: AppModel
    }

    private func fixture() throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-NoteCollectionTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("notes.sqlite3")
        let store = try NoteStore(databaseURL: url)
        return Fixture(databaseURL: url, store: store, model: AppModel(store: store))
    }

    func testNewCollectionClearsSearchAndSelectsTheSavedRecord() async throws {
        let fixture = try fixture()
        let existing = try await fixture.store.create(body: "已有收藏")
        fixture.model.selectedIDs = [existing.id]
        await fixture.model.selectNote(existing.id)
        fixture.model.search = "不会命中的检索词"
        await fixture.model.reloadNotes()
        XCTAssertTrue(fixture.model.notes.isEmpty)

        let saved = try await fixture.model.create(body: "新收藏的中文原文\n保留第二行", title: "新收藏", source: nil)

        XCTAssertEqual(fixture.model.search, "")
        XCTAssertEqual(fixture.model.selectedIDs, [saved.id])
        XCTAssertEqual(fixture.model.current, saved)
        XCTAssertTrue(fixture.model.notes.contains(where: { $0.id == saved.id }))
        XCTAssertNil(fixture.model.errorMessage)
    }

    func testAppendingCurrentCollectionImmediatelyUpdatesTheSameRecordAndCanContinue() async throws {
        let fixture = try fixture()
        let original = try await fixture.model.create(body: "原始问题与回答\n原文不覆盖", title: "同一问题", source: nil)
        let first = try await fixture.model.create(body: "后续问题一\n回答一", title: nil,
            source: "https://example.test/follow-up", appendTo: original.id)

        XCTAssertEqual(first.id, original.id)
        XCTAssertEqual(fixture.model.selectedIDs, [original.id])
        XCTAssertEqual(fixture.model.current, first)
        XCTAssertEqual(first.body, original.body)
        XCTAssertEqual(first.followUps.map(\.body), ["后续问题一\n回答一"])
        XCTAssertEqual(fixture.model.notes.first(where: { $0.id == original.id })?.followUpCount, 1)
        XCTAssertFalse(fixture.model.notesHaveUnsavedChanges)

        let second = try await fixture.model.create(body: "后续问题二\n回答二", title: nil, source: nil, appendTo: original.id)
        XCTAssertEqual(fixture.model.current, second)
        XCTAssertEqual(second.followUps.map(\.body), ["后续问题一\n回答一", "后续问题二\n回答二"])
        XCTAssertEqual(fixture.model.notes.first(where: { $0.id == original.id })?.followUpCount, 2)
        XCTAssertEqual(fixture.model.selectedIDs, [original.id])
    }

    func testAppendingAnotherRecordDoesNotReplaceTheCurrentReadingSelection() async throws {
        let fixture = try fixture()
        let target = try await fixture.store.create(body: "追加目标")
        let reading = try await fixture.store.create(body: "当前阅读，保持不变")
        fixture.model.selectedIDs = [reading.id]
        await fixture.model.selectNote(reading.id)
        await fixture.model.reloadNotes()

        let appended = try await fixture.model.create(body: "写入另一条记录的后续", title: nil, source: nil, appendTo: target.id)

        XCTAssertEqual(appended.id, target.id)
        XCTAssertEqual(appended.followUps.count, 1)
        XCTAssertEqual(fixture.model.current, reading)
        XCTAssertEqual(fixture.model.selectedIDs, [reading.id])
        XCTAssertEqual(fixture.model.notes.first(where: { $0.id == target.id })?.followUpCount, 1)
        XCTAssertEqual(fixture.model.notes.first(where: { $0.id == reading.id })?.followUpCount, 0)
    }

    func testNewCollectionDoesNotStealAnUnsavedReadingDraftOrSelection() async throws {
        let fixture = try fixture()
        let editing = try await fixture.model.create(body: "正在编辑的原文基准", title: "当前草稿", source: nil)
        fixture.model.search = "当前草稿"
        await fixture.model.reloadNotes()
        fixture.model.notesHaveUnsavedChanges = true

        let saved = try await fixture.model.create(body: "另存的新收藏", title: "另一条", source: nil)

        XCTAssertEqual(fixture.model.current, editing)
        XCTAssertEqual(fixture.model.selectedIDs, [editing.id])
        XCTAssertEqual(fixture.model.search, "当前草稿")
        XCTAssertTrue(fixture.model.notesHaveUnsavedChanges)
        let persisted = try await fixture.store.record(id: saved.id)
        XCTAssertEqual(persisted, saved, "The new collection should still be saved without replacing the active draft")
    }

    func testReloadingTheSameRecordNeverPublishesAnIntermediateNil() async throws {
        let fixture = try fixture()
        let original = try await fixture.model.create(body: "保持阅读视图的记录", title: nil, source: nil)
        let external = try NoteStore(databaseURL: fixture.databaseURL)
        let latest = try await external.append(id: original.id, body: "外部追加的后续")
        var publications: [NoteRecord?] = []
        let subscription = fixture.model.$current.dropFirst().sink { publications.append($0) }
        defer { subscription.cancel() }

        await fixture.model.selectNote(original.id)

        XCTAssertFalse(publications.isEmpty)
        XCTAssertFalse(publications.contains(where: { $0 == nil }), "A same-ID refresh must retain the mounted reading/editor view")
        XCTAssertTrue(publications.allSatisfy { $0?.id == original.id })
        XCTAssertEqual(fixture.model.current, latest)
        XCTAssertFalse(fixture.model.noteLoading)
    }

    func testDeletingTheSelectedCollectionSelectsTheNextRemainingRecord() async throws {
        let fixture = try fixture()
        for body in ["第一条", "第二条", "第三条"] { _ = try await fixture.store.create(body: body) }
        await fixture.model.reloadNotes()
        let removed = try XCTUnwrap(fixture.model.notes.first?.id)
        let next = fixture.model.notes[1].id
        fixture.model.selectedIDs = [removed]
        await fixture.model.selectNote(removed)

        await fixture.model.delete(ids: [removed])

        XCTAssertEqual(fixture.model.selectedIDs, [next])
        XCTAssertEqual(fixture.model.current?.id, next)
        XCTAssertEqual(fixture.model.notes.count, 2)
        XCTAssertFalse(fixture.model.notes.contains(where: { $0.id == removed }))
        XCTAssertNil(fixture.model.errorMessage)
        do { _ = try await fixture.store.record(id: removed); XCTFail("Expected the selected record to be deleted") }
        catch { XCTAssertEqual(error as? NoteError, .notFound) }
    }

    func testSavingAnOldBaselineAfterExternalAppendDoesNotBypassConflict() async throws {
        let fixture = try fixture()
        let baseline = try await fixture.model.create(body: "必须保留的原文", title: "原始标题", source: nil)
        fixture.model.notesHaveUnsavedChanges = true
        let external = try NoteStore(databaseURL: fixture.databaseURL)
        let appended = try await external.append(id: baseline.id, body: "另一窗口或 CLI 的新增内容")
        XCTAssertNotEqual(appended.updatedAt, baseline.updatedAt)

        do {
            try await fixture.model.save(baseline, title: "不应写入的旧草稿标题", body: "不应覆盖的旧草稿正文", source: "")
            XCTFail("Expected optimistic concurrency to reject the stale baseline")
        } catch { XCTAssertEqual(error as? NoteError, .conflict) }

        let persisted = try await fixture.store.record(id: baseline.id)
        XCTAssertEqual(persisted, appended)
        XCTAssertEqual(persisted.body, baseline.body)
        XCTAssertEqual(persisted.title, baseline.title)
        XCTAssertEqual(persisted.followUps.map(\.body), ["另一窗口或 CLI 的新增内容"])
        XCTAssertEqual(fixture.model.current, baseline)
        XCTAssertTrue(fixture.model.notesHaveUnsavedChanges)
    }
}
