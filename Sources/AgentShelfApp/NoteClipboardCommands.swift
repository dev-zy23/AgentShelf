import AppKit
import SwiftUI

enum NoteClipboardAction: Equatable { case copy, paste }
enum NoteClipboardDestination: Equatable { case responder, collection }

enum NoteClipboardPolicy {
    static func destination(for action: NoteClipboardAction, isNotesMainWindow: Bool,
                            isEditableText: Bool, selectedTextLength: Int) -> NoteClipboardDestination {
        guard isNotesMainWindow, !isEditableText else { return .responder }
        if action == .copy, selectedTextLength > 0 { return .responder }
        return .collection
    }
}

/// Only the application's collection window handles whole-note clipboard actions.
/// Text fields, capture panels and website editing retain standard responder behavior.
@MainActor
enum NoteClipboardRouter {
    static func perform(_ action: NoteClipboardAction, model: AppModel) {
        let window = NSApp.keyWindow
        let textView = window?.firstResponder as? NSTextView
        let destination = NoteClipboardPolicy.destination(for: action,
            isNotesMainWindow: model.section == .notes && window != nil && window === AppCoordinator.shared.mainWindow,
            isEditableText: textView?.isEditable ?? false,
            selectedTextLength: textView?.selectedRange().length ?? 0)
        if destination == .responder {
            NSApp.sendAction(action == .copy ? #selector(NSText.copy(_:)) : #selector(NSText.paste(_:)), to: nil, from: nil)
            return
        }
        switch action {
        case .copy:
            if model.selectedIDs.count > 1 { Task { await model.copySelected() } }
            else if let record = model.current { model.copyContent(record) }
        case .paste:
            AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "")
        }
    }
}

struct NoteClipboardCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .pasteboard) {
            Button("剪切") { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }.keyboardShortcut("x")
            Button("复制") { NoteClipboardRouter.perform(.copy, model: model) }.keyboardShortcut("c")
            Button("粘贴") { NoteClipboardRouter.perform(.paste, model: model) }.keyboardShortcut("v")
            Button("粘贴并匹配样式") { NSApp.sendAction(#selector(NSTextView.pasteAsPlainText(_:)), to: nil, from: nil) }
                .keyboardShortcut("v", modifiers: [.command, .option, .shift])
            Button("删除") { NSApp.sendAction(#selector(NSText.delete(_:)), to: nil, from: nil) }
            Button("全选") { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }.keyboardShortcut("a")
        }
    }
}
