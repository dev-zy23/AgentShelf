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
    let library: MediaLibrary
    let store: CreativeProjectStore
    let image: ImageStudioModel
    let video: VideoStudioViewModel
    let publication: PublicationStudioModel
    let subtitleTools: SubtitleToolsModel
    lazy var collaboration = AgentCollaborationModel(workspace: self)
    private var started = false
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
    private func activate(_ project:CreativeProject, forceReload:Bool = false) async throws {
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
            let recipe=VideoRecipe(clips:movies.map{VideoClip(assetID:$0.id)})
            let document=try await library.createProject(title:value.title,kind:.video,assetIDs:recipe.assetIDs,recipe:recipe)
            value.videoProjectID=document.id
        }
        if value.publicationDraftID == nil {
            if let existing=value.allPublicationDraftIDs.first {value.publicationDraftID=existing}
            else {value.publicationDraftID=try await publication.store.create(platform:.xiaohongshu,format:.imagePost,title:value.title,body:"").id}
        }
        if let id=value.publicationDraftID,value.publicationDraftID != project.publicationDraftID,!value.publicationDraftIDs.contains(id) {
            value.publicationDraftIDs.append(id)
        }
        if value != project {value=try await store.save(value,expectedRevision:project.revision)}
        let previousImage=image.project?.id,previousVideo=current?.videoProjectID,previousPublication=current?.publicationDraftID
        do {
            if let firstImage,let id=value.imageProjectIDs[firstImage.id] {
                await image.select(id, force: forceReload)
                guard image.project?.id==id else{throw MediaError.invalid(image.error ?? "图片项目未能打开。")}
                if forceReload {
                    let latest=try await library.project(id:id)
                    guard image.project?.revision == latest.revision else{throw MediaError.conflict}
                }
            } else {try await image.clearSelection()}
            if let id=value.videoProjectID {try await video.openProject(id:id)}
            if let id=value.publicationDraftID {
                try await publication.selectDraft(id:id, forceReload: forceReload)
                if forceReload {
                    let latest=try await publication.store.load(id:id)
                    guard publication.draft?.revision == latest.revision else{throw MediaError.conflict}
                }
            }
        } catch {
            if let previousImage {await image.select(previousImage)}else{try? await image.clearSelection()}
            if let previousVideo {try? await video.openProject(id:previousVideo)}
            if let previousPublication {try? await publication.selectDraft(id:previousPublication)}
            throw error
        }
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
        .task{await model.start()}
        .onChange(of:model.page){_,page in if page == .publication{Task{do{try await model.flush();await model.publication.refreshLibrary()}catch{model.error=error.localizedDescription}}}}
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
        case .video:if model.videos.isEmpty{empty("添加一个或多个视频后开始制作")}else{VStack(spacing:0){StudioAdaptiveToolbar { SubtitleToolsView(model:model.subtitleTools).studioLayoutRegion("video.subtitleControls") } trailing: { EmptyView() }.padding(.horizontal,12).padding(.vertical,8);VideoStudioView(model:model.video,embedded:true,assetIDs:model.current?.assetIDs)}}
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
