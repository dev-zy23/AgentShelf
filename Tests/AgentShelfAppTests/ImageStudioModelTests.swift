import Combine
import CoreGraphics
import ImageIO
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class ImageStudioModelTests: XCTestCase {
    private func setup() async throws -> (MediaLibrary, ImageStudioModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-ImageStudioTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("原图.png")
        let canvas = try XCTUnwrap(CGContext(data: nil, width: 160, height: 100, bitsPerComponent: 8, bytesPerRow: 640,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(CGColor(gray: 0.4, alpha: 1)); canvas.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), nil); XCTAssertTrue(CGImageDestinationFinalize(destination))
        let library = MediaLibrary(directory: root.appendingPathComponent("library"), cacheDirectory: root.appendingPathComponent("cache"))
        let asset = try await library.importAsset(from: source)
        let model = ImageStudioModel(library: library)
        await model.newProject(asset: asset)
        XCTAssertNotNil(model.project)
        return (library, model, source)
    }

    func testTerminationFlushesDebouncedEditsWithoutChangingTheOriginal() async throws {
        let (library, model, source) = try await setup(), before = try Data(contentsOf: source)
        model.change("曝光") { $0.adjustments.exposure = 0.7 }
        try await model.prepareForTermination()
        let project = try await library.project(id: XCTUnwrap(model.project?.id))
        XCTAssertEqual(try project.decodeRecipe(ImageRecipe.self).adjustments.exposure, 0.7)
        XCTAssertGreaterThan(project.revision, 1)
        XCTAssertEqual(try Data(contentsOf: source), before)
    }

    func testConcurrentAgentEditPreservesBothTheAgentProjectAndAManualFork() async throws {
        let (library, model, _) = try await setup()
        let original = try XCTUnwrap(model.project)
        var agent = try await library.project(id: original.id)
        var recipe = try agent.decodeRecipe(ImageRecipe.self); recipe.adjustments.exposure = 0.1
        try agent.setRecipe(recipe)
        _ = try await library.saveProject(agent, expectedRevision: agent.revision)
        model.change("手工曝光") { $0.adjustments.exposure = 0.8 }
        try await model.prepareForTermination()
        let retainedAgent = try await library.project(id: original.id)
        let manual = try await library.project(id: XCTUnwrap(model.project?.id))
        XCTAssertNotEqual(manual.id, original.id)
        XCTAssertEqual(try retainedAgent.decodeRecipe(ImageRecipe.self).adjustments.exposure, 0.1)
        XCTAssertEqual(try manual.decodeRecipe(ImageRecipe.self).adjustments.exposure, 0.8)
        XCTAssertTrue(model.notice?.contains("副本") == true)
        let projects = try await library.listProjects(kind: .image)
        XCTAssertEqual(projects.count, 2)
    }

    func testAnEditArrivingWhenTheFirstSavePublishesItsRevisionIsAlsoSaved() async throws {
        let (library, model, _) = try await setup()
        let initialRevision = try XCTUnwrap(model.project?.revision)
        var injected = false
        let subscription = model.$project.sink { project in
            guard !injected, let project, project.revision > initialRevision else { return }
            injected = true
            model.change("保存中继续编辑") { $0.adjustments.exposure = 0.9 }
        }
        defer { subscription.cancel() }
        model.change("首次曝光") { $0.adjustments.exposure = 0.3 }
        let saved = await model.save()
        XCTAssertTrue(saved)
        XCTAssertTrue(injected)
        let stored = try await library.project(id: XCTUnwrap(model.project?.id))
        XCTAssertEqual(try stored.decodeRecipe(ImageRecipe.self).adjustments.exposure, 0.9)
        XCTAssertGreaterThanOrEqual(stored.revision, initialRevision + 2)
        try await model.prepareForTermination()
    }

    func testHandoffSavesTheLatestRecipeAndNamesItsExpectedRevision() async throws {
        let (library, model, _) = try await setup()
        model.change("交接前精修") { $0.adjustments.shadows = 0.3 }
        let context = try await model.handoffContext()
        let project = try XCTUnwrap(model.project)
        XCTAssertTrue(context.contains("media show " + project.id))
        XCTAssertTrue(context.contains("media update " + project.id + " --revision " + String(project.revision)))
        XCTAssertTrue(context.contains("media render " + project.id))
        let saved = try await library.project(id: project.id)
        XCTAssertEqual(try saved.decodeRecipe(ImageRecipe.self).adjustments.shadows, 0.3)
        try await model.prepareForTermination()
    }

    func testReturningToTheStudioRestartsAnInterruptedPreview() async throws {
        let (_, model, _) = try await setup()
        model.change("新曝光") { $0.adjustments.exposure = 0.6 }
        model.leave()
        await model.reload()
        for _ in 0..<200 {
            if !model.previewing, model.preview != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotNil(model.preview)
        XCTAssertFalse(model.previewing)
        XCTAssertNil(model.error)
        try await model.prepareForTermination()
    }
}
