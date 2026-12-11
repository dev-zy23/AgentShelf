import AVFoundation
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class VideoImageWorkspaceTests: XCTestCase {
    private func fixture() throws -> CreativeWorkspaceTestSupport.Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-ImageVideo-" + UUID().uuidString)
        let f = try CreativeWorkspaceTestSupport.fixture(in: root)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        addTeardownBlock { @MainActor in try? await f.workspace.prepareForTermination() }
        return f
    }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("Image video preview did not become ready"); throw MediaError.disk
    }

    func testImageOnlyProjectCreatesItsTimelineOnlyOnRequestAndReopensWithMotionAndTextAnimation() async throws {
        let f = try fixture()
        let png = try CreativeWorkspaceTestSupport.png(in: f.directory, name: "封面", red: 0.8, blue: 0.2)
        let original = try Data(contentsOf: png)
        await f.workspace.importFiles([png])
        XCTAssertNil(f.workspace.error); XCTAssertNil(f.workspace.current?.videoProjectID)
        XCTAssertNil(f.workspace.video.project)
        await f.workspace.createVideoFromImages()
        XCTAssertNil(f.workspace.error)
        let id = try XCTUnwrap(f.workspace.current?.videoProjectID)
        let model = f.workspace.video
        XCTAssertEqual(model.project?.id, id)
        XCTAssertEqual(model.recipe.clips.first?.sourceKind, .image)
        XCTAssertEqual(model.recipe.clips.first?.motion, .zoomIn)
        XCTAssertEqual(model.estimatedDuration, 3)
        model.recipe.width = 160; model.recipe.height = 120; model.recipe.frameRate = 20
        model.addText(title: true)
        model.recipe.texts[0].start = 0.5; model.recipe.texts[0].end = 2.5
        model.recipe.texts[0].fontSize = 20
        model.recipe.texts[0].animation = VideoTextAnimation(enter: .pop, exit: .pop)
        try await f.workspace.flush()
        try await wait { !model.previewPreparing && model.previewIsCurrent }
        XCTAssertNil(model.previewError)
        let item = try XCTUnwrap(model.player?.currentItem), preview = try XCTUnwrap(model.livePreview)
        model.recipe.texts[0].animation?.enterDuration = 0.4
        try await wait { !model.previewPreparing && model.previewIsCurrent && model.livePreview?.id != preview.id }
        XCTAssertTrue(model.player?.currentItem === item, "Changing only an animation reuses the image composition and its private source")
        let saved = try await model.flush()
        try await model.clearSelection()
        try await model.openProject(id: XCTUnwrap(saved?.id))
        XCTAssertEqual(model.recipe.texts[0].animation?.enterDuration, 0.4)
        XCTAssertEqual(model.recipe.clips[0].motion, .zoomIn)
        XCTAssertEqual(try Data(contentsOf: png), original)
    }

    func testSwitchingFromVideoToAnImageOnlyWorkspaceDoesNotExposeTheOtherProjectsTimeline() async throws {
        let f = try fixture(), movie = try await CreativeWorkspaceTestSupport.movie(in: f.directory)
        await f.workspace.importFiles([movie])
        let oldID = try XCTUnwrap(f.workspace.current?.videoProjectID)
        await f.workspace.create()
        let png = try CreativeWorkspaceTestSupport.png(in: f.directory, name: "新封面", red: 0.2, blue: 0.8)
        await f.workspace.importFiles([png])
        XCTAssertNil(f.workspace.error); XCTAssertNil(f.workspace.current?.videoProjectID)
        XCTAssertNil(f.workspace.video.project); XCTAssertTrue(f.workspace.video.recipe.clips.isEmpty)
        await f.workspace.createVideoFromImages()
        XCTAssertNil(f.workspace.error)
        XCTAssertNotEqual(f.workspace.current?.videoProjectID, oldID)
        XCTAssertEqual(f.workspace.video.recipe.clips.map(\.assetID), f.workspace.images.map(\.id))
    }
}
