import AppKit
import SwiftUI
import UniformTypeIdentifiers
import AgentShelfCore
import AgentShelfMedia

@MainActor
final class CreativeWorkspaceModel: ObservableObject {
    enum Page: String, CaseIterable, Identifiable {
        case image = "图片处理", video = "视频处理", publication = "社交媒体预览"
        var id: String { rawValue }
    }
    @Published var page: Page = .image
    @Published private(set) var projects: [CreativeProject] = []
    @Published private(set) var current: CreativeProject?
    @Published private(set) var assets: [MediaAsset] = []
    @Published private(set) var busy = false
    @Published private(set) var progress: Double?
    @Published private(set) var stage = ""
    @Published var error: String?
    @Published var title = ""
    @Published private(set) var selectedImageID: String?
    @Published private(set) var publicationChoices: [PublicationDraft] = []
    @Published var agentWorking = false
    @Published private(set) var externalUpdatePending = false
    let library: MediaLibrary
    let store: CreativeProjectStore
    let image: ImageStudioModel
    let video: VideoStudioViewModel
    let publication: PublicationStudioModel
    let subtitleTools: SubtitleToolsModel
    lazy var collaboration = AgentCollaborationModel(workspace: self)
    private var started = false
    private var changeMonitor: StudioChangeMonitor?
    private var monitoring = false
    private var monitorGeneration = UUID()
    private var externalRefreshTask: Task<Void, Never>?
    private var externalRetryTask: Task<Void, Never>?
    private var probeQueued = false
    private var refreshFailed = false
    private var lastRefreshError: String?
    private enum ExternalProbeError:Error {case deferred}
    init(library: MediaLibrary, store: CreativeProjectStore = CreativeProjectStore(), image: ImageStudioModel,
         video: VideoStudioViewModel, publication: PublicationStudioModel) {
        self.library=library;self.store=store;self.image=image;self.video=video;self.publication=publication
        self.subtitleTools=SubtitleToolsModel(video:video,library:library)
    }
    var projectAssets: [MediaAsset] { guard let current else{return []};let byID=Dictionary(uniqueKeysWithValues:assets.map{($0.id,$0)});return current.assetIDs.compactMap{byID[$0]} }
    var images: [MediaAsset] { projectAssets.filter{$0.kind == .image} }
    var videos: [MediaAsset] { projectAssets.filter{$0.kind == .video} }
    func start() async {
        guard !started else{return};started=true
        do {projects=try await store.list();assets=try await library.listAssets();if let first=projects.first{await select(first.id)}}
        catch{self.error=error.localizedDescription}
    }
    func startExternalMonitoring() async {
        guard !monitoring else { requestExternalRefresh(); return }
        monitoring=true;monitorGeneration=UUID()
        let generation=monitorGeneration
        do {
            let projectDirectory=await store.directory,mediaDirectory=await library.directory,publicationDirectory=await publication.store.directory
            guard monitoring,monitorGeneration==generation,!Task.isCancelled else{return}
            let monitor=StudioChangeMonitor { [weak self] in Task { @MainActor in self?.requestExternalRefresh() } }
            try monitor.start(directories:[projectDirectory,mediaDirectory.appendingPathComponent("assets"),
                mediaDirectory.appendingPathComponent("projects"),mediaDirectory.appendingPathComponent("artifacts"),publicationDirectory])
            changeMonitor=monitor
            externalRetryTask=Task { [weak self] in
                while !Task.isCancelled {
                    do {try await Task.sleep(for:.seconds(1))}catch{return}
                    guard let self else{return}
                    if self.externalUpdatePending,!self.refreshFailed,self.canApplyExternalRefresh {self.requestExternalRefresh()}
                }
            }
            requestExternalRefresh()
        } catch {monitoring=false;self.error=error.localizedDescription}
    }
    func stopExternalMonitoring() {
        monitoring=false;monitorGeneration=UUID();probeQueued=false
        changeMonitor?.stop();changeMonitor=nil
        externalRetryTask?.cancel();externalRetryTask=nil
        externalRefreshTask?.cancel()
    }
    func requestExternalRefresh() {
        guard monitoring else{return}
        probeQueued=true;refreshFailed=false
        guard externalRefreshTask == nil else{return}
        let generation=monitorGeneration
        externalRefreshTask=Task { [weak self] in await self?.probeExternalChanges(generation:generation) }
    }
    private var hasPendingExternalInput:Bool {
        let unlinkedImage = selectedImageID.flatMap{current?.imageProjectIDs[$0]}.map{$0 != image.project?.id} ?? false
        let unlinkedDraft = publication.draft.map{draft in current.map{!$0.allPublicationDraftIDs.contains(draft.id)} ?? false} ?? false
        return image.hasUnsavedChanges || image.saving || image.exporting || unlinkedImage || unlinkedDraft ||
        StudioRefreshProtection.videoBlocks(projectExists:video.project != nil,dirty:video.dirty,working:video.working,
            recording:video.recording,uncommittedRecording:video.recordingNeedsSave,switching:video.switching) || subtitleTools.isBusy ||
        publication.isDirty || publication.isSaving || publication.isBusy || agentWorking ||
        (current != nil && title != current?.title)
    }
    private var canApplyExternalRefresh:Bool {!busy && !hasPendingExternalInput}
    private func probeExternalChanges(generation:UUID) async {
        probeQueued=false
        defer {
            externalRefreshTask=nil
            if monitoring,probeQueued {requestExternalRefresh()}
        }
        let selectedID=current?.id
        do {
            let listed=try await store.list()
            let available=try await library.listAssets()
            try Task.checkCancellation()
            let target:CreativeProject?
            if let selectedID {
                guard let selected=listed.first(where:{$0.id==selectedID}) else{throw MediaError.notFound}
                target=selected
            } else {target=listed.first}
            var selectedImage:MediaProject?,selectedVideo:MediaProject?,drafts:[PublicationDraft]=[]
            var selectedImageAssetID:String?
            if let target {
                let first=target.assetIDs.first{ id in available.contains{$0.id==id && $0.kind == .image} }
                let imageAsset=selectedImageID.flatMap{target.assetIDs.contains($0) ? $0:nil} ?? first
                selectedImageAssetID=imageAsset
                if let imageAsset,let id=target.imageProjectIDs[imageAsset] {selectedImage=try await library.project(id:id)}
                if let id=target.videoProjectID {selectedVideo=try await library.project(id:id)}
                for id in target.allPublicationDraftIDs {drafts.append(try await publication.store.load(id:id))}
            }
            let allArtifacts=try await library.listArtifacts()
            try Task.checkCancellation()
            guard monitoring,monitorGeneration==generation,current?.id==selectedID else{return}
            projects=listed;assets=available
            guard let target else{externalUpdatePending=false;lastRefreshError=nil;return}
            var owners=Set(target.assetIDs+Array(target.imageProjectIDs.values));if let id=target.videoProjectID{owners.insert(id)}
            let scoped=allArtifacts.filter{owners.contains($0.projectID) || target.artifactIDs.contains($0.id)}
            let preferredDraft=publication.draft.flatMap{draft in drafts.first{$0.id==draft.id}} ?? drafts.first
            let hasUnlinkedImage=selectedImageAssetID != nil && selectedImage == nil
            let hasUnlinkedVideo=target.videoProjectID==nil && target.assetIDs.contains{id in available.contains{$0.id==id && $0.kind == .video}}
            let changed=target != current || hasUnlinkedImage || hasUnlinkedVideo ||
                (selectedImage != nil && (selectedImage?.id != image.project?.id || selectedImage?.revision != image.project?.revision)) ||
                (selectedVideo != nil && (selectedVideo?.id != video.project?.id || selectedVideo?.revision != video.project?.revision)) ||
                (preferredDraft != nil && (preferredDraft?.id != publication.draft?.id || preferredDraft?.revision != publication.draft?.revision)) ||
                drafts != publicationChoices || scoped != publication.artifacts
            guard changed else{externalUpdatePending=false;lastRefreshError=nil;return}
            externalUpdatePending=true
            guard canApplyExternalRefresh else{return}
            // Recheck after all reads and lock the actual editor controls before
            // invoking any child selection method that can await native IO.
            busy=true;stage="读取 Agent 更新…"
            defer{busy=false;stage=""}
            guard !hasPendingExternalInput,monitoring,monitorGeneration==generation else{return}
            try Task.checkCancellation()
            try await activate(target,forceReload:true,automatic:true)
            guard monitoring,monitorGeneration==generation else{return}
            externalUpdatePending=false;lastRefreshError=nil
        } catch {
            if Task.isCancelled || !monitoring || monitorGeneration != generation{return}
            if error is ExternalProbeError {externalUpdatePending=true;return}
            externalUpdatePending=true;refreshFailed=true
            let message="自动读取 Agent 更新未完成："+error.localizedDescription
            if lastRefreshError != message {lastRefreshError=message;self.error=message}
        }
    }
    func flush() async throws {
        guard !video.working,!image.exporting else{throw MediaError.invalid("媒体正在处理，请等待完成，或先取消处理后再切换项目。") }
        await subtitleTools.cancelAndWait()
        try await image.prepareForTermination()
        _ = try await video.flush()
        try await publication.preserveBeforeLeaving()
        try await syncImageLink()
        if var value=current,let project=video.project,project.id==value.videoProjectID {
            let extra=project.assetIDs.filter{!value.assetIDs.contains($0)}
            if !extra.isEmpty {value.assetIDs += extra;try await save(value);assets=try await library.listAssets();try await scopePublication()}
        }
        if var value=current,value.title != title {value.title=title;try await save(value)}
    }
    func prepareForTermination() async throws {
        stopExternalMonitoring()
        await externalRefreshTask?.value
        if agentWorking {await collaboration.prepareForTermination()}
        guard !agentWorking else{throw MediaError.invalid("Agent 协作操作尚未完成，请等待完成后再退出。")}
        await subtitleTools.prepareForTermination()
        try await video.prepareForTermination()
        try await flush()
    }
    private func syncImageLink() async throws {
        guard var current,let assetID=selectedImageID,let id=image.project?.id,
              current.assetIDs.contains(assetID),current.imageProjectIDs[assetID] != id else{return}
        current.imageProjectIDs[assetID]=id;try await save(current);try await scopePublication()
    }
    func create() async {
        guard !busy else{return};busy=true;stage="创建项目…";defer{busy=false;stage=""}
        do {try await flush();let project=try await store.create(title:"新创作项目",assetIDs:[]);try await activate(project);projects=try await store.list()}
        catch{self.error=error.localizedDescription}
    }
    func select(_ id:String) async {
        guard !busy,current?.id != id else{return};busy=true;stage="打开项目…";defer{busy=false;stage=""}
        do {try await flush();let project=try await store.load(id:id);try await activate(project);projects=try await store.list()}
        catch{self.error=error.localizedDescription}
    }
    private func activate(_ project:CreativeProject, forceReload:Bool = false, automatic:Bool = false) async throws {
        if automatic {try Task.checkCancellation();guard !hasPendingExternalInput else{throw ExternalProbeError.deferred}}
        var value=project
        let available=try await library.listAssets()
        let byID=Dictionary(uniqueKeysWithValues:available.map{($0.id,$0)})
        let sources=try value.assetIDs.map{id -> MediaAsset in
            guard let asset=byID[id] else{throw MediaError.notFound};return asset
        }
        for id in value.assetIDs {_ = try await library.assetURL(id:id)}
        for (assetID,id) in value.imageProjectIDs {
            let document=try await library.project(id:id)
            guard byID[assetID]?.kind == .image,document.kind == .image,document.assetIDs == [assetID] else{throw MediaError.invalid("图片项目与对应原件不匹配，未切换项目。")}
            try document.decodeRecipe(ImageRecipe.self).validate()
        }
        if let id=value.videoProjectID {
            let document=try await library.project(id:id)
            guard document.kind == .video else{throw MediaError.invalid("视频项目类型不匹配，未切换项目。")}
            let recipe=try document.decodeRecipe(VideoRecipe.self);try recipe.validate()
            guard Set(recipe.assetIDs).isSubset(of:Set(value.assetIDs)) else{throw MediaError.invalid("视频时间线引用了项目之外的原件，未切换项目。")}
        }
        for id in value.allPublicationDraftIDs {_ = try await publication.store.load(id:id)}
        // Prepare persistent links before changing any visible selection.
        let firstImage=sources.first{$0.kind == .image && $0.id == selectedImageID} ?? sources.first{$0.kind == .image}
        if let firstImage,value.imageProjectIDs[firstImage.id] == nil {
            let document=try await library.createProject(title:firstImage.displayName,kind:.image,assetIDs:[firstImage.id],recipe:ImageRecipe())
            value.imageProjectIDs[firstImage.id]=document.id
        }
        let movies=sources.filter{$0.kind == .video}
        if value.videoProjectID == nil,!movies.isEmpty {
            // The shared service owns first-video linking and never rewrites an
            // existing Agent-authored timeline or guesses a global document.
            if value != project {value=try await store.save(value,expectedRevision:project.revision)}
            let projectDirectory=await store.directory
            let service=CreativeAgentService(library:library,projects:store,publications:publication.store,
                directory:projectDirectory.deletingLastPathComponent().appendingPathComponent("Agent"))
            let result=try await service.ensureVideoProject(projectID:value.id,expectedRevision:value.revision,title:value.title,includeImages:false)
            guard case .object(let object)=result,let saved=object["project"] else{throw MediaError.invalid("视频时间线关联结果不完整。")}
            value=try saved.decode(CreativeProject.self)
        }
        if value.publicationDraftID == nil {
            if let existing=value.allPublicationDraftIDs.first {value.publicationDraftID=existing}
            else {value.publicationDraftID=try await publication.store.create(platform:.xiaohongshu,format:.imagePost,title:value.title,body:"").id}
        }
        if let id=value.publicationDraftID,value.publicationDraftID != project.publicationDraftID,!value.publicationDraftIDs.contains(id) {
            value.publicationDraftIDs.append(id)
        }
        if value != project {
            let persisted=try await store.load(id:value.id)
            if persisted != value {value=try await store.save(value,expectedRevision:value.revision)}
        }
        if automatic {try Task.checkCancellation();guard !hasPendingExternalInput else{throw ExternalProbeError.deferred}}
        let previousImage=image.project?.id,previousVideo=current?.videoProjectID,previousPublication=publication.draft?.id
        let desiredPublication=automatic ? previousPublication.flatMap{value.allPublicationDraftIDs.contains($0) ? $0:nil} ?? value.publicationDraftID : value.publicationDraftID
        do {
            if let firstImage,let id=value.imageProjectIDs[firstImage.id] {
                let saved=try await library.project(id:id)
                let needsReload = !automatic || image.project?.id != id || image.project?.revision != saved.revision
                if automatic {try Task.checkCancellation()}
                if needsReload {await image.select(id, force: forceReload)}
                guard image.project?.id==id else{throw MediaError.invalid(image.error ?? "图片项目未能打开。")}
                if forceReload {
                    let latest=try await library.project(id:id)
                    guard image.project?.revision == latest.revision else{throw MediaError.conflict}
                }
            } else {try await image.clearSelection()}
            if let id=value.videoProjectID {
                let saved=try await library.project(id:id)
                if automatic {try Task.checkCancellation()}
                if !automatic || video.project?.id != id || video.project?.revision != saved.revision {try await video.openProject(id:id)}
                else {await video.load()}
            } else { try await video.clearSelection() }
            if let id=desiredPublication {
                let saved=try await publication.store.load(id:id)
                if automatic {try Task.checkCancellation()}
                if !automatic || publication.draft?.id != id || publication.draft?.revision != saved.revision {try await publication.selectDraft(id:id, forceReload: forceReload)}
                if forceReload {
                    let latest=try await publication.store.load(id:id)
                    guard publication.draft?.revision == latest.revision else{throw MediaError.conflict}
                }
            }
        } catch {
            if automatic,Task.isCancelled {throw error}
            if let previousImage {await image.select(previousImage)}else{try? await image.clearSelection()}
            if let previousVideo {try? await video.openProject(id:previousVideo)}else{try? await video.clearSelection()}
            if let previousPublication {try? await publication.selectDraft(id:previousPublication)}
            throw error
        }
        if automatic {try Task.checkCancellation()}
        current=value;title=value.title;selectedImageID=firstImage?.id;assets=available
        try await scopePublication()
        try await refreshPublicationChoices()
    }
    private func save(_ value:CreativeProject) async throws {
        current=try await store.save(value,expectedRevision:value.revision)
        projects=try await store.list()
    }
    private func scopePublication() async throws {
        guard let current else{return}
        for asset in projectAssets {_ = try await library.artifact(fromAssetID:asset.id)}
        var ids=Set(current.assetIDs+Array(current.imageProjectIDs.values))
        if let id=current.videoProjectID{ids.insert(id)}
        publication.artifactScope=ids
        publication.artifactIDsScope=Set(current.artifactIDs)
        await publication.refreshLibrary()
    }
    private func refreshPublicationChoices() async throws {
        guard let current else {publicationChoices=[];return}
        var choices:[PublicationDraft]=[]
        for id in current.allPublicationDraftIDs {choices.append(try await publication.store.load(id:id))}
        publicationChoices=choices
    }
    func reloadAgentUpdates(discoveredProjects:[CreativeProject]? = nil) async throws {
        guard !busy else{throw MediaError.invalid("请先结束当前项目操作。")}
        let id=current?.id
        busy=true;stage="读取 Agent 更新…";defer{busy=false;stage=""}
        try await flush()
        if let discoveredProjects {projects=discoveredProjects}
        else {projects=try await store.list()}
        if let target=id ?? projects.first?.id {
            let value=try await store.load(id:target)
            try await activate(value,forceReload:true)
        }
    }
    func adoptAgentProject(_ project:CreativeProject) async throws {
        guard !busy else{throw MediaError.invalid("请先结束当前项目操作。")}
        busy=true;stage="打开 Agent 项目副本…";defer{busy=false;stage=""}
        try await flush()
        try await activate(project,forceReload:true)
        projects=try await store.list()
    }
    func selectPublication(_ id:String) async throws {
        guard !busy,var value=current,value.allPublicationDraftIDs.contains(id) else{throw MediaError.invalid("请选择当前项目的文案草稿。")}
        guard publication.draft?.id != id else{return}
        busy=true;defer{busy=false}
        try await flush()
        value=current ?? value
        let previous=publication.draft?.id
        try await publication.selectDraft(id:id)
        do {value.publicationDraftID=id;try await save(value);try await refreshPublicationChoices()}
        catch {if let previous{try? await publication.selectDraft(id:previous)};throw error}
    }
    func refreshAfterAgentWrite(projectID:String) async throws {
        guard current?.id == projectID else{throw MediaError.invalid("项目已切换；Agent 结果已保存，请回原项目读取。")}
        // Gateway already wrote with CAS. Flush only genuine live changes;
        // clean documents must adopt the newly written revision, even same ID.
        try await reloadAgentUpdates()
    }
    func copyHandoff() async {
        do {
            try await flush();guard let current else{return}
            let url=Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agentshelf")
            let helper=FileManager.default.isExecutableFile(atPath:url.path) ? quote(url.path):"agentshelf"
            let prefix=["AGENTSHELF_DATA_DIRECTORY","AGENTSHELF_CACHE_DIRECTORY"].compactMap{key in ProcessInfo.processInfo.environment[key].map{key+"="+quote($0)}}.joined(separator:" ")
            let text="请先读取本机创作项目，再核对并修改配方，保留原件与较新的手工编辑。\n项目：\(current.title)\nID：\(current.id)\n读取：\(prefix) \(helper) project show \(current.id) --json\n交接：\(prefix) \(helper) project context \(current.id)\n用 media / content 命令处理对应内容；不要自动发布到平台。"
            NSPasteboard.general.clearContents();NSPasteboard.general.setString(text,forType:.string)
        }catch{self.error=error.localizedDescription}
    }
    private func quote(_ value:String)->String {"'"+value.replacingOccurrences(of:"'",with:"'\\''")+"'"}
    private func linkVideo() async throws {
        guard var value=current,let id=video.project?.id else{return};value.videoProjectID=id;try await save(value)
    }
    func createVideoFromImages() async {
        guard !busy, current?.videoProjectID == nil, !images.isEmpty else { return }
        busy = true; stage = "准备图片视频…"; defer { busy = false; stage = "" }
        do {
            try await flush()
            _ = try await video.createFromAssets(images, title: title)
            try await linkVideo()
            try await scopePublication()
            page = .video
        } catch { self.error = error.localizedDescription }
    }
    func rename() async {
        guard !busy,var value=current else{return}
        value.title=title
        do{try await save(value)}catch{self.error=error.localizedDescription}
    }
    func chooseImport() {
        let panel=NSOpenPanel();panel.allowsMultipleSelection=true;panel.allowedContentTypes=[.image,.movie,.audio]
        panel.message="选择这个项目的图片、视频或声音，可一次导入多份；原件会单独保留。"
        guard panel.runModal() == .OK else{return};let urls=panel.urls
        Task{await importFiles(urls)}
    }
    func importFiles(_ urls:[URL]) async {
        guard !busy,!urls.isEmpty else{return};busy=true;progress=0;var imported=0;defer{busy=false;progress=nil;stage=""}
        do {
            try await flush()
            if current == nil {let p=try await store.create(title:"新创作项目",assetIDs:[]);try await activate(p)}
            for (index,url) in urls.enumerated() {
                stage="导入 \(index+1) / \(urls.count)：\(url.lastPathComponent)"
                let access=url.startAccessingSecurityScopedResource();defer{if access{url.stopAccessingSecurityScopedResource()}}
                let item=try await library.importAsset(from:url,progress:{[weak self] fraction in Task{@MainActor in self?.progress=(Double(index)+fraction)/Double(urls.count)}})
                guard var value=current else{throw MediaError.notFound}
                if !value.assetIDs.contains(item.id){value.assetIDs.append(item.id);try await save(value)}
                imported += 1
                assets=try await library.listAssets()
            }
            assets=try await library.listAssets()
            if let id=current?.videoProjectID {
                try await video.openProject(id:id)
                let used=Set(video.recipe.assetIDs);video.addAssets(projectAssets.filter{!used.contains($0.id) && $0.kind != .image})
                _ = try await video.flush()
            } else if !videos.isEmpty {try await video.createFromAssets(videos,title:current?.title ?? "视频");try await linkVideo()}
            if selectedImageID == nil,let first=images.first {try await openImage(first)}
            try await scopePublication()
            if images.isEmpty,!videos.isEmpty{page = .video}
        } catch {
            let failure=error.localizedDescription
            assets=(try? await library.listAssets()) ?? assets
            if selectedImageID == nil,let first=images.first {try? await openImage(first)}
            if current?.videoProjectID == nil,!videos.isEmpty {
                do{try await video.createFromAssets(videos,title:current?.title ?? "视频");try await linkVideo()}catch{}
            }
            try? await scopePublication()
            self.error=imported>0 ? "已保留前 \(imported) 份导入素材。\(failure)" : failure
        }
    }
    func selectImage(_ asset:MediaAsset) async {
        guard !busy else{return};busy=true;defer{busy=false}
        do{try await openImage(asset);page = .image}catch{self.error=error.localizedDescription}
    }
    private func openImage(_ asset:MediaAsset) async throws {
        guard var value=current,value.assetIDs.contains(asset.id) else{throw MediaError.notFound}
        try await image.prepareForTermination()
        try await syncImageLink()
        value=current ?? value
        let id:String
        if let existing=value.imageProjectIDs[asset.id]{id=existing}
        else {let p=try await library.createProject(title:asset.displayName,kind:.image,assetIDs:[asset.id],recipe:ImageRecipe());id=p.id;value.imageProjectIDs[asset.id]=id;try await save(value)}
        await image.select(id)
        guard image.project?.id==id else{throw MediaError.invalid(image.error ?? "图片项目未能打开。")}
        selectedImageID=asset.id
        try await scopePublication()
    }
}

struct CreativeWorkspaceView: View {
    @ObservedObject var model:CreativeWorkspaceModel
    var body:some View {
        StudioWorkspaceFrame(id: "creative") {
            header
            if model.busy {HStack{if let progress=model.progress{ProgressView(value:progress).frame(maxWidth:180)}else{ProgressView().controlSize(.small)};Text(model.stage).font(.caption);Spacer()}.padding(10)}
            AgentCollaborationStatusView(model:model.collaboration)
            if model.externalUpdatePending {
                HStack {
                    Text("Agent 有更新，保存修改 / 结束处理后自动读取。").font(.caption).foregroundStyle(.black)
                    Spacer()
                    Button("读取更新") {Task{await model.collaboration.readUpdates()}}
                        .disabled(model.busy || model.agentWorking || model.video.working || model.image.exporting)
                }.padding(.horizontal,12).padding(.vertical,8)
            }
            if let error=model.error{HStack{Image(systemName:"exclamationmark.triangle");Text(error).textSelection(.enabled);Spacer();Button("关闭"){model.error=nil}}.padding(10).background(.orange.opacity(0.12))}
            if model.current != nil {
                Picker("工作页",selection:$model.page){ForEach(CreativeWorkspaceModel.Page.allCases){Text($0.rawValue).tag($0)}}
                    .pickerStyle(.segmented).padding(10).studioLayoutRegion("creative.tabs")
                if model.page == .image,!model.images.isEmpty {imageStrip}
                Divider()
            }
        } content: {
            if model.current != nil { page.disabled(model.busy || model.agentWorking) }
            else {ContentUnavailableView("新建创作项目",systemImage:"square.stack.3d.up",description:Text("把图片、视频和文案放在同一个项目，逐个处理，再预览社交媒体效果。"))}
        }
        .task{await model.start();await model.startExternalMonitoring()}
        .onDisappear{model.stopExternalMonitoring()}
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)){_ in model.requestExternalRefresh()}
        .onChange(of:model.page){_,_ in model.requestExternalRefresh()}
    }
    private var header:some View {
        StudioAdaptiveToolbar {
            projectControls.studioLayoutRegion("creative.projectControls")
        } trailing: {
            actionControls
        }.padding(10).background(.bar)
    }
    private var projectControls:some View {
        HStack{
            Menu{ForEach(model.projects){project in Button(project.title){Task{await model.select(project.id)}}}}label:{Label("项目",systemImage:"square.stack")}
            if model.current != nil {TextField("项目名称",text:$model.title).textFieldStyle(.roundedBorder).frame(width:170).onSubmit{Task{await model.rename()}}}
        }.disabled(model.busy || model.agentWorking)
    }
    private var actionControls:some View {
        HStack{Button("新建项目"){Task{await model.create()}};Button("添加图片 / 视频…",action:model.chooseImport);AgentCollaborationMenu(model:model.collaboration);if model.current != nil{Button("保存项目"){Task{do{try await model.flush();await model.rename()}catch{model.error=error.localizedDescription}}}}}.disabled(model.busy || model.agentWorking)
    }
    private var imageStrip:some View {
        ScrollView(.horizontal){LazyHStack{ForEach(model.images){asset in Button{Task{await model.selectImage(asset)}}label:{HStack{CreativeAssetThumbnail(asset:asset,library:model.library);Label(asset.displayName,systemImage:model.selectedImageID==asset.id ? "checkmark.circle.fill":"photo").lineLimit(1)}}.buttonStyle(.bordered)}}.frame(height:52).padding(.horizontal,10).padding(.bottom,8)}
    }
    @ViewBuilder private var page:some View {
        switch model.page {
        case .image:if model.images.isEmpty{empty("添加图片后逐张精修")}else{ImageStudioView(model:model.image,embedded:true)}
        case .video:
            if model.current?.videoProjectID != nil || !model.videos.isEmpty {
                VideoStudioView(model:model.video,embedded:true,assetIDs:model.current?.assetIDs,subtitleTools:model.subtitleTools)
            } else if !model.images.isEmpty {
                StudioWorkspaceFrame(id: "video.images") {
                    HStack {
                        Text("用图片制作动态视频").font(.headline)
                        Button("从本项目图片创建视频") { Task { await model.createVideoFromImages() } }
                        Spacer()
                    }.padding(12)
                } content: {
                    Text("每张图片默认显示 3 秒，可以调整时长、放大、缩小、平移，再添加会弹入弹出的文字。原图片保留。")
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(12)
                }
            } else { empty("添加图片或视频后开始制作") }
        case .publication:PublicationStudioView(model:model.publication,managesDraftSelection:false,importAction:model.chooseImport,
            projectDrafts:model.publicationChoices,selectProjectDraft:{id in Task{do{try await model.selectPublication(id)}catch{model.error=error.localizedDescription}}},
            createProjectDraft:{platform,format in Task{await model.collaboration.createDraft(platform:platform,format:format)}})
        }
    }
    private func empty(_ message:String)->some View{ContentUnavailableView(message,systemImage:"photo.on.rectangle",description:Text("点击上方“添加图片 / 视频”，可以和现有素材放在同一个项目。"))}
}

private struct CreativeAssetThumbnail:View {
    let asset:MediaAsset
    let library:MediaLibrary
    @State private var result:ImageRenderResult?
    var body:some View {
        Group{if let result{Image(decorative:result.cgImage,scale:1).resizable().scaledToFit()}else{Image(systemName:"photo")}}
            .frame(width:40,height:32).clipShape(RoundedRectangle(cornerRadius:3))
            .task(id:asset.id){do{let url=try await library.assetURL(id:asset.id);let image=try await ImageRenderer().preview(sourceURL:url,recipe:ImageRecipe(),maxDimension:96);try Task.checkCancellation();result=image}catch{result=nil}}
    }
}
