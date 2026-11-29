import XCTest
import CryptoKit
@testable import AgentShelfWebsite

final class WebsitePersistenceTests: XCTestCase {
    private let content = #"""
    {
      "schemaVersion": 1,
      "site": {"name":"ZY AI","version":"0.2.1","navigation":[
        {"page":"home","label":"首页","path":""},
        {"page":"works","label":"作品","path":"works/"},
        {"page":"solutions","label":"方案","path":"solutions/"},
        {"page":"notes","label":"思与行","path":"thoughts/"},
        {"page":"about","label":"关于","path":"profile/"}]},
      "pages": {
        "home":{"eyebrow":"软件实验与思考","title":"用 AI，\n把想法做出来。","intro":"你好，我是 ZY。","thought":"先做一个能用的版本","workNote":"一个小问题","recentTitle":"手边的新作","recentIntro":"手机上的应用\n电脑上的工具","practiceTitle":"AI 实践","practiceNote":"实践说明","afterTitle":"留下一点过程","afterNote":"过程说明","experimental":"原样保留"},
        "works":{"intro":"日常里的软件","entries":[{"title":"新境","meta":"预算与记账","body":"为想做的事留预算","description":"算一算预算\n记下实际花销","detail":"看看钱花到哪里","icon":"assets/new-realm.jpg","picture":"assets/new-realm.jpg","gallery":["assets/new-realm.jpg"],"futureEntry":{"keep":true}}]},
        "solutions":{"intro":"实际工作中的 AI","entries":[{"title":"日常协作","meta":"","body":"具体的小问题","description":"整理信息","detail":"试一次"}]},
        "notes":{"intro":"阅读与音乐","entries":[{"title":"从小问题开始","meta":"","body":"","description":"留下麻烦与尝试","detail":"回头再读"}]},
        "about":{"intro":"做手机应用\n也读书听音乐","applications":"应用介绍","workflows":"协作介绍","prototypes":"原型介绍","email":"","telegram":"","x":"","github":"dev-zy23"}
      },
      "future":{"enabled":true,"counter":9007199254740993,"values":[null,2.5,"未知值"]}
    }
    """#

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfWebsiteTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func changed(_ input: String, title: String) throws -> String {
        var document = try WebsiteDocument(content: input)
        try document.setValue(title, for: "/pages/home/title")
        return try document.encodedContent()
    }

    private func snapshot(directory: URL, content: String, revision: String = "initial") -> WebsiteSnapshot {
        WebsiteSnapshot(location: .folder(directory), contentPath: "public/content.json", resourceRoot: "public", revision: revision, content: content, resources: [:])
    }

    func testDocumentPreservesRealSchemaImagesUnknownValuesAndExactUnchangedBytes() throws {
        var document = try WebsiteDocument(content: content)
        XCTAssertEqual(try document.encodedContent(), content)
        XCTAssertEqual(document.pages.map(\.id), ["home", "works", "solutions", "notes", "about"])
        XCTAssertFalse(document.fields.contains(where: { $0.key == "icon" || $0.key == "experimental" }))
        let title = "新的中文标题\n第二行，保留换行。"
        try document.setValue(title, for: "/pages/home/title")
        XCTAssertTrue(document.isChanged)
        XCTAssertEqual(document.changes().map(\.id), ["/pages/home/title"])
        XCTAssertEqual(document.changes().first?.newValue, title)
        let encoded = try document.encodedContent()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        let pages = try XCTUnwrap(object["pages"] as? [String: Any])
        let works = try XCTUnwrap(pages["works"] as? [String: Any])
        let entries = try XCTUnwrap(works["entries"] as? [[String: Any]])
        XCTAssertEqual(entries[0]["picture"] as? String, "assets/new-realm.jpg")
        XCTAssertEqual(entries[0]["gallery"] as? [String], ["assets/new-realm.jpg"])
        let future = try XCTUnwrap(object["future"] as? [String: Any])
        XCTAssertEqual((future["counter"] as? NSNumber)?.stringValue, "9007199254740993")
        let checked = try WebsiteDocument(content: encoded, originalContent: content)
        XCTAssertEqual(checked.changes().count, 1)
        try document.setValue("用 AI，\n把想法做出来。", for: "/pages/home/title")
        XCTAssertFalse(document.isChanged)
        XCTAssertEqual(try document.encodedContent(), content)
    }

    func testReadOnlyStructureAndInvalidBridgeFieldsAreRejectedButDraftTitlesCanBeEmpty() throws {
        var document = try WebsiteDocument(content: content)
        for id in ["/pages/works/entries/0/icon", "/pages/home/../title", "/pages/home/invented", "/site/version"] {
            XCTAssertThrowsError(try document.setValue("非法覆盖", for: id)) { XCTAssertEqual($0 as? WebsiteSourceError, .invalidContent) }
        }
        XCTAssertFalse(document.isChanged)
        for modified in [content.replacingOccurrences(of: "assets/new-realm.jpg", with: "assets/other.jpg"),
                         content.replacingOccurrences(of: "\"enabled\":true", with: "\"enabled\":1"),
                         content.replacingOccurrences(of: "\"experimental\":\"原样保留\"", with: "\"experimental\":\"changed\"")] {
            XCTAssertThrowsError(try WebsiteDocument(content: modified, originalContent: content))
        }
        try document.setValue("", for: "/pages/home/title")
        XCTAssertNoThrow(try document.encodedContent())
        XCTAssertThrowsError(try document.validateForSaving())
        XCTAssertThrowsError(try WebsiteDocument(content: String(repeating: "a", count: WebsiteLimits.contentBytes + 1))) {
            XCTAssertEqual($0 as? WebsiteSourceError, .oversized)
        }
        XCTAssertThrowsError(try document.setValue(String(repeating: "\u{0001}", count: WebsiteLimits.contentBytes / 2), for: "/pages/home/title"))
        XCTAssertEqual(document.value(for: "/pages/home/title"), "", "An oversized edit must roll back atomically")
    }

    func testDraftStoresShareStableIDsAndSerializeConcurrentSaves() async throws {
        let directory = try temporaryDirectory()
        let first = WebsiteDraftStore(directory: directory.appendingPathComponent("drafts"))
        let second = WebsiteDraftStore(directory: directory.appendingPathComponent("drafts"))
        let original = snapshot(directory: directory, content: content)
        let revised = try changed(content, title: "新草稿\n下一行")
        let saved = try await first.save(snapshot: original, content: revised)
        let reopened = try await second.draft(id: saved.id)
        XCTAssertEqual(saved.content, reopened.content)
        XCTAssertEqual(saved.id, reopened.id)
        XCTAssertTrue(reopened.hasChanges)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                let source = snapshot(directory: directory.appendingPathComponent("project-\(index)"), content: content)
                let store = index.isMultiple(of: 2) ? first : second
                group.addTask { _ = try await store.save(snapshot: source, content: revised) }
            }
            try await group.waitForAll()
        }
        let summaries = try await second.list()
        XCTAssertEqual(summaries.count, 21)
        XCTAssertEqual(Set(summaries.map(\.id)).count, 21)
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("drafts/\(saved.id).json").path)
        XCTAssertEqual((permissions[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let directoryPermissions = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("drafts").path)
        XCTAssertEqual((directoryPermissions[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testSubmissionCannotOverwriteLaterEditsOrRollBackAnAdvancedBase() async throws {
        let directory = try temporaryDirectory()
        let first = WebsiteDraftStore(directory: directory.appendingPathComponent("drafts"))
        let second = WebsiteDraftStore(directory: directory.appendingPathComponent("drafts"))
        let original = snapshot(directory: directory, content: content)
        let submittedContent = try changed(content, title: "准备提交的文案")
        let saved = try await first.save(snapshot: original, content: submittedContent)
        let newerContent = try changed(content, title: "提交期间又编辑的新文案")
        _ = try await second.save(snapshot: original, content: newerContent)
        let receipt = WebsiteSaveReceipt(location: original.location, revision: "submitted-revision", commitSHA: "abc123")
        do {
            _ = try await first.markSubmitted(id: saved.id, expectedContent: submittedContent, receipt: receipt)
            XCTFail("A submission must not replace a newer user edit")
        } catch { XCTAssertEqual(error as? WebsiteSourceError, .badDraft) }
        let preserved = try await second.draft(id: saved.id)
        XCTAssertEqual(preserved.content, newerContent)
        let marked = try await first.markSubmitted(id: saved.id, expectedContent: newerContent, receipt: receipt)
        XCTAssertFalse(marked.hasChanges)
        XCTAssertEqual(marked.baseRevision, receipt.revision)
        XCTAssertEqual(marked.baseContent, newerContent)
        do {
            _ = try await second.save(snapshot: original, content: submittedContent)
            XCTFail("A stale UI snapshot must not roll a submitted base back")
        } catch { XCTAssertEqual(error as? WebsiteSourceError, .badDraft) }
        let afterRejected = try await first.draft(id: saved.id)
        XCTAssertEqual(afterRejected.receipt, receipt)
        XCTAssertEqual(afterRejected.content, newerContent)
        let fresh = snapshot(directory: directory, content: newerContent, revision: receipt.revision)
        let next = try await second.save(snapshot: fresh, content: submittedContent)
        XCTAssertEqual(next.baseRevision, receipt.revision)
        XCTAssertTrue(next.hasChanges)
        try await second.remove(id: next.id)
        let empty = try await first.list()
        XCTAssertTrue(empty.isEmpty)
    }

    func testLocalFolderSameSiteLoadsEditsSavesAndDetectsExternalChanges() async throws {
        let directory = try temporaryDirectory()
        let project = directory.appendingPathComponent("site")
        let root = project.appendingPathComponent("public")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try content.write(to: root.appendingPathComponent("content.json"), atomically: true, encoding: .utf8)
        try "<!doctype html><html>真实页面</html>".write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "body{color:red}".write(to: root.appendingPathComponent("style.css"), atomically: true, encoding: .utf8)
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("assets/picture.png"))
        try "SECRET".write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: directory.appendingPathComponent("locks"))
        let original = try await source.load()
        XCTAssertEqual(original.contentPath, "public/content.json")
        XCTAssertEqual(Set(original.resources.keys), Set(["index.html", "style.css", "assets/picture.png"]))
        let edited = try changed(original.content, title: "直接修改网页\n本地保存")
        let receipt = try await source.save(content: edited, expectedRevision: original.revision, message: "本地保存")
        XCTAssertNil(receipt.commitSHA)
        XCTAssertNil(receipt.commitURL)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("content.json"), encoding: .utf8), edited)
        let status = try await source.publicationStatus(receipt: receipt)
        XCTAssertEqual(status.state, .notConfigured)
        let refreshed = try await source.load()
        XCTAssertEqual(refreshed.revision, receipt.revision)
        let externallyChanged = try changed(edited, title: "外部编辑器的新内容")
        try externallyChanged.write(to: root.appendingPathComponent("content.json"), atomically: true, encoding: .utf8)
        do {
            _ = try await source.save(content: edited, expectedRevision: refreshed.revision, message: "不能覆盖")
            XCTFail("Expected external conflict")
        } catch { XCTAssertEqual(error as? WebsiteSourceError, .changed) }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("content.json"), encoding: .utf8), externallyChanged)
    }

    func testFolderRejectsSymlinksMissingIndexOversizeAndReadOnlyChanges() async throws {
        let directory = try temporaryDirectory()
        let project = directory.appendingPathComponent("site")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try content.write(to: project.appendingPathComponent("content.json"), atomically: true, encoding: .utf8)
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: directory.appendingPathComponent("locks"))
        do { _ = try await source.load(); XCTFail("Missing index must fail") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .missingResource) }
        try "html".write(to: project.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let loaded = try await source.load()
        let illegal = content.replacingOccurrences(of: "assets/new-realm.jpg", with: "assets/replaced.png")
        do { _ = try await source.save(content: illegal, expectedRevision: loaded.revision, message: "invalid"); XCTFail("Images are not editable text") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .invalidContent) }
        let external = directory.appendingPathComponent("external.css")
        try "private outside content".write(to: external, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("outside.css"), withDestinationURL: external)
        do { _ = try await source.load(); XCTFail("Outside symlink must fail") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .invalidPath) }
        try FileManager.default.removeItem(at: project.appendingPathComponent("outside.css"))
        try Data(repeating: 1, count: WebsiteLimits.resourceBytes + 1).write(to: project.appendingPathComponent("big.png"))
        do { _ = try await source.load(); XCTFail("Oversized resources must fail") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .oversized) }
        try FileManager.default.removeItem(at: project.appendingPathComponent("big.png"))
        try FileManager.default.removeItem(at: project.appendingPathComponent("content.json"))
        let outsideContent = directory.appendingPathComponent("outside.json")
        try content.write(to: outsideContent, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("content.json"), withDestinationURL: outsideContent)
        do { _ = try await source.load(); XCTFail("Content symlink must fail") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .invalidPath) }
    }
}
