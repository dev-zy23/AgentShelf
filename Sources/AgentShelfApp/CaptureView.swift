import AppKit
import SwiftUI

struct CaptureSubmission: Equatable {
    let body: String
    let title: String?
    let source: String?
    let appendTo: String?
}

@MainActor
final class CaptureSession: ObservableObject {
    enum ReuseDecision: Equatable { case keep, replace, confirmReplacement }

    let appendTo: String?
    let appendTitle: String?
    @Published var text: String { didSet { if text != oldValue { clearFeedback() } } }
    @Published var title: String { didSet { if title != oldValue { clearFeedback() } } }
    @Published var source: String { didSet { if source != oldValue { clearFeedback() } } }
    @Published private(set) var saving = false
    @Published private(set) var error: String?
    @Published private(set) var message: String?
    @Published private(set) var saved = false
    @Published private(set) var scrollToEndRevision = 0

    init(text: String, title: String = "", source: String = "", appendTo: String? = nil, appendTitle: String? = nil) {
        self.text = text; self.title = title; self.source = source
        self.appendTo = appendTo; self.appendTitle = appendTitle
        self.scrollToEndRevision = text.isEmpty ? 0 : 1
    }

    var hasUnsavedContent: Bool { !text.isEmpty || !title.isEmpty || !source.isEmpty }
    var canSave: Bool { !saving && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func reuseDecision(text: String, title: String, appendTo: String?) -> ReuseDecision {
        if saving { return .keep }
        if appendTo == self.appendTo,
           (text.isEmpty && title.isEmpty || text == self.text && title == self.title) { return .keep }
        return hasUnsavedContent ? .confirmReplacement : .replace
    }

    /// A clipboard capture fills an empty body, but never silently replaces an unfinished
    /// capture or changes the record receiving an append.
    func receiveClipboard(_ value: String) {
        guard !saving else { message = "正在保存，请稍候再粘贴。"; return }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "剪贴板中没有可保存的文字。可复制聊天片段，或直接在正文中输入。"; return
        }
        error = nil
        if text.isEmpty {
            text = value
            scrollToEndRevision += 1
            message = "已放入剪贴板文字。"
        } else if text == value {
            message = "正文中已有这段文字，未重复添加。"
        } else {
            message = "已保留未保存的正文。可粘贴到末尾，或先保存再收藏下一段。"
        }
    }

    func pasteAtEnd(_ value: String) {
        guard !saving else { return }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "剪贴板中没有可粘贴的文字。"; return
        }
        if text.isEmpty { text = value }
        else { text += (text.hasSuffix("\n") ? "\n" : "\n\n") + value }
        scrollToEndRevision += 1
    }

    func discard() {
        text = ""; title = ""; source = ""
        clearFeedback()
    }

    /// A successful save clears the close guard before the panel is closed.
    /// A failed save leaves the complete input and append destination intact.
    func submit(using action: (CaptureSubmission) async throws -> Void) async -> Bool {
        guard canSave else { return false }
        let submission = CaptureSubmission(body: text, title: title.isEmpty ? nil : title,
            source: source.isEmpty ? nil : source, appendTo: appendTo)
        saving = true; error = nil; message = nil
        defer { saving = false }
        do {
            try await action(submission)
            discard()
            saved = true
            message = appendTo == nil ? "已保存。可粘贴下一段，继续新建收藏。" : "已追加。可粘贴下一段，继续追加到同一条记录。"
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func clearFeedback() { error = nil; message = nil; saved = false }
}

/// A native editor keeps the system copy, paste, undo and contextual menu actions.
/// Revisions request scrolling/focus without disturbing the caret during typing.
struct NoteTextEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable = true
    var focusRequest = 0
    var scrollToEndRevision = 0
    var accessibilityLabel = "收藏正文"

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = Self.makeScrollView()
        let textView = scrollView.documentView as! NoteEditorTextView
        textView.delegate = context.coordinator
        textView.string = text
        textView.isEditable = isEditable
        textView.setAccessibilityLabel(accessibilityLabel)
        context.coordinator.focusRequest = focusRequest
        context.coordinator.scrollToEndRevision = scrollToEndRevision
        if focusRequest > 0 { textView.requestFocus() }
        if scrollToEndRevision > 0 { textView.revealEnd() }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NoteEditorTextView else { return }
        context.coordinator.parent = self
        textView.isEditable = isEditable
        textView.setAccessibilityLabel(accessibilityLabel)
        if textView.string != text {
            let selection = textView.selectedRange()
            textView.string = text
            let location = min(selection.location, (text as NSString).length)
            textView.setSelectedRange(NSRange(location: location, length: 0))
        }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            textView.requestFocus()
        }
        if context.coordinator.scrollToEndRevision != scrollToEndRevision {
            context.coordinator.scrollToEndRevision = scrollToEndRevision
            textView.revealEnd()
        }
    }

    static func makeScrollView() -> NSScrollView {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 520, height: 260))
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        let textView = NoteEditorTextView(frame: NSRect(origin: .zero, size: scrollView.contentSize))
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .preferredFont(forTextStyle: .body)
        textView.textColor = .black
        textView.insertionPointColor = .black
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.minSize = NSSize(width: 0, height: scrollView.contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(width: scrollView.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView
        return scrollView
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NoteTextEditor
        var focusRequest = 0
        var scrollToEndRevision = 0
        init(_ parent: NoteTextEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
        }
    }
}

final class NoteEditorTextView: NSTextView {
    private var focusOnAttach = false
    private var revealEndOnAttach = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if focusOnAttach { requestFocus() }
        if revealEndOnAttach, window != nil { revealEnd() }
    }

    func requestFocus() {
        guard let window else { focusOnAttach = true; return }
        focusOnAttach = false
        window.makeFirstResponder(self)
    }

    override func paste(_ sender: Any?) {
        super.paste(sender)
        revealEnd()
    }

    override func pasteAsPlainText(_ sender: Any?) {
        super.pasteAsPlainText(sender)
        revealEnd()
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        let inserted = super.readSelection(from: pasteboard, type: type)
        if inserted { revealEnd() }
        return inserted
    }

    func revealEnd() {
        revealEndOnAttach = window == nil
        if let textContainer { layoutManager?.ensureLayout(for: textContainer) }
        scrollRangeToVisible(NSRange(location: (string as NSString).length, length: 0))
    }
}

struct CaptureView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: CaptureSession
    @State private var confirmedDiscard = false
    @State private var showsSource = false
    @State private var editorFocusRequest = 0
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Image(systemName: session.appendTo == nil ? "text.badge.plus" : "plus.bubble").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 5) {
                    Text(session.appendTo == nil ? "新收藏" : "追加内容").font(.title3.bold())
                    Text(session.appendTo == nil ? "保存有用的片段，随后回看或复制复用。" : "新内容接在这条记录后，原文保持不变。")
                        .font(.caption).foregroundStyle(.black)
                    if session.appendTo != nil, let title = session.appendTitle {
                        Text("追加到：\(title)").font(.caption).lineLimit(2)
                    }
                }
                Spacer()
                Button("粘贴到正文末尾", systemImage: "doc.on.clipboard") {
                    session.pasteAtEnd(NSPasteboard.general.string(forType: .string) ?? "")
                    editorFocusRequest += 1
                }.disabled(session.saving).help("把当前剪贴板文字加入正文末尾；正文内也可右键粘贴或按 ⌘V")
            }
            if session.appendTo == nil {
                BlackPlaceholderTextField("标题（可选，默认取第一行）", text: $session.title)
                    .textFieldStyle(.roundedBorder).foregroundStyle(.black).disabled(session.saving)
            }
            NoteTextEditor(text: $session.text, isEditable: !session.saving,
                focusRequest: editorFocusRequest, scrollToEndRevision: session.scrollToEndRevision)
                .padding(8)
                .background(.white, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary)).disabled(session.saving)
                .accessibilityLabel("收藏正文")
            DisclosureGroup("来源链接（可选）", isExpanded: $showsSource) {
                BlackPlaceholderTextField("https://…", text: $session.source)
                    .textFieldStyle(.roundedBorder).foregroundStyle(.black).disabled(session.saving).padding(.top, 4)
            }.font(.caption).foregroundStyle(.black)
            if let error = session.error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else if let message = session.message {
                Label(message, systemImage: session.saved ? "checkmark.circle.fill" : "info.circle")
                    .font(.caption).foregroundStyle(session.saved ? Color.green : Color.black)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("\(session.text.count.formatted()) 字符").font(.caption).foregroundStyle(.black)
                Spacer()
                Button("取消") {
                    if session.hasUnsavedContent { confirmedDiscard = true } else { close() }
                }.keyboardShortcut(.cancelAction).disabled(session.saving)
                Button(session.appendTo == nil ? "保存并继续" : "追加并继续") { save(keepOpen: true) }
                    .disabled(!session.canSave)
                    .help(session.appendTo == nil ? "保存后清空面板，继续收藏下一段" : "保存后清空面板，继续追加到同一条记录")
                Button(session.saving ? "保存中…" : (session.appendTo == nil ? "保存并关闭" : "追加并关闭")) { save(keepOpen: false) }
                    .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent).disabled(!session.canSave)
            }
        }
        .padding(22).frame(minWidth: 560, minHeight: 400)
        .onAppear { editorFocusRequest += 1 }
        .confirmationDialog("放弃本次未保存的内容？", isPresented: $confirmedDiscard) {
            Button("放弃内容", role: .destructive) { session.discard(); close() }
        }
    }

    private func save(keepOpen: Bool) {
        Task {
            let succeeded = await session.submit { value in
                try await model.create(body: value.body, title: value.title, source: value.source, appendTo: value.appendTo)
            }
            guard succeeded else { return }
            if keepOpen { editorFocusRequest += 1 }
            else { close() }
        }
    }
}
