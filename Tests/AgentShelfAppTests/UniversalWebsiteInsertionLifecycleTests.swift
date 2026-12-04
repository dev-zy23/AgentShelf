import AppKit
import SwiftUI
import WebKit
import XCTest
import AgentShelfWebsite
@testable import AgentShelfApp

/// Authored fixtures use the same hit testing and Native persistence as the
/// insertion tool. Sources, drafts, assets, defaults and windows are isolated.
@MainActor
final class UniversalWebsiteInsertionLifecycleTests: XCTestCase {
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
        let originalHTML: String
    }

    private let page = #"""
    <!doctype html><html><head><meta charset="utf-8"><style>
    *{box-sizing:border-box}html,body{margin:0;padding:0}body{font:16px sans-serif;min-height:100vh}
    #canvas{width:100%;height:400px;padding:20px;border:2px solid #444}
    #heading{font:24px/40px sans-serif;margin:0 0 16px}#sibling{margin:0;height:30px}
    </style></head><body><section id="canvas"><h1 id="heading">原有中文标题</h1>
    <p id="sibling">原有内容保留</p></section></body></html>
    """#

    private let blankPage = #"""
    <!doctype html><html><head><meta charset="utf-8"><style>
    html,body{margin:0;min-height:100vh}body{font:16px sans-serif}
    </style><script type="application/json">{"label":"不可执行的数据"}</script></head><body></body></html>
    """#

    private func fixture(blank: Bool = false) async throws -> Fixture {
        try XCTSkipUnless(WebsiteEditorCapabilities.insertion, "Native text insertion is not enabled in this release")
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-InsertionLifecycle-" + UUID().uuidString)
        let project = directory.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let html = blank ? blankPage : page
        try Data(html.utf8).write(to: project.appendingPathComponent("index.html"))
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let suite = "AgentShelf-InsertionLifecycle." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("folder", forKey: "website.sourceChoice")
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let source = makeSource(project: project, directory: directory)
        let mounted = try await mount(source: source, directory: directory, defaults: defaults)
        return Fixture(directory: directory, project: project, defaults: defaults,
            source: source, mounted: mounted, originalHTML: html)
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
        let host = NSHostingController(rootView: InsertionObservedSurfaceFixture(editor: editor, size: size))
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
        XCTFail("The Native insertion lifecycle did not settle within its bounded deadline", file: file, line: line)
        throw NSError(domain: "UniversalWebsiteInsertionLifecycleTests", code: 1)
    }

    private func ready(_ mounted: Mounted) async throws {
        let nonce = try XCTUnwrap(mounted.editor.preview?.nonce)
        try await waitFor {
            mounted.editor.webView.currentNonce == nonce &&
                (mounted.editor.webView.isReady || mounted.editor.webView.errorMessage != nil)
        }
        XCTAssertTrue(mounted.editor.webView.isReady, mounted.editor.webView.errorMessage ?? "Expected a ready Native website surface")
        XCTAssertNil(mounted.editor.webView.errorMessage)
        let capabilities = try await evaluate("return window.__agentShelfUniversalEditor.capabilities();", mounted: mounted) as? [String: Any]
        XCTAssertEqual(capabilities?["insertion"] as? Bool, true)
    }

    private func insert(_ text: String, atX x: Double = 180, y: Double = 140,
                        mounted: Mounted) async throws -> UniversalInsertedText {
        let result = try await evaluate("""
        const editor=window.__agentShelfUniversalEditor;
        if(!editor.beginTextInsertion())return {accepted:false};
        const accepted=editor.insertTextAt({x,y,text});
        return {accepted,selection:editor.selectionState()};
        """, mounted: mounted, arguments: ["x": x, "y": y, "text": text]) as? [String: Any]
        XCTAssertEqual(result?["accepted"] as? Bool, true)
        let selection = try XCTUnwrap(result?["selection"] as? [String: Any])
        XCTAssertEqual(selection["kind"] as? String, "insertion")
        let id = try XCTUnwrap(selection["insertionID"] as? String)
        XCTAssertNotNil(UUID(uuidString: id))
        try await waitFor {
            mounted.editor.document?.universalManifest.insertions.contains(where: { $0.id == id && $0.text == text }) == true
        }
        XCTAssertNil(mounted.editor.error)
        return try XCTUnwrap(mounted.editor.document?.universalManifest.insertions.first { $0.id == id })
    }

    private func selectInsertion(_ id: String, mounted: Mounted) async throws {
        let result = try await evaluate("""
        const editor=window.__agentShelfUniversalEditor;
        if(!editor.selectInsertion(id))return null;
        return editor.selectionState();
        """, mounted: mounted, arguments: ["id": id]) as? [String: Any]
        XCTAssertEqual(result?["kind"] as? String, "insertion")
        XCTAssertEqual(result?["insertionID"] as? String, id)
    }

    private func nodeState(_ id: String, mounted: Mounted) async throws -> [String: Any] {
        let value = try await evaluate("""
        const node=document.querySelector('[data-agentshelf-insertion="'+id+'"]');
        if(!node)return {present:false};
        const parent=node.parentElement,box=node.getBoundingClientRect(),container=parent.getBoundingClientRect(),style=getComputedStyle(node);
        return {present:true,text:node.textContent,parent:parent.id||parent.localName,position:style.position,
          x:(box.left-container.left-parent.clientLeft)/parent.clientWidth,
          y:(box.top-container.top-parent.clientTop)/parent.clientHeight,
          width:box.width/parent.clientWidth,visible:box.width>0&&box.height>0,
          color:style.color,fontSize:style.fontSize,weight:style.fontWeight,
          strongCount:node.querySelectorAll('strong').length};
        """, mounted: mounted, arguments: ["id": id], world: .page) as? [String: Any]
        return try XCTUnwrap(value)
    }

    private func number(_ key: String, in values: [String: Any]) throws -> Double {
        try XCTUnwrap(values[key] as? NSNumber, "Missing insertion geometry: " + key).doubleValue
    }

    private func styleAndMove(_ id: String, mounted: Mounted) async throws -> UniversalInsertedText {
        let styled = try await evaluate("return window.__agentShelfUniversalEditor.setTypography({font:'serif',fontSize:28,color:'#224466',weight:600});", mounted: mounted)
        XCTAssertEqual(styled as? Bool, true)
        let moved = try await evaluate("return window.__agentShelfUniversalEditor.positionSelection({x:0.25,y:0.35,width:0.4,breakpoint:'base'});", mounted: mounted)
        XCTAssertEqual(moved as? Bool, true)
        try await waitFor {
            guard let value = mounted.editor.document?.universalManifest.insertions.first(where: { $0.id == id }) else { return false }
            return value.style?.fontSize == 28 && value.style?.color == "#224466" &&
                value.style?.weight == 600 && abs(value.position.x - 0.25) < 0.001 &&
                abs(value.position.y - 0.35) < 0.001 && abs((value.position.width ?? -1) - 0.4) < 0.001
        }
        return try XCTUnwrap(mounted.editor.document?.universalManifest.insertions.first { $0.id == id })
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
        XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent("index.html")), fixture.originalHTML)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.project.path), ["index.html"])
    }

    func testEmptyStaticPageBecomesReadyAndNewLiteralTextReachesTheNativeDraftWithoutChangingItsSource() async throws {
        let fixture = try await fixture(blank: true), mounted = fixture.mounted
        let before = try await evaluate("return {scripts:document.scripts.length,dataScript:document.scripts[0]?.type,text:document.body.textContent.trim()};", mounted: mounted, world: .page) as? [String: Any]
        XCTAssertEqual(before?["scripts"] as? Int, 1)
        XCTAssertEqual(before?["dataScript"] as? String, "application/json", "A data-only script must not make an empty static page wait for generated content")
        XCTAssertEqual(before?["text"] as? String, "", "Editor chrome is isolated in a shadow root")
        XCTAssertFalse(mounted.editor.hasChanges)
        let text = "空白页新增中文\n<strong>按原文保留</strong>"
        let insertion = try await insert(text, atX: 100, y: 120, mounted: mounted)
        await mounted.editor.saveDraft()

        XCTAssertEqual(insertion.pagePath, "/")
        XCTAssertEqual(insertion.position.container.tag, "body")
        XCTAssertEqual(insertion.position.coordinateSpace, .relative)
        XCTAssertEqual(insertion.position.breakpoint, .base)
        XCTAssertTrue(mounted.editor.hasChanges)
        XCTAssertTrue(mounted.editor.draftIsCurrent)
        let content = try XCTUnwrap(mounted.editor.draft?.content)
        XCTAssertEqual(try UniversalWebsiteDocument(content: content).manifest.insertions.map(\.text), [text])
        let actual = try await nodeState(insertion.id, mounted: mounted)
        XCTAssertEqual(actual["text"] as? String, text)
        XCTAssertEqual(actual["strongCount"] as? Int, 0)
        XCTAssertEqual(actual["visible"] as? Bool, true)
        XCTAssertNil(mounted.editor.error)
        try assertUnpublished(fixture)
    }

    func testNativeInsertionUndoRedoStylesMovesAndRemovalStayInOnePortableInsertion() async throws {
        let fixture = try await fixture(), mounted = fixture.mounted
        let native = try webView(mounted), nonce = mounted.editor.preview?.nonce, renderID = mounted.editor.renderID
        let insertion = try await insert("可编辑的新文字", mounted: mounted)
        XCTAssertEqual(insertion.position.container.selector, "#canvas")
        let undo = try await evaluate("return window.__agentShelfUniversalEditor.undo();", mounted: mounted)
        XCTAssertEqual(undo as? Bool, true)
        try await waitFor { !mounted.editor.hasChanges }
        let absent = try await nodeState(insertion.id, mounted: mounted)
        XCTAssertEqual(absent["present"] as? Bool, false)
        let redo = try await evaluate("return window.__agentShelfUniversalEditor.redo();", mounted: mounted)
        XCTAssertEqual(redo as? Bool, true)
        try await waitFor { mounted.editor.document?.universalManifest.insertions.first?.id == insertion.id }
        try await selectInsertion(insertion.id, mounted: mounted)
        let changed = try await styleAndMove(insertion.id, mounted: mounted)
        await mounted.editor.saveDraft()
        XCTAssertEqual(changed.style?.font, .serif)
        XCTAssertEqual(mounted.editor.document?.universalManifest.insertions.count, 1)
        XCTAssertTrue(mounted.editor.document?.universalManifest.patches.isEmpty == true)
        let state = try await nodeState(insertion.id, mounted: mounted)
        XCTAssertEqual(state["fontSize"] as? String, "28px")
        XCTAssertEqual(state["color"] as? String, "rgb(34, 68, 102)")
        XCTAssertEqual(try number("x", in: state), 0.25, accuracy: 0.005)
        XCTAssertEqual(try number("y", in: state), 0.35, accuracy: 0.005)
        XCTAssertEqual(try number("width", in: state), 0.4, accuracy: 0.005)

        let removed = try await evaluate("return window.__agentShelfUniversalEditor.removeSelectedInsertion();", mounted: mounted)
        XCTAssertEqual(removed as? Bool, true)
        try await waitFor { !mounted.editor.hasChanges }
        await mounted.editor.saveDraft()
        XCTAssertFalse(mounted.editor.draft?.hasChanges ?? true)
        let undoRemoval = try await evaluate("return window.__agentShelfUniversalEditor.undo();", mounted: mounted)
        XCTAssertEqual(undoRemoval as? Bool, true)
        try await waitFor { mounted.editor.document?.universalManifest.insertions == [changed] }
        let redoRemoval = try await evaluate("return window.__agentShelfUniversalEditor.redo();", mounted: mounted)
        XCTAssertEqual(redoRemoval as? Bool, true)
        try await waitFor { !mounted.editor.hasChanges }
        XCTAssertEqual(mounted.editor.preview?.nonce, nonce)
        XCTAssertEqual(mounted.editor.renderID, renderID)
        XCTAssertTrue(try webView(mounted) === native)
        XCTAssertNil(mounted.editor.error)
        try assertUnpublished(fixture)
    }

    func testDraftReopenAndLocalSubmissionPublishTheInsertionThenTheMountedPageCanKeepAddingText() async throws {
        let fixture = try await fixture(), original = fixture.mounted
        let inserted = try await insert("保存重开的新增文字", mounted: original)
        let changed = try await styleAndMove(inserted.id, mounted: original)
        await original.editor.saveDraft()
        let pending = try XCTUnwrap(original.editor.draft)
        try await original.editor.prepareForTermination()
        original.window.contentViewController = nil
        original.window.close()
        let reopened = try await mount(source: makeSource(project: fixture.project, directory: fixture.directory),
            directory: fixture.directory, defaults: fixture.defaults)
        XCTAssertEqual(reopened.editor.draft?.id, pending.id)
        XCTAssertEqual(reopened.editor.document?.universalManifest.insertions, [changed])
        let state = try await nodeState(inserted.id, mounted: reopened)
        XCTAssertEqual(state["text"] as? String, changed.text)
        XCTAssertEqual(state["visible"] as? Bool, true)
        XCTAssertEqual(try number("x", in: state), 0.25, accuracy: 0.005)
        XCTAssertEqual(state["color"] as? String, "rgb(34, 68, 102)")
        try assertUnpublished(fixture)
        let native = try webView(reopened), nonce = reopened.editor.preview?.nonce

        await reopened.editor.submit(message: "feat: insert website text")

        XCTAssertNil(reopened.editor.error)
        XCTAssertFalse(reopened.editor.hasChanges)
        XCTAssertFalse(reopened.editor.hasConflict)
        let receipt = try XCTUnwrap(reopened.editor.receipt), published = try await fixture.source.load()
        XCTAssertEqual(receipt.revision, published.revision)
        XCTAssertEqual(receipt.writeBaseline, WebsiteWriteBaseline(snapshot: published))
        XCTAssertEqual(try UniversalWebsiteDocument(content: published.content).manifest.insertions, [changed])
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        XCTAssertEqual(published.resources[UniversalWebsitePublication.runtimePath],
            try Data(contentsOf: repository.appendingPathComponent("Sources/AgentShelfWebsite/Resources/UniversalWebsiteRuntime.js")))
        XCTAssertEqual(published.resources[UniversalWebsitePublication.runtimeLicensePath],
            try Data(contentsOf: repository.appendingPathComponent("LICENSE")))
        let sourceHTML = try String(contentsOf: fixture.project.appendingPathComponent("index.html"))
        XCTAssertTrue(sourceHTML.contains("<!-- AgentShelf:runtime:start -->"))
        XCTAssertTrue(sourceHTML.contains("data-manifest=\"agentshelf.design.json\""))
        let second = try await insert("提交后继续新增的草稿", atX: 350, y: 260, mounted: reopened)
        await reopened.editor.saveDraft()
        XCTAssertNotEqual(second.id, inserted.id)
        XCTAssertEqual(reopened.editor.document?.universalManifest.insertions.count, 2)
        XCTAssertTrue(reopened.editor.hasChanges)
        XCTAssertTrue(reopened.editor.draftIsCurrent)
        XCTAssertEqual(reopened.editor.draft?.baseRevision, receipt.revision)
        XCTAssertEqual(reopened.editor.draft?.baseWriteBaseline, receipt.writeBaseline)
        XCTAssertEqual(reopened.editor.preview?.nonce, nonce)
        XCTAssertTrue(try webView(reopened) === native)
        let stillPublished = try await fixture.source.load()
        XCTAssertEqual(stillPublished.content, published.content, "Continuing to insert must save a draft rather than silently republish")
    }

    func testCompactViewportKeepsInsertionInNormalFlowAndWideViewportRestoresItsSavedPosition() async throws {
        let fixture = try await fixture(), mounted = fixture.mounted
        let inserted = try await insert("手机上仍然显示的新增中文", mounted: mounted)
        let changed = try await styleAndMove(inserted.id, mounted: mounted)
        await mounted.editor.saveDraft()
        let content = try XCTUnwrap(mounted.editor.document).encodedContent()
        let nonce = mounted.editor.preview?.nonce, renderID = mounted.editor.renderID
        let native = try webView(mounted)
        try await resize(mounted, width: 375)
        try await waitFor {
            let state = try await self.nodeState(inserted.id, mounted: mounted)
            return state["visible"] as? Bool == true && state["position"] as? String != "absolute"
        }
        let compact = try await nodeState(inserted.id, mounted: mounted)
        XCTAssertEqual(compact["text"] as? String, changed.text)
        XCTAssertEqual(compact["parent"] as? String, "canvas")
        XCTAssertEqual(compact["color"] as? String, "rgb(34, 68, 102)")
        try await selectInsertion(inserted.id, mounted: mounted)
        let positionState = try await evaluate("return window.__agentShelfUniversalEditor.positionState();", mounted: mounted) as? [String: Any]
        XCTAssertEqual(positionState?["supported"] as? Bool, false)
        let refused = try await evaluate("return window.__agentShelfUniversalEditor.positionSelection({x:0.1,y:0.1,width:0.5,breakpoint:'compact'});", mounted: mounted)
        XCTAssertEqual(refused as? Bool, false)
        XCTAssertEqual(try mounted.editor.document?.encodedContent(), content)
        XCTAssertEqual(mounted.editor.document?.universalManifest.insertions.count, 1)

        try await resize(mounted, width: 900)
        try await waitFor {
            let state = try await self.nodeState(inserted.id, mounted: mounted)
            let x = try self.number("x", in: state), y = try self.number("y", in: state)
            let width = try self.number("width", in: state)
            return state["position"] as? String == "absolute" && abs(x - 0.25) < 0.005 &&
                abs(y - 0.35) < 0.005 && abs(width - 0.4) < 0.005
        }
        XCTAssertEqual(try mounted.editor.document?.encodedContent(), content)
        XCTAssertEqual(mounted.editor.preview?.nonce, nonce)
        XCTAssertEqual(mounted.editor.renderID, renderID)
        XCTAssertTrue(try webView(mounted) === native)
        XCTAssertTrue(mounted.editor.draftIsCurrent)
        XCTAssertNil(mounted.editor.error)
        try assertUnpublished(fixture)
    }

    @MainActor private struct InsertionObservedSurfaceFixture: View {
        @ObservedObject var editor: WebsiteEditorModel
        @ObservedObject var size: SurfaceSize
        var body: some View {
            WebsiteSurfaceView(editor: editor, controller: editor.webView)
                .frame(width: size.width, height: 640)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
