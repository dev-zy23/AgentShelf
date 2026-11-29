import AppKit
import SwiftUI
import WebKit
import XCTest
import AgentShelfWebsite
@testable import AgentShelfApp

@MainActor
final class WebsiteWebViewLifecycleTests: XCTestCase {
    private let content = #"{"schemaVersion":1,"site":{"name":"Test","navigation":[{"page":"home","label":"首页","path":""},{"page":"works","label":"作品","path":"works/"},{"page":"solutions","label":"方案","path":"solutions/"},{"page":"notes","label":"随笔","path":"notes/"},{"page":"about","label":"关于","path":"about/"}]},"pages":{"home":{"title":"首页标题","intro":"首页介绍"},"works":{"intro":"作品介绍","entries":[]},"solutions":{"intro":"方案介绍","entries":[]},"notes":{"intro":"随笔介绍","entries":[]},"about":{"intro":"关于介绍"}}}"#
    private let renderer = """
    (() => {
      const embedded = document.querySelector('#site-content');
      const content = JSON.parse(embedded.textContent), page = embedded.dataset.page;
      const label = content.site.navigation.find(item => item.page === page).label;
      const main = document.querySelector('main'), title = document.createElement('h1'), intro = document.createElement('p');
      title.id = 'page-title'; title.textContent = content.pages[page].title || label;
      intro.className = page === 'about' ? 'about-intro' : '';
      intro.dataset.field = 'intro'; intro.textContent = content.pages[page].intro;
      main.replaceChildren(title, intro);
    })();
    """

    private func preview(page: String = "home", script: String? = nil, missingScript: Bool = false) throws -> WebsitePreview {
        let document = try WebsiteDocument(content: content)
        let snapshot = WebsiteSnapshot(location: .folder(URL(fileURLWithPath: "/fixture")), contentPath: "content.json", resourceRoot: "", revision: "fixture", content: content, resources: resources(script: script, missingScript: missingScript))
        return try WebsitePreviewBuilder.build(snapshot: snapshot, document: document, pageID: page, editing: true, nonce: UUID().uuidString)
    }

    private func resources(script: String? = nil, missingScript: Bool = false) -> [String: Data] {
        let html = "<html><head><link rel=\"stylesheet\" href=\"style.css\"><script defer src=\"space.js\"></script></head><body><!-- ZYAI_SITE_CONTENT --><main></main></body></html>"
        var resources = ["index.html": Data(html.utf8), "style.css": Data("main { width: 100%; color: rgb(12, 34, 56); font-family: serif; }".utf8)]
        if !missingScript { resources["space.js"] = Data((script ?? renderer).utf8) }
        return resources
    }

    private func host(_ preview: WebsitePreview, timeout: TimeInterval = 4) -> (NSWindow, PreviewFixtureState, WebsiteWebViewController, PreviewFailureRecorder) {
        _ = NSApplication.shared
        let state = PreviewFixtureState(preview), controller = WebsiteWebViewController(renderTimeout: timeout), errors = PreviewFailureRecorder()
        let view = PreviewFixtureView(state: state, controller: controller, errors: errors)
        let host = NSHostingController(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = host
        window.contentView?.layoutSubtreeIfNeeded()
        return (window, state, controller, errors)
    }

    private func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 6) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("WebKit lifecycle did not settle within its test deadline")
    }

    private func webView(in view: NSView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        return view.subviews.compactMap { webView(in: $0) }.first
    }

    func testAllFivePagesBecomeReadyOnlyAfterContentStylesAndBridge() async throws {
        let initial = try preview()
        let (window, state, controller, errors) = host(initial)
        defer { controller.release(); window.contentViewController = nil; window.close() }
        for page in ["home", "works", "solutions", "notes", "about"] {
            if page != "home" { state.replace(try preview(page: page)) }
            try await waitFor { controller.currentNonce == state.preview.nonce && (controller.isReady || controller.errorMessage != nil) }
            XCTAssertTrue(controller.isReady, controller.errorMessage ?? "The page must not expose an unready layout")
            XCTAssertFalse(controller.isLoading)
            XCTAssertEqual(controller.progress, 1)
            let webView = try XCTUnwrap(window.contentView.flatMap { self.webView(in: $0) })
            let value = try await webView.callAsyncJavaScript("return { page: document.querySelector('#site-content').dataset.page, text: document.querySelector('main').textContent, color: getComputedStyle(document.querySelector('main')).color, bridge: !!window.__agentShelfEditor };", arguments: [:], in: nil, contentWorld: .defaultClient)
            let result = try XCTUnwrap(value as? [String: Any])
            XCTAssertEqual(result["page"] as? String, page)
            XCTAssertFalse((result["text"] as? String ?? "").isEmpty)
            XCTAssertEqual(result["color"] as? String, "rgb(12, 34, 56)")
            XCTAssertEqual(result["bridge"] as? Bool, true)
        }
        XCTAssertTrue(errors.messages.isEmpty, errors.messages.joined(separator: "\n"))
    }

    func testRapidReplacementIgnoresCancelledOldNavigationAndKeepsSameWebView() async throws {
        let (window, state, controller, errors) = host(try preview())
        defer { controller.release(); window.contentViewController = nil; window.close() }
        try await waitFor { controller.isReady || controller.errorMessage != nil }
        let initialWebView = try XCTUnwrap(window.contentView.flatMap { self.webView(in: $0) })
        for page in ["works", "home", "notes", "solutions", "about"] {
            state.replace(try preview(page: page))
            try await Task.sleep(for: .milliseconds(15))
        }
        try await waitFor { controller.currentNonce == state.preview.nonce && (controller.isReady || controller.errorMessage != nil) }
        XCTAssertTrue(controller.isReady, controller.errorMessage ?? "Latest render did not become ready")
        XCTAssertNil(controller.errorMessage)
        XCTAssertTrue(window.contentView.flatMap { self.webView(in: $0) } === initialWebView)
        XCTAssertTrue(errors.messages.isEmpty, errors.messages.joined(separator: "\n"))
    }

    func testMissingCriticalScriptFailsWithStageInsteadOfRemainingBlank() async throws {
        let (window, _, controller, errors) = host(try preview(missingScript: true))
        defer { controller.release(); window.contentViewController = nil; window.close() }
        try await waitFor { controller.errorMessage != nil }
        XCTAssertFalse(controller.isReady)
        XCTAssertFalse(controller.isLoading)
        XCTAssertTrue(controller.errorMessage?.contains("space.js") == true)
        XCTAssertFalse(errors.messages.isEmpty)
    }

    func testRendererDeadlineIsFiniteAndRetryCanRecover() async throws {
        let (window, state, controller, _) = host(try preview(script: "void 0;"), timeout: 1.5)
        defer { controller.release(); window.contentViewController = nil; window.close() }
        let started = Date()
        try await waitFor({ controller.errorMessage != nil }, timeout: 3)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
        XCTAssertFalse(controller.isLoading)
        XCTAssertTrue(controller.errorMessage?.contains("超时") == true)
        state.replace(try preview(page: "works"))
        try await waitFor { controller.currentNonce == state.preview.nonce && (controller.isReady || controller.errorMessage != nil) }
        XCTAssertTrue(controller.isReady, controller.errorMessage ?? "Retry did not become ready")
        XCTAssertNil(controller.errorMessage)
    }

    func testObservedModelSurfaceUsesMatchingPreviewWhenPageChanges() async throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WebsiteSurfaceTests-\(UUID().uuidString)")
        let suite = "WebsiteSurfaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let editor = WebsiteEditorModel(drafts: WebsiteDraftStore(directory: directory), defaults: defaults)
        let snapshot = WebsiteSnapshot(location: .folder(URL(fileURLWithPath: "/fixture")), contentPath: "content.json", resourceRoot: "", revision: "fixture", content: content, resources: resources())
        await editor.open(SurfaceSnapshotSource(snapshot: snapshot))
        let host = NSHostingController(rootView: ObservedModelSurfaceFixture(editor: editor))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = host
        window.contentView?.layoutSubtreeIfNeeded()
        defer {
            editor.webView.release(); window.contentViewController = nil; window.close()
            defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory)
        }
        var initialWebView: WKWebView?
        for page in ["home", "works", "notes", "about", "solutions", "home"] {
            if page != editor.selectedPageID { await editor.selectPage(page) }
            try await waitFor { editor.webView.currentNonce == editor.preview?.nonce && (editor.webView.isReady || editor.webView.errorMessage != nil) }
            XCTAssertTrue(editor.webView.isReady, editor.webView.errorMessage ?? "The observed model did not render the selected page")
            let webView = try XCTUnwrap(window.contentView.flatMap { self.webView(in: $0) })
            if let initialWebView { XCTAssertTrue(webView === initialWebView) } else { initialWebView = webView }
            let value = try await webView.callAsyncJavaScript("return {page: document.querySelector('#site-content').dataset.page, title: document.querySelector('main h1').textContent};", arguments: [:], in: nil, contentWorld: .defaultClient)
            let result = try XCTUnwrap(value as? [String: Any])
            XCTAssertEqual(result["page"] as? String, page)
            let expectedTitle = page == "home" ? "首页标题" : editor.pages.first(where: { $0.id == page })?.label
            XCTAssertEqual(result["title"] as? String, expectedTitle, "A new renderID must never be paired with the previous page's preview")
        }
        XCTAssertNil(editor.error)
    }
}

@MainActor
private final class PreviewFixtureState: ObservableObject {
    @Published var preview: WebsitePreview
    @Published var renderID = UUID().uuidString
    init(_ preview: WebsitePreview) { self.preview = preview }
    func replace(_ preview: WebsitePreview) { self.preview = preview; renderID = UUID().uuidString }
}

@MainActor
private final class PreviewFailureRecorder { var messages: [String] = [] }

@MainActor
private struct PreviewFixtureView: View {
    @ObservedObject var state: PreviewFixtureState
    let controller: WebsiteWebViewController
    let errors: PreviewFailureRecorder
    var body: some View {
        WebsiteWebView(preview: state.preview, renderID: state.renderID, editing: true, controller: controller,
            onEdit: { _, _, _ in }, onNavigatePage: { _ in }, onError: { errors.messages.append($0) })
            .frame(width: 900, height: 640)
    }
}

@MainActor
private struct ObservedModelSurfaceFixture: View {
    @ObservedObject var editor: WebsiteEditorModel
    var body: some View {
        if editor.preview != nil { WebsiteSurfaceView(editor: editor, controller: editor.webView).frame(width: 900, height: 640) }
    }
}

private struct SurfaceSnapshotSource: WebsiteProjectSource {
    let snapshot: WebsiteSnapshot
    var location: WebsiteLocation { snapshot.location }
    func load() async throws -> WebsiteSnapshot { snapshot }
    func save(content: String, expectedRevision: String, message: String) async throws -> WebsiteSaveReceipt { throw WebsiteSourceError.notWritable }
}
