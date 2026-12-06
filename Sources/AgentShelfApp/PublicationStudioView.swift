// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit
import AVKit
import ImageIO
import UniformTypeIdentifiers
import AgentShelfMedia

@MainActor
final class PublicationStudioModel: ObservableObject {
    @Published var draft: PublicationDraft? { didSet { scheduleAutosave() } }
    @Published private(set) var drafts: [PublicationDraft] = []
    @Published private(set) var artifacts: [MediaArtifact] = []
    @Published private(set) var artifactURLs: [String: URL] = [:]
    @Published private(set) var isSaving = false
    @Published private(set) var isBusy = false
    @Published var errorMessage: String?
    @Published private(set) var status = "文案和素材仅保存在本机"
    private var baseline: PublicationDraft?
    private var autosaveTask: Task<Void, Never>?
    private var saveOperation: (UUID, Task<Bool, Never>)?
    private var applyingStorage = false
    private var autosaveBlocked = false
    private var started = false
    private var lastSaveError: Error?
    var artifactScope: Set<String>?
    var artifactIDsScope: Set<String>?
    let library: MediaLibrary
    let store: PublicationStore

    init(library: MediaLibrary, store: PublicationStore = PublicationStore()) {
        self.library = library; self.store = store
    }
    var isDirty: Bool { draft != nil && draft != baseline }
    var selectedImages: [MediaArtifact] {
        (draft?.orderedImageIDs ?? []).compactMap { id in artifacts.first { $0.id == id } }
    }
    var availableImages: [MediaArtifact] { artifacts.filter { $0.kind == .image } }
    var availableVideos: [MediaArtifact] { artifacts.filter { $0.kind == .video } }

    func start() async {
        if started { await refreshLibrary(); return }; started = true
        isBusy = true; defer { isBusy = false }
        await refreshLibrary()
        do {
            drafts = try await store.list()
            if let first = drafts.first { adopt(first) }
            else { applyingStorage = true; draft = PublicationDraft(); applyingStorage = false }
        } catch { errorMessage = error.localizedDescription }
    }
    func refreshLibrary() async {
        do {
            let values = try await library.listArtifacts().filter {
                (artifactScope == nil && artifactIDsScope == nil) ||
                artifactScope?.contains($0.projectID) == true || artifactIDsScope?.contains($0.id) == true
            }
            var urls: [String: URL] = [:]
            for value in values {
                try Task.checkCancellation()
                // A missing/damaged artifact remains visibly unavailable instead
                // of turning a relative path into an unchecked file URL.
                if let url = try? await library.artifactURL(id: value.id) { urls[value.id] = url }
            }
            artifacts = values; artifactURLs = urls
        } catch is CancellationError { }
        catch { errorMessage = error.localizedDescription }
    }
    func newDraft() async {
        do { _ = try await create(platform: draft?.platform ?? .xiaohongshu, format: draft?.format ?? .imagePost) }
        catch { errorMessage = error.localizedDescription }
    }
    func open(id: String) async {
        do { try await selectDraft(id: id) }
        catch { errorMessage = error.localizedDescription }
    }
    /// Workspace-owned selection. A failed save never replaces the active text.
    func selectDraft(id: String, forceReload: Bool = false) async throws {
        guard forceReload || id != draft?.id else { return }
        try await preserveBeforeLeaving()
        let selected = try await store.load(id: id)
        started = true; adopt(selected); errorMessage = nil
        if let latest = try? await store.list() { drafts = latest }
    }
    @discardableResult
    func create(platform: PublicationPlatform = .xiaohongshu, format: PublicationFormat = .imagePost,
                title: String = "", body: String = "") async throws -> PublicationDraft {
        try await preserveBeforeLeaving()
        let created = try await store.create(platform: platform, format: format, title: title, body: body)
        started = true; adopt(created); errorMessage = nil
        if let latest = try? await store.list() { drafts = latest }
        return created
    }
    func reloadCurrent() async {
        guard !isBusy, let draft, draft.revision > 0 else { return }
        autosaveTask?.cancel(); autosaveTask = nil
        if let operation = saveOperation { _ = await operation.1.value }
        do { adopt(try await store.load(id: draft.id)); errorMessage = nil }
        catch { errorMessage = error.localizedDescription }
    }
    func save() async -> Bool {
        autosaveTask?.cancel(); autosaveTask = nil
        if let operation = saveOperation {
            let result = await operation.1.value
            if saveOperation?.0 == operation.0 { saveOperation = nil }
            guard result else { return false }
            return isDirty ? await save() : true
        }
        guard isDirty else { return true }
        let token = UUID()
        let task = Task { [weak self] in await self?.performSave() ?? false }
        saveOperation = (token, task)
        let result = await task.value
        if saveOperation?.0 == token { saveOperation = nil }
        return result
    }
    private func performSave() async -> Bool {
        guard let candidate = draft else { return true }
        isSaving = true; defer { isSaving = false }
        do {
            let saved: PublicationDraft
            if candidate.revision == 0 { saved = try await store.create(candidate) }
            else { saved = try await store.save(candidate, expectedRevision: candidate.revision) }
            // Typing continues during background saving. Advance its version but
            // preserve text entered after the immutable save snapshot was made.
            if let current = draft, current.id == candidate.id {
                applyingStorage = true; baseline = saved
                draft = current == candidate ? saved : PublicationDraft(id: saved.id, revision: saved.revision,
                    platform: current.platform, format: current.format, title: current.title, body: current.body,
                    topics: current.topics, orderedImageIDs: current.orderedImageIDs,
                    videoArtifactID: current.videoArtifactID, coverArtifactID: current.coverArtifactID,
                    createdAt: saved.createdAt, updatedAt: saved.updatedAt)
                applyingStorage = false; autosaveBlocked = false
            }
            if let latest = try? await store.list() { drafts = latest }
            status = "已保存草稿 · 版本 \(saved.revision)"; errorMessage = nil; lastSaveError = nil
            if isDirty { scheduleAutosave() }
            return true
        } catch {
            autosaveBlocked = true; errorMessage = error.localizedDescription; lastSaveError = error
            status = "保存未完成，当前输入已保留"; return false
        }
    }
    func saveAsCopy() async {
        guard !isBusy else { return }
        if let operation = saveOperation { _ = await operation.1.value }
        guard let value = draft else { return }
        isBusy = true; defer { isBusy = false }
        do {
            let copy = PublicationDraft(platform: value.platform, format: value.format, title: value.title,
                body: value.body, topics: value.topics, orderedImageIDs: value.orderedImageIDs,
                videoArtifactID: value.videoArtifactID, coverArtifactID: value.coverArtifactID)
            adopt(try await store.create(copy)); drafts = try await store.list()
            errorMessage = nil; status = "已另存副本，原草稿未覆盖"
        } catch { errorMessage = error.localizedDescription }
    }
    private func adopt(_ value: PublicationDraft) {
        autosaveTask?.cancel(); autosaveTask = nil
        applyingStorage = true; baseline = value; draft = value
        applyingStorage = false; autosaveBlocked = false; lastSaveError = nil
        status = "已读取草稿 · 版本 \(value.revision)"
    }
    private func scheduleAutosave() {
        guard !applyingStorage, !autosaveBlocked, isDirty else { return }
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(600)); try Task.checkCancellation() }
            catch { return }
            guard let self else { return }
            self.autosaveTask = nil
            _ = await self.save()
        }
    }
    func addImage(id: String) {
        guard draft != nil, availableImages.contains(where: { $0.id == id }), !(draft?.orderedImageIDs.contains(id) ?? true) else { return }
        draft?.orderedImageIDs.append(id)
    }
    func moveImage(id: String, delta: Int) {
        guard let index = draft?.orderedImageIDs.firstIndex(of: id), let count = draft?.orderedImageIDs.count,
              (0..<count).contains(index + delta) else { return }
        draft?.orderedImageIDs.swapAt(index, index + delta)
    }
    func importFiles() async {
        guard !isBusy else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .movie, .video]
        panel.message = "导入您自己的图片或视频；原件保持不变。"
        guard panel.runModal() == .OK else { return }
        isBusy = true; defer { isBusy = false }
        do {
            var imported: [MediaArtifact] = []
            for url in panel.urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let asset = try await library.importAsset(from: url)
                imported.append(try await library.artifact(fromAssetID: asset.id))
            }
            await refreshLibrary()
            for artifact in imported {
                if artifact.kind == .image, draft?.format == .imagePost { addImage(id: artifact.id) }
                else if artifact.kind == .video, draft?.format == .videoPost { draft?.videoArtifactID = artifact.id }
            }
            status = "已导入 \(imported.count) 个素材副本"
        } catch { errorMessage = error.localizedDescription }
    }
    func copyText() {
        guard let draft else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(draft.copyText, forType: .string)
        status = "已复制标题、正文与话题"
    }
    func exportPackage() async {
        guard !isBusy, await save(), let draft else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.message = "选择父文件夹；将新建文案素材包，不覆盖现有内容。"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let scoped = parent.startAccessingSecurityScopedResource()
        defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
        isBusy = true; defer { isBusy = false }
        do {
            var urls: [String: URL] = [:]
            for id in draft.exportArtifactIDs { urls[id] = try await library.artifactURL(id: id) }
            let destination = parent.appendingPathComponent("AgentShelf-\(draft.platform.rawValue)-\(draft.id.prefix(8))-v\(draft.revision)-\(UUID().uuidString.prefix(6))")
            let receipt = try await store.exportPackage(id: draft.id, expectedRevision: draft.revision, to: destination, artifacts: urls)
            status = "已导出 \(receipt.files.count) 个文件；尚未发布"
            NSWorkspace.shared.activateFileViewerSelecting([receipt.destination])
        } catch { errorMessage = error.localizedDescription }
    }
    func preserveBeforeLeaving() async throws {
        guard !isBusy else { throw MediaError.invalid("素材操作尚未完成，请等待完成后再切换或退出。") }
        autosaveTask?.cancel(); autosaveTask = nil
        guard await save() else { throw lastSaveError ?? MediaError.disk }
        // Background typing can advance the input while a snapshot saves.
        // Finish the latest input rather than treating an older save as success.
        while isDirty {
            guard await save() else { throw lastSaveError ?? MediaError.disk }
        }
    }
    func prepareForTermination() async throws { try await preserveBeforeLeaving() }
}

struct PublicationStudioView: View {
    @StateObject private var model: PublicationStudioModel
    @State private var previewMode = PublicationPreviewMode.feed
    @State private var selectedImage = 0
    @State private var confirmReload = false
    private let managesDraftSelection: Bool
    private let importAction: (() -> Void)?
    private let phoneLayoutObserver: (([PublicationPhoneRegion: CGRect]) -> Void)?
    private let projectDrafts: [PublicationDraft]?
    private let selectProjectDraft: ((String) -> Void)?
    private let createProjectDraft: ((PublicationPlatform, PublicationFormat) -> Void)?

    init(library: MediaLibrary, store: PublicationStore = PublicationStore()) {
        _model = StateObject(wrappedValue: PublicationStudioModel(library: library, store: store))
        managesDraftSelection = true; importAction = nil; phoneLayoutObserver = nil
        projectDrafts = nil; selectProjectDraft = nil; createProjectDraft = nil
    }
    init(model: PublicationStudioModel, managesDraftSelection: Bool = true, importAction: (() -> Void)? = nil,
         phoneLayoutObserver: (([PublicationPhoneRegion: CGRect]) -> Void)? = nil,
         projectDrafts: [PublicationDraft]? = nil, selectProjectDraft: ((String) -> Void)? = nil,
         createProjectDraft: ((PublicationPlatform, PublicationFormat) -> Void)? = nil) {
        _model = StateObject(wrappedValue: model); self.managesDraftSelection = managesDraftSelection; self.importAction = importAction
        self.phoneLayoutObserver = phoneLayoutObserver
        self.projectDrafts = projectDrafts; self.selectProjectDraft = selectProjectDraft; self.createProjectDraft = createProjectDraft
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Divider()
            GeometryReader { geometry in
                if managesDraftSelection, geometry.size.width >= 1000 {
                    HSplitView {
                        draftList.frame(minWidth: 170, idealWidth: 200, maxWidth: 250)
                        editor.frame(minWidth: 300)
                        phonePreview.frame(minWidth: 320, idealWidth: 360, maxWidth: 420)
                    }
                } else {
                    VStack(spacing: 0) {
                        if managesDraftSelection { compactDraftPicker.padding(10); Divider() }
                        if geometry.size.width >= 620 {
                            HSplitView {
                                editor.frame(minWidth: 280, maxWidth: .infinity)
                                phonePreview.frame(minWidth: 300, idealWidth: 350, maxWidth: 380)
                            }
                        } else {
                            ScrollView { VStack(spacing: 18) { editor; phonePreview.frame(minHeight: 640) } }
                        }
                    }
                }
            }
            Divider()
            HStack {
                if model.isSaving || model.isBusy { ProgressView().controlSize(.small) }
                Text(model.status).font(.caption).foregroundStyle(.black).lineLimit(2)
                Spacer()
                Text("模拟预览 · 不会自动发布").font(.caption).foregroundStyle(.black)
            }.padding(.horizontal, 14).padding(.vertical, 9)
        }
        .task { await model.start() }
        .onDisappear {
            Task { do { try await model.preserveBeforeLeaving() }
                catch { model.errorMessage = error.localizedDescription } }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("publication.workspace")
        .confirmationDialog("重新读取会放弃当前尚未保存的输入。", isPresented: $confirmReload) {
            Button("重新读取", role: .destructive) { Task { await model.reloadCurrent() } }
            Button("取消", role: .cancel) { }
        }
        .onChange(of: model.draft?.id) { _, _ in selectedImage = 0 }
    }
    private var topBar: some View {
        StudioAdaptiveToolbar {
            Label("内容工作台", systemImage: "iphone.gen3").font(.headline)
            if let projectDrafts {
                Picker("项目草稿", selection: Binding(get: { model.draft?.id ?? "" }, set: { selectProjectDraft?($0) })) {
                    ForEach(projectDrafts) { saved in
                        let draft = model.draft?.id == saved.id ? model.draft! : saved
                        Text(draft.profile.title + " · " + String(draft.title.prefix(16))).tag(draft.id)
                    }
                }.labelsHidden().frame(width: 210)
                Menu("新增草稿") {
                    ForEach(PublicationPlatform.allCases) { platform in
                        Menu(platform.title) {
                            ForEach(PublicationFormat.allCases) { format in
                                Button(format.title) { createProjectDraft?(platform, format) }
                            }
                        }
                    }
                }
            }
        } trailing: {
          HStack(spacing: 10) {
            if managesDraftSelection { Button("新草稿", systemImage: "plus") { Task { await model.newDraft() } } }
            if !managesDraftSelection {
                Button("刷新素材", systemImage: "arrow.clockwise") { Task { await model.refreshLibrary() } }
            }
            Button("保存", systemImage: "square.and.arrow.down") { Task { _ = await model.save() } }
                .disabled(model.draft == nil || model.isSaving)
            Button("复制文案", systemImage: "doc.on.doc", action: model.copyText).disabled(model.draft == nil)
            Button("导出素材包", systemImage: "shippingbox") { Task { await model.exportPackage() } }.disabled(model.draft == nil)
          }
        }.buttonStyle(.bordered).padding(14).disabled(model.isBusy)
    }
    private var compactDraftPicker: some View {
        HStack {
            Picker("草稿", selection: Binding(get: { model.draft?.id ?? "" }, set: { id in Task { await model.open(id: id) } })) {
                if let draft = model.draft, draft.revision == 0 { Text("未保存的新草稿").tag(draft.id) }
                ForEach(model.drafts) { Text(draftTitle($0)).lineLimit(1).tag($0.id) }
            }.labelsHidden().frame(minWidth: 0, maxWidth: .infinity).clipped()
            Button("刷新素材库", systemImage: "arrow.clockwise") { Task { await model.refreshLibrary() } }
        }
    }
    private var draftList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("本机草稿").font(.headline).padding(.horizontal, 12).padding(.top, 14)
            List {
                ForEach(model.drafts) { draft in
                    Button { Task { await model.open(id: draft.id) } } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(draftTitle(draft)).lineLimit(2)
                            Text("\(draft.profile.title) · v\(draft.revision)").font(.caption).foregroundStyle(.black)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                    }.buttonStyle(.plain).listRowBackground(model.draft?.id == draft.id ? Color.accentColor.opacity(0.13) : Color.clear)
                }
            }
            Button("刷新素材库", systemImage: "arrow.clockwise") { Task { await model.refreshLibrary() } }.padding(12)
        }
    }
    private func draftTitle(_ draft: PublicationDraft) -> String { draft.title.isEmpty ? "未命名内容" : String(draft.title.prefix(80)) }
    private func binding<Value>(_ path: WritableKeyPath<PublicationDraft, Value>, fallback: Value) -> Binding<Value> {
        Binding(get: { model.draft?[keyPath: path] ?? fallback }, set: { model.draft?[keyPath: path] = $0 })
    }
    private var editor: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let message = model.errorMessage {
                    VStack(alignment: .leading, spacing: 9) {
                        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled)
                        HStack {
                            Button("另存副本") { Task { await model.saveAsCopy() } }
                            Button("重新读取") { confirmReload = true }.disabled(model.draft?.revision == 0)
                        }
                    }.padding(12).background(Color.red.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                }
                HStack {
                    Picker("平台", selection: binding(\.platform, fallback: .xiaohongshu)) {
                        ForEach(PublicationPlatform.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("形式", selection: binding(\.format, fallback: .imagePost)) {
                        ForEach(PublicationFormat.allCases) { Text($0.title).tag($0) }
                    }
                }
                Text("粘贴大模型生成的文案，按需要修改并搭配您自己的素材。")
                    .font(.caption).foregroundStyle(.black)
                VStack(alignment: .leading, spacing: 6) {
                    Text("标题").font(.headline)
                    BlackPlaceholderTextField("标题（可以稍后补充）", text: binding(\.title, fallback: ""))
                        .textFieldStyle(.roundedBorder).accessibilityIdentifier("publication.title")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("正文").font(.headline)
                    TextEditor(text: binding(\.body, fallback: "")).font(.body)
                        .frame(minHeight: 210).padding(5).background(.white)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.black.opacity(0.2)))
                        .accessibilityIdentifier("publication.body")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("话题").font(.headline)
                    BlackPlaceholderTextField("用空格或换行分隔，无需输入 #", text: Binding(get: { model.draft?.topics.joined(separator: " ") ?? "" }, set: {
                        model.draft?.topics = $0.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                    })).textFieldStyle(.roundedBorder)
                }
                materialEditor
                Text(model.draft?.profile.previewNotice ?? "").font(.caption).foregroundStyle(.black)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }.disabled(model.isBusy || model.draft == nil)
    }
    @ViewBuilder private var materialEditor: some View {
        HStack {
            Text("素材").font(.headline)
            Spacer()
            Button("导入自有素材…", systemImage: "plus") { if let importAction { importAction() } else { Task { await model.importFiles() } } }
        }
        Text(model.draft?.profile.materialHint ?? "").font(.caption).foregroundStyle(.black)
        if model.draft?.format == .imagePost {
            Menu("从图片产物库添加") {
                ForEach(model.availableImages) { artifact in
                    Button(artifact.displayName) { model.addImage(id: artifact.id) }
                        .disabled(model.draft?.orderedImageIDs.contains(artifact.id) == true)
                }
                if model.availableImages.isEmpty { Text("尚无图片，请先导入或从图片工作台导出") }
            }
            ForEach(Array((model.draft?.orderedImageIDs ?? []).enumerated()), id: \.element) { index, id in
                HStack(spacing: 10) {
                    PublicationImage(url: model.artifactURLs[id]).frame(width: 48, height: 54).clipped()
                    Text("\(index + 1). " + (model.artifacts.first { $0.id == id }?.displayName ?? "素材不可用"))
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    Button { model.moveImage(id: id, delta: -1) } label: { Image(systemName: "arrow.up") }
                        .disabled(index == 0).help("前移图片")
                    Button { model.moveImage(id: id, delta: 1) } label: { Image(systemName: "arrow.down") }
                        .disabled(index == (model.draft?.orderedImageIDs.count ?? 0) - 1).help("后移图片")
                    Button { model.draft?.orderedImageIDs.removeAll { $0 == id } } label: { Image(systemName: "xmark") }.help("移除引用，原件保留")
                }.padding(8).background(Color.black.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
            }
        } else {
            Picker("视频", selection: binding(\.videoArtifactID, fallback: nil)) {
                Text("请选择视频").tag(String?.none)
                ForEach(model.availableVideos) { Text($0.displayName).tag(Optional($0.id)) }
            }
            Picker("封面", selection: binding(\.coverArtifactID, fallback: nil)) {
                Text("使用视频画面").tag(String?.none)
                ForEach(model.availableImages) { Text($0.displayName).tag(Optional($0.id)) }
            }
        }
        ForEach(model.draft?.materialWarnings ?? [], id: \.self) { message in
            Label(message, systemImage: "info.circle").font(.caption).foregroundStyle(.black)
        }
    }
    private var phonePreview: some View {
        PublicationPhonePanel(draft: model.draft, urls: model.artifactURLs,
                              mode: $previewMode, selectedImage: $selectedImage, onLayout: phoneLayoutObserver)
    }
}

enum PublicationPreviewMode: Hashable { case feed, detail }

/// The 393×852 logical canvas has the same portrait aspect ratio as the
/// iPhone 15 display (1179×2556 pixels), not its physical enclosure dimensions.
/// Apple specification: https://support.apple.com/en-us/111831
struct PhonePreviewLayout {
    static let logicalSize = CGSize(width: 393, height: 852)
    let scale: CGFloat
    let size: CGSize
    init(available: CGSize) {
        let width = available.width.isFinite ? max(0, available.width) : 0
        let height = available.height.isFinite ? max(0, available.height) : 0
        scale = min(width / Self.logicalSize.width, height / Self.logicalSize.height)
        size = CGSize(width: Self.logicalSize.width * scale, height: Self.logicalSize.height * scale)
    }
}

enum PublicationPhoneRegion: Hashable {
    case panel, controls, availableCanvas, canvas, status, pageHeader, contentViewport, bodyText, footer, video
}

private struct PublicationPhoneRegions: PreferenceKey {
    static var defaultValue: [PublicationPhoneRegion: Anchor<CGRect>] = [:]
    static func reduce(value: inout [PublicationPhoneRegion: Anchor<CGRect>],
                       nextValue: () -> [PublicationPhoneRegion: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private extension View {
    func phoneRegion(_ region: PublicationPhoneRegion) -> some View {
        transformAnchorPreference(key: PublicationPhoneRegions.self, value: .bounds) { regions, anchor in
            regions[region] = anchor
        }
    }
}

/// Production panel shared with real-window layout regression tests. Geometry
/// callbacks resolve actual rendered anchors, including scaling and scrolling.
struct PublicationPhonePanel: View {
    let draft: PublicationDraft?
    let urls: [String: URL]
    @Binding var mode: PublicationPreviewMode
    @Binding var selectedImage: Int
    var onLayout: (([PublicationPhoneRegion: CGRect]) -> Void)? = nil

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("手机预览").font(.headline)
                Spacer(minLength: 4)
                Picker("预览位置", selection: $mode) {
                    Text("信息流").tag(PublicationPreviewMode.feed)
                    Text("详情").tag(PublicationPreviewMode.detail)
                }.pickerStyle(.segmented).frame(maxWidth: 180)
            }.phoneRegion(.controls)
            GeometryReader { viewport in
                let layout = PhonePreviewLayout(available: viewport.size)
                if let draft, layout.scale > 0 {
                    PublicationPhone(draft: draft, urls: urls, mode: mode, selectedImage: $selectedImage)
                        .frame(width: PhonePreviewLayout.logicalSize.width, height: PhonePreviewLayout.logicalSize.height)
                        .phoneRegion(.canvas)
                        .scaleEffect(layout.scale, anchor: .topLeading)
                        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }.phoneRegion(.availableCanvas)
            Text("仅模拟内容呈现，不代表官方界面或发布结果。")
                .font(.caption).foregroundStyle(.black).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16).frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .background(Color.black.opacity(0.025)).phoneRegion(.panel)
        .overlayPreferenceValue(PublicationPhoneRegions.self) { anchors in
            GeometryReader { proxy in
                let origin = proxy.frame(in: .global).origin
                let frames = anchors.mapValues { proxy[$0].offsetBy(dx: origin.x, dy: origin.y) }
                Color.clear
                    .onAppear { onLayout?(frames) }
                    .onChange(of: frames) { _, value in onLayout?(value) }
            }.allowsHitTesting(false)
        }
    }
}

private struct PublicationPhone: View {
    let draft: PublicationDraft
    let urls: [String: URL]
    let mode: PublicationPreviewMode
    @Binding var selectedImage: Int
    private var isDouyin: Bool { draft.platform == .douyin }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("9:41").font(.caption.bold())
                Spacer()
                Capsule().fill(.black).frame(width: 68, height: 18)
                Spacer()
                Image(systemName: "battery.100percent").font(.caption)
            }.padding(.horizontal, 18).padding(.vertical, 10).phoneRegion(.status)
            HStack {
                if mode == .detail { Image(systemName: "chevron.left") }
                Text(previewTitle)
                    .font(.subheadline.bold())
                Spacer()
                Image(systemName: "magnifyingglass")
            }.padding(14).phoneRegion(.pageHeader)
            Divider()
            GeometryReader { viewport in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if isDouyin, mode == .feed {
                        ZStack(alignment: .bottomLeading) {
                            media.frame(height: max(1, viewport.size.height)).frame(maxWidth: .infinity)
                            LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .center, endPoint: .bottom)
                                .allowsHitTesting(false)
                            VStack(alignment: .leading, spacing: 9) {
                                Text("@我的内容").font(.subheadline.bold())
                                if !draft.title.isEmpty { Text(verbatim: draft.title).font(.headline).lineLimit(2) }
                                Text(verbatim: draft.body).font(.system(size: 14)).lineSpacing(4).lineLimit(3)
                                    .phoneRegion(.bodyText)
                                if !draft.topics.isEmpty { Text(verbatim: topicText).font(.caption).lineLimit(2) }
                                HStack(spacing: 24) { Image(systemName: "heart"); Image(systemName: "bubble"); Image(systemName: "star") }
                            }.foregroundStyle(.white).padding(15)
                        }
                    } else {
                        media
                        VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 7) {
                            Image(systemName: "person.crop.circle.fill").font(.title2)
                            Text("我的内容").font(.caption.bold())
                            Spacer()
                            Image(systemName: "ellipsis")
                        }
                        if !draft.title.isEmpty { Text(verbatim: draft.title).font(.headline).textSelection(.enabled) }
                        Text(verbatim: draft.body).font(.system(size: 14)).lineSpacing(4)
                            .lineLimit(mode == .feed ? 5 : nil).textSelection(.enabled).phoneRegion(.bodyText)
                        if !draft.topics.isEmpty {
                            Text(verbatim: topicText)
                                .font(.system(size: 13)).foregroundStyle(isDouyin ? Color.cyan : Color.blue).textSelection(.enabled)
                        }
                        HStack(spacing: 22) {
                            Label("喜欢", systemImage: "heart")
                            Label("收藏", systemImage: "star")
                            Label("评论", systemImage: "bubble")
                        }.font(.caption).padding(.top, 8)
                    }.padding(.horizontal, 14).padding(.bottom, 20)
                    }
                }
            }
            }.phoneRegion(.contentViewport)
            Divider()
            HStack { Text(mode == .feed ? "首页     消息     我的" : "说点什么…"); Spacer(); Image(systemName: "square.and.arrow.up") }
                .font(.caption).padding(15).phoneRegion(.footer)
        }
        .foregroundStyle(isDouyin ? Color.white : Color.black).background(isDouyin ? Color.black : Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 30))
        .overlay(RoundedRectangle(cornerRadius: 30).strokeBorder(Color.black, lineWidth: 5))
        .onChange(of: draft.orderedImageIDs.count) { _, count in selectedImage = min(selectedImage, max(0, count - 1)) }
    }
    private var topicText: String { draft.topics.map { $0.hasPrefix("#") ? $0 : "#" + $0 }.joined(separator: " ") }
    private var previewTitle: String {
        switch draft.platform {
        case .douyin: return mode == .feed ? "推荐 · 模拟" : "内容详情 · 模拟"
        case .xiaohongshu: return mode == .feed ? "发现 · 模拟" : "笔记详情 · 模拟"
        case .wechatChannels: return mode == .feed ? "视频号 · 模拟" : "视频详情 · 模拟"
        }
    }
    @ViewBuilder private var media: some View {
        if draft.format == .videoPost {
            PublicationVideo(url: draft.videoArtifactID.flatMap { urls[$0] }, cover: draft.coverArtifactID.flatMap { urls[$0] })
                .aspectRatio(9.0 / 16.0, contentMode: .fit).clipped().phoneRegion(.video)
        } else { imageCarousel }
    }
    private var imageCarousel: some View {
        VStack(spacing: 8) {
            let index = min(selectedImage, max(0, draft.orderedImageIDs.count - 1))
            let id = draft.orderedImageIDs.indices.contains(index) ? draft.orderedImageIDs[index] : nil
            PublicationImage(url: id.flatMap { urls[$0] }).aspectRatio(isDouyin ? 9.0 / 16.0 : 3.0 / 4.0, contentMode: .fit)
                .frame(maxWidth: .infinity).background(Color.black.opacity(0.04))
            if draft.orderedImageIDs.count > 1 {
                HStack {
                    Button { selectedImage = max(0, index - 1) } label: { Image(systemName: "chevron.left") }.disabled(index == 0)
                    Spacer()
                    Text("\(index + 1) / \(draft.orderedImageIDs.count)").font(.caption)
                    Spacer()
                    Button { selectedImage = min(draft.orderedImageIDs.count - 1, index + 1) } label: { Image(systemName: "chevron.right") }
                        .disabled(index == draft.orderedImageIDs.count - 1)
                }.buttonStyle(.plain).padding(.horizontal, 18)
            }
        }
    }
}

private struct PublicationImage: View {
    let url: URL?
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else {
                Rectangle().fill(Color.black.opacity(0.04))
                VStack(spacing: 8) {
                    Image(systemName: "photo").font(.largeTitle)
                    Text(url == nil ? "添加您的图片" : "图片暂不可预览").font(.caption)
                }.foregroundStyle(.black)
            }
        }.task(id: url) {
            image = nil
            guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 900
                  ] as CFDictionary) else { return }
            image = NSImage(cgImage: thumbnail, size: .zero)
        }
    }
}

private struct PublicationVideo: View {
    let url: URL?
    let cover: URL?
    @State private var player: AVPlayer?
    @State private var playing = false
    var body: some View {
        ZStack {
            Color.black
            if playing, let player { NativeVideoPlayer(player: player) }
            else {
                if let cover { PublicationImage(url: cover) }
                else if let player { NativeVideoPlayer(player: player).allowsHitTesting(false) }
                VStack(spacing: 10) {
                    Button { playing = true; player?.play() } label: {
                        Image(systemName: "play.circle.fill").font(.system(size: 54)).foregroundStyle(.white)
                            .shadow(radius: 4)
                    }.buttonStyle(.plain).disabled(url == nil).accessibilityLabel("播放本机视频")
                    if url == nil { Text("选择您的视频").foregroundStyle(.white).font(.caption) }
                }
            }
        }.task(id: url) { player?.pause(); playing = false; player = url.map { AVPlayer(url: $0) } }
            .onDisappear { player?.pause(); playing = false }
    }
}
