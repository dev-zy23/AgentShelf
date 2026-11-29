import AppKit
import SwiftUI
import Carbon

@MainActor
final class AppCoordinator: NSObject, NSWindowDelegate {
    static let shared = AppCoordinator()
    weak var model: AppModel?
    var openMain: (() -> Void)?
    private var panel: NSPanel?
    private var captureSession: CaptureSession?
    var captureHasContent: Bool { captureSession?.hasUnsavedContent ?? false }
    var captureSaving: Bool { captureSession?.saving ?? false }
    var mainHasChanges = false
    var discardMainDraft: (() -> Void)?
    private var mainGuard: MainWindowDelegate?

    func protectMainWindow(_ window: NSWindow, fullscreen: WebsiteFullscreenController) {
        fullscreen.attach(window)
        if let existing = window.delegate as? MainWindowDelegate {
            existing.fullscreen = fullscreen
            mainGuard = existing
            return
        }
        let delegate = MainWindowDelegate(original: window.delegate, fullscreen: fullscreen)
        mainGuard = delegate
        window.delegate = delegate
    }

    func confirmDiscardMainDraft() -> Bool {
        guard mainHasChanges else { return true }
        guard confirmDiscard("原文有未保存的修改", detail: "放弃修改后关闭窗口？") else { return false }
        discardMainDraft?()
        mainHasChanges = false
        return true
    }

    func confirmDiscard(_ title: String, detail: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title; alert.informativeText = detail
        alert.addButton(withTitle: "继续编辑"); alert.addButton(withTitle: "放弃修改")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func confirmTermination() -> Bool {
        if captureSaving { return false }
        if let panel, panel.isVisible, captureHasContent {
            panel.makeKeyAndOrderFront(nil)
            guard confirmDiscard("保存面板中有未保存的内容", detail: "放弃内容并退出？") else { return false }
        }
        return confirmDiscardMainDraft()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel else { return true }
        guard !captureSaving else { return false }
        return !captureHasContent || confirmDiscard("有未保存的收藏内容", detail: "放弃保存面板中的内容？")
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        captureSession = nil
        panel = nil
    }

    func captureClipboard() {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        if let panel, panel.isVisible, let session = captureSession {
            // After "save and continue", fill the now-empty body. If this is an
            // append panel, retain that exact record instead of creating a note.
            session.receiveClipboard(text)
            bringCaptureForward(panel)
        } else { showCapture(text: text) }
    }

    func showCapture(text: String, suggestedTitle: String = "", appendTo: String? = nil) {
        guard let model else { return }
        if let panel, panel.isVisible, let session = captureSession {
            bringCaptureForward(panel)
            switch session.reuseDecision(text: text, title: suggestedTitle, appendTo: appendTo) {
            case .keep: return
            case .replace: break
            case .confirmReplacement:
                let action = appendTo == nil ? "新收藏" : "所选记录的追加面板"
                guard confirmDiscard("保存面板中有未保存的内容", detail: "放弃当前内容并打开\(action)？") else { return }
            }
            configureCapture(panel, model: model, text: text, title: suggestedTitle, appendTo: appendTo)
            return
        }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        configureCapture(panel, model: model, text: text, title: suggestedTitle, appendTo: appendTo)
        panel.minSize = NSSize(width: 620, height: 440)
        self.panel = panel
        panel.center()
        bringCaptureForward(panel)
    }

    private func configureCapture(_ panel: NSPanel, model: AppModel, text: String, title: String, appendTo: String?) {
        let appendTitle = appendTo.flatMap { id in
            model.current?.id == id ? model.current?.title : model.notes.first(where: { $0.id == id })?.title
        }
        let session = CaptureSession(text: text, title: title, appendTo: appendTo, appendTitle: appendTitle)
        captureSession = session
        panel.title = appendTo == nil ? "新收藏" : "追加内容"
        panel.contentView = NSHostingView(rootView: CaptureView(model: model, session: session, close: { [weak panel] in panel?.close() }))
    }

    private func bringCaptureForward(_ panel: NSPanel) {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
}

@MainActor
final class ShelfAppDelegate: NSObject, NSApplicationDelegate {
    private var hotkey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in AppCoordinator.shared.captureClipboard() }
            return noErr
        }, 1, &eventType, nil, &handler)
        let identifier = EventHotKeyID(signature: OSType(0x41534846), id: 1)
        let result = RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(controlKey | optionKey), identifier, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotkey)
        AppCoordinator.shared.model?.hotkeyMessage = result == noErr ? "全局快捷键 ⌃⌥S 已就绪" : "快捷键 ⌃⌥S 注册失败（\(result)），请使用菜单栏保存。"
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard AppCoordinator.shared.confirmTermination() else { return .terminateCancel }
        guard let browser = AppCoordinator.shared.model?.githubBrowser else { return .terminateNow }
        Task {
            do { try await AppCoordinator.shared.model?.websiteEditor.prepareForTermination() }
            catch {
                AppCoordinator.shared.model?.errorMessage = error.localizedDescription
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            await browser.prepareForTermination()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppCoordinator.shared.openMain?()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let hotkey { UnregisterEventHotKey(hotkey) }
        if let handler { RemoveEventHandler(handler) }
    }

    @objc func saveSelection(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = pasteboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error.pointee = "没有收到选中的纯文本。"
            return
        }
        AppCoordinator.shared.showCapture(text: text)
    }
}

@MainActor
private final class MainWindowDelegate: NSObject, NSWindowDelegate {
    weak var original: NSWindowDelegate?
    weak var fullscreen: WebsiteFullscreenController?
    private var completingClose = false
    private var closeInProgress = false
    init(original: NSWindowDelegate?, fullscreen: WebsiteFullscreenController) { self.original = original; self.fullscreen = fullscreen }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard AppCoordinator.shared.confirmDiscardMainDraft() else { return false }
        if completingClose {
            completingClose = false
            return original?.windowShouldClose?(sender) ?? true
        }
        if closeInProgress { return false }
        if let editor = AppCoordinator.shared.model?.websiteEditor, editor.document != nil {
            closeInProgress = true
            Task { [weak self, weak sender] in
                guard let self, let sender else { return }
                defer { closeInProgress = false }
                if await editor.preserveForSourceChange() {
                    completingClose = true
                    sender.performClose(nil)
                } else {
                    AppCoordinator.shared.model?.errorMessage = editor.error ?? "网站草稿未能保存，请先检查后再关闭窗口。"
                }
            }
            return false
        }
        return original?.windowShouldClose?(sender) ?? true
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        fullscreen?.nativeEntryFailed(window)
        original?.windowDidFailToEnterFullScreen?(window)
    }
    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        fullscreen?.nativeExitFailed(window)
        original?.windowDidFailToExitFullScreen?(window)
    }
    override func responds(to selector: Selector!) -> Bool { super.responds(to: selector) || (original?.responds(to: selector) ?? false) }
    override func forwardingTarget(for selector: Selector!) -> Any? {
        if original?.responds(to: selector) == true { return original }
        return super.forwardingTarget(for: selector)
    }
}

struct WindowGuardReader: NSViewRepresentable {
    let fullscreen: WebsiteFullscreenController
    func makeNSView(context: Context) -> NSView {
        let view = GuardView()
        view.fullscreen = fullscreen
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? GuardView else { return }
        view.fullscreen = fullscreen
        if let window = view.window { AppCoordinator.shared.protectMainWindow(window, fullscreen: fullscreen) }
    }
    private final class GuardView: NSView {
        weak var fullscreen: WebsiteFullscreenController?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, let fullscreen { AppCoordinator.shared.protectMainWindow(window, fullscreen: fullscreen) }
        }
    }
}
