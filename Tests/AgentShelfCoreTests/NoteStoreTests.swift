import XCTest
@testable import AgentShelfCore

final class NoteStoreTests: XCTestCase {
    private func location() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("notes.sqlite3")
    }

    func testChineseLongBodyFollowUpsAndOriginalPreservation() async throws {
        let url = try location()
        let store = try NoteStore(databaseURL: url)
        let body = "\n  一个问题标题\n\n" + String(repeating: "中文问答的长正文。", count: 12_500) + "\n最末尾独特检索针\n\0空字符之后的文本\n"
        let note = try await store.create(body: body, sourceURL: "https://example.com/questions/中文")
        XCTAssertEqual(note.title, "一个问题标题")
        XCTAssertEqual(note.body, body)
        let tailResults = try await store.list(search: "最末尾独特检索针")
        XCTAssertEqual(tailResults.map(\.id), [note.id])
        let nullResults = try await store.list(search: "空字符之后")
        XCTAssertEqual(nullResults.count, 1)
        let updated = try await store.append(id: note.id, body: "后续问题：多个 Agent 的上下文如何共享？\n回答：追加记录。", sourceURL: "https://example.com/follow-up")
        XCTAssertEqual(updated.followUps.count, 1)
        XCTAssertEqual(updated.body, body)
        let followUpResults = try await store.list(search: "上下文如何共享")
        XCTAssertEqual(followUpResults.first?.followUpCount, 1)
        let reopened = try NoteStore(databaseURL: url)
        let record = try await reopened.record(id: note.id)
        XCTAssertEqual(record, updated)
        XCTAssertLessThanOrEqual(tailResults[0].preview.count, 180)
    }

    func testEditingSearchLiteralWildcardsAndMarkdownFences() async throws {
        let store = try NoteStore(databaseURL: location())
        let original = "问题\n```swift\nlet value = 42\n```\n四个围栏 ````\n"
        let note = try await store.create(body: original, title: "Code *问题*", sourceURL: nil)
        let edited = try await store.update(id: note.id, title: "Café 100%_完成", body: original + "编辑后的末尾", sourceURL: "https://example.com/source")
        let added = try await store.append(id: note.id, body: "  保留前后空白  \n", sourceURL: nil)
        let accent = try await store.list(search: "cafe 完成")
        XCTAssertEqual(accent.count, 1)
        let literal = try await store.list(search: "%_")
        XCTAssertEqual(literal.count, 1)
        _ = try await store.create(body: "没有通配符的其他记录")
        let literalAfter = try await store.list(search: "%_")
        XCTAssertEqual(literalAfter.count, 1)
        let markdown = MarkdownExporter.render([added])
        XCTAssertTrue(markdown.contains("`````text\n"))
        XCTAssertTrue(markdown.contains(edited.body))
        XCTAssertTrue(markdown.contains("  保留前后空白  \n"))
        XCTAssertTrue(markdown.contains("来源：<https://example.com/source>"))
        XCTAssertTrue(markdown.contains("### 后续问答 1"))
        XCTAssertTrue(markdown.hasSuffix("\n"))
    }

    func testConcurrentSavesAndAppendsAcrossConnections() async throws {
        let url = try location()
        let first = try NoteStore(databaseURL: url)
        let second = try NoteStore(databaseURL: url)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<50 {
                let store = index.isMultiple(of: 2) ? first : second
                group.addTask { _ = try await store.create(body: "连续保存 \(index)\n原文不可覆盖") }
            }
            try await group.waitForAll()
        }
        let notes = try await first.list(limit: 100)
        XCTAssertEqual(notes.count, 50)
        XCTAssertEqual(Set(notes.map(\.id)).count, 50)
        let id = try XCTUnwrap(notes.first?.id)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                let store = index.isMultiple(of: 2) ? first : second
                group.addTask { _ = try await store.append(id: id, body: "第\(index)次后续，独有检索词\(index)") }
            }
            try await group.waitForAll()
        }
        let appended = try await second.record(id: id)
        XCTAssertEqual(appended.followUps.count, 12)
        let search = try await first.list(search: "独有检索词11")
        XCTAssertEqual(search.first?.id, id)
        let page = try await first.list(limit: 10, offset: 10)
        XCTAssertEqual(page.count, 10)
        XCTAssertTrue(Set(page.map(\.id)).isDisjoint(with: Set(notes.prefix(10).map(\.id))))
    }

    func testInvalidInputLeavesPreviousRecordIntactAndDeleteCascades() async throws {
        let store = try NoteStore(databaseURL: location())
        let note = try await store.create(body: "原文")
        do {
            _ = try await store.create(body: " \n\t")
            XCTFail("Expected empty input rejection")
        } catch { XCTAssertEqual(error as? NoteError, .emptyText) }
        do {
            _ = try await store.create(body: String(repeating: "a", count: NoteError.maximumTextBytes + 1))
            XCTFail("Expected size rejection")
        } catch { XCTAssertEqual(error as? NoteError, .textTooLarge) }
        for badURL in ["file:///etc/passwd", "javascript:alert(1)", "https://", "https://exa mple.com", "not-a-link"] {
            do {
                _ = try await store.update(id: note.id, title: "changed", body: "changed", sourceURL: badURL)
                XCTFail("Expected invalid URL rejection: \(badURL)")
            } catch { XCTAssertEqual(error as? NoteError, .invalidSourceURL) }
        }
        let unchanged = try await store.record(id: note.id)
        XCTAssertEqual(unchanged, note)
        _ = try await store.append(id: note.id, body: "后续")
        try await store.delete(id: note.id)
        let all = try await store.list()
        XCTAssertTrue(all.isEmpty)
        do {
            _ = try await store.record(id: note.id)
            XCTFail("Expected missing record")
        } catch { XCTAssertEqual(error as? NoteError, .notFound) }
    }

    func testOptimisticUpdateRejectsStaleVersionWithoutLosingFollowUps() async throws {
        let url = try location()
        let app = try NoteStore(databaseURL: url)
        let cli = try NoteStore(databaseURL: url)
        let original = try await app.create(body: "应用最初读到的原文", title: "初始标题")
        let external = try await cli.update(id: original.id, title: "CLI 更新的标题", body: "CLI 写入的新原文", sourceURL: "https://example.com/new", expectedUpdatedAt: original.updatedAt)
        let withFollowUp = try await cli.append(id: original.id, body: "CLI 新追加的后续问答")

        do {
            _ = try await app.update(id: original.id, title: "应用旧草稿", body: "不应覆盖 CLI 的内容", sourceURL: nil, expectedUpdatedAt: original.updatedAt)
            XCTFail("Expected stale version rejection")
        } catch { XCTAssertEqual(error as? NoteError, .conflict) }

        let preserved = try await app.record(id: original.id)
        XCTAssertEqual(preserved, withFollowUp)
        XCTAssertEqual(preserved.body, external.body)
        XCTAssertEqual(preserved.title, external.title)
        XCTAssertEqual(preserved.sourceURL, external.sourceURL)
        XCTAssertEqual(preserved.followUps.count, 1)

        let edited = try await app.update(id: original.id, title: preserved.title, body: "读取最新版后可以保存", sourceURL: preserved.sourceURL, expectedUpdatedAt: preserved.updatedAt)
        XCTAssertEqual(edited.body, "读取最新版后可以保存")
        XCTAssertEqual(edited.followUps, preserved.followUps)
    }
}
