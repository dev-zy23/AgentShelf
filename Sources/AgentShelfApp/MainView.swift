import SwiftUI
import AgentShelfCore

struct MainView: View {
    @ObservedObject var model: AppModel
    @Environment(\.scenePhase) private var phase
    @State private var dirty = false
    @State private var pendingIDs: Set<String>?
    @State private var pendingSection: ShelfSection?
    @State private var confirmDiscard = false
    @State private var editorRevision = 0
    @StateObject private var fullscreen = WebsiteFullscreenController()
    @State private var preparingFullscreen = false

    private func showFullscreenWebsite() {
        guard model.websiteEditor.preview != nil, !model.websiteEditor.publishing,
              !fullscreen.isPresented, !fullscreen.isTransitioning, !preparingFullscreen else { return }
        preparingFullscreen = true
        let location = model.websiteEditor.location
        Task {
            defer { preparingFullscreen = false }
            if model.websiteEditor.editing { await model.websiteEditor.toggleEditing() }
            guard model.section == .github, model.websiteEditor.location == location,
                  model.websiteEditor.preview != nil, !model.websiteEditor.editing else { return }
            fullscreen.enter()
        }
    }

    private var selection: Binding<Set<String>> {
        Binding(get: { model.selectedIDs }, set: { ids in
            if dirty, ids != model.selectedIDs { pendingIDs = ids; confirmDiscard = true }
            else { model.selectedIDs = ids }
        })
    }

    private var sectionSelection: Binding<ShelfSection?> {
        Binding(get: { model.section }, set: { value in
            guard let value else { return }
            if dirty, model.section != value { pendingSection = value; confirmDiscard = true }
            else if model.section == .github, value != .github {
                Task { if await model.websiteEditor.preserveForSourceChange() { model.section = value } }
            }
            else { model.section = value }
        })
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "tray.full.fill").font(.title).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ProductInfo.name).font(.headline)
                        Text("在网页里直接改文字").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }.padding(.horizontal, 18).padding(.vertical, 24)
                List(selection: sectionSelection) {
                    ForEach(ShelfSection.allCases) { section in
                        Label(section.title, systemImage: section.icon).padding(.vertical, 6).tag(section)
                    }
                }.listStyle(.sidebar)
                VStack(alignment: .leading, spacing: 10) {
                    if model.section == .notes {
                        Label("问答仅保存在这台 Mac", systemImage: "internaldrive").font(.caption).foregroundStyle(.secondary)
                        Button("保存剪贴板  ⌃⌥S") { AppCoordinator.shared.captureClipboard() }.controlSize(.small)
                        if let warning = model.hotkeyMessage { Text(warning).font(.caption2).foregroundStyle(.secondary) }
                    } else {
                        Label("先保存草稿，再提交或交给 Agent", systemImage: "internaldrive").font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 260)
        } content: {
            if model.section == .notes { notesList }
            else { WebsiteSourceView(browser: model.githubBrowser, editor: model.websiteEditor) }
        } detail: {
            if model.section == .notes {
                if let note = model.current {
                    NoteDetailView(model: model, note: note, dirty: $dirty).id("\(note.id)-\(editorRevision)")
                } else if model.noteLoading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                else { ContentUnavailableView("从一条记录开始", systemImage: "text.bubble", description: Text("选择历史问答查看原文，或保存剪贴板中的新内容。")) }
            } else {
                WebsiteCanvasView(editor: model.websiteEditor, browser: model.githubBrowser, isFullscreen: fullscreen.isPresented,
                    fullscreenTransitioning: fullscreen.isTransitioning || preparingFullscreen,
                    enterFullscreen: showFullscreenWebsite, exitFullscreen: fullscreen.exit)
            }
        }
        .navigationTitle(model.section.title)
        .background(WindowGuardReader(fullscreen: fullscreen))
        .toolbar {
            if model.section == .notes {
                ToolbarItemGroup {
                    Button { model.importFile() } label: { Label("导入文件", systemImage: "square.and.arrow.down") }.help("从 UTF-8 文本文件导入")
                    Button { AppCoordinator.shared.showCapture(text: "") } label: { Label("新建问答", systemImage: "square.and.pencil") }
                }
            }
        }
        .toolbar(fullscreen.isPresented ? .hidden : .visible, for: .windowToolbar)
        .onChange(of: fullscreen.errorMessage) { _, message in
            if let message { model.errorMessage = message }
        }
        .onChange(of: model.section) { _, section in
            if section != .github, fullscreen.isPresented { fullscreen.exit() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !fullscreen.isPresented, let notice = model.notice {
                HStack {
                    Label(notice, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { model.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("关闭提示")
                }.padding(.horizontal, 18).padding(.vertical, 7).background(.bar)
            }
        }
        .task {
            async let notes: Void = model.reloadNotes()
            async let github: Void = model.githubBrowser.restore()
            async let folder: Void = model.websiteEditor.restoreFolder()
            _ = await (notes, github, folder)
        }
        .onAppear {
            AppCoordinator.shared.discardMainDraft = { dirty = false; editorRevision += 1 }
        }
        .onChange(of: dirty) { AppCoordinator.shared.mainHasChanges = dirty }
        .onChange(of: model.search) { model.searchChanged() }
        .onChange(of: model.selectedIDs) { _, ids in Task { await model.selectNote(ids.sorted().first) } }
        .onChange(of: phase) { _, value in
            if value == .active {
                Task {
                    await model.reloadNotes()
                    if !dirty { await model.selectNote(model.selectedIDs.sorted().first) }
                    await model.websiteEditor.synchronizeSavedReceipt()
                }
            }
        }
        .alert("操作未完成", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("好") { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .confirmationDialog("原文有未保存的修改", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("放弃修改并继续", role: .destructive) {
                dirty = false
                editorRevision += 1
                if let pendingIDs { model.selectedIDs = pendingIDs }
                if let pendingSection { model.section = pendingSection }
                pendingIDs = nil; pendingSection = nil
                Task { await model.selectNote(model.selectedIDs.sorted().first) }
            }
            Button("继续编辑", role: .cancel) { pendingIDs = nil; pendingSection = nil }
        } message: { Text("请先保存修改，或选择放弃后再离开。") }
    }

    private var notesList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("问答记录").font(.headline)
                Spacer()
                Text("\(model.notes.count) 条\(model.hasMore ? "+" : "")").font(.caption).foregroundStyle(.secondary)
                Button { Task { await model.reloadNotes() } } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(.borderless).help("重新读取本机记录")
            }.padding(16)
            TextField("搜索标题、原文与后续问答", text: $model.search).textFieldStyle(.roundedBorder).padding(.horizontal, 12).padding(.bottom, 12)
            Divider()
            if model.notes.isEmpty {
                ContentUnavailableView(model.search.isEmpty ? "还没有问答记录" : "没有找到记录", systemImage: "text.magnifyingglass", description: Text(model.search.isEmpty ? "按 ⌃⌥S 保存剪贴板，或从文件导入。" : "试试正文中的完整中文片段。"))
                    .frame(maxHeight: .infinity)
            } else {
                List(selection: selection) {
                    ForEach(model.notes) { note in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(note.title).font(.headline).lineLimit(2)
                            Text(note.preview.replacingOccurrences(of: "\n", with: " ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            HStack {
                                Text(note.updatedAt, format: .dateTime.month().day().hour().minute())
                                Spacer()
                                if note.followUpCount > 0 { Label("\(note.followUpCount)", systemImage: "bubble.left.and.bubble.right") }
                            }.font(.caption2).foregroundStyle(.tertiary)
                        }.padding(.vertical, 7).tag(note.id)
                    }
                    if model.hasMore { Button("载入更多") { Task { await model.loadMore() } } }
                }.listStyle(.inset)
            }
            Divider()
            HStack {
                Button { Task { await model.copySelected() } } label: { Label("复制上下文", systemImage: "doc.on.doc") }
                Button { Task { await model.exportSelected() } } label: { Image(systemName: "square.and.arrow.up") }.help("导出所选记录为 Markdown")
            }.controlSize(.small).disabled(model.selectedIDs.isEmpty || dirty).help(dirty ? "请先保存原文修改" : "按住 Command 可选择多条记录").padding(12)
        }.navigationSplitViewColumnWidth(min: 260, ideal: 320, max: 450)
    }
}

struct NoteDetailView: View {
    @ObservedObject var model: AppModel
    let note: NoteRecord
    @Binding var dirty: Bool
    @State private var title: String
    @State private var bodyText: String
    @State private var source: String
    @State private var saving = false
    @State private var confirmDelete = false
    @State private var confirmReload = false

    init(model: AppModel, note: NoteRecord, dirty: Binding<Bool>) {
        self.model = model; self.note = note; _dirty = dirty
        _title = State(initialValue: note.title); _bodyText = State(initialValue: note.body); _source = State(initialValue: note.sourceURL ?? "")
    }

    private var changed: Bool { title != note.title || bodyText != note.body || source != (note.sourceURL ?? "") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField("标题", text: $title).font(.title2.bold()).textFieldStyle(.plain)
                    Spacer()
                    if dirty { Text("未保存").font(.caption).foregroundStyle(.orange) }
                    Button { if dirty { confirmReload = true } else { reload() } } label: { Image(systemName: "arrow.clockwise") }.help("重新读取本机记录").disabled(saving)
                    Button(saving ? "保存中…" : "保存修改") { save() }.buttonStyle(.borderedProminent).disabled(!changed || saving).keyboardShortcut("s")
                }
                HStack {
                    Text(note.createdAt, format: .dateTime.year().month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(bodyText.count.formatted()) 字符 · \(note.followUps.count) 次后续问答").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Image(systemName: "link").foregroundStyle(.secondary)
                    TextField("来源链接（可选）", text: $source).textFieldStyle(.roundedBorder)
                    if let url = URL(string: source), ["https", "http"].contains(url.scheme?.lowercased() ?? "") { Link(destination: url) { Image(systemName: "arrow.up.right.square") }.help("打开来源") }
                }
            }.padding(22)
            Divider()
            Text("原文").font(.caption.bold()).foregroundStyle(.secondary).padding(.horizontal, 22).padding(.top, 14)
            TextEditor(text: $bodyText).font(.body).padding(.horizontal, 17).padding(.vertical, 8).frame(minHeight: 150)
            if !note.followUps.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(Array(note.followUps.enumerated()), id: \.element.id) { index, followUp in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label("后续问答 \(index + 1)", systemImage: "bubble.left.and.bubble.right").font(.subheadline.bold())
                                    Spacer()
                                    Text(followUp.createdAt, format: .dateTime.month().day().hour().minute()).font(.caption).foregroundStyle(.secondary)
                                }
                                Text(followUp.body).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                                if let source = followUp.sourceURL, let url = URL(string: source) { Link(source, destination: url).font(.caption).lineLimit(1) }
                            }.padding(14).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }.padding(20)
                }.frame(maxHeight: 260)
            }
            Divider()
            HStack {
                Button { AppCoordinator.shared.showCapture(text: "", appendTo: note.id) } label: { Label("追加后续问答", systemImage: "plus.bubble") }.disabled(dirty)
                Spacer()
                Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }.help("删除这条记录")
            }.padding(16)
        }
        .onChange(of: title) { dirty = changed }
        .onChange(of: bodyText) { dirty = changed }
        .onChange(of: source) { dirty = changed }
        .onChange(of: note.updatedAt) {
            if !dirty { title = note.title; bodyText = note.body; source = note.sourceURL ?? "" }
        }
        .confirmationDialog("删除这条问答及全部后续内容？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除问答", role: .destructive) { dirty = false; Task { await model.deleteCurrent() } }
        } message: { Text("删除后无法撤销。可以先导出记录。") }
        .confirmationDialog("放弃未保存的修改并重新读取？", isPresented: $confirmReload, titleVisibility: .visible) {
            Button("放弃修改并重新读取", role: .destructive) { reload() }
        }
    }

    private func save() {
        saving = true
        Task {
            do { try await model.save(note, title: title, body: bodyText, source: source); dirty = false }
            catch { model.errorMessage = error.localizedDescription }
            saving = false
        }
    }

    private func reload() {
        dirty = false
        Task { await model.selectNote(note.id) }
    }
}
