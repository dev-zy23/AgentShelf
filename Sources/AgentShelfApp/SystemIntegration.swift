import AppKit
import SwiftUI
import Carbon

@MainActor
final class AppCoordinator: NSObject, NSWindowDelegate {
    static let shared = AppCoordinator()
    weak var model: AppModel?
    var openMain: (() -> Void)?
    private var panel: NSPanel?
    var captureHasContent = false
    var captureSaving = false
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
        guard !captureSaving else { return false }
        return !captureHasContent || confirmDiscard("有未保存的问答", detail: "放弃保存面板中的内容？")
    }

    func captureClipboard() { showCapture(text: NSPasteboard.general.string(forType: .string) ?? "") }

    func showCapture(text: String, suggestedTitle: String = "", appendTo: String? = nil) {
        guard let model else { return }
        // A second shortcut keeps an in-progress draft intact.
        if let panel, panel.isVisible { panel.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 540), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = appendTo == nil ? "保存问答" : "追加后续问答"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        captureHasContent = !text.isEmpty || !suggestedTitle.isEmpty
        captureSaving = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: CaptureView(model: model, initialText: text, suggestedTitle: suggestedTitle, appendTo: appendTo, close: { [weak panel] in panel?.close() }))
        panel.minSize = NSSize(width: 500, height: 400)
        self.panel = panel
        panel.center()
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
