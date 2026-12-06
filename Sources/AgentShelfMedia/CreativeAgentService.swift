// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit
import Darwin
import AVFoundation
import AgentShelfCore

/// Shared GUI/CLI/MCP business operations. Usage accounting belongs to callers.
/// A journal reservation holds the file lock only for synchronous metadata IO;
/// media decoding and calls into other actors never run while it is held.
public actor CreativeAgentService {
    public let library:MediaLibrary
    public let projects:CreativeProjectStore
    public let publications:PublicationStore
    public let directory:URL
    private let beforeAttachment:(@Sendable () async throws -> Void)?
    public init(library:MediaLibrary=MediaLibrary(),projects:CreativeProjectStore=CreativeProjectStore(),
                publications:PublicationStore=PublicationStore(),directory:URL=AppPaths.applicationSupport.appendingPathComponent("Agent",isDirectory:true)) {
        self.library=library;self.projects=projects;self.publications=publications;self.directory=directory.standardizedFileURL;self.beforeAttachment=nil
    }
    init(library:MediaLibrary,projects:CreativeProjectStore,publications:PublicationStore,directory:URL,
         beforeAttachment:@escaping @Sendable () async throws -> Void) {
        self.library=library;self.projects=projects;self.publications=publications;self.directory=directory.standardizedFileURL;self.beforeAttachment=beforeAttachment
    }

    public static func tools()->[AgentToolDefinition] {
        let string:MediaJSON = .object(["type":.string("string")])
        let revision:MediaJSON = .object(["type":.string("integer"),"minimum":.number(1)])
        let nullableString:MediaJSON = .object(["type":.array([.string("string"),.string("null")])])
        let nullableStrings:MediaJSON = .object(["type":.array([.string("array"),.string("null")]),"items":string])
        func choice(_ values:[String])->MediaJSON {.object(["type":.string("string"),"enum":.array(values.map{.string($0)})])}
        func schema(_ properties:[String:MediaJSON],_ required:[String]=[])->MediaJSON {
            .object(["type":.string("object"),"properties":.object(properties),"required":.array(required.map{.string($0)}),"additionalProperties":.bool(false)])
        }
        func tool(_ name:String,_ description:String,_ fields:[String:MediaJSON],_ required:[String]=[])->AgentToolDefinition {
            .init(name:name,description:description,inputSchema:schema(fields,required))
        }
        let platform=choice(PublicationPlatform.allCases.map(\.rawValue)),format=choice(PublicationFormat.allCases.map(\.rawValue))
        let patch=schema(["title":nullableString,"body":nullableString,"topics":nullableStrings,"platform":platform,"format":format,
                          "ordered_image_ids":nullableStrings,"video_artifact_id":nullableString,"cover_artifact_id":nullableString])
        return [
            tool("list_projects","按可选名称片段列出创作项目；重名返回列表，写操作使用 ID。",["query":string]),
            tool("create_project","新建带初始内容草稿的创作项目。",["title":string,"idempotency_key":string],["title"]),
            tool("get_project","读取创作项目、准确修订号和已关联的视频配方；视频素材与时间线是不同对象。",["project_id":string],["project_id"]),
            tool("list_assets","列出全部或指定项目的原件及真实本机路径。",["project_id":string]),
            tool("import_asset","复制并登记原件，再按项目修订关联；首个视频自动建立时间线，已有剪辑不自动追加或修改。",["path":string,"project_id":string,"expected_revision":revision,"idempotency_key":string],["path","project_id","expected_revision"]),
            tool("create_video_project","为已有视频原件建立初始时间线；已有合法时间线原样返回，不覆盖剪辑。",["project_id":string,"expected_revision":revision,"title":string,"idempotency_key":string],["project_id","expected_revision"]),
            tool("attach_video_project","把准确修订的视频配方关联到创作项目；素材必须属于项目，不替换已关联的其他时间线。",["project_id":string,"expected_revision":revision,"video_project_id":string,"video_revision":revision,"idempotency_key":string],["project_id","expected_revision","video_project_id","video_revision"]),
            tool("list_drafts","列出项目的全部内容草稿。",["project_id":string],["project_id"]),
            tool("create_draft","创建并关联新的内容草稿，保留已有草稿。",["project_id":string,"expected_revision":revision,"platform":platform,"format":format,"title":string,"body":string,"idempotency_key":string],["project_id","expected_revision","platform","format"]),
            tool("get_draft","读取内容草稿及其准确修订号。",["draft_id":string],["draft_id"]),
            tool("update_draft","按草稿修订更新指定字段；null 清空可清空的文字、列表或素材引用。",["draft_id":string,"expected_revision":revision,"patch":patch],["draft_id","expected_revision","patch"]),
            tool("add_artifact","复制新的图片、视频、音频、封面或 UTF-8 SRT 字幕并关联项目；不覆盖原件。",["path":string,"project_id":string,"expected_revision":revision,"role":choice(AgentArtifactRole.allCases.map(\.rawValue)),"idempotency_key":string],["path","project_id","expected_revision","role"]),
            tool("list_artifacts","列出项目范围内的成品、字幕与真实本机路径。",["project_id":string],["project_id"]),
            tool("get_capabilities","读取当前工具、平台、限制与安全协作规则。",[:])
        ]
    }

    public func invoke(_ name:String,arguments:MediaJSON) async throws -> MediaJSON {
        let definitions=Self.tools()
        guard let definition=definitions.first(where:{$0.name==name}),case .object(let schema)=definition.inputSchema,
              case .object(let properties)=schema["properties"],case .array(let required)=schema["required"] else{throw AgentServiceError.unknownTool(name)}
        guard case .object(let fields)=arguments,Set(fields.keys).isSubset(of:Set(properties.keys)) else{throw AgentServiceError.invalidArguments("参数必须是对象，且不能含未知字段。")}
        for case .string(let key) in required where fields[key] == nil {throw AgentServiceError.invalidArguments("缺少参数：\(key)。")}
        _ = try MediaFiles.encode(arguments)
        let args=Arguments(fields:fields)
        let key=try args.optionalString("idempotency_key")
        var inputFileHash:String?
        if key != nil,["import_asset","add_artifact"].contains(name) {
            let source=try args.file()
            let limit:Int64=fields["role"] == .string("subtitle") ? Int64(SubtitleSRT.maximumBytes):MediaLimits.fileBytes
            let worker=Task.detached(priority:.utility){try Self.fileDigest(source,limit:limit)}
            inputFileHash=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
        }
        let reservation=try reserve(name:name,arguments:arguments,key:key,fileHash:inputFileHash)
        if let stored=reservation.stored {
            if let error=stored.error {
                if let result=stored.result {throw AgentServiceError.partialFailure(message:error,result:result)}
                throw AgentServiceError.previousFailure(error)
            }
            guard let result=stored.result else{throw AgentServiceError.operationInProgress}
            return result
        }
        do {
            try Task.checkCancellation()
            let result=try await dispatch(name,args,inputFileHash:inputFileHash)
            do {try finish(reservation,result:result,error:nil)}
            catch {throw AgentServiceError.partialFailure(message:"操作已完成，但幂等回执保存失败；请保留返回结果并核对项目，不要重复写入。",result:result)}
            return result
        } catch {
            if case AgentServiceError.partialFailure(_,let result)=error {try? finish(reservation,result:result,error:error.localizedDescription)}
            else {try? finish(reservation,result:nil,error:error.localizedDescription)}
            throw error
        }
    }

    private func dispatch(_ name:String,_ a:Arguments,inputFileHash:String?) async throws -> MediaJSON {
        switch name {
        case "list_projects":
            let query=try a.optionalString("query") ?? ""
            let values=try await projects.list().filter{query.isEmpty || $0.title.localizedStandardContains(query)}
            return .object(["projects":try MediaJSON(values)])
        case "create_project":
            let title=try a.string("title")
            guard !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,title.utf8.count<=1024,!title.contains("\0") else{throw AgentServiceError.invalidArguments("项目名称不能为空或超过 1024 字节。")}
            let draft=try await publications.create(title:title)
            do {
                let project=try await projects.createPrepared(CreativeProject(title:title,publicationDraftID:draft.id,publicationDraftIDs:[draft.id]))
                return .object(["project":try MediaJSON(project),"draft":try MediaJSON(draft)])
            } catch {
                let store=publications
                _ = await Task.detached {try? await store.remove(id:draft.id,expectedRevision:draft.revision)}.value
                throw error
            }
        case "get_project":
            let project=try await projects.load(id:a.string("project_id"))
            let video=try await project.videoProjectID.mapAsync{try await validatedVideoProject(id:$0,project:project)}
            return .object(["project":try MediaJSON(project),"video_project":try video.map{try MediaJSON($0)} ?? .null])
        case "list_assets":
            let project=try await a.optionalString("project_id").mapAsync{try await projects.load(id:$0)}
            let all=try await library.listAssets(),byID=Dictionary(uniqueKeysWithValues:all.map{($0.id,$0)})
            let values=try project.map{p in try p.assetIDs.map{id in guard let value=byID[id] else{throw MediaError.notFound};return value}} ?? all
            var results:[AssetResult]=[]
            for asset in values {results.append(AssetResult(asset:asset,path:try await library.assetURL(id:asset.id).path))}
            return .object(["assets":try MediaJSON(results)])
        case "import_asset":return try await importAsset(a,inputFileHash:inputFileHash)
        case "create_video_project":return try await ensureVideoProject(projectID:a.string("project_id"),expectedRevision:a.revision(),title:a.optionalString("title"))
        case "attach_video_project":return try await attachVideoProject(a)
        case "list_drafts":
            let project=try await projects.load(id:a.string("project_id"))
            var drafts:[PublicationDraft]=[];for id in project.allPublicationDraftIDs{drafts.append(try await publications.load(id:id))}
            return .object(["drafts":try MediaJSON(drafts)])
        case "create_draft":return try await createDraft(a)
        case "get_draft":return .object(["draft":try MediaJSON(await publications.load(id:a.string("draft_id")))])
        case "update_draft":return try await updateDraft(a)
        case "add_artifact":return try await addArtifact(a,inputFileHash:inputFileHash)
        case "list_artifacts":return try await artifactListing(project:projects.load(id:a.string("project_id")))
        case "get_capabilities":
            return .object(["version":.string(ProductInfo.version),"tools":try MediaJSON(Self.tools()),
                "platforms":try MediaJSON(PublicationPlatform.allCases.map(\.rawValue)),
                "limits":.object(["json_bytes":.number(Double(MediaLimits.jsonBytes)),"file_bytes":.number(Double(MediaLimits.fileBytes)),"image_pixels":.number(Double(MediaLimits.imagePixels)),"image_edge":.number(Double(MediaLimits.imageEdge)),"subtitle_bytes":.number(Double(SubtitleSRT.maximumBytes))]),
                "writes_require_revision":.bool(true),"originals_are_immutable":.bool(true),"publishes_to_social_platforms":.bool(false)])
        default:throw AgentServiceError.unknownTool(name)
        }
    }

    private func checkedProject(_ a:Arguments) async throws -> CreativeProject {
        let project=try await projects.load(id:a.string("project_id"))
        guard project.revision == (try a.revision()) else{throw MediaError.conflict};return project
    }
    private func importAsset(_ a:Arguments,inputFileHash:String?) async throws -> MediaJSON {
        var project=try await checkedProject(a)
        let asset=try await library.importAsset(from:a.file())
        var result:MediaJSON = .object(["asset":try MediaJSON(asset),"attached":.bool(false)])
        var preparedVideo:MediaProject?
        do {
            guard inputFileHash == nil || inputFileHash==asset.sha256 else{throw AgentServiceError.invalidArguments("文件在请求校验后发生变化，已保留完整导入副本但未关联项目。")}
            result = .object(["asset":try MediaJSON(AssetResult(asset:asset,path:try await library.assetURL(id:asset.id).path)),"attached":.bool(false)])
            if !project.assetIDs.contains(asset.id){project.assetIDs.append(asset.id)}
            if asset.kind == .video {
                let created=project.videoProjectID == nil
                let video:MediaProject
                if let id=project.videoProjectID {video=try await validatedVideoProject(id:id,project:project)}
                else {
                    video=try await makeDefaultVideoProject(project:project,title:nil)
                    project.videoProjectID=video.id
                }
                preparedVideo=video
                guard case .object(var fields)=result else{throw MediaError.disk}
                fields["video_project"]=try MediaJSON(video);fields["video_project_created"] = .bool(created);result = .object(fields)
            }
            try await beforeAttachment?()
            if let video=preparedVideo {guard try await library.project(id:video.id)==video else{throw MediaError.conflict}}
            let saved=try await projects.save(project,expectedRevision:project.revision)
            guard case .object(var fields)=result else{throw MediaError.disk};fields["attached"] = .bool(true);fields["project"] = try MediaJSON(saved)
            return .object(fields)
        } catch {throw AgentServiceError.partialFailure(message:"原件已完整导入，但未能关联到项目：\(error.localizedDescription)",result:result)}
    }

    /// Repair historical material-only projects using the same operation as the
    /// Agent tool. A linked timeline is validated and returned without a write.
    public func ensureVideoProject(projectID:String,expectedRevision:Int,title:String?=nil)async throws->MediaJSON {
        try Task.checkCancellation()
        var project=try await projects.load(id:projectID)
        guard expectedRevision>0,project.revision==expectedRevision else{throw MediaError.conflict}
        if let id=project.videoProjectID {
            let video=try await validatedVideoProject(id:id,project:project)
            try Task.checkCancellation()
            return try videoResult(project:project,video:video,created:false,attached:true)
        }
        let baseline=project
        let video=try await makeDefaultVideoProject(project:project,title:title)
        do {
            project.videoProjectID=video.id
            try await beforeAttachment?()
            guard try await library.project(id:video.id)==video else{throw MediaError.conflict}
            let saved=try await projects.save(project,expectedRevision:expectedRevision)
            return try videoResult(project:saved,video:video,created:true,attached:true)
        } catch {
            throw AgentServiceError.partialFailure(message:"初始视频配方已保存，但未能关联到创作项目，请按回执核对后再关联：\(error.localizedDescription)",
                result:try videoResult(project:baseline,video:video,created:true,attached:false))
        }
    }

    private func attachVideoProject(_ a:Arguments)async throws->MediaJSON {
        var project=try await checkedProject(a)
        let id=try a.string("video_project_id"),revision=try a.revision("video_revision")
        if let current=project.videoProjectID,current != id {
            throw AgentServiceError.invalidArguments("创作项目已经关联另一条视频时间线；为保留现有剪辑，本操作不会替换它。请先读取 get_project 核对。")
        }
        let video=try await validatedVideoProject(id:id,project:project,expectedRevision:revision)
        if project.videoProjectID==id {
            try Task.checkCancellation()
            return try videoResult(project:project,video:video,created:false,attached:true)
        }
        let baseline=project
        do {
            project.videoProjectID=id
            try await beforeAttachment?()
            // The target may be edited independently while waiting at the
            // attachment boundary. Never attach a revision we did not validate.
            guard try await library.project(id:id)==video else{throw MediaError.conflict}
            let saved=try await projects.save(project,expectedRevision:project.revision)
            return try videoResult(project:saved,video:video,created:false,attached:true)
        } catch {
            throw AgentServiceError.partialFailure(message:"视频配方仍已保留，但未能关联到创作项目：\(error.localizedDescription)",
                result:try videoResult(project:baseline,video:video,created:false,attached:false))
        }
    }

    private func videoResult(project:CreativeProject,video:MediaProject,created:Bool,attached:Bool)throws->MediaJSON {
        .object(["project":try MediaJSON(project),"video_project":try MediaJSON(video),"created":.bool(created),"attached":.bool(attached)])
    }
    private func makeDefaultVideoProject(project:CreativeProject,title:String?)async throws->MediaProject {
        let name=title ?? project.title
        guard !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,name.utf8.count<=1024,!name.contains("\0") else{throw AgentServiceError.invalidArguments("视频项目名称不能为空或超过 1024 字节。")}
        let all=try await library.listAssets(),byID=Dictionary(uniqueKeysWithValues:all.map{($0.id,$0)})
        var videos:[MediaAsset]=[]
        for id in project.assetIDs {
            guard let asset=byID[id] else{throw MediaError.notFound}
            if asset.kind == .video {
                _ = try await library.assetURL(id:id)
                guard let duration=asset.duration,duration.isFinite,duration>0 else{throw VideoRenderError.unreadableMedia}
                videos.append(asset)
            }
        }
        guard !videos.isEmpty else{throw AgentServiceError.invalidArguments("项目中还没有视频原件；仅有图片或音频时不能创建视频时间线。请先用 import_asset 导入视频。")}
        let recipe=VideoRecipe(clips:videos.map{VideoClip(assetID:$0.id,trimEnd:$0.duration)})
        try recipe.validate()
        let total=videos.reduce(0){$0+($1.duration ?? 0)}
        guard total.isFinite,total<=86_400 else{throw VideoRenderError.invalidRecipe("时间线超过可处理范围。")}
        try Task.checkCancellation()
        return try await library.createProject(title:name,kind:.video,assetIDs:recipe.assetIDs,recipe:recipe)
    }
    private func validatedVideoProject(id:String,project:CreativeProject,expectedRevision:Int?=nil)async throws->MediaProject {
        let video=try await library.project(id:id)
        if let expectedRevision,video.revision != expectedRevision{throw MediaError.conflict}
        guard video.kind == .video,video.revision>0,video.revision<Int.max,
              !video.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,video.title.utf8.count<=1024,
              video.createdAt.timeIntervalSince1970.isFinite,video.updatedAt.timeIntervalSince1970.isFinite else{throw AgentServiceError.invalidArguments("目标必须是有效的视频配方项目。")}
        let recipe=try video.decodeRecipe(VideoRecipe.self);try recipe.validate()
        guard try MediaJSON(recipe)==video.recipe,Set(video.assetIDs)==Set(recipe.assetIDs),video.assetIDs.count==Set(video.assetIDs).count,
              Set(recipe.assetIDs).isSubset(of:Set(project.assetIDs)) else{throw AgentServiceError.invalidArguments("视频配方含未知字段、不一致的原件引用，或使用了创作项目之外的素材。")}
        let all=try await library.listAssets(),byID=Dictionary(uniqueKeysWithValues:all.map{($0.id,$0)})
        func source(_ id:String)throws->MediaAsset {
            guard let asset=byID[id] else{throw VideoRenderError.missingAsset(id)};return asset
        }
        func duration(_ asset:MediaAsset,start:Double,end:Double?)throws->Double {
            guard let available=asset.duration,available.isFinite,available>0,start<available,(end ?? available)<=available+0.001 else{throw AgentServiceError.invalidArguments("视频配方的截取范围超过原件真实时长。")}
            return (end ?? available)-start
        }
        var timelineDuration=0.0
        for clip in recipe.clips {
            try Task.checkCancellation()
            let asset=try source(clip.assetID)
            guard asset.kind == .video else{throw AgentServiceError.invalidArguments("画面片段必须引用视频原件。")}
            _ = try await library.assetURL(id:asset.id)
            timelineDuration += try duration(asset,start:clip.trimStart,end:clip.trimEnd)/clip.speed
        }
        guard timelineDuration.isFinite,timelineDuration>0,timelineDuration<=86_400 else{throw VideoRenderError.invalidRecipe("时间线超过可处理范围。")}
        for clip in recipe.audioClips {
            try Task.checkCancellation()
            let asset=try source(clip.assetID)
            guard asset.kind == .audio || asset.kind == .video,clip.start<timelineDuration else{throw AgentServiceError.invalidArguments("独立音轨必须引用带声音的音视频原件，且起点位于时间线内。")}
            _ = try duration(asset,start:clip.trimStart,end:clip.trimEnd)
            let url=try await library.assetURL(id:asset.id)
            let media=AVURLAsset(url:url)
            let tracks=try await media.loadTracks(withMediaType:.audio)
            guard !tracks.isEmpty else{throw AgentServiceError.invalidArguments("独立音轨引用的原件没有可读取的声音轨道。")}
        }
        guard try await library.project(id:id)==video else{throw MediaError.conflict}
        return video
    }
    private func createDraft(_ a:Arguments) async throws -> MediaJSON {
        var project=try await checkedProject(a)
        guard let platform=PublicationPlatform(rawValue:try a.string("platform")),let format=PublicationFormat(rawValue:try a.string("format")) else{throw AgentServiceError.invalidArguments("平台或内容格式无效。")}
        let draft=try await publications.create(platform:platform,format:format,title:a.optionalString("title") ?? "",body:a.optionalString("body") ?? "")
        do {
            project.publicationDraftIDs=project.allPublicationDraftIDs+[draft.id];project.publicationDraftID=draft.id
            try await beforeAttachment?()
            let saved=try await projects.save(project,expectedRevision:project.revision)
            return .object(["project":try MediaJSON(saved),"draft":try MediaJSON(draft),"attached":.bool(true)])
        } catch {throw AgentServiceError.partialFailure(message:"草稿已保存，但未能关联到项目：\(error.localizedDescription)",result:.object(["draft":try MediaJSON(draft),"attached":.bool(false)]))}
    }
    private func updateDraft(_ a:Arguments) async throws -> MediaJSON {
        var draft=try await publications.load(id:a.string("draft_id"))
        let expected=try a.revision();guard draft.revision==expected else{throw MediaError.conflict}
        guard case .object(let patch)=a.fields["patch"],!patch.isEmpty,
              Set(patch.keys).isSubset(of:Set(["title","body","topics","platform","format","ordered_image_ids","video_artifact_id","cover_artifact_id"])) else{throw AgentServiceError.invalidArguments("patch 不能为空或包含未知字段。")}
        let p=Arguments(fields:patch)
        if patch["title"] != nil {draft.title=try p.clearedString("title") ?? ""}
        if patch["body"] != nil {draft.body=try p.clearedString("body") ?? ""}
        if patch["topics"] != nil {draft.topics=try p.strings("topics")}
        if patch["ordered_image_ids"] != nil {draft.orderedImageIDs=try p.strings("ordered_image_ids")}
        if patch["video_artifact_id"] != nil {draft.videoArtifactID=try p.clearedString("video_artifact_id")}
        if patch["cover_artifact_id"] != nil {draft.coverArtifactID=try p.clearedString("cover_artifact_id")}
        if patch["platform"] != nil {guard let value=PublicationPlatform(rawValue:try p.string("platform")) else{throw AgentServiceError.invalidArguments("平台无效。")};draft.platform=value}
        if patch["format"] != nil {guard let value=PublicationFormat(rawValue:try p.string("format")) else{throw AgentServiceError.invalidArguments("内容格式无效。")};draft.format=value}
        try await validateReferences(draft)
        let saved=try await publications.save(draft,expectedRevision:expected)
        return .object(["draft":try MediaJSON(saved)])
    }
    private func validateReferences(_ draft:PublicationDraft) async throws {
        let owners=try await projects.list().filter{$0.allPublicationDraftIDs.contains(draft.id)}
        let all=try await library.listArtifacts(),byID=Dictionary(uniqueKeysWithValues:all.map{($0.id,$0)})
        for id in draft.referencedArtifactIDs {
            guard let artifact=byID[id] else{throw PublicationError.missingArtifact(id)}
            let needsImage=draft.orderedImageIDs.contains(id) || draft.coverArtifactID==id
            guard (!needsImage || artifact.kind == .image),(draft.videoArtifactID != id || artifact.kind == .video),
                  owners.isEmpty || owners.contains(where:{isScoped(artifact,to:$0)}) else{throw AgentServiceError.invalidArguments("素材类型不匹配，或不属于此创作项目。")}
            _ = try await library.artifactURL(id:id)
        }
    }

    private func addArtifact(_ a:Arguments,inputFileHash:String?) async throws -> MediaJSON {
        var project=try await checkedProject(a)
        guard let role=AgentArtifactRole(rawValue:try a.string("role")) else{throw AgentServiceError.invalidArguments("成品角色无效。")}
        if role == .subtitle {
            let attachment=try storeAttachment(from:a.file(),projectID:project.id,projectRevision:project.revision+1)
            let value=AttachmentResult(attachment:attachment,path:try attachmentURL(id:attachment.id).path)
            do {
                guard inputFileHash == nil || inputFileHash==attachment.sha256 else{throw AgentServiceError.invalidArguments("字幕在请求校验后发生变化，未关联项目。")}
                project.attachmentIDs.append(attachment.id)
                try await beforeAttachment?()
                let saved=try await projects.save(project,expectedRevision:project.revision)
                return .object(["project":try MediaJSON(saved),"attachment":try MediaJSON(value),"attached":.bool(true)])
            } catch {throw AgentServiceError.partialFailure(message:"字幕已完整保存，但未能关联到项目：\(error.localizedDescription)",result:.object(["attachment":try MediaJSON(value),"attached":.bool(false)]))}
        }
        let asset=try await library.importAsset(from:a.file())
        var result:MediaJSON = .object(["asset":try MediaJSON(asset),"attached":.bool(false)])
        do {
            guard inputFileHash == nil || inputFileHash==asset.sha256 else{throw AgentServiceError.invalidArguments("文件在请求校验后发生变化，未关联项目。")}
            let expectedKind:MediaKind = role == .video ? .video : (role == .audio ? .audio:.image)
            guard asset.kind==expectedKind else{throw AgentServiceError.invalidArguments("文件实际类型与成品角色不一致。")}
            let artifact=try await library.artifact(fromAssetID:asset.id)
            let value=ArtifactResult(artifact:artifact,role:role,path:try await library.artifactURL(id:artifact.id).path)
            result = .object(["artifact":try MediaJSON(value),"asset":try MediaJSON(asset),"attached":.bool(false)])
            if !project.assetIDs.contains(asset.id){project.assetIDs.append(asset.id)}
            if !project.artifactIDs.contains(artifact.id){project.artifactIDs.append(artifact.id)}
            try await beforeAttachment?()
            let saved=try await projects.save(project,expectedRevision:project.revision)
            result = .object(["project":try MediaJSON(saved),"artifact":try MediaJSON(value),"attached":.bool(true)])
            try MediaFiles.withLock(directory:directory) {
                try MediaFiles.atomicWrite(MediaFiles.encode(ArtifactRoleRecord(projectID:saved.id,artifactID:artifact.id,role:role,projectRevision:saved.revision)),to:roleURL(projectID:saved.id,artifactID:artifact.id))
            }
            return result
        } catch {throw AgentServiceError.partialFailure(message:"文件已完整登记；后续关联或角色记录未全部完成，请核对返回回执：\(error.localizedDescription)",result:result)}
    }

    private struct AssetResult:Codable {let asset:MediaAsset;let path:String}
    private struct ArtifactResult:Codable {let artifact:MediaArtifact;let role:AgentArtifactRole;let path:String}
    private struct AttachmentResult:Codable {let attachment:AgentAttachment;let path:String}
    private struct ArtifactRoleRecord:Codable {let projectID:String;let artifactID:String;let role:AgentArtifactRole;let projectRevision:Int}
    public func artifactRole(projectID: String, artifactID: String) throws -> AgentArtifactRole? {
        try MediaFiles.validateID(projectID); try MediaFiles.validateID(artifactID)
        do {
            let record = try JSONDecoder().decode(ArtifactRoleRecord.self, from: MediaFiles.read(roleURL(projectID: projectID, artifactID: artifactID)))
            guard record.projectID == projectID, record.artifactID == artifactID, record.projectRevision > 0 else { throw MediaError.disk }
            return record.role
        } catch MediaError.notFound { return nil }
    }
    /// Record honest imported-file roles before publishing a prepared workspace.
    public func storeArtifactRole(projectID: String, artifactID: String, role: AgentArtifactRole, projectRevision: Int) async throws {
        try MediaFiles.validateID(projectID); try MediaFiles.validateID(artifactID)
        let expectedKind: MediaKind = role == .video ? .video : role == .audio ? .audio : .image
        guard role != .subtitle, projectRevision > 0,
              let artifact = try await library.listArtifacts().first(where: { $0.id == artifactID }), artifact.kind == expectedKind else { throw MediaError.invalid("成品角色与文件不一致。") }
        try MediaFiles.withLock(directory: directory) {
            try MediaFiles.atomicWrite(MediaFiles.encode(ArtifactRoleRecord(projectID: projectID, artifactID: artifactID, role: role, projectRevision: projectRevision)), to: roleURL(projectID: projectID, artifactID: artifactID))
        }
    }
    private func isScoped(_ artifact:MediaArtifact,to project:CreativeProject)->Bool {
        project.artifactIDs.contains(artifact.id) || project.assetIDs.contains(artifact.projectID) || project.imageProjectIDs.values.contains(artifact.projectID) || project.videoProjectID==artifact.projectID
    }
    private func roleURL(projectID:String,artifactID:String)->URL {directory.appendingPathComponent("ArtifactRoles/"+projectID+"/"+artifactID+".json")}
    private func artifactListing(project:CreativeProject) async throws -> MediaJSON {
        let all=try await library.listArtifacts().filter{isScoped($0,to:project)}
        guard Set(project.artifactIDs).isSubset(of:Set(all.map(\.id))) else{throw MediaError.notFound}
        var values:[ArtifactResult]=[],attachments:[AttachmentResult]=[]
        for artifact in all {
            var role=AgentArtifactRole(rawValue:artifact.kind.rawValue)!
            do {
                let record=try JSONDecoder().decode(ArtifactRoleRecord.self,from:MediaFiles.read(roleURL(projectID:project.id,artifactID:artifact.id)))
                guard record.projectID==project.id,record.artifactID==artifact.id else{throw MediaError.disk};role=record.role
            } catch MediaError.notFound {} // Earlier versions have no explicit role record.
            values.append(ArtifactResult(artifact:artifact,role:role,path:try await library.artifactURL(id:artifact.id).path))
        }
        for id in project.attachmentIDs {
            let value=try attachment(id:id);guard value.projectID==project.id else{throw MediaError.disk}
            attachments.append(AttachmentResult(attachment:value,path:try attachmentURL(id:id).path))
        }
        return .object(["artifacts":try MediaJSON(values),"attachments":try MediaJSON(attachments)])
    }

    public func storeAttachment(from source:URL,projectID:String,projectRevision:Int,displayName:String? = nil)throws->AgentAttachment {
        try MediaFiles.validateID(projectID)
        let ext=source.pathExtension.lowercased()
        guard source.isFileURL,ext == "srt",projectRevision>0 else{throw AgentServiceError.invalidArguments("字幕必须是本机 UTF-8 的 SRT 文件。")}
        try Task.checkCancellation()
        let data=try MediaFiles.read(source,limit:SubtitleSRT.maximumBytes)
        guard !data.isEmpty,let text=String(data:data,encoding:.utf8),!text.contains("\0"),!(try SubtitleSRT.parse(text)).isEmpty else{throw AgentServiceError.invalidArguments("字幕必须是含有效时间和正文的非空 UTF-8 SRT。")}
        let id=UUID().uuidString,path="Attachments/files/"+id+"."+ext
        let record=AgentAttachment(id:id,projectID:projectID,projectRevision:projectRevision,displayName:String((displayName ?? source.lastPathComponent).replacingOccurrences(of:"\0",with:"").prefix(200)),relativePath:path,sha256:Self.digest(data),byteCount:Int64(data.count))
        try MediaFiles.withLock(directory:directory) {
            try Task.checkCancellation()
            try MediaFiles.atomicWrite(data,to:directory.appendingPathComponent(path))
            do {try MediaFiles.atomicWrite(MediaFiles.encode(record),to:attachmentRecordURL(id))}
            catch {try? FileManager.default.removeItem(at:directory.appendingPathComponent(path));throw error}
        }
        return record
    }
    public func attachment(id:String)throws->AgentAttachment {
        try MediaFiles.validateID(id)
        let value=try JSONDecoder().decode(AgentAttachment.self,from:MediaFiles.read(attachmentRecordURL(id)))
        try MediaFiles.validateID(value.projectID)
        let ext=URL(fileURLWithPath:value.relativePath).pathExtension
        guard value.id==id,value.role == .subtitle,value.projectRevision>0,value.byteCount>0,value.byteCount<=SubtitleSRT.maximumBytes,
              ext == "srt",value.relativePath=="Attachments/files/"+id+".srt",
              value.sha256.count==64,value.sha256.allSatisfy({$0.isASCII && $0.isHexDigit && !$0.isUppercase}) else{throw MediaError.disk}
        return value
    }
    public func attachmentURL(id:String)throws->URL {
        let value=try attachment(id:id),url=directory.appendingPathComponent(value.relativePath)
        let data=try MediaFiles.read(url,limit:SubtitleSRT.maximumBytes)
        guard data.count==value.byteCount,Self.digest(data)==value.sha256 else{throw MediaError.disk};return url
    }
    private func attachmentRecordURL(_ id:String)->URL {directory.appendingPathComponent("Attachments/records/"+id+".json")}

    private struct Journal:Codable {
        let inputHash:String
        var state:String
        var result:MediaJSON?
        var error:String?
    }
    private struct Reservation {let url:URL?;let inputHash:String;let stored:Journal?}
    private static func digest(_ data:Data)->String {SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()}
    private func reserve(name:String,arguments:MediaJSON,key:String?,fileHash:String?)throws->Reservation {
        guard let key else{return Reservation(url:nil,inputHash:"",stored:nil)}
        guard !key.isEmpty,key.utf8.count<=200,!key.contains("\0") else{throw AgentServiceError.invalidArguments("幂等键需要为 1–200 字节的非空字符串。")}
        let hash=Self.digest(try MediaFiles.encode(MediaJSON.object(["tool":.string(name),"arguments":arguments,"file_sha256":fileHash.map{.string($0)} ?? .null])))
        let url=directory.appendingPathComponent("Operations/"+Self.digest(Data(key.utf8))+".json")
        return try MediaFiles.withLock(directory:directory) {
            do {
                let record=try JSONDecoder().decode(Journal.self,from:MediaFiles.read(url))
                guard record.inputHash==hash else{throw AgentServiceError.idempotencyConflict}
                guard record.state=="completed" || record.state=="failed" else{throw AgentServiceError.operationInProgress}
                return Reservation(url:url,inputHash:hash,stored:record)
            } catch MediaError.notFound {
                try MediaFiles.atomicWrite(MediaFiles.encode(Journal(inputHash:hash,state:"pending")),to:url)
                return Reservation(url:url,inputHash:hash,stored:nil)
            }
        }
    }
    private func finish(_ reservation:Reservation,result:MediaJSON?,error:String?)throws {
        guard let url=reservation.url else{return}
        try MediaFiles.withLock(directory:directory) {
            let previous=try JSONDecoder().decode(Journal.self,from:MediaFiles.read(url))
            guard previous.inputHash==reservation.inputHash,previous.state=="pending" else{throw AgentServiceError.operationInProgress}
            try MediaFiles.atomicWrite(MediaFiles.encode(Journal(inputHash:reservation.inputHash,state:error == nil ? "completed":"failed",result:result,error:error)),to:url)
        }
    }

    private static func fileDigest(_ url:URL,limit:Int64)throws->String {
        let fd=open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
        guard fd>=0 else{throw AgentServiceError.invalidArguments("无法打开本机普通文件。")}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer{try? handle.close()}
        var before=stat()
        guard fstat(fd,&before)==0,before.st_mode & mode_t(S_IFMT)==mode_t(S_IFREG),before.st_size>0,before.st_size<=limit else{throw AgentServiceError.invalidArguments("文件类型或大小无效。")}
        var hash=SHA256(),total:Int64=0
        while true {
            try Task.checkCancellation()
            let chunk=try handle.read(upToCount:1024*1024) ?? Data();if chunk.isEmpty{break}
            total += Int64(chunk.count);guard total<=before.st_size else{throw AgentServiceError.invalidArguments("文件在校验期间发生变化。")}
            hash.update(data:chunk)
        }
        var after=stat()
        guard fstat(fd,&after)==0,total==before.st_size,before.st_size==after.st_size,
              before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec,before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec else{throw AgentServiceError.invalidArguments("文件在校验期间发生变化。")}
        return hash.finalize().map{String(format:"%02x",$0)}.joined()
    }

    private struct Arguments {
        let fields:[String:MediaJSON]
        func string(_ key:String)throws->String {
            guard case .string(let value)=fields[key],!value.contains("\0") else{throw AgentServiceError.invalidArguments("\(key) 必须是字符串。")};return value
        }
        func optionalString(_ key:String)throws->String? {fields[key] == nil ? nil:try string(key)}
        func clearedString(_ key:String)throws->String? {fields[key] == .null ? nil:try string(key)}
        func strings(_ key:String)throws->[String] {
            if fields[key] == .null{return []}
            guard case .array(let values)=fields[key] else{throw AgentServiceError.invalidArguments("\(key) 必须是字符串数组。")}
            return try values.map{guard case .string(let value)=$0,!value.contains("\0") else{throw AgentServiceError.invalidArguments("\(key) 必须是字符串数组。")};return value}
        }
        func revision(_ key:String="expected_revision")throws->Int {
            guard case .number(let value)=fields[key],value.isFinite,value.rounded()==value,value>=1,value<Double(Int.max) else{throw AgentServiceError.invalidArguments("\(key) 必须是当前的正整数修订号。")};return Int(value)
        }
        func file()throws->URL {
            let path=try string("path")
            guard path.hasPrefix("/"),path.utf8.count<=4096 else{throw AgentServiceError.invalidArguments("path 必须是本机绝对路径。")}
            return URL(fileURLWithPath:path).standardizedFileURL
        }
    }
}

private extension Optional {
    func mapAsync<T>(_ transform:(Wrapped)async throws->T)async rethrows->T? {
        guard let value=self else{return nil};return try await transform(value)
    }
}
