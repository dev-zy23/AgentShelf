import AppKit
import Combine
import WebKit

/// Presentation of the existing canvas in its existing window. The controller
/// never replaces the window delegate or creates a second web view.
@MainActor
final class WebsiteFullscreenController: ObservableObject {
    @Published private(set) var isPresented = false
    @Published private(set) var isTransitioning = false
    @Published private(set) var errorMessage: String?
    private(set) weak var window: NSWindow?
    private var enteredNativeFullscreen = false
    private var observers: [NSObjectProtocol] = []
    private var escapeMonitor: Any?
    private var sidebarStates: [SidebarState] = []
    private var applyingSidebarState = false

    private final class SidebarState {
        weak var item: NSSplitViewItem?
        let wasCollapsed: Bool
        let couldCollapse: Bool
        let couldCollapseOnResize: Bool
        init(_ item: NSSplitViewItem) {
            self.item = item; wasCollapsed = item.isCollapsed
            couldCollapse = item.canCollapse; couldCollapseOnResize = item.canCollapseFromWindowResize
        }
    }

    func attach(_ window: NSWindow) {
        guard self.window !== window else { scheduleSidebarCollapse(); return }
        detach()
        self.window = window
        window.collectionBehavior.insert(.fullScreenPrimary)
        observe(NSWindow.willEnterFullScreenNotification, window: window) { controller in controller.isTransitioning = true }
        observe(NSWindow.didEnterFullScreenNotification, window: window) { controller in
            controller.isTransitioning = false
            controller.scheduleSidebarCollapse()
        }
        observe(NSWindow.willExitFullScreenNotification, window: window) { controller in controller.isTransitioning = true }
        observe(NSWindow.didExitFullScreenNotification, window: window) { controller in
            controller.isPresented = false
            controller.isTransitioning = false
            controller.enteredNativeFullscreen = false
            controller.restoreSidebars()
        }
        observe(NSWindow.didResizeNotification, window: window) { controller in controller.scheduleSidebarCollapse() }
        observe(NSWindow.didUpdateNotification, window: window) { controller in controller.enforceSidebarCollapse() }
        observe(NSWindow.willCloseNotification, window: window) { controller in controller.detach() }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self else { return false }
                return self.handleEscape(event) == nil
            }
            return consumed ? nil : event
        }
    }

    func enter() {
        guard !isPresented, !isTransitioning else { return }
        guard let window else { errorMessage = "主窗口尚未准备好，请稍后再试。"; return }
        guard canChangePresentation(window) else { return }
        errorMessage = nil
        isPresented = true
        collapseSidebars()
        scheduleSidebarCollapse()
        if window.styleMask.contains(.fullScreen) {
            // The user already placed this window in a native full-screen Space.
            // Leaving the canvas presentation must preserve that choice.
            enteredNativeFullscreen = false
            return
        }
        enteredNativeFullscreen = true
        isTransitioning = true
        window.toggleFullScreen(nil)
    }

    func exit() {
        guard isPresented, !isTransitioning else { return }
        guard let window else { detach(); return }
        guard canChangePresentation(window) else { return }
        errorMessage = nil
        if enteredNativeFullscreen, window.styleMask.contains(.fullScreen) {
            isTransitioning = true
            window.toggleFullScreen(nil)
        } else {
            isPresented = false
            enteredNativeFullscreen = false
            restoreSidebars()
        }
    }

    func toggle() { if isPresented { exit() } else { enter() } }

    /// Called by the existing guard delegate, which also forwards the callback to
    /// SwiftUI's original delegate. AppKit has no failure notification equivalents.
    func nativeEntryFailed(_ window: NSWindow) {
        guard self.window === window else { return }
        isPresented = false; isTransitioning = false; enteredNativeFullscreen = false
        restoreSidebars()
        errorMessage = "暂时无法进入全屏，请稍后重试。"
    }

    func nativeExitFailed(_ window: NSWindow) {
        guard self.window === window else { return }
        isTransitioning = false
        if !window.styleMask.contains(.fullScreen) {
            isPresented = false; enteredNativeFullscreen = false
            restoreSidebars()
            // Escape can already have completed the native exit before AppKit
            // reports a superseded request. The visible outcome is successful.
            return
        }
        errorMessage = "暂时无法退出全屏，请稍后重试。"
    }

    func handleEscape(_ event: NSEvent) -> NSEvent? {
        guard isPresented, event.keyCode == 53, let window, event.window === window,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock).isEmpty,
              window.attachedSheet == nil, NSApp?.modalWindow == nil else { return event }
        if let input = window.firstResponder as? NSTextInputClient, input.hasMarkedText() { return event }
        if !isTransitioning { exit() }
        // Consume only this canvas's unmodified Escape, including repeat presses
        // during animation, so AppKit cannot start a duplicate native transition.
        return nil
    }

    private func scheduleSidebarCollapse() {
        guard isPresented else { return }
        Task { @MainActor [weak self] in
            guard let self, isPresented else { return }
            collapseSidebars()
        }
    }

    private func collapseSidebars() {
        guard isPresented, let window, !applyingSidebarState else { return }
        var controllers: [NSSplitViewController] = [], seen = Set<ObjectIdentifier>()
        func add(_ controller: NSSplitViewController) {
            if seen.insert(ObjectIdentifier(controller)).inserted { controllers.append(controller) }
        }
        func visitController(_ controller: NSViewController) {
            if let split = controller as? NSSplitViewController { add(split) }
            for child in controller.children { visitController(child) }
        }
        func visitView(_ view: NSView) {
            if let split = view as? NSSplitView {
                if let controller = split.delegate as? NSSplitViewController { add(controller) }
                if let controller = split.nextResponder as? NSSplitViewController, controller.splitView === split { add(controller) }
            }
            for child in view.subviews { visitView(child) }
        }
        if let root = window.contentViewController { visitController(root) }
        if let root = window.contentView { visitView(root) }
        func containsWebView(_ view: NSView) -> Bool {
            view is WKWebView || view.subviews.contains(where: containsWebView)
        }
        for controller in controllers where controller.splitView.isVertical {
            let items = controller.splitViewItems
            guard items.count >= 2, let detail = items.last, containsWebView(detail.viewController.view),
                  items.dropLast().allSatisfy({ !containsWebView($0.viewController.view) }) else { continue }
            for item in items.dropLast() where !sidebarStates.contains(where: { $0.item === item }) {
                sidebarStates.append(SidebarState(item))
            }
        }
        enforceSidebarCollapse()
    }

    private func enforceSidebarCollapse() {
        guard isPresented, !applyingSidebarState else { return }
        applyingSidebarState = true
        defer { applyingSidebarState = false }
        for state in sidebarStates {
            guard let item = state.item else { continue }
            if !item.canCollapse { item.canCollapse = true }
            if !item.isCollapsed { item.isCollapsed = true }
        }
    }

    private func restoreSidebars() {
        applyingSidebarState = true
        defer { sidebarStates.removeAll(); applyingSidebarState = false }
        for state in sidebarStates {
            guard let item = state.item else { continue }
            item.isCollapsed = state.wasCollapsed
            item.canCollapse = state.couldCollapse
            item.canCollapseFromWindowResize = state.couldCollapseOnResize
        }
    }

    private func canChangePresentation(_ window: NSWindow) -> Bool {
        guard window.attachedSheet == nil, NSApp?.modalWindow == nil else {
            errorMessage = "请先关闭当前对话框，再切换网页全屏。"
            return false
        }
        return true
    }

    private func observe(_ name: NSNotification.Name, window: NSWindow,
                         action: @escaping @MainActor (WebsiteFullscreenController) -> Void) {
        let observer = NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.window === window else { return }
                action(self)
            }
        }
        observers.append(observer)
    }

    private func detach() {
        restoreSidebars()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        window = nil; enteredNativeFullscreen = false
        isPresented = false; isTransitioning = false; errorMessage = nil
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }
}
