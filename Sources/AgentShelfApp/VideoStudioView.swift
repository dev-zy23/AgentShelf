import AppKit
import AVFoundation
import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import AgentShelfMedia

@MainActor
final class VideoStudioViewModel: ObservableObject {
    typealias PreviewPreparer = @Sendable (VideoRecipe,[String:URL]) async throws -> VideoPreviewComposition
    let library: MediaLibrary
    @Published var recipe = VideoRecipe() { didSet { recipeChanged(from: oldValue) } }
    @Published var title = "新视频作品" { didSet { scheduleSave() } }
    @Published private(set) var assets: [MediaAsset] = []
    @Published private(set) var projects: [MediaProject] = []
    @Published private(set) var project: MediaProject?
    @Published private(set) var player: AVPlayer? { didSet { playback.attach(player) } }
    let playback = VideoPlaybackObserver()
    @Published private(set) var livePreview: VideoPreviewComposition?
    @Published private(set) var previewPreparing = false
    @Published private(set) var previewError: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var working = false { didSet { if working { invalidatePreviewRequests() } else if oldValue { requestEditingPreview() } } }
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
    private var encodedMovieURL: URL?
    private var ownsEncodedMovie = false
    private var renderedRecipe: VideoRecipe?
    private var previewRecipe: VideoRecipe?
    private var renderedProject: MediaProject?
    private var playbackDurationChanges: AnyCancellable?
    private let previewPreparer: PreviewPreparer
    private let previewDebounce: Duration
    private var previewActive = true
    private var previewGeneration: UInt64 = 0
    private var previewContext: UInt64 = 0
    private var previewLifecycle: UInt64 = 0
    private var previewJobs: [UUID:Task<Void,Never>] = [:]
    private var previewJobID: UUID?
    private var pendingPreviewFocus: (range:ClosedRange<Double>,transport:UInt64)?
    private var accurateCoverProgressID: UUID?

    init(library: MediaLibrary, previewPreparer: PreviewPreparer? = nil, previewDebounce: Duration = .milliseconds(250)) {
        self.library = library
        let previewRenderer = VideoRenderer(timeout: 60)
        self.previewPreparer = previewPreparer ?? { recipe,assets in try await previewRenderer.preparePreview(recipe:recipe,assets:assets) }
        self.previewDebounce = previewDebounce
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
    var encodedMovieIsCurrent: Bool {
        guard var rendered=renderedRecipe,encodedMovieURL != nil else{return false}
        rendered.coverTime=recipe.coverTime
        return rendered==recipe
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
        let lifecycle=previewLifecycle,context=previewContext
        do {
            let available=try await library.listAssets(),documents=try await library.listProjects(kind:.video)
            guard lifecycle==previewLifecycle,!Task.isCancelled,!terminating else{return}
            if context==previewContext {assets=available;projects=documents}
            previewActive=true;requestEditingPreview(immediate:true)
        } catch {
            if lifecycle==previewLifecycle,!Task.isCancelled,!terminating {self.error=error.localizedDescription}
        }
    }
    func scheduleSave() {
        autoSave?.cancel(); autoSave = nil
        guard !terminating, !switching, dirty, !recipe.assetIDs.isEmpty || project != nil else { return }
        do {try Self.validateEditingDraft(recipe)}catch{return}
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
            try Self.validateEditingDraft(value)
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
        switching = true; previewContext &+= 1; invalidatePreviewRequests()
        defer { switching = false; requestEditingPreview(immediate:true) }
        _ = try await flush()
        guard !terminating else { throw CancellationError() }
        guard !working else { throw MediaError.invalid("视频正在处理。请等待完成，或先点“取消”再切换作品。") }
        if let selected {
            let latest = try await library.project(id: selected.id)
            let available = try await library.listAssets()
            guard !terminating else { throw CancellationError() }
            guard !working else { throw MediaError.invalid("视频正在处理。请等待完成，或先点“取消”再切换作品。") }
            guard try await library.project(id:selected.id)==latest else {throw MediaError.conflict}
            guard latest.kind == .video else { throw MediaError.invalid("这个项目不是视频配方。") }
            assets = available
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
        try Self.validateEditingDraft(recipe)
        return try await persist(recipe: recipe, title: title)
    }
    func prepareForTermination() async throws {
        terminating = true; autoSave?.cancel(); autoSave = nil; player?.pause()
        previewLifecycle &+= 1
        invalidatePreviewRequests()
        defer { terminating = false }
        do {
            await selection?.value
            work?.cancel(); await work?.value
            let previews=Array(previewJobs.values)
            for job in previews {await job.value}
            _ = try await flush()
            clearEncodedMovie()
        } catch {
            self.error = error.localizedDescription
            throw error
        }
    }
    private func clearPreview() {
        invalidatePreviewRequests(); previewContext &+= 1
        player?.pause(); player = nil; previewRecipe = nil; renderedProject = nil
        livePreview = nil; previewError = nil; renderedRecipe = nil
        if ownsEncodedMovie,let encodedMovieURL {try? FileManager.default.removeItem(at:encodedMovieURL)}
        encodedMovieURL = nil; ownsEncodedMovie = false
    }
    private func recipeChanged(from old:VideoRecipe) {
        scheduleSave()
        guard !switching,!terminating else{return}
        var metadataOnly=old;metadataOnly.coverTime=recipe.coverTime
        if metadataOnly==recipe {
            if old.coverTime != recipe.coverTime {pendingPreviewFocus=nil;playback.seek(to:recipe.coverTime)}
            return
        }
        pendingPreviewFocus=VideoPreviewEditFocus.range(from:old,to:recipe,assets:assets).map{($0,playback.transportRevision)}
        requestEditingPreview()
    }
    func refreshPreview() {
        previewActive=true;pendingPreviewFocus=nil
        requestEditingPreview(immediate:true,force:true)
    }
    private func invalidatePreviewRequests() {
        previewGeneration &+= 1
        for job in previewJobs.values {job.cancel()}
        previewJobID=nil;previewPreparing=false
    }
    private func requestEditingPreview(immediate:Bool=false,force:Bool=false) {
        invalidatePreviewRequests()
        guard previewActive,!terminating,!switching,!working,!recording,!recordingNeedsSave else{return}
        guard !recipe.clips.isEmpty else {
            player?.pause();player=nil;livePreview=nil;previewRecipe=nil;previewError=nil;pendingPreviewFocus=nil
            return
        }
        do {try recipe.validate()}catch{previewError=error.localizedDescription;return}
        if previewIsCurrent,!force {previewError=nil;return}
        let frozen=recipe,generation=previewGeneration,context=previewContext,id=UUID()
        let base=livePreview
        let focus=pendingPreviewFocus
        previewJobID=id;previewPreparing=true;previewError=nil
        let task=Task { @MainActor [weak self] in
            guard let self else{return}
            defer {
                previewJobs[id]=nil
                if previewJobID==id {previewJobID=nil;previewPreparing=false}
            }
            do {
                if !immediate {try await Task.sleep(for:previewDebounce)}
                try Task.checkCancellation()
                let prepared:VideoPreviewComposition
                var captionOnly=false
                if !force,let base {
                    var underlying=frozen;underlying.texts=base.recipe.texts;underlying.coverTime=base.recipe.coverTime
                    captionOnly=underlying==base.recipe
                }
                if captionOnly,let base {
                    let worker=Task.detached(priority:.userInitiated){try Task.checkCancellation();return try base.updatingCaptions(recipe:frozen)}
                    prepared=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
                } else {
                    var urls:[String:URL]=[:]
                    for assetID in frozen.assetIDs {try Task.checkCancellation();urls[assetID]=try await library.assetURL(id:assetID)}
                    prepared=try await previewPreparer(frozen,urls)
                }
                try Task.checkCancellation()
                guard previewGeneration==generation,previewContext==context,!switching,!terminating,!working,Self.sameRenderRecipe(recipe,frozen) else{return}
                guard prepared.duration.isFinite,prepared.duration>0,Self.sameRenderRecipe(prepared.recipe,frozen) else{throw VideoRenderError.unreadableMedia}
                try await installPreview(prepared,recipe:frozen,generation:generation,context:context,focus:focus)
            } catch is CancellationError {}
            catch {
                if previewGeneration==generation,previewContext==context,!terminating {previewError=error.localizedDescription}
            }
        }
        previewJobs[id]=task
    }
    private func installPreview(_ prepared:VideoPreviewComposition,recipe frozen:VideoRecipe,generation:UInt64,context:UInt64,
                                focus:(range:ClosedRange<Double>,transport:UInt64)?)async throws {
        let existing=player
        let current=existing?.currentTime().seconds ?? recipe.coverTime
        var target=current.isFinite ? max(0,current):0
        if let focus,focus.transport==playback.transportRevision {
            let start=min(prepared.duration,max(0,focus.range.lowerBound)),end=min(prepared.duration,focus.range.upperBound)
            if end>start,(target<start || target>=end) {target=start+min(0.05,(end-start)/2)}
        }
        target=min(max(0,prepared.duration-0.001),target)
        if let existing,existing.currentItem?.asset === prepared.asset {
            livePreview=prepared;previewRecipe=frozen
            pendingPreviewFocus=nil
            if abs(existing.currentTime().seconds-target)>0.002 {playback.seek(to:target)}
            return
        }
        let active=existing ?? AVPlayer(),rate=existing?.rate ?? 0,volume=existing?.volume ?? 1,muted=existing?.isMuted ?? false
        let previousItem=existing?.currentItem,previousPlan=livePreview,previousRecipe=previewRecipe
        let item=AVPlayerItem(asset:prepared.asset);item.videoComposition=prepared.videoComposition;item.audioMix=prepared.audioMix
        item.seekingWaitsForVideoCompositionRendering=false
        livePreview=prepared;previewRecipe=frozen
        active.replaceCurrentItem(with:item)
        active.volume=volume;active.isMuted=muted
        if player == nil {player=active}
        // AVPlayer retains the requested rate across a buffering item change.
        // Set it before awaiting seek, so a user's later pause remains final.
        active.rate=rate
        let outcome=await VideoPreviewSeek.wait(start:{completion in
            active.seek(to:CMTime(seconds:target,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero,completionHandler:completion)
        },cancel:{item.cancelPendingSeeks()})
        guard previewGeneration==generation,previewContext==context,player === active,active.currentItem === item else{return}
        if outcome == .cancelled {throw CancellationError()}
        // AVKit/user seeking may supersede our restoration and return false.
        // Keep the new composition and user's position unless it truly failed.
        if outcome == .timedOut || item.status == .failed {
            livePreview=previousPlan;previewRecipe=previousRecipe
            active.replaceCurrentItem(with:previousItem)
            if previousItem == nil {player=nil}
            else {playback.seek(to:current.isFinite ? current:0);active.rate=rate}
            if outcome == .timedOut {throw VideoRenderError.timedOut}
            throw VideoRenderError.unreadableMedia
        }
        playback.refresh();pendingPreviewFocus=nil
    }
    private static func sameRenderRecipe(_ a:VideoRecipe,_ b:VideoRecipe)->Bool {
        var value=a;value.coverTime=b.coverTime;return value==b
    }
    /// Empty timelines are legitimate editing drafts. Validate all other recipe
    /// fields without persisting a synthetic clip or trapping the user in an
    /// editor after removing the last picture segment.
    private static func validateEditingDraft(_ value:VideoRecipe)throws {
        if !value.clips.isEmpty {try value.validate();return}
        var check=value
        check.clips=[VideoClip(assetID:"editing-draft-validation",trimEnd:1)]
        try check.validate()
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
    func cancel() { work?.cancel(); recordingCommit?.cancel(); invalidatePreviewRequests() }
    func render(preview: Bool) {
        if preview { refreshPreview(); return }
        guard !working, !recording, !terminating, !switching else { return }
        let frozen=recipe,frozenTitle=title
        do {try frozen.validate()}catch{self.error=error.localizedDescription;return}
        let panel=NSSavePanel();panel.title="导出 MP4 成品";panel.allowedContentTypes=[.mpeg4Movie]
        panel.nameFieldStringValue=(title.isEmpty ? "视频作品":title)+".mp4"
        guard panel.runModal() == .OK,let output=panel.url else{return}
        autoSave?.cancel();working=true;phase="正在导出 MP4";progress=0;error=nil
        work=Task { @MainActor [self] in
            defer{working=false;phase=""}
            do {_ = try await performMovieExport(recipe:frozen,title:frozenTitle,to:output);NSWorkspace.shared.activateFileViewerSelecting([output])}
            catch is CancellationError{notice="已取消处理，原件和视频配方仍保留。"}
            catch{self.error=error.localizedDescription}
        }
    }
    /// Noninteractive accurate export also preserves the live editing player.
    @discardableResult func exportMovie(to output:URL) async throws -> MediaArtifact {
        guard !working,!recording,!switching,!terminating else{throw MediaError.invalid("请先结束当前视频操作。")}
        let frozen=recipe,frozenTitle=title;try frozen.validate()
        autoSave?.cancel();working=true;phase="正在导出 MP4";progress=0;error=nil
        defer{working=false;phase=""}
        return try await performMovieExport(recipe:frozen,title:frozenTitle,to:output)
    }
    private func performMovieExport(recipe frozen:VideoRecipe,title:String,to output:URL) async throws -> MediaArtifact {
        let access=output.startAccessingSecurityScopedResource();defer{if access{output.stopAccessingSecurityScopedResource()}}
        let snapshot=try await persist(recipe:frozen,title:title)
        let result=try await renderer.export(recipe:frozen,assets:assetURLs(for:frozen),to:output){[weak self] fraction in
            Task{@MainActor in self?.progress=fraction}
        }
        rememberEncodedMovie(result,owned:false,recipe:frozen,project:snapshot)
        do {
            let artifact=try await library.registerArtifact(file:result,project:snapshot,kind:.video)
            notice="MP4 已保存并加入成品库（作品版本 \(snapshot.revision)）。"
            return artifact
        } catch {
            let message="MP4 已保存，但成品库登记失败：\(error.localizedDescription)";notice=message
            throw MediaError.invalid(message)
        }
    }
    private func assetURLs(for value:VideoRecipe) async throws -> [String:URL] {
        var urls:[String:URL]=[:]
        for id in value.assetIDs {try Task.checkCancellation();urls[id]=try await library.assetURL(id:id)}
        return urls
    }
    private func rememberEncodedMovie(_ url:URL,owned:Bool,recipe:VideoRecipe,project:MediaProject) {
        if ownsEncodedMovie,let old=encodedMovieURL,old != url {try? FileManager.default.removeItem(at:old)}
        encodedMovieURL=url;ownsEncodedMovie=owned;renderedRecipe=recipe;renderedProject=project
    }
    private func clearEncodedMovie() {
        if ownsEncodedMovie,let encodedMovieURL {try? FileManager.default.removeItem(at:encodedMovieURL)}
        encodedMovieURL=nil;ownsEncodedMovie=false;renderedRecipe=nil;renderedProject=nil
    }
    func exportCover() {
        guard !terminating,!switching,!working,!recipe.clips.isEmpty else{error="请先添加视频片段，再选择封面帧。";return}
        let panel=NSSavePanel();panel.title="导出封面图片";panel.allowedContentTypes=[.png];panel.nameFieldStringValue=title+"-封面.png"
        guard panel.runModal() == .OK,let output=panel.url else{return}
        work=Task {
            do{_ = try await exportCover(to:output);NSWorkspace.shared.activateFileViewerSelecting([output])}
            catch is CancellationError{notice="已取消提取封面，原件和视频配方仍保留。"}
            catch{self.error=error.localizedDescription}
        }
    }
    /// Live compositions are not encoded movies. Build/reuse a separately pinned
    /// accurate file only when the user explicitly asks for a cover export.
    @discardableResult func exportCover(to output:URL) async throws -> MediaArtifact {
        guard !working,!recording,!switching,!terminating else{throw MediaError.invalid("请先结束当前视频处理，再导出封面。")}
        let frozen=recipe,frozenTitle=title;try frozen.validate()
        working=true;phase="正在提取并登记封面";progress=0
        let access=output.startAccessingSecurityScopedResource()
        defer{working=false;phase="";if access{output.stopAccessingSecurityScopedResource()}}
        if !encodedMovieIsCurrent || encodedMovieURL.map({!FileManager.default.fileExists(atPath:$0.path)}) != false {
            phase="正在生成准确封面视频";progress=0
            let progressID=UUID();accurateCoverProgressID=progressID
            defer{if accurateCoverProgressID==progressID{accurateCoverProgressID=nil}}
            let snapshot=try await persist(recipe:frozen,title:frozenTitle)
            let cache=await library.cacheDirectory.appendingPathComponent("VideoAccurate",isDirectory:true)
            try MediaFiles.directory(cache)
            let temporary=cache.appendingPathComponent(UUID().uuidString+".mp4")
            let movie=try await renderer.export(recipe:frozen,assets:assetURLs(for:frozen),to:temporary){[weak self] fraction in
                Task{@MainActor in
                    guard let self,self.accurateCoverProgressID==progressID else{return}
                    self.progress=fraction
                }
            }
            accurateCoverProgressID=nil
            rememberEncodedMovie(movie,owned:true,recipe:frozen,project:snapshot)
        }
        phase="正在提取并登记封面";progress=0
        guard let movie=encodedMovieURL,let snapshot=renderedProject else{throw VideoRenderError.unreadableMedia}
        let result=try await renderer.exportCover(videoURL:movie,time:frozen.coverTime,to:output)
        do {
            let artifact=try await library.registerArtifact(file:result,project:snapshot,kind:.image)
            progress=1;notice="封面 PNG 已保存并加入成品库（视频作品版本 \(snapshot.revision)）。"
            return artifact
        } catch {
            let message="封面 PNG 已保存，但未能加入成品库：\(error.localizedDescription)";notice=message
            throw MediaError.invalid(message)
        }
    }
    func usePlaybackAsCover() {
        guard let player else { return }
        let time = player.currentTime().seconds
        if time.isFinite { recipe.coverTime = max(0, time) }
    }
    func leave() {
        previewLifecycle &+= 1;previewActive=false;invalidatePreviewRequests()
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
            NativeVideoPlayer(player: player, preview: model.livePreview)
        } else if model.previewPreparing {
            ProgressView("正在准备视频预览…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView(model.recipe.clips.isEmpty ? "导入视频，开始制作" : "预览暂未就绪",
                systemImage: "film.stack", description: Text(model.recipe.clips.isEmpty ? "添加片段与音轨，修改后自动预览。" : "检查下方提示，或点击“刷新预览”重试。"))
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
            if model.previewPreparing {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("正在更新预览…") }.font(.caption)
            } else if let previewError = model.previewError {
                HStack(alignment: .top, spacing: 6) {
                    Text("预览未更新：" + previewError).frame(maxWidth: .infinity, alignment: .leading)
                    Button("重试") { model.refreshPreview() }.disabled(model.working || model.recording)
                }.font(.caption)
            }
            status.font(.caption)
        }.controlSize(.small).disabled(model.switching)
    }
    @ViewBuilder private var saveControls: some View {
            Button("保存作品") { model.save() }.disabled(model.recipe.assetIDs.isEmpty || model.working)
            if !embedded { Button("另存作品") { model.save(asNew: true) }.disabled(model.recipe.assetIDs.isEmpty || model.working) }
    }
    @ViewBuilder private var renderControls: some View {
            Button("刷新预览") { model.refreshPreview() }
                .help("修改会自动更新预览；此按钮重新读取当前编辑结果。").disabled(model.recipe.clips.isEmpty || model.working || model.recording)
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
