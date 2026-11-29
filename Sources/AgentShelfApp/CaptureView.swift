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

    init(text: String, title: String = "", source: String = "", appendTo: String? = nil, appendTitle: String? = nil) {
        self.text = text; self.title = title; self.source = source
        self.appendTo = appendTo; self.appendTitle = appendTitle
    }

    var hasUnsavedContent: Bool { !text.isEmpty || !title.isEmpty || !source.isEmpty }
    var canSave: Bool { !saving && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func reuseDecision(text: String, title: String, appendTo: String?) -> ReuseDecision {
        if saving { return .keep }
        if appendTo == self.appendTo,
           (text.isEmpty && title.isEmpty || text == self.text && title == self.title) { return .keep }
        return hasUnsavedContent ? .confirmReplacement : .replace
    }

    /// A shortcut fills an empty body, but never silently replaces an unfinished
    /// capture or changes the record receiving an append.
    func receiveClipboard(_ value: String) {
        guard !saving else { message = "正在保存，请稍候再粘贴。"; return }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "剪贴板中没有可保存的文字。可复制聊天片段，或直接在正文中输入。"; return
        }
        error = nil
        if text.isEmpty {
            text = value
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

struct CaptureView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: CaptureSession
    @State private var confirmedDiscard = false
    @State private var showsSource = false
    @FocusState private var editorFocused: Bool
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Image(systemName: session.appendTo == nil ? "text.badge.plus" : "plus.bubble").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 5) {
                    Text(session.appendTo == nil ? "新收藏" : "追加内容").font(.title3.bold())
                    Text(session.appendTo == nil ? "保存有用的片段，随后回看或复制复用。" : "新内容接在这条记录后，原文保持不变。")
                        .font(.caption).foregroundStyle(.secondary)
                    if session.appendTo != nil, let title = session.appendTitle {
                        Text("追加到：\(title)").font(.caption).lineLimit(2)
                    }
                }
                Spacer()
                Button("粘贴到正文末尾", systemImage: "doc.on.clipboard") {
                    session.pasteAtEnd(NSPasteboard.general.string(forType: .string) ?? "")
                    editorFocused = true
                }.disabled(session.saving).help("把当前剪贴板文字加入正文末尾；正文内也可右键粘贴或按 ⌘V")
            }
            if session.appendTo == nil {
                TextField("标题（可选，默认取第一行）", text: $session.title).textFieldStyle(.roundedBorder).disabled(session.saving)
            }
            TextEditor(text: $session.text).font(.body).focused($editorFocused)
                .scrollContentBackground(.hidden).padding(8)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary)).disabled(session.saving)
                .accessibilityLabel("收藏正文")
            DisclosureGroup("来源链接（可选）", isExpanded: $showsSource) {
                TextField("https://…", text: $session.source).textFieldStyle(.roundedBorder).disabled(session.saving).padding(.top, 4)
            }.font(.caption).foregroundStyle(.secondary)
            if let error = session.error {
                Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else if let message = session.message {
                Label(message, systemImage: session.saved ? "checkmark.circle.fill" : "info.circle")
                    .font(.caption).foregroundStyle(session.saved ? Color.green : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("\(session.text.count.formatted()) 字符").font(.caption).foregroundStyle(.secondary)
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
        .onAppear { editorFocused = true }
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
            if keepOpen { editorFocused = true }
            else { close() }
        }
    }
}
