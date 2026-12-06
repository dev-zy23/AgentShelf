import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import AgentShelfMedia

final class MediaRenderAgentServiceTests: XCTestCase {
    func testImageRenderCreatesReadablePNGAndJPEGWithProvenanceAndPreservesDraftAndOriginal() async throws {
        let f = try fixture(), prepared = try await imageProject(f)
        let before = try Data(contentsOf: prepared.original)
        let draft = try await f.publications.load(id: XCTUnwrap(prepared.project.publicationDraftID))
        let first = try await f.service().invoke("render_image", arguments: imageArguments(prepared))
        let artifact = try decoded("artifact", first, MediaArtifact.self)
        let linked = try decoded("project", first, CreativeProject.self)
        let file = try path(first)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 8); XCTAssertEqual(image.height, 12)
        XCTAssertEqual(artifact.kind, .image); XCTAssertEqual(artifact.projectID, prepared.document.id)
        XCTAssertEqual(artifact.projectRevision, prepared.document.revision)
        XCTAssertEqual(linked.artifactIDs, [artifact.id]); XCTAssertEqual(linked.revision, prepared.project.revision + 1)
        XCTAssertEqual(first["attached"], .bool(true)); XCTAssertEqual(first["source_is_current"], .bool(true))
        XCTAssertEqual(first["source_revision"], .number(1)); XCTAssertEqual(first["source_verified"], .bool(true))
        XCTAssertEqual(first["source_snapshot"]?["assets"]?.array?.first?["sha256"], .string(prepared.asset.sha256))
        let next = Prepared(project: linked, document: prepared.document, asset: prepared.asset, original: prepared.original)
        let jpeg = try await f.service().invoke("render_image", arguments: imageArguments(next, format: "jpeg"))
        let jpegSource = try XCTUnwrap(CGImageSourceCreateWithURL(try path(jpeg) as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(jpegSource) as String?, "public.jpeg")
        let currentDraft = try await f.publications.load(id: draft.id)
        XCTAssertEqual(currentDraft, draft); XCTAssertEqual(try Data(contentsOf: prepared.original), before)
        let currentDocument = try await f.library.project(id: prepared.document.id)
        XCTAssertEqual(currentDocument, prepared.document)
    }

    func testVideoAndCoverRenderAreReadableAndPinTheExactTimelineAndArtifact() async throws {
        let f = try fixture(), prepared = try await videoProject(f)
        let before = try Data(contentsOf: prepared.original)
        let rendered = try await f.service().invoke("render_video", arguments: videoArguments(prepared))
        let movieArtifact = try decoded("artifact", rendered, MediaArtifact.self)
        let project = try decoded("project", rendered, CreativeProject.self)
        let output = try path(rendered)
        let video = AVURLAsset(url: output)
        let playable = try await video.load(.isPlayable), duration = try await video.load(.duration).seconds
        XCTAssertTrue(playable); XCTAssertEqual(duration, 0.3, accuracy: 0.07)
        XCTAssertEqual(movieArtifact.projectID, prepared.document.id); XCTAssertEqual(movieArtifact.projectRevision, 1)
        var coverArguments: [String: MediaJSON] = ["project_id": .string(project.id), "expected_revision": .number(Double(project.revision)),
            "video_revision": .number(1), "video_artifact_id": .string(movieArtifact.id), "time": .number(0.1)]
        coverArguments["idempotency_key"] = .string("cover-first")
        let cover = try await f.service().invoke("render_video_cover", arguments: .object(coverArguments))
        let coverArtifact = try decoded("artifact", cover, MediaArtifact.self)
        XCTAssertEqual(cover["role"], .string("cover")); XCTAssertEqual(coverArtifact.kind, .image)
        XCTAssertEqual(coverArtifact.projectID, prepared.document.id); XCTAssertEqual(coverArtifact.projectRevision, 1)
        XCTAssertEqual(cover["source_snapshot"]?["video_artifact_id"], .string(movieArtifact.id))
        XCTAssertEqual(cover["source_snapshot"]?["video_artifact"]?["sha256"], .string(movieArtifact.sha256))
        let image = try XCTUnwrap(CGImageSourceCreateWithURL(try path(cover) as CFURL, nil))
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(image, 0, nil))
        let roles = CreativeAgentService(library: f.library, projects: f.projects, publications: f.publications, directory: f.agentDirectory)
        let role = try await roles.artifactRole(projectID: project.id, artifactID: coverArtifact.id)
        XCTAssertEqual(role, .cover)
        XCTAssertEqual(try Data(contentsOf: prepared.original), before)
    }

    func testIdempotencyReplaysAcrossInstancesWithoutRerenderOrDuplicateArtifact() async throws {
        let f = try fixture(), prepared = try await imageProject(f)
        let arguments = imageArguments(prepared, key: "render-once")
        let first = try await f.service().invoke("render_image", arguments: arguments)
        let replay = try await f.service().invoke("render_image", arguments: arguments)
        XCTAssertEqual(replay, first)
        do {
            _ = try await f.service().invoke("render_image", arguments: imageArguments(prepared, format: "jpeg", key: "render-once"))
            XCTFail("Changed input cannot reuse a receipt")
        } catch { XCTAssertEqual(error as? AgentServiceError, .idempotencyConflict) }
        let artifacts = try await f.library.listArtifacts()
        XCTAssertEqual(artifacts.count, 1)
    }

    func testHeavyLeaseRejectsConcurrentServiceWithoutReservingItsIdempotencyKey() async throws {
        let f = try fixture(), prepared = try await imageProject(f), pause = Pause()
        let firstService = f.service(hooks: .init(afterSnapshot: { try await pause.wait() }))
        let task = Task { try await firstService.invoke("render_image", arguments: imageArguments(prepared, key: "running")) }
        do {
            try await wait { await pause.entered }
            do {
                _ = try await f.service().invoke("render_image", arguments: imageArguments(prepared, key: "busy-retry"))
                XCTFail("Another service cannot render concurrently")
            } catch { XCTAssertEqual(error as? AgentServiceError, .operationInProgress) }
            let claim = f.agentDirectory.appendingPathComponent("MetadataOperations/" + AgentMutationJournal.hash(Data("busy-retry".utf8)) + ".json")
            XCTAssertFalse(FileManager.default.fileExists(atPath: claim.path))
            await pause.release()
            _ = try await task.value
        } catch { task.cancel(); await pause.release(); _ = try? await task.value; throw error }
    }

    func testChildChangesDuringRenderPreserveOldRecipeAndHonestSourceRevision() async throws {
        let f = try fixture(), prepared = try await imageProject(f)
        let service = f.service(hooks: .init(afterSnapshot: {
            var changed = prepared.document
            var recipe = try changed.decodeRecipe(ImageRecipe.self); recipe.crop = nil; recipe.quarterTurns = 0
            try changed.setRecipe(recipe)
            _ = try await f.library.saveProject(changed, expectedRevision: changed.revision)
        }))
        let result = try await service.invoke("render_image", arguments: imageArguments(prepared))
        let artifact = try decoded("artifact", result, MediaArtifact.self)
        XCTAssertEqual(artifact.projectRevision, prepared.document.revision)
        XCTAssertEqual(artifact.width, 8); XCTAssertEqual(artifact.height, 12)
        XCTAssertEqual(result["source_is_current"], .bool(false)); XCTAssertEqual(result["current_source_revision"], .number(2))
        XCTAssertEqual(result["source_revision"], .number(1)); XCTAssertEqual(result["attached"], .bool(true))
    }

    func testRootCASConflictPreservesRegisteredArtifactAndCachedPartialReceipt() async throws {
        let f = try fixture(), prepared = try await imageProject(f)
        let service = f.service(hooks: .init(afterRegistration: { _ in
            var changed = prepared.project; changed.title = "并发手工修改"
            _ = try await f.projects.save(changed, expectedRevision: changed.revision)
        }))
        let arguments = imageArguments(prepared, key: "conflict-receipt")
        var initial: MediaJSON?
        do { _ = try await service.invoke("render_image", arguments: arguments); XCTFail("Root CAS must fail") }
        catch {
            let failure = AgentFailure(error)
            XCTAssertEqual(failure.code, "partial_failure"); initial = try XCTUnwrap(failure.result)
        }
        let receipt = try XCTUnwrap(initial)
        let artifact = try decoded("artifact", receipt, MediaArtifact.self)
        XCTAssertEqual(receipt["attached"], .bool(false)); XCTAssertTrue(FileManager.default.fileExists(atPath: try path(receipt).path))
        XCTAssertEqual(artifact.projectRevision, 1)
        do { _ = try await f.service().invoke("render_image", arguments: arguments); XCTFail("Replay must preserve partial failure") }
        catch { XCTAssertEqual(AgentFailure(error).result, receipt) }
        let artifacts = try await f.library.listArtifacts(), current = try await f.projects.load(id: prepared.project.id)
        XCTAssertEqual(artifacts.map(\.id), [artifact.id]); XCTAssertEqual(current.title, "并发手工修改")
        XCTAssertTrue(current.artifactIDs.isEmpty)
    }

    func testCancellationBeforeRendererLeavesNoPartialOutputAndReleasesTheLease() async throws {
        let f = try fixture(), prepared = try await videoProject(f), pause = Pause()
        let service = f.service(hooks: .init(afterSnapshot: { try await pause.wait() }))
        let task = Task { try await service.invoke("render_video", arguments: videoArguments(prepared)) }
        try await wait { await pause.entered }
        task.cancel(); await pause.release()
        do { _ = try await task.value; XCTFail("Cancellation must stop rendering") }
        catch { XCTAssertTrue(error is CancellationError) }
        let artifacts = try await f.library.listArtifacts()
        XCTAssertTrue(artifacts.isEmpty)
        let folders = try FileManager.default.contentsOfDirectory(at: f.agentDirectory.appendingPathComponent("Rendering"), includingPropertiesForKeys: nil)
        XCTAssertEqual(folders.map(\.lastPathComponent), [".render.lock"])
        let rendered = try await f.service().invoke("render_video", arguments: videoArguments(prepared))
        XCTAssertEqual(rendered["attached"], .bool(true))
    }

    func testCancellationAfterRegistrationReturnsRecoverableArtifactRatherThanDiscardingIt() async throws {
        let f = try fixture(), prepared = try await imageProject(f)
        let service = f.service(hooks: .init(afterRegistration: { _ in withUnsafeCurrentTask { $0?.cancel() } }))
        let task = Task { try await service.invoke("render_image", arguments: imageArguments(prepared, key: "cancel-after-registration")) }
        do { _ = try await task.value; XCTFail("Cancelled association must return a receipt") }
        catch {
            let failure = AgentFailure(error)
            XCTAssertEqual(failure.code, "partial_failure")
            let receipt = try XCTUnwrap(failure.result)
            XCTAssertEqual(receipt["attached"], .bool(false)); XCTAssertEqual(receipt["source_verified"], .bool(true))
            XCTAssertNotNil(receipt["artifact"])
            XCTAssertTrue(FileManager.default.fileExists(atPath: try path(receipt).path))
        }
        let artifacts = try await f.library.listArtifacts(), current = try await f.projects.load(id: prepared.project.id)
        XCTAssertEqual(artifacts.count, 1); XCTAssertTrue(current.artifactIDs.isEmpty)
    }

    func testInvalidScopeRevisionCoverAndOutputPathAreRejectedWithoutRendering() async throws {
        let f = try fixture(), prepared = try await videoProject(f)
        let unrendered = try await f.library.artifact(fromAssetID: prepared.asset.id)
        let invalid: [(String, MediaJSON)] = [
            ("render_video", .object(["project_id": .string(prepared.project.id), "expected_revision": .number(2), "video_revision": .number(1)])),
            ("render_video", .object(["project_id": .string(prepared.project.id), "expected_revision": .number(1), "video_revision": .number(2)])),
            ("render_video", .object(["project_id": .string(prepared.project.id), "expected_revision": .number(1), "video_revision": .number(1), "output": .string(prepared.original.path)])),
            ("render_video_cover", .object(["project_id": .string(prepared.project.id), "expected_revision": .number(1), "video_revision": .number(1), "video_artifact_id": .string(unrendered.id)]))
        ]
        for (tool, arguments) in invalid {
            do { _ = try await f.service().invoke(tool, arguments: arguments); XCTFail("Invalid request must fail before rendering") }
            catch { XCTAssertTrue(["conflict", "invalid_arguments"].contains(AgentFailure(error).code)) }
        }
        let all = try await f.library.listArtifacts()
        XCTAssertEqual(all.map(\.id), [unrendered.id])
        let current = try await f.projects.load(id: prepared.project.id)
        XCTAssertEqual(current, prepared.project)
    }

    private struct Fixture: Sendable {
        let directory: URL
        let library: MediaLibrary
        let projects: CreativeProjectStore
        let publications: PublicationStore
        var agentDirectory: URL { directory.appendingPathComponent("Agent") }
        func service(hooks: MediaRenderAgentService.Hooks? = nil) -> MediaRenderAgentService {
            if let hooks { return MediaRenderAgentService(library: library, projects: projects, publications: publications, directory: agentDirectory, hooks: hooks) }
            return MediaRenderAgentService(library: library, projects: projects, publications: publications, directory: agentDirectory)
        }
    }
    private struct Prepared: Sendable {
        let project: CreativeProject
        let document: MediaProject
        let asset: MediaAsset
        let original: URL
    }
    private func fixture() throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-AgentRender-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return Fixture(directory: directory,
            library: MediaLibrary(directory: directory.appendingPathComponent("Library"), cacheDirectory: directory.appendingPathComponent("Cache")),
            projects: CreativeProjectStore(directory: directory.appendingPathComponent("Projects")),
            publications: PublicationStore(directory: directory.appendingPathComponent("Drafts")))
    }
    private func imageProject(_ f: Fixture) async throws -> Prepared {
        let file = f.directory.appendingPathComponent("original.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.6, green: 0.3, blue: 0.8, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil); XCTAssertTrue(CGImageDestinationFinalize(destination))
        let asset = try await f.library.importAsset(from: file)
        var recipe = ImageRecipe(); recipe.crop = MediaRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5); recipe.quarterTurns = 1
        let document = try await f.library.createProject(title: "图片配方", kind: .image, assetIDs: [asset.id], recipe: recipe)
        let draft = try await f.publications.create(title: "原草稿", body: "不自动换图")
        let project = try await f.projects.createPrepared(CreativeProject(title: "图片创作", assetIDs: [asset.id], imageProjectIDs: [asset.id: document.id], publicationDraftID: draft.id))
        return Prepared(project: project, document: document, asset: asset, original: file)
    }
    private func videoProject(_ f: Fixture) async throws -> Prepared {
        let file = f.directory.appendingPathComponent("original.mov")
        let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        writer.add(input); guard writer.startWriting() else { throw MediaError.disk }; writer.startSession(atSourceTime: .zero)
        for index in 0..<8 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !input.isReadyForMoreMediaData, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            guard input.isReadyForMoreMediaData else { throw MediaError.disk }
            var raw: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA, nil, &raw) == kCVReturnSuccess else { throw MediaError.disk }
            let buffer = try XCTUnwrap(raw); CVPixelBufferLockBaseAddress(buffer, [])
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<120 { for x in 0..<160 {
                let offset = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
                bytes[offset] = 80; bytes[offset + 1] = 130; bytes[offset + 2] = 210; bytes[offset + 3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adapter.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 20)))
        }
        input.markAsFinished(); await writer.finishWriting(); XCTAssertEqual(writer.status, .completed)
        let asset = try await f.library.importAsset(from: file)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: asset.id, trimEnd: 0.3)], width: 160, height: 120, frameRate: 20, coverTime: 0.1)
        let document = try await f.library.createProject(title: "时间线", kind: .video, assetIDs: [asset.id], recipe: recipe)
        let project = try await f.projects.createPrepared(CreativeProject(title: "视频创作", assetIDs: [asset.id], videoProjectID: document.id))
        return Prepared(project: project, document: document, asset: asset, original: file)
    }
    private func imageArguments(_ prepared: Prepared, format: String = "png", key: String? = nil) -> MediaJSON {
        var result: [String: MediaJSON] = ["project_id": .string(prepared.project.id), "expected_revision": .number(Double(prepared.project.revision)),
            "asset_id": .string(prepared.asset.id), "image_revision": .number(Double(prepared.document.revision)), "format": .string(format)]
        if let key { result["idempotency_key"] = .string(key) }; return .object(result)
    }
    private func videoArguments(_ prepared: Prepared) -> MediaJSON {
        .object(["project_id": .string(prepared.project.id), "expected_revision": .number(Double(prepared.project.revision)), "video_revision": .number(Double(prepared.document.revision))])
    }
    private func decoded<T: Decodable>(_ key: String, _ json: MediaJSON, _ type: T.Type) throws -> T { try XCTUnwrap(json[key]).decode(type) }
    private func path(_ json: MediaJSON) throws -> URL {
        guard case .string(let value) = json["path"] else { throw MediaError.disk }; return URL(fileURLWithPath: value)
    }
    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw MediaError.invalid("Render fixture did not reach the requested phase") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

private actor Pause {
    var entered = false
    private var released = false
    func wait() async throws {
        entered = true
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !released {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw MediaError.invalid("Render phase barrier expired") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    func release() { released = true }
}

private extension MediaJSON {
    subscript(_ key: String) -> MediaJSON? { if case .object(let value) = self { return value[key] }; return nil }
    var array: [MediaJSON]? { if case .array(let values) = self { return values }; return nil }
}
