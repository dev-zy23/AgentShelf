import AVFoundation
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class VideoStudioModelTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let library: MediaLibrary
        let source: URL
        let asset: MediaAsset
        let model: VideoStudioViewModel
    }
    private func fixture() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-VideoStudioTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary(directory: directory.appendingPathComponent("media"), cacheDirectory: directory.appendingPathComponent("cache"))
        let source = try await CreativeWorkspaceTestSupport.movie(in: directory)
        let asset = try await library.importAsset(from: source)
        let model = VideoStudioViewModel(library: library)
        await model.load()
        _ = try await model.createFromAssets([asset], title: "本机视频回归")
        model.recipe.width = 64; model.recipe.height = 64; model.recipe.frameRate = 6
        _ = try await model.flush()
        addTeardownBlock { @MainActor in
            try? await model.prepareForTermination()
            if let output = (model.player?.currentItem?.asset as? AVURLAsset)?.url {
                try? FileManager.default.removeItem(at: output)
            }
        }
        return Fixture(directory: directory, library: library, source: source, asset: asset, model: model)
    }
    private func waitFor(_ condition: () -> Bool, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The video model did not settle before its bounded deadline")
        throw MediaError.invalid("Test lifecycle deadline exceeded")
    }

    func testAQueuedNewProjectCannotClearTheTimelineAfterAccurateExportHasStarted() async throws {
        let f = try await fixture(), initial = try XCTUnwrap(f.model.project)
        // Accurate export still reserves the model before its first await.
        // Live editing preview deliberately does not block project switching.
        f.model.open(nil)
        let artifact = try await f.model.exportMovie(to:f.directory.appendingPathComponent("准确导出.mp4"))
        try await waitFor { f.model.error != nil }
        XCTAssertTrue(f.model.error?.contains("等待") == true)
        XCTAssertEqual(f.model.project?.id, initial.id)
        XCTAssertEqual(f.model.recipe.clips.map(\.assetID), [f.asset.id])
        XCTAssertFalse(f.model.working)
        XCTAssertEqual(f.model.project?.id, initial.id)
        try await waitFor { f.model.player != nil && !f.model.previewPreparing }
        XCTAssertTrue(f.model.previewIsCurrent)
        XCTAssertEqual(artifact.projectID,initial.id)
        let projects = try await f.library.listProjects(kind: .video)
        XCTAssertEqual(projects.count, 1)
    }

    func testCoverIsRegisteredAgainstTheRenderedRevisionWhenOnlyCoverMetadataHasAdvanced() async throws {
        let f = try await fixture()
        f.model.render(preview: true)
        try await waitFor { !f.model.previewPreparing && f.model.player != nil }
        XCTAssertNil(f.model.error)
        let firstArtifact=try await f.model.exportCover(to:f.directory.appendingPathComponent("首次封面.png"))
        let rendered = try XCTUnwrap(f.model.project)
        XCTAssertEqual(firstArtifact.projectRevision,rendered.revision)
        f.model.recipe.coverTime = 0.1
        let flushed = try await f.model.flush()
        let current = try XCTUnwrap(flushed)
        XCTAssertGreaterThan(current.revision, rendered.revision)
        XCTAssertTrue(f.model.previewIsCurrent, "Changing the selected cover time does not change encoded video frames")
        XCTAssertTrue(f.model.encodedMovieIsCurrent)

        let cover = f.directory.appendingPathComponent("封面.png")
        let artifact = try await f.model.exportCover(to: cover)

        XCTAssertTrue(FileManager.default.fileExists(atPath: cover.path))
        XCTAssertEqual(artifact.kind, .image)
        XCTAssertEqual(artifact.projectID, rendered.id)
        XCTAssertEqual(artifact.projectRevision, rendered.revision, "A cover must refer to the frame source's frozen project revision")
        let artifacts = try await f.library.listArtifacts()
        XCTAssertTrue(artifacts.contains(where: { $0.id == artifact.id }))
        let privateCover = try await f.library.artifactURL(id: artifact.id)
        XCTAssertEqual(try Data(contentsOf: privateCover), try Data(contentsOf: cover))
        XCTAssertTrue(f.model.notice?.contains("加入成品库") == true)
        XCTAssertFalse(f.model.working)
    }

    func testUnmountedModelFlushesTheLatestEditAfterAnAlreadyQueuedSaveAndRecoversAfterTerminationPreparation() async throws {
        let f = try await fixture(), original = try Data(contentsOf: f.source)
        f.model.recipe.clips[0].speed = 1.25
        f.model.save()
        f.model.recipe.clips[0].speed = 1.75
        f.model.title = "等待保存时继续编辑的标题"
        let flushed = try await f.model.flush()
        let id = try XCTUnwrap(flushed?.id)
        let stored = try await f.library.project(id: id)
        XCTAssertEqual(stored.title, f.model.title)
        XCTAssertEqual(try stored.decodeRecipe(VideoRecipe.self), f.model.recipe)
        try await f.model.prepareForTermination()
        XCTAssertFalse(f.model.terminating, "Another editor may veto application termination after this model is ready")
        f.model.recipe.clips[0].speed = 0.75
        _ = try await f.model.flush()
        let afterVeto = try await f.library.project(id: id)
        XCTAssertEqual(try afterVeto.decodeRecipe(VideoRecipe.self).clips[0].speed, 0.75)
        XCTAssertEqual(try Data(contentsOf: f.source), original)
    }

    func testAgentConflictPreventsTerminationWithoutReplacingEitherRecipeOrLeavingTheModelDisabled() async throws {
        let f = try await fixture(), current = try XCTUnwrap(f.model.project)
        var agent = current, recipe = try agent.decodeRecipe(VideoRecipe.self)
        recipe.clips[0].speed = 0.5
        try agent.setRecipe(recipe)
        _ = try await f.library.saveProject(agent, expectedRevision: current.revision)
        f.model.recipe.clips[0].speed = 1.5

        do { try await f.model.prepareForTermination(); XCTFail("Expected the external revision conflict") }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }

        XCTAssertFalse(f.model.terminating)
        XCTAssertEqual(f.model.recipe.clips[0].speed, 1.5)
        let kept = try await f.library.project(id: current.id)
        XCTAssertEqual(try kept.decodeRecipe(VideoRecipe.self).clips[0].speed, 0.5)
        XCTAssertTrue(f.model.dirty)
    }
}
