import SwiftUI

struct CaptureView: View {
    @ObservedObject var model: AppModel
    @State private var text: String
    @State private var title: String
    @State private var source = ""
    @State private var saving = false
    @State private var error: String?
    @State private var saved = false
    @State private var confirmedDiscard = false
    @FocusState private var editorFocused: Bool
    let appendTo: String?
    let close: () -> Void

    init(model: AppModel, initialText: String, suggestedTitle: String, appendTo: String?, close: @escaping () -> Void) {
        self.model = model; self.appendTo = appendTo; self.close = close
        _text = State(initialValue: initialText); _title = State(initialValue: suggestedTitle)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: appendTo == nil ? "text.badge.plus" : "bubble.left.and.bubble.right").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text(appendTo == nil ? "留住这次问答" : "继续这个问题").font(.title3.bold())
                    Text("原文保存在本机。标题与来源可以稍后补充。").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("⌃⌥S").font(.caption.monospaced()).foregroundStyle(.tertiary)
            }
            if appendTo == nil { TextField("标题（可选，默认取第一行）", text: $title).textFieldStyle(.roundedBorder).disabled(saving) }
            TextEditor(text: $text).font(.body).focused($editorFocused)
                .scrollContentBackground(.hidden).padding(8)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary)).disabled(saving)
            TextField("来源链接（可选）", text: $source).textFieldStyle(.roundedBorder).disabled(saving)
            HStack {
                if let error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
                else if saved { Label("已保存，可继续粘贴下一条", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green) }
                else { Text("\(text.count.formatted()) 字符").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Button("取消") { if text.isEmpty { close() } else { confirmedDiscard = true } }.keyboardShortcut(.cancelAction).disabled(saving)
                Button("保存并继续") { save(keepOpen: true) }.disabled(saving || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(saving ? "保存中…" : "保存") { save(keepOpen: false) }.keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent).disabled(saving || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22).frame(minWidth: 460, minHeight: 360)
        .onAppear { editorFocused = true }
        .onChange(of: text) { AppCoordinator.shared.captureHasContent = !text.isEmpty }
        .onChange(of: title) { AppCoordinator.shared.captureHasContent = !text.isEmpty || !title.isEmpty || !source.isEmpty }
        .onChange(of: source) { AppCoordinator.shared.captureHasContent = !text.isEmpty || !title.isEmpty || !source.isEmpty }
        .confirmationDialog("放弃本次未保存的内容？", isPresented: $confirmedDiscard) { Button("放弃内容", role: .destructive, action: close) }
    }

    private func save(keepOpen: Bool) {
        saving = true; error = nil; AppCoordinator.shared.captureSaving = true
        Task {
            do {
                try await model.create(body: text, title: title.isEmpty ? nil : title, source: source.isEmpty ? nil : source, appendTo: appendTo)
                saving = false; AppCoordinator.shared.captureSaving = false
                if keepOpen { text = ""; title = ""; source = ""; saved = true; editorFocused = true }
                else { close() }
            } catch { self.error = error.localizedDescription; saving = false; AppCoordinator.shared.captureSaving = false }
        }
    }
}
