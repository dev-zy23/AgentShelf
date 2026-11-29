import SwiftUI
import AppKit
import AgentShelfCore

@main
struct AgentShelfApp: App {
    @NSApplicationDelegateAdaptor(ShelfAppDelegate.self) private var delegate
    @StateObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    init() {
        let model = AppModel()
        _model = StateObject(wrappedValue: model)
        AppCoordinator.shared.model = model
    }

    var body: some Scene {
        Window(ProductInfo.name, id: "main") {
            MainView(model: model)
                .frame(minWidth: 1080, minHeight: 680)
                .onAppear { AppCoordinator.shared.openMain = { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) } }
        }
        .defaultSize(width: 1440, height: 880)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建收藏…") { AppCoordinator.shared.showCapture(text: "") }.keyboardShortcut("n")
                Button("收藏剪贴板…") { AppCoordinator.shared.captureClipboard() }.keyboardShortcut("s", modifiers: [.command, .shift])
                Button("从文件导入…") { model.importFile() }.keyboardShortcut("i", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appInfo) {
                Button("关于 \(ProductInfo.name)") {
                    NSApp.orderFrontStandardAboutPanel(options: [.applicationName: ProductInfo.name, .applicationVersion: ProductInfo.version, .credits: NSAttributedString(string: "网页文字编辑与本机问答记录\n快捷保存：⌃⌥S")])
                }
            }
        }
        MenuBarExtra(ProductInfo.name, systemImage: "tray.full") {
            Button("打开网站编辑器") {
                if AppCoordinator.shared.confirmDiscardMainDraft() { model.section = .github }
                openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true)
            }
            Divider()
            Button("收藏剪贴板…  ⌃⌥S") { AppCoordinator.shared.captureClipboard() }
            Button("新建收藏…") { AppCoordinator.shared.showCapture(text: "") }
            Button("从文件导入…") { model.importFile() }
            Divider()
            Button("显示主窗口") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
            if let notice = model.notice { Text(notice) }
            if let warning = model.hotkeyMessage { Text(warning) }
            Divider()
            Text("\(ProductInfo.name) \(ProductInfo.version)")
            Button("退出") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}
