import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AgentShelfCore

enum ShelfSection: String, CaseIterable, Identifiable {
    case github, notes
    var id: String { rawValue }
    var title: String { self == .notes ? String(localized: "app.notes", bundle: AppResources.bundle) : "网站编辑" }
    var icon: String { self == .notes ? "text.bubble" : "pencil.and.outline" }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var section: ShelfSection = .github
    @Published var notes: [NoteSummary] = []
    @Published var selectedIDs: Set<String> = []
    @Published var search = ""
    @Published var current: NoteRecord?
    @Published var noteLoading = false
    @Published var hasMore = false
    @Published var errorMessage: String?
    @Published var notice: String?
    @Published var hotkeyMessage: String?
    let store: NoteStore?
    let githubBrowser = GitHubBrowserModel()
    let websiteEditor = WebsiteEditorModel()
    private var searchTask: Task<Void, Never>?
    private var noteGeneration = 0
    private var listGeneration = 0
    private let pageSize = 200
    private var listLoading = false

    init() {
        do { store = try NoteStore() }
        catch { store = nil; errorMessage = error.localizedDescription }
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
        current = nil
        guard let id, let store else { noteLoading = false; return }
        noteLoading = true
        do {
            let note = try await store.record(id: id)
            guard generation == noteGeneration else { return }
            current = note
        } catch { if generation == noteGeneration { errorMessage = error.localizedDescription } }
        if generation == noteGeneration { noteLoading = false }
    }

    func create(body: String, title: String?, source: String?, appendTo: String? = nil) async throws {
        guard let store else { throw AppFailure.storageUnavailable }
        let record: NoteRecord
        if let appendTo { record = try await store.append(id: appendTo, body: body, sourceURL: source) }
        else { record = try await store.create(body: body, title: title, sourceURL: source) }
        await reloadNotes()
        if current?.id == record.id { current = record }
        notice = appendTo == nil ? "已保存问答" : "已追加后续问答"
    }

    func save(_ note: NoteRecord, title: String, body: String, source: String) async throws {
        guard let store else { throw AppFailure.storageUnavailable }
        let saved = try await store.update(id: note.id, title: title, body: body, sourceURL: source.isEmpty ? nil : source, expectedUpdatedAt: note.updatedAt)
        if current?.id == note.id { current = saved }
        await reloadNotes()
        notice = "修改已保存"
    }

    func deleteCurrent() async {
        guard let current, let store else { return }
        do {
            try await store.delete(id: current.id)
            selectedIDs.remove(current.id)
            self.current = nil
            await reloadNotes()
        } catch { errorMessage = error.localizedDescription }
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
            let text = try await markdown(ids: selectedIDs)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            notice = "已复制 \(selectedIDs.count) 条记录的 Markdown 上下文"
        } catch { errorMessage = error.localizedDescription }
    }

    func exportSelected() async {
        do {
            let text = try await markdown(ids: selectedIDs)
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Agent上下文.md"
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try text.write(to: url, atomically: true, encoding: .utf8)
            notice = "已导出 \(selectedIDs.count) 条记录"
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
