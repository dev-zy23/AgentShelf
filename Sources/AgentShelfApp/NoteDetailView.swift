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
                    BlackPlaceholderTextField("收藏标题", text: $title).font(.title2.bold()).textFieldStyle(.roundedBorder).disabled(saving)
                } else {
                    NoteSelectableText(content: NoteInlineMarkdown.literal(NoteTextPresentation.title(note.title),
                        font: .systemFont(ofSize: 20, weight: .bold)), wraps: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 10) {
                    Text(note.createdAt, format: .dateTime.year().month().day().hour().minute())
                    Text("\(note.body.count.formatted()) 字符")
                    if !note.followUps.isEmpty { Text("\(note.followUps.count) 段追加") }
                    if dirty { Text("未保存").foregroundStyle(.orange) }
                }.font(.caption).foregroundStyle(.black)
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
                        Button("导出 Markdown…") { Task { await model.export(ids: [note.id]) } }.disabled(dirty)
                        if !editing { Toggle("显示纯文本原文", isOn: $plainText) }
                        Divider()
                        Button(role: .destructive) { confirmDelete = true } label: { Label("删除收藏…", systemImage: "trash") }
                    } label: { Label("更多", systemImage: "ellipsis.circle") }.fixedSize().disabled(saving)
                }.controlSize(.small)
            }.padding(22)
            Divider()
            if editing {
                NoteTextEditor(text: $bodyText, isEditable: !saving, accessibilityLabel: "编辑收藏原文").padding(14)
                optionalSource.disabled(saving)
            } else {
                ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        NoteReadingView(text: note.body, plainText: plainText)
                        ForEach(Array(note.followUps.enumerated()), id: \.element.id) { index, followUp in
                            VStack(alignment: .leading, spacing: 12) {
                                Divider()
                                HStack {
                                    Label("追加内容 \(index + 1)", systemImage: "plus.bubble").font(.subheadline.bold())
                                    Spacer()
                                    Text(followUp.createdAt, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.black)
                                }
                                NoteReadingView(text: followUp.body, plainText: plainText)
                                if let source = followUp.sourceURL, let url = safeSource(source) {
                                    Link("来源网页", destination: url).font(.caption)
                                }
                            }.id(followUp.id)
                        }
                        if let source = note.sourceURL, let url = safeSource(source) {
                            DisclosureGroup("来源网页（可选）", isExpanded: $showingSource) {
                                Link(source, destination: url).font(.callout).padding(.top, 6)
                            }.font(.caption).foregroundStyle(.black)
                        }
                        Color.clear.frame(height: 1).id("note-end")
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                }
                .onChange(of: note.followUps.count) { old, new in
                    guard new > old else { return }
                    Task { @MainActor in
                        await Task.yield()
                        withAnimation { proxy.scrollTo("note-end", anchor: .bottom) }
                    }
                }
                .contextMenu {
                    Button("复制内容", systemImage: "doc.on.doc") { model.copyContent(note) }
                    Divider()
                    Menu("粘贴") {
                        Button("新收藏…", systemImage: "plus") { AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "") }
                        Button("追加到这条收藏…", systemImage: "doc.badge.plus") { append(clipboard: true) }
                    }
                    Button("追加内容…", systemImage: "plus.bubble") { append() }
                    Button("编辑内容", systemImage: "square.and.pencil") { beginEditing() }
                    Divider()
                    Button(role: .destructive) { confirmDelete = true } label: { Label("删除收藏…", systemImage: "trash") }
                }
                }
            }
        }
        .foregroundStyle(.black)
        .environment(\.noteReadingMenuActions, readingMenuActions)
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
    }

    private var optionalSource: some View {
        DisclosureGroup("补充来源网页（可选）", isExpanded: $showingSource) {
            BlackPlaceholderTextField("https://…", text: $source).textFieldStyle(.roundedBorder).padding(.top, 6)
            Text("收藏 Agent 对话时可以留空；保存网页摘录时再补充。").font(.caption).foregroundStyle(.black)
        }.padding(.horizontal, 22).padding(.vertical, 12)
    }

    private var readingMenuActions: NoteReadingMenuActions {
        NoteReadingMenuActions(copyAll: { model.copyContent(note) },
            pasteNew: { AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "") },
            pasteAppend: { append(clipboard: true) }, append: { append() },
            edit: { beginEditing() }, delete: { confirmDelete = true })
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

}
