import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AgentShelfCore
import AgentShelfMedia

enum ShelfSection: String, CaseIterable, Identifiable {
    case github, studio, notes
    var id: String { rawValue }
    var title: String {
        switch self { case .github: return "网站编辑"; case .studio: return "创作项目"; case .notes: return String(localized: "app.notes", bundle: AppResources.bundle) }
    }
    var icon: String {
        switch self { case .github: return "pencil.and.outline"; case .studio: return "square.stack.3d.up"; case .notes: return "text.bubble" }
    }
    var subtitle: String {
        switch self { case .github: return "在网页里直接改文字"; case .studio: return "图片、视频与社交预览"; case .notes: return "收藏 Agent 的有用内容" }
    }
}

struct NoteListRevealRequest: Equatable, Sendable {
    let token: UUID
    let noteID: String
}

@MainActor
final class AppModel: ObservableObject {
    @Published var section: ShelfSection = .github
    @Published var notes: [NoteSummary] = []
    @Published var selectedIDs: Set<String> = [] {
        didSet { if selectedIDs != oldValue { noteListReveal = nil } }
    }
    @Published var search = "" {
        didSet { if search != oldValue { noteListReveal = nil } }
    }
    @Published private(set) var noteListReveal: NoteListRevealRequest?
    @Published var current: NoteRecord?
    @Published var noteLoading = false
    @Published var hasMore = false
    @Published var errorMessage: String?
    @Published var notice: String? {
        didSet {
            noticeTask?.cancel()
            guard notice != nil else { return }
            noticeTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(4)) }
                catch { return }
                self?.notice = nil
            }
        }
    }
    @Published var hotkeyMessage: String?
    let store: NoteStore?
    let githubBrowser: GitHubBrowserModel
    let websiteEditor: WebsiteEditorModel
    let mediaLibrary: MediaLibrary
    let imageStudio: ImageStudioModel
    let videoStudio: VideoStudioViewModel
    let publicationStudio: PublicationStudioModel
    let creativeWorkspace: CreativeWorkspaceModel
    var notesHaveUnsavedChanges = false {
        didSet { if notesHaveUnsavedChanges { noteListReveal = nil } }
    }
    private var noticeTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var noteGeneration = 0
    private var listGeneration = 0
    private let pageSize = 200
    private var listLoading = false

    init(store: NoteStore? = nil, browser: GitHubBrowserModel? = nil, editor: WebsiteEditorModel? = nil, media: MediaLibrary? = nil, creative: CreativeWorkspaceModel? = nil) {
        self.githubBrowser = browser ?? GitHubBrowserModel()
        self.websiteEditor = editor ?? WebsiteEditorModel()
        let mediaLibrary = creative?.library ?? media ?? MediaLibrary()
        self.mediaLibrary = mediaLibrary
        let image = creative?.image ?? ImageStudioModel(library: mediaLibrary)
        let video = creative?.video ?? VideoStudioViewModel(library: mediaLibrary)
        let publication = creative?.publication ?? PublicationStudioModel(library: mediaLibrary)
        self.imageStudio = image
        self.videoStudio = video
        self.publicationStudio = publication
        self.creativeWorkspace = creative ?? CreativeWorkspaceModel(library: mediaLibrary, image: image, video: video, publication: publication)
        if let store { self.store = store }
        else {
            do { self.store = try NoteStore() }
            catch { self.store = nil; errorMessage = error.localizedDescription }
        }
    }

    func searchChanged() {
        searchTask?.cancel()
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            await reloadNotes()
        }
    }

    func reloadNotes() async {
        guard let store else { return }
        listGeneration += 1
        let generation = listGeneration
        do {
            let result = try await store.list(search: search, limit: pageSize + 1)
            guard generation == listGeneration else { return }
            hasMore = result.count > pageSize
            notes = Array(result.prefix(pageSize))
            // Preserve selections hidden by search, so a draft never disappears silently.
        } catch { errorMessage = error.localizedDescription }
    }

    func loadMore() async {
        guard let store, hasMore, !listLoading else { return }
        listLoading = true
        let generation = listGeneration
        defer { listLoading = false }
        do {
            let result = try await store.list(search: search, limit: pageSize + 1, offset: notes.count)
            guard generation == listGeneration else { return }
            hasMore = result.count > pageSize
            let existing = Set(notes.map(\.id))
            notes.append(contentsOf: result.prefix(pageSize).filter { !existing.contains($0.id) })
        } catch { errorMessage = error.localizedDescription }
    }

    func selectNote(_ id: String?) async {
        noteGeneration += 1
        let generation = noteGeneration
        if current?.id != id { current = nil }
        guard let id, let store else { noteLoading = false; return }
        noteLoading = true
        do {
            let note = try await store.record(id: id)
            guard generation == noteGeneration else { return }
            current = note
        } catch { if generation == noteGeneration { errorMessage = error.localizedDescription } }
        if generation == noteGeneration { noteLoading = false }
    }

    @discardableResult
    func create(body: String, title: String?, source: String?, appendTo: String? = nil) async throws -> NoteRecord {
        guard let store else { throw AppFailure.storageUnavailable }
        let initialSelection = selectedIDs
        let hadUnsavedChanges = notesHaveUnsavedChanges
        let record: NoteRecord
        if let appendTo { record = try await store.append(id: appendTo, body: body, sourceURL: source) }
        else { record = try await store.create(body: body, title: title, sourceURL: source) }
        let maySelectNew = appendTo == nil && !notesHaveUnsavedChanges && selectedIDs == initialSelection
        if maySelectNew { search = "" }
        let revealSearch = search
        var selectedNewRecord = false
        await reloadNotes()
        if maySelectNew, !notesHaveUnsavedChanges, selectedIDs == initialSelection {
            selectedIDs = [record.id]
            await selectNote(record.id)
            selectedNewRecord = true
        } else if current?.id == record.id, !notesHaveUnsavedChanges {
            current = record
        }
        if !hadUnsavedChanges, selectedNewRecord || appendTo != nil {
            let expectedSelection = selectedNewRecord ? Set([record.id]) : initialSelection
            // A same-ID detail read from MainView may still be pending. New
            // row positioning needs the saved selection, not a loaded detail.
            await revealSavedNote(record, selection: expectedSelection, search: revealSearch,
                requiresCurrentRecord: !selectedNewRecord)
        }
        notice = appendTo == nil ? "已收藏" : "已追加内容"
        return record
    }

    func acknowledgeNoteListReveal(token: UUID) {
        guard noteListReveal?.token == token else { return }
        noteListReveal = nil
    }

    private func revealSavedNote(_ record: NoteRecord, selection: Set<String>, search query: String,
                                 requiresCurrentRecord: Bool = true) async {
        func stillReadingSavedNote() -> Bool {
            !notesHaveUnsavedChanges && selectedIDs == selection && selectedIDs.contains(record.id) &&
                (!requiresCurrentRecord || current?.id == record.id) && search == query
        }
        guard stillReadingSavedNote() else { return }
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Use the store's exact search rules rather than duplicating text
            // normalization. A nonmatching append must not move the directory.
            guard let store, let matches = try? await store.list(search: query, limit: pageSize + 1),
                  matches.contains(where: { $0.id == record.id }) else { return }
        }
        guard stillReadingSavedNote() else { return }
        // Another reload may have superseded create's list request. The view
        // consumes this only once the row is present and mounted.
        noteListReveal = NoteListRevealRequest(token: UUID(), noteID: record.id)
    }

    func save(_ note: NoteRecord, title: String, body: String, source: String) async throws {
        guard let store else { throw AppFailure.storageUnavailable }
        let saved = try await store.update(id: note.id, title: title, body: body, sourceURL: source.isEmpty ? nil : source, expectedUpdatedAt: note.updatedAt)
        if current?.id == note.id { current = saved }
        await reloadNotes()
        notice = "修改已保存"
    }

    func deleteCurrent() async {
        guard let current else { return }
        await delete(ids: [current.id])
    }

    func delete(ids: Set<String>) async {
        guard !ids.isEmpty, let store else { return }
        do {
            for id in ids.sorted() {
                try await store.delete(id: id)
                selectedIDs.remove(id)
                if current?.id == id { current = nil }
            }
            await reloadNotes()
            if selectedIDs.isEmpty, let first = notes.first {
                selectedIDs = [first.id]
                await selectNote(first.id)
            }
            notice = "已删除 \(ids.count) 条收藏"
        } catch { errorMessage = error.localizedDescription }
    }

    func copyContent(_ record: NoteRecord) {
        copyText(Self.textContent(record), notice: "已复制全部内容")
    }

    static func textContent(_ record: NoteRecord) -> String {
        ([record.body] + record.followUps.map(\.body)).joined(separator: "\n\n")
    }

    func copyText(_ text: String, notice: String = "已复制原文") {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        self.notice = notice
    }

    func markdown(ids: Set<String>) async throws -> String {
        guard let store else { throw AppFailure.storageUnavailable }
        var records: [NoteRecord] = []
        for id in ids.sorted() { records.append(try await store.record(id: id)) }
        guard !records.isEmpty else { throw AppFailure.noSelection }
        return MarkdownExporter.render(records)
    }

    func copySelected() async {
        do {
            guard let store, !selectedIDs.isEmpty else { throw AppFailure.noSelection }
            var records: [NoteRecord] = []
            for id in selectedIDs.sorted() { records.append(try await store.record(id: id)) }
            copyText(records.map(Self.textContent).joined(separator: "\n\n---\n\n"), notice: "已复制 \(records.count) 条收藏")
        } catch { errorMessage = error.localizedDescription }
    }

    func exportSelected() async {
        await export(ids: selectedIDs)
    }

    func export(ids: Set<String>) async {
        do {
            let text = try await markdown(ids: ids)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Agent上下文.md"
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try text.write(to: url, atomically: true, encoding: .utf8)
            notice = "已导出 \(ids.count) 条收藏"
        } catch { errorMessage = error.localizedDescription }
    }

    func importFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择 UTF-8 文本或 Markdown 文件（最大 10 MiB）"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 10 * 1024 * 1024 else { throw AppFailure.inputTooLarge }
            let text = try String(contentsOf: url, encoding: .utf8)
            AppCoordinator.shared.showCapture(text: text, suggestedTitle: url.deletingPathExtension().lastPathComponent)
        } catch { errorMessage = error.localizedDescription }
    }

}

enum AppFailure: LocalizedError {
    case storageUnavailable, noSelection, inputTooLarge
    var errorDescription: String? {
        switch self {
        case .storageUnavailable: "本机数据库无法打开，请检查文件权限和可用磁盘空间后重启。"
        case .noSelection: "请先选择问答记录。"
        case .inputTooLarge: "文本超过 10 MiB，请拆分后导入。"
        }
    }
}

enum AppResources {
    static let bundle: Bundle = {
        if let url = Bundle.main.url(forResource: "AgentShelf_AgentShelfApp", withExtension: "bundle"), let bundle = Bundle(url: url) { return bundle }
        return .module
    }()
}
