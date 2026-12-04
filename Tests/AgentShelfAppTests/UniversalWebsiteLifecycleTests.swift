import AppKit
import SwiftUI
import WebKit
import XCTest
import AgentShelfWebsite
@testable import AgentShelfApp

@MainActor
final class UniversalWebsiteLifecycleTests: XCTestCase {
    @MainActor private struct Fixture {
        let directory: URL
        let project: URL
        let editor: WebsiteEditorModel
        let window: NSWindow
    }

    private func fixture(files: [String: String], manifest: UniversalWebsiteManifest? = nil) async throws -> Fixture {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-UniversalLifecycle-" + UUID().uuidString)
        let project = directory.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        for (path, content) in files {
            let target = project.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: target, atomically: true, encoding: .utf8)
        }
        if let manifest { try JSONEncoder().encode(manifest).write(to: project.appendingPathComponent("agentshelf.design.json")) }
        let suite = "AgentShelf-UniversalLifecycle." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("folder", forKey: "website.sourceChoice")
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let editor = WebsiteEditorModel(drafts: WebsiteDraftStore(directory: directory.appendingPathComponent("drafts")),
            defaults: defaults, loadTimeout: 4)
        await editor.open(LocalFolderWebsiteSource(directory: project, lockDirectory: directory.appendingPathComponent("locks"),
            assetStore: WebsiteAssetStore(directory: directory.appendingPathComponent("assets"))))
        XCTAssertNil(editor.loadFailure)
        XCTAssertTrue(editor.document?.isUniversal == true)
        let host = NSHostingController(rootView: UniversalObservedSurfaceFixture(editor: editor))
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
        return Fixture(directory: directory, project: project, editor: editor, window: window)
    }

    private func findWebView(in view: NSView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        return view.subviews.compactMap { findWebView(in: $0) }.first
    }

    private func nativeWebView(_ fixture: Fixture) throws -> WKWebView {
        try XCTUnwrap(fixture.window.contentView.flatMap { findWebView(in: $0) })
    }

    private func waitFor(_ condition: () async throws -> Bool, timeout: TimeInterval = 6) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("The real universal website lifecycle did not settle within the test deadline")
    }

    private func ready(_ fixture: Fixture) async throws {
        let nonce = try XCTUnwrap(fixture.editor.preview?.nonce)
        try await waitFor {
            fixture.editor.webView.currentNonce == nonce &&
                (fixture.editor.webView.isReady || fixture.editor.webView.errorMessage != nil)
        }
        XCTAssertTrue(fixture.editor.webView.isReady, fixture.editor.webView.errorMessage ?? "Expected a rendered universal page")
        XCTAssertFalse(fixture.editor.webView.isLoading)
        XCTAssertEqual(fixture.editor.webView.progress, 1)
        XCTAssertNil(fixture.editor.webView.errorMessage)
    }

    private func evaluate(_ javascript: String, fixture: Fixture, arguments: [String: Any] = [:],
                          world: WKContentWorld? = nil) async throws -> Any? {
        try await nativeWebView(fixture).callAsyncJavaScript(javascript, arguments: arguments, in: nil, contentWorld: world ?? .defaultClient)
    }

    private func editHeading(_ value: String, fixture: Fixture) async throws {
        let result = try await evaluate("""
        const editor=window.__agentShelfUniversalEditor;
        const target=editor.discover().find(item=>item.anchor.selector==='#heading');
        if (!target || !editor.select(target.anchor)) return false;
        document.execCommand('selectAll');
        return document.execCommand('insertText',false,value);
        """, fixture: fixture, arguments: ["value": value])
        XCTAssertEqual(result as? Bool, true)
        try await waitFor { fixture.editor.document?.universalManifest.patches.contains(where: { $0.text == value }) == true }
    }

    func testPlainHTMLWithoutMainBecomesReadyAndEditsFlowThroughTheRealModelToItsDraft() async throws {
        let html = "<!doctype html><html><head><link rel=\"stylesheet\" href=\"style.css\"></head><body><article><h1 id=\"heading\">普通 HTML 的中文标题</h1><p>没有 main 标签或业务 JSON。</p></article></body></html>"
        let fixture = try await fixture(files: ["index.html": html, "style.css": "article{color:rgb(12,34,56);font-family:serif}"])
        try await ready(fixture)
        XCTAssertEqual(fixture.editor.selectedPageID, "/")
        let state = try await evaluate("return {main:!!document.querySelector('main'),text:document.querySelector('#heading').textContent,color:getComputedStyle(document.querySelector('article')).color,bridge:!!window.__agentShelfUniversalEditor};", fixture: fixture) as? [String: Any]
        XCTAssertEqual(state?["main"] as? Bool, false)
        XCTAssertEqual(state?["color"] as? String, "rgb(12, 34, 56)")
        XCTAssertEqual(state?["bridge"] as? Bool, true)
        let renderID = fixture.editor.renderID
        try await editHeading("通过真实网页编辑的标题\n保留换行", fixture: fixture)
        await fixture.editor.saveDraft()
        XCTAssertTrue(fixture.editor.draftIsCurrent)
        XCTAssertTrue(fixture.editor.draft?.hasChanges == true)
        XCTAssertEqual(fixture.editor.renderID, renderID, "Typing and saving must preserve the mounted DOM")
        XCTAssertEqual(try String(contentsOf: fixture.project.appendingPathComponent("index.html")), html)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.appendingPathComponent("agentshelf.design.json").path), "Saving a draft must not publish its design file")
        let pageWorld = try await evaluate("return typeof window.__agentShelfUniversalEditor;", fixture: fixture, world: .page)
        XCTAssertEqual(pageWorld as? String, "undefined", "The source page must not gain the isolated editor API")
        XCTAssertNil(fixture.editor.error)
    }

    func testModuleRelativeImportAndJSONFetchProduceReadyContentWithoutMain() async throws {
        let fixture = try await fixture(files: [
            "index.html": "<html><head><script type=\"module\" src=\"/app/main.mjs\"></script></head><body><div id=\"root\"></div></body></html>",
            "app/label.mjs": "export const label='模块加载：';",
            "app/main.mjs": """
            import {label} from './label.mjs';
            const response=await fetch('/data/content.json');
            if(!response.ok)throw new Error('JSON request failed');
            const data=await response.json();
            await new Promise(resolve=>setTimeout(resolve,40));
            const heading=document.createElement('h1');heading.id='heading';heading.textContent=label+data.title;
            document.querySelector('#root').replaceChildren(heading);
            window.fixtureLoaded={module:true,jsonStatus:response.status};
            """,
            "data/content.json": "{\"title\":\"来自 JSON 的中文\"}"
        ])
        try await ready(fixture)
        let state = try await evaluate("return {text:document.querySelector('#heading')?.textContent,main:!!document.querySelector('main'),values:window.__agentShelfUniversalEditor.discover().map(item=>item.value)};", fixture: fixture) as? [String: Any]
        XCTAssertEqual(state?["text"] as? String, "模块加载：来自 JSON 的中文")
        XCTAssertEqual(state?["main"] as? Bool, false)
        XCTAssertTrue((state?["values"] as? [String] ?? []).contains("模块加载：来自 JSON 的中文"))
        let trace = try await evaluate("return window.fixtureLoaded;", fixture: fixture, world: .page) as? [String: Any]
        XCTAssertEqual(trace?["module"] as? Bool, true)
        XCTAssertEqual(trace?["jsonStatus"] as? Int, 200)
        XCTAssertNil(fixture.editor.error)
    }

    func testDelayedScriptShellWaitsForRealContentRatherThanUsingTheEmptyStaticCanvasPath() async throws {
        for type in ["", "text/javascript1.5", "application/x-javascript"] {
            let fixture = try await fixture(files: ["index.html": """
            <html><head><script type="\(type)">
            setTimeout(()=>{const h=document.createElement('h1');h.id='heading';
            h.textContent='脚本延迟生成的页面';document.body.append(h);},350);
            </script></head><body></body></html>
            """])
            try await ready(fixture)
            let heading = try await evaluate("return document.querySelector('#heading')?.textContent;", fixture: fixture)
            XCTAssertEqual(heading as? String, "脚本延迟生成的页面", type)
            XCTAssertFalse(fixture.editor.document?.isChanged ?? true)
        }
    }

    func testNestedEntryKeepsItsRelativeModuleDataAndStyleBaseAcrossPageChanges() async throws {
        let fixture = try await fixture(files: [
            "index.html": "<html><head></head><body><h1 id=\"heading\">根页面</h1></body></html>",
            "products/index.html": "<html><head><link rel=\"stylesheet\" href=\"./page.css\"><script type=\"module\" src=\"./page.mjs\"></script></head><body><section id=\"root\"></section></body></html>",
            "products/page.css": "#heading{color:rgb(45,67,89)}",
            "products/page.mjs": "const data=await(await fetch('./page.json')).json();const h=document.createElement('h1');h.id='heading';h.textContent=data.title;document.querySelector('#root').append(h);",
            "products/page.json": "{\"title\":\"嵌套商品页面\"}"
        ])
        try await ready(fixture)
        let view = try nativeWebView(fixture)
        for page in ["/products/", "/", "/products/"] {
            await fixture.editor.selectPage(page)
            try await ready(fixture)
            XCTAssertTrue(try nativeWebView(fixture) === view)
            XCTAssertEqual(fixture.editor.selectedPageID, page)
            let state = try await evaluate("return {text:document.querySelector('#heading')?.textContent,color:getComputedStyle(document.querySelector('#heading')).color,path:location.pathname,base:document.baseURI};", fixture: fixture) as? [String: Any]
            XCTAssertEqual(state?["text"] as? String, page == "/" ? "根页面" : "嵌套商品页面")
            if page != "/" {
                XCTAssertEqual(fixture.editor.preview?.entryPath, "products/index.html")
                XCTAssertEqual(state?["color"] as? String, "rgb(45, 67, 89)")
                XCTAssertEqual(state?["path"] as? String, "/products/")
                XCTAssertTrue((state?["base"] as? String ?? "").hasSuffix("/products/"))
            }
        }
        XCTAssertNil(fixture.editor.error)
    }

    func testSameEntrySPARouteDiscoveryRemountsTheRightRouteAndKeepsEditsSeparate() async throws {
        let fixture = try await fixture(files: [
            "index.html": "<html><head><script defer src=\"/app.js\"></script></head><body><div id=\"app\"></div></body></html>",
            "app.js": """
            function render(){
              const details=location.pathname==='/details';
              const h=document.createElement('h1');h.id='heading';h.textContent=details?'商品详情二':'SPA 首页';
              const button=document.createElement('button');button.id='next';button.textContent='下一页';
              button.onclick=()=>{history.pushState({},'', '/details?item=2');render();};
              document.querySelector('#app').replaceChildren(h,button);
            }
            addEventListener('popstate',render);render();
            """
        ])
        try await ready(fixture)
        let native = try nativeWebView(fixture)
        try await editHeading("首页的未提交文字", fixture: fixture)
        let originalNonce = fixture.editor.preview?.nonce
        _ = try await evaluate("document.querySelector('#next').click();return true;", fixture: fixture, world: .page)
        try await waitFor { fixture.editor.selectedPageID == "/details?item=2" && fixture.editor.preview?.nonce != originalNonce }
        try await ready(fixture)
        XCTAssertTrue(try nativeWebView(fixture) === native)
        XCTAssertEqual(fixture.editor.preview?.entryPath, "index.html")
        XCTAssertEqual(fixture.editor.document?.universalManifest.pages.first(where: { $0.path == "/details?item=2" })?.entryPath, "index.html")
        let details = try await evaluate("return {text:document.querySelector('#heading')?.textContent,path:location.pathname,query:location.search};", fixture: fixture) as? [String: Any]
        XCTAssertEqual(details?["text"] as? String, "商品详情二")
        XCTAssertEqual(details?["path"] as? String, "/details")
        XCTAssertEqual(details?["query"] as? String, "?item=2")
        try await editHeading("详情页独立编辑", fixture: fixture)
        let patches = try XCTUnwrap(fixture.editor.document?.universalManifest.patches)
        XCTAssertEqual(patches.first(where: { $0.pagePath == "/" })?.text, "首页的未提交文字")
        XCTAssertEqual(patches.first(where: { $0.pagePath == "/details?item=2" })?.text, "详情页独立编辑")
        await fixture.editor.selectPage("/")
        try await ready(fixture)
        let home = try await evaluate("return document.querySelector('#heading')?.textContent;", fixture: fixture)
        XCTAssertEqual(home as? String, "首页的未提交文字")
        await fixture.editor.saveDraft()
        XCTAssertTrue(fixture.editor.draftIsCurrent)
        XCTAssertEqual(fixture.editor.document?.universalManifest.patches.count, 2)
        XCTAssertNil(fixture.editor.error)
    }

    func testReadOnlyHTMLLinkPreservesQueryAndSelectsTheMatchingNestedEntryWithoutDirtyingDraft() async throws {
        let fixture = try await fixture(files: [
            "index.html": "<html><head></head><body><h1>Root</h1><a id=\"next\" href=\"products/?item=2\">Products</a></body></html>",
            "products/index.html": "<html><head></head><body><h1 id=\"heading\">Nested product</h1><p id=\"query\"></p><script>document.querySelector('#query').textContent=location.search;</script></body></html>"
        ])
        try await ready(fixture)
        await fixture.editor.toggleEditing()
        try await ready(fixture)
        _ = try await evaluate("document.querySelector('#next').click();return true;", fixture: fixture, world: .page)
        try await waitFor { fixture.editor.selectedPageID == "/products/?item=2" }
        try await ready(fixture)
        XCTAssertEqual(fixture.editor.preview?.entryPath, "products/index.html")
        let text = try await evaluate("return document.querySelector('#query').textContent;", fixture: fixture)
        XCTAssertEqual(text as? String, "?item=2")
        XCTAssertFalse(fixture.editor.hasChanges)
        XCTAssertTrue(fixture.editor.document?.persistentUniversalManifest.pages.allSatisfy { $0.path != "/products/?item=2" } == true)
        XCTAssertNil(fixture.editor.error)
    }

    private func fixtureWithAnUneditedDiscoveredRoute() async throws -> Fixture {
        let fixture = try await fixture(files: [
            "index.html": "<html><head><script defer src=\"/app.js\"></script></head><body><div id=\"app\"></div></body></html>",
            "app.js": """
            function render(){
              const h=document.createElement('h1');h.id='heading';h.textContent=location.pathname==='/details'?'未编辑的详情页':'SPA 首页';
              const button=document.createElement('button');button.id='next';button.textContent='发现详情路由';
              button.onclick=()=>{history.pushState({},'', '/details?item=2');render();};
              document.querySelector('#app').replaceChildren(h,button);
            }
            addEventListener('popstate',render);render();
            """
        ])
        try await ready(fixture)
        let nonce = fixture.editor.preview?.nonce
        _ = try await evaluate("document.querySelector('#next').click();return true;", fixture: fixture, world: .page)
        try await waitFor { fixture.editor.selectedPageID == "/details?item=2" && fixture.editor.preview?.nonce != nonce }
        try await ready(fixture)
        XCTAssertFalse(fixture.editor.hasChanges, "Discovering a route alone must not create a publishable edit")
        await fixture.editor.selectPage("/")
        try await ready(fixture)
        XCTAssertTrue(fixture.editor.document?.universalManifest.pages.contains(where: { $0.path == "/details?item=2" }) == true)
        return fixture
    }

    func testSubmissionKeepsTheMountedBridgeCatalogForFurtherEditingAfterUnusedRouteProjection() async throws {
        let fixture = try await fixtureWithAnUneditedDiscoveredRoute()
        let native = try nativeWebView(fixture)
        try await editHeading("第一版已提交文案", fixture: fixture)
        let nonce = fixture.editor.preview?.nonce, renderID = fixture.editor.renderID

        await fixture.editor.submit(message: "docs: update website copy")

        XCTAssertNil(fixture.editor.error)
        XCTAssertFalse(fixture.editor.hasConflict)
        XCTAssertFalse(fixture.editor.hasChanges)
        XCTAssertNotNil(fixture.editor.receipt)
        XCTAssertEqual(fixture.editor.preview?.nonce, nonce)
        XCTAssertEqual(fixture.editor.renderID, renderID)
        XCTAssertTrue(try nativeWebView(fixture) === native)
        let published = try UniversalWebsiteDocument(content: String(contentsOf: fixture.project.appendingPathComponent("agentshelf.design.json")))
        XCTAssertEqual(published.manifest.pages.map(\.path), ["/"], "An untouched discovered route must stay outside the publication")
        XCTAssertTrue(fixture.editor.document?.universalManifest.pages.contains(where: { $0.path == "/details?item=2" }) == true,
            "The live bridge still owns this catalog even though persistence projected it out")

        try await editHeading("提交后继续编辑的第二版", fixture: fixture)
        await fixture.editor.saveDraft()

        XCTAssertNil(fixture.editor.error, "A valid same-bridge edit must not fail strict page-catalog validation")
        XCTAssertTrue(fixture.editor.hasChanges)
        XCTAssertTrue(fixture.editor.draftIsCurrent)
        XCTAssertEqual(fixture.editor.draft?.baseRevision, fixture.editor.receipt?.revision)
        XCTAssertTrue(fixture.editor.draft?.content.contains("提交后继续编辑的第二版") == true)
        XCTAssertEqual(fixture.editor.preview?.nonce, nonce)
        XCTAssertTrue(try nativeWebView(fixture) === native)
        let stillPublished = try UniversalWebsiteDocument(content: String(contentsOf: fixture.project.appendingPathComponent("agentshelf.design.json")))
        XCTAssertEqual(stillPublished.manifest.patches.first?.text, "第一版已提交文案", "Saving the next draft must not silently submit it")
    }

    func testExternalSourceSaveAndAgentReceiptKeepTheBridgeCatalogForTheNextDraft() async throws {
        let fixture = try await fixtureWithAnUneditedDiscoveredRoute()
        try await editHeading("由 Agent 写回的第一版", fixture: fixture)
        await fixture.editor.saveDraft()
        let pending = try XCTUnwrap(fixture.editor.draft)
        let native = try nativeWebView(fixture), nonce = fixture.editor.preview?.nonce
        let agentSource = LocalFolderWebsiteSource(directory: fixture.project, lockDirectory: fixture.directory.appendingPathComponent("locks"),
            assetStore: WebsiteAssetStore(directory: fixture.directory.appendingPathComponent("assets")))
        let receipt = try await agentSource.save(content: pending.content, expectedRevision: pending.baseRevision,
            baseline: pending.baseWriteBaseline, message: "docs: update website copy")
        let agentStore = WebsiteDraftStore(directory: fixture.directory.appendingPathComponent("drafts"))
        _ = try await agentStore.markSubmitted(id: pending.id, expectedContent: pending.content, receipt: receipt)

        await fixture.editor.synchronizeSavedReceipt()

        XCTAssertNil(fixture.editor.error)
        XCTAssertEqual(fixture.editor.receipt, receipt)
        XCTAssertFalse(fixture.editor.hasChanges)
        XCTAssertTrue(fixture.editor.document?.universalManifest.pages.contains(where: { $0.path == "/details?item=2" }) == true)
        XCTAssertEqual(fixture.editor.preview?.nonce, nonce)
        XCTAssertTrue(try nativeWebView(fixture) === native)
        try await editHeading("Agent 写回后窗口继续编辑", fixture: fixture)
        await fixture.editor.saveDraft()

        XCTAssertNil(fixture.editor.error, "Receipt adoption must not invalidate the existing bridge's route catalog")
        XCTAssertFalse(fixture.editor.hasConflict)
        XCTAssertTrue(fixture.editor.draftIsCurrent)
        XCTAssertTrue(fixture.editor.hasChanges)
        let stored = try await agentStore.draft(id: pending.id)
        XCTAssertEqual(stored.baseRevision, receipt.revision)
        XCTAssertEqual(stored.baseWriteBaseline, receipt.writeBaseline)
        XCTAssertTrue(stored.baseContent.contains("由 Agent 写回的第一版"))
        XCTAssertTrue(stored.content.contains("Agent 写回后窗口继续编辑"))
        XCTAssertEqual(fixture.editor.preview?.nonce, nonce)
        XCTAssertTrue(try nativeWebView(fixture) === native)
    }
}

@MainActor
private struct UniversalObservedSurfaceFixture: View {
    @ObservedObject var editor: WebsiteEditorModel
    var body: some View {
        WebsiteSurfaceView(editor: editor, controller: editor.webView).frame(width: 920, height: 660)
    }
}
