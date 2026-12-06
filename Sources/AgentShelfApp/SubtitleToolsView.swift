// SPDX-License-Identifier: GPL-3.0-only
import SwiftUI
import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers
import AgentShelfMedia

enum SubtitleToolsError: Error, LocalizedError, Equatable {
    case noProject, noSpeechAudio, contextChanged, unavailable, tooManyCues
    var errorDescription: String? {
        switch self {
        case .noProject: return "请先添加并保存视频时间线，再导入或识别字幕。"
        case .noSpeechAudio: return "时间线的原声或旁白没有可读取的非静音音轨；背景音乐和环境音不会用于识别。"
        case .contextChanged: return "识别期间项目或配方已变化，结果未写入。可导出待确认结果，再导入需要的项目。"
        case .unavailable: return "请先结束录音、视频处理或项目切换，再操作字幕。"
        case .tooManyCues: return "定时文字超过本机项目容量，请分段导入；已有文字保持不变。"
        }
    }
}

@MainActor
final class SubtitleToolsModel: ObservableObject {
    @Published private(set) var binaryURL: URL?
    @Published private(set) var modelURL: URL?
    @Published private(set) var working = false
    @Published private(set) var importing = false
    @Published private(set) var stage = ""
    @Published private(set) var fraction: Double?
    @Published private(set) var pendingCues: [TranscriptCue] = []
    @Published var error: String?
    @Published var notice: String?
    let video: VideoStudioViewModel
    let library: MediaLibrary
    private let defaults: UserDefaults
    private let renderer = VideoRenderer()
    private var work: (UUID, Task<Void, Never>)?
    private var importWork: (UUID, Task<Void, Error>)?
    private var engine: (UUID, SubtitleTranscriber)?
    private var videoObservation: AnyCancellable?
    private(set) var temporaryDirectory: URL?
    private static let binaryKey = "subtitle.whisperBinaryPath"
    private static let modelKey = "subtitle.whisperModelPath"

    init(video: VideoStudioViewModel, library: MediaLibrary, defaults: UserDefaults = .standard) {
        self.video = video; self.library = library; self.defaults = defaults
        binaryURL = defaults.string(forKey: Self.binaryKey).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        modelURL = defaults.string(forKey: Self.modelKey).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        videoObservation = video.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
    var isConfigured: Bool { binaryURL != nil && modelURL != nil }
    var isBusy: Bool { working || importing }
    var canOperate: Bool { !isBusy && !video.working && !video.recording && !video.switching }
    var canRecognize: Bool { canOperate && !video.recipe.clips.isEmpty }
    var allTimedText: [TranscriptCue] {
        video.recipe.texts.map { TranscriptCue(id: $0.id, start: $0.start, end: $0.end, text: $0.text) }
    }

    func setBinaryURL(_ url: URL?) throws {
        guard !isBusy else { throw SubtitleToolsError.unavailable }
        let url = url?.resolvingSymlinksInPath()
        if let url {
            guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  FileManager.default.isExecutableFile(atPath: url.path) else { throw SubtitleError.missingEngine }
        }
        binaryURL = url
        if let url { defaults.set(url.path, forKey: Self.binaryKey) } else { defaults.removeObject(forKey: Self.binaryKey) }
    }
    func setModelURL(_ url: URL?) throws {
        guard !isBusy else { throw SubtitleToolsError.unavailable }
        let url = url?.resolvingSymlinksInPath()
        if let url {
            guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  FileManager.default.isReadableFile(atPath: url.path), !url.lastPathComponent.lowercased().contains(".en.") else {
                throw SubtitleError.missingModel
            }
        }
        modelURL = url
        if let url { defaults.set(url.path, forKey: Self.modelKey) } else { defaults.removeObject(forKey: Self.modelKey) }
    }
    func chooseBinary() {
        let panel = NSOpenPanel(); panel.title = "选择已安装的 whisper-cli"
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = "仅配置本机已有的 whisper.cpp 可执行文件；不会安装或下载。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try setBinaryURL(url); error = nil } catch { self.error = error.localizedDescription }
    }
    func chooseModel() {
        let panel = NSOpenPanel(); panel.title = "选择本机多语言 Whisper 模型"
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.message = "请选择来源和许可证明确的多语言模型；.en 英文专用模型不适用于中文。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try setModelURL(url); error = nil } catch { self.error = error.localizedDescription }
    }
    func chooseImport() {
        guard canOperate else { return }
        let panel = NSOpenPanel(); panel.title = "导入 SRT 并追加字幕"
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        panel.message = "导入的字幕会追加到时间线，现有标题和字幕保留。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do { try await importSubtitles(from: url) }
            catch is CancellationError { notice = "已停止字幕导入，已保存内容保留。" }
            catch { self.error = error.localizedDescription }
        }
    }
    func chooseExport(pending: Bool = false) {
        guard canOperate else { return }
        let panel = NSSavePanel(); panel.title = pending ? "导出待确认识别结果" : "导出全部定时文字（含标题）"
        panel.allowedContentTypes = [UTType(filenameExtension: "srt") ?? .plainText]
        panel.nameFieldStringValue = pending ? "待确认字幕.srt" : "定时文字.srt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if pending { try SubtitleSRT.write(pendingCues, to: url); notice = "待确认结果已导出，未写入当前项目。" }
            else { try exportSubtitles(to: url) }
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    func importSubtitles(from url: URL) async throws {
        guard canOperate else { throw SubtitleToolsError.unavailable }
        let token = UUID()
        importing = true
        let job = Task { [self] in try await performImport(from: url) }
        importWork = (token, job)
        defer { if importWork?.0 == token { importWork = nil; importing = false } }
        try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
    }
    private func performImport(from url: URL) async throws {
        try Task.checkCancellation()
        guard !video.working, !video.recording, !video.switching else { throw SubtitleToolsError.unavailable }
        let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
        let cues = try SubtitleSRT.read(from: url)
        guard let project = try await video.flush() else { throw SubtitleToolsError.noProject }
        try Task.checkCancellation()
        let frozen = video.recipe
        try await applyRecognizedCues(cues, expectedProjectID: project.id, expectedRecipe: frozen)
        notice = "已追加 \(cues.count) 条 SRT 字幕，已有标题和字幕保留。"
    }
    func exportSubtitles(to url: URL) throws {
        guard canOperate else { throw SubtitleToolsError.unavailable }
        try SubtitleSRT.write(allTimedText, to: url)
        notice = "已导出全部定时文字（含标题）；SRT 不包含字体、颜色和位置。"
    }

    /// The same guard is used by real asynchronous recognition and by SRT import.
    /// It never replaces manually authored overlays or silently rebases a save.
    func applyRecognizedCues(_ cues: [TranscriptCue], expectedProjectID: String,
                             expectedRecipe: VideoRecipe) async throws {
        guard !video.working, !video.recording, !video.switching,
              video.project?.id == expectedProjectID, video.recipe == expectedRecipe else {
            pendingCues = cues; throw SubtitleToolsError.contextChanged
        }
        _ = try SubtitleSRT.encode(cues)
        guard video.recipe.texts.count + cues.count <= 2048 else { throw SubtitleToolsError.tooManyCues }
        guard !cues.isEmpty else { notice = "没有识别到字幕，已有文字保持不变。"; return }
        var identifiers = Set(video.recipe.texts.map(\.id))
        let additions = cues.map { cue -> VideoTextOverlay in
            let id = !cue.id.isEmpty && !identifiers.contains(cue.id) ? cue.id : UUID().uuidString
            identifiers.insert(id)
            return VideoTextOverlay(id: id, text: cue.text, start: cue.start, end: cue.end)
        }
        video.recipe.texts.append(contentsOf: additions)
        // If CAS fails, the additions stay in the live recipe for correction or
        // a deliberate fork. The original Agent version is never overwritten.
        _ = try await video.flush()
        pendingCues = []; error = nil
    }

    func recognize() async {
        guard canOperate else { error = SubtitleToolsError.unavailable.localizedDescription; return }
        guard !video.recipe.clips.isEmpty else { error = SubtitleToolsError.noProject.localizedDescription; return }
        guard let binaryURL, (try? binaryURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
            error = SubtitleError.missingEngine.localizedDescription; return
        }
        guard let modelURL, (try? modelURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              FileManager.default.isReadableFile(atPath: modelURL.path), !modelURL.lastPathComponent.lowercased().contains(".en.") else {
            error = SubtitleError.missingModel.localizedDescription; return
        }
        let token = UUID()
        working = true; fraction = nil; stage = "准备整条时间线的原声与旁白"; error = nil; notice = nil
        let job = Task { [self] in
            await runRecognition(binaryURL: binaryURL, modelURL: modelURL, token: token)
        }
        work = (token, job)
        await job.value
        if work?.0 == token { work = nil }
    }
    private func runRecognition(binaryURL: URL, modelURL: URL, token: UUID) async {
        var folder: URL?
        defer {
            if let folder { try? FileManager.default.removeItem(at: folder) }
            if engine?.0 == token { engine = nil }
            temporaryDirectory = nil; working = false; fraction = nil; stage = ""
        }
        do {
            guard !video.working, !video.recording, !video.switching else { throw SubtitleToolsError.unavailable }
            let frozen = video.recipe
            guard let project = try await video.flush() else { throw SubtitleToolsError.noProject }
            try Task.checkCancellation()
            guard video.project?.id == project.id, video.recipe == frozen else { throw SubtitleToolsError.contextChanged }
            var urls: [String: URL] = [:]
            for id in frozen.assetIDs { urls[id] = try await library.assetURL(id: id) }
            try await verifySpeechAudio(recipe: frozen, urls: urls)
            try Task.checkCancellation()
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfSubtitleTimeline-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            folder = temporary; temporaryDirectory = temporary
            let wave = temporary.appendingPathComponent("timeline-speech.wav")
            _ = try await renderer.exportSpeechAudio(recipe: frozen, assets: urls, to: wave)
            try Task.checkCancellation()
            let transcriber = SubtitleTranscriber(binaryURL: binaryURL, modelURL: modelURL)
            engine = (token, transcriber)
            let cues = try await transcriber.transcribe(mediaURL: wave) { [weak self] progress in
                Task { @MainActor in
                    guard let self, self.work?.0 == token else { return }
                    switch progress.stage {
                    case .extractingAudio: self.stage = "转换识别音频"
                    case .recognizing: self.stage = "本机识别中文"
                    case .readingSubtitles: self.stage = "读取识别字幕"
                    }
                    self.fraction = progress.fractionCompleted
                }
            }
            try Task.checkCancellation()
            try await applyRecognizedCues(cues, expectedProjectID: project.id, expectedRecipe: frozen)
            notice = cues.isEmpty ? "没有识别到字幕，已有文字保持不变。" : "已追加 \(cues.count) 条自动字幕，请逐条校正中文和时间。"
        } catch {
            if Task.isCancelled || (error as? SubtitleError) == .cancelled {
                notice = "已取消识别，已有文字保持不变。"
            } else { self.error = error.localizedDescription }
        }
    }
    private func verifySpeechAudio(recipe: VideoRecipe, urls: [String: URL]) async throws {
        let ids = Set(recipe.clips.filter { $0.originalVolume > 0 }.map(\.assetID) +
                      recipe.audioClips.filter { $0.role == .narration && $0.volume > 0 }.map(\.assetID))
        for id in ids {
            try Task.checkCancellation()
            if let url = urls[id], !(try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)).isEmpty { return }
        }
        throw SubtitleToolsError.noSpeechAudio
    }
    func cancelAndWait() async {
        let active = work, importing = importWork
        active?.1.cancel(); importing?.1.cancel()
        if let active {
            if let engine, engine.0 == active.0 { await engine.1.cancel() }
            await active.1.value
            if work?.0 == active.0 { work = nil }
        }
        if let importing {
            _ = try? await importing.1.value
            if importWork?.0 == importing.0 { importWork = nil; self.importing = false }
        }
    }
    func prepareForTermination() async { await cancelAndWait() }
}

struct SubtitleToolsView: View {
    @ObservedObject var model: SubtitleToolsModel
    @State private var showing = false
    var body: some View {
        Button {
            showing.toggle()
        } label: {
            Label(model.working ? "字幕识别中" : "字幕工具", systemImage: "captions.bubble")
        }
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text("字幕工具").font(.headline)
                HStack {
                    Button("导入 SRT 并追加…", action: model.chooseImport)
                    Button("导出全部定时文字…") { model.chooseExport() }.disabled(model.allTimedText.isEmpty)
                }.disabled(!model.canOperate)
                Text("导入保留现有标题与字幕；导出包含全部定时文字，SRT 不保存样式。")
                    .font(.caption).foregroundStyle(.black)
                Divider()
                Text("可选 · 本机中文识别").font(.subheadline.bold())
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.binaryURL?.lastPathComponent ?? "尚未配置 whisper-cli").lineLimit(1)
                        Text(model.modelURL?.lastPathComponent ?? "尚未配置多语言模型").lineLimit(1)
                    }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                    Button("选择引擎…", action: model.chooseBinary)
                    Button("选择模型…", action: model.chooseModel)
                }.disabled(model.isBusy)
                Text("仅使用您已有的本机引擎与模型，不随 App 打包，不会自动下载。模型权重有独立许可，请确认其来源和开源许可证。")
                    .font(.caption).foregroundStyle(.black)
                HStack {
                    Link("whisper.cpp 官方项目", destination: URL(string: "https://github.com/ggml-org/whisper.cpp")!)
                    Link("MIT 许可证", destination: URL(string: "https://github.com/ggml-org/whisper.cpp/blob/master/LICENSE")!)
                }.font(.caption)
                HStack {
                    Button("识别整条时间线并追加字幕") { Task { await model.recognize() } }.disabled(!model.canRecognize)
                    if model.working { Button("取消识别") { Task { await model.cancelAndWait() } } }
                }
                if model.working {
                    HStack {
                        if let fraction = model.fraction { ProgressView(value: fraction).frame(maxWidth: 120) }
                        else { ProgressView().controlSize(.small) }
                        Text(model.stage).font(.caption)
                    }
                }
                if let error = model.error { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
                if let notice = model.notice { Text(notice).font(.caption).textSelection(.enabled) }
                if !model.pendingCues.isEmpty {
                    Button("导出待确认识别结果…") { model.chooseExport(pending: true) }.disabled(!model.canOperate)
                }
            }.padding(16).frame(width: 490).foregroundStyle(.black)
        }
    }
}
