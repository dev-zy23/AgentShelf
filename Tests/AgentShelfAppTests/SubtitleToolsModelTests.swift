// SPDX-License-Identifier: GPL-3.0-only
import XCTest
import Foundation
import AVFoundation
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class SubtitleToolsModelTests: XCTestCase {
    private func setup() async throws -> (URL, MediaLibrary, VideoStudioViewModel, SubtitleToolsModel, UserDefaults) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfSubtitleToolsTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let suite = "AgentShelfSubtitleToolsTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let source = root.appendingPathComponent("silent.mov")
        let writer = try AVAssetWriter(outputURL: source, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 48, AVVideoHeightKey: 32
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 48, kCVPixelBufferHeightKey as String: 32
        ])
        writer.add(input); XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        for index in 0..<3 {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 48, 32, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
            let pixel = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)), 90, CVPixelBufferGetDataSize(pixel))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            XCTAssertTrue(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(index), timescale: 20)))
        }
        input.markAsFinished(); await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "Fixture should encode")
        let library = MediaLibrary(directory: root.appendingPathComponent("library"), cacheDirectory: root.appendingPathComponent("cache"))
        let asset = try await library.importAsset(from: source)
        let video = VideoStudioViewModel(library: library)
        await video.load()
        _ = try await video.createFromAssets([asset], title: "测试时间线")
        let tools = SubtitleToolsModel(video: video, library: library, defaults: defaults)
        return (root, library, video, tools, defaults)
    }

    func testSRTImportAppendsAndExportIncludesExplicitlyAllTimedTextWithoutChangingRecipe() async throws {
        let (root, _, video, tools, _) = try await setup()
        let manual = VideoTextOverlay(text: "手工标题", start: 0, end: 0.1, y: 0.1, colorHex: "#CC2244")
        video.recipe.texts = [manual]; _ = try await video.flush()
        let source = root.appendingPathComponent("import.srt")
        let sourceData = Data("1\n00:00:00,010 --> 00:00:00,090\n中文\n第二行\n".utf8)
        try sourceData.write(to: source)
        try await tools.importSubtitles(from: source)
        XCTAssertEqual(video.recipe.texts.count, 2)
        XCTAssertEqual(video.recipe.texts[0], manual)
        XCTAssertEqual(video.recipe.texts[1].text, "中文\n第二行")
        let before = video.recipe
        let output = root.appendingPathComponent("export.srt")
        try tools.exportSubtitles(to: output)
        let cues = try SubtitleSRT.read(from: output)
        XCTAssertEqual(cues.map(\.text), ["手工标题", "中文\n第二行"])
        XCTAssertEqual(video.recipe, before)
        XCTAssertEqual(try Data(contentsOf: source), sourceData)
    }

    func testMatchingRecognitionContextAddsNewUniqueIDsAndPersistsWithoutReplacingTitle() async throws {
        let (_, library, video, tools, _) = try await setup()
        let title = VideoTextOverlay(id: "existing-title", text: "保留手工标题", start: 0, end: 0.1)
        video.recipe.texts = [title]
        let saved = try await video.flush()
        let project = try XCTUnwrap(saved)
        let frozen = video.recipe
        try await tools.applyRecognizedCues([TranscriptCue(id: title.id, start: 0.02, end: 0.1, text: "识别的中文")],
                                            expectedProjectID: project.id, expectedRecipe: frozen)
        XCTAssertEqual(video.recipe.texts[0], title)
        XCTAssertEqual(video.recipe.texts[1].text, "识别的中文")
        XCTAssertNotEqual(video.recipe.texts[1].id, title.id)
        let persistedProject = try await library.project(id: project.id)
        XCTAssertEqual(try persistedProject.decodeRecipe(VideoRecipe.self).texts, video.recipe.texts)
    }

    func testRecipeChangeKeepsRecognitionResultPendingAndNeverWritesItIntoLiveTimeline() async throws {
        let (_, _, video, tools, _) = try await setup()
        let project = try XCTUnwrap(video.project), frozen = video.recipe
        video.recipe.frameRate = frozen.frameRate == 30 ? 24 : 30
        let current = video.recipe, cues = [TranscriptCue(start: 0, end: 0.1, text: "旧配方字幕")]
        do { try await tools.applyRecognizedCues(cues, expectedProjectID: project.id, expectedRecipe: frozen); XCTFail() }
        catch { XCTAssertEqual(error as? SubtitleToolsError, .contextChanged) }
        XCTAssertEqual(video.recipe, current)
        XCTAssertEqual(tools.pendingCues, cues)
        _ = try await video.flush()
    }

    func testProjectChangeIsRejectedEvenWhenItsRecipeMatches() async throws {
        let (_, _, video, tools, _) = try await setup()
        let before = video.recipe
        do {
            try await tools.applyRecognizedCues([TranscriptCue(start: 0, end: 0.1, text: "其他项目")],
                                               expectedProjectID: UUID().uuidString, expectedRecipe: before)
            XCTFail()
        } catch { XCTAssertEqual(error as? SubtitleToolsError, .contextChanged) }
        XCTAssertEqual(video.recipe, before)
    }

    func testExplicitLocalConfigurationPersistsOnlyToIsolatedPreferencesAndRejectsEnglishModel() async throws {
        let (root, library, video, tools, defaults) = try await setup()
        let binary = root.appendingPathComponent("whisper-cli"), model = root.appendingPathComponent("ggml-small.bin")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data([1,2,3]).write(to: model)
        try tools.setBinaryURL(binary); try tools.setModelURL(model)
        let reopened = SubtitleToolsModel(video: video, library: library, defaults: defaults)
        XCTAssertEqual(reopened.binaryURL, binary)
        XCTAssertEqual(reopened.modelURL, model)
        XCTAssertTrue(reopened.isConfigured)
        let english = root.appendingPathComponent("ggml-small.en.bin"); try Data([1]).write(to: english)
        XCTAssertThrowsError(try tools.setModelURL(english)) { XCTAssertEqual($0 as? SubtitleError, .missingModel) }
        let encodedRecipe = String(decoding: try JSONEncoder().encode(video.recipe), as: UTF8.self)
        XCTAssertFalse(encodedRecipe.contains(root.path))
        try tools.setBinaryURL(nil); try tools.setModelURL(nil)
        XCTAssertFalse(tools.isConfigured)
    }

    func testUnconfiguredRecognitionGivesActionableErrorAndDoesNotFakeResults() async throws {
        let (_, _, video, tools, _) = try await setup()
        let before = video.recipe
        await tools.recognize()
        XCTAssertEqual(tools.error, SubtitleError.missingEngine.localizedDescription)
        XCTAssertFalse(tools.working)
        XCTAssertNil(tools.temporaryDirectory)
        XCTAssertEqual(video.recipe, before)
    }

    func testSilentTimelineIsRejectedBeforeStartingConfiguredEngine() async throws {
        let (root, _, video, tools, _) = try await setup()
        let binary = root.appendingPathComponent("whisper-cli"), model = root.appendingPathComponent("ggml-small.bin")
        try Data("#!/bin/sh\nprintf ran > \"${0%/*}/was-run\"\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try Data([1,2,3]).write(to: model)
        try tools.setBinaryURL(binary); try tools.setModelURL(model)
        let before = video.recipe
        await tools.recognize()
        XCTAssertEqual(tools.error, SubtitleToolsError.noSpeechAudio.localizedDescription)
        XCTAssertNil(tools.temporaryDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("was-run").path))
        XCTAssertEqual(video.recipe, before)
    }

    func testIdleCancellationAndTerminationPreserveManualCaptions() async throws {
        let (_, _, video, tools, _) = try await setup()
        video.recipe.texts = [VideoTextOverlay(text: "已有字幕", start: 0, end: 0.1)]
        let before = video.recipe
        await tools.cancelAndWait(); await tools.prepareForTermination()
        XCTAssertEqual(video.recipe, before)
        XCTAssertNil(tools.temporaryDirectory)
        XCTAssertNil(tools.error)
        _ = try await video.flush()
    }
}
