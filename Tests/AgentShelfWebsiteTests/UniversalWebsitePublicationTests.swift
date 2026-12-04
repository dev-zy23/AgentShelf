import CoreGraphics
import ImageIO
import XCTest
@testable import AgentShelfWebsite

final class UniversalWebsitePublicationTests: XCTestCase {
    private let html = "<!doctype html>\r\n<html><head><meta http-equiv=\"Content-Security-Policy\" content=\"script-src 'self'; connect-src 'self'\"></head><body><h1>原始文字</h1></body></html>\r\n"
    private let legacy = #"{"schemaVersion":1,"site":{"name":"Test","navigation":[{"page":"home","label":"首页","path":""},{"page":"works","label":"作品","path":"works/"},{"page":"solutions","label":"方案","path":"solutions/"},{"page":"notes","label":"随笔","path":"notes/"},{"page":"about","label":"关于","path":"about/"}]},"pages":{"home":{"title":"原始文字"},"works":{"entries":[]},"solutions":{"entries":[]},"notes":{"entries":[]},"about":{"intro":"介绍"}}}"#

    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-PublicationTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func write(_ string: String, path: String, root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try string.write(to: url, atomically: true, encoding: .utf8)
    }

    private func styled(_ content: String) throws -> String {
        var document = try WebsiteDocument(content: content)
        var manifest = document.universalManifest
        manifest.patches.append(.init(id: "heading", pagePath: "/", anchor: .init(selector: "h1", tag: "h1"), style: .init(fontSize: 32, color: "#123456")))
        try document.replaceUniversalManifest(content: UniversalWebsiteDocument(manifest: manifest).encodedContent())
        return try document.encodedContent()
    }

    private func png() throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let data = NSMutableData(), image = try XCTUnwrap(context.makeImage())
        let target = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, nil); XCTAssertTrue(CGImageDestinationFinalize(target))
        return data as Data
    }

    func testBootstrapPreservesOriginalBytesAndCSPUsesRelativeRootAndIsIdempotent() throws {
        let original = Data(html.utf8)
        let published = try UniversalWebsitePublication.bootstrapHTML(original, entryPath: "products/index.html", manifestFilename: "content.json", legacy: true)
        let string = String(decoding: published, as: UTF8.self)
        let start = try XCTUnwrap(string.range(of: "<!-- AgentShelf:runtime:start -->"))
        let end = try XCTUnwrap(string.range(of: "<!-- AgentShelf:runtime:end -->"))
        var restored = string; restored.removeSubrange(start.lowerBound..<end.upperBound)
        XCTAssertEqual(Data(restored.utf8), original)
        XCTAssertTrue(string.contains("src=\"../agentshelf-runtime.js\""))
        XCTAssertTrue(string.contains("data-manifest=\"content.json\" data-manifest-key=\"_agentshelf\""))
        XCTAssertEqual(try UniversalWebsitePublication.bootstrapHTML(published, entryPath: "products/index.html", manifestFilename: "content.json", legacy: true), published)
        XCTAssertThrowsError(try UniversalWebsitePublication.bootstrapHTML(original, entryPath: "../outside.html", manifestFilename: "content.json", legacy: true))
    }

    func testGenericFolderDiscoversNestedHTMLAndBrowserDataWhileExcludingBuildConfiguration() async throws {
        let root = try directory(), project = root.appendingPathComponent("project")
        for (path, value) in ["dist/index.html": html, "dist/products/index.html": html, "dist/help.html": html,
            "dist/data/items.json": "{\"items\":[1]}", "dist/app.mjs": "export const value=1;", "dist/package.json": "SECRET",
            "dist/tsconfig.json": "SECRET", "dist/vite.config.mjs": "SECRET", "dist/node_modules/ignore.js": "SECRET", "dist/.env": "SECRET"] {
            try write(value, path: path, root: project)
        }
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: root.appendingPathComponent("locks"))
        let snapshot = try await source.load(), document = try WebsiteDocument(content: snapshot.content)
        XCTAssertEqual(snapshot.contentPath, "dist/agentshelf.design.json")
        XCTAssertEqual(snapshot.resourceRoot, "dist")
        XCTAssertTrue(document.isUniversal)
        XCTAssertEqual(Set(document.pages.map(\.id)), ["/", "/products/", "/help.html"])
        XCTAssertEqual(Set(snapshot.resources.keys), ["index.html", "products/index.html", "help.html", "data/items.json", "app.mjs"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent(snapshot.contentPath).path), "Read-only discovery must not create a design file")
        let firstRevision = snapshot.revision
        try write("export const value=2;", path: "dist/app.mjs", root: project)
        let refreshed = try await source.load()
        XCTAssertNotEqual(refreshed.revision, firstRevision)
    }

    func testSourceOnlyFrameworkEntryRequestsBuildArtifactsAndNeverRunsCommands() async throws {
        let root = try directory()
        try write("<html><body><script type=\"module\" src=\"/src/main.tsx\"></script></body></html>", path: "index.html", root: root)
        try write("export default function App(){}", path: "src/App.vue", root: root)
        let source = LocalFolderWebsiteSource(directory: root, lockDirectory: root.appendingPathComponent("private-locks"))
        do { _ = try await source.load(); XCTFail("Expected build-artifact guidance") }
        catch { XCTAssertTrue(error is UniversalWebsitePublicationError); XCTAssertTrue(error.localizedDescription.contains("构建产物")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("agentshelf.design.json").path))
    }

    func testGenericSavePublishesAllPagesOnceAndReturnsTheActualNewResourceBaseline() async throws {
        let root = try directory(), project = root.appendingPathComponent("site")
        try write(html, path: "index.html", root: project)
        try write(html, path: "nested/index.html", root: project)
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: root.appendingPathComponent("locks"))
        let snapshot = try await source.load(), content = try styled(snapshot.content)
        do { _ = try await source.save(content: content, expectedRevision: snapshot.revision, message: "docs: edit style"); XCTFail("Missing resource baseline must be rejected") }
        catch { XCTAssertTrue(error is UniversalWebsitePublicationError) }
        let receipt = try await source.save(content: content, expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "docs: edit style")
        let loaded = try await source.load()
        XCTAssertEqual(loaded.content, content)
        XCTAssertEqual(receipt.revision, loaded.revision)
        XCTAssertEqual(receipt.writeBaseline, WebsiteWriteBaseline(snapshot: loaded))
        XCTAssertTrue(String(decoding: try XCTUnwrap(loaded.resources["nested/index.html"]), as: UTF8.self).contains("../agentshelf-runtime.js"))
        XCTAssertNotNil(loaded.resources["agentshelf-runtime.js"])
        let bundledLicense = try XCTUnwrap(WebsitePreviewBuilder.resourceBundle.url(forResource: "AgentshelfRuntimeLicense", withExtension: "txt"))
        let expectedLicense = try Data(contentsOf: bundledLicense)
        XCTAssertEqual(loaded.resources[UniversalWebsitePublication.runtimeLicensePath], expectedLicense)
        XCTAssertEqual(try Data(contentsOf: project.appendingPathComponent(UniversalWebsitePublication.runtimeLicensePath)), expectedLicense)
        XCTAssertTrue(WebsitePreviewBuilder.isSafeResourcePath(UniversalWebsitePublication.runtimeLicensePath))
        XCTAssertFalse(WebsitePreviewBuilder.isSafeResourcePath("private.txt"))
        XCTAssertFalse(UniversalWebsitePublication.isBrowserResource("private.txt"))
        XCTAssertFalse(UniversalWebsitePublication.isBrowserResource("nested/" + UniversalWebsitePublication.runtimeLicensePath))
        XCTAssertFalse(String(decoding: try XCTUnwrap(loaded.resources["index.html"]), as: UTF8.self).contains("unsafe-inline"))
    }

    func testRuntimeLicenseNeverOverwritesAnExistingDifferentFile() async throws {
        let root = try directory(), project = root.appendingPathComponent("site")
        try write(html, path: "index.html", root: project)
        let existing = "This file belongs to the site owner.\n"
        try write(existing, path: UniversalWebsitePublication.runtimeLicensePath, root: project)
        try write("unrelated private text", path: "private.txt", root: project)
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: root.appendingPathComponent("locks"))
        let snapshot = try await source.load()
        XCTAssertNotNil(snapshot.resources[UniversalWebsitePublication.runtimeLicensePath])
        XCTAssertNil(snapshot.resources["private.txt"])
        do {
            _ = try await source.save(content: styled(snapshot.content), expectedRevision: snapshot.revision,
                baseline: .init(snapshot: snapshot), message: "docs: edit heading")
            XCTFail("An existing unrelated license must not be replaced")
        } catch { XCTAssertEqual(error as? WebsiteSourceError, .changed) }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent(UniversalWebsitePublication.runtimeLicensePath), encoding: .utf8), existing)
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("index.html"), encoding: .utf8), html)
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("private.txt"), encoding: .utf8), "unrelated private text")
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("agentshelf-runtime.js").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("agentshelf.design.json").path))
    }

    func testDirectSourceSaveProjectsUnusedImportedAssetsAndReceiptsMatchTheWrittenBytes() async throws {
        let root = try directory(), project = root.appendingPathComponent("site")
        try write(html, path: "index.html", root: project)
        let assets = WebsiteAssetStore(directory: root.appendingPathComponent("private-assets"))
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: root.appendingPathComponent("locks"), assetStore: assets)
        let snapshot = try await source.load()
        let unusedAsset = try await assets.importImage(data: png(), mimeType: "image/png")
        var rawManifest = try UniversalWebsiteDocument(content: styled(snapshot.content)).manifest
        rawManifest.assets.append(unusedAsset)
        let raw = String(decoding: try JSONEncoder().encode(rawManifest), as: UTF8.self)
        let projected = try WebsiteDocument(content: raw, originalContent: snapshot.content).encodedContent()
        XCTAssertNotEqual(raw, projected)
        XCTAssertTrue(try UniversalWebsiteDocument(content: projected).manifest.assets.isEmpty)

        let receipt = try await source.save(content: raw, expectedRevision: snapshot.revision,
            baseline: .init(snapshot: snapshot), message: "docs: update website copy")

        let written = try String(contentsOf: project.appendingPathComponent("agentshelf.design.json"), encoding: .utf8)
        let reloaded = try await source.load()
        XCTAssertEqual(written, projected)
        XCTAssertEqual(reloaded.content, written)
        XCTAssertEqual(receipt.revision, reloaded.revision, "A receipt must describe the bytes actually published, not the transient import catalog")
        XCTAssertEqual(receipt.writeBaseline, WebsiteWriteBaseline(snapshot: reloaded))
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent(unusedAsset.path).path))
        let original = try await assets.data(for: unusedAsset)
        XCTAssertFalse(original.isEmpty, "Projection must not delete the user's private imported original")
    }

    func testLegacySupportsDesignAndVerifiedImagesWithoutChangingItsBusinessText() async throws {
        let root = try directory(), project = root.appendingPathComponent("site"), store = WebsiteAssetStore(directory: root.appendingPathComponent("private-assets"))
        try write(html.replacingOccurrences(of: "<h1>", with: "<!-- ZYAI_SITE_CONTENT --><h1>"), path: "index.html", root: project)
        try write(legacy, path: "content.json", root: project)
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: root.appendingPathComponent("locks"), assetStore: store)
        let snapshot = try await source.load(), image = try png()
        let asset = try await store.importImage(data: image, mimeType: "image/png")
        var document = try WebsiteDocument(content: snapshot.content)
        try document.registerUniversalAsset(asset)
        var manifest = document.universalManifest
        manifest.patches.append(.init(id: "picture", pagePath: "/", anchor: .init(selector: "img", tag: "img"), imageAsset: asset.id))
        try document.replaceUniversalManifest(content: UniversalWebsiteDocument(manifest: manifest).encodedContent())
        let content = try document.encodedContent()
        let receipt = try await source.save(content: content, expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "docs: edit image")
        let loaded = try await source.load()
        XCTAssertEqual(loaded.contentPath, "content.json")
        XCTAssertEqual(receipt.revision, loaded.revision)
        XCTAssertEqual(receipt.writeBaseline, WebsiteWriteBaseline(snapshot: loaded))
        XCTAssertEqual(loaded.resources[asset.path], image)
        XCTAssertEqual(try WebsiteDocument(content: loaded.content).value(for: "/pages/home/title"), "原始文字")
        XCTAssertTrue(String(decoding: try XCTUnwrap(loaded.resources["index.html"]), as: UTF8.self).contains("data-manifest-key=\"_agentshelf\""))
        // Published originals also work on another Mac whose private asset store
        // is empty; hash-verified source bytes remain a valid immutable input.
        let other = LocalFolderWebsiteSource(directory: project, lockDirectory: root.appendingPathComponent("locks"), assetStore: WebsiteAssetStore(directory: root.appendingPathComponent("empty-assets")))
        _ = try await other.save(content: loaded.content, expectedRevision: loaded.revision, baseline: .init(snapshot: loaded), message: "docs: preserve image")
    }

    func testChangedSourceResourcesRejectLegacyDesignWithoutOverwritingAnyFile() async throws {
        let root = try directory(), project = root.appendingPathComponent("site")
        try write(html, path: "index.html", root: project); try write(legacy, path: "content.json", root: project)
        try write("body{color:black}", path: "style.css", root: project)
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: root.appendingPathComponent("locks"))
        let snapshot = try await source.load()
        try write("body{color:red}", path: "style.css", root: project)
        do { _ = try await source.save(content: styled(snapshot.content), expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "docs: edit style"); XCTFail("Expected resource conflict") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .changed) }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("content.json")), legacy)
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("index.html")), html)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("agentshelf-runtime.js").path))
    }

    func testFailureBeforeManifestRollsBackRuntimeAndHTMLInsteadOfLeavingPartialPublication() async throws {
        let root = try directory(), project = root.appendingPathComponent("site")
        try write(html, path: "index.html", root: project)
        let source = LocalFolderWebsiteSource(directory: project, lockDirectory: root.appendingPathComponent("locks"),
            assetStore: WebsiteAssetStore(directory: root.appendingPathComponent("private-assets")), publicationHook: { path in
                if path == "agentshelf.design.json" { throw WebsiteSourceError.disk }
            })
        let snapshot = try await source.load()
        do { _ = try await source.save(content: styled(snapshot.content), expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "docs: edit style"); XCTFail("Expected injected disk failure") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .disk) }
        XCTAssertEqual(try String(contentsOf: project.appendingPathComponent("index.html")), html)
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("agentshelf-runtime.js").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: project.appendingPathComponent("agentshelf.design.json").path))
        let loaded = try await source.load()
        XCTAssertEqual(loaded.revision, snapshot.revision)
    }
}
