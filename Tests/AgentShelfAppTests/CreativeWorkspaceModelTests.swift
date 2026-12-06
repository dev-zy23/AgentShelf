import AppKit
import AVFoundation
import CoreVideo
import ImageIO
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
enum CreativeWorkspaceTestSupport {
    struct Fixture {
        let directory: URL
        let library: MediaLibrary
        let store: CreativeProjectStore
        let publications: PublicationStore
        let workspace: CreativeWorkspaceModel
    }
    static func fixture(in directory: URL) throws -> Fixture {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = MediaLibrary(directory: directory.appendingPathComponent("media"), cacheDirectory: directory.appendingPathComponent("cache"))
        let store = CreativeProjectStore(directory: directory.appendingPathComponent("creative"))
        let publications = PublicationStore(directory: directory.appendingPathComponent("publications"))
        let workspace = CreativeWorkspaceModel(library: library, store: store, image: ImageStudioModel(library: library),
            video: VideoStudioViewModel(library: library), publication: PublicationStudioModel(library: library, store: publications))
        return Fixture(directory: directory, library: library, store: store, publications: publications, workspace: workspace)
    }
    static func png(in directory: URL, name: String, red: CGFloat, blue: CGFloat) throws -> URL {
        let url = directory.appendingPathComponent(name + ".png")
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 640,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(CGColor(red: red, green: 0.2, blue: blue, alpha: 1)); canvas.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil)
        guard CGImageDestinationFinalize(destination) else { throw MediaError.disk }
        return url
    }
    static func movie(in directory: URL, name: String = "片段", red: UInt8 = 70) async throws -> URL {
        let url = directory.appendingPathComponent(name + ".mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64, AVVideoHeightKey: 64, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 100_000]])
        input.expectsMediaDataInRealTime = false
        let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
        guard writer.canAdd(input) else { throw MediaError.invalid("无法建立测试视频轨道。") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MediaError.disk }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<3 {
            var retries = 0
            while !input.isReadyForMoreMediaData, retries < 1_500 {
                try await Task.sleep(for: .milliseconds(1)); retries += 1
            }
            guard input.isReadyForMoreMediaData else { writer.cancelWriting(); throw MediaError.invalid("测试视频编码未就绪。") }
            var optional: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32ARGB, attributes as CFDictionary, &optional) == kCVReturnSuccess,
                  let buffer = optional else { throw MediaError.disk }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<64 { for x in 0..<64 {
                    let offset = y * stride + x * 4
                    bytes[offset] = 255; bytes[offset + 1] = red + UInt8(frame * 20); bytes[offset + 2] = 120; bytes[offset + 3] = 180
                } }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 6)) else { throw writer.error ?? MediaError.disk }
        }
        writer.endSession(atSourceTime: CMTime(value: 3, timescale: 6)); input.markAsFinished()
        await withCheckedContinuation { continuation in writer.finishWriting { continuation.resume() } }
        guard writer.status == .completed else { throw writer.error ?? MediaError.disk }
        return url
    }
}

@MainActor
final class CreativeWorkspaceModelTests: XCTestCase {
    private func setup() throws -> CreativeWorkspaceTestSupport.Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-WorkspaceTests-" + UUID().uuidString)
        let fixture = try CreativeWorkspaceTestSupport.fixture(in: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        addTeardownBlock { try? await fixture.workspace.prepareForTermination() }
        return fixture
    }
    private func images(_ fixture: CreativeWorkspaceTestSupport.Fixture) throws -> [URL] {
        [try CreativeWorkspaceTestSupport.png(in: fixture.directory, name: "第一张", red: 0.8, blue: 0.1),
         try CreativeWorkspaceTestSupport.png(in: fixture.directory, name: "第二张", red: 0.1, blue: 0.8)]
    }

    func testOneMixedImportPreservesOrderAndCreatesPersistentImageVideoAndPublicationLinks() async throws {
        let f = try setup(), pictures = try images(f)
        let movie = try await CreativeWorkspaceTestSupport.movie(in: f.directory, name: "片段一")
        let anotherMovie = try await CreativeWorkspaceTestSupport.movie(in: f.directory, name: "片段二", red: 140)
        await f.workspace.importFiles(pictures + [movie, anotherMovie])
        XCTAssertNil(f.workspace.error)
        let project = try XCTUnwrap(f.workspace.current)
        XCTAssertEqual(project.assetIDs.count, 4)
        XCTAssertEqual(f.workspace.projectAssets.map(\.id), project.assetIDs)
        XCTAssertEqual(f.workspace.projectAssets.map(\.displayName), ["第一张.png", "第二张.png", "片段一.mp4", "片段二.mp4"])
        XCTAssertEqual(f.workspace.images.count, 2); XCTAssertEqual(f.workspace.videos.count, 2)
        XCTAssertEqual(f.workspace.video.recipe.clips.map(\.assetID), f.workspace.videos.map(\.id))
        XCTAssertNotNil(project.videoProjectID); XCTAssertNotNil(project.publicationDraftID)
        XCTAssertEqual(project.imageProjectIDs[f.workspace.selectedImageID ?? ""], f.workspace.image.project?.id)
        let stored = try await f.store.load(id: project.id)
        XCTAssertEqual(stored, project)
        let linkedVideo = try await f.library.project(id: XCTUnwrap(project.videoProjectID))
        let linkedPublication = try await f.publications.load(id: XCTUnwrap(project.publicationDraftID))
        XCTAssertEqual(linkedVideo.id, project.videoProjectID)
        XCTAssertEqual(linkedPublication.id, project.publicationDraftID)
        await f.workspace.importFiles(pictures + [movie, anotherMovie])
        let reimported = try XCTUnwrap(f.workspace.current)
        XCTAssertEqual(reimported.id, project.id); XCTAssertEqual(reimported.assetIDs, project.assetIDs)
        let allAssets = try await f.library.listAssets(), projects = try await f.store.list()
        XCTAssertEqual(allAssets.count, 4); XCTAssertEqual(projects.count, 1)
    }

    func testEachImageKeepsItsOwnSavedRecipeWhenSwitchingBackAndForth() async throws {
        let f = try setup(), pictures = try images(f), originalBytes = try pictures.map { try Data(contentsOf: $0) }
        await f.workspace.importFiles(pictures)
        XCTAssertNil(f.workspace.error)
        let first = try XCTUnwrap(f.workspace.images.first), second = try XCTUnwrap(f.workspace.images.last)
        f.workspace.image.change("第一张精修") { $0.adjustments.exposure = 0.65 }
        await f.workspace.selectImage(second)
        XCTAssertNil(f.workspace.error)
        XCTAssertEqual(f.workspace.image.recipe.adjustments.exposure, 0)
        f.workspace.image.change("第二张精修") { $0.adjustments.exposure = -0.35 }
        await f.workspace.selectImage(first)
        XCTAssertNil(f.workspace.error)
        XCTAssertEqual(f.workspace.image.recipe.adjustments.exposure, 0.65)
        try await f.workspace.flush()
        let creative = try await f.store.load(id: XCTUnwrap(f.workspace.current?.id))
        XCTAssertEqual(creative.imageProjectIDs.count, 2)
        let firstSaved = try await f.library.project(id: XCTUnwrap(creative.imageProjectIDs[first.id]))
        let secondSaved = try await f.library.project(id: XCTUnwrap(creative.imageProjectIDs[second.id]))
        XCTAssertEqual(try firstSaved.decodeRecipe(ImageRecipe.self).adjustments.exposure, 0.65)
        XCTAssertEqual(try secondSaved.decodeRecipe(ImageRecipe.self).adjustments.exposure, -0.35)
        XCTAssertEqual(try pictures.map { try Data(contentsOf: $0) }, originalBytes)
    }

    func testReopeningAWorkspaceRestoresAllAssociationIDsInsteadOfCreatingNewDocuments() async throws {
        let f = try setup(), pictures = try images(f), movie = try await CreativeWorkspaceTestSupport.movie(in: f.directory)
        await f.workspace.importFiles(pictures + [movie])
        await f.workspace.selectImage(try XCTUnwrap(f.workspace.images.last))
        f.workspace.publication.draft?.body = "共享项目的中文文案"
        try await f.workspace.flush()
        let saved = try XCTUnwrap(f.workspace.current)
        let reopened = try CreativeWorkspaceTestSupport.fixture(in: f.directory)
        addTeardownBlock { try? await reopened.workspace.prepareForTermination() }
        await reopened.workspace.start()
        XCTAssertNil(reopened.workspace.error)
        let current = try XCTUnwrap(reopened.workspace.current)
        XCTAssertEqual(current.id, saved.id)
        XCTAssertEqual(current.imageProjectIDs, saved.imageProjectIDs)
        XCTAssertEqual(current.videoProjectID, saved.videoProjectID)
        XCTAssertEqual(current.publicationDraftID, saved.publicationDraftID)
        XCTAssertEqual(reopened.workspace.publication.draft?.body, "共享项目的中文文案")
        XCTAssertEqual(reopened.workspace.video.project?.id, saved.videoProjectID)
    }

    func testSwitchingProjectsRestoresSeparatePublicationTextAndScopedMaterials() async throws {
        let f = try setup(), pictures = try images(f)
        await f.workspace.importFiles([pictures[0]])
        let firstID = try XCTUnwrap(f.workspace.current?.id)
        let firstMaterial = try XCTUnwrap(f.workspace.publication.availableImages.first)
        f.workspace.publication.draft?.body = "第一项目文案"
        f.workspace.publication.draft?.orderedImageIDs = [firstMaterial.id]
        await f.workspace.create()
        await f.workspace.importFiles([pictures[1]])
        let secondID = try XCTUnwrap(f.workspace.current?.id)
        let secondMaterial = try XCTUnwrap(f.workspace.publication.availableImages.first)
        f.workspace.publication.draft?.body = "第二项目文案"
        f.workspace.publication.draft?.orderedImageIDs = [secondMaterial.id]
        await f.workspace.select(firstID)
        XCTAssertNil(f.workspace.error)
        XCTAssertEqual(f.workspace.publication.draft?.body, "第一项目文案")
        XCTAssertEqual(f.workspace.publication.draft?.orderedImageIDs, [firstMaterial.id])
        XCTAssertFalse(f.workspace.publication.availableImages.contains { $0.id == secondMaterial.id })
        await f.workspace.select(secondID)
        XCTAssertEqual(f.workspace.publication.draft?.body, "第二项目文案")
        XCTAssertEqual(f.workspace.publication.draft?.orderedImageIDs, [secondMaterial.id])
        XCTAssertFalse(f.workspace.publication.availableImages.contains { $0.id == firstMaterial.id })
    }

    func testAnAgentConflictForkUpdatesTheCreativeLinkAndPublicationScopeWithoutChangingOriginals() async throws {
        let f = try setup(), pictures = try images(f), sourceBytes = try Data(contentsOf: pictures[0])
        await f.workspace.importFiles([pictures[0]])
        let assetID = try XCTUnwrap(f.workspace.selectedImageID), original = try XCTUnwrap(f.workspace.image.project)
        var agent = try await f.library.project(id: original.id), recipe = try agent.decodeRecipe(ImageRecipe.self)
        recipe.adjustments.exposure = 0.1; try agent.setRecipe(recipe)
        _ = try await f.library.saveProject(agent, expectedRevision: agent.revision)
        f.workspace.image.change("人工精修") { $0.adjustments.exposure = 0.8 }
        try await f.workspace.flush()
        let manual = try XCTUnwrap(f.workspace.image.project), creative = try await f.store.load(id: XCTUnwrap(f.workspace.current?.id))
        XCTAssertNotEqual(manual.id, original.id)
        XCTAssertEqual(creative.imageProjectIDs[assetID], manual.id)
        XCTAssertTrue(f.workspace.publication.artifactScope?.contains(manual.id) == true)
        let retainedAgent = try await f.library.project(id: original.id)
        XCTAssertEqual(try retainedAgent.decodeRecipe(ImageRecipe.self).adjustments.exposure, 0.1)
        XCTAssertEqual(try manual.decodeRecipe(ImageRecipe.self).adjustments.exposure, 0.8)
        XCTAssertEqual(try Data(contentsOf: pictures[0]), sourceBytes)
        let imported = try await f.library.assetURL(id: assetID)
        XCTAssertEqual(try Data(contentsOf: imported), sourceBytes)
    }

    func testInvalidTargetImageAssociationAndRecipeKeepTheCurrentProjectAndEditorsUnchanged() async throws {
        let f = try setup(), pictures = try images(f)
        await f.workspace.importFiles([pictures[0]])
        let first = try XCTUnwrap(f.workspace.current), firstAssetID = try XCTUnwrap(f.workspace.selectedImageID)
        let firstImageID = try XCTUnwrap(f.workspace.image.project?.id)
        f.workspace.publication.draft?.body = "A 项目的原文，不应被 B 的失败切换替换"
        await f.workspace.create()
        await f.workspace.importFiles([pictures[1]])
        XCTAssertNil(f.workspace.error)
        let second = try XCTUnwrap(f.workspace.current), secondAssetID = try XCTUnwrap(f.workspace.selectedImageID)
        let secondImageID = try XCTUnwrap(f.workspace.image.project?.id)
        await f.workspace.select(first.id)
        XCTAssertNil(f.workspace.error)
        let original = try XCTUnwrap(f.workspace.current), originalRecipe = f.workspace.image.recipe
        let publicationID = try XCTUnwrap(f.workspace.publication.draft?.id)
        var invalidMapping = try await f.store.load(id: second.id)
        invalidMapping.imageProjectIDs[secondAssetID] = firstImageID
        _ = try await f.store.save(invalidMapping, expectedRevision: invalidMapping.revision)
        await f.workspace.select(second.id)
        XCTAssertNotNil(f.workspace.error, "A UUID-valid image project for another asset must be rejected")
        XCTAssertEqual(f.workspace.current, original)
        XCTAssertEqual(f.workspace.selectedImageID, firstAssetID)
        XCTAssertEqual(f.workspace.image.project?.id, firstImageID)
        XCTAssertEqual(f.workspace.image.recipe, originalRecipe)
        XCTAssertEqual(f.workspace.publication.draft?.id, publicationID)
        XCTAssertEqual(f.workspace.publication.draft?.body, "A 项目的原文，不应被 B 的失败切换替换")
        XCTAssertFalse(f.workspace.busy)

        var repairedMapping = try await f.store.load(id: second.id)
        repairedMapping.imageProjectIDs[secondAssetID] = secondImageID
        _ = try await f.store.save(repairedMapping, expectedRevision: repairedMapping.revision)
        var invalidRecipe = try await f.library.project(id: secondImageID)
        invalidRecipe.recipe = .object(["version": .number(1)])
        _ = try await f.library.saveProject(invalidRecipe, expectedRevision: invalidRecipe.revision)
        f.workspace.error = nil
        await f.workspace.select(second.id)
        XCTAssertNotNil(f.workspace.error, "An unreadable target recipe must fail before changing the active project")
        XCTAssertEqual(f.workspace.current, original)
        XCTAssertEqual(f.workspace.selectedImageID, firstAssetID)
        XCTAssertEqual(f.workspace.image.project?.id, firstImageID)
        XCTAssertEqual(f.workspace.image.recipe, originalRecipe)
        XCTAssertEqual(f.workspace.publication.draft?.id, publicationID)
        XCTAssertEqual(f.workspace.publication.draft?.body, "A 项目的原文，不应被 B 的失败切换替换")
        XCTAssertFalse(f.workspace.busy)
    }
}
