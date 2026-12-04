import XCTest
import WebKit
@testable import AgentShelfWebsite

final class WebsitePreviewTests: XCTestCase {
    private func document(title: String = "中文首页") throws -> WebsiteDocument {
        let ids = ["home", "works", "solutions", "notes", "about"]
        var pages: [String: Any] = [:]
        pages["home"] = Dictionary(uniqueKeysWithValues: ["eyebrow", "title", "intro", "thought", "workNote", "recentTitle", "recentIntro", "practiceTitle", "practiceNote", "afterTitle", "afterNote"].map { ($0, $0 == "title" ? title : "原文 " + $0) })
        for id in ["works", "solutions", "notes"] {
            pages[id] = ["intro": "简介", "entries": [["title": "条目", "meta": "主题", "body": "短文", "description": "说明", "detail": "详细文字"]]]
        }
        pages["about"] = ["intro": "关于", "applications": "应用", "workflows": "", "prototypes": "原型", "email": "", "telegram": "", "x": "", "github": "dev-zy23"]
        let object: [String: Any] = ["schemaVersion": 1, "site": ["name": "ZY AI", "version": "0.2.1", "navigation": ids.map { ["page": $0, "label": $0, "path": $0 == "home" ? "" : $0 + "/"] }], "pages": pages]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        return try WebsiteDocument(content: text)
    }

    private let template = """
        <!doctype html><html><head><meta charset="utf-8"><!-- ZYAI_SITE_CONTENT --><link rel="stylesheet" href="style.css"><script src="space.js" defer></script></head>
        <body><a class="brand"><span class="latin">ZY AI</span></a><nav><a data-page="home" href="./">home</a><a data-page="works" href="works/">works</a></nav><main></main></body></html>
        """

    private func snapshot(document: WebsiteDocument, extra: [String: Data] = [:]) throws -> WebsiteSnapshot {
        let script = """
            const content = JSON.parse(document.querySelector('#site-content').textContent);
            const main = document.querySelector('main');
            const title = document.createElement('h1'); title.id = 'page-title'; title.textContent = content.pages.home.title;
            const intro = document.createElement('p'); intro.dataset.field = 'intro'; intro.textContent = content.pages.home.intro;
            main.append(title, intro);
            """
        var resources = ["index.html": Data(template.utf8), "style.css": Data("body{color:#123}".utf8), "space.js": Data(script.utf8)]
        resources.merge(extra) { _, new in new }
        return WebsiteSnapshot(location: .folder(URL(fileURLWithPath: "/tmp/website-preview-tests")), contentPath: "content.json", resourceRoot: "public", revision: "revision", content: try document.encodedContent(), resources: resources)
    }

    func testEmbeddedJSONCannotCloseScriptAndPreservesChineseAndSeparators() throws {
        let title = "中文\n</script><script>alert(1)</script>&<>\u{2028}\u{2029}"
        let document = try document(title: title)
        let preview = try WebsitePreviewBuilder.build(snapshot: snapshot(document: document), document: document, pageID: "home", editing: true, nonce: "test-nonce")
        XCTAssertFalse(preview.html.contains(title))
        XCTAssertTrue(preview.html.contains("\\u003c/script\\u003e") || preview.html.contains("\\u003c\\/script\\u003e"))
        XCTAssertTrue(preview.html.contains("\\u2028"))
        XCTAssertTrue(preview.html.contains("\\u2029"))
        let pattern = try NSRegularExpression(pattern: #"<script type="application/json" id="site-content" data-page="home">([\s\S]*?)</script>"#)
        let match = try XCTUnwrap(pattern.firstMatch(in: preview.html, range: NSRange(preview.html.startIndex..., in: preview.html)))
        let range = try XCTUnwrap(Range(match.range(at: 1), in: preview.html))
        let decoded = try JSONSerialization.jsonObject(with: Data(preview.html[range].utf8)) as? [String: Any]
        let home = (decoded?["pages"] as? [String: Any])?["home"] as? [String: Any]
        XCTAssertEqual(home?["title"] as? String, title)
    }

    func testPreviewUsesSnapshotResourcesAndRestrictivePolicy() throws {
        let document = try document()
        let snapshot = try snapshot(document: document)
        let preview = try WebsitePreviewBuilder.build(snapshot: snapshot, document: document, pageID: "home", editing: true, nonce: "test-nonce")
        XCTAssertEqual(preview.resources["style.css"], snapshot.resources["style.css"])
        XCTAssertEqual(preview.resources["index.html"], Data(preview.html.utf8))
        XCTAssertTrue(preview.html.contains("agentshelf-site://preview/"))
        for directive in ["connect-src 'none'", "frame-src 'none'", "object-src 'none'", "form-action 'none'"] { XCTAssertTrue(WebsitePreviewBuilder.contentSecurityPolicy.contains(directive)) }
        XCTAssertFalse(WebsitePreviewBuilder.contentSecurityPolicy.contains("unsafe-eval"))
        XCTAssertFalse(WebsitePreviewBuilder.contentSecurityPolicy.contains("script-src 'self' 'unsafe-inline'"))
        XCTAssertTrue(preview.editableFieldIDs.contains("/pages/home/title"))
        XCTAssertFalse(preview.editableFieldIDs.contains("/pages/works/entries/0/title"))
        XCTAssertFalse(preview.editableFieldIDs.contains("/pages/works/entries/0/detail"))
        XCTAssertFalse(preview.editableFieldIDs.contains("/site/version"))
    }

    func testResourcePathsRejectTraversalNetworkAndAmbiguousEncoding() throws {
        for path in ["../secret.js", "/tmp/secret.js", "a/../secret.js", "a//x.js", "a\\x.js", "x.js?token=1", "a%2fb.js"] { XCTAssertFalse(WebsitePreviewBuilder.isSafeResourcePath(path), path) }
        for path in ["content.json", "data/catalog.json", "assets/app.mjs"] { XCTAssertTrue(WebsitePreviewBuilder.isSafeResourcePath(path), path) }
        for raw in ["file:///tmp/a.js", "https://preview/a.js", "agentshelf-site://evil/a.js", "agentshelf-site://preview/a/%2e%2e/a.js", "agentshelf-site://preview/%252e%252e/a.js", "agentshelf-site://user@preview/a.js"] { XCTAssertNil(WebsitePreviewBuilder.resourcePath(for: URL(string: raw)!), raw) }
        XCTAssertEqual(WebsitePreviewBuilder.resourcePath(for: URL(string: "agentshelf-site://preview/style.css?v=1")!), "style.css")
        let document = try document()
        XCTAssertThrowsError(try WebsitePreviewBuilder.build(snapshot: snapshot(document: document, extra: ["../secret.js": Data()]), document: document, pageID: "home", editing: true, nonce: "nonce"))
    }

    func testNativeValidationRejectsForeignFieldNonceAndReadOnlyMessages() throws {
        let document = try document()
        let preview = try WebsitePreviewBuilder.build(snapshot: snapshot(document: document), document: document, pageID: "home", editing: true, nonce: "nonce")
        let value = "中文第一行\n\n第二行  "
        XCTAssertEqual(try preview.validatedEdit(id: "/pages/home/title", value: value, nonce: "nonce").value, value)
        XCTAssertThrowsError(try preview.validatedEdit(id: "/pages/home/title", value: "bad", nonce: "old-nonce"))
        XCTAssertThrowsError(try preview.validatedEdit(id: "/site/version", value: "bad", nonce: "nonce"))
        XCTAssertThrowsError(try preview.validatedEdit(id: "/pages/home/title", value: String(repeating: "x", count: WebsiteLimits.contentBytes + 1), nonce: "nonce"))
        let readOnly = try WebsitePreviewBuilder.build(snapshot: snapshot(document: document), document: document, pageID: "home", editing: false, nonce: "nonce")
        XCTAssertThrowsError(try readOnly.validatedEdit(id: "/pages/home/title", value: "bad", nonce: "nonce"))
    }

    @MainActor func testWebKitInlineInputFlushAndIsolatedBridge() async throws {
        var document = try document()
        // Production space.js uses site.name for document.title, while the brand
        // shell in index.html is static markup and must not pretend to save it.
        try document.setValue("不同的文档名称", for: "/site/name")
        let preview = try WebsitePreviewBuilder.build(snapshot: snapshot(document: document), document: document, pageID: "home", editing: true, nonce: "web-nonce")
        let loaded = expectation(description: "Preview rendered")
        let edited = expectation(description: "Immediate native edit")
        let harness = PreviewWebKitHarness(resources: preview.resources, loaded: loaded, edited: edited)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(harness, forURLScheme: WebsitePreviewBuilder.scheme)
        configuration.userContentController.add(harness, contentWorld: .defaultClient, name: "agentShelfEditor")
        configuration.userContentController.addUserScript(WKUserScript(source: preview.bridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        webView.navigationDelegate = harness
        webView.load(URLRequest(url: WebsitePreviewBuilder.baseURL.appendingPathComponent("index.html")))
        await fulfillment(of: [loaded], timeout: 8)
        XCTAssertNil(harness.error)
        let hidden = try await webView.callAsyncJavaScript("return !window.webkit?.messageHandlers?.agentShelfEditor && !window.__agentShelfEditor;", arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(hidden as? Bool, true)
        let shell = try await webView.callAsyncJavaScript("const brand=document.querySelector('.brand .latin'); return {text:brand.textContent,editable:brand.isContentEditable,hasNameField:window.__agentShelfEditor.collect().some(edit=>edit.id==='/site/name')};", arguments: [:], in: nil, contentWorld: .defaultClient) as? [String: Any]
        XCTAssertEqual(shell?["text"] as? String, "ZY AI")
        XCTAssertEqual(shell?["editable"] as? Bool, false)
        XCTAssertEqual(shell?["hasNameField"] as? Bool, false)
        let value = "刚刚输入的中文\n最后一行  "
        let result = try await webView.callAsyncJavaScript("const node = document.querySelector('#page-title'); node.textContent = value; node.dispatchEvent(new Event('input', {bubbles:true})); return window.__agentShelfEditor.collect();", arguments: ["value": value], in: nil, contentWorld: .defaultClient)
        await fulfillment(of: [edited], timeout: 3)
        let values = try XCTUnwrap(result as? [[String: Any]])
        let title = try XCTUnwrap(values.first { $0["id"] as? String == "/pages/home/title" })
        XCTAssertEqual(title["value"] as? String, value)
        XCTAssertEqual(harness.lastEdit?["value"] as? String, value)
        XCTAssertEqual(harness.lastEdit?["nonce"] as? String, "web-nonce")
        webView.stopLoading()
        configuration.userContentController.removeScriptMessageHandler(forName: "agentShelfEditor", contentWorld: .defaultClient)
    }

    @MainActor func testEntryFieldsPreserveDisclosureAndDoNotSavePlaceholderText() async throws {
        let original = try document()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(original.encodedContent().utf8)) as? [String: Any])
        var pages = try XCTUnwrap(object["pages"] as? [String: Any])
        var works = try XCTUnwrap(pages["works"] as? [String: Any])
        var entries = try XCTUnwrap(works["entries"] as? [[String: Any]])
        entries.append(["title": "第二条目", "meta": "", "body": "", "description": "", "detail": ""])
        works["entries"] = entries; pages["works"] = works; object["pages"] = pages
        let document = try WebsiteDocument(content: String(decoding: JSONSerialization.data(withJSONObject: object), as: UTF8.self))
        let render = """
            const content=JSON.parse(document.querySelector('#site-content').textContent), main=document.querySelector('main');
            const mast=document.createElement('header'); mast.className='page-intro'; const intro=document.createElement('p'); intro.textContent=content.pages.works.intro; mast.append(intro); main.append(mast);
            for(const entry of content.pages.works.entries){
              const item=document.createElement('details'); item.className='folio-item';
              const summary=document.createElement('summary');
              for(const [key, name] of [['title','work-name'],['body','work-tagline'],['description','work-intro']]) { const node=document.createElement('span'); node.className=name; node.textContent=entry[key]; summary.append(node); }
              const disclosure=document.createElement('span'); disclosure.className='work-disclosure'; disclosure.textContent='展开'; summary.append(disclosure);
              const detail=document.createElement('p'); detail.className='work-detail-copy'; detail.textContent=entry.detail || '更多内容待补充。';
              item.append(summary,detail); main.append(item);
            }
            """
        let snapshot = try snapshot(document: document, extra: ["space.js": Data(render.utf8)])
        let preview = try WebsitePreviewBuilder.build(snapshot: snapshot, document: document, pageID: "works", editing: true, nonce: "entry-nonce")
        let loaded = expectation(description: "Entries rendered"), edited = expectation(description: "Entry edit received")
        let harness = PreviewWebKitHarness(resources: preview.resources, loaded: loaded, edited: edited, editedFieldID: "/pages/works/entries/0/detail")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(harness, forURLScheme: WebsitePreviewBuilder.scheme)
        configuration.userContentController.add(harness, contentWorld: .defaultClient, name: "agentShelfEditor")
        configuration.userContentController.addUserScript(WKUserScript(source: preview.bridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        webView.navigationDelegate = harness
        webView.load(URLRequest(url: WebsitePreviewBuilder.baseURL.appendingPathComponent("index.html")))
        await fulfillment(of: [loaded], timeout: 8)
        let result = try await webView.callAsyncJavaScript("""
            const item=document.querySelector('.folio-item');
            const closedDetail=window.__agentShelfEditor.collect().find(edit=>edit.id==='/pages/works/entries/0/detail')?.value;
            item.querySelector('.work-name').click(); const stayedClosed=!item.open;
            item.querySelector('.work-disclosure').click(); const disclosed=item.open;
            const detail=item.querySelector('.work-detail-copy'); detail.textContent='新详情\\n中文末行'; detail.dispatchEvent(new Event('input',{bubbles:true}));
            return {closedDetail,stayedClosed,disclosed,edits:window.__agentShelfEditor.collect()};
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        await fulfillment(of: [edited], timeout: 3)
        let output = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(output["closedDetail"] as? String, "详细文字")
        XCTAssertEqual(output["stayedClosed"] as? Bool, true)
        XCTAssertEqual(output["disclosed"] as? Bool, true)
        let edits = try XCTUnwrap(output["edits"] as? [[String: Any]])
        XCTAssertEqual(edits.first { $0["id"] as? String == "/pages/works/entries/0/detail" }?["value"] as? String, "新详情\n中文末行")
        XCTAssertFalse(edits.contains { $0["id"] as? String == "/pages/works/entries/1/detail" })
        configuration.userContentController.removeScriptMessageHandler(forName: "agentShelfEditor", contentWorld: .defaultClient)
        webView.stopLoading()
    }

    @MainActor func testHomeTitlePasteKeepsExactNewlinesWithRenderedAIEmphasis() async throws {
        let document = try document(title: "用 AI，\n把想法做出来。")
        // Match the real space.js renderHome title DOM: text + an inline B for
        // AI + text containing the authored line break, inside a block H1.
        let render = #"""
            const content=JSON.parse(document.querySelector('#site-content').textContent);
            const headline=document.createElement('h1'); headline.id='page-title'; headline.className='display';
            for(const text of content.pages.home.title.split(/(\bAI\b)/)) {
              if(text==='AI') { const emphasis=document.createElement('b'); emphasis.className='accent-ai'; emphasis.textContent=text; headline.append(emphasis); }
              else headline.append(document.createTextNode(text));
            }
            document.querySelector('main').append(headline);
            """#
        let snapshot = try snapshot(document: document, extra: ["space.js": Data(render.utf8),
            "style.css": Data("h1{font-size:64px;line-height:1.1;white-space:pre-line}".utf8)])
        let preview = try WebsitePreviewBuilder.build(snapshot: snapshot, document: document, pageID: "home", editing: true, nonce: "paste-nonce")
        let loaded = expectation(description: "Home title rendered")
        let harness = PreviewWebKitHarness(resources: preview.resources, loaded: loaded, edited: nil)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(harness, forURLScheme: WebsitePreviewBuilder.scheme)
        configuration.userContentController.add(harness, contentWorld: .defaultClient, name: "agentShelfEditor")
        configuration.userContentController.addUserScript(WKUserScript(source: preview.bridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        webView.navigationDelegate = harness
        webView.load(URLRequest(url: WebsitePreviewBuilder.baseURL.appendingPathComponent("index.html")))
        await fulfillment(of: [loaded], timeout: 8)
        for value in ["用 AI，\n让网站文字修改更直接。", "用 AI，\n让网站文字修改更直接。\n", "用 AI，\n让网站文字修改更直接。\n\n"] {
            let result = try await webView.callAsyncJavaScript("""
                const node=document.querySelector('#page-title'); node.focus();
                const selection=window.getSelection(), range=document.createRange(); range.selectNodeContents(node); selection.removeAllRanges(); selection.addRange(range);
                const transfer=new DataTransfer(); transfer.setData('text/plain',value);
                node.dispatchEvent(new ClipboardEvent('paste',{bubbles:true,cancelable:true,clipboardData:transfer}));
                return {html:node.innerHTML,inner:node.innerText,value:window.__agentShelfEditor.collect().find(edit=>edit.id==='/pages/home/title')?.value};
                """, arguments: ["value": value], in: nil, contentWorld: .defaultClient) as? [String: Any]
            XCTAssertEqual(result?["value"] as? String, value)
        }
        configuration.userContentController.removeScriptMessageHandler(forName: "agentShelfEditor", contentWorld: .defaultClient)
        webView.stopLoading()
    }
}

@MainActor private final class PreviewWebKitHarness: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler {
    let resources: [String: Data]
    let loaded: XCTestExpectation
    let edited: XCTestExpectation?
    let editedFieldID: String
    var error: Error?
    var lastEdit: [String: Any]?
    init(resources: [String: Data], loaded: XCTestExpectation, edited: XCTestExpectation?, editedFieldID: String = "/pages/home/title") { self.resources = resources; self.loaded = loaded; self.edited = edited; self.editedFieldID = editedFieldID }
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let path = WebsitePreviewBuilder.resourcePath(for: url), let data = resources[path] else { task.didFailWithError(WebsiteSourceError.missingResource); return }
        let type = path.hasSuffix(".js") ? "text/javascript" : path.hasSuffix(".css") ? "text/css" : "text/html"
        task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: "utf-8")); task.didReceive(data); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { self.error = error; loaded.fulfill() }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let value = message.body as? [String: Any], value["id"] as? String == editedFieldID { lastEdit = value; edited?.fulfill() }
    }
}
