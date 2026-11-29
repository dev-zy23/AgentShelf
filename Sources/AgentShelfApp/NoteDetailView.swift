import SwiftUI
import AppKit
import AgentShelfCore

struct NoteDetailView: View {
    @ObservedObject var model: AppModel
    let note: NoteRecord
    @Binding var dirty: Bool
    @State private var editing = false
    @State private var title: String
    @State private var bodyText: String
    @State private var source: String
    @State private var baseline: NoteRecord
    @State private var saving = false
    @State private var plainText = false
    @State private var showingSource = false
    @State private var confirmDelete = false
    @State private var confirmReload = false

    init(model: AppModel, note: NoteRecord, dirty: Binding<Bool>) {
        self.model = model; self.note = note; _dirty = dirty
        _title = State(initialValue: note.title)
        _bodyText = State(initialValue: note.body)
        _source = State(initialValue: note.sourceURL ?? "")
        _baseline = State(initialValue: note)
    }

    private var changed: Bool {
        title != baseline.title || bodyText != baseline.body || source != (baseline.sourceURL ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                if editing {
                    TextField("收藏标题", text: $title).font(.title2.bold()).textFieldStyle(.roundedBorder).disabled(saving)
                } else {
                    Text(NoteTextPresentation.title(note.title)).font(.title2.bold()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).lineLimit(3)
                }
                HStack(spacing: 10) {
                    Text(note.createdAt, format: .dateTime.year().month().day().hour().minute())
                    Text("\(note.body.count.formatted()) 字符")
                    if !note.followUps.isEmpty { Text("\(note.followUps.count) 段追加") }
                    if dirty { Text("未保存").foregroundStyle(.orange) }
                }.font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    if editing {
                        Button("取消编辑") { reset(); editing = false }.disabled(saving)
                        Button(saving ? "保存中…" : "保存修改") { Task { _ = await save() } }
                            .buttonStyle(.borderedProminent).disabled(saving || !changed).keyboardShortcut("s")
                        Button(changed ? "保存并追加…" : "追加内容…", systemImage: "plus.bubble") { append() }.disabled(saving)
                    } else {
                        Button("复制内容", systemImage: "doc.on.doc") { model.copyContent(note) }
                        Button("追加内容", systemImage: "plus.bubble") { append() }
                        Button("编辑", systemImage: "square.and.pencil") { beginEditing() }
                    }
                    Spacer(minLength: 4)
                    Menu {
                        Button("粘贴追加…", systemImage: "doc.badge.plus") { append(clipboard: true) }
                        Button("粘贴为新收藏…", systemImage: "plus") { AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "") }
                        Divider()
                        Button("复制给 Agent") { Task { await model.copyContext(ids: [note.id]) } }.disabled(dirty)
                        Button("导出 Markdown…") { Task { await model.export(ids: [note.id]) } }.disabled(dirty)
                        if !editing { Toggle("显示纯文本原文", isOn: $plainText) }
                        Button("重新读取") { if changed && editing { confirmReload = true } else { reload() } }
                        Divider()
                        Button(role: .destructive) { confirmDelete = true } label: { Label("删除收藏…", systemImage: "trash") }
                    } label: { Label("更多", systemImage: "ellipsis.circle") }.fixedSize().disabled(saving)
                }.controlSize(.small)
            }.padding(22)
            Divider()
            if editing {
                TextEditor(text: $bodyText).font(.body).padding(14).accessibilityLabel("编辑收藏原文").disabled(saving)
                optionalSource.disabled(saving)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        NoteReadingView(text: note.body, plainText: plainText)
                        ForEach(Array(note.followUps.enumerated()), id: \.element.id) { index, followUp in
                            VStack(alignment: .leading, spacing: 12) {
                                Divider()
                                HStack {
                                    Label("追加内容 \(index + 1)", systemImage: "plus.bubble").font(.subheadline.bold())
                                    Spacer()
                                    Text(followUp.createdAt, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                                }
                                NoteReadingView(text: followUp.body, plainText: plainText)
                                if let source = followUp.sourceURL, let url = safeSource(source) {
                                    Link("来源网页", destination: url).font(.caption)
                                }
                            }
                        }
                        if let source = note.sourceURL, let url = safeSource(source) {
                            DisclosureGroup("来源网页（可选）", isExpanded: $showingSource) {
                                Link(source, destination: url).font(.callout).padding(.top, 6)
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                }
                .contextMenu {
                    Button("复制全部内容", systemImage: "doc.on.doc") { model.copyContent(note) }
                    Button("复制给 Agent") { Task { await model.copyContext(ids: [note.id]) } }
                    Divider()
                    Button("粘贴追加…", systemImage: "doc.badge.plus") { append(clipboard: true) }
                    Button("粘贴为新收藏…", systemImage: "plus") { AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "") }
                    Button("追加内容…", systemImage: "plus.bubble") { append() }
                    Button("编辑内容", systemImage: "square.and.pencil") { beginEditing() }
                    Divider()
                    Button(role: .destructive) { confirmDelete = true } label: { Label("删除收藏…", systemImage: "trash") }
                }
            }
        }
        .onChange(of: title) { updateDirty() }
        .onChange(of: bodyText) { updateDirty() }
        .onChange(of: source) { updateDirty() }
        .onChange(of: note.updatedAt) { if !dirty { reset() } }
        .confirmationDialog("删除这条收藏及全部追加内容？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除收藏", role: .destructive) {
                dirty = false; model.notesHaveUnsavedChanges = false
                Task { await model.delete(ids: [note.id]) }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("删除后无法撤销，可先从“更多”导出 Markdown。") }
        .confirmationDialog("放弃未保存的修改并重新读取？", isPresented: $confirmReload, titleVisibility: .visible) {
            Button("放弃修改并重新读取", role: .destructive) { reload() }
            Button("继续编辑", role: .cancel) {}
        }
    }

    private var optionalSource: some View {
        DisclosureGroup("补充来源网页（可选）", isExpanded: $showingSource) {
            TextField("https://…", text: $source).textFieldStyle(.roundedBorder).padding(.top, 6)
            Text("收藏 Agent 对话时可以留空；保存网页摘录时再补充。").font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 22).padding(.vertical, 12)
    }

    private func safeSource(_ value: String) -> URL? {
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    private func updateDirty() {
        dirty = editing && changed
        model.notesHaveUnsavedChanges = dirty
    }

    private func beginEditing() { reset(); editing = true }

    private func reset() {
        baseline = note; title = note.title; bodyText = note.body; source = note.sourceURL ?? ""
        dirty = false; model.notesHaveUnsavedChanges = false
    }

    private func save() async -> Bool {
        guard !saving else { return false }
        saving = true
        defer { saving = false }
        do {
            try await model.save(baseline, title: title, body: bodyText, source: source)
            if let saved = model.current, saved.id == note.id { baseline = saved }
            dirty = false; model.notesHaveUnsavedChanges = false; editing = false
            return true
        } catch {
            model.errorMessage = error.localizedDescription
            return false
        }
    }

    private func append(clipboard: Bool = false) {
        Task {
            if editing, changed, !(await save()) { return }
            AppCoordinator.shared.showCapture(text: clipboard ? NSPasteboard.general.string(forType: .string) ?? "" : "", appendTo: note.id)
        }
    }

    private func reload() {
        dirty = false; model.notesHaveUnsavedChanges = false; editing = false
        Task { await model.selectNote(note.id) }
    }
}
