import SwiftUI
import WebKit
import AgentShelfWebsite
import UniformTypeIdentifiers

@MainActor
final class WebsiteWebViewController: ObservableObject {
    @Published private(set) var isReady = false
    @Published private(set) var isLoading = false
    @Published private(set) var loadingStartedAt: Date?
    @Published private(set) var progress: Double = 0
    @Published private(set) var phase = ""
    @Published private(set) var errorMessage: String?
    let renderTimeout: TimeInterval
    private weak var webView: WKWebView?
    private var preview: WebsitePreview?
    private var releaseResources: (() -> Void)?
    private var cancelNavigation: (() -> Void)?
    private var deadlineTask: Task<Void, Never>?

    init(renderTimeout: TimeInterval = 12) {
        self.renderTimeout = renderTimeout.isFinite ? max(0.05, min(30, renderTimeout)) : 12
    }

    var currentNonce: String? { preview?.nonce }

    func isCurrentPreview(_ preview: WebsitePreview) -> Bool {
        webView != nil && self.preview?.nonce == preview.nonce && self.preview?.pageID == preview.pageID
    }

    func resignEditingFocus() {
        guard let webView, let window = webView.window, let focus = window.firstResponder as? NSView,
              focus === webView || focus.isDescendant(of: webView) else { return }
        window.makeFirstResponder(nil)
    }

    func flush() async throws -> [WebsiteInlineEdit] {
        guard let webView, let preview, isReady else { throw WebsiteSourceError.missingResource }
        if !preview.editing { return [] }
        let result = try await webView.callAsyncJavaScript("""
            if (!window.__agentShelfEditor) throw new Error('Editor not ready');
            const edits=window.__agentShelfEditor===window.__agentShelfUniversalEditor
              ? window.__agentShelfUniversalEditor.collect(true) : window.__agentShelfEditor.collect();
            if (window.__agentShelfUniversalEditor && window.__agentShelfUniversalEditor!==window.__agentShelfEditor)
              edits.push(...window.__agentShelfUniversalEditor.collect(true));
            return Array.from(new Map(edits.map(edit=>[edit.id,edit])).values());
            """, arguments: [:], in: nil, contentWorld: .defaultClient)
        guard self.webView === webView, isReady, self.preview?.nonce == preview.nonce,
              let values = result as? [[String: Any]], values.count <= preview.editableFieldIDs.count else { throw WebsiteSourceError.changed }
        return try values.map { value in
            guard let id = value["id"] as? String, let text = value["value"] as? String, let nonce = value["nonce"] as? String else { throw WebsiteSourceError.invalidContent }
            return try preview.validatedEdit(id: id, value: text, nonce: nonce)
        }
    }

    func deliverUniversalAsset(requestID: String, asset: UniversalWebsiteAsset, dataURL: String, nonce: String) async throws {
        guard let webView, preview?.nonce == nonce, isReady else { throw WebsiteSourceError.changed }
        let encoded = try JSONEncoder().encode(asset)
        let descriptor = try JSONSerialization.jsonObject(with: encoded)
        _ = try await webView.callAsyncJavaScript("return window.__agentShelfUniversalEditor?.receiveAsset(requestID, descriptor, dataURL);",
            arguments: ["requestID": requestID, "descriptor": descriptor, "dataURL": dataURL], in: nil, contentWorld: .defaultClient)
        guard self.webView === webView, preview?.nonce == nonce else { throw WebsiteSourceError.changed }
    }

    func rejectUniversalAsset(requestID: String, message: String, nonce: String) async {
        guard let webView, preview?.nonce == nonce else { return }
        _ = try? await webView.callAsyncJavaScript("return window.__agentShelfUniversalEditor?.receiveAssetFailure(requestID, message);",
            arguments: ["requestID": requestID, "message": message], in: nil, contentWorld: .defaultClient)
    }

    func release() {
        deadlineTask?.cancel(); deadlineTask = nil
        let previous = webView, cleanup = releaseResources
        webView = nil; preview = nil; releaseResources = nil; cancelNavigation = nil
        isReady = false; isLoading = false; loadingStartedAt = nil; progress = 0; errorMessage = nil
        cleanup?()
        previous?.stopLoading()
    }

    fileprivate func attach(_ webView: WKWebView, preview: WebsitePreview,
                            release: @escaping () -> Void, cancel: @escaping () -> Void,
                            onTimeout: @escaping (String) -> Void) {
        deadlineTask?.cancel()
        self.webView = webView; self.preview = preview; releaseResources = release; cancelNavigation = cancel
        isReady = false; isLoading = true; loadingStartedAt = Date(); progress = 0
        phase = "正在载入网页资源"; errorMessage = nil
        let nonce = preview.nonce
        deadlineTask = Task { [weak self, weak webView] in
            do { try await Task.sleep(for: .seconds(self?.renderTimeout ?? 12)) }
            catch { return }
            guard let self, let webView, matches(webView, nonce: nonce), isLoading else { return }
            let message = "\(phase)超时（最长 \(Int(ceil(renderTimeout))) 秒）。可重试呈现，已有草稿仍保留。"
            fail(webView, nonce: nonce, message: message)
            cancelNavigation?()
            onTimeout(message)
        }
    }
    fileprivate func matches(_ webView: WKWebView, nonce: String) -> Bool { self.webView === webView && preview?.nonce == nonce }
    fileprivate func update(_ webView: WKWebView, nonce: String, phase: String? = nil, progress: Double? = nil) {
        guard matches(webView, nonce: nonce), isLoading else { return }
        if let phase { self.phase = phase }
        if let progress { self.progress = max(self.progress, min(0.95, max(0, progress))) }
    }
    fileprivate func ready(_ webView: WKWebView, nonce: String) {
        guard matches(webView, nonce: nonce), isLoading else { return }
        deadlineTask?.cancel(); deadlineTask = nil
        isReady = true; isLoading = false; loadingStartedAt = nil; progress = 1; phase = "网页已就绪"; errorMessage = nil
    }
    fileprivate func fail(_ webView: WKWebView, nonce: String, message: String) {
        guard matches(webView, nonce: nonce) else { return }
        deadlineTask?.cancel(); deadlineTask = nil
        isReady = false; isLoading = false; errorMessage = message
    }
    fileprivate func detach(_ webView: WKWebView) { if self.webView === webView { release() } }
}

@MainActor
struct WebsiteWebView: NSViewRepresentable {
    let preview: WebsitePreview
    let renderID: String
    let editing: Bool
    let controller: WebsiteWebViewController
    let onEdit: (String, String, String) -> Void
    let onNavigatePage: (String) -> Void
    let onError: (String) -> Void
    var onAsset: (String, String, String) -> Void = { _, _, _ in }
    var onUniversalRoute: (String, String) -> Void = { _, _ in }
    var onUniversalStatus: (Int, String) -> Void = { _, _ in }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(context.coordinator.resources, forURLScheme: WebsitePreviewBuilder.scheme)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let proxy = WeakWebsiteMessageHandler(context.coordinator)
        configuration.userContentController.add(proxy, contentWorld: .defaultClient, name: "agentShelfEditor")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = false
        context.coordinator.webView = view
        context.coordinator.scheduleLoad(self)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        // Per-keystroke model changes deliberately preserve the web document and caret.
        if context.coordinator.renderID != renderID || !controller.isCurrentPreview(preview) { context.coordinator.scheduleLoad(self) }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.invalidateNavigation()
        view.navigationDelegate = nil; view.uiDelegate = nil
        view.stopLoading()
        view.configuration.userContentController.removeAllUserScripts()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "agentShelfEditor", contentWorld: .defaultClient)
        coordinator.clearResources()
        coordinator.parent.controller.detach(view)
        coordinator.webView = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var parent: WebsiteWebView
        var renderID: String?
        fileprivate let resources = WebsiteResourceHandler()
        weak var webView: WKWebView?
        private var activePreview: WebsitePreview?
        private var initialNavigationPending = false
        private var expectedNavigation: WKNavigation?
        private var renderAttempt = UUID()
        private var renderNamespace = ""
        private var renderHost = WebsitePreviewBuilder.host
        private var readinessTask: Task<Void, Never>?
        private var progressObservation: NSKeyValueObservation?
        private var pendingLoadTask: Task<Void, Never>?
        private var pendingRenderID: String?
        private var pendingNonce: String?
        private var pendingRequest = UUID()

        init(parent: WebsiteWebView) { self.parent = parent }

        func scheduleLoad(_ parent: WebsiteWebView) {
            self.parent = parent
            if pendingRenderID == parent.renderID, pendingNonce == parent.preview.nonce { return }
            invalidateNavigation()
            let request = UUID()
            pendingRequest = request; pendingRenderID = parent.renderID; pendingNonce = parent.preview.nonce
            // NSViewRepresentable make/update executes inside SwiftUI's update
            // transaction. Publish lifecycle state only after that transaction.
            pendingLoadTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, !Task.isCancelled, pendingRequest == request else { return }
                pendingLoadTask = nil; pendingRenderID = nil; pendingNonce = nil
                load(parent)
            }
        }

        func load(_ parent: WebsiteWebView) {
            guard let webView else { return }
            parent.controller.resignEditingFocus()
            invalidateNavigation()
            webView.stopLoading()
            self.parent = parent; renderID = parent.renderID; activePreview = parent.preview
            let attempt = renderAttempt, nonce = parent.preview.nonce
            renderNamespace = parent.preview.isUniversal ? "" : attempt.uuidString
            renderHost = parent.preview.isUniversal ? "r" + attempt.uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ".preview" : WebsitePreviewBuilder.host
            let baseURL = parent.preview.isUniversal ? URL(string: "\(WebsitePreviewBuilder.scheme)://\(renderHost)/")! : WebsitePreviewBuilder.baseURL.appendingPathComponent(renderNamespace, isDirectory: true)
            var scopedResources = parent.preview.resources
            var scopedHTML = parent.preview.html.replacingOccurrences(of: "<base href=\"\(WebsitePreviewBuilder.baseURL.absoluteString)\">",
                with: "<base href=\"\(baseURL.absoluteString)\">")
            let directory = (parent.preview.entryPath as NSString).deletingLastPathComponent
            let originalBase = directory.isEmpty ? WebsitePreviewBuilder.baseURL : WebsitePreviewBuilder.baseURL.appendingPathComponent(directory, isDirectory: true)
            let scopedBase = directory.isEmpty ? baseURL : baseURL.appendingPathComponent(directory, isDirectory: true)
            scopedHTML = scopedHTML.replacingOccurrences(of: "<base data-agentshelf-preview href=\"\(originalBase.absoluteString)\">",
                with: "<base data-agentshelf-preview href=\"\(scopedBase.absoluteString)\">")
            scopedResources[parent.preview.entryPath] = Data(scopedHTML.utf8)
            let missingResource: @Sendable (String) -> Void = { [weak self] path in
                Task { @MainActor in
                    guard let self, attempt == self.renderAttempt, let webView = self.webView,
                          ["html", "htm", "js", "mjs", "css"].contains((path as NSString).pathExtension.lowercased()) else { return }
                    self.fail(webView, nonce: nonce, message: "读取网页资源失败：\(path)。请重新读取网站后重试。")
                }
            }
            resources.replace(scopedResources, nonce: nonce, namespace: renderNamespace, allowRootPaths: parent.preview.isUniversal,
                expectedHost: renderHost, routes: parent.preview.pageEntries, failure: missingResource)
            let scripts = webView.configuration.userContentController
            scripts.removeAllUserScripts()
            scripts.addUserScript(WKUserScript(source: parent.preview.bridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            parent.controller.attach(webView, preview: parent.preview,
                release: { [weak self] in self?.clearResources() },
                cancel: { [weak self, weak webView] in self?.invalidateNavigation(); webView?.stopLoading() },
                onTimeout: { [weak self] message in self?.parent.onError(message) })
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self, weak webView] _, change in
                let value = change.newValue ?? 0
                Task { @MainActor in
                    guard let self, let webView, attempt == self.renderAttempt else { return }
                    parent.controller.update(webView, nonce: nonce, progress: value)
                }
            }
            initialNavigationPending = true
            let entryURL = parent.preview.isUniversal ? URL(string: parent.preview.pagePaths[parent.preview.pageID] ?? "/", relativeTo: baseURL)!.absoluteURL : baseURL.appendingPathComponent(parent.preview.entryPath)
            var components = URLComponents(url: entryURL, resolvingAgainstBaseURL: false)!
            if !parent.preview.isUniversal { components.queryItems = [URLQueryItem(name: "render", value: nonce)] }
            expectedNavigation = webView.load(URLRequest(url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData))
            if expectedNavigation == nil { fail(webView, nonce: nonce, message: "无法开始载入网页，请重试。") }
        }

        func invalidateNavigation() {
            renderAttempt = UUID(); expectedNavigation = nil; initialNavigationPending = false
            pendingLoadTask?.cancel(); pendingLoadTask = nil
            pendingRenderID = nil; pendingNonce = nil; pendingRequest = UUID()
            readinessTask?.cancel(); readinessTask = nil
            progressObservation?.invalidate(); progressObservation = nil
        }

        func clearResources() {
            invalidateNavigation()
            resources.replace([:]); activePreview = nil
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.webView === webView, let preview = activePreview,
                  let body = message.body as? [String: Any],
                  let nonce = body["nonce"] as? String, nonce == preview.nonce else { return }
            if body["kind"] as? String == "universalRoute", preview.isUniversal,
               let path = body["path"] as? String, path.utf8.count <= 2_048 {
                parent.onUniversalRoute(path, nonce); return
            }
            if body["kind"] as? String == "universalStatus", let count = body["count"] as? Int, count > 0 {
                parent.onUniversalStatus(min(count, 2_048), nonce); return
            }
            if body["kind"] as? String == "universalStatus", body["count"] as? Int == 0 { parent.onUniversalStatus(0, nonce); return }
            guard preview.editing, parent.editing else { return }
            if body["kind"] as? String == "universalAsset", WebsiteEditorCapabilities.images,
               let requestID = body["requestID"] as? String, UUID(uuidString: requestID) != nil,
               let dataURL = body["dataURL"] as? String, dataURL.utf8.count <= 7 * 1_024 * 1_024 {
                parent.onAsset(dataURL, requestID, nonce); return
            }
            if body["kind"] as? String == "limit" { parent.onError("单段文字超过编辑大小限制，已保留上一次有效内容。"); return }
            guard let id = body["id"] as? String, let value = body["value"] as? String,
                  (try? preview.validatedEdit(id: id, value: value, nonce: nonce)) != nil else { return }
            parent.onEdit(id, value, nonce)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, let preview = activePreview,
                  url.scheme == WebsitePreviewBuilder.scheme, url.host == renderHost,
                  url.user == nil, url.password == nil, url.port == nil else {
                decisionHandler(.cancel)
                if action.navigationType == .linkActivated { parent.onError("网页预览中的外部链接已拦截。"); }
                return
            }
            if initialNavigationPending, action.navigationType == .other, resources.path(for: url) == preview.entryPath {
                initialNavigationPending = false
                decisionHandler(.allow); return
            }
            if preview.isUniversal, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let route = parts.path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "") + (parts.percentEncodedFragment.map { "#" + $0 } ?? "")
                if resources.path(for: url) == preview.entryPath, url.fragment != nil, parts.query == nil {
                    decisionHandler(.allow); return
                }
                decisionHandler(.cancel)
                if let page = preview.pageEntries[route], preview.resources[page] != nil { parent.onNavigatePage(route) }
                else if preview.pageEntries[parts.path] != nil || (parts.path as NSString).pathExtension.isEmpty {
                    parent.onUniversalRoute(route, preview.nonce)
                } else if action.navigationType == .linkActivated { parent.onError("这个链接不在已加载的网站页面中，请重新读取来源后核对。") }
                return
            }
            let absolutePath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let prefix = renderNamespace + "/"
            guard preview.isUniversal || absolutePath == renderNamespace || absolutePath.hasPrefix(prefix) else { decisionHandler(.cancel); return }
            let path = absolutePath == renderNamespace ? "" : (absolutePath.hasPrefix(prefix) ? String(absolutePath.dropFirst(prefix.count)) : absolutePath)
            let page = preview.pagePaths.first { _, value in value.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == path }?.key
                ?? preview.pagePaths.first { key, value in key == "works" && path.hasPrefix(value.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/") }?.key
            decisionHandler(.cancel)
            if let page { parent.onNavigatePage(page) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let navigation, let expectedNavigation, navigation === expectedNavigation,
                  let preview = activePreview else { return }
            let attempt = renderAttempt
            parent.controller.update(webView, nonce: preview.nonce, phase: "正在检查网页内容与布局", progress: 0.95)
            readinessTask?.cancel()
            readinessTask = Task { [weak self, weak webView] in
                guard let self, let webView else { return }
                do {
                    while !Task.isCancelled {
                        let value: Any?
                        do {
                            value = try await webView.callAsyncJavaScript(preview.isUniversal ? Self.universalReadinessScript : Self.readinessScript,
                                arguments: ["expectedPage": preview.pageID], in: nil, contentWorld: .defaultClient)
                        } catch {
                            let detail = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
                            if preview.isUniversal, detail.contains("InvalidTransition"), parent.controller.isLoading {
                                try await Task.sleep(for: .milliseconds(50))
                                continue
                            }
                            throw error
                        }
                        try Task.checkCancellation()
                        guard attempt == self.renderAttempt, self.webView === webView,
                              parent.controller.matches(webView, nonce: preview.nonce), parent.controller.isLoading else { return }
                        if let status = value as? [String: Any] {
                            if status["failed"] as? Bool == true {
                                fail(webView, nonce: preview.nonce, message: "网页脚本未能生成页面内容，请重新读取网站并重试。")
                                return
                            }
                            if status["ready"] as? Bool == true {
                                parent.controller.ready(webView, nonce: preview.nonce)
                                return
                            }
                            parent.controller.update(webView, nonce: preview.nonce, phase: status["phase"] as? String)
                        }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                } catch is CancellationError { }
                catch {
                    guard attempt == self.renderAttempt, !Self.isCancellation(error) else { return }
                    fail(webView, nonce: preview.nonce, message: "确认网页脚本和布局时失败，请重试呈现。（代码 \((error as NSError).code)）")
                }
            }
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            navigationFailed(webView, navigation: navigation, error: error, phase: "载入网页")
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            navigationFailed(webView, navigation: navigation, error: error, phase: "读取网页资源")
        }
        private func navigationFailed(_ webView: WKWebView, navigation: WKNavigation?, error: Error, phase: String) {
            guard let navigation, let expectedNavigation, navigation === expectedNavigation,
                  let preview = activePreview, !Self.isCancellation(error) else { return }
            fail(webView, nonce: preview.nonce, message: "\(phase)失败，请重试。（代码 \((error as NSError).code)）")
        }
        private static func isCancellation(_ error: Error) -> Bool {
            let value = error as NSError
            return value.domain == NSURLErrorDomain && value.code == NSURLErrorCancelled
        }
        private func fail(_ webView: WKWebView, nonce: String, message: String) {
            guard parent.controller.matches(webView, nonce: nonce) else { return }
            parent.controller.fail(webView, nonce: nonce, message: message)
            invalidateNavigation()
            webView.stopLoading()
            parent.onError(message)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let preview = activePreview, self.webView === webView else { return }
            fail(webView, nonce: preview.nonce, message: "网页进程已停止，草稿仍保留。请重试呈现。")
        }

        private static let readinessScript = #"""
        if (document.readyState !== 'complete') return {ready:false, phase:'正在载入网页资源'};
        if (document.fonts && document.fonts.ready) await document.fonts.ready;
        const main = document.querySelector('main');
        if (!main || !main.children.length || !main.textContent.trim()) return {ready:false, phase:'正在等待网页内容生成'};
        if (main.children.length === 1 && main.querySelector('.no-entries') && main.textContent.includes('内容暂时无法加载')) return {failed:true};
        const content = document.querySelector('#site-content');
        if (!content || content.dataset.page !== expectedPage) return {ready:false, phase:'正在核对当前页面'};
        if (!window.__agentShelfEditor || typeof window.__agentShelfEditor.collect !== 'function') return {ready:false, phase:'正在准备文字编辑器'};
        await Promise.race([
          new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))),
          new Promise(resolve => setTimeout(resolve, 100))
        ]);
        const rect = main.getBoundingClientRect();
        return {ready: rect.width > 0, phase:'正在完成网页布局'};
        """#
        private static let universalReadinessScript = #"""
        if (document.readyState!=='complete') return {ready:false,phase:'正在载入网页资源'};
        if (document.fonts && document.fonts.ready) await document.fonts.ready;
        if (!document.body || !window.__agentShelfUniversalEditor) return {ready:false,phase:'正在准备通用编辑器'};
        const walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);
        let node, visible=false;
        while ((node=walker.nextNode())) {
          const parent=node.parentElement;
          if (!node.nodeValue.trim() || !parent || parent.closest('script,style,template,[data-agentshelf-editor-ui]')) continue;
          if (parent.getClientRects().length) {visible=true;break;}
        }
        if (!visible) visible=Array.from(document.querySelectorAll('img,svg,canvas,video')).some(el=>el.getBoundingClientRect().width>0);
        // A deliberately empty static page is a valid canvas. Script-driven
        // shells still wait for their actual content, preventing a blank first
        // frame from being reported as ready before a renderer has finished.
        const hasRenderer=Array.from(document.scripts).some(script=>{
          const type=(script.getAttribute('type')||'').trim().toLowerCase();
          // https://mimesniff.spec.whatwg.org/#javascript-mime-type
          return !type || type==='module' || /^(?:application\/(?:x-)?(?:java|ecma)script|text\/(?:(?:x-)?(?:java|ecma)script|javascript1\.[0-5]|jscript|livescript))$/.test(type);
        });
        if (!visible && hasRenderer) return {ready:false,phase:'正在等待网页内容生成'};
        await Promise.race([new Promise(resolve=>requestAnimationFrame(()=>requestAnimationFrame(resolve))),new Promise(resolve=>setTimeout(resolve,100))]);
        return {ready:true,phase:'网页已就绪'};
        """#
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
            guard frame.isMainFrame, WebsiteEditorCapabilities.images, parent.editing,
                  let preview = activePreview, preview.editing, preview.hasUniversalEditor,
                  let window = webView.window else { completionHandler(nil); return }
            let panel = NSOpenPanel()
            panel.title = "替换图片"
            panel.allowedContentTypes = [.png, .jpeg, .webP]
            panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
            let nonce = preview.nonce
            panel.beginSheetModal(for: window) { [weak self] response in
                guard response == .OK, self?.activePreview?.nonce == nonce else { completionHandler(nil); return }
                completionHandler(panel.urls)
            }
        }
    }
}

private final class WeakWebsiteMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?
    init(_ target: any WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

private final class WebsiteResourceHandler: NSObject, WKURLSchemeHandler {
    private let lock = NSLock()
    private var resources: [String: Data] = [:]
    private var nonce: String?
    private var namespace = ""
    private var allowRootPaths = false
    private var expectedHost = WebsitePreviewBuilder.host
    private var routes: [String: String] = [:]
    private var failureHandler: (@Sendable (String) -> Void)?
    func replace(_ resources: [String: Data], nonce: String? = nil, namespace: String = "", allowRootPaths: Bool = false,
                 expectedHost: String = WebsitePreviewBuilder.host, routes: [String: String] = [:], failure: (@Sendable (String) -> Void)? = nil) {
        lock.lock()
        self.resources = resources; self.nonce = nonce; self.namespace = namespace; self.allowRootPaths = allowRootPaths; failureHandler = failure
        self.expectedHost = expectedHost; self.routes = routes
        lock.unlock()
    }
    func path(for url: URL) -> String? {
        lock.lock(); defer { lock.unlock() }
        return resolvedPath(for: url)
    }
    private func resolvedPath(for url: URL) -> String? {
        guard url.scheme == WebsitePreviewBuilder.scheme, url.host == expectedHost,
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        if allowRootPaths {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
            let route = parts.path + (parts.percentEncodedQuery.map { "?" + $0 } ?? "") + (parts.percentEncodedFragment.map { "#" + $0 } ?? "")
            if let entry = routes[route] ?? routes[parts.path] { return entry }
        }
        guard let fullPath = WebsitePreviewBuilder.resourcePath(for: url, expectedHost: expectedHost) else { return nil }
        let prefix = namespace.isEmpty ? "" : namespace + "/"
        if fullPath.hasPrefix(prefix), !prefix.isEmpty { return String(fullPath.dropFirst(prefix.count)) }
        if allowRootPaths {
            if resources[fullPath] != nil { return fullPath }
            let parts = fullPath.split(separator: "/")
            if parts.count > 1 {
                let relative = parts.dropFirst().joined(separator: "/")
                if resources[relative] != nil { return relative }
            }
            return fullPath
        }
        return nil
    }
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { task.didFailWithError(URLError(.cancelled)); return }
        lock.lock()
        guard let path = resolvedPath(for: url) else { lock.unlock(); task.didFailWithError(URLError(.cancelled)); return }
        let data = resources[path], currentNonce = nonce, failure = failureHandler
        lock.unlock()
        guard ["GET", "HEAD"].contains(task.request.httpMethod ?? "GET") else { task.didFailWithError(WebsiteSourceError.notWritable); return }
        let documentURL = path == "index.html" ? url : task.request.mainDocumentURL
        let requestNonce = documentURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "render" })?.value }
        if let requestNonce, requestNonce != currentNonce { task.didFailWithError(URLError(.cancelled)); return }
        guard let data else { failure?(path); task.didFailWithError(WebsiteSourceError.missingResource); return }
        let mime: [String: String] = ["html": "text/html", "htm": "text/html", "css": "text/css", "js": "text/javascript", "mjs": "text/javascript", "json": "application/json", "txt": "text/plain", "svg": "image/svg+xml", "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp", "gif": "image/gif", "ico": "image/x-icon", "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf"]
        let type = mime[(path as NSString).pathExtension.lowercased()] ?? "application/octet-stream"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": type + ((type.hasPrefix("text/") || type == "application/json" || type == "image/svg+xml") ? "; charset=utf-8" : ""),
            "Content-Length": String(data.count), "Cache-Control": "no-store, max-age=0"
        ])!
        task.didReceive(response)
        if task.request.httpMethod != "HEAD" { task.didReceive(data) }
        task.didFinish()
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { /* Responses are synchronous, with no surviving I/O. */ }
}
