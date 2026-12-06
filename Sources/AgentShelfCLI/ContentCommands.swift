import Foundation
import AgentShelfMedia

enum ContentCommands {
    static func run(_ args:[String]) async throws {
        guard let command=args.first,command != "--help" else{print(help);return}
        let o=try ParsedArguments(Array(args.dropFirst()),values:["--file","--revision","--output","--title","--platform","--format"],flags:["--json"])
        let store=PublicationStore(),library=MediaLibrary()
        switch command {
        case "list":try o.requirePositionals(0);try MediaCommands.json(await store.list())
        case "show","context":
            try o.requirePositionals(1);let draft=try await store.load(id:o.positionals[0])
            if command=="show"{try MediaCommands.json(draft)}else{print("内容草稿：\(draft.id)\n修订：\(draft.revision)\n读取：agentshelf content show \(draft.id) --json\n保存：agentshelf content update \(draft.id) --revision \(draft.revision) --file draft.json --json\n文案：\n\(draft.copyText)")}
        case "create":
            try o.requirePositionals(0)
            let platform=PublicationPlatform(rawValue:o.values["--platform"] ?? "xiaohongshu"),format=PublicationFormat(rawValue:o.values["--format"] ?? "imagePost")
            guard let platform,let format else{throw MediaError.invalid("平台使用 douyin / xiaohongshu，类型使用 imagePost / videoPost。")}
            let body=try o.values["--file"].map{path in guard let text=String(data:try MediaFiles.read(MediaCommands.url(path)),encoding:.utf8) else{throw MediaError.invalid("文案需要 UTF-8 文本。")} ;return text} ?? ""
            try MediaCommands.json(await store.create(platform:platform,format:format,title:o.values["--title"] ?? "",body:body))
        case "update":
            try o.requirePositionals(1)
            guard let path=o.values["--file"],let revision=o.values["--revision"].flatMap(Int.init) else{throw MediaError.invalid("需要 --file 完整草稿.json 和 --revision 修订号。")}
            let raw=try JSONDecoder().decode(MediaJSON.self,from:MediaFiles.read(MediaCommands.url(path)))
            let draft=try raw.decode(PublicationDraft.self)
            guard draft.id==o.positionals[0],draft.revision==revision,try MediaJSON(draft)==raw else{throw MediaError.invalid("草稿 ID、修订或字段不匹配。")}
            let artifacts=try await library.listArtifacts()
            guard Set(draft.referencedArtifactIDs).isSubset(of:Set(artifacts.map(\.id))) else{throw MediaError.notFound}
            let kinds=Dictionary(uniqueKeysWithValues:artifacts.map{($0.id,$0.kind)})
            guard draft.orderedImageIDs.allSatisfy({kinds[$0] == .image}),draft.videoArtifactID.map({kinds[$0] == .video}) ?? true,draft.coverArtifactID.map({kinds[$0] == .image}) ?? true else{throw MediaError.invalid("素材种类与草稿中的图片、视频或封面不匹配。")}
            try MediaCommands.json(await store.save(draft,expectedRevision:revision))
        case "export":
            try o.requirePositionals(1)
            guard let path=o.values["--output"],let revision=o.values["--revision"].flatMap(Int.init) else{throw MediaError.invalid("需要 --output 新目录 和 --revision 修订号。")}
            let draft=try await store.load(id:o.positionals[0]);guard draft.revision==revision else{throw MediaError.conflict}
            var urls:[String:URL]=[:];for id in draft.exportArtifactIDs{urls[id]=try await library.artifactURL(id:id)}
            try MediaCommands.json(await store.exportPackage(id:draft.id,expectedRevision:revision,to:MediaCommands.url(path),artifacts:urls))
        default:throw MediaError.invalid("未知 content 命令。\n"+help)
        }
    }
    static let help="""
    本机社交文案，不自动发布到平台：
      agentshelf content list --json
      agentshelf content create [--title 标题] [--file 文案.txt] [--platform xiaohongshu|douyin] [--format imagePost|videoPost] --json
      agentshelf content show 草稿ID --json
      agentshelf content context 草稿ID
      agentshelf content update 草稿ID --revision N --file 完整草稿.json --json
      agentshelf content export 草稿ID --revision N --output 新目录 --json
    """
}

enum CreativeProjectCommands {
    static func run(_ args:[String]) async throws {
        guard let command=args.first,command != "--help" else{print(help);return}
        let o=try ParsedArguments(Array(args.dropFirst()),values:["--file","--revision","--title"],flags:["--json"])
        let store=CreativeProjectStore(),library=MediaLibrary()
        switch command {
        case "list":try o.requirePositionals(0);try MediaCommands.json(await store.list())
        case "show","context":
            try o.requirePositionals(1);let project=try await store.load(id:o.positionals[0])
            if command=="show"{try MediaCommands.json(project)}else{print("创作项目：\(project.title)\nID：\(project.id)\n修订：\(project.revision)\n读取：agentshelf project show \(project.id) --json\n图片配方：\(project.imageProjectIDs)\n视频项目：\(project.videoProjectID ?? "无")\n社交草稿：\(project.publicationDraftID ?? "无")\n通过 media / content 命令读取对应内容；修改需核对修订号，保留原件。")}
        case "create":
            try o.requirePositionals(0);try MediaCommands.json(await store.create(title:o.values["--title"] ?? "新创作项目",assetIDs:[]))
        case "update":
            try o.requirePositionals(1)
            guard let path=o.values["--file"],let revision=o.values["--revision"].flatMap(Int.init) else{throw MediaError.invalid("需要 --file 完整项目.json 和 --revision 修订号。")}
            let raw=try JSONDecoder().decode(MediaJSON.self,from:MediaFiles.read(MediaCommands.url(path)));let project=try raw.decode(CreativeProject.self)
            guard project.id==o.positionals[0],project.revision==revision,try MediaJSON(project)==raw else{throw MediaError.invalid("项目 ID、修订或字段不匹配。")}
            let assets=try await library.listAssets();guard Set(project.assetIDs).isSubset(of:Set(assets.map(\.id))) else{throw MediaError.notFound}
            for (asset,id) in project.imageProjectIDs{let p=try await library.project(id:id);guard p.kind == .image,p.assetIDs.contains(asset) else{throw MediaError.invalid("图片项目与原件不匹配。")}}
            if let id=project.videoProjectID{let p=try await library.project(id:id);guard p.kind == .video else{throw MediaError.invalid("视频项目类型不匹配。")}}
            if let id=project.publicationDraftID{_ = try await PublicationStore().load(id:id)}
            try MediaCommands.json(await store.save(project,expectedRevision:revision))
        default:throw MediaError.invalid("未知 project 命令。\n"+help)
        }
    }
    static let help="""
    创作项目汇集图片、视频与社交文案：
      agentshelf project list --json
      agentshelf project create --title 名称 --json
      agentshelf project show 项目ID --json
      agentshelf project context 项目ID
      agentshelf project update 项目ID --revision N --file 完整项目.json --json
    """
}
