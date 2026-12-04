import WebKit
import CoreGraphics
import CryptoKit
import ImageIO
import XCTest
@testable import AgentShelfWebsite

/// Independent, authored fixtures: no schema1 content markers or site-specific selectors.
@MainActor
final class UniversalWebsiteRuntimeTests: XCTestCase {
    private let staticHTML = #"""
    <!doctype html><html><head><meta charset="utf-8"><title>Plain fixture</title>
    <style>body{font:16px sans-serif;padding:20px}.hidden{display:none}</style></head><body>
    <h1 id="heading">独立静态网页</h1><p id="mixed"> 前文 <a href="https://example.com/">中文链接</a> 后文  </p>
    <p class="duplicate">重复文字</p><p class="duplicate">重复文字</p>
    <p class="hidden">隐藏内容</p><input value="表单原值"><textarea>表单正文</textarea>
    <details id="menu"><summary>展开菜单</summary><a href="#destination">下拉链接</a></details>
    <script>window.fixtureValue='脚本内部文字';</script></body></html>
    """#
    private let dynamicHTML = #"""
    <!doctype html><html><head><meta charset="utf-8"><style>body{font:16px sans-serif;padding:20px}</style></head><body>
    <button id="switch" type="button">切换作品</button><button id="dropdown" type="button" aria-expanded="false">菜单</button>
    <div id="menu" hidden></div><main id="root"></main><script>
    (()=>{let position=0;const entries=[['甲标题','甲正文'],['乙标题','乙正文']];
      window.paintFixture=(index,replace=false)=>{position=index;const root=document.querySelector('#root');
        if(replace||!root.firstChild)root.innerHTML='<article id="card"><h2></h2><p></p></article><aside><h2>甲标题</h2></aside>';
        root.querySelector('article h2').firstChild ? root.querySelector('article h2').firstChild.nodeValue=entries[index][0] : root.querySelector('article h2').append(document.createTextNode(entries[index][0]));
        root.querySelector('article p').textContent=entries[index][1];};
      document.querySelector('#switch').onclick=()=>window.paintFixture(1-position);
      document.querySelector('#dropdown').onclick=()=>{const button=document.querySelector('#dropdown'),menu=document.querySelector('#menu');menu.hidden=!menu.hidden;button.setAttribute('aria-expanded',String(!menu.hidden));if(!menu.hidden)menu.innerHTML='<a href="#dynamic">动态菜单链接</a>';};
      window.paintFixture(0,true);setTimeout(()=>{const p=document.createElement('p');p.id='delayed';p.textContent='延迟生成的中文';document.body.append(p);},20);
    })();</script></body></html>
    """#

    private func manifest(patches: [[String: Any]] = [], pages: [[String: Any]]? = nil) -> [String: Any] {
        ["formatVersion": 1, "runtimeVersion": 1, "pages": pages ?? [["path": "/", "entryPath": "index.html"]],
         "patches": patches, "insertions": [], "assets": []]
    }
    private func patch(_ selector: String, tag: String, exact: String, value: String,
                       index: Int = 0, id: String = UUID().uuidString, page: String = "/") -> [String: Any] {
        ["id": id, "pagePath": page, "anchor": ["selector": selector, "tag": tag, "textNodeIndex": index, "exact": exact], "text": value]
    }

    func testDiscoveryFindsVisibleLeafTextWithoutMarkersAndCountsWhitespaceTextNodes() async throws {
        let session = try await load(html: staticHTML, manifest: manifest())
        defer { session.close() }
        let values = try await session.client("return window.__agentShelfUniversalEditor.discover();") as? [[String: Any]] ?? []
        let texts = values.compactMap { $0["value"] as? String }
        XCTAssertTrue(texts.contains("独立静态网页"))
        XCTAssertTrue(texts.contains("中文链接"))
        XCTAssertTrue(texts.contains(" 后文  "))
        XCTAssertFalse(texts.contains("隐藏内容"))
        XCTAssertFalse(texts.contains("表单正文"))
        XCTAssertFalse(texts.contains("下拉链接"), "Closed disclosure content is not visible")
        XCTAssertFalse(texts.contains { $0.contains("fixtureValue") })
        let tail = try XCTUnwrap(values.first { $0["value"] as? String == " 后文  " }?["anchor"] as? [String: Any])
        XCTAssertEqual(tail["textNodeIndex"] as? Int, 1)
        XCTAssertEqual(tail["exact"] as? String, " 后文  ")
        XCTAssertEqual(tail["tag"] as? String, "p")
    }

    func testRuntimeChangesOnlyAuthorizedTextNodeAndRejectsAmbiguousOrChangedAnchors() async throws {
        var exact = patch("#mixed", tag: "p", exact: " 后文  ", value: " 新的后文\n保留空格  ", index: 1)
        exact["anchor"] = ["selector": "#mixed", "tag": "p", "textNodeIndex": 1, "exact": " 后文  ", "prefix": "中文链接"]
        let doc = manifest(patches: [exact, patch(".duplicate", tag: "p", exact: "重复文字", value: "错误替换"), patch("#heading", tag: "h1", exact: "过期原文", value: "错误标题")])
        let session = try await load(html: staticHTML, manifest: doc)
        defer { session.close() }
        let state = try await session.client("return {text:document.querySelector('#mixed').lastChild.nodeValue,link:document.querySelector('#mixed a').outerHTML,heading:document.querySelector('#heading').textContent,duplicates:Array.from(document.querySelectorAll('.duplicate'),n=>n.textContent),status:window.__agentShelfUniversalEditor.status()};") as? [String: Any]
        XCTAssertEqual(state?["text"] as? String, " 新的后文\n保留空格  ")
        XCTAssertEqual(state?["link"] as? String, #"<a href="https://example.com/">中文链接</a>"#)
        XCTAssertEqual(state?["heading"] as? String, "独立静态网页")
        XCTAssertEqual(state?["duplicates"] as? [String], ["重复文字", "重复文字"])
        XCTAssertEqual(Set((state?["status"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }), ["ambiguous", "changed"])
    }

    func testDynamicRerenderReappliesOnlyMatchingItemAndPreservesDropdownInteraction() async throws {
        let doc = manifest(patches: [patch("#card > h2", tag: "h2", exact: "甲标题", value: "甲的修改")])
        let session = try await load(html: dynamicHTML, manifest: doc)
        defer { session.close() }
        try await eventually { try await session.page("return document.querySelector('#card h2').textContent;") as? String == "甲的修改" }
        _ = try await session.page("document.querySelector('#switch').click();return true;")
        try await eventually { try await session.page("return document.querySelector('#card h2').textContent;") as? String == "乙标题" }
        assertEqual(try await session.page("return document.querySelector('aside h2').textContent;") as? String, "甲标题")
        _ = try await session.page("window.paintFixture(0,true);document.querySelector('#dropdown').click();return true;")
        try await eventually { try await session.page("return document.querySelector('#card h2').textContent;") as? String == "甲的修改" }
        let discovered = try await session.client("return window.__agentShelfUniversalEditor.discover().map(item=>item.value);") as? [String] ?? []
        XCTAssertTrue(discovered.contains("动态菜单链接"))
        try await eventually { try await session.client("return window.__agentShelfUniversalEditor.discover().some(item=>item.value==='延迟生成的中文');") as? Bool == true }
        assertEqual(try await session.page("return document.querySelector('#dropdown').getAttribute('aria-expanded');") as? String, "true")
    }

    func testEditingReusedDynamicTextKeepsSeparateSourceIdentitiesAndSurvivesColdRuntime() async throws {
        let session = try await load(html: dynamicHTML, manifest: manifest())
        defer { session.close() }
        try await type("甲的第一版修改", selector: "#card > h2", in: session)
        _ = try await session.page("document.querySelector('#switch').click();return true;")
        try await eventually { try await session.page("return document.querySelector('#card h2').textContent;") as? String == "乙标题" }
        try await type("乙的独立修改", selector: "#card > h2", in: session)
        _ = try await session.page("window.paintFixture(0);return true;")
        try await eventually { try await session.page("return document.querySelector('#card h2').textContent;") as? String == "甲的第一版修改" }
        let anchor = try await session.client("return window.__agentShelfUniversalEditor.discover().find(item=>item.anchor.selector==='#card > h2').anchor;") as? [String: Any]
        XCTAssertEqual(anchor?["exact"] as? String, "甲标题", "Re-selecting an applied edit must retain its original source identity")
        try await type("甲的最终修改", selector: "#card > h2", in: session)
        let edits = try await collect(session), content = try XCTUnwrap(edits.first?["value"] as? String)
        let document = try UniversalWebsiteDocument(content: content)
        XCTAssertEqual(document.manifest.patches.count, 2)
        XCTAssertEqual(document.manifest.patches.first { $0.anchor.exact == "甲标题" }?.text, "甲的最终修改")
        XCTAssertEqual(document.manifest.patches.first { $0.anchor.exact == "乙标题" }?.text, "乙的独立修改")
        assertEqual(try await session.page("return document.querySelector('aside h2').textContent;") as? String, "甲标题")
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        let html = dynamicHTML.replacingOccurrences(of: "</head>", with: "<script defer src=\"agentshelf-runtime.js\"></script></head>")
        let reopened = try await load(html: html, manifest: doc, production: true,
            extra: ["agentshelf.design.json": Data(content.utf8), "agentshelf-runtime.js": Data(try source("UniversalWebsiteRuntime.js").utf8)])
        defer { reopened.close() }
        try await eventually { try await reopened.page("return document.querySelector('#card h2').textContent;") as? String == "甲的最终修改" }
        _ = try await reopened.page("document.querySelector('#switch').click();return true;")
        try await eventually { try await reopened.page("return document.querySelector('#card h2').textContent;") as? String == "乙的独立修改" }
        _ = try await reopened.page("document.querySelector('#switch').click();return true;")
        try await eventually { try await reopened.page("return document.querySelector('#card h2').textContent;") as? String == "甲的最终修改" }
    }

    func testFloatingTextareaPreservesChineseNewlinesAndPostsValidatedManifestShape() async throws {
        let session = try await load(html: staticHTML, manifest: manifest())
        defer { session.close() }
        let value = "修改后的中文\n<script>不是脚本</script>\n\n"
        try await type(value, selector: "#heading", in: session)
        let edits = try await collect(session)
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(edits[0]["id"] as? String, "/__universal/document")
        XCTAssertEqual(edits[0]["nonce"] as? String, session.nonce)
        let content = try XCTUnwrap(edits[0]["value"] as? String)
        let document = try UniversalWebsiteDocument(content: content)
        XCTAssertEqual(document.manifest.patches.count, 1)
        XCTAssertEqual(document.manifest.patches.first?.text, value)
        XCTAssertEqual(document.manifest.patches.first?.anchor.exact, "独立静态网页")
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, value)
        assertEqual(try await session.page("return document.querySelector('#heading').children.length;") as? Int, 0)
        XCTAssertEqual(session.harness.messages.last?["nonce"] as? String, session.nonce)
        assertEqual(try await session.page("return typeof window.__agentShelfUniversalEditor;") as? String, "undefined", "Editor globals and handler must stay in the isolated world")
    }

    func testEditorUndoRedoAndRepeatedEditsCollectOnlyLatestValue() async throws {
        let session = try await load(html: staticHTML, manifest: manifest())
        defer { session.close() }
        try await type("第一次修改", selector: "#heading", in: session)
        try await type("最后的修改", selector: "#heading", in: session)
        var result = try await collectedManifest(session)
        XCTAssertEqual((result["patches"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((result["patches"] as? [[String: Any]])?.first?["text"] as? String, "最后的修改")
        _ = try await session.client("return window.__agentShelfUniversalEditor.undo();")
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "第一次修改")
        _ = try await session.client("return window.__agentShelfUniversalEditor.redo();")
        result = try await collectedManifest(session)
        XCTAssertEqual((result["patches"] as? [[String: Any]])?.first?["text"] as? String, "最后的修改")
    }

    func testFullCollectIncludesInitialAndUndoneBaselineWithoutResettingHistoryOrSelection() async throws {
        let session = try await load(html: staticHTML, manifest: manifest())
        defer { session.close() }
        let initialDefault = try await collect(session)
        XCTAssertTrue(initialDefault.isEmpty)
        let initialFull = try await session.client("return window.__agentShelfUniversalEditor.collect(true);") as? [[String: Any]]
        XCTAssertEqual(initialFull?.count, 1)
        XCTAssertEqual(initialFull?.first?["id"] as? String, "/__universal/document")
        XCTAssertEqual(initialFull?.first?["nonce"] as? String, session.nonce)
        let initialDocument = try UniversalWebsiteDocument(content: try XCTUnwrap(initialFull?.first?["value"] as? String))
        XCTAssertTrue(initialDocument.manifest.patches.isEmpty)
        try await type("已提交后又撤销的标题", selector: "#heading", in: session)
        _ = try await session.client("return window.__agentShelfUniversalEditor.undo();")
        let undoneDefault = try await collect(session)
        XCTAssertTrue(undoneDefault.isEmpty)
        let undoneFull = try await session.client("return window.__agentShelfEditor.collect(true);") as? [[String: Any]]
        let undoneDocument = try UniversalWebsiteDocument(content: try XCTUnwrap(undoneFull?.first?["value"] as? String))
        XCTAssertEqual(undoneFull?.first?["nonce"] as? String, session.nonce)
        XCTAssertEqual(undoneDocument.manifest, initialDocument.manifest)
        _ = try await session.client("return window.__agentShelfUniversalEditor.redo();")
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "已提交后又撤销的标题")
    }

    func testReadOnlyPreviewAppliesExistingPatchButHasNoEditingUIOrMessages() async throws {
        let session = try await load(html: staticHTML, manifest: manifest(patches: [patch("#heading", tag: "h1", exact: "独立静态网页", value: "已发布标题")]), editing: false)
        defer { session.close() }
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "已发布标题")
        assertEqual(try await session.client("return document.querySelectorAll('[data-agentshelf-editor-ui]').length;") as? Int, 0)
        let edits = try await collect(session)
        XCTAssertTrue(edits.isEmpty)
        XCTAssertTrue(session.harness.messages.isEmpty)
    }

    func testUnrelatedDOMChangesDoNotRewriteAlreadyAppliedTextOrLoopObserver() async throws {
        let session = try await load(html: staticHTML, manifest: manifest(patches: [patch("#heading", tag: "h1", exact: "独立静态网页", value: "修改后的标题")]))
        defer { session.close() }
        _ = try await session.page("window.headingWrites=0;new MutationObserver(records=>{window.headingWrites+=records.filter(item=>item.type==='characterData').length;}).observe(document.querySelector('#heading'),{subtree:true,characterData:true});document.querySelector('#menu').open=true;const p=document.createElement('p');p.textContent='无关节点';document.body.append(p);return true;")
        _ = try await session.client("await new Promise(resolve=>setTimeout(resolve,100));return true;")
        assertEqual(try await session.page("return window.headingWrites;") as? Int, 0)
    }

    func testPortableRuntimeColdLoadFetchesManifestRelativeToScriptOnNestedSite() async throws {
        let doc = manifest(patches: [patch("#heading", tag: "h1", exact: "冷启动原文", value: "发布后仍生效")])
        let html = #"<!doctype html><html><head><meta charset="utf-8"><script defer src="agentshelf.runtime.js"></script></head><body><h1 id="heading">冷启动原文</h1></body></html>"#
        let session = try await load(html: html, manifest: doc, production: true, entry: "project/index.html", extra: ["project/agentshelf.design.json": try JSONSerialization.data(withJSONObject: doc), "project/agentshelf.runtime.js": Data(try source("UniversalWebsiteRuntime.js").utf8)])
        defer { session.close() }
        try await eventually { try await session.page("return document.querySelector('#heading').textContent;") as? String == "发布后仍生效" }
        XCTAssertTrue(session.harness.requested.contains("project/agentshelf.design.json"))
        XCTAssertFalse(session.harness.requested.contains("agentshelf.design.json"))
    }

    func testBrowserReadyModuleFixtureRunsWithoutBuildAndNewRouteTextIsDiscoverable() async throws {
        let html = #"<!doctype html><html><head><meta charset="utf-8"><script type="module" src="main.js"></script></head><body><main id="app"></main><button id="route">打开下一页</button></body></html>"#
        let main = #"import {paint} from './view.js'; paint('模块首页');document.querySelector('#route').onclick=()=>{location.hash='/next';paint('模块第二页');};"#
        let view = #"export function paint(value){document.querySelector('#app').innerHTML='<h1></h1><details><summary>独立菜单</summary><p>菜单内容</p></details>';document.querySelector('h1').textContent=value;}"#
        let session = try await load(html: html, manifest: manifest(), extra: ["main.js": Data(main.utf8), "view.js": Data(view.utf8)])
        defer { session.close() }
        try await eventually { try await session.client("return window.__agentShelfUniversalEditor.discover().some(item=>item.value==='模块首页');") as? Bool == true }
        XCTAssertTrue(session.harness.requested.contains("view.js"), "The imported module must actually execute")
        assertEqual(try await session.page("return window.fixtureErrors.length;") as? Int, 0)
        _ = try await session.page("document.querySelector('#route').click();return true;")
        try await eventually { try await session.client("return window.__agentShelfUniversalEditor.discover().some(item=>item.value==='模块第二页');") as? Bool == true }
    }

    func testTypographyIsCapabilityGatedAndUsesTextIndependentElementAnchor() async throws {
        let disabled = try await load(html: staticHTML, manifest: manifest())
        defer { disabled.close() }
        let refused = try await disabled.client("const editor=window.__agentShelfUniversalEditor;editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);return editor.setTypography({fontSize:28});")
        XCTAssertEqual(refused as? Bool, false)
        let disabledEdits = try await collect(disabled)
        XCTAssertTrue(disabledEdits.isEmpty)

        let session = try await load(html: staticHTML, manifest: manifest(), typography: true)
        defer { session.close() }
        let accepted = try await session.client("const editor=window.__agentShelfUniversalEditor;editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);return editor.setTypography({font:'serif',fontSize:28,color:'#123456',alignment:'center',weight:700});")
        XCTAssertEqual(accepted as? Bool, true)
        let enabledEdits = try await collect(session)
        let document = try UniversalWebsiteDocument(content: try XCTUnwrap(enabledEdits.first?["value"] as? String))
        let changed = try XCTUnwrap(document.manifest.patches.first)
        XCTAssertNil(changed.anchor.textNodeIndex)
        XCTAssertNil(changed.anchor.exact)
        XCTAssertNil(changed.text)
        XCTAssertEqual(changed.style?.fontSize, 28)
        XCTAssertEqual(changed.style?.font, .serif)
        XCTAssertEqual(changed.style?.color, "#123456")
        assertEqual(try await session.page("return document.querySelector('#heading').style.textAlign;") as? String, "center")
        _ = try await session.page("document.querySelector('#heading').firstChild.nodeValue='站点后来更新了文字';return true;")
        try await eventually { try await session.page("return document.querySelector('#heading').style.fontSize;") as? String == "28px" }
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "站点后来更新了文字")
    }

    func testTypographyOverridesImportantRulesAndInlineStylesThenRestoresValuesAndPriorities() async throws {
        for inlineImportant in [false, true] {
            let session = try await load(html: importantTypographyHTML(inline: inlineImportant), manifest: manifest(), typography: true)
            defer { session.close() }
            let original = try await typographyState(session)
            XCTAssertEqual(original["computed:color"], "rgb(17, 34, 51)")
            XCTAssertEqual(original["computed:font-size"], inlineImportant ? "18px" : "15px")
            _ = try await session.client("const editor=window.__agentShelfUniversalEditor;editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);return editor.setTypography({font:'monospace',fontSize:32,color:'#2468ac',alignment:'right',weight:800});")
            let changed = try await typographyState(session)
            XCTAssertEqual(changed["computed:font-size"], "32px")
            XCTAssertEqual(changed["computed:color"], "rgb(36, 104, 172)")
            XCTAssertEqual(changed["computed:text-align"], "right")
            XCTAssertEqual(changed["computed:font-weight"], "800")
            XCTAssertTrue(changed["computed:font-family"]?.contains("Menlo") == true)
            for property in ["font-family", "font-size", "color", "text-align", "font-weight"] {
                XCTAssertEqual(changed["priority:" + property], "important")
            }
            _ = try await session.client("return window.__agentShelfUniversalEditor.undo();")
            let undone = try await typographyState(session)
            XCTAssertEqual(undone, original)
            _ = try await session.client("return window.__agentShelfUniversalEditor.redo();")
            let redone = try await typographyState(session)
            XCTAssertEqual(redone, changed)
            _ = try await session.client("return window.__agentShelfUniversalEditor.setTypography({font:null,fontSize:null,color:null,alignment:null,weight:null});")
            let cleared = try await typographyState(session)
            XCTAssertEqual(cleared, original)
            let edits = try await collect(session)
            XCTAssertTrue(edits.isEmpty, "Clearing typography must restore the baseline manifest")
            _ = try await session.client("const editor=window.__agentShelfUniversalEditor;editor.setTypography({fontSize:40,color:'#abcdef'});editor.destroy();return true;")
            let destroyed = try await typographyState(session)
            XCTAssertEqual(destroyed, original, "Destroy must restore original inline priorities as well as values")
        }
    }

    func testPriorityOnlyAuthorMutationIsReappliedAndItsLatestPrioritySurvivesClear() async throws {
        let control = try await load(html: importantTypographyHTML(inline: false), manifest: manifest(), production: true)
        defer { control.close() }
        let sourceRule = try await control.page("const node=document.querySelector('#heading'),rule=Array.from(document.styleSheets).flatMap(sheet=>Array.from(sheet.cssRules)).find(rule=>rule.selectorText==='#heading');const before=getComputedStyle(node).color;node.style.setProperty('color','#2468ac','');return {priority:rule.style.getPropertyPriority('color'),value:rule.style.getPropertyValue('color'),before,after:getComputedStyle(node).color};") as? [String: String]
        XCTAssertEqual(sourceRule?["priority"], "important")
        XCTAssertEqual(sourceRule?["value"], "rgb(17, 34, 51)")
        XCTAssertEqual(sourceRule?["before"], "rgb(17, 34, 51)")
        XCTAssertEqual(sourceRule?["after"], "rgb(17, 34, 51)", "The external important rule must defeat a normal inline declaration without any editor runtime")
        let session = try await load(html: importantTypographyHTML(inline: true), manifest: manifest(), typography: true)
        defer { session.close() }
        _ = try await session.client("const editor=window.__agentShelfUniversalEditor;editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);return editor.setTypography({color:'#2468ac'});")
        _ = try await session.page("const node=document.querySelector('#heading');node.style.setProperty('color',node.style.getPropertyValue('color'),'');return true;")
        try await eventually { try await session.page("return document.querySelector('#heading').style.getPropertyPriority('color');") as? String == "important" }
        _ = try await session.client("return window.__agentShelfUniversalEditor.setTypography({color:null});")
        let cleared = try await typographyState(session)
        XCTAssertEqual(cleared["inline:color"], "rgb(36, 104, 172)")
        XCTAssertEqual(cleared["priority:color"], "", "Clearing must preserve the site's later inline priority change")
        XCTAssertEqual(cleared["computed:color"], "rgb(17, 34, 51)", "The original author important rule becomes effective again")
    }

    func testClearingColorOnlyWithoutOriginalInlineDeclarationRestoresExternalImportantRule() async throws {
        let session = try await load(html: importantTypographyHTML(inline: false), manifest: manifest(), typography: true)
        defer { session.close() }
        let original = try await typographyState(session)
        XCTAssertEqual(original["inline:color"], "")
        XCTAssertEqual(original["computed:color"], "rgb(17, 34, 51)")
        _ = try await session.client("const editor=window.__agentShelfUniversalEditor;editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);return editor.setTypography({color:'#2468ac'});")
        let changed = try await typographyState(session)
        XCTAssertEqual(changed["computed:color"], "rgb(36, 104, 172)")
        _ = try await session.client("return window.__agentShelfUniversalEditor.setTypography({color:null});")
        let cleared = try await typographyState(session)
        XCTAssertEqual(cleared, original)
    }

    func testColdRuntimeTypographyOverridesImportantStylesWithoutEditorDependency() async throws {
        let doc = manifest(patches: [["id": UUID().uuidString, "pagePath": "/", "anchor": ["selector": "#heading", "tag": "h1"],
            "style": ["font": "monospace", "fontSize": 32, "color": "#2468ac", "alignment": "right", "weight": 800]]])
        let html = importantTypographyHTML(inline: true).replacingOccurrences(of: "</head>", with: "<script defer src=\"agentshelf-runtime.js\"></script></head>")
        let session = try await load(html: html, manifest: doc, production: true,
            extra: ["agentshelf.design.json": try JSONSerialization.data(withJSONObject: doc), "agentshelf-runtime.js": Data(try source("UniversalWebsiteRuntime.js").utf8)])
        defer { session.close() }
        try await eventually { try await session.page("return getComputedStyle(document.querySelector('#heading')).fontSize;") as? String == "32px" }
        let state = try await typographyState(session)
        XCTAssertEqual(state["computed:color"], "rgb(36, 104, 172)")
        XCTAssertEqual(state["computed:text-align"], "right")
        XCTAssertEqual(state["computed:font-weight"], "800")
        for property in ["font-family", "font-size", "color", "text-align", "font-weight"] { XCTAssertEqual(state["priority:" + property], "important") }
        assertEqual(try await session.page("return typeof window.__agentShelfUniversalEditor;") as? String, "undefined")
    }

    func testClickingLinkTextSelectsAndEditsWithoutNavigationWhileReadOnlyKeepsLinkBehavior() async throws {
        let html = ##"<!doctype html><html><body><p><a id="link" href="#destination"><span>可选择的链接文字</span></a></p><button id="menu" onclick="this.dataset.open='true'">普通菜单</button></body></html>"##
        let session = try await load(html: html, manifest: manifest(), typography: true)
        defer { session.close() }
        let selected = try await session.client("const node=document.querySelector('#link span'),range=document.createRange();range.selectNodeContents(node);const rect=range.getBoundingClientRect();return node.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,clientX:rect.left+rect.width/2,clientY:rect.top+rect.height/2}));")
        XCTAssertEqual(selected as? Bool, false, "The first editing click must prevent the link's default navigation")
        assertEqual(try await session.page("return location.hash;") as? String, "")
        let inserted = try await session.client("document.execCommand('selectAll');return document.execCommand('insertText',false,'修改链接文案');")
        XCTAssertEqual(inserted as? Bool, true, "The link click must focus the actual floating textarea")
        let values = try await collect(session)
        let document = try UniversalWebsiteDocument(content: try XCTUnwrap(values.first?["value"] as? String))
        XCTAssertEqual(document.manifest.patches.first?.text, "修改链接文案")
        XCTAssertEqual(document.manifest.patches.first?.anchor.exact, "可选择的链接文字")
        assertEqual(try await session.page("document.querySelector('#menu').click();return document.querySelector('#menu').dataset.open;") as? String, "true")
        let preview = try await load(html: html, manifest: manifest(), editing: false, typography: true)
        defer { preview.close() }
        let normalClick = try await preview.client("const node=document.querySelector('#link span'),range=document.createRange();range.selectNodeContents(node);const rect=range.getBoundingClientRect();return node.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,clientX:rect.left+rect.width/2,clientY:rect.top+rect.height/2}));")
        XCTAssertEqual(normalClick as? Bool, true)
        try await eventually { try await preview.page("return location.hash;") as? String == "#destination" }
        XCTAssertFalse(preview.harness.messages.contains { $0["id"] != nil || $0["kind"] as? String == "universalAsset" })
    }

    private func importantTypographyHTML(inline: Bool) -> String {
        let attributes = inline ? #" style="font-family:serif!important;font-size:18px!important;color:#112233!important;text-align:left!important;font-weight:300!important""# : ""
        return """
        <!doctype html><html><head><meta charset="utf-8"><style>
        #heading{font-family:serif!important;font-size:15px!important;color:#112233!important;text-align:left!important;font-weight:300!important}
        </style></head><body><h1 id="heading"\(attributes)>字体优先级夹具</h1></body></html>
        """
    }
    private func typographyState(_ session: Session) async throws -> [String: String] {
        let result = try await session.page("const node=document.querySelector('#heading'),computed=getComputedStyle(node),state={};for(const property of ['font-family','font-size','color','text-align','font-weight']){state['inline:'+property]=node.style.getPropertyValue(property);state['priority:'+property]=node.style.getPropertyPriority(property);state['computed:'+property]=computed.getPropertyValue(property);}return state;")
        return try XCTUnwrap(result as? [String: String])
    }

    func testLegacyFieldKeepsItsOwnPlaintextEditingAndImmutableCollectAlias() async throws {
        let html = #"<!doctype html><html><body><h1 id="legacy" data-agentshelf-field="/pages/home/title" contenteditable="plaintext-only">原字段正文</h1></body></html>"#
        let session = try await load(html: html, manifest: manifest(), typography: true, legacyAlias: true)
        defer { session.close() }
        let accepted = try await session.client("const editor=window.__agentShelfUniversalEditor;const item=editor.discover().find(item=>item.anchor.selector==='#legacy');editor.select(item.anchor);return editor.setTypography({fontSize:24});")
        XCTAssertEqual(accepted as? Bool, true)
        let values = try await collect(session)
        let document = try UniversalWebsiteDocument(content: try XCTUnwrap(values.first?["value"] as? String))
        XCTAssertNil(document.manifest.patches.first?.text)
        XCTAssertNil(document.manifest.patches.first?.anchor.exact)
        assertEqual(try await session.client("return window.__agentShelfEditor.collect()[0].id;") as? String, "/legacy/original")
        let ignored = try await session.client("const node=document.querySelector('#legacy');return node.dispatchEvent(new MouseEvent('dblclick',{bubbles:true,cancelable:true,clientX:10,clientY:10}));")
        XCTAssertEqual(ignored as? Bool, true, "Generic editing must not intercept the legacy plaintext gesture")
    }

    func testProductionRuntimeReadsConfiguredLegacyManifestWithoutReplacingSiteJSON() async throws {
        let doc = manifest(patches: [patch("#heading", tag: "h1", exact: "旧结构正文", value: "补丁生效")])
        let content: [String: Any] = ["schemaVersion": 1, "pages": ["home": ["title": "旧结构正文"]], "_agentshelf": doc]
        let html = #"<!doctype html><html><head><script defer data-agentshelf-runtime src="agentshelf-runtime.js" data-manifest="content.json" data-manifest-key="_agentshelf"></script></head><body><h1 id="heading">旧结构正文</h1></body></html>"#
        let session = try await load(html: html, manifest: doc, production: true, extra: ["content.json": try JSONSerialization.data(withJSONObject: content), "agentshelf-runtime.js": Data(try source("UniversalWebsiteRuntime.js").utf8)])
        defer { session.close() }
        try await eventually { try await session.page("return document.querySelector('#heading').textContent;") as? String == "补丁生效" }
        XCTAssertTrue(session.harness.requested.contains("content.json"))
        XCTAssertFalse(session.harness.requested.contains("agentshelf.design.json"))
    }

    func testRouteIdentityPreservesQueryAndHashInsteadOfApplyingAnotherEntityPatch() async throws {
        let doc = manifest(patches: [patch("#heading", tag: "h1", exact: "独立静态网页", value: "实体A文字", page: "/product?id=A#summary")], pages: [["path": "/product?id=A#summary", "entryPath": "index.html"], ["path": "/product?id=B#summary", "entryPath": "index.html"]])
        let session = try await load(html: staticHTML, manifest: doc, pagePath: "/product?id=B#summary", initialPath: "product?id=B#summary")
        defer { session.close() }
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "独立静态网页")
        let routes = try await session.client("return [window.__agentShelfUniversalRuntime.routePath('/product?id=A#summary'),window.__agentShelfUniversalRuntime.routePath('/product?id=B#summary')];") as? [String]
        XCTAssertEqual(routes, ["/product?id=A#summary", "/product?id=B#summary"])
        let rejected = try await session.client("const value=window.__agentShelfUniversalRuntime.create({document:argumentsManifest,pagePath:'/product?id=A#summary'});return value.status();", arguments: ["argumentsManifest": doc])
        XCTAssertEqual((rejected as? [[String: Any]])?.first?["reason"] as? String, "route-changed")
        let matching = try await load(html: staticHTML, manifest: doc, pagePath: "/product?id=A#summary", initialPath: "product?id=A#summary")
        defer { matching.close() }
        assertEqual(try await matching.page("return document.querySelector('#heading').textContent;") as? String, "实体A文字")
    }

    func testHistoryRouteChangePausesEditingAndRequestsNativeRemountWithoutSavingWrongPage() async throws {
        let session = try await load(html: staticHTML, manifest: manifest())
        defer { session.close() }
        try await type("首页已修改", selector: "#heading", in: session)
        _ = try await session.page("history.pushState({},'', '/other?id=B#summary');document.querySelector('#heading').textContent='新页面正文';return true;")
        let edits = try await collect(session)
        XCTAssertTrue(edits.isEmpty)
        try await eventually { session.harness.messages.contains { $0["kind"] as? String == "universalRoute" } }
        let route = try XCTUnwrap(session.harness.messages.last { $0["kind"] as? String == "universalRoute" })
        XCTAssertEqual(route["path"] as? String, "/other?id=B#summary")
        XCTAssertEqual(route["nonce"] as? String, session.nonce)
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "新页面正文")
        let selected = try await session.client("const editor=window.__agentShelfUniversalEditor;return editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);")
        XCTAssertEqual(selected as? Bool, false)
    }

    func testReadOnlyPushStateNotifiesNativeWithoutAnyDOMMutationOrEditingCapability() async throws {
        let doc = manifest(patches: [patch("#heading", tag: "h1", exact: "独立静态网页", value: "仅首页补丁")])
        let session = try await load(html: staticHTML, manifest: doc, editing: false)
        defer { session.close() }
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "仅首页补丁")
        _ = try await session.page("history.pushState({},'', '/readonly-next?id=B');return true;")
        try await eventually { session.harness.messages.contains { $0["kind"] as? String == "universalRoute" } }
        let route = try XCTUnwrap(session.harness.messages.last { $0["kind"] as? String == "universalRoute" })
        XCTAssertEqual(route["path"] as? String, "/readonly-next?id=B")
        XCTAssertEqual(route["nonce"] as? String, session.nonce)
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "独立静态网页", "Old-page patches must stop applying before Native remounts the new route")
        assertEqual(try await session.client("return document.querySelectorAll('[data-agentshelf-editor-ui]').length;") as? Int, 0)
        let edits = try await collect(session)
        XCTAssertTrue(edits.isEmpty)
        XCTAssertFalse(session.harness.messages.contains { $0["id"] != nil || $0["kind"] as? String == "universalAsset" })
    }

    func testUnresolvedPatchStatusReportsInitialCountAndRecoveryWithoutDuplicateOrRouteCounts() async throws {
        let doc = manifest(patches: [
            patch("#missing", tag: "p", exact: "稍后出现", value: "新内容"),
            patch(".duplicate", tag: "p", exact: "重复文字", value: "唯一后修改"),
            patch("#heading", tag: "h1", exact: "稍后取得标题", value: "新标题")
        ])
        let session = try await load(html: staticHTML, manifest: doc, editing: false)
        defer { session.close() }
        try await eventually { session.harness.messages.contains { $0["kind"] as? String == "universalStatus" && $0["count"] as? Int == 3 } }
        let initial = session.harness.messages.filter { $0["kind"] as? String == "universalStatus" }
        XCTAssertEqual(initial.compactMap { $0["count"] as? Int }, [3])
        XCTAssertEqual(initial.first?["nonce"] as? String, session.nonce)
        _ = try await session.page("const missing=document.createElement('p');missing.id='missing';missing.textContent='稍后出现';document.body.append(missing);document.querySelectorAll('.duplicate')[1].className='other';document.querySelector('#heading').firstChild.nodeValue='稍后取得标题';return true;")
        try await eventually { session.harness.messages.last { $0["kind"] as? String == "universalStatus" }?["count"] as? Int == 0 }
        _ = try await session.client("window.__agentShelfUniversalRuntime.resolve({selector:'#heading',tag:'h1'});document.querySelector('#menu').open=true;await new Promise(resolve=>setTimeout(resolve,80));return true;")
        XCTAssertEqual(session.harness.messages.filter { $0["kind"] as? String == "universalStatus" }.compactMap { $0["count"] as? Int }, [3, 0])
        _ = try await session.page("history.pushState({},'', '/different');return true;")
        _ = try await session.client("return window.__agentShelfUniversalEditor.collect();")
        XCTAssertEqual(session.harness.messages.filter { $0["kind"] as? String == "universalStatus" }.compactMap { $0["count"] as? Int }, [3, 0], "A route-only mismatch must not become an unresolved-edit warning")
    }

    func testUnicodeNestedRouteDecodesOnlyPathAndDoesNotReportFalseRouteChange() async throws {
        let page = "/产品/?q=%2F#%E4%B8%AD"
        let doc = manifest(patches: [patch("#heading", tag: "h1", exact: "独立静态网页", value: "中文路径补丁", page: page)], pages: [["path": page, "entryPath": "产品/index.html"]])
        let session = try await load(html: staticHTML, manifest: doc, entry: "根目录/产品/index.html", pagePath: page,
            initialPath: "根目录/产品/index.html?q=%2F#%E4%B8%AD", assetRootPath: "../")
        defer { session.close() }
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "中文路径补丁")
        let routes = try await session.client("const runtime=window.__agentShelfUniversalRuntime;window.__agentShelfUniversalEditor.collect();return [runtime.routePath('/%E4%BA%A7%E5%93%81/?q=%2F#%E4%B8%AD'),runtime.routePath('/%E4%A?q=%2F#%broken')];") as? [String]
        XCTAssertEqual(routes, [page, "/%E4%A?q=%2F#%broken"])
        XCTAssertFalse(session.harness.messages.contains { $0["kind"] as? String == "universalRoute" })
        XCTAssertFalse(session.harness.messages.contains { $0["kind"] as? String == "universalStatus" }, "Initial zero conflicts must not emit a status notification")
    }

    private let imageHTML = #"""
    <!doctype html><html><head><meta charset="utf-8"><style>img{width:120px;height:80px;object-fit:cover}</style></head><body>
    <a href="#original-link"><picture><source srcset="large.png 2x"><img id="first" src="original.png" srcset="small.png 1x" alt="保留替代文字" width="120" height="80"></picture></a>
    <img id="second" src="original.png" alt="第二张" width="120" height="80"></body></html>
    """#
    private let dynamicImageHTML = #"""
    <!doctype html><html><head><meta charset="utf-8"><style>img{width:120px;height:80px;object-fit:cover}</style></head><body>
    <picture><source srcset="a-large.png 2x"><img id="hero" src="a.png" srcset="a-small.png 1x" width="120" height="80" alt="轮播图"></picture>
    <script>window.selectImageFixture=(index,mode='all')=>{const name=index===0?'a':'b',image=document.querySelector('#hero'),source=document.querySelector('picture>source');
    if(mode!=='sourcesOnly')image.setAttribute('src',name+'.png');if(mode!=='srcOnly'){image.setAttribute('srcset',name+'-small.png 1x');source.setAttribute('srcset',name+'-large.png 2x');}};</script>
    </body></html>
    """#

    func testReusedImageNodeKeepsSeparateSemanticPatchesReselectionUndoAndColdRuntime() async throws {
        let a = try imageFixture(), b = try imageFixture(width: 3), replacementA = try imageFixture(width: 5), replacementB = try imageFixture(width: 6), finalA = try imageFixture(width: 7)
        let resources = imageResources(a: a.data, b: b.data)
        let session = try await load(html: dynamicImageHTML, manifest: manifest(), images: true, extra: resources)
        defer { session.close() }
        let identityA = #"["a.png","a-small.png 1x",["a-large.png 2x"]]"#
        let identityB = #"["b.png","b-small.png 1x",["b-large.png 2x"]]"#
        try await replaceImage(replacementA, selector: "#hero", session: session)
        let appliedAnchor = try await session.client("return window.__agentShelfUniversalEditor.discoverImages()[0].anchor;") as? [String: Any]
        XCTAssertEqual(appliedAnchor?["exact"] as? String, identityA)
        _ = try await session.page("window.selectImageFixture(1);return true;")
        try await replaceImage(replacementB, selector: "#hero", session: session)
        _ = try await session.page("window.selectImageFixture(0);return true;")
        try await eventually { try await session.page("return document.querySelector('#hero').getAttribute('src');") as? String == replacementA.dataURL }
        try await replaceImage(finalA, selector: "#hero", session: session)
        let edits = try await collect(session), content = try XCTUnwrap(edits.first?["value"] as? String)
        let document = try UniversalWebsiteDocument(content: content)
        XCTAssertEqual(document.manifest.patches.count, 2)
        XCTAssertEqual(document.manifest.patches.first { $0.anchor.exact == identityA }?.imageAsset, finalA.descriptor["id"] as? String)
        XCTAssertEqual(document.manifest.patches.first { $0.anchor.exact == identityB }?.imageAsset, replacementB.descriptor["id"] as? String)
        XCTAssertEqual(document.manifest.assets.count, 3)
        _ = try await session.client("return window.__agentShelfUniversalEditor.undo();")
        assertEqual(try await session.page("return document.querySelector('#hero').getAttribute('src');") as? String, replacementA.dataURL)
        _ = try await session.client("return window.__agentShelfUniversalEditor.redo();")
        assertEqual(try await session.page("return document.querySelector('#hero').getAttribute('src');") as? String, finalA.dataURL)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        var coldResources = resources
        for image in [replacementA, replacementB, finalA] { coldResources[try XCTUnwrap(image.descriptor["path"] as? String)] = image.data }
        coldResources["agentshelf.design.json"] = Data(content.utf8); coldResources["agentshelf-runtime.js"] = Data(try source("UniversalWebsiteRuntime.js").utf8)
        let html = dynamicImageHTML.replacingOccurrences(of: "</head>", with: "<script defer src=\"agentshelf-runtime.js\"></script></head>")
        let reopened = try await load(html: html, manifest: doc, production: true, extra: coldResources)
        defer { reopened.close() }
        let finalPath = try XCTUnwrap(finalA.descriptor["path"] as? String), bPath = try XCTUnwrap(replacementB.descriptor["path"] as? String)
        try await eventually { try await reopened.page("return document.querySelector('#hero').getAttribute('src').endsWith(path);", arguments: ["path": finalPath]) as? Bool == true }
        _ = try await reopened.page("window.selectImageFixture(1);return true;")
        try await eventually { try await reopened.page("return document.querySelector('#hero').getAttribute('src').endsWith(path);", arguments: ["path": bPath]) as? Bool == true }
        _ = try await reopened.page("window.selectImageFixture(0);return true;")
        try await eventually { try await reopened.page("return document.querySelector('#hero').getAttribute('src').endsWith(path);", arguments: ["path": finalPath]) as? Bool == true }
        assertEqual(try await reopened.page("return document.querySelector('#hero').alt;") as? String, "轮播图")
    }

    func testPartialResponsiveImageChangesNeverRestoreOldSourcesOrPersistPreviewDataAsIdentity() async throws {
        for mode in ["srcOnly", "sourcesOnly"] {
            let a = try imageFixture(), b = try imageFixture(width: 3), replacementA = try imageFixture(width: 5), replacementB = try imageFixture(width: 6)
            let session = try await load(html: dynamicImageHTML, manifest: manifest(), images: true, extra: imageResources(a: a.data, b: b.data))
            defer { session.close() }
            try await replaceImage(replacementA, selector: "#hero", session: session)
            _ = try await session.page("window.selectImageFixture(1,mode);return true;", arguments: ["mode": mode])
            let anchor = try await session.client("return window.__agentShelfUniversalEditor.discoverImages()[0].anchor;") as? [String: Any]
            let exact = try XCTUnwrap(anchor?["exact"] as? String)
            XCTAssertFalse(exact.contains("data:"), "An owned preview fallback must never become a portable source identity")
            if mode == "srcOnly" {
                XCTAssertEqual(exact, #"["b.png","",[""]]"#)
                assertEqual(try await session.page("return document.querySelector('#hero').getAttribute('srcset');") as? String, "")
                assertEqual(try await session.page("return document.querySelector('source').getAttribute('srcset');") as? String, "")
            } else {
                XCTAssertEqual(exact, #"["a.png","b-small.png 1x",["b-large.png 2x"]]"#)
            }
            try await replaceImage(replacementB, selector: "#hero", session: session)
            let edits = try await collect(session), content = try XCTUnwrap(edits.first?["value"] as? String)
            let document = try UniversalWebsiteDocument(content: content)
            XCTAssertEqual(document.manifest.patches.count, 2)
            XCTAssertEqual(document.manifest.patches.first { $0.anchor.exact == exact }?.imageAsset, replacementB.descriptor["id"] as? String)
        }
    }

    func testImageReceiptRejectsAutomaticSemanticSwitchEvenWhenDOMNodeAndSelectionTokenStaySame() async throws {
        let a = try imageFixture(), b = try imageFixture(width: 3), replacement = try imageFixture(width: 8)
        let session = try await load(html: dynamicImageHTML, manifest: manifest(), images: true, extra: imageResources(a: a.data, b: b.data))
        defer { session.close() }
        let request = try await requestImage(replacement.dataURL, selector: "#hero", session: session)
        _ = try await session.page("window.selectImageFixture(1);return true;")
        let accepted = try await session.client("return window.__agentShelfUniversalEditor.receiveAsset(requestID,descriptor,dataURL);", arguments: ["requestID": request, "descriptor": replacement.descriptor, "dataURL": replacement.dataURL])
        XCTAssertEqual(accepted as? Bool, false)
        let doc = try await collectedManifest(session)
        XCTAssertTrue((doc["patches"] as? [[String: Any]])?.isEmpty == true)
        XCTAssertEqual((doc["assets"] as? [[String: Any]])?.count, 1)
        assertEqual(try await session.page("return document.querySelector('#hero').getAttribute('src');") as? String, "b.png")
        assertEqual(try await session.page("return document.querySelector('source').getAttribute('srcset');") as? String, "b-large.png 2x")
    }

    func testImageSelectionIsCapabilityGatedAndReadOnlyClicksKeepOriginalLink() async throws {
        let image = try imageFixture(), resources = ["original.png": image.data, "small.png": image.data, "large.png": image.data]
        let disabled = try await load(html: imageHTML, manifest: manifest(), extra: resources)
        defer { disabled.close() }
        assertEqual(try await disabled.client("const editor=window.__agentShelfUniversalEditor;return editor.select(editor.discoverImages()[0].anchor);") as? Bool, false)
        let enabled = try await load(html: imageHTML, manifest: manifest(), images: true, extra: resources)
        defer { enabled.close() }
        assertEqual(try await enabled.client("return document.querySelector('#first').dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true}));") as? Bool, false)
        let preview = try await load(html: imageHTML, manifest: manifest(), editing: false, images: true, extra: resources)
        defer { preview.close() }
        assertEqual(try await preview.client("return document.querySelector('#first').dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true}));") as? Bool, true)
        // The original link may legitimately notify Native of a route change;
        // browsing must not emit an asset import or document mutation.
        XCTAssertTrue(preview.harness.messages.allSatisfy { $0["kind"] as? String == "universalRoute" })
    }

    func testImageReceiptPreviewsDataWithoutPersistingItAndUndoKeepsRegisteredAsset() async throws {
        let original = try imageFixture(), replacement = try imageFixture(width: 5, height: 4)
        let session = try await load(html: imageHTML, manifest: manifest(), images: true,
            extra: ["original.png": original.data, "small.png": original.data, "large.png": original.data])
        defer { session.close() }
        let request = try await requestImage(replacement.dataURL, selector: "#first", session: session)
        let message = try XCTUnwrap(session.harness.messages.last { $0["kind"] as? String == "universalAsset" })
        XCTAssertEqual(message["requestID"] as? String, request)
        XCTAssertEqual(message["nonce"] as? String, session.nonce)
        XCTAssertEqual(message["dataURL"] as? String, replacement.dataURL)
        let accepted = try await session.client("return window.__agentShelfUniversalEditor.receiveAsset(requestID,descriptor,dataURL);", arguments: ["requestID": request, "descriptor": replacement.descriptor, "dataURL": replacement.dataURL])
        XCTAssertEqual(accepted as? Bool, true)
        let values = try await collect(session), content = try XCTUnwrap(values.first?["value"] as? String)
        var native = try UniversalWebsiteDocument(manifest: .init(pages: [.init(path: "/", entryPath: "index.html")]))
        let asset = try JSONDecoder().decode(UniversalWebsiteAsset.self, from: JSONSerialization.data(withJSONObject: replacement.descriptor))
        try native.registerAsset(asset)
        try native.replaceManifest(content: content)
        XCTAssertEqual(native.manifest.patches.first?.imageAsset, asset.id)
        XCTAssertFalse(content.contains("base64"))
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, replacement.dataURL)
        assertEqual(try await session.page("return document.querySelector('source').getAttribute('srcset');") as? String, "")
        assertEqual(try await session.page("return document.querySelector('#first').alt;") as? String, "保留替代文字")
        _ = try await session.client("return window.__agentShelfUniversalEditor.undo();")
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, "original.png")
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('srcset');") as? String, "small.png 1x")
        assertEqual(try await session.page("return document.querySelector('source').getAttribute('srcset');") as? String, "large.png 2x")
        let undone = try await collectedManifest(session)
        XCTAssertEqual((undone["assets"] as? [[String: Any]])?.count, 1)
        XCTAssertTrue((undone["patches"] as? [[String: Any]])?.isEmpty == true)
        _ = try await session.client("return window.__agentShelfUniversalEditor.redo();")
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, replacement.dataURL)
        let box = try await session.page("const box=document.querySelector('#first').getBoundingClientRect();return [box.width,box.height];") as? [Double]
        XCTAssertEqual(box, [120, 80])
    }

    func testImageHistoryButtonsAndFocusedReplaceButtonKeyboardPerformVisibleUndoRedo() async throws {
        let original = try imageFixture(), replacement = try imageFixture(width: 5, height: 4)
        let session = try await load(html: imageHTML, manifest: manifest(), images: true,
            extra: ["original.png": original.data, "small.png": original.data, "large.png": original.data], captureEditorControls: true)
        defer { session.close() }
        _ = try await session.client("const editor=window.__agentShelfUniversalEditor;return editor.select(editor.discoverImages().find(item=>item.anchor.selector==='#first').anchor);")
        var state = try await historyControlState(session)
        XCTAssertEqual(state["undoDisabled"] as? Bool, true)
        XCTAssertEqual(state["redoDisabled"] as? Bool, true)
        try await replaceImage(replacement, selector: "#first", session: session)
        state = try await historyControlState(session)
        XCTAssertEqual(state["undoDisabled"] as? Bool, false)
        XCTAssertEqual(state["redoDisabled"] as? Bool, true)
        _ = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui'));root.querySelector('[data-history=undo]').click();return true;")
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, "original.png")
        state = try await historyControlState(session)
        XCTAssertEqual(state["undoDisabled"] as? Bool, true)
        XCTAssertEqual(state["redoDisabled"] as? Bool, false)
        XCTAssertEqual(state["message"] as? String, "已撤销上一步修改")
        _ = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui'));root.querySelector('[data-history=redo]').click();return true;")
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, replacement.dataURL)
        let keyboardUndo = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui')),button=root.querySelector('input[type=file]').previousElementSibling;button.focus();return {focused:root.activeElement===button,closed:root.host.shadowRoot===null,unhandled:button.dispatchEvent(new KeyboardEvent('keydown',{key:'z',metaKey:true,bubbles:true,composed:true,cancelable:true}))};") as? [String: Any]
        XCTAssertEqual(keyboardUndo?["focused"] as? Bool, true)
        XCTAssertEqual(keyboardUndo?["closed"] as? Bool, true)
        XCTAssertEqual(keyboardUndo?["unhandled"] as? Bool, false)
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, "original.png")
        let keyboardRedo = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui')),button=root.querySelector('input[type=file]').previousElementSibling;return button.dispatchEvent(new KeyboardEvent('keydown',{key:'z',metaKey:true,shiftKey:true,bubbles:true,composed:true,cancelable:true}));")
        XCTAssertEqual(keyboardRedo as? Bool, false)
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, replacement.dataURL)
        _ = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui'));root.querySelector('.history-actions button:last-child').click();return true;")
        let bodyUndo = try await session.page("return document.body.dispatchEvent(new KeyboardEvent('keydown',{key:'z',metaKey:true,bubbles:true,cancelable:true}));")
        XCTAssertEqual(bodyUndo as? Bool, false, "Closing the panel must not remove the page's custom history shortcut")
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, "original.png")
    }

    func testRealTypographyControlAndTextareaKeyboardUndoExactlyOneCustomStep() async throws {
        let session = try await load(html: staticHTML, manifest: manifest(), typography: true, captureEditorControls: true)
        defer { session.close() }
        try await type("保留这条文字修改", selector: "#heading", in: session)
        _ = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui')),control=root.querySelector('[data-property=fontSize]');control.focus();control.value='28';control.dispatchEvent(new Event('input',{bubbles:true,composed:true}));return true;")
        assertEqual(try await session.page("return document.querySelector('#heading').style.fontSize;") as? String, "28px")
        let undo = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui')),control=root.querySelector('textarea');control.focus();return control.dispatchEvent(new KeyboardEvent('keydown',{key:'z',metaKey:true,bubbles:true,composed:true,cancelable:true}));")
        XCTAssertEqual(undo as? Bool, false)
        assertEqual(try await session.page("return document.querySelector('#heading').style.fontSize;") as? String, "")
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "保留这条文字修改", "Textarea shortcut must not bubble into a second undo handler")
        var state = try await historyControlState(session)
        XCTAssertEqual(state["undoDisabled"] as? Bool, false)
        XCTAssertEqual(state["redoDisabled"] as? Bool, false)
        let redo = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui')),control=root.querySelector('[data-property=fontSize]');control.focus();return control.dispatchEvent(new KeyboardEvent('keydown',{key:'z',metaKey:true,shiftKey:true,bubbles:true,composed:true,cancelable:true}));")
        XCTAssertEqual(redo as? Bool, false)
        assertEqual(try await session.page("return document.querySelector('#heading').style.fontSize;") as? String, "28px")
        state = try await historyControlState(session)
        XCTAssertEqual(state["message"] as? String, "已重做上一步修改")
        XCTAssertEqual(state["redoDisabled"] as? Bool, true)
    }

    func testCustomHistoryLeavesLegacyAndOrdinaryInputUndoNativeAndReadOnlyHasNoTools() async throws {
        let html = #"<!doctype html><html><body><h1 id="heading">通用原文</h1><div id="legacy" data-agentshelf-field="/legacy" contenteditable="plaintext-only">旧字段原文</div><input id="input" value="输入原文"><textarea id="textarea">正文原文</textarea><select id="select"><option>选项</option></select></body></html>"#
        let session = try await load(html: html, manifest: manifest(), captureEditorControls: true)
        defer { session.close() }
        try await type("通用修改", selector: "#heading", in: session)
        for selector in ["#legacy", "#input", "#textarea", "#select"] {
            let unhandled = try await session.client("const node=document.querySelector(selector);node.focus();return node.dispatchEvent(new KeyboardEvent('keydown',{key:'z',metaKey:true,bubbles:true,composed:true,cancelable:true}));", arguments: ["selector": selector])
            XCTAssertEqual(unhandled as? Bool, true, selector + " must retain native undo")
        }
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "通用修改")
        let preview = try await load(html: html, manifest: manifest(), editing: false, captureEditorControls: true)
        defer { preview.close() }
        let noTools = try await preview.client("return window.fixtureEditorRoots.length===0&&document.body.dispatchEvent(new KeyboardEvent('keydown',{key:'z',metaKey:true,bubbles:true,cancelable:true}));")
        XCTAssertEqual(noTools as? Bool, true)
        XCTAssertTrue(preview.harness.messages.isEmpty)
    }

    private let positioningHTML = #"""
    <!doctype html><html><head><meta charset="utf-8"><style>
    body{margin:0;padding:20px;font:16px sans-serif}#canvas{box-sizing:border-box;border:2px solid #123;padding:20px;height:360px;position:relative}
    #heading{margin:0 0 20px;font-size:28px;line-height:40px;min-height:40px}#sibling{margin:0;height:24px}
    </style></head><body><section id="canvas"><h1 id="heading">短标题</h1><p id="sibling">后续内容保持原流</p></section></body></html>
    """#

    func testFullWidthHeadingFirstPointerMoveShrinksToInkPreservesFlowAndUsesOneUndo() async throws {
        let session = try await load(html: positioningHTML, manifest: manifest(), captureEditorControls: true, positioning: true)
        defer { session.close() }
        try await selectPositioning("#heading", session: session)
        let before = try await positionLayout(session)
        let click = try await pointerStart(".move-handle", session: session)
        try await pointerMove(click, dx: 0, dy: 0, phase: "pointerup", session: session)
        let clickEdits = try await collect(session)
        XCTAssertTrue(clickEdits.isEmpty, "A click on the move handle must not shrink or save the heading")
        let returned = try await pointerStart(".move-handle", session: session)
        try await pointerMove(returned, dx: 8, dy: 0, phase: "pointermove", session: session)
        try await pointerMove(returned, dx: 0, dy: 0, phase: "pointerup", session: session)
        let returnedEdits = try await collect(session)
        XCTAssertTrue(returnedEdits.isEmpty, "Dragging back to the starting point must remain a no-op")
        XCTAssertFalse(session.harness.messages.contains { $0["id"] as? String == "/__universal/document" })
        let start = try await pointerStart(".move-handle", session: session)
        try await pointerMove(start, dx: 70, dy: 35, phase: "pointermove", session: session)
        let preview = try await positionLayout(session)
        XCTAssertEqual(preview["top"]! - before["top"]!, 35, accuracy: 1)
        XCTAssertEqual(preview["left"]! - before["left"]!, 70, accuracy: 1)
        XCTAssertLessThan(preview["width"]!, before["width"]! / 2, "A normal auto-width h1 must visibly move on its first drag")
        XCTAssertEqual(preview["height"]!, before["height"]!, accuracy: 1, "Ink shrink must not add another line")
        XCTAssertEqual(preview["siblingTop"]!, before["siblingTop"]!, accuracy: 1)
        XCTAssertEqual(preview["containerHeight"]!, before["containerHeight"]!, accuracy: 1)
        XCTAssertFalse(session.harness.messages.contains { $0["id"] as? String == "/__universal/document" }, "Pointer move is a preview, not another saved history step")
        try await pointerMove(start, dx: 70, dy: 35, phase: "pointerup", session: session)
        XCTAssertEqual(session.harness.messages.filter { $0["id"] as? String == "/__universal/document" }.count, 1)
        let edits = try await collect(session), content = try XCTUnwrap(edits.first?["value"] as? String)
        let document = try UniversalWebsiteDocument(content: content)
        XCTAssertEqual(document.manifest.patches.count, 1)
        XCTAssertNil(document.manifest.patches.first?.text)
        XCTAssertNotNil(document.manifest.patches.first?.position?.width)
        _ = try await session.client("const root=window.fixtureEditorRoots[0];root.querySelector('[data-history=undo]').click();return true;")
        let restored = try await positionLayout(session)
        XCTAssertEqual(restored["left"]!, before["left"]!, accuracy: 1)
        XCTAssertEqual(restored["top"]!, before["top"]!, accuracy: 1)
        XCTAssertEqual(restored["width"]!, before["width"]!, accuracy: 1)
        let clean = try await collect(session)
        XCTAssertTrue(clean.isEmpty)
        _ = try await session.client("const root=window.fixtureEditorRoots[0];root.querySelector('[data-history=redo]').click();return true;")
        let moved = try await positionLayout(session)
        let cancelledStart = try await pointerStart(".move-handle", session: session)
        try await pointerMove(cancelledStart, dx: 25, dy: 20, phase: "pointermove", session: session)
        _ = try await session.client("return window.fixtureEditorRoots[0].querySelector('.move-handle').dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,composed:true,cancelable:true}));")
        let cancelled = try await positionLayout(session)
        XCTAssertEqual(cancelled["left"]!, moved["left"]!, accuracy: 1)
        XCTAssertEqual(cancelled["top"]!, moved["top"]!, accuracy: 1)
        _ = try await session.client("window.fixtureEditorRoots[0].querySelector('[data-history=undo]').click();return true;")
        let finalEdits = try await collect(session)
        XCTAssertTrue(finalEdits.isEmpty, "Cancelling a gesture must not add another undo step")
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "短标题")
    }

    func testCollectCommitsLatestPointerPreviewOnceWithoutWaitingForMouseUp() async throws {
        let session = try await load(html: positioningHTML, manifest: manifest(), captureEditorControls: true, positioning: true)
        defer { session.close() }
        try await selectPositioning("#heading", session: session)
        let start = try await pointerStart(".move-handle", session: session)
        try await pointerMove(start, dx: 45, dy: 25, phase: "pointermove", session: session)
        let result = try await session.client("return window.__agentShelfUniversalEditor.collect(true);") as? [[String: Any]]
        let document = try UniversalWebsiteDocument(content: try XCTUnwrap(result?.first?["value"] as? String))
        XCTAssertNotNil(document.manifest.patches.first?.position)
        let count = session.harness.messages.filter { $0["id"] as? String == "/__universal/document" }.count
        XCTAssertEqual(count, 1)
        try await pointerMove(start, dx: 45, dy: 25, phase: "pointerup", session: session)
        XCTAssertEqual(session.harness.messages.filter { $0["id"] as? String == "/__universal/document" }.count, count)
    }

    func testWidthControlAndHandlePreservePixelTopWhenLongTextReflowsAnAutoHeightContainer() async throws {
        let text = String(repeating: "长段落宽度改变后仍保持原来的顶部位置。", count: 18)
        let html = """
        <!doctype html><html><head><meta charset="utf-8"><style>body{margin:0;padding:20px;font:16px sans-serif}#canvas{border:2px solid;padding:20px}#paragraph{margin:0;line-height:24px}#tail{height:24px;margin-top:20px}</style></head>
        <body><section id="canvas"><p id="paragraph">\(text)</p><div id="tail">后续内容</div></section></body></html>
        """
        let session = try await load(html: html, manifest: manifest(), captureEditorControls: true, positioning: true)
        defer { session.close() }
        try await selectPositioning("#paragraph", session: session)
        let before = try await positionLayout(session, selector: "#paragraph", sibling: "#tail")
        _ = try await session.client("const control=window.fixtureEditorRoots[0].querySelector('[data-position-width]');control.value='45';control.dispatchEvent(new Event('change',{bubbles:true,composed:true}));return true;")
        let resized = try await positionLayout(session, selector: "#paragraph", sibling: "#tail")
        XCTAssertEqual(resized["top"]!, before["top"]!, accuracy: 1)
        XCTAssertEqual(resized["left"]!, before["left"]!, accuracy: 1)
        XCTAssertGreaterThan(resized["height"]!, before["height"]!)
        XCTAssertGreaterThan(resized["containerHeight"]!, before["containerHeight"]!)
        _ = try await session.client("window.fixtureEditorRoots[0].querySelector('[data-history=undo]').click();return true;")
        let start = try await pointerStart(".width-handle", session: session)
        try await pointerMove(start, dx: -250, dy: 0, phase: "pointermove", session: session)
        try await pointerMove(start, dx: -250, dy: 0, phase: "pointerup", session: session)
        let dragged = try await positionLayout(session, selector: "#paragraph", sibling: "#tail")
        XCTAssertEqual(dragged["top"]!, before["top"]!, accuracy: 1)
        XCTAssertEqual(dragged["left"]!, before["left"]!, accuracy: 1)
        XCTAssertGreaterThan(dragged["height"]!, before["height"]!)
        assertEqual(try await session.page("return document.querySelector('#paragraph').textContent;") as? String, text)
    }

    func testAsynchronousImageReflowRecomputesRelativePositionAndOverlayWithoutObserverLoop() async throws {
        let image = try imageFixture(width: 2, height: 240)
        let html = positioningHTML.replacingOccurrences(of: "height:360px;", with: "").replacingOccurrences(of: "</section>", with: "<img id=\"late-image\" style=\"display:block\"></section>")
        let session = try await load(html: html, manifest: manifest(), captureEditorControls: true, positioning: true)
        defer { session.close() }
        try await selectPositioning("#heading", session: session)
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.positionSelection({x:.1,y:.25,width:.4});") as? Bool, true)
        let before = try await positionLayout(session)
        _ = try await session.page("window.positionStyleWrites=0;new MutationObserver(records=>window.positionStyleWrites+=records.length).observe(document.querySelector('#heading'),{attributes:true,attributeFilter:['style']});setTimeout(()=>document.querySelector('#late-image').src=dataURL,20);return true;", arguments: ["dataURL": image.dataURL])
        try await eventually { try await session.page("return document.querySelector('#late-image').complete&&document.querySelector('#late-image').naturalHeight===240;") as? Bool == true }
        try await eventually {
            let layout = try await self.positionLayout(session)
            return layout["containerHeight"]! > before["containerHeight"]! + 200 && abs((layout["top"]! - layout["frameTop"]!) / layout["frameHeight"]! - 0.25) < 0.01
        }
        try await eventually {
            try await session.client("const root=window.fixtureEditorRoots[0],box=document.querySelector('#heading').getBoundingClientRect(),outline=root.querySelector('.outline');return Math.abs(parseFloat(outline.style.top)-(box.top-3))<1;") as? Bool == true
        }
        let first = try await session.page("await new Promise(resolve=>setTimeout(resolve,100));return window.positionStyleWrites;") as? Int
        let second = try await session.page("await new Promise(resolve=>setTimeout(resolve,120));return window.positionStyleWrites;") as? Int
        XCTAssertEqual(first, second, "Container observation and overlay geometry reads must settle without a style/resize feedback loop")
        XCTAssertEqual(session.harness.messages.filter { $0["id"] as? String == "/__universal/document" }.count, 1, "Layout-derived translation must not create another draft edit")
    }

    func testPositioningPreservesRelativeAbsoluteAndOriginalTransformAndRejectsUnsafeSourceLayouts() async throws {
        for style in ["position:relative;left:8px;top:4px;transform:translateX(5px)", "position:absolute;left:30px;top:20px"] {
            let html = positioningHTML.replacingOccurrences(of: "id=\"heading\"", with: "id=\"heading\" style=\"" + style + "\"")
            let session = try await load(html: html, manifest: manifest(), positioning: true)
            defer { session.close() }
            _ = try await session.client("const editor=window.__agentShelfUniversalEditor;return editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);")
            let accepted = try await session.client("return window.__agentShelfUniversalEditor.positionSelection({x:.2,y:.3,width:.4});")
            XCTAssertEqual(accepted as? Bool, true)
            let retained = try await session.page("const node=document.querySelector('#heading');return {position:node.style.position,left:node.style.left,top:node.style.top,transform:node.style.transform,parent:node.parentElement.id};") as? [String: String]
            XCTAssertEqual(retained?["position"], style.contains("absolute") ? "absolute" : "relative")
            XCTAssertEqual(retained?["left"], style.contains("absolute") ? "30px" : "8px")
            XCTAssertEqual(retained?["top"], style.contains("absolute") ? "20px" : "4px")
            XCTAssertEqual(retained?["parent"], "canvas")
            if !style.contains("absolute") { XCTAssertEqual(retained?["transform"], "translateX(5px)") }
        }
        for style in ["translate:10px 5px", "position:fixed", "position:sticky", "transform:rotate(4deg)", "transform:skewX(4deg)", "transform:rotateY(12deg)"] {
            let target = style.hasPrefix("transform") ? "canvas" : "heading"
            let html = positioningHTML.replacingOccurrences(of: "id=\"" + target + "\"", with: "id=\"" + target + "\" style=\"" + style + "\"")
            let session = try await load(html: html, manifest: manifest(), positioning: true)
            defer { session.close() }
            let state = try await session.client("const editor=window.__agentShelfUniversalEditor;editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);return editor.positionState();") as? [String: Any]
            XCTAssertEqual(state?["supported"] as? Bool, false, style)
            assertEqual(try await session.client("return window.__agentShelfUniversalEditor.positionSelection({x:.2,y:.3,width:.4});") as? Bool, false)
            let edits = try await collect(session)
            XCTAssertTrue(edits.isEmpty)
        }
    }

    func testCompactFallbackAndExplicitOverrideAreIndependentOfManifestArrayOrderAndColdLoad() async throws {
        let session = try await load(html: positioningHTML, manifest: manifest(), positioning: true)
        defer { session.close() }
        _ = try await session.client("const editor=window.__agentShelfUniversalEditor;editor.select(editor.discover().find(item=>item.anchor.selector==='#heading').anchor);return editor.positionSelection({x:.15,y:.2,width:.4,breakpoint:'base'});")
        session.view.setFrameSize(NSSize(width: 375, height: 640))
        try await eventually { try await session.page("return innerWidth;") as? Int == 375 }
        try await eventually { try await session.page("return document.querySelector('#heading').style.translate;") as? String == "" }
        assertEqual(try await session.page("return document.querySelector('#heading').style.width;") as? String, "")
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.positionSelection({x:.1,y:.3,width:.5,breakpoint:'compact'});") as? Bool, true)
        let result = try await session.client("return window.__agentShelfUniversalEditor.collect(true);") as? [[String: Any]]
        let content = try XCTUnwrap(result?.first?["value"] as? String)
        var doc = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        doc["patches"] = Array((doc["patches"] as? [[String: Any]] ?? []).reversed())
        let html = positioningHTML.replacingOccurrences(of: "</head>", with: "<script defer src=\"agentshelf-runtime.js\"></script></head>")
        let reopened = try await load(html: html, manifest: doc, production: true, extra: ["agentshelf.design.json": try JSONSerialization.data(withJSONObject: doc), "agentshelf-runtime.js": Data(try source("UniversalWebsiteRuntime.js").utf8)])
        defer { reopened.close() }
        try await eventually { let layout = try await self.positionLayout(reopened); return abs((layout["left"]! - layout["frameLeft"]!) / layout["frameWidth"]! - 0.15) < 0.01 }
        reopened.view.setFrameSize(NSSize(width: 375, height: 640))
        try await eventually { let layout = try await self.positionLayout(reopened); return abs((layout["left"]! - layout["frameLeft"]!) / layout["frameWidth"]! - 0.1) < 0.01 && abs(layout["width"]! / layout["frameWidth"]! - 0.5) < 0.01 }
    }

    private func selectPositioning(_ selector: String, session: Session) async throws {
        let result = try await session.client("const editor=window.__agentShelfUniversalEditor,item=editor.discover().find(item=>item.anchor.selector===selector);if(!item||!editor.select(item.anchor))return false;const root=window.fixtureEditorRoots[0];root.querySelector('[data-position-toggle]').click();return !root.querySelector('.move-handle').hidden;", arguments: ["selector": selector])
        XCTAssertEqual(result as? Bool, true)
    }
    private func pointerStart(_ selector: String, session: Session) async throws -> [String: Double] {
        let value = try await session.client("const handle=window.fixtureEditorRoots[0].querySelector(selector),rect=handle.getBoundingClientRect(),x=rect.left+rect.width/2,y=rect.top+rect.height/2;handle.dispatchEvent(new PointerEvent('pointerdown',{pointerId:41,button:0,clientX:x,clientY:y,bubbles:true,composed:true,cancelable:true}));return {x,y};", arguments: ["selector": selector])
        return try XCTUnwrap(value as? [String: Double])
    }
    private func pointerMove(_ start: [String: Double], dx: Double, dy: Double, phase: String, session: Session) async throws {
        _ = try await session.client("return document.dispatchEvent(new PointerEvent(phase,{pointerId:41,button:0,clientX:x+dx,clientY:y+dy,bubbles:true,cancelable:true}));", arguments: ["phase": phase, "x": start["x"]!, "y": start["y"]!, "dx": dx, "dy": dy])
    }
    private func positionLayout(_ session: Session, selector: String = "#heading", sibling: String = "#sibling") async throws -> [String: Double] {
        let result = try await session.page("const node=document.querySelector(selector),container=document.querySelector('#canvas'),box=node.getBoundingClientRect(),parent=container.getBoundingClientRect();return {left:box.left,top:box.top,width:box.width,height:box.height,siblingTop:document.querySelector(sibling).getBoundingClientRect().top,containerHeight:parent.height,frameLeft:parent.left+container.clientLeft,frameTop:parent.top+container.clientTop,frameWidth:container.clientWidth,frameHeight:container.clientHeight};", arguments: ["selector": selector, "sibling": sibling])
        return try XCTUnwrap(result as? [String: Double])
    }

    private func historyControlState(_ session: Session) async throws -> [String: Any] {
        let result = try await session.client("const root=window.fixtureEditorRoots.find(root=>root.host.hasAttribute('data-agentshelf-editor-ui'));return {undoDisabled:root.querySelector('[data-history=undo]').disabled,redoDisabled:root.querySelector('[data-history=redo]').disabled,message:root.querySelector('.message').textContent};")
        return try XCTUnwrap(result as? [String: Any])
    }

    func testInsertionGlobalButtonEscAndActualPlacementEditOnlyOneManagedMultilineRecord() async throws {
        let session = try await load(html: positioningHTML, manifest: manifest(), typography: true, captureEditorControls: true, positioning: true, insertion: true)
        defer { session.close() }
        _ = try await session.client("const root=window.fixtureEditorRoots[0];root.querySelector('[data-insert-mode]').click();document.body.dispatchEvent(new KeyboardEvent('keydown',{key:'Escape',bubbles:true,cancelable:true}));return true;")
        let cancelled = try await collect(session)
        XCTAssertTrue(cancelled.isEmpty)
        _ = try await session.client("window.fixtureEditorRoots[0].querySelector('[data-insert-mode]').click();return document.querySelector('#canvas').dispatchEvent(new MouseEvent('click',{clientX:180,clientY:140,bubbles:true,cancelable:true}));")
        let selection = try await session.client("return window.__agentShelfUniversalEditor.selectionState();") as? [String: Any]
        let id = try XCTUnwrap(selection?["insertionID"] as? String)
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(selection?["kind"] as? String, "insertion")
        let text = "新增的中文第一行\n第二行保留空格  \n\n"
        let typed = try await session.client("return document.execCommand('insertText',false,text);", arguments: ["text": text])
        XCTAssertEqual(typed as? Bool, true)
        let edits = try await collect(session), content = try XCTUnwrap(edits.first?["value"] as? String)
        let document = try UniversalWebsiteDocument(content: content)
        XCTAssertEqual(document.manifest.insertions.count, 1)
        XCTAssertEqual(document.manifest.insertions.first?.text, text)
        XCTAssertTrue(document.manifest.patches.isEmpty)
        assertEqual(try await session.page("return document.querySelector('[data-agentshelf-insertion]').textContent;") as? String, text)
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.discover().some(item=>item.value.includes('新增的中文')); ") as? Bool, false)
        _ = try await session.client("document.querySelector('[data-agentshelf-insertion]').dispatchEvent(new MouseEvent('dblclick',{bubbles:true,cancelable:true}));return true;")
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.selectionState().insertionID;") as? String, id)
        assertEqual(try await session.page("return document.querySelector('#heading').textContent;") as? String, "短标题")
    }

    func testLongManagedInsertionStyleMoveWidthDeleteUndoAndRerenderNeverCreateGenericPatches() async throws {
        let text = String(repeating: "很长的新增文字保留每一行。\n", count: 55)
        let session = try await load(html: positioningHTML, manifest: manifest(), typography: true, captureEditorControls: true, positioning: true, insertion: true)
        defer { session.close() }
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.insertTextAt({x:180,y:350,text});", arguments: ["text": text]) as? Bool, true)
        let selectedID = try await session.client("return window.__agentShelfUniversalEditor.selectionState().insertionID;")
        let id = try XCTUnwrap(selectedID as? String)
        _ = try await session.client("window.fixtureInsertedNode=document.querySelector('[data-agentshelf-insertion]');return window.__agentShelfUniversalEditor.setTypography({font:'serif',fontSize:24,color:'#224466',weight:600});")
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.positionSelection({x:.2,y:.8,width:.3});") as? Bool, true, "Managed text may overflow the container vertically")
        _ = try await session.client("const control=window.fixtureEditorRoots[0].querySelector('[data-position-width]');control.value='25';control.dispatchEvent(new Event('change',{bubbles:true,composed:true}));return true;")
        let edits = try await collect(session), content = try XCTUnwrap(edits.first?["value"] as? String)
        let document = try UniversalWebsiteDocument(content: content)
        XCTAssertEqual(document.manifest.insertions.first?.text, text)
        XCTAssertEqual(document.manifest.insertions.first?.position.width, 0.25)
        XCTAssertEqual(document.manifest.insertions.first?.style?.fontSize, 24)
        XCTAssertTrue(document.manifest.patches.isEmpty)
        let panel = try await session.client("const box=window.fixtureEditorRoots[0].querySelector('.panel').getBoundingClientRect();return {top:box.top,bottom:box.bottom,left:box.left,right:box.right,height:innerHeight,width:innerWidth};") as? [String: Double]
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(panel?["top"]), 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(panel?["bottom"]), try XCTUnwrap(panel?["height"]))
        XCTAssertLessThanOrEqual(try XCTUnwrap(panel?["right"]), try XCTUnwrap(panel?["width"]))
        _ = try await session.client("window.fixtureEditorRoots[0].querySelector('[data-remove-insertion]').click();return true;")
        assertEqual(try await session.page("return document.querySelectorAll('[data-agentshelf-insertion]').length;") as? Int, 0)
        _ = try await session.client("window.fixtureEditorRoots[0].querySelector('[data-history=undo]').click();return true;")
        assertEqual(try await session.client("return document.querySelector('[data-agentshelf-insertion]')===window.fixtureInsertedNode;") as? Bool, true)
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.selectionState().insertionID;") as? String, id)
        _ = try await session.page("document.querySelector('#canvas').innerHTML='<p>站点脚本重新渲染</p>';return true;")
        try await eventually { try await session.client("return document.querySelector('[data-agentshelf-insertion]')===window.fixtureInsertedNode;") as? Bool == true }
        assertEqual(try await session.page("return document.querySelector('[data-agentshelf-insertion]').textContent;") as? String, text)
    }

    func testInsertionColdRuntimePreservesPlainTextTypographyAndCompactFlow() async throws {
        let id = UUID().uuidString, text = "发布后的新增文字\n仍是纯文本 <script>\n\n"
        var doc = manifest()
        doc["insertions"] = [["id": id, "pagePath": "/", "text": text, "style": ["fontSize": 24, "color": "#224466", "weight": 600],
            "position": ["container": ["selector": "#canvas", "tag": "section"], "x": 0.2, "y": 0.3, "width": 0.4, "coordinateSpace": "relative", "breakpoint": "base"]]]
        let html = positioningHTML.replacingOccurrences(of: "</head>", with: "<script defer src=\"agentshelf-runtime.js\"></script></head>")
        let session = try await load(html: html, manifest: doc, production: true,
            extra: ["agentshelf.design.json": try JSONSerialization.data(withJSONObject: doc), "agentshelf-runtime.js": Data(try source("UniversalWebsiteRuntime.js").utf8)])
        defer { session.close() }
        try await eventually { try await session.page("return document.querySelector('[data-agentshelf-insertion]')?.textContent;") as? String == text }
        assertEqual(try await session.page("return getComputedStyle(document.querySelector('[data-agentshelf-insertion]')).position;") as? String, "absolute")
        assertEqual(try await session.page("return getComputedStyle(document.querySelector('[data-agentshelf-insertion]')).color;") as? String, "rgb(34, 68, 102)")
        assertEqual(try await session.page("return document.querySelector('[data-agentshelf-insertion]').querySelectorAll('script').length;") as? Int, 0)
        session.view.setFrameSize(NSSize(width: 375, height: 640))
        try await eventually { try await session.page("return getComputedStyle(document.querySelector('[data-agentshelf-insertion]')).position;") as? String == "static" }
        assertEqual(try await session.page("return document.querySelector('[data-agentshelf-insertion]').textContent;") as? String, text)
        assertEqual(try await session.page("return document.querySelector('[data-agentshelf-insertion]').getBoundingClientRect().height>0;") as? Bool, true)
    }

    func testEmptyBodyInsertionAndCapabilityGuardsDoNotPublishPlaceholderText() async throws {
        let html = #"<!doctype html><html><head><meta charset="utf-8"><style>html,body{margin:0;min-height:100vh}</style><script type="application/json">{"data":"only"}</script></head><body></body></html>"#
        let disabled = try await load(html: html, manifest: manifest(), captureEditorControls: true)
        defer { disabled.close() }
        assertEqual(try await disabled.client("return window.__agentShelfUniversalEditor.beginTextInsertion();") as? Bool, false)
        assertEqual(try await disabled.client("return window.__agentShelfUniversalEditor.insertTextAt({x:100,y:120});") as? Bool, false)
        let disabledEdits = try await collect(disabled)
        XCTAssertTrue(disabledEdits.isEmpty)
        let session = try await load(html: html, manifest: manifest(), captureEditorControls: true, insertion: true)
        defer { session.close() }
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.insertTextAt({x:-1,y:120});") as? Bool, false)
        let invalidEdits = try await collect(session)
        XCTAssertTrue(invalidEdits.isEmpty)
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.insertTextAt({x:100,y:120});") as? Bool, true)
        let values = try await collect(session), content = try XCTUnwrap(values.first?["value"] as? String)
        let document = try UniversalWebsiteDocument(content: content)
        XCTAssertEqual(document.manifest.insertions.first?.text, "")
        XCTAssertFalse(content.contains("输入文字，可保留"))
        assertEqual(try await session.page("return document.querySelector('[data-agentshelf-insertion]').textContent;") as? String, "")
    }

    func testStaleImageReceiptNeverReplacesAChangedSelectionButRetainsNativeRegistry() async throws {
        let image = try imageFixture(), replacement = try imageFixture(width: 6)
        let session = try await load(html: imageHTML, manifest: manifest(), images: true,
            extra: ["original.png": image.data, "small.png": image.data, "large.png": image.data])
        defer { session.close() }
        let request = try await requestImage(replacement.dataURL, selector: "#first", session: session)
        _ = try await session.client("const editor=window.__agentShelfUniversalEditor;return editor.select(editor.discoverImages().find(item=>item.anchor.selector==='#second').anchor);")
        let accepted = try await session.client("return window.__agentShelfUniversalEditor.receiveAsset(requestID,descriptor,dataURL);", arguments: ["requestID": request, "descriptor": replacement.descriptor, "dataURL": replacement.dataURL])
        XCTAssertEqual(accepted as? Bool, false)
        let result = try await collectedManifest(session)
        XCTAssertEqual((result["assets"] as? [[String: Any]])?.count, 1)
        XCTAssertTrue((result["patches"] as? [[String: Any]])?.isEmpty == true)
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, "original.png")
        assertEqual(try await session.page("return document.querySelector('#second').getAttribute('src');") as? String, "original.png")
    }

    func testImageImportFailureUnknownReceiptAndOversizedPayloadKeepOriginalPicture() async throws {
        let image = try imageFixture()
        let session = try await load(html: imageHTML, manifest: manifest(), images: true,
            extra: ["original.png": image.data, "small.png": image.data, "large.png": image.data], maximumAssetBytes: image.data.count + 1)
        defer { session.close() }
        let request = try await requestImage(image.dataURL, selector: "#first", session: session)
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.receiveAssetFailure(requestID,'图片验证失败');", arguments: ["requestID": request]) as? Bool, true)
        assertEqual(try await session.client("return window.__agentShelfUniversalEditor.receiveAsset(requestID,descriptor,dataURL);", arguments: ["requestID": request, "descriptor": image.descriptor, "dataURL": image.dataURL]) as? Bool, false)
        let refused = try await session.client("return window.__agentShelfUniversalEditor.requestImage('data:image/png;base64,'+'AAAA'.repeat(1024));")
        XCTAssertTrue(refused == nil || refused is NSNull, "An oversized image must return JavaScript null, never a request UUID")
        let edits = try await collect(session)
        XCTAssertTrue(edits.isEmpty)
        assertEqual(try await session.page("return document.querySelector('#first').getAttribute('src');") as? String, "original.png")
    }

    func testProductionImagePatchUsesPublishedAssetAndPreservesResponsiveSourcesBoxAndAlt() async throws {
        let original = try imageFixture(), replacement = try imageFixture(width: 7, height: 2)
        var doc = manifest(patches: [["id": UUID().uuidString, "pagePath": "/", "anchor": ["selector": "#first", "tag": "img"], "imageAsset": replacement.descriptor["id"]!]])
        doc["assets"] = [replacement.descriptor]
        let html = imageHTML.replacingOccurrences(of: "</head>", with: "<script defer src=\"agentshelf-runtime.js\"></script></head>")
        let path = try XCTUnwrap(replacement.descriptor["path"] as? String)
        let session = try await load(html: html, manifest: doc, production: true,
            extra: ["original.png": original.data, "small.png": original.data, "large.png": original.data, path: replacement.data,
                    "agentshelf.design.json": try JSONSerialization.data(withJSONObject: doc), "agentshelf-runtime.js": Data(try source("UniversalWebsiteRuntime.js").utf8)])
        defer { session.close() }
        try await eventually { try await session.page("return document.querySelector('#first').currentSrc.endsWith(path)&&document.querySelector('#first').complete;", arguments: ["path": path]) as? Bool == true }
        XCTAssertTrue(session.harness.requested.contains(path))
        assertEqual(try await session.page("return document.querySelector('#first').naturalWidth;") as? Int, 7)
        assertEqual(try await session.page("return document.querySelector('#first').alt;") as? String, "保留替代文字")
        let box = try await session.page("const box=document.querySelector('#first').getBoundingClientRect();return [box.width,box.height];") as? [Double]
        XCTAssertEqual(box, [120, 80])
    }

    private func requestImage(_ dataURL: String, selector: String, session: Session) async throws -> String {
        let request = try await session.client("const editor=window.__agentShelfUniversalEditor;const item=editor.discoverImages().find(item=>item.anchor.selector===selector);if(!item||!editor.select(item.anchor))return null;return editor.requestImage(dataURL);", arguments: ["selector": selector, "dataURL": dataURL])
        return try XCTUnwrap(request as? String)
    }
    private func replaceImage(_ image: (data: Data, descriptor: [String: Any], dataURL: String), selector: String, session: Session) async throws {
        let request = try await requestImage(image.dataURL, selector: selector, session: session)
        let accepted = try await session.client("return window.__agentShelfUniversalEditor.receiveAsset(requestID,descriptor,dataURL);", arguments: ["requestID": request, "descriptor": image.descriptor, "dataURL": image.dataURL])
        XCTAssertEqual(accepted as? Bool, true)
    }
    private func imageResources(a: Data, b: Data) -> [String: Data] {
        ["a.png": a, "a-small.png": a, "a-large.png": a, "b.png": b, "b-small.png": b, "b-large.png": b]
    }
    private func imageFixture(width: Int = 2, height: Int = 2) throws -> (data: Data, descriptor: [String: Any], dataURL: String) {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.8, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = NSMutableData(), image = try XCTUnwrap(context.makeImage())
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil); XCTAssertTrue(CGImageDestinationFinalize(encoder))
        let data = bytes as Data, id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (data, ["id": id, "path": "agentshelf-assets/" + id + ".png", "mimeType": "image/png", "width": width, "height": height, "byteCount": data.count], "data:image/png;base64," + data.base64EncodedString())
    }

    private func source(_ file: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Sources/AgentShelfWebsite/Resources/" + file), encoding: .utf8)
    }
    private func load(html: String, manifest: [String: Any], editing: Bool = true, production: Bool = false,
                      typography: Bool = false, legacyAlias: Bool = false, images: Bool = false,
                      entry: String = "index.html", extra: [String: Data] = [:], pagePath: String = "/", initialPath: String? = nil, maximumAssetBytes: Int = 5 * 1024 * 1024, assetRootPath: String = "./", captureEditorControls: Bool = false, positioning: Bool = false, insertion: Bool = false) async throws -> Session {
        let loaded = expectation(description: "Independent universal fixture loaded")
        var resources = extra; resources[entry] = Data(html.utf8)
        let url = URL(string: "universal-fixture://preview/" + (initialPath ?? entry))!
        resources[String(url.path.dropFirst())] = Data(html.utf8)
        let harness = UniversalRuntimeWebKitHarness(resources: resources, loaded: loaded)
        let configuration = WKWebViewConfiguration(); configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(WKUserScript(source: "window.fixtureErrors=[];window.addEventListener('error',event=>window.fixtureErrors.push(String(event.message)));", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        configuration.setURLSchemeHandler(harness, forURLScheme: "universal-fixture")
        configuration.userContentController.add(harness, contentWorld: .defaultClient, name: "agentShelfEditor")
        let nonce = UUID().uuidString
        if !production {
            if captureEditorControls {
                // Retain the real closed root for test interaction without
                // changing shadow mode or exposing any production test API.
                configuration.userContentController.addUserScript(WKUserScript(source: "window.fixtureEditorRoots=[];const fixtureAttachShadow=Element.prototype.attachShadow;Element.prototype.attachShadow=function(options){const root=fixtureAttachShadow.call(this,options);window.fixtureEditorRoots.push(root);return root;};", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
            }
            let data = try JSONSerialization.data(withJSONObject: ["nonce": nonce, "pagePath": pagePath, "document": manifest, "editing": editing, "routeMode": legacyAlias ? "declared" : "location", "maximumAssetBytes": maximumAssetBytes, "assetRootPath": assetRootPath, "capabilities": ["text": true, "typography": typography, "images": images, "positioning": positioning, "insertion": insertion]], options: [.sortedKeys])
            let config = String(decoding: data, as: UTF8.self)
            let bridge = try source("UniversalWebsiteEditorBridge.js").replacingOccurrences(of: "__AGENTSHELF_UNIVERSAL_CONFIG__", with: config)
            let legacy = legacyAlias ? "Object.defineProperty(window,'__agentShelfEditor',{value:Object.freeze({collect(){return [{id:'/legacy/original',value:'old',nonce:'fixture'}];}}),configurable:false});\n" : ""
            configuration.userContentController.addUserScript(WKUserScript(source: legacy + (try source("UniversalWebsiteRuntime.js")) + "\n" + bridge, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 640), configuration: configuration)
        view.navigationDelegate = harness
        view.load(URLRequest(url: url))
        await fulfillment(of: [loaded], timeout: 8)
        XCTAssertNil(harness.error)
        let session = Session(view: view, configuration: configuration, harness: harness, nonce: nonce)
        // WebKit can report didFinish while an ES module graph is still loading
        // and before the isolated user-script world is ready. Check those actual
        // conditions with a finite deadline instead of adding an arbitrary sleep.
        var ready = false
        for _ in 0..<100 {
            do {
                let complete = try await session.page("return document.readyState==='complete';") as? Bool == true
                if complete {
                    var bridgeReady = production
                    if !production { bridgeReady = try await session.client("return typeof window.__agentShelfUniversalEditor==='object';") as? Bool == true }
                    if bridgeReady { ready = true; break }
                }
            } catch {
                if !String(describing: error).contains("InvalidTransition") { throw error }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(ready, "DOM, modules and the isolated editor bridge must become ready")
        return session
    }
    private func type(_ text: String, selector: String, in session: Session) async throws {
        let success = try await session.client("const item=window.__agentShelfUniversalEditor.discover().find(item=>item.anchor.selector===selector);if(!item||!window.__agentShelfUniversalEditor.select(item.anchor))return false;document.execCommand('selectAll');return document.execCommand('insertText',false,value);", arguments: ["selector": selector, "value": text])
        XCTAssertEqual(success as? Bool, true)
    }
    private func collect(_ session: Session) async throws -> [[String: Any]] {
        let result = try await session.client("return window.__agentShelfUniversalEditor.collect();")
        return try XCTUnwrap(result as? [[String: Any]])
    }
    private func collectedManifest(_ session: Session) async throws -> [String: Any] {
        let edits = try await collect(session), value = try XCTUnwrap(edits.first?["value"] as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }
    private func assertEqual<T: Equatable>(_ actual: T?, _ expected: T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual, expected, message, file: file, line: line)
    }
    private func eventually(_ condition: () async throws -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<80 { if try await condition() { return }; try await Task.sleep(for: .milliseconds(25)) }
        XCTFail("Expected rendered condition was not reached", file: file, line: line)
    }
    @MainActor private struct Session {
        let view: WKWebView
        let configuration: WKWebViewConfiguration
        let harness: UniversalRuntimeWebKitHarness
        let nonce: String
        func client(_ code: String, arguments: [String: Any] = [:]) async throws -> Any? { try await view.callAsyncJavaScript(code, arguments: arguments, in: nil, contentWorld: .defaultClient) }
        func page(_ code: String, arguments: [String: Any] = [:]) async throws -> Any? { try await view.callAsyncJavaScript(code, arguments: arguments, in: nil, contentWorld: .page) }
        func close() { view.stopLoading(); view.navigationDelegate = nil; configuration.userContentController.removeScriptMessageHandler(forName: "agentShelfEditor", contentWorld: .defaultClient) }
    }
}

@MainActor
private final class UniversalRuntimeWebKitHarness: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler {
    let resources: [String: Data]
    let loaded: XCTestExpectation
    var requested = Set<String>()
    var messages: [[String: Any]] = []
    var error: Error?
    private var finished = false
    init(resources: [String: Data], loaded: XCTestExpectation) { self.resources = resources; self.loaded = loaded }
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.badURL)); return }
        let path = String(url.path.dropFirst()); requested.insert(path)
        guard let data = resources[path] else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
        let type = path.hasSuffix(".js") ? "text/javascript" : path.hasSuffix(".json") ? "application/json" : path.hasSuffix(".png") ? "image/png" : "text/html"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": type + "; charset=utf-8", "Cache-Control": "no-store"])!
        task.didReceive(response); task.didReceive(data); task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { self.error = error; finish() }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { if let body = message.body as? [String: Any] { messages.append(body) } }
    private func finish() { guard !finished else { return }; finished = true; loaded.fulfill() }
}
