// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit
import Darwin
import AgentShelfCore
import AVFoundation

/// Portable snapshots contain relative files, never library paths or account configuration.
/// Import publishes a new, fully linked workspace after every dependency has been checked.
public actor AgentExchangeService {
    private let library: MediaLibrary
    private let projects: CreativeProjectStore
    private let publications: PublicationStore
    private let directory: URL
    private let agent: CreativeAgentService

    public init(library: MediaLibrary = MediaLibrary(), projects: CreativeProjectStore = CreativeProjectStore(),
                publications: PublicationStore = PublicationStore(),
                directory: URL = AppPaths.applicationSupport.appendingPathComponent("Agent")) {
        self.library = library; self.projects = projects; self.publications = publications; self.directory = directory
        self.agent = CreativeAgentService(library: library, projects: projects, publications: publications, directory: directory)
    }

    public static func tools() -> [AgentToolDefinition] {
        func tool(_ name: String, _ description: String, _ properties: [String: MediaJSON], _ required: [String]) -> AgentToolDefinition {
            AgentToolDefinition(name: name, description: description, inputSchema: .object([
                "type": .string("object"), "properties": .object(properties),
                "required": .array(required.map { .string($0) }), "additionalProperties": .bool(false)
            ]))
        }
        let text: MediaJSON = .object(["type": .string("string")])
        let revision: MediaJSON = .object(["type": .string("integer"), "minimum": .number(1)])
        return [
            tool("export_package", "Export a frozen platform draft and its selected media/subtitles to a new local folder; this does not publish.",
                 ["project_id": text, "draft_id": text, "expected_revision": revision, "output": text], ["project_id", "draft_id", "expected_revision", "output"]),
            tool("export_project", "Export an editable project snapshot with original media, recipes, all platform drafts and artifacts.",
                 ["project_id": text, "expected_revision": revision, "output": text], ["project_id", "expected_revision", "output"]),
            tool("inspect_project", "Validate an AgentShelf project package and inspect its summary without changing the library.", ["path": text], ["path"]),
            tool("import_project", "Import a portable project package as a new copy. Existing projects and originals are preserved.", ["path": text, "idempotency_key": text], ["path"])
        ]
    }

    public func invoke(_ name: String, arguments: MediaJSON) async throws -> MediaJSON {
        guard case .object(let args) = arguments else { throw MediaError.invalid("参数需要是 JSON 对象。") }
        let definition = Self.tools().first { $0.name == name }
        guard let definition, case .object(let schema) = definition.inputSchema,
              case .object(let properties) = schema["properties"], Set(args.keys).isSubset(of: Set(properties.keys)) else {
            throw MediaError.invalid("接口或参数未知。")
        }
        func string(_ key: String) throws -> String {
            guard case .string(let value) = args[key], !value.isEmpty, !value.contains("\0") else { throw MediaError.invalid("缺少有效参数：" + key) }
            return value
        }
        func revision() throws -> Int {
            guard case .number(let value) = args["expected_revision"], value.isFinite, value >= 1, value < Double(Int.max), value.rounded() == value else { throw MediaError.invalid("需要正整数 expected_revision。") }
            return Int(value)
        }
        switch name {
        case "export_package": return try await exportPublication(projectID: string("project_id"), draftID: string("draft_id"), revision: revision(), output: Self.url(string("output")))
        case "export_project": return try await exportProject(id: string("project_id"), revision: revision(), output: Self.url(string("output")))
        case "inspect_project", "import_project":
            let package = try await stagePackage(at: Self.url(string("path")))
            defer { try? FileManager.default.removeItem(at: package.stage) }
            if name == "inspect_project" {
                return .object(["title": .string(package.bundle.project.title), "asset_count": .number(Double(package.bundle.assets.count)),
                                "draft_count": .number(Double(package.bundle.drafts.count)), "artifact_count": .number(Double(package.bundle.artifacts.count + package.bundle.attachments.count))])
            }
            if let supplied = args["idempotency_key"] {
                guard case .string(let key) = supplied, !key.isEmpty, key.utf8.count <= 256, !key.contains("\0") else { throw AgentServiceError.invalidArguments("幂等键需为 1–256 字节字符串。") }
                return try await importOnce(package, key: key)
            }
            return try await importProject(package)
        default: throw MediaError.invalid("未知交接接口。")
        }
    }

    private struct FileEntry: Codable, Sendable {
        let id: String
        let file: String
        let sha256: String
        let byteCount: Int64
        let kind: MediaKind?
        let role: String
        let displayName: String
    }
    private struct Bundle: Codable, Sendable {
        let format: String
        let schemaVersion: Int
        let project: CreativeProject
        let mediaProjects: [MediaProject]
        let drafts: [PublicationDraft]
        var assets: [FileEntry]
        var artifacts: [FileEntry]
        var attachments: [FileEntry]
    }
    private struct Staged: Sendable { let stage: URL; let bundle: Bundle }

    private func snapshot(_ project: CreativeProject) async throws -> Bundle {
        let assets = try await library.listAssets(), artifacts = try await library.listArtifacts()
        let byAsset = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
        let byArtifact = Dictionary(uniqueKeysWithValues: artifacts.map { ($0.id, $0) })
        var media: [MediaProject] = []
        for id in Array(Set(Array(project.imageProjectIDs.values) + [project.videoProjectID].compactMap { $0 })).sorted() {
            media.append(try await library.project(id: id))
        }
        var drafts: [PublicationDraft] = []
        for id in project.allPublicationDraftIDs { drafts.append(try await publications.load(id: id)) }
        let scope = Set(project.assetIDs + media.map(\.id))
        let selected = Set(project.artifactIDs + drafts.flatMap(\.referencedArtifactIDs))
        // Include explicitly attached and currently referenced versions; not historical renders.
        var artifactFiles: [FileEntry] = []
        for id in selected.sorted() {
            guard let value = byArtifact[id], scope.contains(value.projectID) || project.artifactIDs.contains(id) else { throw MediaError.invalid("草稿引用了此创作项目之外的成品。") }
            let role = try await agent.artifactRole(projectID: project.id, artifactID: id)?.rawValue ?? value.kind.rawValue
            artifactFiles.append(FileEntry(id: id, file: "files/artifact-\(id).\(Self.ext(try await library.artifactURL(id: id)))", sha256: value.sha256,
                                           byteCount: value.byteCount, kind: value.kind, role: role, displayName: value.displayName))
        }
        var assetFiles: [FileEntry] = []
        for id in project.assetIDs {
            guard let value = byAsset[id] else { throw MediaError.notFound }
            assetFiles.append(FileEntry(id: id, file: "files/asset-\(id).\(Self.ext(try await library.assetURL(id: id)))", sha256: value.sha256,
                                        byteCount: value.byteCount, kind: value.kind, role: "original", displayName: value.displayName))
        }
        var attachmentFiles: [FileEntry] = []
        for id in project.attachmentIDs {
            let value = try await agent.attachment(id: id)
            guard value.projectID == project.id else { throw MediaError.invalid("附件不属于此项目。") }
            attachmentFiles.append(FileEntry(id: id, file: "files/subtitle-\(id).srt", sha256: value.sha256, byteCount: value.byteCount,
                                             kind: nil, role: "subtitle", displayName: value.displayName))
        }
        let bundle = Bundle(format: "AgentShelfProject", schemaVersion: 1, project: project, mediaProjects: media, drafts: drafts,
                            assets: assetFiles, artifacts: artifactFiles, attachments: attachmentFiles)
        try validateGraph(bundle)
        return bundle
    }

    private func exportProject(id: String, revision: Int, output: URL) async throws -> MediaJSON {
        let project = try await projects.load(id: id)
        guard project.revision == revision else { throw MediaError.conflict }
        let bundle = try await snapshot(project), stage = try outputStage(output)
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: stage) } }
        try MediaFiles.directory(stage.appendingPathComponent("files"))
        for entry in bundle.assets {
            try await Self.copy(try await library.assetURL(id: entry.id), to: stage.appendingPathComponent(entry.file), expected: entry)
        }
        for entry in bundle.artifacts {
            try await Self.copy(try await library.artifactURL(id: entry.id), to: stage.appendingPathComponent(entry.file), expected: entry)
        }
        for entry in bundle.attachments {
            try await Self.copy(try await agent.attachmentURL(id: entry.id), to: stage.appendingPathComponent(entry.file), expected: entry)
        }
        try MediaFiles.atomicWrite(MediaFiles.encode(bundle), to: stage.appendingPathComponent("manifest.json"))
        try await checkRevisions(bundle)
        try Task.checkCancellation()
        try Self.publish(stage: stage, output: output)
        committed = true
        return .object(["project_id": .string(project.id), "revision": .number(Double(revision)), "path": .string(output.path),
                        "manifest_path": .string(output.appendingPathComponent("manifest.json").path), "published": .bool(false)])
    }

    private func exportPublication(projectID: String, draftID: String, revision: Int, output: URL) async throws -> MediaJSON {
        let project = try await projects.load(id: projectID)
        guard project.allPublicationDraftIDs.contains(draftID) else { throw MediaError.invalid("草稿不属于此创作项目。") }
        let bundle = try await snapshot(project)
        guard let draft = bundle.drafts.first(where: { $0.id == draftID }), draft.revision == revision else { throw MediaError.conflict }
        guard draft.materialWarnings.isEmpty else { throw MediaError.invalid(draft.materialWarnings.joined(separator: "\n")) }
        let stage = try outputStage(output)
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: stage) } }
        var files: [FileEntry] = []
        for (index, id) in draft.exportArtifactIDs.enumerated() {
            guard let source = bundle.artifacts.first(where: { $0.id == id }) else { throw MediaError.notFound }
            let role = id == draft.videoArtifactID ? "video" : id == draft.coverArtifactID ? "cover" : "image"
            let entry = FileEntry(id: id, file: String(format: "%03d", index + 1) + "-" + role + "." + Self.ext(try await library.artifactURL(id: id)),
                                  sha256: source.sha256, byteCount: source.byteCount, kind: source.kind, role: role, displayName: source.displayName)
            try await Self.copy(try await library.artifactURL(id: id), to: stage.appendingPathComponent(entry.file), expected: entry)
            files.append(entry)
        }
        if draft.format == .videoPost {
            for source in bundle.attachments {
                let entry = FileEntry(id: source.id, file: "subtitle-\(source.id).srt", sha256: source.sha256, byteCount: source.byteCount,
                                      kind: nil, role: "subtitle", displayName: source.displayName)
                try await Self.copy(try await agent.attachmentURL(id: entry.id), to: stage.appendingPathComponent(entry.file), expected: entry)
                files.append(entry)
            }
        }
        try MediaFiles.atomicWrite(Data(draft.copyText.utf8), to: stage.appendingPathComponent("文案.txt"))
        try MediaFiles.atomicWrite(Data(draft.topics.joined(separator: "\n").utf8), to: stage.appendingPathComponent("话题.txt"))
        struct Manifest: Encodable { let format: String; let schemaVersion: Int; let projectID: String; let projectRevision: Int; let draft: PublicationDraft; let files: [FileEntry]; let published: Bool }
        try MediaFiles.atomicWrite(MediaFiles.encode(Manifest(format: "AgentShelfPublication", schemaVersion: 1, projectID: project.id,
                                      projectRevision: project.revision, draft: draft, files: files, published: false)), to: stage.appendingPathComponent("manifest.json"))
        try await checkRevisions(bundle)
        try Task.checkCancellation()
        try Self.publish(stage: stage, output: output)
        committed = true
        return .object(["project_id": .string(project.id), "draft_id": .string(draftID), "revision": .number(Double(revision)),
                        "platform": .string(draft.platform.rawValue), "path": .string(output.path),
                        "files": try MediaJSON(files), "published": .bool(false)])
    }

    private func checkRevisions(_ bundle: Bundle) async throws {
        guard try await projects.load(id: bundle.project.id) == bundle.project else { throw MediaError.conflict }
        for value in bundle.mediaProjects { guard try await library.project(id: value.id) == value else { throw MediaError.conflict } }
        for value in bundle.drafts { guard try await publications.load(id: value.id) == value else { throw MediaError.conflict } }
    }

    private func stagePackage(at path: URL) async throws -> Staged {
        let root = (path.lastPathComponent == "manifest.json" ? path.deletingLastPathComponent() : path).resolvingSymlinksInPath()
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else { throw MediaError.invalid("请选择 AgentShelf 项目包文件夹或 manifest.json。") }
        defer { close(rootFD) }
        let manifestFD = openat(rootFD, "manifest.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard manifestFD >= 0 else { throw MediaError.notFound }
        let bytes = try Self.read(fd: manifestFD, limit: MediaLimits.jsonBytes)
        let raw = try JSONDecoder().decode(MediaJSON.self, from: bytes), bundle = try raw.decode(Bundle.self)
        guard try MediaJSON(bundle) == raw else { throw MediaError.invalid("项目包含未知字段或不完整的数据。") }
        try validateGraph(bundle)
        let stage = directory.appendingPathComponent("Transfers/" + UUID().uuidString)
        try MediaFiles.directory(stage)
        var ready = false
        defer { if !ready { try? FileManager.default.removeItem(at: stage) } }
        try MediaFiles.directory(stage.appendingPathComponent("files"))
        for entry in bundle.assets + bundle.artifacts + bundle.attachments {
            // Only one fixed subdirectory is supported; directory descriptors prevent path/symlink escapes.
            let parts = entry.file.split(separator: "/").map(String.init)
            let filesFD = openat(rootFD, parts[0], O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard filesFD >= 0 else { throw MediaError.invalid("项目包文件目录不可读取或包含符号链接。") }
            let sourceFD = openat(filesFD, parts[1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            close(filesFD)
            guard sourceFD >= 0 else { throw MediaError.invalid("项目包文件缺失或包含符号链接。") }
            // Duplicate fd is owned by the worker; input directory may safely be closed afterwards.
            try await Self.copy(fd: sourceFD, to: stage.appendingPathComponent(entry.file), expected: entry)
        }
        // Decode actual files into a private validation library before any user library mutation.
        let validation = MediaLibrary(directory: stage.appendingPathComponent("Validation"), cacheDirectory: stage.appendingPathComponent("Cache"))
        var inspected: [String: MediaAsset] = [:]
        for entry in bundle.assets + bundle.artifacts {
            let asset = try await validation.importAsset(from: stage.appendingPathComponent(entry.file))
            guard asset.kind == entry.kind else { throw MediaError.invalid("文件真实格式与项目清单不一致。") }
            inspected[entry.id] = asset
        }
        for entry in bundle.attachments { _ = try SubtitleSRT.read(from: stage.appendingPathComponent(entry.file)) }
        for document in bundle.mediaProjects where document.kind == .video {
            let recipe = try document.decodeRecipe(VideoRecipe.self)
            func checkTrim(_ id: String, _ start: Double, _ end: Double?) throws {
                guard let duration = inspected[id]?.duration, start < duration, (end ?? duration) <= duration + 0.001 else { throw MediaError.invalid("时间线截取范围超出包内素材的真实时长。") }
            }
            for clip in recipe.clips {
                let expected:MediaKind = clip.resolvedSourceKind == .image ? .image:.video
                guard inspected[clip.assetID]?.kind == expected else{throw MediaError.invalid("图片或视频片段的 sourceKind 与包内真实原件不一致。")}
                if expected == .video {try checkTrim(clip.assetID, clip.trimStart, clip.trimEnd)}
            }
            for clip in recipe.audioClips {
                try checkTrim(clip.assetID, clip.trimStart, clip.trimEnd)
                guard let entry=bundle.assets.first(where:{$0.id==clip.assetID}),
                      !(try await AVURLAsset(url:stage.appendingPathComponent(entry.file)).loadTracks(withMediaType:.audio)).isEmpty else {
                    throw MediaError.invalid("独立音轨引用的包内原件没有可读取的声音轨道。")
                }
            }
        }
        ready = true
        return Staged(stage: stage, bundle: bundle)
    }

    private func validateGraph(_ bundle: Bundle) throws {
        try MediaFiles.validateID(bundle.project.id)
        guard bundle.format == "AgentShelfProject", bundle.schemaVersion == 1,
              bundle.assets.count <= 256, bundle.artifacts.count <= 256, bundle.attachments.count <= 256,
              bundle.drafts.count <= 128, bundle.mediaProjects.count <= 257,
              !bundle.project.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              bundle.project.title.utf8.count <= 1024, bundle.project.revision > 0, bundle.project.revision < Int.max,
              bundle.project.createdAt.timeIntervalSince1970.isFinite, bundle.project.updatedAt.timeIntervalSince1970.isFinite else { throw MediaError.invalid("项目包版本或容量无效。") }
        let entries = bundle.assets + bundle.artifacts + bundle.attachments
        var paths = Set<String>(), total: Int64 = 0
        for entry in entries {
            try MediaFiles.validateID(entry.id)
            let parts = entry.file.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "files", !parts[1].isEmpty, !parts[1].hasPrefix("."),
                  parts[1].utf8.count <= 180, !parts[1].contains("\\"), !entry.file.contains("\0"),
                  paths.insert(entry.file).inserted, entry.byteCount > 0, entry.byteCount <= MediaLimits.fileBytes,
                  entry.sha256.count == 64, entry.sha256.allSatisfy(\.isHexDigit), entry.displayName.utf8.count <= 1024 else { throw MediaError.invalid("项目包文件路径、摘要或大小无效。") }
            total += entry.byteCount
            guard total <= 64 * 1024 * 1024 * 1024 else { throw MediaError.invalid("项目包总量超过 64 GiB。") }
        }
        let assetIDs = Set(bundle.assets.map(\.id)), artifactIDs = Set(bundle.artifacts.map(\.id)), attachmentIDs = Set(bundle.attachments.map(\.id))
        let projectIDs = Set(bundle.mediaProjects.map(\.id)), draftIDs = Set(bundle.drafts.map(\.id))
        func identity(_ entry: FileEntry) -> String { (entry.kind?.rawValue ?? "") + ":" + entry.sha256.lowercased() }
        // Hash deduplication must not collapse two independently edited source aliases.
        guard Set(bundle.assets.map(identity)).count == bundle.assets.count,
              Set((bundle.assets + bundle.artifacts).map(identity)).count <= 256 else { throw MediaError.invalid("项目包有重复原件别名，或导入后的素材总数超过 256。") }
        guard assetIDs.count == bundle.assets.count, artifactIDs.count == bundle.artifacts.count, attachmentIDs.count == bundle.attachments.count,
              projectIDs.count == bundle.mediaProjects.count, draftIDs.count == bundle.drafts.count,
              Set(bundle.project.assetIDs) == assetIDs, bundle.project.assetIDs.count == assetIDs.count,
              Set(bundle.project.artifactIDs).isSubset(of: artifactIDs), Set(bundle.project.attachmentIDs) == attachmentIDs,
              Set(bundle.project.allPublicationDraftIDs) == draftIDs,
              Set(Array(bundle.project.imageProjectIDs.values) + [bundle.project.videoProjectID].compactMap { $0 }) == projectIDs else { throw MediaError.invalid("项目包引用不完整或含重复标识。") }
        let kinds = Dictionary(uniqueKeysWithValues: bundle.assets.map { ($0.id, $0.kind) })
        let documents = Dictionary(uniqueKeysWithValues: bundle.mediaProjects.map { ($0.id, $0) })
        for (assetID, documentID) in bundle.project.imageProjectIDs {
            guard kinds[assetID] == .image, let document = documents[documentID], document.kind == .image, document.assetIDs == [assetID] else { throw MediaError.invalid("图片原件到编辑配方的映射无效。") }
        }
        for value in bundle.mediaProjects {
            try MediaFiles.validateID(value.id)
            guard Set(value.assetIDs).isSubset(of: assetIDs), !value.assetIDs.isEmpty, value.assetIDs.count <= 256,
                  Set(value.assetIDs).count == value.assetIDs.count, value.revision > 0, value.revision < Int.max,
                  !value.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.title.utf8.count <= 1024,
                  value.createdAt.timeIntervalSince1970.isFinite, value.updatedAt.timeIntervalSince1970.isFinite else { throw MediaError.invalid("编辑参数名称、修订或素材引用无效。") }
            if value.kind == .image {
                let recipe = try value.decodeRecipe(ImageRecipe.self); try recipe.validate()
                guard try MediaJSON(recipe) == value.recipe, value.assetIDs.count == 1, kinds[value.assetIDs[0]] == .image,
                      bundle.project.imageProjectIDs[value.assetIDs[0]] == value.id else { throw MediaError.invalid("图片编辑参数或原件引用无效。") }
            } else if value.kind == .video {
                let recipe = try value.decodeRecipe(VideoRecipe.self); try recipe.validate()
                guard try MediaJSON(recipe) == value.recipe, Set(recipe.assetIDs) == Set(value.assetIDs), value.id == bundle.project.videoProjectID,
                      recipe.clips.allSatisfy({ kinds[$0.assetID] == ($0.resolvedSourceKind == .image ? .image:.video) }),
                      recipe.audioClips.allSatisfy({ kinds[$0.assetID] == .audio || kinds[$0.assetID] == .video }) else { throw MediaError.invalid("视频编辑参数或原件引用无效。") }
            } else { throw MediaError.invalid("不支持此编辑项目类型。") }
        }
        let artifactKinds = Dictionary(uniqueKeysWithValues: bundle.artifacts.map { ($0.id, $0.kind) })
        for draft in bundle.drafts {
            _ = try draft.validated()
            guard Set(draft.referencedArtifactIDs).isSubset(of: artifactIDs), draft.orderedImageIDs.allSatisfy({ artifactKinds[$0] == .image }),
                  draft.videoArtifactID.map({ artifactKinds[$0] == .video }) ?? true,
                  draft.coverArtifactID.map({ artifactKinds[$0] == .image }) ?? true else { throw MediaError.invalid("发布草稿的素材引用无效。") }
        }
        guard bundle.assets.allSatisfy({ $0.kind != nil }), bundle.artifacts.allSatisfy({ $0.kind != nil }),
              bundle.attachments.allSatisfy({ $0.kind == nil && $0.role == "subtitle" && $0.byteCount <= SubtitleSRT.maximumBytes }) else { throw MediaError.invalid("项目包素材类型无效。") }
        for entry in bundle.artifacts {
            guard let role = AgentArtifactRole(rawValue: entry.role), role != .subtitle,
                  entry.kind == (role == .video ? MediaKind.video : role == .audio ? MediaKind.audio : MediaKind.image) else { throw MediaError.invalid("项目包的成品角色与媒体类型不匹配。") }
        }
    }

    private func importProject(_ staged: Staged, id: String = UUID().uuidString) async throws -> MediaJSON {
        let bundle = staged.bundle
        var result = CreativeProject(id: id, title: String(bundle.project.title.prefix(240)) + "（导入）")
        var assetMap: [String: String] = [:], artifactMap: [String: String] = [:], draftMap: [String: String] = [:]
        var createdAssetIDs: [String] = [], createdMediaIDs: [String] = [], createdDraftIDs: [String] = [], createdAttachmentIDs: [String] = []
        do {
            for file in bundle.assets {
                let asset = try await library.importAsset(from: staged.stage.appendingPathComponent(file.file), displayName: file.displayName)
                assetMap[file.id] = asset.id; createdAssetIDs.append(asset.id)
            }
            result.assetIDs = bundle.project.assetIDs.compactMap { assetMap[$0] }
            for file in bundle.artifacts {
                let asset = try await library.importAsset(from: staged.stage.appendingPathComponent(file.file), displayName: file.displayName)
                // Distinct rendered versions may have identical bytes but separate draft
                // positions. Preserve each artifact alias while deduplicating the file.
                let artifact = try await library.artifact(fromAssetID: asset.id, reuseExisting: false, displayName: file.displayName)
                artifactMap[file.id] = artifact.id
                if !result.assetIDs.contains(asset.id) { result.assetIDs.append(asset.id) }
                if !result.artifactIDs.contains(artifact.id) { result.artifactIDs.append(artifact.id) }
                createdAssetIDs.append(asset.id)
                try await agent.storeArtifactRole(projectID: result.id, artifactID: artifact.id, role: AgentArtifactRole(rawValue: file.role)!, projectRevision: 1)
            }
            for value in bundle.mediaProjects {
                let mapped: MediaProject
                if value.kind == .image {
                    mapped = try await library.createProject(title: value.title, kind: .image, assetIDs: value.assetIDs.compactMap { assetMap[$0] }, recipe: value.decodeRecipe(ImageRecipe.self))
                    result.imageProjectIDs[assetMap[value.assetIDs[0]]!] = mapped.id
                } else {
                    var recipe = try value.decodeRecipe(VideoRecipe.self)
                    for i in recipe.clips.indices { recipe.clips[i].assetID = assetMap[recipe.clips[i].assetID]! }
                    for i in recipe.audioClips.indices { recipe.audioClips[i].assetID = assetMap[recipe.audioClips[i].assetID]! }
                    mapped = try await library.createProject(title: value.title, kind: .video, assetIDs: recipe.assetIDs, recipe: recipe)
                    result.videoProjectID = mapped.id
                }
                createdMediaIDs.append(mapped.id)
            }
            for old in bundle.drafts {
                let draft = try await publications.create(PublicationDraft(platform: old.platform, format: old.format, title: old.title, body: old.body,
                    topics: old.topics, orderedImageIDs: old.orderedImageIDs.compactMap { artifactMap[$0] },
                    videoArtifactID: old.videoArtifactID.flatMap { artifactMap[$0] }, coverArtifactID: old.coverArtifactID.flatMap { artifactMap[$0] }))
                draftMap[old.id] = draft.id; result.publicationDraftIDs.append(draft.id)
                createdDraftIDs.append(draft.id)
            }
            result.publicationDraftID = bundle.project.publicationDraftID.flatMap { draftMap[$0] } ?? result.publicationDraftIDs.first
            for file in bundle.attachments {
                let attachment = try await agent.storeAttachment(from: staged.stage.appendingPathComponent(file.file), projectID: result.id, projectRevision: 1, displayName: file.displayName)
                result.attachmentIDs.append(attachment.id)
                createdAttachmentIDs.append(attachment.id)
            }
            try Task.checkCancellation()
            result = try await projects.createPrepared(result)
            return .object(["project": try MediaJSON(result), "imported_as_copy": .bool(true)])
        } catch {
            if !createdAssetIDs.isEmpty || !createdMediaIDs.isEmpty || !createdDraftIDs.isEmpty || !createdAttachmentIDs.isEmpty {
                throw AgentServiceError.partialFailure(message: "项目未发布到目录；部分完整素材或草稿已登记，可按 ID 检查。原项目未修改。",
                    result: .object(["attached": .bool(false), "registered_asset_ids": .array(Array(Set(createdAssetIDs)).sorted().map { .string($0) }),
                                     "unpublished_project_id": .string(result.id), "registered_artifact_ids": .array(result.artifactIDs.map { .string($0) }),
                                     "registered_media_project_ids": .array(createdMediaIDs.map { .string($0) }), "registered_draft_ids": .array(createdDraftIDs.map { .string($0) }),
                                     "registered_attachment_ids": .array(createdAttachmentIDs.map { .string($0) })]))
            }
            throw error
        }
    }

    private struct ImportOperation: Codable {
        let digest: String
        let projectID: String
        var result: MediaJSON?
        var error: String?
    }
    private func importOnce(_ staged: Staged, key: String) async throws -> MediaJSON {
        let operations = directory.appendingPathComponent("ExchangeOperations")
        func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let digest = hash(try MediaFiles.encode(staged.bundle))
        let path = operations.appendingPathComponent(hash(Data(key.utf8)) + ".json")
        let claim: (ImportOperation, Bool) = try MediaFiles.withLock(directory: operations) {
            if FileManager.default.fileExists(atPath: path.path) {
                let value = try JSONDecoder().decode(ImportOperation.self, from: MediaFiles.read(path))
                guard value.digest == digest else { throw AgentServiceError.idempotencyConflict }
                return (value, false)
            }
            let value = ImportOperation(digest: digest, projectID: UUID().uuidString)
            try MediaFiles.atomicWrite(MediaFiles.encode(value), to: path)
            return (value, true)
        }
        var operation = claim.0
        if !claim.1 {
            if let error = operation.error {
                if let result = operation.result { throw AgentServiceError.partialFailure(message: error, result: result) }
                throw AgentServiceError.previousFailure(error)
            }
            if let result = operation.result { return result }
            // Workspace publication is the final step; a saved workspace proves a prior
            // attempt completed even if it stopped before persisting its receipt.
            if let project = try? await projects.load(id: operation.projectID) {
                let result: MediaJSON = .object(["project": try MediaJSON(project), "imported_as_copy": .bool(true), "recovered_receipt": .bool(true)])
                operation.result = result
                try MediaFiles.withLock(directory: operations) { try MediaFiles.atomicWrite(MediaFiles.encode(operation), to: path) }
                return result
            }
            throw AgentServiceError.operationInProgress
        }
        do {
            let result = try await importProject(staged, id: operation.projectID)
            operation.result = result
            do { try MediaFiles.withLock(directory: operations) { try MediaFiles.atomicWrite(MediaFiles.encode(operation), to: path) } }
            catch { throw AgentServiceError.partialFailure(message: "项目已导入，但回执保存失败。请保留返回的项目 ID 并核对，不要重复创建。", result: result) }
            return result
        } catch {
            operation.error = error.localizedDescription
            if case AgentServiceError.partialFailure(_, let result) = error { operation.result = result }
            try? MediaFiles.withLock(directory: operations) { try MediaFiles.atomicWrite(MediaFiles.encode(operation), to: path) }
            throw error
        }
    }

    private static func url(_ path: String) -> URL { URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL }
    private static func ext(_ url: URL) -> String {
        let value = url.pathExtension.lowercased()
        return !value.isEmpty && value.count <= 12 && value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? value : "bin"
    }
    private func outputStage(_ output: URL) throws -> URL {
        let protected = [library.directory, library.cacheDirectory, projects.directory, publications.directory,
                         directory, AppPaths.applicationSupport, AppPaths.cacheDirectory]
        // Resolve the existing parent, because resolving a not-yet-existing leaf can
        // leave an intermediate symlink unresolved on Foundation implementations.
        let destination = output.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(output.lastPathComponent).standardizedFileURL.path
        guard !protected.contains(where: {
            let root = $0.resolvingSymlinksInPath().standardizedFileURL.path
            return destination == root || destination.hasPrefix(root + "/")
        }) else { throw MediaError.invalid("请把交接包导出到应用数据目录以外的新文件夹。") }
        guard output.isFileURL, !output.lastPathComponent.isEmpty, !FileManager.default.fileExists(atPath: output.path) else { throw PublicationError.destinationExists }
        let stage = output.deletingLastPathComponent().appendingPathComponent(".agentshelf-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return stage
    }
    private static func publish(stage: URL, output: URL) throws {
        // Exclusive rename prevents a concurrently created destination from being overwritten.
        guard renamex_np(stage.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw PublicationError.destinationExists }; throw MediaError.disk
        }
    }
    private static func read(fd: Int32, limit: Int) throws -> Data {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size > 0, info.st_size <= limit else { throw MediaError.invalid("清单不是有效的普通 JSON 文件。") }
        var data = Data()
        while data.count <= limit {
            let chunk = try handle.read(upToCount: min(65536, limit + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }; data.append(chunk)
        }
        guard data.count == info.st_size, data.count <= limit else { throw MediaError.invalid("项目清单读取期间发生变化。") }
        return data
    }
    private static func copy(_ source: URL, to target: URL, expected: FileEntry) async throws {
        let fd = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw MediaError.notFound }
        try await copy(fd: fd, to: target, expected: expected)
    }
    private static func copy(fd: Int32, to target: URL, expected: FileEntry) async throws {
        let worker = Task.detached(priority: .utility) {
            let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? input.close() }
            var before = stat()
            guard fstat(fd, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), before.st_size == expected.byteCount else { throw MediaError.invalid("项目包文件大小不符。") }
            let outFD = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard outFD >= 0 else { throw MediaError.disk }
            let output = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
            defer { try? output.close() }
            var hash = SHA256(), count: Int64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
                if chunk.isEmpty { break }
                count += Int64(chunk.count)
                guard count <= expected.byteCount else { throw MediaError.invalid("项目包文件读取期间发生变化。") }
                hash.update(data: chunk); try output.write(contentsOf: chunk)
            }
            var after = stat()
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard count == expected.byteCount, digest == expected.sha256.lowercased(), fstat(fd, &after) == 0,
                  before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw MediaError.invalid("文件摘要不符或复制期间发生变化。") }
            try output.synchronize()
        }
        try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }
}
