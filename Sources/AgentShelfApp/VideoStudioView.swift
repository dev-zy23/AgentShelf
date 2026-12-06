import AppKit
import AVFoundation
import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import AgentShelfMedia

@MainActor
final class VideoStudioViewModel: ObservableObject {
    let library: MediaLibrary
    @Published var recipe = VideoRecipe() { didSet { scheduleSave() } }
    @Published var title = "新视频作品" { didSet { scheduleSave() } }
    @Published private(set) var assets: [MediaAsset] = []
    @Published private(set) var projects: [MediaProject] = []
    @Published private(set) var project: MediaProject?
    @Published private(set) var player: AVPlayer? { didSet { playback.attach(player) } }
    let playback = VideoPlaybackObserver()
    @Published private(set) var progress = 0.0
    @Published private(set) var working = false
    @Published private(set) var phase = ""
    @Published private(set) var recordingStarted: Date?
    @Published private(set) var switching = false
    @Published private(set) var terminating = false
    @Published private(set) var recordingNeedsSave = false
    @Published var error: String?
    @Published var notice: String?
    private let renderer = VideoRenderer()
    private var work: Task<Void, Never>?
    private var autoSave: Task<Void, Never>?
    private var saves: Task<MediaProject, Error>?
    private var selection: Task<Void, Never>?
    private var recordingCommit: Task<Void, Error>?
    private var recordingAsset: MediaAsset?
    private var recordingClipID: String?
    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?
    private var previewURL: URL?
    private var previewRecipe: VideoRecipe?
    private var renderedProject: MediaProject?
    private var playbackDurationChanges: AnyCancellable?

    init(library: MediaLibrary) {
        self.library = library
        playbackDurationChanges = playback.$duration.removeDuplicates().dropFirst().sink { [weak self] _ in self?.objectWillChange.send() }
    }
    var recording: Bool { recordingStarted != nil }
    var dirty: Bool { project?.title != title || (try? project?.decodeRecipe(VideoRecipe.self)) != recipe }
    var estimatedDuration: Double {
        recipe.clips.reduce(0) { value, clip in
            value + max(0, (clip.trimEnd ?? asset(clip.assetID)?.duration ?? 0) - clip.trimStart) / max(0.25, clip.speed)
        }
    }
    var previewIsCurrent: Bool {
        guard var rendered = previewRecipe, player != nil else { return false }
        rendered.coverTime = recipe.coverTime
        return rendered == recipe
    }
    var timelineRecipe: VideoRecipe { player != nil ? previewRecipe ?? recipe : recipe }
    var timelineClipDurations: [Double] {
        timelineRecipe.clips.map { max(0, ($0.trimEnd ?? asset($0.assetID)?.duration ?? 0) - $0.trimStart) / max(0.25, $0.speed) }
    }
    var timelineDuration: Double {
        if player != nil, playback.duration > 0 { return playback.duration }
        return timelineClipDurations.reduce(0, +)
    }
    func asset(_ id: String) -> MediaAsset? { assets.first { $0.id == id } }

    func load() async {
        do { assets = try await library.listAssets(); projects = try await library.listProjects(kind: .video) }
        catch { self.error = error.localizedDescription }
    }
    func scheduleSave() {
        guard !terminating, !switching, dirty, !recipe.assetIDs.isEmpty || project != nil else { return }
        autoSave?.cancel()
        autoSave = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(600))
                guard let self else { return }
                _ = try await persist(recipe: recipe, title: title)
            } catch is CancellationError { }
            catch { self?.error = error.localizedDescription }
        }
    }
    private func enqueueSave(recipe value: VideoRecipe, title name: String, asNew: Bool = false) -> Task<MediaProject, Error> {
        let previous = saves
        let task = Task { @MainActor [self] in
            _ = try? await previous?.value
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "未命名视频" : name
            let ids = value.assetIDs.isEmpty ? project?.assetIDs ?? [] : value.assetIDs
            let saved: MediaProject
            if var current = project, !asNew {
                if current.title == name, current.assetIDs == ids, (try? current.decodeRecipe(VideoRecipe.self)) == value { return current }
                let expected = current.revision
                current.title = name; current.assetIDs = ids; try current.setRecipe(value)
                saved = try await library.saveProject(current, expectedRevision: expected)
            } else { saved = try await library.createProject(title: name, kind: .video, assetIDs: ids, recipe: value) }
            project = saved; projects = try await library.listProjects(kind: .video)
            return saved
        }
        saves = task
        return task
    }
    private func persist(recipe value: VideoRecipe, title name: String, asNew: Bool = false) async throws -> MediaProject {
        try await enqueueSave(recipe: value, title: name, asNew: asNew).value
    }
    func save(asNew: Bool = false) {
        guard !terminating, !switching else { return }
        autoSave?.cancel()
        let pending = enqueueSave(recipe: recipe, title: title, asNew: asNew)
        Task { do { _ = try await pending.value; notice = "视频配方已保存在本机，原始素材保持不变。" }
            catch { self.error = error.localizedDescription } }
    }
    func open(_ selected: MediaProject?) {
        guard !working, !switching, !terminating else { return }
        selection = Task {
            do {
                if let selected { try await openProject(id: selected.id) }
                else { try await switchProject(nil) }
            } catch { self.error = error.localizedDescription }
        }
    }
    func openProject(id: String) async throws {
        guard !working, !switching, !terminating else { throw MediaError.invalid("请先结束当前视频操作，再切换作品。") }
        let current = try await library.project(id: id)
        guard current.kind == .video else { throw MediaError.invalid("这个项目不是视频配方。") }
        _ = try current.decodeRecipe(VideoRecipe.self)
        try await switchProject(current)
    }
    private func switchProject(_ selected: MediaProject?) async throws {
        guard !working else { throw MediaError.invalid("视频正在处理。请等待完成，或先点“取消”再切换作品。") }
        guard !switching, !terminating else { throw MediaError.invalid("正在保存当前视频作品，请稍候。") }
        switching = true; defer { switching = false }
        _ = try await flush()
        guard !terminating else { throw CancellationError() }
        guard !working else { throw MediaError.invalid("视频正在处理。请等待完成，或先点“取消”再切换作品。") }
        if let selected {
            let latest = try await library.project(id: selected.id)
            guard !terminating else { throw CancellationError() }
            guard !working else { throw MediaError.invalid("视频正在处理。请等待完成，或先点“取消”再切换作品。") }
            guard latest.kind == .video else { throw MediaError.invalid("这个项目不是视频配方。") }
            recipe = try latest.decodeRecipe(VideoRecipe.self); title = latest.title; project = latest
        }
        else { recipe = VideoRecipe(); title = "新视频作品"; project = nil }
        clearPreview(); error = nil; notice = nil
    }
    @discardableResult func createFromAssets(_ values: [MediaAsset], title: String = "新视频作品") async throws -> MediaProject {
        guard !working, !switching, !terminating else { throw MediaError.invalid("请先结束当前视频操作。") }
        guard values.contains(where: { $0.kind == .video || $0.kind == .audio }) else { throw MediaError.invalid("请选择至少一个视频或音频素材。") }
        try await switchProject(nil)
        guard !terminating else { throw CancellationError() }
        self.title = title
        addAssets(values)
        return try await persist(recipe: recipe, title: self.title)
    }
    func addAssets(_ values: [MediaAsset]) {
        guard !terminating, !switching else { return }
        for value in values where value.kind != .image {
            if !assets.contains(where: { $0.id == value.id }) { assets.append(value) }
            if value.kind == .video { addVideo(value) } else { addAudio(value, role: .narration) }
        }
    }
    /// Reads the live value after all earlier saves and recording commits have
    /// settled. An Agent revision conflict propagates without changing its base.
    @discardableResult func flush() async throws -> MediaProject? {
        autoSave?.cancel(); autoSave = nil
        try await finishRecording()
        _ = try? await saves?.value
        guard !recipe.assetIDs.isEmpty || project != nil else { return nil }
        return try await persist(recipe: recipe, title: title)
    }
    func prepareForTermination() async throws {
        terminating = true; autoSave?.cancel(); autoSave = nil; player?.pause()
        defer { terminating = false }
        do {
            await selection?.value
            work?.cancel(); await work?.value
            _ = try await flush()
        } catch {
            self.error = error.localizedDescription
            throw error
        }
    }
    private func clearPreview() {
        player?.pause(); player = nil; previewRecipe = nil; renderedProject = nil
        if let previewURL { try? FileManager.default.removeItem(at: previewURL) }; previewURL = nil
    }
    func importMedia() {
        guard !working, !recording, !terminating, !switching else { return }
        let panel = NSOpenPanel(); panel.title = "导入视频或音频原件"
        panel.allowedContentTypes = [.movie, .audio]; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        working = true; progress = 0; phase = "正在复制并检查原始素材"; error = nil
        work = Task {
            defer { working = false; phase = "" }
            do {
                for (index, url) in urls.enumerated() {
                    let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let value = try await library.importAsset(from: url) { [weak self] fraction in
                        Task { @MainActor in self?.progress = (Double(index) + fraction) / Double(urls.count) }
                    }
                    assets = try await library.listAssets()
                    if value.kind == .video { addVideo(value) }
                    else if value.kind == .audio { addAudio(value, role: .narration) }
                }
                notice = "已导入私有媒体库，可继续添加多个画面和音轨。"
            } catch is CancellationError { notice = "已取消导入，已完成导入的原件仍保留。" }
            catch { self.error = error.localizedDescription }
        }
    }
    func addVideo(_ value: MediaAsset) {
        guard value.kind == .video, !terminating else { return }
        recipe.clips.append(VideoClip(assetID: value.id, trimEnd: value.duration))
        scheduleSave()
    }
    func addAudio(_ value: MediaAsset, role: VideoAudioRole) {
        guard !terminating, value.kind == .audio || value.kind == .video else { return }
        recipe.audioClips.append(VideoAudioClip(assetID: value.id, role: role, trimEnd: value.duration,
            volume: role == .music ? 0.25 : 1, fadeIn: role == .music ? 0.5 : 0, fadeOut: role == .music ? 0.5 : 0))
        scheduleSave()
    }
    func moveClip(_ id: String, by delta: Int) {
        guard let index = recipe.clips.firstIndex(where: { $0.id == id }), recipe.clips.indices.contains(index + delta) else { return }
        recipe.clips.swapAt(index, index + delta)
    }
    func splitClip(_ id: String, at sourceTime: Double) {
        guard let index = recipe.clips.firstIndex(where: { $0.id == id }) else { return }
        let original = recipe.clips[index], end = original.trimEnd ?? asset(original.assetID)?.duration ?? 0
        guard sourceTime > original.trimStart + 0.02, sourceTime < end - 0.02 else { error = "分割位置必须位于所选片段的剪切范围内。"; return }
        var first = original, second = original
        first.trimEnd = sourceTime; first.fadeOut = 0
        second.id = UUID().uuidString; second.trimStart = sourceTime; second.fadeIn = 0
        recipe.clips[index] = first; recipe.clips.insert(second, at: index + 1)
    }
    func addText(title: Bool) {
        let end = max(0.1, min(estimatedDuration > 0 ? estimatedDuration : 5, title ? 5 : 3))
        recipe.texts.append(VideoTextOverlay(text: title ? "新标题" : "新字幕", end: end,
            y: title ? 0.1 : 0.78, fontSize: title ? 64 : 48))
    }
    func startRecording() {
        guard !working, !recording, !recordingNeedsSave, !terminating, !switching else { return }
        working = true; phase = "正在准备麦克风"; progress = 0
        work = Task {
            defer { working = false; phase = "" }
            guard await AVCaptureDevice.requestAccess(for: .audio) else { error = "麦克风尚未授权。可到系统设置中允许录制，或导入已有旁白文件。"; return }
            do {
                try Task.checkCancellation()
                let directory = await library.cacheDirectory.appendingPathComponent("VideoRecordings", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let url = directory.appendingPathComponent(UUID().uuidString + ".m4a")
                let recorder = try AVAudioRecorder(url: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000])
                guard recorder.prepareToRecord(), recorder.record() else { throw VideoRenderError.missingAudio }
                self.recorder = recorder; recordingURL = url; recordingStarted = Date()
                recordingAsset = nil; recordingClipID = nil; error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
    func stopRecording(discard: Bool = false) {
        recorder?.stop(); recorder = nil; recordingStarted = nil
        guard let url = recordingURL else { return }
        if discard {
            guard recordingCommit == nil else { return }
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil; recordingAsset = nil; recordingClipID = nil; recordingNeedsSave = false
            return
        }
        recordingNeedsSave = true
        Task { do { try await finishRecording() } catch { self.error = error.localizedDescription } }
    }
    private func finishRecording() async throws {
        recorder?.stop(); recorder = nil; recordingStarted = nil
        if let recordingCommit { try await recordingCommit.value; return }
        guard let url = recordingURL else { return }
        recordingNeedsSave = true; working = true; phase = "正在保存旁白"; progress = 0
        let commit = Task { @MainActor [self] in
            let value: MediaAsset
            if let existing = recordingAsset { value = existing }
            else { value = try await library.importAsset(from: url); recordingAsset = value }
            assets = try await library.listAssets()
            if recordingClipID == nil {
                let audio = VideoAudioClip(assetID: value.id, role: .narration, trimEnd: value.duration)
                recipe.audioClips.append(audio); recordingClipID = audio.id
            }
            _ = try await persist(recipe: recipe, title: title)
            try? FileManager.default.removeItem(at: url)
            recordingURL = nil; recordingAsset = nil; recordingClipID = nil; recordingNeedsSave = false
            notice = "录音已加入独立旁白轨，可调整剪切、开始位置和音量。"
        }
        recordingCommit = commit
        defer { recordingCommit = nil; working = false; phase = "" }
        try await commit.value
    }
    func cancel() { work?.cancel(); recordingCommit?.cancel() }
    func render(preview: Bool) {
        guard !working, !recording, !terminating, !switching else { return }
        let frozen = recipe, frozenTitle = title
        do { try frozen.validate() } catch { self.error = error.localizedDescription; return }
        let destination: URL
        if preview { destination = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-VideoPreview-" + UUID().uuidString + ".mp4") }
        else {
            let panel = NSSavePanel(); panel.title = "导出 MP4 成品"; panel.allowedContentTypes = [.mpeg4Movie]
            panel.nameFieldStringValue = (title.isEmpty ? "视频作品" : title) + ".mp4"
            guard panel.runModal() == .OK, let url = panel.url else { return }; destination = url
        }
        autoSave?.cancel(); working = true; phase = preview ? "正在合成准确预览" : "正在导出 MP4"; progress = 0; error = nil
        work = Task {
            let access = destination.startAccessingSecurityScopedResource()
            defer { working = false; phase = ""; if access { destination.stopAccessingSecurityScopedResource() } }
            do {
                let snapshot = try await persist(recipe: frozen, title: frozenTitle)
                var urls: [String: URL] = [:]
                for id in frozen.assetIDs { urls[id] = try await library.assetURL(id: id) }
                let result = try await renderer.export(recipe: frozen, assets: urls, to: destination) { [weak self] fraction in
                    Task { @MainActor in self?.progress = fraction }
                }
                player?.pause()
                if let old = previewURL, old != result { try? FileManager.default.removeItem(at: old) }
                if preview { previewURL = result } else { previewURL = nil }
                previewRecipe = frozen; renderedProject = snapshot; player = AVPlayer(url: result)
                if preview { notice = "已生成与导出一致的画面、字幕和混音预览。" }
                else {
                    do { _ = try await library.registerArtifact(file: result, project: snapshot, kind: .video)
                        notice = "MP4 已保存并加入成品库（作品版本 \(snapshot.revision)）。" }
                    catch { notice = "MP4 已保存，但成品库登记失败：\(error.localizedDescription)" }
                    NSWorkspace.shared.activateFileViewerSelecting([result])
                }
            } catch is CancellationError { notice = "已取消处理，原件和视频配方仍保留。" }
            catch { self.error = error.localizedDescription }
        }
    }
    func exportCover() {
        guard !terminating, !switching, !working, player != nil else { error = "请先生成当前配方的预览，再选择封面帧。"; return }
        guard previewIsCurrent else { error = "配方已变化，请先更新预览以保证封面与成片一致。"; return }
        let panel = NSSavePanel(); panel.title = "导出封面图片"; panel.allowedContentTypes = [.png]; panel.nameFieldStringValue = title + "-封面.png"
        guard panel.runModal() == .OK, let output = panel.url else { return }
        work = Task {
            do { _ = try await exportCover(to: output); NSWorkspace.shared.activateFileViewerSelecting([output]) }
            catch is CancellationError { notice = "已取消提取封面，原件和视频配方仍保留。" }
            catch { self.error = error.localizedDescription }
        }
    }
    /// Also used by noninteractive callers/tests. Registration belongs to the
    /// movie's frozen project revision, even if later metadata was autosaved.
    @discardableResult func exportCover(to output: URL) async throws -> MediaArtifact {
        guard !working, !switching, !terminating else { throw MediaError.invalid("请先结束当前视频处理，再导出封面。") }
        guard previewIsCurrent, let snapshot = renderedProject,
              let movie = (player?.currentItem?.asset as? AVURLAsset)?.url else {
            throw MediaError.invalid("请先生成当前配方的预览，再选择封面帧。")
        }
        let time = recipe.coverTime
        working = true; phase = "正在提取并登记封面"; progress = 0
        let access = output.startAccessingSecurityScopedResource()
        defer { working = false; phase = ""; if access { output.stopAccessingSecurityScopedResource() } }
        let result = try await renderer.exportCover(videoURL: movie, time: time, to: output)
        do {
            let artifact = try await library.registerArtifact(file: result, project: snapshot, kind: .image)
            progress = 1; notice = "封面 PNG 已保存并加入成品库（视频作品版本 \(snapshot.revision)）。"
            return artifact
        } catch {
            let message = "封面 PNG 已保存，但未能加入成品库：\(error.localizedDescription)"
            notice = message
            throw MediaError.invalid(message)
        }
    }
    func usePlaybackAsCover() {
        guard let player else { return }
        let time = player.currentTime().seconds
        if time.isFinite { recipe.coverTime = max(0, time) }
    }
    func leave() {
        player?.pause()
        autoSave?.cancel(); autoSave = nil
        Task { do { _ = try await flush() } catch { self.error = error.localizedDescription } }
    }
}

@MainActor
struct VideoStudioView: View {
    @StateObject private var model: VideoStudioViewModel
    @State private var tab = 0
    @State private var parametersCollapsed = false
    private let subtitleTools: SubtitleToolsModel?
    private let embedded: Bool
    private let assetIDs: Set<String>?
    init(library: MediaLibrary, embedded: Bool = false, assetIDs: [String]? = nil, subtitleTools: SubtitleToolsModel? = nil) {
        _model = StateObject(wrappedValue: VideoStudioViewModel(library: library))
        self.embedded = embedded; self.assetIDs = assetIDs.map(Set.init); self.subtitleTools = subtitleTools
    }
    init(model: VideoStudioViewModel, embedded: Bool = false, assetIDs: [String]? = nil, subtitleTools: SubtitleToolsModel? = nil) {
        _model = StateObject(wrappedValue: model)
        self.embedded = embedded; self.assetIDs = assetIDs.map(Set.init); self.subtitleTools = subtitleTools
    }
    private var visibleAssets: [MediaAsset] {
        let allowed = assetIDs ?? (embedded ? Set(model.project?.assetIDs ?? []) : nil)
        return model.assets.filter { $0.kind != .image && (allowed?.contains($0.id) ?? true) }
    }
    var body: some View {
        HSplitView {
            libraryColumn.frame(minWidth: 170, idealWidth: 190, maxWidth: 230)
            StudioWorkspaceFrame(id: "video") { header } content: {
                GeometryReader { geometry in
                    VStack(alignment: .leading, spacing: 6) {
                        videoPreview
                            .frame(minHeight: 0, maxHeight: .infinity)
                            .layoutPriority(1)
                            .studioLayoutRegion("video.preview")
                        VideoTimelineStrip(recipe: model.timelineRecipe, duration: model.timelineDuration,
                            clipDurations: model.timelineClipDurations, playback: model.playback).frame(height: 76)
                            .studioLayoutRegion("video.timeline")
                        HStack(spacing: 6) {
                            Picker("编辑区域", selection: $tab) {
                                Text("画面 \(model.recipe.clips.count)").tag(0)
                                Text("文字 \(model.recipe.texts.count)").tag(1)
                                Text("音轨 \(model.recipe.audioClips.count)").tag(2)
                                Text("输出与封面").tag(3)
                            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
                            Button(parametersCollapsed ? "展开参数" : "收起参数") { parametersCollapsed.toggle() }
                        }.frame(maxWidth: .infinity).controlSize(.small).studioLayoutRegion("video.tabs")
                        if !parametersCollapsed {
                            ScrollView { editorContent.padding(.vertical, 2).disabled(model.switching) }
                                .frame(height: min(146, max(100, geometry.size.height * 0.23)))
                                .font(.callout).controlSize(.small)
                                .studioLayoutRegion("video.editor")
                        }
                    }.padding(.top, 6)
                }
            }.padding(8).frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(.black)
        .disabled(model.terminating)
        .task { await model.load() }
        .onDisappear { model.leave() }
        .alert("视频处理未完成", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("好") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
    @ViewBuilder private var videoPreview: some View {
        if let player = model.player {
            NativeVideoPlayer(player: player)
        } else {
            ContentUnavailableView(model.recipe.clips.isEmpty ? "导入视频，开始制作" : "生成预览查看效果",
                systemImage: "film.stack", description: Text("添加片段与音轨，再生成准确预览。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
    private var libraryColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !embedded {
            HStack { Text("视频作品").font(.headline); Spacer(); Button("新建") { model.open(nil) }.disabled(model.working || model.recording) }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.projects) { project in
                        Button { model.open(project) } label: {
                            HStack { Image(systemName: model.project?.id == project.id ? "film.fill" : "film"); Text(project.title).lineLimit(2); Spacer() }
                        }.buttonStyle(.plain).disabled(model.working || model.recording)
                    }
                }
            }.frame(maxHeight: 180)
            Divider()
            }
            HStack { Text(embedded ? "本项目素材" : "素材库").font(.headline); Spacer()
                if !embedded { Button("导入…") { model.importMedia() }.disabled(model.working || model.recording) } }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(visibleAssets) { asset in
                        VStack(alignment: .leading, spacing: 4) {
                            Label(asset.displayName, systemImage: asset.kind == .video ? "video" : "waveform").lineLimit(2)
                            Text(String(format: "%.1f 秒", asset.duration ?? 0)).font(.caption)
                            HStack {
                                if asset.kind == .video { Button("加画面") { model.addVideo(asset) } }
                                Menu("加音轨") {
                                    ForEach(VideoAudioRole.allCases, id: \.self) { role in Button(role.label) { model.addAudio(asset, role: role) } }
                                }
                            }.disabled(model.working)
                        }
                        Divider()
                    }
                }
            }
            Text("原件留在私有库，编辑与导出使用独立配方。").font(.caption)
        }.padding(12)
    }
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !embedded { BlackPlaceholderTextField("作品名称", text: $model.title).textFieldStyle(.roundedBorder) }
            StudioAdaptiveToolbar {
                HStack(spacing: 8) { saveControls }.studioLayoutRegion("video.controls")
            } trailing: {
                HStack(spacing: 6) {
                    renderControls
                    if let subtitleTools { SubtitleToolsView(model: subtitleTools) }
                }
            }
            if !model.previewIsCurrent, model.player != nil {
                Text("配方已更新；生成预览后查看新效果。").font(.caption)
            }
            status.font(.caption)
        }.controlSize(.small).disabled(model.switching)
    }
    @ViewBuilder private var saveControls: some View {
            Button("保存作品") { model.save() }.disabled(model.recipe.assetIDs.isEmpty || model.working)
            if !embedded { Button("另存作品") { model.save(asNew: true) }.disabled(model.recipe.assetIDs.isEmpty || model.working) }
    }
    @ViewBuilder private var renderControls: some View {
            Button("生成预览") { model.render(preview: true) }.disabled(model.recipe.clips.isEmpty || model.working || model.recording)
            Button("导出 MP4…") { model.render(preview: false) }.buttonStyle(.borderedProminent)
                .disabled(model.recipe.clips.isEmpty || model.working || model.recording)
    }
    @ViewBuilder private var status: some View {
        if model.working { HStack { ProgressView(value: model.progress); Text(model.phase); Button("取消") { model.cancel() } } }
        if let notice = model.notice { Text(notice).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading) }
        if model.recording {
            VStack(alignment: .leading, spacing: 6) {
                TimelineView(.periodic(from: .now, by: 1)) { context in Text("正在录制旁白 " + String(Int(context.date.timeIntervalSince(model.recordingStarted ?? context.date))) + " 秒").foregroundStyle(.red) }
                HStack { Button("停止并加入旁白") { model.stopRecording() }; Button("放弃本次录音") { model.stopRecording(discard: true) } }
            }
        }
        if model.recordingNeedsSave, !model.recording, !model.working {
            HStack { Text("本次录音仍在本机，尚未完成保存。"); Button("重试保存旁白") { model.stopRecording() } }
        }
    }
    @ViewBuilder private var editorContent: some View {
        switch tab {
        case 0:
            LazyVStack(spacing: 12) {
                ForEach($model.recipe.clips) { $clip in
                    VideoClipEditor(clip: $clip, name: model.asset(clip.assetID)?.displayName ?? "素材不可用", duration: model.asset(clip.assetID)?.duration ?? 0,
                        onUp: { model.moveClip(clip.id, by: -1) }, onDown: { model.moveClip(clip.id, by: 1) },
                        onSplit: { model.splitClip(clip.id, at: $0) }, onRemove: { model.recipe.clips.removeAll { $0.id == clip.id } })
                }
                Text("片段按列表顺序无缝拼接。剪切时间使用原件秒数，淡入淡出使用变速后的时间线秒数。")
            }
        case 1:
            VStack(spacing: 12) {
                HStack { Button("添加独立标题") { model.addText(title: true) }; Button("添加定时字幕") { model.addText(title: false) }; Spacer() }
                ForEach($model.recipe.texts) { $text in
                    VideoTextEditor(value: $text, onRemove: { model.recipe.texts.removeAll { $0.id == text.id } })
                }
                Text("标题与字幕会烧录进成片；显示时间独立于视频片段。自动转写可在后续识别完成后形成可编辑字幕。")
            }
        case 2:
            VStack(spacing: 12) {
                HStack { Button("录制旁白…") { model.startRecording() }.disabled(model.recording || model.working)
                    Button("导入旁白 / 音乐…") { model.importMedia() }.disabled(model.recording || model.working); Spacer() }
                Toggle("旁白播放时压低音乐", isOn: $model.recipe.duckMusic)
                if model.recipe.duckMusic {
                    VideoNumberField("音乐压低比例（0–1）", value: $model.recipe.duckedMusicVolume)
                    Toggle("也在视频原声时段压低音乐", isOn: $model.recipe.duckOriginalAudio)
                }
                ForEach($model.recipe.audioClips) { $audio in
                    VideoAudioEditor(value: $audio, name: model.asset(audio.assetID)?.displayName ?? "素材不可用", duration: model.asset(audio.assetID)?.duration ?? 0,
                        onRemove: { model.recipe.audioClips.removeAll { $0.id == audio.id } })
                }
                Text("音轨独立叠加，超过成片末尾的音频会截断；音乐压低依据已安排的旁白区间，原声音量在各画面片段中调整。")
            }
        default: outputEditor
        }
    }
    private var outputEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button("竖屏 9:16") { model.recipe.width = 1080; model.recipe.height = 1920 }
                Button("横屏 16:9") { model.recipe.width = 1920; model.recipe.height = 1080 }
                Button("方形 1:1") { model.recipe.width = 1080; model.recipe.height = 1080 }
            }
            VideoFieldGrid {
                VStack(alignment: .leading) { Text("输出宽"); TextField("", value: $model.recipe.width, format: .number) }
                VStack(alignment: .leading) { Text("输出高"); TextField("", value: $model.recipe.height, format: .number) }
                Picker("帧率", selection: $model.recipe.frameRate) { ForEach([24, 25, 30, 60], id: \.self) { Text("\($0) fps").tag($0) } }
            }
            Text(String(format: "预计成片 %.2f 秒 · 多轨混音 · MP4", model.estimatedDuration))
            VideoNumberField("封面时间（秒）", value: $model.recipe.coverTime)
            HStack { Button("使用当前播放帧") { model.usePlaybackAsCover() }; Button("导出封面 PNG…") { model.exportCover() }.disabled(model.player == nil || model.working) }
            Text("封面从合成后的成片提取，包含当时显示的标题和字幕。比例为创作预设，上传要求以各平台发布器为准。")
        }.textFieldStyle(.roundedBorder)
    }
}

@MainActor private struct VideoClipEditor: View {
    @Binding var clip: VideoClip
    let name: String
    let duration: Double
    let onUp: () -> Void, onDown: () -> Void, onSplit: (Double) -> Void, onRemove: () -> Void
    @State private var cut = 0.0
    @State private var advanced = false
    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 5) {
                HStack { Text(name).font(.headline).lineLimit(2); Spacer(); Button("上移", action: onUp); Button("下移", action: onDown); Button("移除", role: .destructive, action: onRemove) }
                VideoFieldGrid { VideoNumberField("起点（原件秒）", value: $clip.trimStart)
                    VideoNumberField("终点", value: Binding(get: { clip.trimEnd ?? duration }, set: { clip.trimEnd = $0 }))
                    VideoNumberField("倍速", value: $clip.speed) }
                DisclosureGroup("分割、裁切与声音", isExpanded: $advanced) {
                    VideoFieldGrid { VideoNumberField("分割位置（原件秒）", value: $cut); Button("在此处分割") { onSplit(cut) }
                        Picker("旋转", selection: $clip.rotation) { ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) } }
                        Picker("适配", selection: $clip.contentMode) { Text("完整画面").tag(VideoContentMode.fit); Text("铺满裁切").tag(VideoContentMode.fill) } }
                    HStack { Text("源画面裁切（0–1）"); Spacer(); Button("全幅") { clip.crop = MediaRect() } }
                    VideoFieldGrid { VideoNumberField("X", value: $clip.crop.x); VideoNumberField("Y", value: $clip.crop.y)
                        VideoNumberField("宽", value: $clip.crop.width); VideoNumberField("高", value: $clip.crop.height)
                    }
                    VideoFieldGrid { VideoNumberField("原声音量（0–1）", value: $clip.originalVolume)
                        VideoNumberField("画面与原声淡入（秒）", value: $clip.fadeIn); VideoNumberField("画面与原声淡出（秒）", value: $clip.fadeOut) }
                }

            }
        }.onAppear { cut = clip.trimStart + ((clip.trimEnd ?? duration) - clip.trimStart) / 2 }
    }
}

@MainActor private struct VideoTextEditor: View {
    @Binding var value: VideoTextOverlay
    let onRemove: () -> Void
    var body: some View {
        GroupBox {
            VStack(spacing: 5) {
                HStack { Text("独立文字层").font(.headline); Spacer(); Button("移除", role: .destructive, action: onRemove) }
                MediaFontPicker(selection: Binding(get: { value.fontName ?? "" }, set: { value.fontName = $0.isEmpty ? nil : $0 }), allowsDefault: true)
                TextEditor(text: $value.text).frame(minHeight: 55).border(Color.black.opacity(0.3))
                VideoFieldGrid { VideoNumberField("开始（秒）", value: $value.start); VideoNumberField("结束", value: $value.end); VideoNumberField("字号（px）", value: $value.fontSize) }
                VideoFieldGrid { VideoNumberField("X（0–1）", value: $value.x); VideoNumberField("Y", value: $value.y); VideoNumberField("宽", value: $value.width) }
                VideoFieldGrid { VStack(alignment: .leading) { Text("文字色"); BlackPlaceholderTextField("#FFFFFF", text: $value.colorHex) }
                    VStack(alignment: .leading) { Text("底色"); BlackPlaceholderTextField("留空为透明", text: Binding(get: { value.backgroundHex ?? "" }, set: { value.backgroundHex = $0.isEmpty ? nil : $0 })) }
                    Picker("对齐", selection: $value.alignment) { Text("左").tag(VideoTextAlignment.left); Text("居中").tag(VideoTextAlignment.center); Text("右").tag(VideoTextAlignment.right) } }
            }
        }
    }
}

@MainActor private struct VideoAudioEditor: View {
    @Binding var value: VideoAudioClip
    let name: String
    let duration: Double
    let onRemove: () -> Void
    var body: some View {
        GroupBox {
            VStack(spacing: 5) {
                HStack { Text(name).font(.headline).lineLimit(2); Spacer(); Picker("类型", selection: $value.role) { ForEach(VideoAudioRole.allCases, id: \.self) { Text($0.label).tag($0) } }.frame(maxWidth: 140); Button("移除", role: .destructive, action: onRemove) }
                VideoFieldGrid { VideoNumberField("时间线开始（秒）", value: $value.start); VideoNumberField("原件起点", value: $value.trimStart)
                    VideoNumberField("原件终点", value: Binding(get: { value.trimEnd ?? duration }, set: { value.trimEnd = $0 })) }
                VideoFieldGrid { VideoNumberField("音量（0–1）", value: $value.volume); VideoNumberField("声音淡入（秒）", value: $value.fadeIn); VideoNumberField("声音淡出（秒）", value: $value.fadeOut) }
            }
        }
    }
}

@MainActor private struct VideoNumberField: View {
    let label: String
    @Binding var value: Double
    init(_ label: String, value: Binding<Double>) { self.label = label; _value = value }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) { Text(label).font(.caption); TextField("", value: $value, format: .number.precision(.fractionLength(0...3)))
            .textFieldStyle(.roundedBorder).frame(minWidth: 55, maxWidth: .infinity).accessibilityLabel(label) }
    }
}

@MainActor private struct VideoFieldGrid<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), alignment: .leading)], alignment: .leading, spacing: 5) { content }
    }
}

private extension VideoAudioRole {
    var label: String { self == .narration ? "旁白" : self == .ambience ? "环境音" : "音乐" }
}

@MainActor struct VideoTimelineStrip: View {
    let recipe: VideoRecipe
    let duration: Double
    let clipDurations: [Double]
    let playback: VideoPlaybackObserver
    var body: some View {
        GeometryReader { geometry in
            Canvas { context, size in
                let total = duration.isFinite && duration > 0 ? duration : 1
                let leading = 34.0, available = max(1, Double(size.width) - leading)
                for (row, label) in ["画面", "音轨", "文字"].enumerated() {
                    let y = Double(row) * 22
                    context.draw(Text(label).font(.caption2).foregroundColor(.black), at: CGPoint(x: 15, y: y + 9))
                    context.fill(Path(CGRect(x: leading, y: y, width: available, height: 18)), with: .color(.black.opacity(0.06)))
                }
                func block(_ start: Double, _ length: Double, _ row: Int, _ color: Color, _ label: String) {
                    guard start.isFinite, length.isFinite, length > 0 else { return }
                    let begin = max(0, min(total, start)), end = max(begin, min(total, start + length))
                    guard end > begin else { return }
                    let rect = CGRect(x: leading + begin / total * available, y: Double(row) * 22 + 1,
                        width: max(1, (end - begin) / total * available - 1), height: 16)
                    context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(color.opacity(0.5)))
                    if rect.width > 45 { context.draw(Text(label).font(.caption2).foregroundColor(.black), at: CGPoint(x: rect.midX, y: rect.midY)) }
                }
                var cursor = 0.0
                for (index, length) in clipDurations.enumerated() {
                    block(cursor, length, 0, .blue, "片段 \(index + 1)")
                    if length.isFinite { cursor += length }
                }
                for audio in recipe.audioClips {
                    block(audio.start, max(0, (audio.trimEnd ?? total) - audio.trimStart), 1,
                        audio.role == .narration ? .orange : audio.role == .music ? .purple : .green, audio.role.label)
                }
                for text in recipe.texts { block(text.start, text.end - text.start, 2, .yellow, "文字") }
            }
            .overlay(alignment: .topLeading) {
                VideoPlaybackLine(playback: playback, duration: duration, leading: 34, lineHeight: 62, lineWidth: 2)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                guard duration.isFinite, duration > 0 else { return }
                let fraction = Double(min(1, max(0, (value.location.x - 34) / max(1, geometry.size.width - 34))))
                playback.seek(to: fraction * duration)
            })
            .overlay(alignment: .bottomTrailing) {
                Text(String(format: "%.2f 秒", duration.isFinite ? duration : 0)).font(.caption2).foregroundStyle(.black)
            }
            .accessibilityLabel("视频多轨时间线")
        }
    }
}
