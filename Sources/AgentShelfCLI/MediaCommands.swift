import Foundation
import AgentShelfCore
import AgentShelfMedia

enum MediaCommands {
    static func run(_ args: [String], library: MediaLibrary = MediaLibrary(),
                    projects: CreativeProjectStore = CreativeProjectStore(), gateway: AgentGateway? = nil,
                    output: (@Sendable (Data) throws -> Void)? = nil) async throws {
        guard let command=args.first, command != "--help", command != "help" else { print(help); return }
        let o=try ParsedArguments(Array(args.dropFirst()), values:["--asset","--title","--file","--revision","--output","--format","--kind","--project","--project-revision"],flags:["--json"])
        if command != "create", o.has("--project") || o.has("--project-revision") {
            throw MediaError.invalid("--project 与 --project-revision 只用于 media create。")
        }
        func emit<T: Encodable>(_ value: T) throws {
            if let output {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                try output(encoder.encode(value))
            } else { try json(value) }
        }
        switch command {
        case "import":
            try o.requirePositionals(1)
            try emit(await library.importAsset(from:url(o.positionals[0])))
        case "assets":
            try o.requirePositionals(0); try emit(await library.listAssets())
        case "asset":
            try o.requirePositionals(1)
            guard let asset=try await library.listAssets().first(where:{$0.id==o.positionals[0]}) else{throw MediaError.notFound}
            try emit(AssetInspection(asset:asset,filePath:await library.assetURL(id:asset.id).path))
        case "artifacts":
            try o.requirePositionals(0); try emit(await library.listArtifacts())
        case "artifact":
            try o.requirePositionals(1)
            guard let artifact=try await library.listArtifacts().first(where:{$0.id==o.positionals[0]}) else{throw MediaError.notFound}
            try emit(ArtifactInspection(artifact:artifact,filePath:await library.artifactURL(id:artifact.id).path))
        case "projects":
            try o.requirePositionals(0)
            let kind:MediaKind?
            if let raw=o.values["--kind"] {guard let value=MediaKind(rawValue:raw) else{throw MediaError.invalid("--kind 需要 image、video 或 audio。")};kind=value}else{kind=nil}
            try emit(await library.listProjects(kind:kind))
        case "show", "context":
            try o.requirePositionals(1);let project=try await library.project(id:o.positionals[0])
            if command=="show" {try emit(project)}else {
                let associationHelp = project.kind == .video ? """
                这是独立视频剪辑文档；只有关联到创作项目后才会出现在该项目的剪辑时间线中。
                关联：agentshelf agent call attach_video_project --stdin --json
                参数：project_id、expected_revision、video_project_id（本ID）、video_revision（本修订）
                """ : "这是独立媒体编辑文档，创作项目通过关联引用管理原件与编辑结果。"
                print("""
                请检查这个本机媒体项目，再修改配方或导出；保留原件。
                项目ID：\(project.id)
                项目类型：\(project.kind.rawValue)
                \(associationHelp)
                预期修订：\(project.revision)
                读取：agentshelf media show \(project.id) --json
                更新：agentshelf media update \(project.id) --revision \(project.revision) --file recipe.json --json
                导出：agentshelf media render \(project.id) --revision \(project.revision) --output 新文件路径 --json
                若发生冲突，重新读取并核对，不覆盖新的手工编辑。
                """)
            }
        case "create":
            try o.requirePositionals(0)
            let association: (id: String, revision: Int)?
            if o.has("--project") || o.has("--project-revision") {
                guard let id = o.values["--project"], let raw = o.values["--project-revision"], let revision = Int(raw), revision > 0 else {
                    throw MediaError.invalid("关联创作项目需要同时提供 --project 创作项目ID 与 --project-revision 当前修订号。")
                }
                association = (id, revision)
            } else { association = nil }
            guard let assetID=o.values["--asset"] else{throw MediaError.invalid("请用 --asset 指定已导入的图片或视频。")}
            guard let asset=try await library.listAssets().first(where:{$0.id==assetID}) else{throw MediaError.notFound}
            // An image still defaults to its image editor. Only an explicit
            // video recipe requests a slideshow or mixed-media timeline.
            let explicitVideo:VideoRecipe?
            if let path=o.values["--file"],asset.kind == .image {
                let raw=try JSONDecoder().decode(MediaJSON.self,from:MediaFiles.read(url(path)))
                if case .object(let fields)=raw,fields["clips"] != nil {explicitVideo=try videoRecipe(url(path))}
                else {explicitVideo=nil}
            } else {explicitVideo=nil}
            let parent: CreativeProject?
            if let association {
                guard asset.kind == .video || (asset.kind == .image && explicitVideo != nil) else {
                    throw MediaError.unsupported("图片原件默认创建精修文档；关联图片视频时间线需用 --file 显式提供视频配方。")
                }
                let current = try await projects.load(id: association.id)
                guard current.revision == association.revision else { throw MediaError.conflict }
                guard current.videoProjectID == nil else { throw MediaError.invalid("该创作项目已有剪辑时间线；请读取现有文档继续编辑，不创建或替换其他时间线。") }
                guard current.assetIDs.contains(asset.id) else { throw MediaError.invalid("所选视频原件不属于该创作项目，请先通过 import_asset 关联素材。") }
                parent = current
            } else { parent = nil }
            let result:MediaProject
            if asset.kind == .image,explicitVideo == nil {
                let recipe=try o.values["--file"].map{try imageRecipe(url($0))} ?? ImageRecipe()
                result=try await library.createProject(title:o.values["--title"] ?? asset.displayName,kind:.image,assetIDs:[assetID],recipe:recipe)
            } else if asset.kind == .video || explicitVideo != nil {
                let recipe=try explicitVideo ?? o.values["--file"].map{try videoRecipe(url($0))} ?? VideoRecipe(clips:[VideoClip(assetID:assetID)])
                try recipe.validate()
                try await MediaEditingAgentService.validateVideoRecipeSources(recipe,library:library,allowedAssetIDs:parent?.assetIDs)
                result=try await library.createProject(title:o.values["--title"] ?? asset.displayName,kind:.video,assetIDs:recipe.assetIDs,recipe:recipe)
            } else {throw MediaError.unsupported("声音素材请作为视频配方中的独立音轨使用。")}
            if let association {
                let storeRoot = await projects.directory.deletingLastPathComponent()
                let shared = gateway ?? AgentGateway(service: CreativeAgentService(library: library, projects: projects,
                    publications: PublicationStore(directory: storeRoot.appendingPathComponent("PublicationDrafts")),
                    directory: storeRoot.appendingPathComponent("Agent")))
                let linked: MediaJSON
                do {
                    linked = try await shared.invoke("attach_video_project", arguments: .object([
                        "project_id": .string(association.id), "expected_revision": .number(Double(association.revision)),
                        "video_project_id": .string(result.id), "video_revision": .number(Double(result.revision))
                    ]), transport: "cli")
                } catch {
                    let failure = AgentFailure(error)
                    var saved: [String: MediaJSON] = ["video_project": try MediaJSON(result), "created": .bool(true), "attached": .bool(false)]
                    if case .object(let details) = failure.result { for (key, value) in details { saved[key] = value } }
                    throw AgentServiceError.partialFailure(message: "独立视频剪辑文档已创建（ID：\(result.id)），但关联结果未确认。请保留此 ID，读取创作项目核对后再关联，不要重复创建。\(failure.message)", result: .object(saved))
                }
                if case .object(var response) = linked {
                    response["created"] = .bool(true)
                    try emit(MediaJSON.object(response))
                } else { try emit(linked) }
            } else { try emit(result) }
        case "update":
            try o.requirePositionals(1)
            guard let path=o.values["--file"],let raw=o.values["--revision"],let revision=Int(raw),revision>0 else {
                throw MediaError.invalid("更新需要 --file 配方.json 和 --revision 当前修订号。")
            }
            var project=try await library.project(id:o.positionals[0])
            guard project.revision==revision else{throw MediaError.conflict}
            if project.kind == .image {try project.setRecipe(imageRecipe(url(path)))}
            else if project.kind == .video {
                let recipe=try videoRecipe(url(path));try await MediaEditingAgentService.validateVideoRecipeSources(recipe,library:library)
                try project.setRecipe(recipe);project.assetIDs=recipe.assetIDs
            }
            else{throw MediaError.unsupported("此项目尚无编辑配方。") }
            if let title=o.values["--title"]{project.title=title}
            try emit(await library.saveProject(project,expectedRevision:revision))
        case "render":
            try o.requirePositionals(1)
            guard let path=o.values["--output"] else{throw MediaError.invalid("请用 --output 指定一个尚不存在的成品文件。")}
            let project=try await library.project(id:o.positionals[0])
            if let raw=o.values["--revision"] {
                guard Int(raw)==project.revision else{throw MediaError.conflict}
            }
            let output:URL
            if project.kind == .image,let id=project.assetIDs.first {
                let recipe=try project.decodeRecipe(ImageRecipe.self);try recipe.validate()
                let raw=o.values["--format"] ?? (["jpg","jpeg"].contains(url(path).pathExtension.lowercased()) ? "jpeg":"png")
                guard let format=ImageExportFormat(rawValue:raw) else{throw MediaError.invalid("--format 需要 png 或 jpeg。")}
                let source=try await library.assetURL(id:id)
                output=try await ImageRenderer().export(sourceURL:source,recipe:recipe,to:url(path),format:format).url
            } else if project.kind == .video {
                let recipe=try project.decodeRecipe(VideoRecipe.self);try recipe.validate()
                try await MediaEditingAgentService.validateVideoRecipeSources(recipe,library:library)
                var assets:[String:URL]=[:];for id in recipe.assetIDs{assets[id]=try await library.assetURL(id:id)}
                output=try await VideoRenderer().export(recipe:recipe,assets:assets,to:url(path))
            } else{throw MediaError.unsupported("此项目没有可用渲染器。")}
            do{try emit(await library.registerArtifact(file:output,project:project,kind:project.kind))}
            catch{throw MediaError.invalid("成品文件已保存，但素材库登记失败，请保留文件并重新读取项目核对。")}
        case "cover":
            try o.requirePositionals(1)
            guard let path=o.values["--output"] else{throw MediaError.invalid("需要 --output 新封面.png。")}
            let project=try await library.project(id:o.positionals[0]);guard project.kind == .video else{throw MediaError.unsupported("封面需要视频项目。")}
            if let revision=o.values["--revision"]{guard Int(revision)==project.revision else{throw MediaError.conflict}}
            let recipe=try project.decodeRecipe(VideoRecipe.self)
            guard let artifact=try await library.listArtifacts().first(where:{$0.projectID==project.id && $0.projectRevision==project.revision && $0.kind == .video}) else{throw MediaError.invalid("请先导出当前修订的视频，再导出对应封面。")}
            let source=try await library.artifactURL(id:artifact.id)
            let result=try await VideoRenderer().exportCover(videoURL:source,time:recipe.coverTime,to:url(path))
            try emit(await library.registerArtifact(file:result,project:project,kind:.image))
        default: throw MediaError.invalid("未知 media 命令，请运行 agentshelf media --help。")
        }
    }
    private struct AssetInspection: Encodable {let asset:MediaAsset;let filePath:String}
    private struct ArtifactInspection: Encodable {let artifact:MediaArtifact;let filePath:String}
    private static func imageRecipe(_ file:URL)throws->ImageRecipe {
        let data=try MediaFiles.read(file)
        let raw=try JSONDecoder().decode(MediaJSON.self,from:data)
        let recipe=try raw.decode(ImageRecipe.self);try recipe.validate()
        guard try MediaJSON(recipe)==raw else{throw MediaError.invalid("配方包含未知字段或不支持的值，请先读取项目再修改。")}
        return recipe
    }
    private static func videoRecipe(_ file:URL)throws->VideoRecipe {
        let raw=try JSONDecoder().decode(MediaJSON.self,from:MediaFiles.read(file))
        let recipe=try raw.decode(VideoRecipe.self);try recipe.validate()
        guard try MediaJSON(recipe)==raw else{throw MediaError.invalid("视频配方包含未知字段。")};return recipe
    }
    static func url(_ path:String)->URL {URL(fileURLWithPath:(path as NSString).expandingTildeInPath).standardizedFileURL}
    static func json<T:Encodable>(_ value:T)throws {
        let e=JSONEncoder();e.outputFormatting=[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        let data=try e.encode(value);try FileHandle.standardOutput.write(contentsOf:data);print("")
    }
    private static let help="""
    本机媒体项目与 Agent 协作：
      agentshelf media import 文件路径 --json
      agentshelf media assets --json
      agentshelf media asset 素材ID --json
      agentshelf media create --asset 素材ID --title 名称 [--file 配方.json] --json
      agentshelf media create --asset 图片或视频素材ID --project 创作项目ID --project-revision N [--file 配方.json] --json
      agentshelf media projects [--kind image|video] --json
      agentshelf media show 项目ID --json
      agentshelf media context 项目ID
      agentshelf media update 项目ID --revision 修订号 --file 配方.json --json
      agentshelf media render 项目ID --output 新文件路径 [--format png|jpeg] --json
      agentshelf media cover 视频项目ID --revision N --output 新封面.png --json
      agentshelf media artifacts --json
      agentshelf media artifact 成品ID --json

    配方是 show 输出中的 recipe 对象。修改需要准确修订号；导出不覆盖已有文件。
    media create 默认只创建独立媒体编辑文档，不会自动成为创作项目的剪辑时间线。
    创作项目使用 agent create_video_project / attach_video_project 工具，或成对提供 --project 和 --project-revision。
    图片默认创建图片精修文档；提供含 clips 的完整视频配方时可创建图片或混合时间线。
    图片片段需 sourceKind:image 和明确 trimEnd 展示时长。已有时间线不会被替换，关联时全部原件须属于所选创作项目。
    """
}
