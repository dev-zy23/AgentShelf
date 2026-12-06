// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import CryptoKit
import Darwin
import AgentShelfCore

/// Render a pinned, project-scoped editing document into a new immutable library artifact.
/// A nonblocking file lock limits concurrent Agent render tools across GUI, CLI and MCP processes.
/// Existing standalone media rendering paths do not participate in this lease.
public actor MediaRenderAgentService {
    private let library: MediaLibrary
    private let projects: CreativeProjectStore
    private let agent: CreativeAgentService
    private let directory: URL
    private let hooks: Hooks

    struct Hooks: Sendable {
        var afterSnapshot: (@Sendable () async throws -> Void)?
        var afterRegistration: (@Sendable (MediaArtifact) async throws -> Void)?
        var progress: (@Sendable (Double) -> Void)?
        init(afterSnapshot: (@Sendable () async throws -> Void)? = nil,
             afterRegistration: (@Sendable (MediaArtifact) async throws -> Void)? = nil,
             progress: (@Sendable (Double) -> Void)? = nil) {
            self.afterSnapshot = afterSnapshot; self.afterRegistration = afterRegistration; self.progress = progress
        }
    }
    public init(library: MediaLibrary = MediaLibrary(), projects: CreativeProjectStore = CreativeProjectStore(),
                publications: PublicationStore = PublicationStore(),
                directory: URL = AppPaths.applicationSupport.appendingPathComponent("Agent", isDirectory: true)) {
        self.library = library; self.projects = projects; self.directory = directory.standardizedFileURL; self.hooks = Hooks()
        self.agent = CreativeAgentService(library: library, projects: projects, publications: publications, directory: directory)
    }
    init(library: MediaLibrary, projects: CreativeProjectStore, publications: PublicationStore, directory: URL, hooks: Hooks) {
        self.library = library; self.projects = projects; self.directory = directory.standardizedFileURL; self.hooks = hooks
        self.agent = CreativeAgentService(library: library, projects: projects, publications: publications, directory: directory)
    }
    public static func tools() -> [AgentToolDefinition] {
        let string: MediaJSON = .object(["type": .string("string")])
        let revision: MediaJSON = .object(["type": .string("integer"), "minimum": .number(1)])
        func tool(_ name: String, _ description: String, _ properties: [String: MediaJSON], _ required: [String]) -> AgentToolDefinition {
            var properties = properties; properties["idempotency_key"] = string
            return AgentToolDefinition(name: name, description: description, inputSchema: .object([
                "type": .string("object"), "properties": .object(properties), "required": .array(required.map { .string($0) }), "additionalProperties": .bool(false)
            ]))
        }
        return [
            tool("render_image", "Render the pinned image recipe into a new image artifact and attach it to this creative project. Draft references remain unchanged.",
                ["project_id": string, "expected_revision": revision, "asset_id": string, "image_revision": revision,
                 "format": .object(["type": .string("string"), "enum": .array([.string("png"), .string("jpeg")])])],
                ["project_id", "expected_revision", "asset_id", "image_revision", "format"]),
            tool("render_video", "Render the pinned complete video timeline into a new MP4 artifact. Source revisions are returned; this does not publish or replace a draft's selected video.",
                ["project_id": string, "expected_revision": revision, "video_revision": revision], ["project_id", "expected_revision", "video_revision"]),
            tool("render_video_cover", "Extract a PNG cover from the specified rendered video artifact of the pinned timeline revision; return exact source pins and leave draft references unchanged.",
                ["project_id": string, "expected_revision": revision, "video_revision": revision, "video_artifact_id": string,
                 "time": .object(["type": .string("number"), "minimum": .number(0)])],
                ["project_id", "expected_revision", "video_revision", "video_artifact_id"])
        ]
    }

    public func invoke(_ name: String, arguments: MediaJSON) async throws -> MediaJSON {
        guard let definition = Self.tools().first(where: { $0.name == name }), case .object(let schema) = definition.inputSchema,
              case .object(let properties) = schema["properties"], case .array(let required) = schema["required"] else { throw AgentServiceError.unknownTool(name) }
        guard case .object(let values) = arguments, Set(values.keys).isSubset(of: Set(properties.keys)) else { throw AgentServiceError.invalidArguments("渲染参数需要是对象，且不能包含未知字段或输出路径。") }
        for case .string(let field) in required where values[field] == nil { throw AgentServiceError.invalidArguments("缺少参数：\(field)。") }
        _ = try MediaFiles.encode(arguments)
        let args = Arguments(values)
        let key = try args.optionalString("idempotency_key")
        try Task.checkCancellation()
        let lease = try RenderLease.acquire(directory: directory.appendingPathComponent("Rendering", isDirectory: true))
        defer { lease.release() }
        let journal = AgentMutationJournal(directory: directory.appendingPathComponent("MetadataOperations", isDirectory: true))
        let claim = try journal.reserve(tool: name, arguments: arguments, key: key)
        if let replay = try journal.replay(claim) { return replay }
        do {
            let result = try await render(name, args)
            do { try journal.complete(claim, result: result) }
            catch { throw AgentServiceError.partialFailure(message: "成品处理已有完整结果，但幂等回执保存失败。请保留结果并读取项目核对，不要重复渲染。", result: result) }
            return result
        } catch {
            try? journal.fail(claim, error: error)
            throw error
        }
    }

    private struct Snapshot: Sendable {
        let project: CreativeProject
        let document: MediaProject
        let image: ImageRecipe?
        let video: VideoRecipe?
        let inputs: [Input]
        let role: AgentArtifactRole
        let format: ImageExportFormat?
        let cover: MediaArtifact?
        let coverTime: Double?
    }
    private struct Input: Sendable {
        let id: String
        let url: URL
        let sha256: String
        let byteCount: Int64
    }
    private func snapshot(_ name: String, _ args: Arguments) async throws -> Snapshot {
        let project = try await projects.load(id: args.string("project_id"))
        guard project.revision == (try args.revision("expected_revision")) else { throw MediaError.conflict }
        let document: MediaProject, image: ImageRecipe?, video: VideoRecipe?, role: AgentArtifactRole
        let format: ImageExportFormat?, cover: MediaArtifact?, coverTime: Double?
        var inputs: [Input] = []
        if name == "render_image" {
            let assetID = try args.string("asset_id")
            guard let id = project.imageProjectIDs[assetID] else { throw AgentServiceError.invalidArguments("此图片尚未关联编辑配方，请先读取或创建图片编辑文档。") }
            document = try await library.project(id: id)
            guard document.revision == (try args.revision("image_revision")) else { throw MediaError.conflict }
            image = try await MediaAgentValidation.validateImage(document, assetID: assetID, project: project, library: library)
            video = nil; role = .image; cover = nil; coverTime = nil
            guard let value = ImageExportFormat(rawValue: try args.string("format")) else { throw AgentServiceError.invalidArguments("format 需要 png 或 jpeg。") }
            format = value
        } else {
            guard let id = project.videoProjectID else { throw AgentServiceError.invalidArguments("此创作项目还没有视频时间线，请先创建或关联剪辑文档。") }
            document = try await library.project(id: id)
            guard document.revision == (try args.revision("video_revision")) else { throw MediaError.conflict }
            video = try await MediaAgentValidation.validateVideo(document, project: project, library: library)
            image = nil; format = nil
            if name == "render_video_cover" {
                let id = try args.string("video_artifact_id")
                guard let artifact = try await library.listArtifacts().first(where: { $0.id == id }), artifact.kind == .video,
                      artifact.projectID == document.id, artifact.projectRevision == document.revision,
                      let duration = artifact.duration, duration.isFinite, duration > 0 else {
                    throw AgentServiceError.invalidArguments("封面必须来自所选时间线准确修订的真实视频成品。请先读取对应渲染结果。")
                }
                let requested = try args.optionalNumber("time") ?? video!.coverTime
                guard requested >= 0 else { throw AgentServiceError.invalidArguments("封面时间必须是非负有限秒数。") }
                coverTime = min(requested, max(0, duration - 1.0 / 60))
                cover = artifact; role = .cover
                inputs.append(Input(id: artifact.id, url: try await library.artifactURL(id: artifact.id), sha256: artifact.sha256, byteCount: artifact.byteCount))
            } else { cover = nil; coverTime = nil; role = .video }
        }
        if cover == nil {
            let assets = try await library.listAssets()
            for id in document.assetIDs.sorted() {
                guard let asset = assets.first(where: { $0.id == id }) else { throw MediaError.notFound }
                inputs.append(Input(id: id, url: try await library.assetURL(id: id), sha256: asset.sha256, byteCount: asset.byteCount))
            }
        }
        // Mapping, parent and child may be edited independently during asynchronous validation.
        guard try await projects.load(id: project.id) == project, try await library.project(id: document.id) == document else { throw MediaError.conflict }
        return Snapshot(project: project, document: document, image: image, video: video, inputs: inputs, role: role, format: format, cover: cover, coverTime: coverTime)
    }

    private func render(_ name: String, _ args: Arguments) async throws -> MediaJSON {
        let frozen = try await snapshot(name, args)
        try await verify(frozen.inputs)
        try await hooks.afterSnapshot?()
        try Task.checkCancellation()
        let folder = directory.appendingPathComponent("Rendering/" + UUID().uuidString, isDirectory: true)
        try MediaFiles.directory(folder)
        let suffix = frozen.role == .video ? "mp4" : frozen.format == .jpeg ? "jpeg" : "png"
        let output = folder.appendingPathComponent("render." + suffix)
        var completedOutput: URL?
        var registered: MediaArtifact?
        var sourceVerified = false
        var preserveOutput = false
        defer { if !preserveOutput { try? FileManager.default.removeItem(at: folder) } }
        do {
            if let recipe = frozen.image {
                _ = try await ImageRenderer().export(sourceURL: frozen.inputs[0].url, recipe: recipe, to: output, format: frozen.format!)
            } else if let coverTime = frozen.coverTime {
                _ = try await VideoRenderer().exportCover(videoURL: frozen.inputs[0].url, time: coverTime, to: output)
            } else {
                let assets = Dictionary(uniqueKeysWithValues: frozen.inputs.map { ($0.id, $0.url) })
                _ = try await VideoRenderer().export(recipe: frozen.video!, assets: assets, to: output, progress: hooks.progress ?? { _ in })
            }
            completedOutput = output
            try await verify(frozen.inputs)
            sourceVerified = true
            try Task.checkCancellation()
            let artifact = try await library.registerArtifact(file: output, project: frozen.document, kind: frozen.role == .video ? .video : .image)
            registered = artifact
            try await agent.storeArtifactRole(projectID: frozen.project.id, artifactID: artifact.id,
                role: frozen.role, projectRevision: frozen.project.revision)
            // From this point, the immutable library copy is the recovery path.
            try await hooks.afterRegistration?(artifact)
            var project = frozen.project
            if !project.artifactIDs.contains(artifact.id) { project.artifactIDs.append(artifact.id) }
            let saved = try await projects.save(project, expectedRevision: frozen.project.revision)
            let path = try await library.artifactURL(id: artifact.id)
            return try await result(frozen, project: saved, artifact: artifact, path: path, attached: true, sourceVerified: true)
        } catch {
            if case AgentServiceError.partialFailure = error { throw error }
            if let artifact = registered {
                let path = try await library.artifactURL(id: artifact.id)
                let receipt = try await result(frozen, project: frozen.project, artifact: artifact, path: path, attached: false, sourceVerified: sourceVerified)
                throw AgentServiceError.partialFailure(message: "成品已完整登记，但创作项目关联未确认，请使用回执中的成品与路径核对，不要重复渲染。\(error.localizedDescription)", result: receipt)
            }
            if let completedOutput {
                preserveOutput = true
                let receipt = try await result(frozen, project: frozen.project, artifact: nil, path: completedOutput, attached: false, sourceVerified: sourceVerified)
                throw AgentServiceError.partialFailure(message: "渲染文件已完成，但素材库登记未完成。文件仍保存在私有目录，请核对 source_verified 后保留或重新登记，不要盲目重渲染。\(error.localizedDescription)", result: receipt)
            }
            throw error
        }
    }

    private func result(_ frozen: Snapshot, project: CreativeProject, artifact: MediaArtifact?, path: URL,
                        attached: Bool, sourceVerified: Bool) async throws -> MediaJSON {
        let current = try? await library.project(id: frozen.document.id)
        var pins: [String: MediaJSON] = [
            "recipe_sha256": .string(AgentMutationJournal.hash(try MediaFiles.encode(frozen.document.recipe))),
            "assets": .array(frozen.cover == nil ? frozen.inputs.map { .object(["asset_id": .string($0.id), "sha256": .string($0.sha256), "byte_count": .number(Double($0.byteCount))]) } : [])
        ]
        if let cover = frozen.cover {
            pins["video_artifact_id"] = .string(cover.id)
            pins["video_artifact"] = .object(["id": .string(cover.id), "sha256": .string(cover.sha256), "byte_count": .number(Double(cover.byteCount))])
        }
        if let time = frozen.coverTime { pins["cover_time"] = .number(time) }
        return .object([
            "project": try MediaJSON(project), "artifact": try artifact.map { try MediaJSON($0) } ?? .null,
            "role": .string(frozen.role.rawValue), "path": .string(path.path), "attached": .bool(attached),
            "source_project_id": .string(frozen.document.id), "source_revision": .number(Double(frozen.document.revision)),
            "project_source_revision": .number(Double(frozen.project.revision)), "source_is_current": .bool(current == frozen.document),
            "current_source_revision": current.map { .number(Double($0.revision)) } ?? .null,
            "source_snapshot": .object(pins), "source_verified": .bool(sourceVerified), "file_complete": .bool(true)
        ])
    }
    private func verify(_ inputs: [Input]) async throws {
        let task = Task.detached(priority: .utility) { for input in inputs { try Self.verifyFile(input) } }
        try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    private nonisolated static func verifyFile(_ input: Input) throws {
        try Task.checkCancellation()
        let fd = open(input.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw MediaError.disk }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true); defer { try? handle.close() }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), before.st_size == input.byteCount,
              input.byteCount > 0, input.byteCount <= MediaLimits.fileBytes else { throw MediaError.invalid("来源文件大小或类型与固定快照不一致。") }
        var hash = SHA256(), total: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            total += Int64(chunk.count); guard total <= input.byteCount else { throw MediaError.conflict }; hash.update(data: chunk)
        }
        guard fstat(fd, &after) == 0, total == input.byteCount, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              hash.finalize().map({ String(format: "%02x", $0) }).joined() == input.sha256 else {
            throw MediaError.invalid("来源文件内容在渲染期间变化或摘要不符；未将结果登记为该修订成品。")
        }
    }
    private struct Arguments: Sendable {
        let values: [String: MediaJSON]
        init(_ values: [String: MediaJSON]) { self.values = values }
        func string(_ key: String) throws -> String {
            guard case .string(let value) = values[key], !value.isEmpty, !value.contains("\0") else { throw AgentServiceError.invalidArguments("参数 \(key) 需要非空字符串。") }; return value
        }
        func optionalString(_ key: String) throws -> String? { values[key] == nil ? nil : try string(key) }
        func revision(_ key: String) throws -> Int {
            guard case .number(let value) = values[key], value.isFinite, value >= 1, value.rounded() == value, value < Double(Int.max) else { throw AgentServiceError.invalidArguments("参数 \(key) 需要准确的正整数修订号。") }; return Int(value)
        }
        func optionalNumber(_ key: String) throws -> Double? {
            guard let raw = values[key] else { return nil }; guard case .number(let value) = raw, value.isFinite else { throw AgentServiceError.invalidArguments("参数 \(key) 需要有限秒数。") }; return value
        }
    }
    private struct RenderLease {
        let descriptor: Int32
        static func acquire(directory: URL) throws -> RenderLease {
            try MediaFiles.directory(directory)
            let descriptor = open(directory.appendingPathComponent(".render.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw MediaError.disk }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                let busy = errno == EWOULDBLOCK || errno == EAGAIN
                close(descriptor)
                if busy { throw AgentServiceError.operationInProgress }; throw MediaError.disk
            }
            return RenderLease(descriptor: descriptor)
        }
        func release() { _ = flock(descriptor, LOCK_UN); close(descriptor) }
    }
}
