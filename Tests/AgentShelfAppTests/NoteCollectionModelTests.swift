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
        XCTAssertEqual(fixture.model.noteListReveal?.noteID, saved.id)
        XCTAssertNil(fixture.model.errorMessage)
    }

    func testAppendingCurrentCollectionImmediatelyUpdatesTheSameRecordAndCanContinue() async throws {
        let fixture = try fixture()
        let original = try await fixture.model.create(body: "原始问题与回答\n原文不覆盖", title: "同一问题", source: nil)
        let originalReveal = try XCTUnwrap(fixture.model.noteListReveal)
        let first = try await fixture.model.create(body: "后续问题一\n回答一", title: nil,
            source: "https://example.test/follow-up", appendTo: original.id)
        let firstReveal = try XCTUnwrap(fixture.model.noteListReveal)
        XCTAssertEqual(firstReveal.noteID, original.id)
        XCTAssertNotEqual(firstReveal.token, originalReveal.token)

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
        XCTAssertEqual(fixture.model.noteListReveal?.noteID, original.id)
        XCTAssertNotEqual(fixture.model.noteListReveal?.token, firstReveal.token)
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
        XCTAssertNil(fixture.model.noteListReveal, "Appending another record must not scroll away from the current reading position")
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
        XCTAssertNil(fixture.model.noteListReveal)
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

    func testNewSaveRevealsTheTopRecordAfterTheDirectoryWasPaginated() async throws {
        let fixture = try fixture()
        for index in 0..<205 { _ = try await fixture.store.create(body: "旧收藏 \(index)") }
        await fixture.model.reloadNotes()
        XCTAssertEqual(fixture.model.notes.count, 200)
        XCTAssertNil(fixture.model.noteListReveal)
        await fixture.model.loadMore()
        XCTAssertEqual(fixture.model.notes.count, 205)
        XCTAssertNil(fixture.model.noteListReveal)
        let reading = try XCTUnwrap(fixture.model.notes.last?.id)
        fixture.model.selectedIDs = [reading]
        await fixture.model.selectNote(reading)
        var stateAtReveal: (String?, Set<String>, Bool)?
        let subscription = fixture.model.$noteListReveal.compactMap { $0 }.sink { request in
            stateAtReveal = (fixture.model.current?.id, fixture.model.selectedIDs,
                fixture.model.notes.contains(where: { $0.id == request.noteID }))
        }
        defer { subscription.cancel() }

        let saved = try await fixture.model.create(body: "保存后应该立即出现在目录顶部", title: nil, source: nil)

        XCTAssertEqual(fixture.model.notes.first?.id, saved.id)
        XCTAssertEqual(fixture.model.noteListReveal?.noteID, saved.id)
        XCTAssertEqual(stateAtReveal?.0, saved.id)
        XCTAssertEqual(stateAtReveal?.1, [saved.id])
        XCTAssertEqual(stateAtReveal?.2, true)
    }

    func testConsecutiveNewSavesUseFreshTokensAndAnOldAcknowledgmentCannotConsumeTheNewOne() async throws {
        let fixture = try fixture()
        let first = try await fixture.model.create(body: "第一段收藏", title: nil, source: nil)
        let firstReveal = try XCTUnwrap(fixture.model.noteListReveal)
        let second = try await fixture.model.create(body: "第二段收藏", title: nil, source: nil)
        let secondReveal = try XCTUnwrap(fixture.model.noteListReveal)
        XCTAssertEqual(firstReveal.noteID, first.id)
        XCTAssertEqual(secondReveal.noteID, second.id)
        XCTAssertNotEqual(secondReveal.token, firstReveal.token)

        fixture.model.acknowledgeNoteListReveal(token: firstReveal.token)
        XCTAssertEqual(fixture.model.noteListReveal, secondReveal)
        fixture.model.acknowledgeNoteListReveal(token: secondReveal.token)
        XCTAssertNil(fixture.model.noteListReveal)
    }

    func testOrdinaryReloadAndLoadMoreNeverReissueARevealRequest() async throws {
        let fixture = try fixture()
        let saved = try await fixture.model.create(body: "当前已收藏的记录", title: nil, source: nil)
        let request = try XCTUnwrap(fixture.model.noteListReveal)
        await fixture.model.reloadNotes()
        await fixture.model.loadMore()
        XCTAssertEqual(fixture.model.noteListReveal, request)
        fixture.model.acknowledgeNoteListReveal(token: request.token)
        await fixture.model.reloadNotes()
        await fixture.model.selectNote(saved.id)
        fixture.model.search = "已收藏"
        await fixture.model.reloadNotes()
        XCTAssertNil(fixture.model.noteListReveal)
        try await fixture.model.save(saved, title: saved.title, body: saved.body + "\n编辑保存", source: "")
        XCTAssertNil(fixture.model.noteListReveal, "Editing a record is not a new capture or append event")
    }

    func testAppendOutsideTheCurrentSearchDoesNotPublishAReveal() async throws {
        let fixture = try fixture()
        let original = try await fixture.model.create(body: "保留当前阅读的内容", title: nil, source: nil)
        fixture.model.search = "找不到的关键词"
        await fixture.model.reloadNotes()
        XCTAssertTrue(fixture.model.notes.isEmpty)
        _ = try await fixture.model.create(body: "追加内容也不命中", title: nil, source: nil, appendTo: original.id)
        XCTAssertNil(fixture.model.noteListReveal)
        XCTAssertTrue(fixture.model.notes.isEmpty)
        XCTAssertEqual(fixture.model.current?.followUps.count, 1)
        XCTAssertEqual(fixture.model.selectedIDs, [original.id])
    }

    func testFailedCaptureOrAppendDoesNotPublishAReveal() async throws {
        let fixture = try fixture()
        for target: String? in [nil, UUID().uuidString] {
            do {
                _ = try await fixture.model.create(body: target == nil ? "  \n" : "缺失记录的追加", title: nil, source: nil, appendTo: target)
                XCTFail("Expected an invalid capture or append to fail")
            } catch { }
            XCTAssertNil(fixture.model.noteListReveal)
            XCTAssertTrue(fixture.model.notes.isEmpty)
            XCTAssertTrue(fixture.model.selectedIDs.isEmpty)
        }
    }

    func testSelectionChangedWhileTheSavedDirectoryRefreshesIsNotTakenBack() async throws {
        let fixture = try fixture()
        let reading = try await fixture.store.create(body: "原先阅读")
        let chosen = try await fixture.store.create(body: "用户刚选中的另一条")
        fixture.model.selectedIDs = [reading.id]
        await fixture.model.selectNote(reading.id)
        await fixture.model.reloadNotes()
        var changedSelection = false
        let subscription = fixture.model.$notes.dropFirst().sink { _ in
            guard !changedSelection else { return }
            changedSelection = true
            fixture.model.selectedIDs = [chosen.id]
        }
        defer { subscription.cancel() }

        _ = try await fixture.model.create(body: "保存成功但不抢用户新选择", title: nil, source: nil)

        XCTAssertTrue(changedSelection)
        XCTAssertEqual(fixture.model.selectedIDs, [chosen.id])
        XCTAssertNil(fixture.model.noteListReveal)
    }

    func testPendingRevealSurvivesAReplacementDirectoryUntilItsRowArrives() async throws {
        let fixture = try fixture()
        var replacedDirectory = false
        let subscription = fixture.model.$current.compactMap { $0 }.sink { _ in
            guard !replacedDirectory else { return }
            replacedDirectory = true
            // Model a superseding directory request whose replacement rows
            // have not committed yet when the saved selection becomes ready.
            fixture.model.notes = []
        }
        defer { subscription.cancel() }
        let saved = try await fixture.model.create(body: "不能被中间刷新漏掉的定位事件", title: nil, source: nil)
        let pending = try XCTUnwrap(fixture.model.noteListReveal)
        XCTAssertTrue(fixture.model.notes.isEmpty)
        XCTAssertEqual(pending.noteID, saved.id)
        await fixture.model.reloadNotes()
        XCTAssertTrue(fixture.model.notes.contains(where: { $0.id == saved.id }))
        XCTAssertEqual(fixture.model.noteListReveal, pending, "A reload may supply the row but must not invent a second save event")
    }

    func testQuerySelectionAndDraftChangesInvalidatePendingReveal() async throws {
        let fixture = try fixture()
        let original = try await fixture.model.create(body: "需要定位的记录", title: nil, source: nil)
        XCTAssertNotNil(fixture.model.noteListReveal)
        fixture.model.search = "新的查询"
        XCTAssertNil(fixture.model.noteListReveal)
        fixture.model.search = ""
        _ = try await fixture.model.create(body: "再次追加", title: nil, source: nil, appendTo: original.id)
        XCTAssertNotNil(fixture.model.noteListReveal)
        fixture.model.selectedIDs = []
        XCTAssertNil(fixture.model.noteListReveal)
        fixture.model.selectedIDs = [original.id]
        _ = try await fixture.model.create(body: "继续追加", title: nil, source: nil, appendTo: original.id)
        XCTAssertNotNil(fixture.model.noteListReveal)
        fixture.model.notesHaveUnsavedChanges = true
        XCTAssertNil(fixture.model.noteListReveal)
    }

    func testSearchChangedDuringSaveDoesNotCreateAStaleReveal() async throws {
        let fixture = try fixture()
        var changedSearch = false
        let subscription = fixture.model.$notes.dropFirst().sink { _ in
            guard !changedSearch else { return }
            changedSearch = true
            fixture.model.search = "用户随后输入的新查询"
        }
        defer { subscription.cancel() }
        _ = try await fixture.model.create(body: "保存时不命中的文案", title: nil, source: nil)
        XCTAssertTrue(changedSearch)
        XCTAssertEqual(fixture.model.search, "用户随后输入的新查询")
        XCTAssertNil(fixture.model.noteListReveal)
    }

    func testNewSaveRevealsSelectionWhileASupersedingDetailReadIsStillPending() async throws {
        let fixture = try fixture()
        var simulatedLaterRead = false
        let loading = fixture.model.$noteLoading.dropFirst().sink { isLoading in
            guard !isLoading, !simulatedLaterRead else { return }
            simulatedLaterRead = true
            // MainView may start a second same-ID read after create selected
            // the row. The directory must not wait for that read's current value.
            fixture.model.current = nil
        }
        var publications: [NoteListRevealRequest] = []
        let reveals = fixture.model.$noteListReveal.compactMap { $0 }.sink { publications.append($0) }
        defer { loading.cancel(); reveals.cancel() }

        let saved = try await fixture.model.create(body: "详情稍后加载也必须定位的新收藏", title: nil, source: nil)

        XCTAssertTrue(simulatedLaterRead)
        XCTAssertEqual(fixture.model.selectedIDs, [saved.id])
        XCTAssertNil(fixture.model.current)
        let request = try XCTUnwrap(fixture.model.noteListReveal)
        XCTAssertEqual(request.noteID, saved.id)
        XCTAssertEqual(publications, [request])
        await fixture.model.selectNote(saved.id)
        XCTAssertEqual(fixture.model.current, saved)
        XCTAssertEqual(fixture.model.noteListReveal, request)
        XCTAssertEqual(publications, [request], "Finishing a detail read must not invent another capture event")
    }
}
