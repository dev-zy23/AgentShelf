import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import AgentShelfCLI
import AgentShelfMedia

final class VideoAssociationCommandTests: XCTestCase {
    func testProjectFlagsMustBePairedAndOnlyUsedForCreate() async throws {
        let f = try fixture()
        let id = UUID().uuidString
        for arguments in [
            ["create", "--asset", id, "--project", id],
            ["create", "--asset", id, "--project-revision", "1"],
            ["create", "--asset", id, "--project", id, "--project-revision", "0"],
            ["assets", "--project", id, "--project-revision", "1"]
        ] {
            do { try await f.run(arguments); XCTFail("Invalid association flags must fail before creating documents") }
            catch { XCTAssertEqual(AgentFailure(error).code, "invalid_arguments") }
        }
        let documents = try await f.library.listProjects()
        XCTAssertTrue(documents.isEmpty)
    }

    func testStandaloneCreateKeepsExistingJSONShapeAndDoesNotAttachToWorkspace() async throws {
        let f = try fixture()
        let source = try await movie(f.directory, name: "standalone")
        let original = try Data(contentsOf: source)
        let asset = try await f.library.importAsset(from: source)
        let parent = try await f.projects.create(title: "独立文档的原件", assetIDs: [asset.id])
        let output = Output()
        try await f.run(["create", "--asset", asset.id, "--title", "旧接口视频", "--json"], output: output)
        let document = try JSONDecoder().decode(MediaProject.self, from: output.data())
        XCTAssertEqual(document.kind, .video); XCTAssertEqual(document.title, "旧接口视频")
        XCTAssertEqual(try document.decodeRecipe(VideoRecipe.self).clips.map(\.assetID), [asset.id])
        let current = try await f.projects.load(id: parent.id)
        XCTAssertNil(current.videoProjectID); XCTAssertEqual(current.revision, parent.revision)
        let raw = try JSONDecoder().decode(MediaJSON.self, from: output.data())
        XCTAssertNil(raw["project"]); XCTAssertNil(raw["attached"])
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testCreateAssociatesCustomMulticlipRecipeThroughSharedGatewayAndRecordsUsage() async throws {
        let f = try fixture()
        let firstURL = try await movie(f.directory, name: "first", green: 40)
        let secondURL = try await movie(f.directory, name: "second", green: 210)
        let original = try Data(contentsOf: firstURL)
        let first = try await f.library.importAsset(from: firstURL)
        let second = try await f.library.importAsset(from: secondURL)
        let audio = try await f.library.importAsset(from: wave(f.directory))
        let parent = try await f.projects.create(title: "导入后剪辑", assetIDs: [first.id, second.id, audio.id])
        let recipe = VideoRecipe(clips: [VideoClip(assetID: second.id, trimEnd: 0.2), VideoClip(assetID: first.id, trimEnd: 0.2, speed: 2)],
            audioClips: [VideoAudioClip(assetID: audio.id, start: 0.05, trimEnd: 0.2, volume: 0.25)],
            texts: [VideoTextOverlay(text: "中文片头", end: 0.2)], width: 160, height: 120, frameRate: 20)
        let file = f.directory.appendingPathComponent("recipe.json")
        try JSONEncoder().encode(recipe).write(to: file)
        let output = Output()
        try await f.run(["create", "--asset", first.id, "--project", parent.id, "--project-revision", String(parent.revision), "--file", file.path, "--json"], output: output)
        let response = try JSONDecoder().decode(MediaJSON.self, from: output.data())
        let linked = try XCTUnwrap(response["project"]).decode(CreativeProject.self)
        let document = try XCTUnwrap(response["video_project"]).decode(MediaProject.self)
        XCTAssertEqual(response["attached"], .bool(true))
        XCTAssertEqual(response["created"], .bool(true))
        XCTAssertEqual(linked.videoProjectID, document.id); XCTAssertEqual(linked.revision, parent.revision + 1)
        XCTAssertEqual(try document.decodeRecipe(VideoRecipe.self), recipe)
        XCTAssertEqual(Set(document.assetIDs), Set(parent.assetIDs))
        let current = try await f.projects.load(id: parent.id)
        XCTAssertEqual(current, linked)
        let usage = try await f.usage.snapshot(tools: AgentGateway.tools().map(\.name))
        let calls = try XCTUnwrap(usage.tools.first { $0.name == "attach_video_project" })
        XCTAssertEqual(calls.calls, 1); XCTAssertEqual(calls.succeeded, 1)
        XCTAssertEqual(calls.transports.first?.transport, "cli")
        XCTAssertEqual(try Data(contentsOf: firstURL), original)
    }

    func testPreflightProtectsRevisionScopeTypesAndExistingTimelineWithoutCreatingDocuments() async throws {
        let f = try fixture()
        let source = try await movie(f.directory, name: "scoped")
        let video = try await f.library.importAsset(from: source)
        let image = try await f.library.importAsset(from: png(f.directory))
        var parent = try await f.projects.create(title: "原件范围", assetIDs: [video.id])
        func arguments(_ asset: String, revision: Int? = nil, file: URL? = nil) -> [String] {
            var result = ["create", "--asset", asset, "--project", parent.id, "--project-revision", String(revision ?? parent.revision)]
            if let file { result += ["--file", file.path] }; return result
        }
        let foreignParent = try await f.projects.create(title: "无此原件")
        do {
            try await f.run(["create", "--asset", video.id, "--project", foreignParent.id, "--project-revision", "1"])
            XCTFail("Out-of-project source must not create a document")
        } catch { XCTAssertEqual(AgentFailure(error).code, "invalid_arguments") }
        do { try await f.run(arguments(video.id, revision: parent.revision + 1)); XCTFail("Stale revision must fail") }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }
        do { try await f.run(arguments(image.id)); XCTFail("Images cannot become video timelines") }
        catch { XCTAssertEqual(AgentFailure(error).code, "unsupported") }
        let recipeFile = f.directory.appendingPathComponent("outside.json")
        try JSONEncoder().encode(VideoRecipe(clips: [VideoClip(assetID: image.id)])).write(to: recipeFile)
        do { try await f.run(arguments(video.id, file: recipeFile)); XCTFail("Recipe source must be in scope") }
        catch { XCTAssertEqual(AgentFailure(error).code, "invalid_arguments") }
        parent.assetIDs.append(image.id)
        parent = try await f.projects.save(parent, expectedRevision: parent.revision)
        do { try await f.run(arguments(video.id, file: recipeFile)); XCTFail("Images cannot be clip sources even when in scope") }
        catch { XCTAssertEqual(AgentFailure(error).code, "invalid_arguments") }
        let empty = try await f.library.listProjects()
        XCTAssertTrue(empty.isEmpty)
        let existing = try await f.library.createProject(title: "已有剪辑", kind: .video, assetIDs: [video.id], recipe: VideoRecipe(clips: [VideoClip(assetID: video.id)]))
        parent.videoProjectID = existing.id
        parent = try await f.projects.save(parent, expectedRevision: parent.revision)
        do { try await f.run(arguments(video.id)); XCTFail("Existing timeline must be preserved") }
        catch { XCTAssertEqual(AgentFailure(error).code, "invalid_arguments") }
        let after = try await f.library.listProjects(), current = try await f.projects.load(id: parent.id)
        XCTAssertEqual(after.map(\.id), [existing.id]); XCTAssertEqual(current, parent)
    }

    func testAssociationFailurePreservesCreatedDocumentAndRecoverableReceipt() async throws {
        let f = try fixture()
        let source = try await movie(f.directory, name: "recoverable")
        let asset = try await f.library.importAsset(from: source)
        let parent = try await f.projects.create(title: "关联失败保留剪辑", assetIDs: [asset.id])
        // Simulates the parent becoming unavailable between the read and the shared attach operation.
        let unavailable = CreativeProjectStore(directory: f.directory.appendingPathComponent("UnavailableProjects"))
        let service = CreativeAgentService(library: f.library, projects: unavailable, publications: f.publications, directory: f.directory.appendingPathComponent("Agent"))
        let gateway = AgentGateway(service: service, usage: f.usage)
        do {
            try await f.run(["create", "--asset", asset.id, "--project", parent.id, "--project-revision", "1"], gateway: gateway)
            XCTFail("Association should fail after the independent document exists")
        } catch {
            let failure = AgentFailure(error)
            XCTAssertEqual(failure.code, "partial_failure")
            let result = try XCTUnwrap(failure.result)
            XCTAssertEqual(result["attached"], .bool(false))
            let document = try XCTUnwrap(result["video_project"]).decode(MediaProject.self)
            XCTAssertTrue(failure.message.contains(document.id))
            let saved = try await f.library.project(id: document.id)
            XCTAssertEqual(saved, document)
        }
        let current = try await f.projects.load(id: parent.id)
        XCTAssertEqual(current, parent)
        let documents = try await f.library.listProjects()
        XCTAssertEqual(documents.count, 1)
        let usage = try await f.usage.snapshot(tools: ["attach_video_project"])
        XCTAssertEqual(usage.tools.first?.failed, 1)
    }

    private struct Fixture {
        let directory: URL
        let library: MediaLibrary
        let projects: CreativeProjectStore
        let publications: PublicationStore
        let usage: AgentUsageStore
        let gateway: AgentGateway
        func run(_ arguments: [String], output: Output = Output(), gateway custom: AgentGateway? = nil) async throws {
            try await MediaCommands.run(arguments, library: library, projects: projects, gateway: custom ?? gateway, output: { output.receive($0) })
        }
    }
    private func fixture() throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-VideoCommand-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary(directory: directory.appendingPathComponent("Library"), cacheDirectory: directory.appendingPathComponent("Cache"))
        let projects = CreativeProjectStore(directory: directory.appendingPathComponent("Projects"))
        let publications = PublicationStore(directory: directory.appendingPathComponent("Publications"))
        let usage = AgentUsageStore(directory: directory.appendingPathComponent("Usage"))
        let journal = directory.appendingPathComponent("Agent")
        let service = CreativeAgentService(library: library, projects: projects, publications: publications, directory: journal)
        let exchange = AgentExchangeService(library: library, projects: projects, publications: publications, directory: journal)
        return Fixture(directory: directory, library: library, projects: projects, publications: publications, usage: usage,
            gateway: AgentGateway(service: service, exchange: exchange, usage: usage))
    }
    private func movie(_ directory: URL, name: String, green: UInt8 = 100) async throws -> URL {
        let file = directory.appendingPathComponent(name + ".mov")
        let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        writer.add(input); XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        for index in 0..<8 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !input.isReadyForMoreMediaData, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            guard input.isReadyForMoreMediaData else { throw MediaError.invalid("Fixture encoder did not accept a frame") }
            var raw: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA, nil, &raw), kCVReturnSuccess)
            let buffer = try XCTUnwrap(raw); CVPixelBufferLockBaseAddress(buffer, [])
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            for y in 0..<120 { for x in 0..<160 {
                let offset = y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
                bytes[offset] = 70; bytes[offset + 1] = green; bytes[offset + 2] = 130; bytes[offset + 3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adapter.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 20)))
        }
        input.markAsFinished(); await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return file
    }
    private func wave(_ directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("music.wav")
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func u32(_ value: UInt32) { var n = value.littleEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
        func u16(_ value: UInt16) { var n = value.littleEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) } }
        text("RIFF"); u32(32_036); text("WAVEfmt "); u32(16); u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16); text("data"); u32(32_000)
        data.append(Data(repeating: 0, count: 32_000)); try data.write(to: url); return url
    }
    private func png(_ directory: URL) throws -> URL {
        let file = directory.appendingPathComponent("image.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination)); return file
    }
}

private final class Output: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Data?
    func receive(_ value: Data) { lock.lock(); defer { lock.unlock() }; bytes = value }
    func data() throws -> Data { lock.lock(); defer { lock.unlock() }; return try XCTUnwrap(bytes) }
}

private extension MediaJSON {
    subscript(_ name: String) -> MediaJSON? { if case .object(let value) = self { return value[name] }; return nil }
}
