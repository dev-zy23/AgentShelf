import WebKit
import XCTest
@testable import AgentShelfWebsite

@MainActor
final class WebsiteHomeRecentPreviewTests: XCTestCase {
    private func document() throws -> WebsiteDocument {
        let pages = ["home", "works", "solutions", "notes", "about"]
        let content: [String: Any] = [
            "schemaVersion": 1,
            "site": ["name": "Recent fixture", "navigation": pages.map { ["page": $0, "label": $0, "path": $0 == "home" ? "" : $0 + "/"] }],
            "pages": [
                "home": ["title": "首页", "intro": "首页简介"],
                "works": ["intro": "作品简介", "entries": [
                    ["title": "重复标题", "body": "作品甲摘要", "meta": "作品甲副标题", "description": "作品甲描述", "detail": "作品甲详情"],
                    ["title": "重复标题", "body": "作品乙摘要", "meta": "作品乙副标题", "description": "作品乙描述", "detail": "作品乙详情"],
                    ["title": "作品丙", "body": "", "meta": "作品丙回退副标题", "description": "作品丙描述", "detail": "作品丙详情"]
                ]],
                "solutions": ["intro": "方案简介", "entries": [["title": "方案", "body": "方案摘要", "meta": "方案副标题"]]],
                "notes": ["intro": "随笔简介", "entries": []],
                "about": ["intro": "关于"]
            ]
        ]
        return try WebsiteDocument(content: String(decoding: JSONSerialization.data(withJSONObject: content), as: UTF8.self))
    }

    // This small, authored fixture models the production renderer's public DOM
    // contract, not its implementation or content. Both carousel items reuse the
    // same text nodes; body falls back to meta, and position is carried by steps.
    private let carousel = #"""
    window.showRecent = (pane, entries, { linkForEntry = index => 'works/' + (index + 1) + '/' } = {}) => {
      if (!entries.length) return;
      pane.hidden = false;
      const title = pane.querySelector('.recent-name');
      const description = pane.querySelector('.recent-description');
      const steps = pane.querySelector('.page-steps');
      const detail = pane.querySelector('.recent-detail');
      let index = 0, timer;
      const markers = entries.map((entry, position) => {
        const button = document.createElement('button');
        button.type = 'button'; button.className = 'page-step';
        button.dataset.position = String(position); button.textContent = String(position + 1);
        button.addEventListener('click', () => select(position));
        steps.append(button); return button;
      });
      function paint() {
        const item = entries[index];
        title.textContent = item.title;
        description.textContent = item.body || item.meta;
        detail.href = linkForEntry(index);
        markers.forEach((button, position) => {
          if (position === index) button.setAttribute('aria-current', 'true');
          else button.removeAttribute('aria-current');
        });
        pane.dataset.paintCount = String(Number(pane.dataset.paintCount || 0) + 1);
      }
      function schedule() {
        clearTimeout(timer);
        timer = setTimeout(next, 60000);
      }
      function next() { select((index + 1) % entries.length); }
      function select(position) { if (position !== index) { index = position; paint(); } schedule(); }
      paint(); schedule();
      return () => clearTimeout(timer);
    };
    """#

    private let renderer = #"""
    (() => {
      const embedded = document.querySelector('#site-content');
      const content = JSON.parse(embedded.textContent), page = embedded.dataset.page;
      const main = document.querySelector('main');
      if (page === 'home') {
        main.append(document.querySelector('#home-view').content.cloneNode(true));
        main.querySelector('#page-title').textContent = content.pages.home.title;
        main.querySelector('[data-field="intro"]').textContent = content.pages.home.intro;
        window.showRecent(main.querySelector('.recent'), content.pages.works.entries, { linkForEntry: index => 'works/' + (index + 1) + '/' });
      } else {
        const header = document.createElement('header'); header.className = 'page-intro';
        const intro = document.createElement('p'); intro.textContent = content.pages.works.intro; header.append(intro); main.append(header);
        for (const entry of content.pages.works.entries) {
          const item = document.createElement('details'); item.className = 'folio-item'; item.open = true;
          const summary = document.createElement('summary');
          for (const [key, className] of [['title','work-name'],['body','work-tagline'],['description','work-intro']]) {
            const node = document.createElement('span'); node.className = className; node.textContent = entry[key]; summary.append(node);
          }
          const detail = document.createElement('p'); detail.className = 'work-detail-copy'; detail.textContent = entry.detail;
          item.append(summary, detail); main.append(item);
        }
      }
    })();
    """#

    private func preview(_ document: WebsiteDocument, page: String = "home", editing: Bool = true,
                         automaticDelay: Int? = nil) throws -> WebsitePreview {
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><!-- ZYAI_SITE_CONTENT -->
        <script defer src="recent.js"></script><script defer src="space.js"></script></head>
        <body><nav><a data-page="home" href="./">home</a><a data-page="works" href="works/">works</a></nav><main></main>
        <template id="home-view"><h1 id="page-title"></h1><p data-field="intro"></p><aside class="recent" hidden><div class="card"><h3 class="recent-name"></h3><p class="recent-description"></p><div class="pager"><div class="page-steps"></div></div><a class="recent-detail">详情</a><p class="recent-announcement"></p></div></aside></template>
        </body></html>
        """
        let recent = automaticDelay.map { carousel.replacingOccurrences(of: "60000", with: String($0)) } ?? carousel
        let snapshot = WebsiteSnapshot(location: .folder(URL(fileURLWithPath: "/fixture/home-recent")),
            contentPath: "content.json", resourceRoot: "", revision: "fixture-revision", content: try document.encodedContent(),
            resources: ["index.html": Data(html.utf8), "recent.js": Data(recent.utf8), "space.js": Data(renderer.utf8)])
        return try WebsitePreviewBuilder.build(snapshot: snapshot, document: document, pageID: page, editing: editing, nonce: UUID().uuidString)
    }

    func testHomeAuthorizesOnlyWorksCardTextWithoutGrantingOtherPageOrTechnicalFields() throws {
        let preview = try preview(document())
        for index in 0..<3 {
            for key in ["title", "body", "meta"] {
                let id = "/pages/works/entries/\(index)/\(key)"
                XCTAssertTrue(preview.editableFieldIDs.contains(id), id)
                XCTAssertNoThrow(try preview.validatedEdit(id: id, value: "有效文字", nonce: preview.nonce))
            }
            for key in ["description", "detail", "picture", "icon"] {
                let id = "/pages/works/entries/\(index)/\(key)"
                XCTAssertFalse(preview.editableFieldIDs.contains(id), id)
                XCTAssertThrowsError(try preview.validatedEdit(id: id, value: "不可写", nonce: preview.nonce))
            }
        }
        XCTAssertFalse(preview.editableFieldIDs.contains("/pages/works/intro"))
        XCTAssertFalse(preview.editableFieldIDs.contains("/pages/solutions/entries/0/title"))
        XCTAssertFalse(preview.editableFieldIDs.contains("/pages/works/entries/3/title"))
        XCTAssertTrue(preview.editableFieldIDs.contains("/pages/home/title"))
    }

    func testHomeUsesCarouselIndexForDuplicateTitlesAndBodyOrMetaBinding() async throws {
        let session = try await load(preview(document()))
        defer { session.close() }
        var state = try await cardState(session)
        XCTAssertEqual(state["titleID"] as? String, "/pages/works/entries/0/title")
        XCTAssertEqual(state["descriptionID"] as? String, "/pages/works/entries/0/body")
        XCTAssertEqual(state["editable"] as? Bool, true)
        try await select(1, session)
        state = try await cardState(session)
        XCTAssertEqual(state["title"] as? String, "重复标题")
        XCTAssertEqual(state["description"] as? String, "作品乙摘要")
        XCTAssertEqual(state["titleID"] as? String, "/pages/works/entries/1/title")
        XCTAssertEqual(state["descriptionID"] as? String, "/pages/works/entries/1/body")
        try await select(2, session)
        state = try await cardState(session)
        XCTAssertEqual(state["description"] as? String, "作品丙回退副标题")
        XCTAssertEqual(state["descriptionID"] as? String, "/pages/works/entries/2/meta")
    }

    func testCarouselReusesNodesWithoutRollingBackEditedValuesAndCollectsOnlyLatestPerField() async throws {
        let session = try await load(preview(document()))
        defer { session.close() }
        try await edit(".recent-name", value: "甲的新标题", in: session)
        try await edit(".recent-description", value: "甲的新摘要\n保留末行  ", in: session)
        try await select(1, session)
        let secondState = try await cardState(session)
        XCTAssertEqual(secondState["title"] as? String, "重复标题", "An identically titled item must keep its own values")
        try await edit(".recent-description", value: "乙的新摘要", in: session)
        try await select(0, session)
        var state = try await cardState(session)
        XCTAssertEqual(state["title"] as? String, "甲的新标题")
        XCTAssertEqual(state["description"] as? String, "甲的新摘要\n保留末行  ")
        try await edit(".recent-name", value: "甲最终标题", in: session)
        try await select(1, session)
        try await select(0, session)
        state = try await cardState(session)
        XCTAssertEqual(state["title"] as? String, "甲最终标题")
        let edits = try await collect(session)
        XCTAssertEqual(Set(edits.map(\.id)).count, edits.count)
        XCTAssertEqual(edits.first { $0.id == "/pages/works/entries/0/title" }?.value, "甲最终标题")
        XCTAssertEqual(edits.first { $0.id == "/pages/works/entries/0/body" }?.value, "甲的新摘要\n保留末行  ")
        XCTAssertEqual(edits.first { $0.id == "/pages/works/entries/1/body" }?.value, "乙的新摘要", "An edited item that is no longer displayed must still be flushed")
        XCTAssertFalse(edits.contains { $0.id.hasSuffix("/description") || $0.id.hasSuffix("/detail") })
    }

    func testEmptyBodyEditsMetaAndClearingBodyFallsBackWithoutLosingTheEmptyEdit() async throws {
        var document = try document()
        let session = try await load(preview(document))
        defer { session.close() }
        try await select(2, session)
        try await edit(".recent-description", value: "丙修改后的副标题", in: session)
        try await select(0, session)
        try await edit(".recent-description", value: "", in: session)
        try await select(1, session)
        try await select(0, session)
        let state = try await cardState(session)
        XCTAssertEqual(state["description"] as? String, "作品甲副标题")
        XCTAssertEqual(state["descriptionID"] as? String, "/pages/works/entries/0/meta")
        let edits = try await collect(session)
        XCTAssertEqual(edits.first { $0.id == "/pages/works/entries/0/body" }?.value, "")
        for edit in edits { try document.setValue(edit.value, for: edit.id) }
        XCTAssertEqual(document.value(for: "/pages/works/entries/0/body"), "")
        XCTAssertEqual(document.value(for: "/pages/works/entries/2/body"), "")
        XCTAssertEqual(document.value(for: "/pages/works/entries/2/meta"), "丙修改后的副标题")
        XCTAssertEqual(document.value(for: "/pages/works/entries/2/description"), "作品丙描述")
    }

    func testHomeAndWorksUseTheSameFieldIDsAcrossPageRebuilds() async throws {
        var document = try document()
        let home = try await load(preview(document))
        defer { home.close() }
        try await edit(".recent-name", value: "首页改过的甲", in: home)
        for edit in try await collect(home) { try document.setValue(edit.value, for: edit.id) }
        let works = try await load(preview(document, page: "works"))
        defer { works.close() }
        let rendered = try await works.evaluate("return document.querySelector('.folio-item .work-name').textContent;")
        XCTAssertEqual(rendered as? String, "首页改过的甲")
        try await edit(".folio-item .work-tagline", value: "从作品页更新的摘要", in: works)
        for edit in try await collect(works) { try document.setValue(edit.value, for: edit.id) }
        let reopened = try await load(preview(document))
        defer { reopened.close() }
        let state = try await cardState(reopened)
        XCTAssertEqual(state["title"] as? String, "首页改过的甲")
        XCTAssertEqual(state["description"] as? String, "从作品页更新的摘要")
        XCTAssertEqual(state["descriptionID"] as? String, "/pages/works/entries/0/body")
    }

    func testEditingPausesAutomaticCarouselWhileManualStepsRemainUsable() async throws {
        let session = try await load(preview(document(), automaticDelay: 35))
        defer { session.close() }
        try await Task.sleep(for: .milliseconds(160))
        let first = try await cardState(session)
        XCTAssertEqual(first["position"] as? String, "0")
        try await select(1, session)
        try await Task.sleep(for: .milliseconds(160))
        let second = try await cardState(session)
        XCTAssertEqual(second["position"] as? String, "1")
    }

    func testPreviewModeLeavesCardsReadOnlyAndRejectsNativeEdits() async throws {
        let preview = try preview(document(), editing: false)
        let session = try await load(preview)
        defer { session.close() }
        try await select(1, session)
        let state = try await cardState(session)
        XCTAssertEqual(state["editable"] as? Bool, false)
        XCTAssertEqual(state["titleID"] as? String, "")
        XCTAssertEqual(state["descriptionID"] as? String, "")
        let edits = try await collect(session)
        XCTAssertTrue(edits.isEmpty)
        _ = try await session.evaluate("const node=document.querySelector('.recent-name');node.textContent='仅DOM变更';node.dispatchEvent(new Event('input',{bubbles:true}));return true;")
        XCTAssertTrue(session.harness.edits.isEmpty)
        XCTAssertThrowsError(try preview.validatedEdit(id: "/pages/works/entries/1/title", value: "不可写", nonce: preview.nonce))
    }

    @MainActor private struct Session {
        let view: WKWebView
        let configuration: WKWebViewConfiguration
        let harness: HomeRecentWebKitHarness
        let preview: WebsitePreview
        func evaluate(_ code: String, arguments: [String: Any] = [:]) async throws -> Any? {
            try await view.callAsyncJavaScript(code, arguments: arguments, in: nil, contentWorld: .defaultClient)
        }
        func close() {
            view.stopLoading(); view.navigationDelegate = nil
            configuration.userContentController.removeScriptMessageHandler(forName: "agentShelfEditor", contentWorld: .defaultClient)
        }
    }

    private func load(_ preview: WebsitePreview) async throws -> Session {
        let loaded = expectation(description: "Recent card fixture loaded")
        let harness = HomeRecentWebKitHarness(resources: preview.resources, loaded: loaded)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(harness, forURLScheme: WebsitePreviewBuilder.scheme)
        configuration.userContentController.add(harness, contentWorld: .defaultClient, name: "agentShelfEditor")
        configuration.userContentController.addUserScript(WKUserScript(source: preview.bridgeScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 640), configuration: configuration)
        view.navigationDelegate = harness
        view.load(URLRequest(url: WebsitePreviewBuilder.baseURL.appendingPathComponent("index.html")))
        await fulfillment(of: [loaded], timeout: 8)
        XCTAssertNil(harness.error)
        let session = Session(view: view, configuration: configuration, harness: harness, preview: preview)
        _ = try await session.evaluate("await new Promise(resolve=>setTimeout(resolve,0));return window.__agentShelfEditor.collect();")
        return session
    }

    private func select(_ index: Int, _ session: Session) async throws {
        _ = try await session.evaluate("const button=document.querySelector('.recent .page-step[data-position=\"'+index+'\"]');button.focus();button.click();await new Promise(resolve=>setTimeout(resolve,0));return true;", arguments: ["index": index])
    }

    private func cardState(_ session: Session) async throws -> [String: Any] {
        let value = try await session.evaluate("""
        window.__agentShelfEditor.collect();
        const name=document.querySelector('main .recent-name'),description=document.querySelector('main .recent-description');
        return {title:name.textContent,description:description.textContent,titleID:name.dataset.agentshelfField||'',
          descriptionID:description.dataset.agentshelfField||'',editable:name.isContentEditable&&description.isContentEditable,
          position:document.querySelector('.page-step[aria-current="true"]')?.dataset.position||'0'};
        """)
        return try XCTUnwrap(value as? [String: Any])
    }

    private func edit(_ selector: String, value: String, in session: Session) async throws {
        let editable = try await session.evaluate("const node=document.querySelector(selector);if(!node.isContentEditable)return false;node.focus();node.textContent=value;node.dispatchEvent(new Event('input',{bubbles:true}));return true;", arguments: ["selector": selector, "value": value])
        XCTAssertEqual(editable as? Bool, true, selector + " must be an actual editable field")
    }

    private func collect(_ session: Session) async throws -> [WebsiteInlineEdit] {
        let result = try await session.evaluate("return window.__agentShelfEditor.collect();")
        let values = try XCTUnwrap(result as? [[String: Any]])
        return try values.map { value in
            let id = try XCTUnwrap(value["id"] as? String), text = try XCTUnwrap(value["value"] as? String), nonce = try XCTUnwrap(value["nonce"] as? String)
            return try session.preview.validatedEdit(id: id, value: text, nonce: nonce)
        }
    }
}

@MainActor
private final class HomeRecentWebKitHarness: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler {
    let resources: [String: Data]
    let loaded: XCTestExpectation
    var edits: [[String: Any]] = []
    var error: Error?
    private var finished = false
    init(resources: [String: Data], loaded: XCTestExpectation) { self.resources = resources; self.loaded = loaded }
    func webView(_ view: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let path = WebsitePreviewBuilder.resourcePath(for: url), let data = resources[path] else {
            task.didFailWithError(WebsiteSourceError.missingResource); return
        }
        let type = path.hasSuffix(".js") ? "text/javascript" : "text/html"
        task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: data.count, textEncodingName: "utf-8"))
        task.didReceive(data); task.didFinish()
    }
    func webView(_ view: WKWebView, stop task: any WKURLSchemeTask) {}
    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { self.error = error; finish() }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let value = message.body as? [String: Any], value["id"] is String { edits.append(value) }
    }
    private func finish() { guard !finished else { return }; finished = true; loaded.fulfill() }
}
