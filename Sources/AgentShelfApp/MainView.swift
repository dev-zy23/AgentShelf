import SwiftUI
import AppKit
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
    @State private var deletingNoteID: String?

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
        Group {
            if model.section == .studio {
                NavigationSplitView { sidebar } detail: {
                    CreativeWorkspaceView(model: model.creativeWorkspace)
                }
            } else { standardNavigation }
        }
        .navigationTitle(model.section.title)
        .background(WindowGuardReader(fullscreen: fullscreen))
        .toolbar(fullscreen.isPresented ? .hidden : .visible, for: .windowToolbar)
        .onChange(of: fullscreen.errorMessage) { _, message in
            if let message { model.errorMessage = message }
        }
        .onChange(of: model.section) { _, section in
            if section != .github, fullscreen.isPresented { fullscreen.exit() }
        }
        .task {
            await model.reloadNotes()
        }
        .onAppear {
            AppCoordinator.shared.discardMainDraft = { dirty = false; editorRevision += 1 }
        }
        .onChange(of: dirty) {
            AppCoordinator.shared.mainHasChanges = dirty
            model.notesHaveUnsavedChanges = dirty
        }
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
        .confirmationDialog("删除这条收藏及全部追加内容？", isPresented: Binding(get: { deletingNoteID != nil }, set: { if !$0 { deletingNoteID = nil } }), titleVisibility: .visible) {
            if let id = deletingNoteID {
                Button("删除收藏", role: .destructive) {
                    if model.current?.id == id { dirty = false; model.notesHaveUnsavedChanges = false }
                    deletingNoteID = nil
                    Task { await model.delete(ids: [id]) }
                }
            }
            Button("取消", role: .cancel) { deletingNoteID = nil }
        } message: { Text("删除后无法撤销，可先从“更多”导出 Markdown。") }
    }

    private var sidebar: some View {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "tray.full.fill").font(.title).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ProductInfo.name).font(.headline)
                        Text(model.section.subtitle).font(.caption).foregroundStyle(.black)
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
                        Label("问答仅保存在这台 Mac", systemImage: "internaldrive").font(.caption).foregroundStyle(.black)
                    } else if model.section == .studio {
                        Label("原件保留，成品供其他功能选用", systemImage: "photo.stack")
                            .font(.caption).foregroundStyle(.black)
                    } else {
                        Label("先保存草稿，再提交或交给 Agent", systemImage: "internaldrive").font(.caption).foregroundStyle(.black)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 260)
    }

    private var standardNavigation: some View {
        NavigationSplitView {
            sidebar
        } content: {
            if model.section == .notes { notesList }
            else if model.section == .github { WebsiteSourceView(browser: model.githubBrowser, editor: model.websiteEditor) }
            else { EmptyView() }
        } detail: {
            if model.section == .notes {
                if let note = model.current {
                    NoteDetailView(model: model, note: note, dirty: $dirty).id("\(note.id)-\(editorRevision)")
                } else if model.noteLoading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                else { NoteCollectionEmptyState(title: "留住值得再看的内容", message: "复制 Agent 的回答、代码或网页文字，再点“粘贴收藏”。从中间目录选择收藏，在这里阅读和追加。") }
            } else {
                WebsiteCanvasView(editor: model.websiteEditor, browser: model.githubBrowser, isFullscreen: fullscreen.isPresented,
                    fullscreenTransitioning: fullscreen.isTransitioning || preparingFullscreen,
                    enterFullscreen: showFullscreenWebsite, exitFullscreen: fullscreen.exit)
            }
        }
    }

    private var notesList: some View {
        ScrollViewReader { proxy in
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("收藏目录").font(.headline)
                    Text("\(model.notes.count) 条\(model.hasMore ? "+" : "")").font(.caption).foregroundStyle(.black)
                }
                Spacer()
                Button { AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "") } label: { Label("粘贴收藏", systemImage: "plus") }.buttonStyle(.borderedProminent)
                Menu {
                    Button("新建空白收藏…", systemImage: "square.and.pencil") { AppCoordinator.shared.showCapture(text: "") }
                    Button("从文件导入…", systemImage: "square.and.arrow.down") { model.importFile() }
                    Button("刷新目录", systemImage: "arrow.clockwise") { Task { await model.reloadNotes() } }
                    Divider()
                    Button("复制内容", systemImage: "doc.on.doc") { Task { await model.copySelected() } }.disabled(model.selectedIDs.isEmpty || dirty)
                    Button("导出所选 Markdown…", systemImage: "square.and.arrow.up") { Task { await model.exportSelected() } }.disabled(model.selectedIDs.isEmpty || dirty)
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).frame(width: 20).help("目录操作")
            }.padding(16)
            BlackPlaceholderTextField("搜索收藏内容", text: $model.search).textFieldStyle(.roundedBorder).padding(.horizontal, 12)
            HStack(spacing: 5) {
                if let notice = model.notice {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text(notice).lineLimit(1)
                } else { Text("按住 ⌘ 可多选收藏").foregroundStyle(.black) }
                Spacer(minLength: 0)
            }.font(.caption).foregroundStyle(.black).frame(height: 28).padding(.horizontal, 14)
            Divider()
            if model.notes.isEmpty {
                NoteCollectionEmptyState(title: model.search.isEmpty ? "收藏第一段内容" : "没有找到收藏", message: model.search.isEmpty ? "在 Agent 中复制有用的内容，再点上方“粘贴收藏”，或按 ⌘V。" : "试试正文中的关键词。")
                    .frame(maxHeight: .infinity)
            } else {
                List(selection: selection) {
                    ForEach(model.notes) { note in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(NoteTextPresentation.title(note.title)).font(.headline).lineLimit(1)
                            Text(NoteTextPresentation.preview(note.preview)).font(.caption).foregroundStyle(.black).lineLimit(2)
                            HStack {
                                Text(note.updatedAt, format: .dateTime.month().day().hour().minute())
                                Spacer()
                                if note.followUpCount > 0 { Label("\(note.followUpCount)", systemImage: "bubble.left.and.bubble.right") }
                            }.font(.caption2).foregroundStyle(.black)
                        }.padding(.vertical, 7).tag(note.id).id(note.id)
                            .contextMenu {
                                Button("复制内容", systemImage: "doc.on.doc") { Task { if let record = try? await model.store?.record(id: note.id) { model.copyContent(record) } } }
                                Divider()
                                Menu("粘贴") {
                                    Button("新收藏…", systemImage: "plus") { AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "") }
                                    Button("追加到这条收藏…", systemImage: "doc.badge.plus") { AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "", appendTo: note.id) }
                                }
                                Button("追加内容…", systemImage: "plus.bubble") { AppCoordinator.shared.showCapture(text: "", appendTo: note.id) }
                                Divider()
                                Button("导出 Markdown…") { Task { await model.export(ids: [note.id]) } }
                                Button("删除收藏…", systemImage: "trash", role: .destructive) { deletingNoteID = note.id }
                            }
                    }
                    if model.hasMore { Button("载入更多") { Task { await model.loadMore() } } }
                }.listStyle(.inset)
            }
        }
        .contextMenu {
            Button("粘贴为新收藏…", systemImage: "plus") { AppCoordinator.shared.showCapture(text: NSPasteboard.general.string(forType: .string) ?? "") }
            Button("新建空白收藏…") { AppCoordinator.shared.showCapture(text: "") }
            Button("刷新目录") { Task { await model.reloadNotes() } }
        }
        .task(id: NoteListRevealTrigger(token: model.noteListReveal?.token, noteIDs: model.notes.map(\.id))) {
            guard let request = model.noteListReveal else { return }
            // Let the List apply the saved rows before resolving the new row ID.
            await Task.yield()
            guard !Task.isCancelled, model.noteListReveal?.token == request.token,
                  model.notes.contains(where: { $0.id == request.noteID }) else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { proxy.scrollTo(request.noteID, anchor: .top) }
            model.acknowledgeNoteListReveal(token: request.token)
        }
        }
        .navigationSplitViewColumnWidth(min: 290, ideal: 330, max: 450)
    }
}

private struct NoteListRevealTrigger: Equatable {
    let token: UUID?
    let noteIDs: [String]
}

private struct NoteCollectionEmptyState: View {
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "text.book.closed").font(.system(size: 32))
            Text(title).font(.title3.bold())
            Text(message).font(.callout).multilineTextAlignment(.center)
        }.foregroundStyle(.black).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
