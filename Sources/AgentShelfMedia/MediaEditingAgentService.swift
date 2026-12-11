// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Darwin
import AgentShelfCore

public enum MediaEditingAgentError:Error,LocalizedError,Sendable {
    case notReady(String)
    public var code:String{"not_ready"}
    public var errorDescription:String?{switch self{case .notReady(let message):return message}}
}

/// Complete, typed recipes shared by GUI, CLI and MCP. Reads never create or
/// silently link editing documents; updates preserve the immutable originals.
public actor MediaEditingAgentService {
    public let library:MediaLibrary
    public let projects:CreativeProjectStore
    public let publications:PublicationStore
    public let directory:URL
    private let beforeWrite:(@Sendable ()async throws->Void)?
    private let afterWrite:(@Sendable ()async throws->Void)?
    private var journal:AgentMutationJournal{AgentMutationJournal(directory:directory.appendingPathComponent("MetadataOperations"))}
    public init(library:MediaLibrary=MediaLibrary(),projects:CreativeProjectStore=CreativeProjectStore(),
                publications:PublicationStore=PublicationStore(),directory:URL=AppPaths.applicationSupport.appendingPathComponent("Agent")) {
        self.library=library;self.projects=projects;self.publications=publications;self.directory=directory.standardizedFileURL
        self.beforeWrite=nil;self.afterWrite=nil
    }
    /// Source checks shared by standalone CLI recipes and creative Agent tools.
    /// Reading a candidate never saves a document or changes its owner/revision.
    public static func validateVideoRecipeSources(_ recipe:VideoRecipe,library:MediaLibrary,allowedAssetIDs:[String]?=nil)async throws {
        try await MediaAgentValidation.validateVideoSources(recipe,library:library,allowedAssetIDs:allowedAssetIDs)
    }
    init(library:MediaLibrary,projects:CreativeProjectStore,publications:PublicationStore,directory:URL,
         beforeWrite:(@Sendable ()async throws->Void)?=nil,afterWrite:(@Sendable ()async throws->Void)?=nil) {
        self.library=library;self.projects=projects;self.publications=publications;self.directory=directory.standardizedFileURL
        self.beforeWrite=beforeWrite;self.afterWrite=afterWrite
    }
    public static func tools()->[AgentToolDefinition] {
        let text:MediaJSON = .object(["type":.string("string")])
        let revision:MediaJSON = .object(["type":.string("integer"),"minimum":.number(1)])
        let recipe:MediaJSON = .object(["type":.string("object"),"description":.string("先用 get_image_project 读取完整 image_project.recipe，保留其他字段后提交整个配方；未知字段或缺失字段会被拒绝。")])
        func tool(_ name:String,_ description:String,_ fields:[String:MediaJSON],_ required:[String])->AgentToolDefinition {
            .init(name:name,description:description,inputSchema:.object(["type":.string("object"),"properties":.object(fields),"required":.array(required.map{.string($0)}),"additionalProperties":.bool(false)]))
        }
        return [
            tool("create_image_project","为项目中的指定图片原件创建默认配方；已有合法映射原样返回，不覆盖精修。",["project_id":text,"expected_revision":revision,"asset_id":text,"title":text,"idempotency_key":text],["project_id","expected_revision","asset_id"]),
            tool("get_image_project","只读获取指定图片的完整配方；尚未创建时返回 not_ready，请先调用 create_image_project。",["project_id":text,"asset_id":text],["project_id","asset_id"]),
            tool("update_image_project","先读取完整图片配方，保留原字段后按创作项目和图片配方修订更新；不改原件。",["project_id":text,"expected_revision":revision,"asset_id":text,"image_revision":revision,"recipe":recipe,"title":text,"idempotency_key":text],["project_id","expected_revision","asset_id","image_revision","recipe"]),
            tool("get_video_project","只读获取已关联的完整视频配方；尚未关联时返回 not_ready，请先调用 create_video_project 或 attach_video_project。",["project_id":text],["project_id"]),
            tool("update_video_project","先读取完整视频配方，保留片段、音轨和文字字段后按修订提交；图片片段显式 sourceKind:image，支持镜头运动和文字进出场动画，只允许项目内素材。",["project_id":text,"expected_revision":revision,"video_revision":revision,"recipe":videoRecipeSchema(),"title":text,"idempotency_key":text],["project_id","expected_revision","video_revision","recipe"]),
            tool("import_video_subtitles","读取本机 UTF-8 SRT 并只追加定时文字；已有手工标题和字幕保持原样。",["project_id":text,"expected_revision":revision,"video_revision":revision,"path":text,"idempotency_key":text],["project_id","expected_revision","video_revision","path"]),
            tool("export_video_subtitles","导出当前修订的全部定时文字（含标题）为 SRT 内容和私有输出文件，不修改时间线；SRT 不保存样式。",["project_id":text,"video_revision":revision],["project_id","video_revision"])
        ]
    }
    private static func videoRecipeSchema()->MediaJSON {
        let string:MediaJSON = .object(["type":.string("string")]),boolean:MediaJSON = .object(["type":.string("boolean")])
        func number(_ minimum:Double=0,_ maximum:Double?=nil,integer:Bool=false)->MediaJSON {
            var fields:[String:MediaJSON]=["type":.string(integer ? "integer":"number"),"minimum":.number(minimum)]
            if let maximum{fields["maximum"] = .number(maximum)};return .object(fields)
        }
        func choice(_ values:[String],integer:Bool=false)->MediaJSON {
            .object(["type":.string(integer ? "integer":"string"),"enum":.array(values.map{integer ? .number(Double($0)!):.string($0)})])
        }
        func object(_ fields:[String:MediaJSON],_ required:[String])->MediaJSON {
            .object(["type":.string("object"),"properties":.object(fields),"required":.array(required.map{.string($0)}),"additionalProperties":.bool(false)])
        }
        func array(_ item:MediaJSON,_ maximum:Int,_ minimum:Int=0)->MediaJSON {
            .object(["type":.string("array"),"items":item,"maxItems":.number(Double(maximum)),"minItems":.number(Double(minimum))])
        }
        let rect=object(["x":number(0,1),"y":number(0,1),"width":number(0,1),"height":number(0,1)],["x","y","width","height"])
        let animation=object(["enter":choice(["none","pop"]),"exit":choice(["none","pop"]),
            "enterDuration":number(),"exitDuration":number()],["enter","exit","enterDuration","exitDuration"])
        let clip=object(["id":string,"assetID":string,"trimStart":number(),"trimEnd":number(),"speed":number(0.25,4),
            "rotation":choice(["0","90","180","270"],integer:true),"crop":rect,"contentMode":choice(["fit","fill"]),
            "originalVolume":number(0,1),"fadeIn":number(),"fadeOut":number(),"sourceKind":choice(["image","video"]),
            "motion":choice(["zoomIn","zoomOut","panLeft","panRight","pop"])],
            ["id","assetID","trimStart","speed","rotation","crop","contentMode","originalVolume","fadeIn","fadeOut"])
        let audio=object(["id":string,"assetID":string,"role":choice(["narration","ambience","music"]),"start":number(),
            "trimStart":number(),"trimEnd":number(),"volume":number(0,1),"fadeIn":number(),"fadeOut":number()],
            ["id","assetID","role","start","trimStart","volume","fadeIn","fadeOut"])
        let caption=object(["id":string,"text":string,"start":number(),"end":number(),"x":number(0,1),"y":number(0,1),
            "width":number(0,1),"fontSize":number(8,512),"colorHex":string,"backgroundHex":string,
            "alignment":choice(["left","center","right"]),"fontName":string,"animation":animation],
            ["id","text","start","end","x","y","width","fontSize","colorHex","alignment"])
        var fields:[String:MediaJSON]=["formatVersion":number(1,1,integer:true),"clips":array(clip,512,1),
            "audioClips":array(audio,128),"texts":array(caption,2048),"width":number(16,4096,integer:true),
            "height":number(16,4096,integer:true),"frameRate":number(1,60,integer:true),"coverTime":number(),
            "duckMusic":boolean,"duckedMusicVolume":number(0,1),"duckOriginalAudio":boolean]
        // This is the full stored value; optional legacy fields stay optional.
        let required=Array(fields.keys).sorted()
        fields["clips"] = .object(["type":.string("array"),"items":clip,"minItems":.number(1),"maxItems":.number(512),
            "description":.string("按顺序拼接。sourceKind 缺省为 video；图片必须显式 image 并指定 trimEnd，展示秒数=(trimEnd-trimStart)/speed。")])
        return object(fields,required)
    }
    public func invoke(_ name:String,arguments:MediaJSON)async throws->MediaJSON {
        guard let tool=Self.tools().first(where:{$0.name==name}) else{throw AgentServiceError.unknownTool(name)}
        guard case .object(let schema)=tool.inputSchema,case .object(let allowed)=schema["properties"],case .array(let required)=schema["required"],
              case .object(let fields)=arguments,Set(fields.keys).isSubset(of:Set(allowed.keys)) else{throw AgentServiceError.invalidArguments("参数必须是对象且不能包含未知字段。")}
        for case .string(let key) in required where fields[key]==nil{throw AgentServiceError.invalidArguments("缺少参数：\(key)。")}
        _ = try MediaFiles.encode(arguments)
        let args=Arguments(fields:fields)
        var subtitles:[TranscriptCue]?
        var digest:String?
        if name=="import_video_subtitles" {
            let data=try Self.readSRT(args.file())
            guard let text=String(data:data,encoding:.utf8) else{throw SubtitleError.invalidSRT(1)}
            let cues=try SubtitleSRT.parse(text)
            guard !cues.isEmpty else{throw AgentServiceError.invalidArguments("SRT 中没有可追加的字幕。")}
            subtitles=cues;digest=AgentMutationJournal.hash(data)
        }
        let claim=try journal.reserve(tool:name,arguments:arguments,key:args.optionalString("idempotency_key"),fileDigest:digest)
        if let result=try journal.replay(claim){return result}
        do {
            try Task.checkCancellation()
            let result:MediaJSON
            switch name {
            case "create_image_project":result=try await createImage(args)
            case "get_image_project":
                let root=try await projects.load(id:args.string("project_id")),assetID=try args.string("asset_id")
                let image=try await imageDocument(root,assetID:assetID)
                try await assertReadStillCurrent(root,document:image)
                result=try imageResult(root,image:image,assetID:assetID,changed:false)
            case "update_image_project":result=try await updateImage(args)
            case "get_video_project":
                let root=try await projects.load(id:args.string("project_id")),video=try await videoDocument(root)
                try await assertReadStillCurrent(root,document:video)
                result=try videoResult(root,video:video,changed:false)
            case "update_video_project":result=try await updateVideo(args,cues:nil)
            case "import_video_subtitles":result=try await updateVideo(args,cues:subtitles)
            case "export_video_subtitles":result=try await exportSubtitles(args)
            default:throw AgentServiceError.unknownTool(name)
            }
            do {try journal.complete(claim,result:result)}
            catch {throw AgentServiceError.partialFailure(message:"操作已完成，但幂等回执保存失败；请核对返回结果，不要重复写入。",result:result)}
            return result
        } catch {try? journal.fail(claim,error:error);throw error}
    }

    private func root(_ a:Arguments)async throws->CreativeProject {
        let value=try await projects.load(id:a.string("project_id"))
        guard value.revision == (try a.revision("expected_revision")) else{throw MediaError.conflict};return value
    }
    private func imageDocument(_ root:CreativeProject,assetID:String,revision:Int?=nil)async throws->MediaProject {
        guard root.assetIDs.contains(assetID) else{throw AgentServiceError.invalidArguments("图片原件不属于此创作项目。")}
        guard let id=root.imageProjectIDs[assetID] else{throw MediaEditingAgentError.notReady("这张图片尚未建立精修配方，请先调用 create_image_project。")}
        let image=try await library.project(id:id)
        if let revision,image.revision != revision{throw MediaError.conflict}
        _ = try await MediaAgentValidation.validateImage(image,assetID:assetID,project:root,library:library)
        return image
    }
    private func videoDocument(_ root:CreativeProject,revision:Int?=nil)async throws->MediaProject {
        guard let id=root.videoProjectID else{throw MediaEditingAgentError.notReady("项目尚未关联视频时间线，请调用 create_video_project，或用 attach_video_project 关联已有配方。")}
        let video=try await library.project(id:id)
        if let revision,video.revision != revision{throw MediaError.conflict}
        _ = try await MediaAgentValidation.validateVideo(video,project:root,library:library)
        return video
    }
    private func assertReadStillCurrent(_ root:CreativeProject,document:MediaProject)async throws {
        guard try await projects.load(id:root.id)==root,try await library.project(id:document.id)==document else{throw MediaError.conflict}
    }
    private func createImage(_ a:Arguments)async throws->MediaJSON {
        var value=try await root(a);let baseline=value,assetID=try a.string("asset_id")
        if value.imageProjectIDs[assetID] != nil {
            let image=try await imageDocument(value,assetID:assetID)
            try await assertReadStillCurrent(value,document:image)
            var result=try object(imageResult(value,image:image,assetID:assetID,changed:false));result["created"] = .bool(false)
            return .object(result)
        }
        guard value.assetIDs.contains(assetID),let asset=try await library.listAssets().first(where:{$0.id==assetID}),asset.kind == .image else{throw AgentServiceError.invalidArguments("请选择当前项目内的图片原件。")}
        _ = try await library.assetURL(id:assetID)
        let name=try a.optionalString("title") ?? asset.displayName
        try Self.title(name)
        let image=try await library.createProject(title:name,kind:.image,assetIDs:[assetID],recipe:ImageRecipe())
        do {
            value.imageProjectIDs[assetID]=image.id
            try await beforeWrite?();try Task.checkCancellation()
            guard try await library.project(id:image.id)==image else{throw MediaError.conflict}
            let saved=try await projects.save(value,expectedRevision:baseline.revision)
            var result=try object(imageResult(saved,image:image,assetID:assetID,changed:true));result["created"] = .bool(true)
            return .object(result)
        } catch {
            var result=try object(imageResult(baseline,image:image,assetID:assetID,changed:false));result["created"] = .bool(true);result["attached"] = .bool(false)
            throw AgentServiceError.partialFailure(message:"图片精修配方已保存，但尚未关联到创作项目，请按回执核对：\(error.localizedDescription)",result:.object(result))
        }
    }
    private func updateImage(_ a:Arguments)async throws->MediaJSON {
        let value=try await root(a),assetID=try a.string("asset_id")
        let current=try await imageDocument(value,assetID:assetID,revision:a.revision("image_revision"))
        guard let raw=a.fields["recipe"],case .object=raw else{throw AgentServiceError.invalidArguments("请提交完整图片 recipe 对象。")}
        let recipe=try raw.decode(ImageRecipe.self);try recipe.validate()
        guard try MediaJSON(recipe)==raw else{throw AgentServiceError.invalidArguments("图片配方含未知字段或缺失字段，请先读取完整配方。")}
        var candidate=current;try candidate.setRecipe(recipe)
        if let name=try a.optionalString("title"){try Self.title(name);candidate.title=name}
        _ = try await MediaAgentValidation.validateImage(candidate,assetID:assetID,project:value,library:library)
        if candidate==current {
            try await assertReadStillCurrent(value,document:current)
            return try imageResult(value,image:current,assetID:assetID,changed:false)
        }
        try await beforeWrite?();try Task.checkCancellation()
        try await assertReadStillCurrent(value,document:current)
        let saved=try await library.saveProject(candidate,expectedRevision:current.revision)
        let receipt=try imageResult(value,image:saved,assetID:assetID,changed:true)
        return try await finishChildWrite(root:value,saved:saved,assetID:assetID,receipt:receipt)
    }
    private func updateVideo(_ a:Arguments,cues:[TranscriptCue]?)async throws->MediaJSON {
        let value=try await root(a),current=try await videoDocument(value,revision:a.revision("video_revision"))
        var candidate=current
        if let cues {
            var recipe=try current.decodeRecipe(VideoRecipe.self)
            guard recipe.texts.count+cues.count<=2048 else{throw AgentServiceError.invalidArguments("定时文字超过 2048 条，已有标题和字幕未改变。")}
            recipe.texts.append(contentsOf:cues.map{VideoTextOverlay(text:$0.text,start:$0.start,end:$0.end)})
            try candidate.setRecipe(recipe)
        } else {
            guard let raw=a.fields["recipe"],case .object=raw else{throw AgentServiceError.invalidArguments("请提交完整视频 recipe 对象。")}
            let recipe=try raw.decode(VideoRecipe.self);try recipe.validate()
            guard try MediaJSON(recipe)==raw else{throw AgentServiceError.invalidArguments("视频配方含未知字段或缺失字段，请先读取完整配方。")}
            try candidate.setRecipe(recipe);candidate.assetIDs=recipe.assetIDs
        }
        if let name=try a.optionalString("title"){try Self.title(name);candidate.title=name}
        _ = try await MediaAgentValidation.validateVideo(candidate,project:value,library:library)
        if candidate==current {
            try await assertReadStillCurrent(value,document:current)
            return try videoResult(value,video:current,changed:false)
        }
        try await beforeWrite?();try Task.checkCancellation()
        try await assertReadStillCurrent(value,document:current)
        let saved=try await library.saveProject(candidate,expectedRevision:current.revision)
        var receipt=try object(videoResult(value,video:saved,changed:true))
        if let cues{receipt["appended_cues"] = .number(Double(cues.count))}
        return try await finishChildWrite(root:value,saved:saved,assetID:nil,receipt:.object(receipt))
    }

    /// After a successful child CAS, cancellation cannot erase its receipt.
    /// Re-check the live root using a separate read task so a late cancellation
    /// does not make the store refuse the very read needed to verify the link.
    private func finishChildWrite(root:CreativeProject,saved:MediaProject,assetID:String?,receipt:MediaJSON)async throws->MediaJSON {
        var fields=try object(receipt)
        fields["applied"] = .bool(true);fields["source_revision"] = .number(Double(saved.revision-1))
        do {
            try await afterWrite?()
            let store=projects,id=root.id
            let latest=try await Task.detached{try await store.load(id:id)}.value
            fields["project"] = try MediaJSON(latest)
            let linked=assetID.map{latest.imageProjectIDs[$0]==saved.id && latest.assetIDs.contains($0)} ?? (latest.videoProjectID==saved.id && Set(saved.assetIDs).isSubset(of:Set(latest.assetIDs)))
            fields["attached"] = .bool(linked);fields["relationship_verified"] = .bool(true)
            fields["root_revision_changed"] = .bool(latest.revision != root.revision)
            guard linked else{throw MediaError.conflict}
            return .object(fields)
        } catch {
            if fields["relationship_verified"] == nil {fields["attached"] = .null;fields["relationship_verified"] = .bool(false)}
            throw AgentServiceError.partialFailure(message:"媒体配方已按修订保存，但项目关联在操作期间变化或未能确认；请保留返回的新配方修订并重新读取项目。\(error.localizedDescription)",result:.object(fields))
        }
    }
    private func exportSubtitles(_ a:Arguments)async throws->MediaJSON {
        let value=try await projects.load(id:a.string("project_id")),video=try await videoDocument(value,revision:a.revision("video_revision"))
        let recipe=try video.decodeRecipe(VideoRecipe.self)
        let cues=recipe.texts.map{TranscriptCue(id:$0.id,start:$0.start,end:$0.end,text:$0.text)}
        let srt=try SubtitleSRT.encode(cues)
        try await assertReadStillCurrent(value,document:video);try Task.checkCancellation()
        let file=directory.appendingPathComponent("Outputs/"+UUID().uuidString+".srt")
        try MediaFiles.atomicWrite(Data(srt.utf8),to:file)
        return .object(["project_id":.string(value.id),"video_project_id":.string(video.id),"video_revision":.number(Double(video.revision)),
            "srt":.string(srt),"path":.string(file.path),"cue_count":.number(Double(cues.count)),"includes_manual_titles":.bool(true),"timeline_changed":.bool(false),
            "notice":.string("SRT 包含全部定时文字（含标题），不保存字体、颜色和位置。")])
    }
    private func imageResult(_ root:CreativeProject,image:MediaProject,assetID:String,changed:Bool)throws->MediaJSON {
        .object(["project":try MediaJSON(root),"image_project":try MediaJSON(image),"asset_id":.string(assetID),"changed":.bool(changed),"attached":.bool(true)])
    }
    private func videoResult(_ root:CreativeProject,video:MediaProject,changed:Bool)throws->MediaJSON {
        .object(["project":try MediaJSON(root),"video_project":try MediaJSON(video),"changed":.bool(changed),"attached":.bool(true)])
    }
    private func object(_ value:MediaJSON)throws->[String:MediaJSON] {guard case .object(let fields)=value else{throw MediaError.disk};return fields}
    private static func title(_ value:String)throws {
        guard !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,value.utf8.count<=1024,!value.contains("\0") else{throw AgentServiceError.invalidArguments("媒体项目名称不能为空或超过 1024 字节。")}
    }
    private static func readSRT(_ url:URL)throws->Data {
        let fd=open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
        guard fd>=0 else{throw PublicationError.unsafeFile}
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer{try? handle.close()}
        var before=stat()
        guard fstat(fd,&before)==0,before.st_mode & mode_t(S_IFMT)==mode_t(S_IFREG),before.st_size>0,before.st_size<=SubtitleSRT.maximumBytes else{throw SubtitleError.invalidSRT(1)}
        var data=Data()
        while data.count<=SubtitleSRT.maximumBytes {
            try Task.checkCancellation()
            let chunk=try handle.read(upToCount:min(64*1024,SubtitleSRT.maximumBytes+1-data.count)) ?? Data()
            if chunk.isEmpty{break};data.append(chunk)
        }
        var after=stat()
        guard data.count==before.st_size,fstat(fd,&after)==0,before.st_size==after.st_size,
              before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec,before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec else{throw AgentServiceError.invalidArguments("SRT 文件在读取期间变化，请重新核对。")}
        guard !data.contains(0) else{throw SubtitleError.invalidSRT(1)};return data
    }
    private struct Arguments {
        let fields:[String:MediaJSON]
        func string(_ key:String)throws->String {guard case .string(let value)=fields[key],!value.contains("\0") else{throw AgentServiceError.invalidArguments("\(key) 必须是字符串。")};return value}
        func optionalString(_ key:String)throws->String? {fields[key] == nil ? nil:try string(key)}
        func revision(_ key:String)throws->Int {guard case .number(let value)=fields[key],value.isFinite,value>=1,value<Double(Int.max),value.rounded()==value else{throw AgentServiceError.invalidArguments("\(key) 必须是当前正整数修订号。")};return Int(value)}
        func file()throws->URL {let path=try string("path");guard path.hasPrefix("/"),path.utf8.count<=4096,URL(fileURLWithPath:path).pathExtension.lowercased()=="srt" else{throw AgentServiceError.invalidArguments("请选择本机绝对路径的 UTF-8 SRT 文件。")};return URL(fileURLWithPath:path).standardizedFileURL}
    }
}
