import Foundation
import XCTest
@testable import AgentShelfMedia

final class CreativeProjectTests: XCTestCase {
    private func directory() -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-CreativeTests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: value) }
        return value
    }
    private func file(_ project: CreativeProject, in directory: URL) -> URL { directory.appendingPathComponent(project.id + ".json") }

    func testCreateDeduplicatesExactReferencesWithoutRewritingTheirCase() async throws {
        let directory = directory(), store = CreativeProjectStore(directory: directory)
        let image = "AAAAAAAA-BBBB-4CCC-8DDD-000000000001", video = "EEEEEEEE-FFFF-4AAA-8BBB-000000000002"
        let created = try await store.create(title: "混合素材创作", assetIDs: [image, image.lowercased(), video, image])
        XCTAssertEqual(created.assetIDs, [image, image.lowercased(), video])
        XCTAssertEqual(created.revision, 1)
        var updated = created
        updated.imageProjectIDs[image] = UUID().uuidString
        updated.videoProjectID = UUID().uuidString; updated.publicationDraftID = UUID().uuidString
        let saved = try await store.save(updated, expectedRevision: 1)
        XCTAssertEqual(saved.revision, 2)
        XCTAssertEqual(saved.imageProjectIDsByAsset, updated.imageProjectIDs)
        let reopened = CreativeProjectStore(directory: directory)
        let loaded = try await reopened.load(id: saved.id.lowercased())
        XCTAssertEqual(loaded, saved)
        let listed = try await reopened.list(); XCTAssertEqual(listed, [saved])
        let attributes = try FileManager.default.attributesOfItem(atPath: file(saved, in: directory).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((folder[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testPublicationReferenceReopensUsingTheOriginalLowercaseDraftID() async throws {
        let root = directory(), publications = PublicationStore(directory: root.appendingPathComponent("PublicationDrafts"))
        let draft = try await publications.create(title: "与创作项目共用", body: "保留外部 Agent 和手工编辑的草稿")
        XCTAssertEqual(draft.id, draft.id.lowercased())
        let store = CreativeProjectStore(directory: root.appendingPathComponent("CreativeProjects"))
        let assetID = UUID().uuidString.lowercased(), imageID = UUID().uuidString.lowercased(), videoID = UUID().uuidString.lowercased()
        var creative = try await store.create(title: "共享创作", assetIDs: [assetID, assetID])
        creative.publicationDraftID = draft.id
        creative.imageProjectIDs = [assetID: imageID]
        creative.videoProjectID = videoID
        let saved = try await store.save(creative, expectedRevision: creative.revision)
        let reopened = CreativeProjectStore(directory: root.appendingPathComponent("CreativeProjects"))
        let loaded = try await reopened.load(id: saved.id)
        XCTAssertEqual(loaded.assetIDs, [assetID])
        XCTAssertEqual(loaded.imageProjectIDs, [assetID: imageID])
        XCTAssertEqual(loaded.videoProjectID, videoID)
        XCTAssertEqual(loaded.publicationDraftID, draft.id)
        let original = try await publications.load(id: XCTUnwrap(loaded.publicationDraftID))
        XCTAssertEqual(original, draft)
    }

    func testTwoConnectionsCannotOverwriteTheSameRevision() async throws {
        let directory = directory(), first = CreativeProjectStore(directory: directory), second = CreativeProjectStore(directory: directory)
        let initial = try await first.create(title: "初始项目", assetIDs: [UUID().uuidString])
        var manual = initial; manual.title = "手工修改"
        var agent = initial; agent.title = "Agent 修改"
        let manualCandidate = manual, agentCandidate = agent
        let a = Task { try await first.save(manualCandidate, expectedRevision: initial.revision) }
        let b = Task { try await second.save(agentCandidate, expectedRevision: initial.revision) }
        let outcomes = await [a.result, b.result]
        let successful = outcomes.compactMap { try? $0.get() }
        XCTAssertEqual(successful.count, 1)
        let errors = outcomes.compactMap { result -> MediaError? in if case .failure(let error) = result { return error as? MediaError }; return nil }
        XCTAssertEqual(errors, [.conflict])
        let loaded = try await first.load(id: initial.id)
        XCTAssertEqual(loaded, successful.first)
        XCTAssertEqual(loaded.revision, 2)
    }

    func testUnknownProjectCannotBeCreatedBySaveAndOldRevisionDoesNotLoseNewLinks() async throws {
        let directory = directory(), store = CreativeProjectStore(directory: directory)
        let initial = try await store.create(title: "原项目")
        var updated = initial; updated.publicationDraftID = UUID().uuidString
        let saved = try await store.save(updated, expectedRevision: 1)
        let before = try Data(contentsOf: file(saved, in: directory))
        do { _ = try await store.save(initial, expectedRevision: 1); XCTFail("Old revisions must be rejected") }
        catch { XCTAssertEqual(error as? MediaError, .conflict) }
        var missing = saved; missing.id = UUID().uuidString
        do { _ = try await store.save(missing, expectedRevision: saved.revision); XCTFail("Save must not upsert an unknown project") }
        catch { XCTAssertEqual(error as? MediaError, .notFound) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(missing, in: directory).path))
        XCTAssertEqual(try Data(contentsOf: file(saved, in: directory)), before)
    }

    func testUnknownFieldsAndFutureSchemaAreNeverSilentlyOverwritten() async throws {
        for futureSchema in [false, true] {
            let directory = directory(), store = CreativeProjectStore(directory: directory)
            let original = try await store.create(title: "保留未来字段")
            let url = file(original, in: directory)
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            if futureSchema { json["schemaVersion"] = 2 } else { json["futureEditingState"] = ["keep": true] }
            let bytes = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            try bytes.write(to: url)
            do { _ = try await store.save(original, expectedRevision: original.revision); XCTFail("An unsupported record must not be rewritten") }
            catch { guard let media = error as? MediaError, case .unsupported = media else { return XCTFail("Unexpected error: \(error)") } }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testInvalidAndUnrelatedReferencesLeaveTheExistingRecordUntouched() async throws {
        let directory = directory(), store = CreativeProjectStore(directory: directory)
        let asset = "AAAAAAAA-BBBB-4CCC-8DDD-000000000001", initial = try await store.create(title: "有效项目", assetIDs: [asset])
        let before = try Data(contentsOf: file(initial, in: directory))
        var outside = initial; outside.imageProjectIDs[UUID().uuidString] = UUID().uuidString
        var malformed = initial; malformed.videoProjectID = "../not-a-uuid"
        var collision = initial; collision.imageProjectIDs = [asset: UUID().uuidString, asset.lowercased(): UUID().uuidString]
        var wrongCreatedAt = initial; wrongCreatedAt.createdAt = Date(timeIntervalSince1970: 0)
        for candidate in [outside, malformed, collision, wrongCreatedAt] {
            do { _ = try await store.save(candidate, expectedRevision: initial.revision); XCTFail("Invalid references and immutable metadata must be rejected") }
            catch { XCTAssertTrue(error is MediaError) }
            XCTAssertEqual(try Data(contentsOf: file(initial, in: directory)), before)
        }
    }

    func testLegacyRecordWithoutNewArraysKeepsPrimaryDraftAndOriginalBytes() async throws {
        let root=directory(),store=CreativeProjectStore(directory:root),draftID=UUID().uuidString.lowercased()
        let initial=try await store.createPrepared(CreativeProject(title:"旧项目",publicationDraftID:draftID))
        let url=file(initial,in:root)
        var object=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
        for key in ["publicationDraftIDs","artifactIDs","attachmentIDs"] {object.removeValue(forKey:key)}
        let legacy=try JSONSerialization.data(withJSONObject:object,options:.sortedKeys);try legacy.write(to:url)
        let reopened=try await store.load(id:initial.id)
        XCTAssertEqual(reopened.publicationDraftID,draftID)
        XCTAssertEqual(reopened.allPublicationDraftIDs,[draftID])
        XCTAssertTrue(reopened.artifactIDs.isEmpty);XCTAssertTrue(reopened.attachmentIDs.isEmpty)
        XCTAssertEqual(try Data(contentsOf:url),legacy,"Reading must not migrate or rewrite old user data")
        var changed=reopened;changed.title="新名称"
        let saved=try await store.save(changed,expectedRevision:reopened.revision)
        XCTAssertEqual(saved.allPublicationDraftIDs,[draftID]);XCTAssertEqual(saved.publicationDraftID,draftID)
    }

    func testPreparedProjectPublishesAllLinksOnceAndNeverReplacesExistingID() async throws {
        let root=directory(),store=CreativeProjectStore(directory:root)
        let draft=UUID().uuidString.lowercased(),otherDraft=UUID().uuidString.lowercased()
        let artifact=UUID().uuidString,attachment=UUID().uuidString.lowercased()
        let value=CreativeProject(title:"一次关联完整图谱",publicationDraftID:draft,publicationDraftIDs:[otherDraft,draft],artifactIDs:[artifact,artifact],attachmentIDs:[attachment])
        let created=try await store.createPrepared(value)
        XCTAssertEqual(created.revision,1);XCTAssertEqual(created.allPublicationDraftIDs,[draft,otherDraft])
        XCTAssertEqual(created.artifactIDs,[artifact]);XCTAssertEqual(created.attachmentIDs,[attachment])
        let before=try Data(contentsOf:file(created,in:root))
        var replacement=value;replacement.title="不可覆盖"
        do {_ = try await store.createPrepared(replacement);XCTFail("Explicit creation must not replace an existing project")}
        catch {XCTAssertEqual(error as? MediaError,.conflict)}
        XCTAssertEqual(try Data(contentsOf:file(created,in:root)),before)
    }
}
