import AppKit
import SwiftUI
import WebKit
import XCTest
import AgentShelfWebsite
@testable import AgentShelfApp

/// These authored pages exercise the real Native surface and storage, sharing
/// the public position operation used by gestures without touching user data.
@MainActor
final class UniversalWebsitePositionLifecycleTests: XCTestCase {
    @MainActor private final class SurfaceSize: ObservableObject {
        @Published var width: CGFloat = 900
    }

    private struct Mounted {
        let editor: WebsiteEditorModel
        let window: NSWindow
        let size: SurfaceSize
    }

    private struct Fixture {
        let directory: URL
        let project: URL
        let defaults: UserDefaults
        let source: LocalFolderWebsiteSource
        let mounted: Mounted
    }

    private let html = #"""
    <!doctype html><html><head><meta charset="utf-8"><style>
    *{box-sizing:border-box}html,body{margin:0;padding:0}body{font:16px sans-serif}
    #canvas{width:100%;height:360px;padding:20px;border:2px solid #444;background:#fff}
    #heading{font:24px/40px sans-serif;min-height:40px;margin:0 0 16px;width:50%}
    #sibling{margin:0;height:30px}#tail{height:30px}
    </style></head><body><section id="canvas"><h1 id="heading">位置标题</h1>
    <p id="sibling">保留兄弟元素的正常排版</p><aside id="tail">容器内另一个元素</aside></section></body></html>
    """#

    private func fixture() async throws -> Fixture {
        try XCTSkipUnless(WebsiteEditorCapabilities.positioning, "Native position editing is not enabled in this release")
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-PositionLifecycle-" + UUID().uuidString)
        let project = directory.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data(html.utf8).write(to: project.appendingPathComponent("index.html"))
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let suite = "AgentShelf-PositionLifecycle." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("folder", forKey: "website.sourceChoice")
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let source = makeSource(project: project, directory: directory)
        let mounted = try await mount(source: source, directory: directory, defaults: defaults)
        return Fixture(directory: directory, project: project, defaults: defaults, source: source, mounted: mounted)
    }

    private func makeSource(project: URL, directory: URL) -> LocalFolderWebsiteSource {
        LocalFolderWebsiteSource(directory: project, lockDirectory: directory.appendingPathComponent("locks"),
            assetStore: WebsiteAssetStore(directory: directory.appendingPathComponent("assets")))
    }

    private func mount(source: LocalFolderWebsiteSource, directory: URL, defaults: UserDefaults) async throws -> Mounted {
        let editor = WebsiteEditorModel(drafts: WebsiteDraftStore(directory: directory.appendingPathComponent("drafts")),
            defaults: defaults, loadTimeout: 5, assetStore: WebsiteAssetStore(directory: directory.appendingPathComponent("assets")))
        await editor.open(source)
        XCTAssertNil(editor.loadFailure)
        XCTAssertNil(editor.error)
        XCTAssertTrue(editor.document?.isUniversal == true)
        let size = SurfaceSize()
        let host = NSHostingController(rootView: PositionObservedSurfaceFixture(editor: editor, size: size))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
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
        let mounted = Mounted(editor: editor, window: window, size: size)
        try await ready(mounted)
        return mounted
    }

    private func findWebView(_ view: NSView) -> WKWebView? {
        if let result = view as? WKWebView { return result }
        return view.subviews.compactMap(findWebView).first
    }

    private func webView(_ mounted: Mounted) throws -> WKWebView {
        try XCTUnwrap(mounted.window.contentView.flatMap(findWebView))
    }

    private func evaluate(_ javascript: String, mounted: Mounted, arguments: [String: Any] = [:],
                          world: WKContentWorld? = nil) async throws -> Any? {
        try await webView(mounted).callAsyncJavaScript(javascript, arguments: arguments, in: nil, contentWorld: world ?? .defaultClient)
    }

    private func waitFor(_ condition: () async throws -> Bool, timeout: TimeInterval = 8,
                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("The Native position lifecycle did not settle within its bounded deadline", file: file, line: line)
        throw NSError(domain: "UniversalWebsitePositionLifecycleTests", code: 1)
    }

    private func ready(_ mounted: Mounted) async throws {
        let nonce = try XCTUnwrap(mounted.editor.preview?.nonce)
        try await waitFor {
            mounted.editor.webView.currentNonce == nonce &&
                (mounted.editor.webView.isReady || mounted.editor.webView.errorMessage != nil)
        }
        XCTAssertTrue(mounted.editor.webView.isReady, mounted.editor.webView.errorMessage ?? "Expected a ready Native website surface")
        XCTAssertNil(mounted.editor.webView.errorMessage)
    }

    private func selectHeading(_ mounted: Mounted) async throws {
        let result = try await evaluate("""
        const editor=window.__agentShelfUniversalEditor;
        const target=editor.discover().find(item=>item.anchor.selector==='#heading');
        return !!target && editor.select(target.anchor);
        """, mounted: mounted)
        XCTAssertEqual(result as? Bool, true)
        let state = try await evaluate("return window.__agentShelfUniversalEditor.positionState();", mounted: mounted) as? [String: Any]
        XCTAssertEqual(state?["supported"] as? Bool, true, state?["reason"] as? String ?? "Expected a supported standalone h1 block")
        XCTAssertEqual((state?["container"] as? [String: Any])?["selector"] as? String, "#canvas")
    }

    private func position(_ mounted: Mounted, x: Double, y: Double, width: Double? = nil) async throws {
        var value: [String: Any] = ["x": x, "y": y, "breakpoint": "base"]
        if let width { value["width"] = width }
        let result = try await evaluate("return window.__agentShelfUniversalEditor.positionSelection(value);",
            mounted: mounted, arguments: ["value": value])
        XCTAssertEqual(result as? Bool, true)
        try await waitFor {
            guard let actual = mounted.editor.document?.universalManifest.patches.first?.position else { return false }
            return abs(actual.x - x) < 0.001 && abs(actual.y - y) < 0.001 &&
                (width == nil || abs((actual.width ?? -1) - width!) < 0.001)
        }
        XCTAssertNil(mounted.editor.error)
    }

    private func geometry(_ mounted: Mounted) async throws -> [String: Any] {
        let result = try await evaluate("""
        const node=document.querySelector('#heading'),container=document.querySelector('#canvas');
        const box=node.getBoundingClientRect(),parent=container.getBoundingClientRect();
        const sibling=document.querySelector('#sibling'),tail=document.querySelector('#tail');
        return {x:(box.left-parent.left-container.clientLeft)/container.clientWidth,
          y:(box.top-parent.top-container.clientTop)/container.clientHeight,
          width:box.width/container.clientWidth,text:node.textContent,parent:node.parentElement.id,
          order:Array.from(container.children,item=>item.id).join(','),
          parentWidth:parent.width,parentHeight:parent.height,position:getComputedStyle(node).position,
          siblingTop:sibling.getBoundingClientRect().top-parent.top,
          tailTop:tail.getBoundingClientRect().top-parent.top,
          siblingStyle:sibling.getAttribute('style'),tailStyle:tail.getAttribute('style'),
          siblingPosition:getComputedStyle(sibling).position,tailPosition:getComputedStyle(tail).position};
        """, mounted: mounted, world: .page) as? [String: Any]
        return try XCTUnwrap(result)
    }

    private func number(_ key: String, in values: [String: Any]) throws -> Double {
        try XCTUnwrap(values[key] as? NSNumber, "Missing geometry value: " + key).doubleValue
    }

    private func assertFlow(_ actual: [String: Any], matches original: [String: Any],
                            file: StaticString = #filePath, line: UInt = #line) throws {
        for key in ["parent", "order", "position", "siblingPosition", "tailPosition", "text"] {
            XCTAssertEqual(actual[key] as? String, original[key] as? String, key, file: file, line: line)
        }
        for key in ["parentWidth", "parentHeight", "siblingTop", "tailTop"] {
            XCTAssertEqual(try number(key, in: actual), try number(key, in: original), accuracy: 0.5, key, file: file, line: line)
        }
        XCTAssertTrue(actual["siblingStyle"] is NSNull, file: file, line: line)
        XCTAssertTrue(actual["tailStyle"] is NSNull, file: file, line: line)
    }

    private func resize(_ mounted: Mounted, width: CGFloat) async throws {
        mounted.size.width = width
        mounted.window.setContentSize(NSSize(width: width, height: 640))
        mounted.window.contentView?.layoutSubtreeIfNeeded()
        try await waitFor {
            let actual = try await self.evaluate("return window.innerWidth;", mounted: mounted, world: .page) as? NSNumber
            return abs((actual?.doubleValue ?? 0) - Double(width)) < 1
        }
    }

    private func assertUnpublished(_ fixture: Fixture) throws {
        XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent("index.html")), html)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.project.path), ["index.html"])
    }

    func testMoveAndResizeReachNativeManifestWithoutChangingTheParentOrSiblingFlowAndUndoRedo() async throws {
        let fixture = try await fixture(), mounted = fixture.mounted
        let original = try await geometry(mounted), native = try webView(mounted)
        let nonce = mounted.editor.preview?.nonce, renderID = mounted.editor.renderID
        try await selectHeading(mounted)
        try await position(mounted, x: 0.12, y: 0.18)
        let firstMove = try await geometry(mounted)
        try assertFlow(firstMove, matches: original)
        try await position(mounted, x: 0.24, y: 0.32, width: 0.42)
        await mounted.editor.saveDraft()

        let patch = try XCTUnwrap(mounted.editor.document?.universalManifest.patches.first)
        let savedPosition = try XCTUnwrap(patch.position)
        XCTAssertEqual(patch.anchor.selector, "#heading")
        XCTAssertEqual(savedPosition.container.selector, "#canvas")
        XCTAssertEqual(savedPosition.coordinateSpace, .relative)
        XCTAssertEqual(savedPosition.breakpoint, .base)
        XCTAssertEqual(savedPosition.width, 0.42)
        XCTAssertTrue(mounted.editor.draftIsCurrent)
        let moved = try await geometry(mounted)
        try assertFlow(moved, matches: original)
        XCTAssertEqual(try number("x", in: moved), 0.24, accuracy: 0.005)
        XCTAssertEqual(try number("y", in: moved), 0.32, accuracy: 0.005)
        XCTAssertEqual(try number("width", in: moved), 0.42, accuracy: 0.005)

        let undoResize = try await evaluate("return window.__agentShelfUniversalEditor.undo();", mounted: mounted)
        XCTAssertEqual(undoResize as? Bool, true)
        try await waitFor {
            guard let actual = mounted.editor.document?.universalManifest.patches.first?.position else { return false }
            return abs(actual.x - 0.12) < 0.001 && abs(actual.y - 0.18) < 0.001
        }
        XCTAssertTrue(mounted.editor.hasChanges)
        let undoMove = try await evaluate("return window.__agentShelfUniversalEditor.undo();", mounted: mounted)
        XCTAssertEqual(undoMove as? Bool, true)
        try await waitFor { !mounted.editor.hasChanges }
        await mounted.editor.saveDraft()
        XCTAssertFalse(mounted.editor.draft?.hasChanges ?? true)
        let clean = try await geometry(mounted)
        try assertFlow(clean, matches: original)
        for key in ["x", "y", "width"] {
            XCTAssertEqual(try number(key, in: clean), try number(key, in: original), accuracy: 0.005)
        }
        for _ in 0..<2 {
            let redone = try await evaluate("return window.__agentShelfUniversalEditor.redo();", mounted: mounted)
            XCTAssertEqual(redone as? Bool, true)
        }
        try await waitFor { mounted.editor.document?.universalManifest.patches.first?.position == savedPosition }
        await mounted.editor.saveDraft()
        XCTAssertTrue(mounted.editor.hasChanges)
        XCTAssertTrue(mounted.editor.draftIsCurrent)
        XCTAssertEqual(mounted.editor.preview?.nonce, nonce)
        XCTAssertEqual(mounted.editor.renderID, renderID)
        XCTAssertTrue(try webView(mounted) === native)
        try assertUnpublished(fixture)
    }

    func testReopenedPositionDraftPublishesMatchingResourcesAndAllowsTheSamePageToKeepEditing() async throws {
        let fixture = try await fixture(), original = fixture.mounted
        try await selectHeading(original)
        try await position(original, x: 0.2, y: 0.3, width: 0.4)
        await original.editor.saveDraft()
        let pending = try XCTUnwrap(original.editor.draft)
        let expected = try XCTUnwrap(original.editor.document?.universalManifest.patches.first?.position)
        try await original.editor.prepareForTermination()
        original.window.contentViewController = nil
        original.window.close()
        let reopened = try await mount(source: makeSource(project: fixture.project, directory: fixture.directory),
            directory: fixture.directory, defaults: fixture.defaults)
        XCTAssertEqual(reopened.editor.draft?.id, pending.id)
        XCTAssertEqual(reopened.editor.document?.universalManifest.patches.first?.position, expected)
        let restored = try await geometry(reopened)
        XCTAssertEqual(try number("x", in: restored), 0.2, accuracy: 0.005)
        XCTAssertEqual(try number("y", in: restored), 0.3, accuracy: 0.005)
        XCTAssertEqual(try number("width", in: restored), 0.4, accuracy: 0.005)
        try assertUnpublished(fixture)
        let native = try webView(reopened), nonce = reopened.editor.preview?.nonce

        await reopened.editor.submit(message: "feat: position the website heading")

        XCTAssertNil(reopened.editor.error)
        XCTAssertFalse(reopened.editor.hasChanges)
        XCTAssertFalse(reopened.editor.hasConflict)
        let receipt = try XCTUnwrap(reopened.editor.receipt), published = try await fixture.source.load()
        XCTAssertEqual(receipt.revision, published.revision)
        XCTAssertEqual(receipt.writeBaseline, WebsiteWriteBaseline(snapshot: published))
        XCTAssertEqual(try UniversalWebsiteDocument(content: published.content).manifest.patches.first?.position, expected)
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let runtime = try Data(contentsOf: repository.appendingPathComponent("Sources/AgentShelfWebsite/Resources/UniversalWebsiteRuntime.js"))
        let license = try Data(contentsOf: repository.appendingPathComponent("LICENSE"))
        XCTAssertEqual(published.resources[UniversalWebsitePublication.runtimePath], runtime)
        XCTAssertEqual(published.resources[UniversalWebsitePublication.runtimeLicensePath], license)
        let publishedHTML = try String(contentsOf: fixture.project.appendingPathComponent("index.html"))
        XCTAssertTrue(publishedHTML.contains("<!-- AgentShelf:runtime:start -->"))
        XCTAssertTrue(publishedHTML.contains("data-manifest=\"agentshelf.design.json\""))
        try await selectHeading(reopened)
        try await position(reopened, x: 0.3, y: 0.4, width: 0.45)
        await reopened.editor.saveDraft()
        XCTAssertNil(reopened.editor.error)
        XCTAssertTrue(reopened.editor.hasChanges)
        XCTAssertTrue(reopened.editor.draftIsCurrent)
        XCTAssertEqual(reopened.editor.draft?.baseRevision, receipt.revision)
        XCTAssertEqual(reopened.editor.draft?.baseWriteBaseline, receipt.writeBaseline)
        XCTAssertEqual(reopened.editor.preview?.nonce, nonce)
        XCTAssertTrue(try webView(reopened) === native)
        let unchanged = try await fixture.source.load()
        XCTAssertEqual(unchanged.content, published.content, "The next position draft must not silently publish itself")
    }

    func testNarrowViewportRestoresOriginalFlowWithoutACompactOverrideAndWideViewportReappliesBase() async throws {
        let fixture = try await fixture(), mounted = fixture.mounted
        let native = try webView(mounted), nonce = mounted.editor.preview?.nonce, renderID = mounted.editor.renderID
        try await resize(mounted, width: 375)
        let originalMobile = try await geometry(mounted)
        try await resize(mounted, width: 900)
        try await selectHeading(mounted)
        try await position(mounted, x: 0.22, y: 0.31, width: 0.4)
        await mounted.editor.saveDraft()
        let content = try XCTUnwrap(mounted.editor.document).encodedContent()
        XCTAssertEqual(mounted.editor.document?.universalManifest.patches.first?.position?.breakpoint, .base)

        try await resize(mounted, width: 375)
        try await waitFor {
            let current = try await self.geometry(mounted)
            let x = try self.number("x", in: current), originalX = try self.number("x", in: originalMobile)
            let width = try self.number("width", in: current), originalWidth = try self.number("width", in: originalMobile)
            return abs(x - originalX) < 0.005 && abs(width - originalWidth) < 0.005
        }
        let mobile = try await geometry(mounted)
        try assertFlow(mobile, matches: originalMobile)
        XCTAssertEqual(try number("y", in: mobile), try number("y", in: originalMobile), accuracy: 0.005)
        XCTAssertEqual(mobile["text"] as? String, "位置标题")
        XCTAssertEqual(try mounted.editor.document?.encodedContent(), content)

        try await resize(mounted, width: 900)
        try await waitFor {
            let current = try await self.geometry(mounted)
            let x = try self.number("x", in: current), y = try self.number("y", in: current)
            let width = try self.number("width", in: current)
            return abs(x - 0.22) < 0.005 && abs(y - 0.31) < 0.005 && abs(width - 0.4) < 0.005
        }
        XCTAssertTrue(mounted.editor.hasChanges)
        XCTAssertTrue(mounted.editor.draftIsCurrent)
        XCTAssertNil(mounted.editor.error)
        XCTAssertEqual(mounted.editor.preview?.nonce, nonce)
        XCTAssertEqual(mounted.editor.renderID, renderID)
        XCTAssertTrue(try webView(mounted) === native)
        XCTAssertEqual(try mounted.editor.document?.encodedContent(), content)
        try assertUnpublished(fixture)
    }

    @MainActor private struct PositionObservedSurfaceFixture: View {
        @ObservedObject var editor: WebsiteEditorModel
        @ObservedObject var size: SurfaceSize
        var body: some View {
            WebsiteSurfaceView(editor: editor, controller: editor.webView)
                .frame(width: size.width, height: 640)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
