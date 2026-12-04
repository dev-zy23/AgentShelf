import AppKit
import CoreGraphics
import CryptoKit
import ImageIO
import SwiftUI
import WebKit
import XCTest
import AgentShelfWebsite
@testable import AgentShelfApp

/// End-to-end Native fixtures. Every source, draft, image and lock is private to
/// the test; importing a replacement never touches the user's projects or data.
@MainActor
final class UniversalWebsiteAssetLifecycleTests: XCTestCase {
    private struct PNG {
        let data: Data
        let id: String
        let width: Int
        let height: Int
        var dataURL: String { "data:image/png;base64," + data.base64EncodedString() }
    }

    private struct Fixture {
        let directory: URL
        let project: URL
        let assetsDirectory: URL
        let drafts: WebsiteDraftStore
        let assets: WebsiteAssetStore
        let defaults: UserDefaults
        let source: LocalFolderWebsiteSource
        let editor: WebsiteEditorModel
        let window: NSWindow
        let original: PNG
        let originalHTML: String
        let initialFiles: Set<String>
    }

    private func png(width: Int = 2, height: Int = 2) throws -> PNG {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = NSMutableData(), image = try XCTUnwrap(context.makeImage())
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        let data = bytes as Data
        return PNG(data: data, id: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            width: width, height: height)
    }

    private func fixture(extraResourceCount: Int = 0) async throws -> Fixture {
        try XCTSkipUnless(WebsiteEditorCapabilities.images, "Native image editing is not enabled in this release")
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-AssetLifecycle-" + UUID().uuidString)
        let project = directory.appendingPathComponent("project")
        let assetsDirectory = directory.appendingPathComponent("private-assets")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let original = try png()
        let html = #"""
        <!doctype html><html><head><meta charset="utf-8"><style>img{width:120px;height:80px;object-fit:cover}</style></head>
        <body><h1 id="heading">独立的图片站点</h1><a href="#original-link"><picture><source srcset="large.png 2x">
        <img id="hero" src="original.png" srcset="small.png 1x" alt="保留中文替代文字" width="120" height="80"></picture></a></body></html>
        """#
        try Data(html.utf8).write(to: project.appendingPathComponent("index.html"))
        for name in ["original.png", "small.png", "large.png"] { try original.data.write(to: project.appendingPathComponent(name)) }
        for index in 0..<extraResourceCount {
            try Data("/* fixture resource \(index) */".utf8).write(to: project.appendingPathComponent("extra-\(index).css"))
        }
        let initialFiles = Set(try FileManager.default.contentsOfDirectory(atPath: project.path))
        let suite = "AgentShelf-AssetLifecycle." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("folder", forKey: "website.sourceChoice")
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let drafts = WebsiteDraftStore(directory: directory.appendingPathComponent("drafts"))
        let assets = WebsiteAssetStore(directory: assetsDirectory)
        let source = LocalFolderWebsiteSource(directory: project,
            lockDirectory: directory.appendingPathComponent("locks"), assetStore: assets)
        let (editor, window) = try await mount(source: source, drafts: drafts, assets: assets, defaults: defaults)
        return Fixture(directory: directory, project: project, assetsDirectory: assetsDirectory,
            drafts: drafts, assets: assets, defaults: defaults, source: source,
            editor: editor, window: window, original: original, originalHTML: html, initialFiles: initialFiles)
    }

    private func mount(source: LocalFolderWebsiteSource, drafts: WebsiteDraftStore,
                       assets: WebsiteAssetStore, defaults: UserDefaults) async throws -> (WebsiteEditorModel, NSWindow) {
        let editor = WebsiteEditorModel(drafts: drafts, defaults: defaults, loadTimeout: 5, assetStore: assets)
        await editor.open(source)
        XCTAssertNil(editor.loadFailure)
        XCTAssertNil(editor.error)
        XCTAssertTrue(editor.document?.isUniversal == true)
        let host = NSHostingController(rootView: AssetObservedSurfaceFixture(editor: editor))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 660),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.contentView?.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in
            try? await editor.prepareForTermination()
            editor.webView.release()
            window.contentViewController = nil
            window.close()
        }
        return (editor, window)
    }

    private func findWebView(_ view: NSView) -> WKWebView? {
        if let result = view as? WKWebView { return result }
        return view.subviews.compactMap(findWebView).first
    }

    private func webView(_ window: NSWindow) throws -> WKWebView {
        try XCTUnwrap(window.contentView.flatMap(findWebView))
    }

    private func evaluate(_ javascript: String, window: NSWindow, arguments: [String: Any] = [:],
                          world: WKContentWorld? = nil) async throws -> Any? {
        try await webView(window).callAsyncJavaScript(javascript, arguments: arguments, in: nil, contentWorld: world ?? .defaultClient)
    }

    private func waitFor(_ condition: () async throws -> Bool, timeout: TimeInterval = 8,
                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("The Native image lifecycle did not settle within its bounded deadline", file: file, line: line)
        throw NSError(domain: "UniversalWebsiteAssetLifecycleTests", code: 1)
    }

    private func ready(editor: WebsiteEditorModel, window: NSWindow) async throws {
        let nonce = try XCTUnwrap(editor.preview?.nonce)
        try await waitFor { editor.webView.currentNonce == nonce && (editor.webView.isReady || editor.webView.errorMessage != nil) }
        XCTAssertTrue(editor.webView.isReady, editor.webView.errorMessage ?? "Expected the real website surface to become ready")
        XCTAssertNil(editor.webView.errorMessage)
        let capabilities = try await evaluate("return window.__agentShelfUniversalEditor.capabilities();", window: window) as? [String: Any]
        XCTAssertEqual(capabilities?["images"] as? Bool, true)
    }

    @discardableResult
    private func requestImage(_ dataURL: String, window: NSWindow) async throws -> String {
        let value = try await evaluate("""
        const editor=window.__agentShelfUniversalEditor;
        const target=editor.discoverImages().find(item=>item.anchor.selector==='#hero');
        if(!target || !editor.select(target.anchor))return null;
        return editor.requestImage(dataURL);
        """, window: window, arguments: ["dataURL": dataURL])
        return try XCTUnwrap(value as? String)
    }

    private func imported(_ image: PNG, editor: WebsiteEditorModel) async throws -> UniversalWebsiteAsset {
        try await waitFor {
            editor.document?.universalManifest.patches.contains(where: { $0.imageAsset == image.id }) == true &&
                editor.draftIsCurrent && !editor.savingDraft
        }
        XCTAssertNil(editor.error)
        return try XCTUnwrap(editor.document?.universalManifest.assets.first { $0.id == image.id })
    }

    private func imageIsDecoded(_ image: PNG, window: NSWindow, expectedSource: String? = nil,
                                expectedDensity: Int = 1) async throws {
        try await waitFor {
            try await self.evaluate("""
            const image=document.querySelector('#hero');
            return image.complete && image.naturalWidth===width && image.naturalHeight===height &&
              (source===null || image.getAttribute('src')===source ||
                (!source.startsWith('data:') && new URL(image.src).pathname.endsWith('/'+source)));
            """, window: window, arguments: ["width": image.width / expectedDensity, "height": image.height / expectedDensity,
                "source": expectedSource as Any? ?? NSNull()], world: .page) as? Bool == true
        }
    }

    private func assertSiteIsUnpublished(_ fixture: Fixture, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent("index.html")), fixture.originalHTML, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fixture.project.appendingPathComponent("original.png")), fixture.original.data, file: file, line: line)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.project.path)),
            fixture.initialFiles, file: file, line: line)
    }

    private func privateImageFiles(_ fixture: Fixture) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: fixture.assetsDirectory.path))?.filter { $0.hasSuffix(".png") } ?? []
    }

    func testNativeImageImportRegistersPrivateReferenceAndUndoReturnsCleanBeforeRedo() async throws {
        let fixture = try await fixture()
        try await ready(editor: fixture.editor, window: fixture.window)
        let replacement = try png(width: 7, height: 3)
        let nonce = fixture.editor.preview?.nonce, renderID = fixture.editor.renderID
        let native = try webView(fixture.window)
        try await requestImage(replacement.dataURL, window: fixture.window)
        let asset = try await imported(replacement, editor: fixture.editor)

        XCTAssertEqual(asset.path, "agentshelf-assets/" + replacement.id + ".png")
        XCTAssertEqual(asset.mimeType, "image/png")
        XCTAssertEqual(asset.width, 7)
        XCTAssertEqual(asset.height, 3)
        XCTAssertEqual(asset.byteCount, replacement.data.count)
        let storedBytes = try await fixture.assets.data(for: asset)
        XCTAssertEqual(storedBytes, replacement.data)
        XCTAssertEqual(privateImageFiles(fixture), [replacement.id + ".png"])
        let draft = try XCTUnwrap(fixture.editor.draft)
        let manifest = try UniversalWebsiteDocument(content: draft.content).manifest
        XCTAssertEqual(manifest.patches.first?.imageAsset, asset.id)
        XCTAssertEqual(manifest.patches.first?.anchor.selector, "#hero")
        XCTAssertEqual(manifest.assets, [asset])
        XCTAssertFalse(draft.content.contains("base64"))
        XCTAssertFalse(draft.content.contains(replacement.data.base64EncodedString()))
        XCTAssertTrue(draft.hasChanges)
        try await imageIsDecoded(replacement, window: fixture.window, expectedSource: replacement.dataURL)
        try assertSiteIsUnpublished(fixture)

        let undo = try await evaluate("return window.__agentShelfUniversalEditor.undo();", window: fixture.window)
        XCTAssertEqual(undo as? Bool, true)
        try await waitFor { !fixture.editor.hasChanges }
        await fixture.editor.saveDraft()
        XCTAssertFalse(fixture.editor.draft?.hasChanges ?? true)
        XCTAssertTrue(fixture.editor.document?.persistentUniversalManifest.assets.isEmpty == true)
        try await imageIsDecoded(fixture.original, window: fixture.window, expectedSource: "original.png", expectedDensity: 2)
        let restoredSources = try await evaluate("return [document.querySelector('#hero').getAttribute('srcset'),document.querySelector('source').getAttribute('srcset')];", window: fixture.window) as? [String]
        XCTAssertEqual(restoredSources, ["small.png 1x", "large.png 2x"])

        let redo = try await evaluate("return window.__agentShelfUniversalEditor.redo();", window: fixture.window)
        XCTAssertEqual(redo as? Bool, true)
        _ = try await imported(replacement, editor: fixture.editor)
        await fixture.editor.saveDraft()
        XCTAssertTrue(fixture.editor.draftIsCurrent)
        XCTAssertTrue(fixture.editor.hasChanges)
        XCTAssertEqual(fixture.editor.preview?.nonce, nonce)
        XCTAssertEqual(fixture.editor.renderID, renderID)
        XCTAssertTrue(try webView(fixture.window) === native)
        try assertSiteIsUnpublished(fixture)
    }

    func testSavingAndReopeningDraftLoadsReplacementFromThePrivateAssetStore() async throws {
        let fixture = try await fixture()
        try await ready(editor: fixture.editor, window: fixture.window)
        let replacement = try png(width: 8, height: 4)
        try await requestImage(replacement.dataURL, window: fixture.window)
        let asset = try await imported(replacement, editor: fixture.editor)
        await fixture.editor.saveDraft()
        let draftID = try XCTUnwrap(fixture.editor.draft?.id)
        let stored = try await fixture.drafts.draft(id: draftID)
        try await fixture.editor.prepareForTermination()
        fixture.window.contentViewController = nil
        fixture.window.close()

        // Fresh actors and a fresh model must recover the bytes from disk; no
        // live data URL or in-memory preview resource survives this boundary.
        let reopenedAssets = WebsiteAssetStore(directory: fixture.assetsDirectory)
        let reopenedDrafts = WebsiteDraftStore(directory: fixture.directory.appendingPathComponent("drafts"))
        let reopenedSource = LocalFolderWebsiteSource(directory: fixture.project,
            lockDirectory: fixture.directory.appendingPathComponent("locks"), assetStore: reopenedAssets)
        let (editor, window) = try await mount(source: reopenedSource, drafts: reopenedDrafts,
            assets: reopenedAssets, defaults: fixture.defaults)
        try await ready(editor: editor, window: window)
        try await imageIsDecoded(replacement, window: window, expectedSource: asset.path)

        XCTAssertEqual(editor.draft?.id, stored.id)
        XCTAssertEqual(editor.draft?.content, stored.content)
        XCTAssertEqual(editor.document?.universalManifest.assets, [asset])
        XCTAssertEqual(editor.document?.universalManifest.patches.first?.imageAsset, replacement.id)
        XCTAssertTrue(editor.hasChanges)
        XCTAssertTrue(editor.draftIsCurrent)
        let previewBytes = try XCTUnwrap(editor.preview?.resources[asset.path])
        XCTAssertEqual(previewBytes, replacement.data)
        XCTAssertFalse(stored.content.contains("base64"))
        XCTAssertNil(editor.error)
        try assertSiteIsUnpublished(fixture)
    }

    func testLocalSubmissionPublishesOneBundleAndTheMountedPageCanKeepEditingImages() async throws {
        let fixture = try await fixture()
        try await ready(editor: fixture.editor, window: fixture.window)
        let first = try png(width: 9, height: 5)
        try await requestImage(first.dataURL, window: fixture.window)
        let firstAsset = try await imported(first, editor: fixture.editor)
        let native = try webView(fixture.window), nonce = fixture.editor.preview?.nonce

        await fixture.editor.submit(message: "feat: replace the website image")

        XCTAssertNil(fixture.editor.error)
        XCTAssertFalse(fixture.editor.hasChanges)
        XCTAssertFalse(fixture.editor.hasConflict)
        let receipt = try XCTUnwrap(fixture.editor.receipt)
        let fresh = try await fixture.source.load()
        XCTAssertEqual(receipt.revision, fresh.revision)
        XCTAssertEqual(receipt.writeBaseline, WebsiteWriteBaseline(snapshot: fresh))
        XCTAssertEqual(try Data(contentsOf: fixture.project.appendingPathComponent(firstAsset.path)), first.data)
        let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let license = try Data(contentsOf: repositoryRoot.appendingPathComponent("LICENSE"))
        XCTAssertEqual(try Data(contentsOf: fixture.project.appendingPathComponent(UniversalWebsitePublication.runtimeLicensePath)), license)
        XCTAssertEqual(fresh.resources[UniversalWebsitePublication.runtimeLicensePath], license)
        XCTAssertEqual(Set(fresh.resources.keys), fixture.initialFiles.union([
            UniversalWebsitePublication.runtimePath, UniversalWebsitePublication.runtimeLicensePath, firstAsset.path]))
        let runtime = try String(contentsOf: fixture.project.appendingPathComponent("agentshelf-runtime.js"))
        XCTAssertTrue(runtime.contains("__agentShelfUniversalRuntime"))
        let html = try String(contentsOf: fixture.project.appendingPathComponent("index.html"))
        XCTAssertTrue(html.contains("<!-- AgentShelf:runtime:start -->"))
        XCTAssertTrue(html.contains("data-manifest=\"agentshelf.design.json\""))
        let published = try UniversalWebsiteDocument(content: fresh.content).manifest
        XCTAssertEqual(published.assets, [firstAsset])
        XCTAssertEqual(published.patches.first?.imageAsset, first.id)
        XCTAssertFalse(fresh.content.contains("base64"))
        XCTAssertEqual(fixture.editor.preview?.nonce, nonce)
        XCTAssertTrue(try webView(fixture.window) === native)

        let second = try png(width: 10, height: 6)
        try await requestImage(second.dataURL, window: fixture.window)
        _ = try await imported(second, editor: fixture.editor)
        await fixture.editor.saveDraft()
        XCTAssertNil(fixture.editor.error, "Receipt advancement must preserve Native-approved assets for the mounted bridge")
        XCTAssertTrue(fixture.editor.hasChanges)
        XCTAssertTrue(fixture.editor.draftIsCurrent)
        XCTAssertEqual(fixture.editor.draft?.baseRevision, receipt.revision)
        XCTAssertEqual(fixture.editor.draft?.baseWriteBaseline, receipt.writeBaseline)
        XCTAssertEqual(fixture.editor.document?.universalManifest.patches.first?.imageAsset, second.id)
        let stillPublished = try await fixture.source.load()
        XCTAssertEqual(try UniversalWebsiteDocument(content: stillPublished.content).manifest.patches.first?.imageAsset, first.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("agentshelf-assets/" + second.id + ".png").path))
        XCTAssertEqual(fixture.editor.preview?.nonce, nonce)
        XCTAssertTrue(try webView(fixture.window) === native)
    }

    func testAFullResourceSnapshotRejectsAnotherImageWithABudgetErrorAndPreservesTheDraft() async throws {
        // The four normal fixture files plus 124 tiny stylesheets reach the
        // real loader/preview limit before the replacement request is sent.
        let fixture = try await fixture(extraResourceCount: 124)
        try await ready(editor: fixture.editor, window: fixture.window)
        let snapshot = try XCTUnwrap(fixture.editor.snapshot)
        XCTAssertEqual(snapshot.resources.count, WebsiteLimits.resourceCount)
        XCTAssertEqual(fixture.initialFiles.count, 128)
        await fixture.editor.saveDraft()
        XCTAssertNil(fixture.editor.error)
        let draft = try XCTUnwrap(fixture.editor.draft)
        let baseline = try XCTUnwrap(fixture.editor.document).encodedContent()
        let nonce = fixture.editor.preview?.nonce, renderID = fixture.editor.renderID
        let native = try webView(fixture.window)
        let replacement = try png(width: 12, height: 8)

        try await requestImage(replacement.dataURL, window: fixture.window)
        try await waitFor { fixture.editor.error != nil }

        let message = try XCTUnwrap(fixture.editor.error)
        XCTAssertTrue(message.contains("资源预算"), message)
        XCTAssertTrue(message.contains("128"), message)
        XCTAssertFalse(message.contains("请选择有效"), "A valid PNG must report the project budget, not an invalid format")
        XCTAssertEqual(fixture.editor.snapshot, snapshot)
        XCTAssertEqual(try fixture.editor.document?.encodedContent(), baseline)
        XCTAssertEqual(fixture.editor.draft, draft, "A rejected import must not rewrite or advance the saved draft")
        let storedDraft = try await fixture.drafts.draft(id: draft.id)
        XCTAssertEqual(storedDraft, draft)
        XCTAssertTrue(fixture.editor.document?.universalManifest.assets.isEmpty == true)
        XCTAssertTrue(fixture.editor.document?.universalManifest.patches.isEmpty == true)
        XCTAssertFalse(fixture.editor.hasChanges)
        XCTAssertTrue(fixture.editor.draftIsCurrent)
        try await imageIsDecoded(fixture.original, window: fixture.window, expectedSource: "original.png", expectedDensity: 2)
        XCTAssertEqual(fixture.editor.preview?.nonce, nonce)
        XCTAssertEqual(fixture.editor.renderID, renderID)
        XCTAssertTrue(try webView(fixture.window) === native)
        // Validation may retain an unused immutable private original, but the
        // source directory and publishable manifest must remain untouched.
        try assertSiteIsUnpublished(fixture)
        let unchanged = try await fixture.source.load()
        XCTAssertEqual(unchanged.revision, snapshot.revision)
        XCTAssertEqual(unchanged.content, snapshot.content)
        XCTAssertEqual(unchanged.resources, snapshot.resources)
    }

    func testBadImageBytesAndStaleNonceDoNotReplaceOrPublishTheOriginalImage() async throws {
        let fixture = try await fixture()
        try await ready(editor: fixture.editor, window: fixture.window)
        let replacement = try png(width: 11, height: 7)
        let nonce = try XCTUnwrap(fixture.editor.preview?.nonce)
        _ = try await evaluate("""
        const handler=window.webkit.messageHandlers.agentShelfEditor;
        handler.postMessage({kind:'universalAsset',nonce:staleNonce,requestID:requestID,dataURL:dataURL});
        handler.postMessage({kind:'universalStatus',nonce:nonce,count:1});
        return true;
        """, window: fixture.window, arguments: ["staleNonce": "stale-" + nonce,
            "nonce": nonce, "requestID": UUID().uuidString, "dataURL": replacement.dataURL])
        // A subsequent valid message is an explicit Native delivery barrier.
        try await waitFor { fixture.editor.unresolvedEditCount == 1 }
        await fixture.editor.importUniversalImage(dataURL: replacement.dataURL,
            requestID: UUID().uuidString, nonce: "stale-" + nonce)
        XCTAssertNil(fixture.editor.error)
        XCTAssertFalse(fixture.editor.hasChanges)
        XCTAssertTrue(privateImageFiles(fixture).isEmpty)

        let invalid = "data:image/png;base64," + Data("These are not PNG bytes".utf8).base64EncodedString()
        try await requestImage(invalid, window: fixture.window)
        try await waitFor { fixture.editor.error != nil }
        await fixture.editor.saveDraft()

        XCTAssertFalse(fixture.editor.hasChanges)
        XCTAssertTrue(fixture.editor.document?.universalManifest.patches.isEmpty == true)
        XCTAssertTrue(fixture.editor.document?.universalManifest.assets.isEmpty == true)
        XCTAssertTrue(privateImageFiles(fixture).isEmpty)
        try await imageIsDecoded(fixture.original, window: fixture.window, expectedSource: "original.png", expectedDensity: 2)
        let originalAlt = try await evaluate("return document.querySelector('#hero').alt;", window: fixture.window, world: .page)
        XCTAssertEqual(originalAlt as? String, "保留中文替代文字")
        XCTAssertFalse(fixture.editor.draft?.hasChanges ?? true)
        try assertSiteIsUnpublished(fixture)
    }
}

@MainActor
private struct AssetObservedSurfaceFixture: View {
    @ObservedObject var editor: WebsiteEditorModel
    var body: some View {
        WebsiteSurfaceView(editor: editor, controller: editor.webView).frame(width: 920, height: 660)
    }
}
