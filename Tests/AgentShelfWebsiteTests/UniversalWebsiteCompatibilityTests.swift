import XCTest
@testable import AgentShelfWebsite

final class UniversalWebsiteCompatibilityTests: XCTestCase {
    private let legacy = #"{"schemaVersion":1,"site":{"name":"Fixture","version":"1","navigation":[{"page":"home","label":"首页","path":""},{"page":"works","label":"目录","path":"catalog/"},{"page":"solutions","label":"帮助","path":"help/"},{"page":"notes","label":"日志","path":"journal/"},{"page":"about","label":"团队","path":"team/"}]},"pages":{"home":{"title":"原文"},"works":{"entries":[]},"solutions":{"entries":[]},"notes":{"entries":[]},"about":{"intro":"介绍"}},"unknown":{"keep":true}}"#
    private func target() -> UniversalElementTarget {
        .init(id: "heading", pagePath: "/", anchor: .init(selector: "#heading", tag: "h1", textNodeIndex: 0, exact: "原文"))
    }
    private func styled(_ content: String? = nil, size: Double = 24) throws -> WebsiteDocument {
        var value = try WebsiteDocument(content: content ?? legacy)
        try value.applyUniversalOperation(.setStyle(target: target(), style: .init(fontSize: size, color: "#123456")))
        return value
    }
    private func directory() -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-UniversalCompatibility-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: value) }
        return value
    }
    private func snapshot(_ content: String? = nil, revision: String = "base", head: String = "old-head", style: String = "old-style", path: String = "content.json") -> WebsiteSnapshot {
        .init(location: .folder(URL(fileURLWithPath: "/fixture/universal")), contentPath: path, resourceRoot: "",
            revision: revision, headRevision: head, content: content ?? legacy,
            resources: ["index.html": Data("<html><head></head><body>原文</body></html>".utf8), "style.css": Data(style.utf8)])
    }

    func testUntouchedLegacyKeepsExactBytesFieldsAndPageIDsWithoutWritingEmptyDesign() throws {
        let original = " \n" + legacy + "\r\n"
        let document = try WebsiteDocument(content: original)
        XCTAssertFalse(document.isUniversal)
        XCTAssertFalse(document.usesUniversalRuntime)
        XCTAssertFalse(document.hasUniversalEdits)
        XCTAssertEqual(try document.encodedContent(), original)
        XCTAssertEqual(document.pages.map(\.id), ["home", "works", "solutions", "notes", "about"])
        XCTAssertEqual(document.universalManifest.pages.map(\.path), ["/", "/catalog/", "/help/", "/journal/", "/team/"])
        XCTAssertFalse(document.fields.contains(where: { $0.id == WebsiteDocument.universalFieldID }))
        XCTAssertNotNil(document.value(for: WebsiteDocument.universalFieldID))
        XCTAssertTrue(document.changes().isEmpty)
    }

    func testLegacyTextAndUniversalStyleRoundTripTogetherWithoutRelaxingReadonlyContent() throws {
        var document = try styled()
        try document.setValue("修改后的原文\r\n中文", for: "/pages/home/title")
        let encoded = try document.encodedContent()
        let reopened = try WebsiteDocument(content: encoded, originalContent: legacy)
        XCTAssertFalse(reopened.isUniversal)
        XCTAssertTrue(reopened.usesUniversalRuntime)
        XCTAssertTrue(reopened.hasUniversalEdits)
        XCTAssertEqual(reopened.value(for: "/pages/home/title"), "修改后的原文\r\n中文")
        XCTAssertEqual(reopened.universalManifest.patches.first?.style?.fontSize, 24)
        XCTAssertTrue(reopened.changes().contains(where: { $0.id == "/pages/home/title" }))
        XCTAssertTrue(reopened.changes().contains(where: { $0.newValue.contains("字号：24") }))
        XCTAssertNoThrow(try reopened.validateForSaving())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
        var site = try XCTUnwrap(json["site"] as? [String: Any]); site["version"] = "forbidden"; json["site"] = site
        let changed = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
        XCTAssertThrowsError(try WebsiteDocument(content: changed, originalContent: legacy))
        XCTAssertEqual((json["unknown"] as? [String: Bool])?["keep"], true)
    }

    func testBridgeDesignCannotInventAssetsAndClearingAllDesignRestoresOriginalLegacyBytes() throws {
        var document = try styled()
        var manifest = document.universalManifest
        manifest.patches = []
        try document.setValue(String(decoding: JSONEncoder().encode(manifest), as: UTF8.self), for: WebsiteDocument.universalFieldID)
        XCTAssertEqual(try document.encodedContent(), legacy)
        XCTAssertFalse(document.usesUniversalRuntime)
        XCTAssertFalse(document.isChanged)
        let hash = String(repeating: "a", count: 64)
        manifest.assets = [.init(id: hash, path: "agentshelf-assets/" + hash + ".png", mimeType: "image/png", width: 1, height: 1, byteCount: 100)]
        XCTAssertThrowsError(try document.replaceUniversalManifest(content: String(decoding: JSONEncoder().encode(manifest), as: UTF8.self)))
        XCTAssertEqual(try document.encodedContent(), legacy)
    }

    func testMalformedLegacyDesignAndExtraRoutesAreNeverIgnored() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(legacy.utf8)) as? [String: Any])
        json["_agentshelf"] = ["not a manifest"]
        XCTAssertThrowsError(try WebsiteDocument(content: String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self)))
        var manifest = try WebsiteDocument(content: legacy).universalManifest
        manifest.pages.append(.init(path: "/not-in-navigation", entryPath: "other.html"))
        json["_agentshelf"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest))
        XCTAssertThrowsError(try WebsiteDocument(content: String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self)))
    }

    func testPureManifestUsesRouteIDsEvenWhenRoutesShareOneEntryFile() throws {
        let manifest = UniversalWebsiteManifest(pages: [.init(path: "/", entryPath: "index.html"), .init(path: "/settings", entryPath: "index.html")])
        let content = try UniversalWebsiteDocument(manifest: manifest).encodedContent()
        var document = try WebsiteDocument(content: content)
        XCTAssertTrue(document.isUniversal)
        XCTAssertTrue(document.usesUniversalRuntime)
        XCTAssertEqual(document.pages.map(\.id), ["/", "/settings"])
        XCTAssertEqual(try document.encodedContent(), content)
        try document.applyUniversalOperation(.setText(target: target(), value: "通用文字"))
        XCTAssertEqual(document.universalManifest.patches.first?.text, "通用文字")
        XCTAssertThrowsError(try document.setValue("不能当旧字段写", for: "/pages/home/title"))
        XCTAssertNoThrow(try document.validateForSaving())
    }

    func testAdvancedDraftShadowsButNeverOverwritesTheOldRootDraft() async throws {
        let directory = directory(), store = WebsiteDraftStore(directory: directory)
        var text = try WebsiteDocument(content: legacy)
        try text.setValue("旧草稿的文字", for: "/pages/home/title")
        let old = try await store.save(snapshot: snapshot(), content: text.encodedContent())
        let oldURL = directory.appendingPathComponent(old.id + ".json")
        let oldBytes = try Data(contentsOf: oldURL)
        let advanced = try styled(old.content)
        let current = try await store.save(snapshot: snapshot(), content: advanced.encodedContent())
        XCTAssertEqual(old.id, current.id)
        XCTAssertNotNil(current.baseWriteBaseline)
        XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
        let advancedURL = directory.appendingPathComponent("v2/" + old.id + ".json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: advancedURL.path))
        let summaries = try await store.list(), reopened = try await store.draft(id: old.id)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertEqual(reopened, current)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: advancedURL.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: advancedURL.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        try await store.remove(id: old.id)
        let remaining = try await store.list()
        XCTAssertTrue(remaining.isEmpty, "Explicit discard must not resurrect the retained old helper's draft")
    }

    func testPureManifestDraftIsOnlyWrittenUnderV2() async throws {
        let directory = directory(), store = WebsiteDraftStore(directory: directory)
        let original = try UniversalWebsiteDocument(manifest: .init(pages: [.init(path: "/", entryPath: "index.html")])).encodedContent()
        var changed = try WebsiteDocument(content: original)
        try changed.applyUniversalOperation(.setText(target: target(), value: "通用草稿"))
        let saved = try await store.save(snapshot: snapshot(original, path: "agentshelf.design.json"), content: changed.encodedContent())
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(saved.id + ".json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("v2/" + saved.id + ".json").path))
        XCTAssertEqual(saved.baseWriteBaseline, WebsiteWriteBaseline(snapshot: snapshot(original, path: "agentshelf.design.json")))
    }

    func testConfirmedReceiptBaselineSurvivesTheGUIsOldResourceSnapshotAndRejectsAnOldRevision() async throws {
        let directory = directory(), store = WebsiteDraftStore(directory: directory)
        let firstContent = try styled().encodedContent()
        let first = try await store.save(snapshot: snapshot(), content: firstContent)
        let publishedSnapshot = snapshot(firstContent, revision: "published", head: "published-head", style: "new-style")
        let publishedBaseline = WebsiteWriteBaseline(snapshot: publishedSnapshot)
        let receipt = WebsiteSaveReceipt(location: first.location, revision: "published", writeBaseline: publishedBaseline)
        _ = try await store.markSubmitted(id: first.id, expectedContent: firstContent, receipt: receipt)
        let staleGUI = snapshot(firstContent, revision: "published", head: "old-head", style: "old-style")
        let newContent = try styled(firstContent, size: 32).encodedContent()
        let next = try await store.save(snapshot: staleGUI, content: newContent)
        XCTAssertEqual(next.baseWriteBaseline, publishedBaseline)
        XCTAssertNotEqual(next.baseWriteBaseline, WebsiteWriteBaseline(snapshot: staleGUI))
        do { _ = try await store.save(snapshot: snapshot(), content: firstContent); XCTFail("An old GUI snapshot must not roll back a submitted baseline") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .badDraft) }
        let retained = try await store.draft(id: first.id)
        XCTAssertEqual(retained.content, newContent)
        XCTAssertEqual(retained.baseWriteBaseline, publishedBaseline)
    }

    func testPendingDesignCannotSilentlyAdoptChangedCodeWithTheSameContentRevision() async throws {
        let store = WebsiteDraftStore(directory: directory())
        let first = try await store.save(snapshot: snapshot(), content: styled().encodedContent())
        let freshCode = snapshot(head: "another-head", style: "changed externally")
        let second = try await store.save(snapshot: freshCode, content: styled(size: 30).encodedContent())
        XCTAssertEqual(second.baseWriteBaseline, first.baseWriteBaseline)
        XCTAssertNotEqual(second.baseWriteBaseline, WebsiteWriteBaseline(snapshot: freshCode))
    }

    func testRebaseAfterSubmissionPreservesNewEditsAndAdvancesOnlyToTheReceiptBaseline() async throws {
        let store = WebsiteDraftStore(directory: directory())
        let submitted = try styled().encodedContent(), latest = try styled(size: 40).encodedContent()
        let saved = try await store.save(snapshot: snapshot(), content: latest)
        let published = snapshot(submitted, revision: "new-base", head: "new-head", style: "new-resource")
        let receipt = WebsiteSaveReceipt(location: saved.location, revision: "new-base", writeBaseline: WebsiteWriteBaseline(snapshot: published))
        let rebased = try await store.rebasePendingAfterSubmission(id: saved.id, expectedContent: latest,
            expectedBaseRevision: "base", submittedContent: submitted, receipt: receipt)
        XCTAssertEqual(rebased.content, latest)
        XCTAssertEqual(rebased.baseContent, submitted)
        XCTAssertEqual(rebased.baseWriteBaseline, receipt.writeBaseline)
        XCTAssertTrue(rebased.hasChanges)
    }

    func testPureWrapperDiscoveryDoesNotEditTheSourceAndLegacyNeverInventsARoute() throws {
        let content = try UniversalWebsiteDocument(manifest: .init(pages: [.init(path: "/", entryPath: "index.html")])).encodedContent()
        var pure = try WebsiteDocument(content: content)
        try pure.discoverUniversalPage(.init(path: "/settings", entryPath: "index.html"))
        XCTAssertTrue(pure.pages.contains(where: { $0.id == "/settings" }))
        XCTAssertFalse(pure.persistentUniversalManifest.pages.contains(where: { $0.path == "/settings" }))
        XCTAssertFalse(pure.isChanged)
        XCTAssertFalse(pure.hasUniversalEdits)
        XCTAssertTrue(pure.changes().isEmpty)
        XCTAssertEqual(try pure.encodedContent(), content)
        XCTAssertEqual(pure.value(for: WebsiteDocument.universalFieldID), content)
        var old = try WebsiteDocument(content: legacy)
        XCTAssertThrowsError(try old.discoverUniversalPage(.init(path: "/new-business-page", entryPath: "index.html")))
        XCTAssertEqual(try old.encodedContent(), legacy)
    }

    func testLegacyUnusedImageRegistryDoesNotCreateDesignOrDirtyRestoredDrafts() throws {
        let hash = String(repeating: "a", count: 64)
        let asset = UniversalWebsiteAsset(id: hash, path: "agentshelf-assets/" + hash + ".png", mimeType: "image/png", width: 1, height: 1, byteCount: 100)
        var document = try WebsiteDocument(content: legacy)
        try document.registerUniversalAsset(asset)
        XCTAssertEqual(document.universalManifest.assets, [asset])
        XCTAssertTrue(document.persistentUniversalManifest.assets.isEmpty)
        XCTAssertFalse(document.hasUniversalEdits)
        XCTAssertFalse(document.usesUniversalRuntime)
        XCTAssertFalse(document.isChanged)
        XCTAssertTrue(document.changes().isEmpty)
        XCTAssertEqual(try document.encodedContent(), legacy)
        let visible = try UniversalWebsiteDocument(content: XCTUnwrap(document.value(for: WebsiteDocument.universalFieldID)))
        XCTAssertTrue(visible.manifest.assets.isEmpty)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(legacy.utf8)) as? [String: Any])
        json["_agentshelf"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document.universalManifest))
        let pending = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
        let reopened = try WebsiteDocument(content: pending, originalContent: legacy)
        XCTAssertEqual(reopened.universalManifest.assets, [asset])
        XCTAssertFalse(reopened.isChanged)
        XCTAssertFalse(reopened.hasUniversalEdits)
        XCTAssertEqual(try reopened.encodedContent(), legacy)
    }

    func testResettingAllDesignStillWritesV2WithoutOverwritingTheProtectedLegacyDraft() async throws {
        let directory = directory(), store = WebsiteDraftStore(directory: directory)
        let old = try await store.save(snapshot: snapshot(), content: legacy)
        let oldURL = directory.appendingPathComponent(old.id + ".json")
        let oldBytes = try Data(contentsOf: oldURL)
        var document = try styled()
        _ = try await store.save(snapshot: snapshot(), content: document.encodedContent())
        var cleared = document.universalManifest; cleared.patches = []
        try document.replaceUniversalManifest(content: String(decoding: JSONEncoder().encode(cleared), as: UTF8.self))
        XCTAssertFalse(document.usesUniversalRuntime)
        XCTAssertEqual(try document.encodedContent(), legacy)
        let reset = try await store.save(snapshot: snapshot(), content: document.encodedContent())
        XCTAssertFalse(reset.hasChanges)
        XCTAssertNotNil(reset.baseWriteBaseline)
        XCTAssertEqual(try Data(contentsOf: oldURL), oldBytes)
        let v2 = directory.appendingPathComponent("v2/" + old.id + ".json")
        let onDisk = try JSONDecoder().decode(WebsiteDraft.self, from: Data(contentsOf: v2))
        XCTAssertEqual(onDisk, reset)
        let visible = try await store.draft(id: old.id), summaries = try await store.list()
        XCTAssertEqual(visible, reset)
        XCTAssertEqual(summaries.count, 1)
        XCTAssertFalse(summaries[0].hasChanges)
    }

    func testLegacyCatalogInheritanceKeepsUnusedImportsOutOfTheAdvancedContentAndAcceptsContinuedEdits() throws {
        let hash = String(repeating: "a", count: 64)
        let unused = UniversalWebsiteAsset(id: hash, path: "agentshelf-assets/" + hash + ".png", mimeType: "image/png", width: 1, height: 1, byteCount: 100)
        var prior = try styled()
        try prior.registerUniversalAsset(unused)
        try prior.setValue("已保存标题", for: "/pages/home/title")
        let submitted = try prior.encodedContent()
        var advanced = try WebsiteDocument(content: submitted)
        try advanced.inheritUniversalCatalog(from: prior)
        XCTAssertEqual(advanced.universalManifest.assets, [unused])
        XCTAssertTrue(advanced.persistentUniversalManifest.assets.isEmpty)
        XCTAssertFalse(advanced.isChanged)
        XCTAssertTrue(advanced.changes().isEmpty)
        XCTAssertEqual(try advanced.encodedContent(), submitted)
        var continued = prior.universalManifest
        continued.patches[0].style = .init(fontSize: 32)
        try advanced.replaceUniversalManifest(content: String(decoding: JSONEncoder().encode(continued), as: UTF8.self))
        XCTAssertTrue(advanced.isChanged)
        XCTAssertEqual(advanced.value(for: "/pages/home/title"), "已保存标题")
        XCTAssertFalse(try advanced.encodedContent().contains(unused.id))
    }

    func testPureCatalogInheritancePreservesTheCurrentTransientRouteAfterSubmission() throws {
        let original = try UniversalWebsiteDocument(manifest: .init(pages: [.init(path: "/", entryPath: "index.html")])).encodedContent()
        var prior = try WebsiteDocument(content: original)
        let route = UniversalWebsitePage(path: "/settings", entryPath: "index.html", title: "设置")
        try prior.discoverUniversalPage(route)
        try prior.applyUniversalOperation(.setText(target: target(), value: "提交的首页"))
        let submitted = try prior.encodedContent()
        var advanced = try WebsiteDocument(content: submitted)
        try advanced.inheritUniversalCatalog(from: prior)
        XCTAssertEqual(advanced.universalManifest.pages, prior.universalManifest.pages)
        XCTAssertTrue(advanced.pages.contains(where: { $0.id == route.path }))
        XCTAssertFalse(advanced.persistentUniversalManifest.pages.contains(route))
        XCTAssertFalse(advanced.isChanged)
        XCTAssertEqual(try advanced.encodedContent(), submitted)
        var continued = prior.universalManifest
        continued.patches.append(.init(id: "settings", pagePath: route.path, anchor: target().anchor, text: "继续编辑设置页"))
        try advanced.setValue(String(decoding: JSONEncoder().encode(continued), as: UTF8.self), for: WebsiteDocument.universalFieldID)
        XCTAssertTrue(advanced.isChanged)
        XCTAssertTrue(advanced.persistentUniversalManifest.pages.contains(route))
    }

    func testDraftSaveNormalizesPendingAssetProjectionWithoutChangingItsOriginalBase() async throws {
        let store = WebsiteDraftStore(directory: directory())
        let initial = UniversalWebsiteManifest(pages: [.init(path: "/", entryPath: "index.html")])
        let original = try UniversalWebsiteDocument(manifest: initial).encodedContent()
        let base = snapshot(original, revision: "original-revision", head: "original-head", path: "agentshelf.design.json")
        let hash = String(repeating: "a", count: 64)
        var pending = initial
        pending.assets = [.init(id: hash, path: "agentshelf-assets/" + hash + ".png", mimeType: "image/png", width: 1, height: 1, byteCount: 100)]
        pending.patches = [.init(id: target().id, pagePath: target().pagePath, anchor: target().anchor, text: "仍需提交的文字")]
        let raw = String(decoding: try JSONEncoder().encode(pending), as: UTF8.self)
        let canonical = try WebsiteDocument(content: raw, originalContent: original).encodedContent()
        XCTAssertNotEqual(raw, canonical)
        let saved = try await store.save(snapshot: base, content: raw)
        XCTAssertEqual(saved.content, canonical)
        XCTAssertFalse(saved.content.contains(hash))
        XCTAssertTrue(saved.content.contains("仍需提交的文字"))
        XCTAssertEqual(saved.baseContent, original)
        XCTAssertEqual(saved.baseRevision, "original-revision")
        XCTAssertEqual(saved.baseWriteBaseline, WebsiteWriteBaseline(snapshot: base))
        XCTAssertTrue(saved.hasChanges)
        let restored = try await store.draft(id: saved.id)
        XCTAssertEqual(restored, saved)
    }
}
