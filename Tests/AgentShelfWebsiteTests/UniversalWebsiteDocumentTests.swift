import XCTest
@testable import AgentShelfWebsite

final class UniversalWebsiteDocumentTests: XCTestCase {
    private func manifest() -> UniversalWebsiteManifest {
        .init(pages: [.init(path: "/products?view=grid", entryPath: "catalog/index.html", title: "商品"),
                      .init(path: "/journal#latest", entryPath: "index.html", title: "日志")])
    }
    private func target(id: String = "product-description", page: String = "/products?view=grid") -> UniversalElementTarget {
        .init(id: id, pagePath: page, anchor: .init(selector: "#product > p", tag: "p", textNodeIndex: 1,
            exact: " 原文\r\n中文 ", prefix: "前文", suffix: "后文"))
    }
    private func position() -> UniversalElementPosition {
        .init(container: .init(selector: "#product", tag: "section"), x: 0.1, y: 0.2, width: 0.6)
    }
    private func asset() -> UniversalWebsiteAsset {
        let hash = String(repeating: "a", count: 64)
        return .init(id: hash, path: "agentshelf-assets/" + hash + ".png", mimeType: "image/png", width: 10, height: 20, byteCount: 100)
    }

    func testArbitraryRoutesAndSharedSPAEntryNeedNoSiteSpecificPageIDs() throws {
        var value = manifest()
        value.pages.append(.init(path: "/account/settings", entryPath: "index.html"))
        let document = try UniversalWebsiteDocument(manifest: value)
        let restored = try UniversalWebsiteDocument(content: document.encodedContent())
        XCTAssertEqual(restored.manifest, value)
        XCTAssertFalse(restored.isChanged)
        XCTAssertTrue(restored.changes().isEmpty)
    }

    func testTextOperationsPreserveExactWhitespaceAnchorAndUnchangedManifestBytes() throws {
        let data = try JSONEncoder().encode(manifest())
        let original = " \n" + String(decoding: data, as: UTF8.self) + "\r\n"
        var document = try UniversalWebsiteDocument(content: original)
        XCTAssertEqual(try document.encodedContent(), original)
        let text = "第一行\r\n\t第二行  \r\n"
        try document.apply(.setText(target: target(), value: text))
        XCTAssertEqual(document.manifest.patches.first?.text, text)
        XCTAssertEqual(document.manifest.patches.first?.anchor.exact, " 原文\r\n中文 ")
        XCTAssertEqual(document.manifest.patches.first?.anchor.textNodeIndex, 1)
        XCTAssertTrue(document.isChanged)
        XCTAssertEqual(document.changes().first?.kind, .patch)
        XCTAssertTrue(document.undo())
        XCTAssertEqual(try document.encodedContent(), original)
        XCTAssertTrue(document.redo())
        let reopened = try UniversalWebsiteDocument(content: document.encodedContent(), originalContent: original)
        XCTAssertEqual(reopened.manifest, document.manifest)
        XCTAssertTrue(reopened.isChanged)
    }

    func testTypingCoalescesUndoWhileStyleAndInsertKeepIndependentHistory() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        for text in ["中", "中文", "中文输入"] {
            try document.apply(.setText(target: target(), value: text), coalescingKey: "typing-product")
        }
        document.finishUndoGroup()
        try document.apply(.setStyle(target: target(), style: .init(font: .serif, fontSize: 24, color: "#123456FF", alignment: .center, weight: 700)))
        XCTAssertTrue(document.undo())
        XCTAssertNil(document.manifest.patches.first?.style)
        XCTAssertEqual(document.manifest.patches.first?.text, "中文输入")
        XCTAssertTrue(document.undo())
        XCTAssertTrue(document.manifest.patches.isEmpty)
        XCTAssertTrue(document.redo())
        XCTAssertEqual(document.manifest.patches.first?.text, "中文输入")
        let insertion = UniversalInsertedText(pagePath: "/products?view=grid", text: "插入文字", position: position())
        try document.apply(.insertText(insertion))
        XCTAssertFalse(document.canRedo)
        XCTAssertEqual(document.manifest.insertions, [insertion])
        try document.apply(.removeInsertion(id: insertion.id))
        XCTAssertTrue(document.manifest.insertions.isEmpty)
        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.manifest.insertions, [insertion])
    }

    func testImageReferenceAndPlacementShareTheSamePatchWithoutEmbeddingBytes() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        let imported = asset()
        try document.registerAsset(imported)
        let image = UniversalElementTarget(id: "cover", pagePath: "/products?view=grid", anchor: .init(selector: "#product img", tag: "img"))
        try document.apply(.replaceImage(target: image, assetID: imported.id))
        try document.apply(.setPosition(target: image, position: position()))
        XCTAssertEqual(document.manifest.patches.count, 1)
        XCTAssertEqual(document.manifest.patches.first?.imageAsset, imported.id)
        XCTAssertEqual(document.manifest.patches.first?.position, position())
        let encoded = try document.encodedContent()
        XCTAssertFalse(encoded.contains("base64"))
        XCTAssertTrue(encoded.contains(imported.path))
        XCTAssertLessThan(encoded.utf8.count, 5000)
    }

    func testWholeBridgeManifestCannotInventPagesOrAssetsButCanEditApprovedPatches() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        var candidate = document.manifest
        candidate.patches = [.init(id: target().id, pagePath: target().pagePath, anchor: target().anchor, text: "整份桥消息")]
        let encode: (UniversalWebsiteManifest) throws -> String = { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try document.replaceManifest(content: encode(candidate))
        XCTAssertEqual(document.manifest.patches.first?.text, "整份桥消息")
        let accepted = document.manifest
        candidate.pages.append(.init(path: "/extra", entryPath: "extra.html"))
        XCTAssertThrowsError(try document.replaceManifest(content: encode(candidate)))
        candidate = accepted; candidate.assets = [asset()]
        XCTAssertThrowsError(try document.replaceManifest(content: encode(candidate)))
        XCTAssertEqual(document.manifest, accepted)
    }

    func testKnownElementIDCannotBeSilentlyRetargetedToAnotherPageOrAnchor() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        try document.apply(.setText(target: target(), value: "已编辑"))
        let before = document.manifest
        var other = target(); other.anchor.selector = ".another"
        XCTAssertThrowsError(try document.apply(.setText(target: other, value: "错位")))
        other = target(); other.pagePath = "/journal#latest"
        XCTAssertThrowsError(try document.apply(.setText(target: other, value: "跨页")))
        XCTAssertEqual(document.manifest, before)
    }

    func testInvalidStyleAndCoordinatesNeverPartiallyMutateTheDocument() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        let before = document.manifest
        for style in [UniversalTypography(fontSize: .nan), .init(fontSize: 201), .init(color: "url(file:///tmp/a)"), .init(weight: 450), .init()] {
            XCTAssertThrowsError(try document.apply(.setStyle(target: target(), style: style)))
            XCTAssertEqual(document.manifest, before)
        }
        for x in [-0.01, Double.infinity, 1.01] {
            var invalid = position(); invalid.x = x
            XCTAssertThrowsError(try document.apply(.setPosition(target: target(), position: invalid)))
        }
        var invalid = position(); invalid.width = 0.95
        XCTAssertThrowsError(try document.apply(.setPosition(target: target(), position: invalid)))
        XCTAssertEqual(document.manifest, before)
    }

    func testUnknownCSSOrRuntimePropertiesAreRejectedRatherThanRoundTripped() throws {
        var value = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(manifest())) as? [String: Any])
        value["script"] = "alert(1)"
        XCTAssertThrowsError(try UniversalWebsiteDocument(content: String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self)))
        value.removeValue(forKey: "script")
        value["patches"] = [["id": "text", "pagePath": "/products?view=grid",
            "anchor": ["selector": "p", "tag": "p"], "style": ["fontSize": 20, "backgroundImage": "url(https://example.test)"]]]
        XCTAssertThrowsError(try UniversalWebsiteDocument(content: String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self)))
    }

    func testUnsafePathsDuplicateIDsAndAmbiguousUnscopedTextAnchorsAreRejected() throws {
        for entry in ["../index.html", "/tmp/index.html", "public/.env/index.html", "a%2fb.html", "https://example.test/a.html"] {
            XCTAssertThrowsError(try UniversalWebsiteDocument(manifest: .init(pages: [.init(path: "/", entryPath: entry)])))
        }
        var value = manifest(); value.pages.append(value.pages[0])
        XCTAssertThrowsError(try UniversalWebsiteDocument(manifest: value))
        var document = try UniversalWebsiteDocument(manifest: manifest())
        var invalid = target(); invalid.anchor.exact = nil
        XCTAssertThrowsError(try document.apply(.setText(target: invalid, value: "不能猜")))
        invalid = target(); invalid.anchor.tag = "script"
        XCTAssertThrowsError(try document.apply(.setText(target: invalid, value: "不可执行")))
        let missing = UniversalElementTarget(id: "image", pagePath: "/products?view=grid", anchor: .init(selector: "img", tag: "img"))
        XCTAssertThrowsError(try document.apply(.replaceImage(target: missing, assetID: String(repeating: "b", count: 64))))
        XCTAssertTrue(document.manifest.patches.isEmpty)
    }

    func testOversizedTextDoesNotChangeHistoryOrPersistTheInvalidValue() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        XCTAssertThrowsError(try document.apply(.setText(target: target(), value: String(repeating: "中", count: WebsiteLimits.contentBytes))))
        XCTAssertFalse(document.canUndo)
        XCTAssertFalse(document.isChanged)
    }

    func testDiscoveringAnExistingEntryRouteIsMemoryOnlyAndPreservesOriginalBytes() throws {
        let original = " \n" + String(decoding: try JSONEncoder().encode(manifest()), as: UTF8.self) + "\r\n"
        var document = try UniversalWebsiteDocument(content: original)
        let page = UniversalWebsitePage(path: "/account?tab=security", entryPath: "index.html", title: "账号")
        try document.discoverPage(page)
        try document.discoverPage(.init(path: page.path, entryPath: page.entryPath, title: "浏览器动态标题"))
        XCTAssertEqual(document.manifest.pages.last, page)
        XCTAssertEqual(document.persistentManifest.pages, manifest().pages)
        XCTAssertEqual(try document.encodedContent(), original)
        XCTAssertFalse(document.isChanged)
        XCTAssertFalse(document.canUndo)
        XCTAssertTrue(document.changes().isEmpty)
    }

    func testEditingADiscoveredRoutePersistsOnlyThatReferencedRouteAndReopens() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        let original = try document.encodedContent()
        try document.discoverPage(.init(path: "/account", entryPath: "index.html"))
        try document.discoverPage(.init(path: "/visited-only", entryPath: "index.html"))
        try document.apply(.setText(target: target(id: "account-title", page: "/account"), value: "账号标题"))
        let encoded = try document.encodedContent()
        let reopened = try UniversalWebsiteDocument(content: encoded, originalContent: original)
        XCTAssertTrue(reopened.manifest.pages.contains(where: { $0.path == "/account" }))
        XCTAssertFalse(reopened.manifest.pages.contains(where: { $0.path == "/visited-only" }))
        XCTAssertEqual(reopened.manifest.patches.first?.text, "账号标题")
        XCTAssertTrue(reopened.isChanged)
        XCTAssertTrue(reopened.changes().contains(where: { $0.kind == .page && $0.pagePath == "/account" }))
    }

    func testDiscoveryPreservesRedoAndUndoKeepsTheRouteAvailableWithoutPhantomChanges() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        let original = try document.encodedContent()
        try document.apply(.setText(target: target(), value: "原页面修改"))
        XCTAssertTrue(document.undo())
        XCTAssertTrue(document.canRedo)
        try document.discoverPage(.init(path: "/account", entryPath: "index.html"))
        XCTAssertTrue(document.canRedo)
        XCTAssertTrue(document.redo())
        XCTAssertTrue(document.manifest.pages.contains(where: { $0.path == "/account" }))
        try document.apply(.setText(target: target(id: "account-title", page: "/account"), value: "新路由修改"))
        XCTAssertTrue(document.undo())
        XCTAssertFalse(document.persistentManifest.pages.contains(where: { $0.path == "/account" }))
        XCTAssertTrue(document.manifest.pages.contains(where: { $0.path == "/account" }))
        XCTAssertTrue(document.undo())
        XCTAssertFalse(document.isChanged)
        XCTAssertTrue(document.changes().isEmpty)
        XCTAssertEqual(try document.encodedContent(), original)
        XCTAssertTrue(document.redo())
        XCTAssertTrue(document.redo())
        XCTAssertTrue(document.persistentManifest.pages.contains(where: { $0.path == "/account" }))
    }

    func testVisitingAnotherRouteDoesNotAddChangesToAnAlreadyEditedDocument() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        try document.apply(.setText(target: target(), value: "真实用户编辑"))
        let changes = document.changes(), encoded = try document.encodedContent()
        try document.discoverPage(.init(path: "/visited-only", entryPath: "index.html"))
        XCTAssertEqual(document.changes(), changes)
        XCTAssertEqual(try document.encodedContent(), encoded)
        try document.registerPage(.init(path: "/explicit-new-page", entryPath: "new.html"))
        XCTAssertTrue(document.changes().contains(where: { $0.kind == .page && $0.pagePath == "/explicit-new-page" }))
    }

    func testDiscoveryRejectsUnknownOrConflictingEntriesWithoutChangingTheDocument() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        let before = document.manifest, encoded = try document.encodedContent()
        XCTAssertThrowsError(try document.discoverPage(.init(path: "/unknown-entry", entryPath: "unapproved.html")))
        XCTAssertThrowsError(try document.discoverPage(.init(path: "/journal#latest", entryPath: "catalog/index.html")))
        XCTAssertEqual(document.manifest, before)
        XCTAssertEqual(try document.encodedContent(), encoded)
    }

    func testRegisteredImageOnlyPersistsWhileReferencedAndUndoRetainsItsApprovedRegistry() throws {
        var document = try UniversalWebsiteDocument(manifest: manifest())
        let original = try document.encodedContent(), imported = asset()
        try document.registerAsset(imported)
        XCTAssertFalse(document.isChanged)
        XCTAssertFalse(document.canUndo)
        XCTAssertEqual(document.manifest.assets, [imported])
        XCTAssertTrue(document.persistentManifest.assets.isEmpty)
        XCTAssertEqual(try document.encodedContent(), original)
        let image = UniversalElementTarget(id: "cover", pagePath: "/products?view=grid", anchor: .init(selector: "#cover", tag: "img"))
        try document.apply(.replaceImage(target: image, assetID: imported.id))
        XCTAssertEqual(document.persistentManifest.assets, [imported])
        XCTAssertTrue(document.undo())
        XCTAssertEqual(document.manifest.assets, [imported])
        XCTAssertTrue(document.persistentManifest.assets.isEmpty)
        XCTAssertFalse(document.isChanged)
        XCTAssertEqual(try document.encodedContent(), original)
        XCTAssertTrue(document.redo())
        var undoneByBridge = document.manifest
        undoneByBridge.patches = []
        try document.replaceManifest(content: String(decoding: JSONEncoder().encode(undoneByBridge), as: UTF8.self))
        XCTAssertEqual(document.manifest.assets, [imported])
        XCTAssertFalse(document.isChanged)
        XCTAssertTrue(document.changes().isEmpty)
    }

    func testBaselineAssetsRemainEvenWhenUnusedAndNewImportsDoNotClearRedo() throws {
        let existing = asset()
        var initial = manifest(); initial.assets = [existing]
        var document = try UniversalWebsiteDocument(manifest: initial)
        let original = try document.encodedContent()
        try document.apply(.setText(target: target(), value: "可重做的文字"))
        XCTAssertTrue(document.undo())
        var imported = asset(); imported.id = String(repeating: "b", count: 64); imported.path = "agentshelf-assets/" + imported.id + ".png"
        try document.registerAsset(imported)
        XCTAssertTrue(document.canRedo)
        XCTAssertEqual(document.persistentManifest.assets, [existing])
        XCTAssertEqual(try document.encodedContent(), original)
        XCTAssertTrue(document.redo())
        XCTAssertEqual(document.manifest.assets, [existing, imported])
        XCTAssertEqual(document.persistentManifest.assets, [existing])
    }

    func testRestoredPendingDraftDropsUnreferencedNewAssetsButKeepsTheirRegistryForBridgeValidation() throws {
        let original = try UniversalWebsiteDocument(manifest: manifest()).encodedContent()
        let used = asset()
        var unused = asset(); unused.id = String(repeating: "b", count: 64); unused.path = "agentshelf-assets/" + unused.id + ".png"
        var pending = manifest(); pending.assets = [used, unused]
        pending.patches = [.init(id: "cover", pagePath: "/products?view=grid", anchor: .init(selector: "#cover", tag: "img"), imageAsset: used.id)]
        var document = try UniversalWebsiteDocument(content: String(decoding: JSONEncoder().encode(pending), as: UTF8.self), originalContent: original)
        XCTAssertEqual(document.manifest.assets.count, 2)
        XCTAssertEqual(document.persistentManifest.assets, [used])
        let encoded = try document.encodedContent()
        XCTAssertFalse(encoded.contains(unused.id))
        var removeReference = document.manifest; removeReference.patches = []
        try document.replaceManifest(content: String(decoding: JSONEncoder().encode(removeReference), as: UTF8.self))
        XCTAssertEqual(document.manifest.assets.count, 2)
        XCTAssertEqual(try document.encodedContent(), original)
        XCTAssertFalse(document.isChanged)
    }

    func testAdvancingBaselineRetainsTheMountedEditorsAssetOrderWithoutPersistingUnusedImports() throws {
        var prior = try UniversalWebsiteDocument(manifest: manifest())
        let unused = asset()
        var used = asset(); used.id = String(repeating: "b", count: 64); used.path = "agentshelf-assets/" + used.id + ".png"
        let image = UniversalElementTarget(id: "cover", pagePath: "/products?view=grid", anchor: .init(selector: "#cover", tag: "img"))
        try prior.registerAsset(unused)
        try prior.apply(.replaceImage(target: image, assetID: unused.id))
        XCTAssertTrue(prior.undo())
        try prior.registerAsset(used)
        try prior.apply(.replaceImage(target: image, assetID: used.id))
        let submitted = try prior.encodedContent()
        var advanced = try UniversalWebsiteDocument(content: submitted)
        try advanced.inheritCatalog(from: prior)
        XCTAssertEqual(advanced.manifest.assets, [unused, used])
        XCTAssertEqual(advanced.persistentManifest.assets, [used])
        XCTAssertFalse(advanced.isChanged)
        XCTAssertTrue(advanced.changes().isEmpty)
        XCTAssertEqual(try advanced.encodedContent(), submitted)
        var continued = prior.manifest
        continued.patches.append(.init(id: target().id, pagePath: target().pagePath, anchor: target().anchor, text: "提交后继续修改"))
        try advanced.replaceManifest(content: String(decoding: JSONEncoder().encode(continued), as: UTF8.self))
        XCTAssertTrue(advanced.isChanged)
        XCTAssertEqual(advanced.persistentManifest.assets, [used])
        XCTAssertFalse(try advanced.encodedContent().contains(unused.id))
    }

    func testAdvancingBaselineKeepsVisitedRoutesTransientAndAcceptsTheMountedEditorsNextRouteEdit() throws {
        var prior = try UniversalWebsiteDocument(manifest: manifest())
        let discovered = UniversalWebsitePage(path: "/settings?tab=profile", entryPath: "index.html", title: "设置")
        try prior.discoverPage(discovered)
        try prior.apply(.setText(target: target(), value: "已提交文字"))
        let submitted = try prior.encodedContent()
        var advanced = try UniversalWebsiteDocument(content: submitted)
        try advanced.inheritCatalog(from: prior)
        XCTAssertEqual(advanced.manifest.pages, prior.manifest.pages)
        XCTAssertFalse(advanced.persistentManifest.pages.contains(discovered))
        XCTAssertEqual(try advanced.encodedContent(), submitted)
        XCTAssertFalse(advanced.isChanged)
        var continued = prior.manifest
        continued.patches.append(.init(id: "settings-title", pagePath: discovered.path,
            anchor: .init(selector: "#title", tag: "h1", textNodeIndex: 0, exact: "设置"), text: "新的设置"))
        try advanced.replaceManifest(content: String(decoding: JSONEncoder().encode(continued), as: UTF8.self))
        XCTAssertTrue(advanced.persistentManifest.pages.contains(discovered))
        continued.patches.removeAll { $0.id == "settings-title" }
        try advanced.replaceManifest(content: String(decoding: JSONEncoder().encode(continued), as: UTF8.self))
        XCTAssertFalse(advanced.isChanged)
        XCTAssertEqual(try advanced.encodedContent(), submitted)
    }

    func testCatalogInheritanceRejectsConflictingMetadataAndUnapprovedEntryFilesAtomically() throws {
        var initial = manifest(); initial.assets = [asset()]
        var current = try UniversalWebsiteDocument(manifest: initial)
        let before = current.manifest
        var conflicting = initial; conflicting.assets[0].width += 1
        let conflictingPrior = try UniversalWebsiteDocument(manifest: conflicting)
        XCTAssertThrowsError(try current.inheritCatalog(from: conflictingPrior))
        XCTAssertEqual(current.manifest, before)
        var otherEntry = initial
        otherEntry.pages.append(.init(path: "/other", entryPath: "other/index.html"))
        let otherPrior = try UniversalWebsiteDocument(manifest: otherEntry)
        XCTAssertThrowsError(try current.inheritCatalog(from: otherPrior))
        XCTAssertEqual(current.manifest, before)
        XCTAssertFalse(current.isChanged)
    }
}
