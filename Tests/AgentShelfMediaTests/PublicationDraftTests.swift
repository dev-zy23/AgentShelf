// SPDX-License-Identifier: GPL-3.0-only
import XCTest
import Foundation
@testable import AgentShelfMedia

final class PublicationDraftTests: XCTestCase {
    private func workspace() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfPublicationTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func store(in root: URL) -> PublicationStore {
        PublicationStore(directory: root.appendingPathComponent("drafts"))
    }
    private func original(in root: URL, name: String, bytes: [UInt8]) throws -> URL {
        let file = root.appendingPathComponent(name)
        try Data(bytes).write(to: file)
        return file
    }

    func testUnicodeOriginalTextAndOrderedMaterialsSurviveReopen() async throws {
        let root = try workspace(), store = store(in: root)
        let date = Date(timeIntervalSinceReferenceDate: 812_345_678.123456)
        let first = UUID().uuidString, second = UUID().uuidString
        let input = PublicationDraft(platform: .xiaohongshu, format: .imagePost,
            title: "  在自然光里，慢慢生活 🌤️", body: "第一段\n\n  保留缩进与空白\n最后一行\n",
            topics: ["摄影", "#生活记录"], orderedImageIDs: [second, first], createdAt: date)
        let saved = try await store.create(input)
        XCTAssertEqual(saved.revision, 1)
        let reopened = try await PublicationStore(directory: root.appendingPathComponent("drafts")).load(id: saved.id)
        XCTAssertEqual(reopened, saved)
        XCTAssertEqual(reopened.body, input.body)
        XCTAssertEqual(reopened.title, input.title)
        XCTAssertEqual(reopened.createdAt, input.createdAt)
        XCTAssertEqual(reopened.orderedImageIDs, [second, first])
        var edited = reopened; edited.body += "追加"
        let updated = try await store.save(edited, expectedRevision: 1)
        XCTAssertEqual(updated.revision, 2)
        XCTAssertEqual(updated.body, input.body + "追加")
    }

    func testCopyTextPreservesRawBodyAndDoesNotDoublePrefixTopics() {
        let body = "**Agent 原文**\n\n  code\n\n"
        let draft = PublicationDraft(title: "标题", body: body, topics: ["自然光", "#摄影"])
        XCTAssertEqual(draft.copyText, "标题\n\n" + body + "\n\n#自然光 #摄影")
        XCTAssertEqual(draft.body, body)
        XCTAssertEqual(draft.topics, ["自然光", "#摄影"])
    }

    func testStaleAgentUpdateAndDeleteDoNotOverwriteNewerDraft() async throws {
        let root = try workspace(), store = store(in: root)
        let base = try await store.create(title: "原文", body: "旧正文")
        var agent = base; agent.body = "Agent 的修改"
        let advanced = try await PublicationStore(directory: root.appendingPathComponent("drafts")).save(agent, expectedRevision: 1)
        var staleGUI = base; staleGUI.body = "本机未保存输入"
        do { _ = try await store.save(staleGUI, expectedRevision: 1); XCTFail("A stale writer must conflict") }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }
        do { try await store.remove(id: base.id, expectedRevision: 1); XCTFail("A stale delete must conflict") }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }
        let kept = try await store.load(id: base.id)
        XCTAssertEqual(kept, advanced)
        XCTAssertEqual(staleGUI.body, "本机未保存输入")
    }

    func testIndependentActorsRaceUsingSameRevisionOnlyOneWins() async throws {
        let root = try workspace(), firstStore = store(in: root), secondStore = store(in: root)
        let base = try await firstStore.create(body: "base")
        var a = base, b = base; a.body = "A"; b.body = "B"
        let aCopy = a, bCopy = b
        let outcomes = await withTaskGroup(of: Bool.self) { group in
            group.addTask { do { _ = try await firstStore.save(aCopy, expectedRevision: 1); return true } catch { return false } }
            group.addTask { do { _ = try await secondStore.save(bCopy, expectedRevision: 1); return true } catch { return false } }
            var result: [Bool] = []; for await value in group { result.append(value) }; return result
        }
        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
        let current = try await firstStore.load(id: base.id)
        XCTAssertEqual(current.revision, 2)
        XCTAssertTrue(["A", "B"].contains(current.body))
    }

    func testForgedRevisionCannotBypassCompareAndSwap() async throws {
        let root = try workspace(), store = store(in: root)
        let original = try await store.create(body: "original")
        let forged = PublicationDraft(id: original.id, revision: 99, body: "overwrite", createdAt: original.createdAt)
        do { _ = try await store.save(forged, expectedRevision: 1); XCTFail("Both versions must match") }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }
        let kept = try await store.load(id: original.id)
        XCTAssertEqual(kept.body, "original")
        XCTAssertEqual(kept.revision, 1)
    }

    func testAllFourProfilesAllowDraftsWithoutInventedPlatformLimits() async throws {
        let root = try workspace(), store = store(in: root)
        for platform in PublicationPlatform.allCases {
            for format in PublicationFormat.allCases {
                let input = PublicationDraft(platform: platform, format: format, title: String(repeating: "长标题", count: 80),
                    body: String(repeating: "长正文\n", count: 2_000), orderedImageIDs: (0..<31).map { _ in UUID().uuidString })
                let saved = try await store.create(input)
                XCTAssertEqual(saved.title, input.title)
                XCTAssertEqual(saved.body, input.body)
                XCTAssertEqual(saved.orderedImageIDs.count, 31)
                XCTAssertTrue(saved.profile.previewNotice.contains("模拟"))
                XCTAssertTrue(saved.profile.previewNotice.contains("以平台为准"))
            }
        }
        let all = try await store.list()
        XCTAssertEqual(all.count, 4)
    }

    func testExportCopiesOrderedFilesAndTextWithoutPrivatePathsOrSourceChanges() async throws {
        let root = try workspace(), store = store(in: root)
        let a = UUID().uuidString, b = UUID().uuidString
        let first = try original(in: root, name: "private-first.png", bytes: [1,2,3,4])
        let second = try original(in: root, name: "private-second.jpeg", bytes: [9,8,7])
        let input = PublicationDraft(title: "日常摄影", body: "原文\n保持换行\n", topics: ["自然光"], orderedImageIDs: [b,a])
        let saved = try await store.create(input), destination = root.appendingPathComponent("package")
        let receipt = try await store.exportPackage(id: saved.id, expectedRevision: 1, to: destination, artifacts: [a:first,b:second])
        XCTAssertEqual(receipt.revision, 1)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("001.jpeg")), Data([9,8,7]))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("002.png")), Data([1,2,3,4]))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("文案.txt"), encoding: .utf8), input.copyText)
        let manifestData = try Data(contentsOf: destination.appendingPathComponent("publication.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        XCTAssertEqual(manifest["artifactFiles"] as? [String:String], [b:"001.jpeg", a:"002.png"])
        XCTAssertEqual(manifest["previewOnly"] as? Bool, true)
        XCTAssertFalse(String(decoding: manifestData, as: UTF8.self).contains(root.path))
        XCTAssertFalse(String(decoding: manifestData, as: UTF8.self).contains("private-first"))
        XCTAssertEqual(try Data(contentsOf: first), Data([1,2,3,4]))
        XCTAssertEqual(try Data(contentsOf: second), Data([9,8,7]))
        let unchanged = try await store.load(id: saved.id)
        XCTAssertEqual(unchanged, saved)
    }

    func testVideoExportIncludesOnlyVideoAndCoverNotHiddenImageVariant() async throws {
        let root = try workspace(), store = store(in: root)
        let videoID = UUID().uuidString, coverID = UUID().uuidString, hiddenImageID = UUID().uuidString
        let video = try original(in: root, name: "clip.mp4", bytes: [1,3,5])
        let cover = try original(in: root, name: "cover.png", bytes: [2,4,6])
        let saved = try await store.create(PublicationDraft(platform: .douyin, format: .videoPost,
            orderedImageIDs: [hiddenImageID], videoArtifactID: videoID, coverArtifactID: coverID))
        let destination = root.appendingPathComponent("video-package")
        _ = try await store.exportPackage(id: saved.id, expectedRevision: 1, to: destination, artifacts: [videoID:video, coverID:cover])
        let manifestData = try Data(contentsOf: destination.appendingPathComponent("publication.json"))
        XCTAssertFalse(String(decoding: manifestData, as: UTF8.self).contains(hiddenImageID))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("001.mp4")), Data([1,3,5]))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("002.png")), Data([2,4,6]))
        let reopened = try await store.load(id: saved.id)
        XCTAssertEqual(reopened.orderedImageIDs, [hiddenImageID], "Switching variants must not discard the other draft layout")
    }

    func testExportMissingAssetCleansStageAndDoesNotCreateMisleadingPackage() async throws {
        let root = try workspace(), store = store(in: root), id = UUID().uuidString
        let saved = try await store.create(PublicationDraft(orderedImageIDs: [id]))
        let destination = root.appendingPathComponent("missing-package")
        do {
            _ = try await store.exportPackage(id: saved.id, expectedRevision: 1, to: destination, artifacts: [:])
            XCTFail("Missing material must not silently disappear")
        } catch { XCTAssertEqual(error as? PublicationError, .missingArtifact(id)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(remaining.contains { $0.hasPrefix(".agentshelf-export-") })
    }

    func testExportRefusesStaleRevisionAndExistingDestination() async throws {
        let root = try workspace(), store = store(in: root), saved = try await store.create(body: "body")
        let destination = root.appendingPathComponent("existing")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let marker = destination.appendingPathComponent("keep.txt"); try Data("keep".utf8).write(to: marker)
        do { _ = try await store.exportPackage(id: saved.id, expectedRevision: 0, to: destination, artifacts: [:]); XCTFail() }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }
        do { _ = try await store.exportPackage(id: saved.id, expectedRevision: 1, to: destination, artifacts: [:]); XCTFail() }
        catch { XCTAssertEqual(error as? PublicationError, .destinationExists) }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "keep")
    }

    func testInvalidPathsDuplicateMaterialAndFutureSchemaAreRejected() async throws {
        let root = try workspace(), store = store(in: root)
        do { _ = try await store.load(id: "../../outside"); XCTFail() }
        catch { XCTAssertEqual(error as? PublicationError, .invalidDraft) }
        let id = UUID().uuidString
        XCTAssertThrowsError(try PublicationDraft(orderedImageIDs: [id,id]).validated())
        XCTAssertThrowsError(try PublicationDraft(videoArtifactID: "../../secret").validated())
        let input = PublicationDraft(body: "body")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String:Any])
        json["schemaVersion"] = 2
        let future = try JSONDecoder().decode(PublicationDraft.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertThrowsError(try future.validated())
    }

    func testStoreRejectsSymlinkDirectoryAndRecordWithoutTouchingTarget() async throws {
        let root = try workspace(), target = root.appendingPathComponent("outside"), alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        do { _ = try await PublicationStore(directory: alias).create(body: "no write"); XCTFail() }
        catch { XCTAssertEqual(error as? MediaError, .disk) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        let store = store(in: root), saved = try await store.create(body: "keep")
        let draftFile = root.appendingPathComponent("drafts/" + saved.id + ".json")
        let external = try original(in: root, name: "external.json", bytes: Array("private".utf8))
        try FileManager.default.removeItem(at: draftFile)
        try FileManager.default.createSymbolicLink(at: draftFile, withDestinationURL: external)
        do { _ = try await store.load(id: saved.id); XCTFail() }
        catch { XCTAssertEqual(error as? MediaError, .disk) }
        XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "private")
    }
}
