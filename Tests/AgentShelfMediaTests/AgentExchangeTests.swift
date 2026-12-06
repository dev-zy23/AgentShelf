// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import AgentShelfMedia

final class AgentExchangeTests: XCTestCase {
    struct Fixture {
        let root: URL
        let library: MediaLibrary
        let projects: CreativeProjectStore
        let publications: PublicationStore
        let agent: CreativeAgentService
        let exchange: AgentExchangeService
    }
    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-Exchange-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let library = MediaLibrary(directory: root.appendingPathComponent("Media"), cacheDirectory: root.appendingPathComponent("Cache"))
        let projects = CreativeProjectStore(directory: root.appendingPathComponent("Projects"))
        let publications = PublicationStore(directory: root.appendingPathComponent("Drafts"))
        return Fixture(root: root, library: library, projects: projects, publications: publications,
            agent: CreativeAgentService(library: library, projects: projects, publications: publications, directory: root.appendingPathComponent("Agent")),
            exchange: AgentExchangeService(library: library, projects: projects, publications: publications, directory: root.appendingPathComponent("Agent")))
    }
    private func image(_ root: URL) throws -> URL {
        let path = root.appendingPathComponent("原始图片.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 32, bitsPerComponent: 8, bytesPerRow: 96,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.7, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 24, height: 32))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(path as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination)); return path
    }
    private func prepared(_ f: Fixture) async throws -> CreativeProject {
        let asset = try await f.library.importAsset(from: image(f.root))
        let artifact = try await f.library.artifact(fromAssetID: asset.id)
        let media = try await f.library.createProject(title: "图片调整", kind: .image, assetIDs: [asset.id], recipe: ImageRecipe())
        let draft = try await f.publications.create(PublicationDraft(platform: .wechatChannels, format: .imagePost, title: "中文标题", body: "Agent 文案\n第二行", topics: ["自然光", "日常"], orderedImageIDs: [artifact.id]))
        let another = try await f.publications.create(PublicationDraft(platform: .xiaohongshu, title: "另一平台", body: "不同的文案", orderedImageIDs: [artifact.id]))
        var project = CreativeProject(title: "多平台项目", assetIDs: [asset.id], imageProjectIDs: [asset.id: media.id], publicationDraftID: draft.id)
        project.publicationDraftIDs = [draft.id, another.id]; project.artifactIDs = [artifact.id]
        let srt = f.root.appendingPathComponent("字幕.srt")
        try Data("1\n00:00:00,000 --> 00:00:01,000\n你好，世界\n".utf8).write(to: srt)
        let attachment = try await f.agent.storeAttachment(from: srt, projectID: project.id, projectRevision: 1)
        project.attachmentIDs = [attachment.id]
        return try await f.projects.createPrepared(project)
    }
    private func output(_ f: Fixture, _ project: CreativeProject) async throws -> URL {
        let output = f.root.appendingPathComponent("完整项目.agentshelf")
        _ = try await f.exchange.invoke("export_project", arguments: .object(["project_id": .string(project.id), "expected_revision": .number(Double(project.revision)), "output": .string(output.path)]))
        return output
    }
    func testEditableRoundTripPreservesContentAndRemapsAllReferences() async throws {
        let f = try fixture(), project = try await prepared(f), path = try await output(f, project)
        let originalBytes = try Data(contentsOf: f.root.appendingPathComponent("原始图片.png"))
        let manifest = try String(contentsOf: path.appendingPathComponent("manifest.json"), encoding: .utf8)
        XCTAssertFalse(manifest.contains(f.root.path)); XCTAssertFalse(manifest.contains("file://"))
        let summary = try await f.exchange.invoke("inspect_project", arguments: .object(["path": .string(path.path)]))
        guard case .object(let info) = summary else { return XCTFail("Missing summary") }
        XCTAssertEqual(info["draft_count"], .number(2)); XCTAssertEqual(info["asset_count"], .number(1))
        let imported = try await f.exchange.invoke("import_project", arguments: .object(["path": .string(path.path)]))
        guard case .object(let result) = imported, let json = result["project"] else { return XCTFail("Missing project") }
        let copy = try json.decode(CreativeProject.self)
        XCTAssertNotEqual(copy.id, project.id); XCTAssertEqual(copy.revision, 1)
        XCTAssertEqual(copy.allPublicationDraftIDs.count, 2); XCTAssertEqual(copy.attachmentIDs.count, 1)
        XCTAssertNotEqual(copy.imageProjectIDs.values.first, project.imageProjectIDs.values.first)
        for id in copy.allPublicationDraftIDs {
            let draft = try await f.publications.load(id: id)
            XCTAssertFalse(project.allPublicationDraftIDs.contains(draft.id))
            XCTAssertEqual(draft.orderedImageIDs, copy.artifactIDs)
        }
        let copiedAttachment = try await f.agent.attachment(id: XCTUnwrap(copy.attachmentIDs.first))
        XCTAssertEqual(copiedAttachment.projectID, copy.id)
        let after = try await f.projects.load(id: project.id); XCTAssertEqual(after, project)
        XCTAssertEqual(try Data(contentsOf: f.root.appendingPathComponent("原始图片.png")), originalBytes)
    }
    func testPublishingPackageIsFrozenAndDoesNotOverwriteExistingDestination() async throws {
        let f = try fixture(), project = try await prepared(f)
        let draft = try await f.publications.load(id: XCTUnwrap(project.publicationDraftID))
        let destination = f.root.appendingPathComponent("发布素材")
        let arguments: MediaJSON = .object(["project_id": .string(project.id), "draft_id": .string(draft.id), "expected_revision": .number(Double(draft.revision)), "output": .string(destination.path)])
        let result = try await f.exchange.invoke("export_package", arguments: arguments)
        guard case .object(let receipt) = result else { return XCTFail("Missing receipt") }
        XCTAssertEqual(receipt["published"], .bool(false))
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("文案.txt"), encoding: .utf8), draft.copyText)
        let manifestBefore = try Data(contentsOf: destination.appendingPathComponent("manifest.json"))
        do { _ = try await f.exchange.invoke("export_package", arguments: arguments); XCTFail("Destination must be exclusive") }
        catch { XCTAssertEqual(error as? PublicationError, .destinationExists) }
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("manifest.json")), manifestBefore)
    }
    func testStaleExportAndForeignDraftAreRejected() async throws {
        let f = try fixture(), project = try await prepared(f)
        var changed = project; changed.title = "较新修改"
        _ = try await f.projects.save(changed, expectedRevision: 1)
        do { _ = try await output(f, project); XCTFail("Stale revision must fail") } catch { XCTAssertEqual(error as? MediaError, .conflict) }
        let foreign = try await f.publications.create(title: "别的项目")
        do {
            _ = try await f.exchange.invoke("export_package", arguments: .object(["project_id": .string(project.id), "draft_id": .string(foreign.id), "expected_revision": .number(1), "output": .string(f.root.appendingPathComponent("错误包").path)]))
            XCTFail("Foreign draft must fail")
        } catch { guard case .invalid = error as? MediaError else { return XCTFail("Unexpected \(error)") } }
    }
    func testHashMismatchAndTraversalAreRejectedBeforeLibraryMutation() async throws {
        for traversal in [false, true] {
            let f = try fixture(), project = try await prepared(f), path = try await output(f, project)
            let manifestURL = path.appendingPathComponent("manifest.json")
            var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
            var assets = try XCTUnwrap(manifest["assets"] as? [[String: Any]])
            if traversal { assets[0]["file"] = "files/../../escape.png" }
            else { assets[0]["sha256"] = String(repeating: "0", count: 64) }
            manifest["assets"] = assets
            try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL)
            let before = try await f.projects.list(), assetBefore = try await f.library.listAssets()
            do { _ = try await f.exchange.invoke("import_project", arguments: .object(["path": .string(path.path)])); XCTFail("Invalid package must fail") } catch { }
            let after = try await f.projects.list(), assetsAfter = try await f.library.listAssets()
            XCTAssertEqual(after, before); XCTAssertEqual(assetsAfter, assetBefore)
        }
    }
    func testSymlinkFilesAndUnsupportedPackageSchemaAreRejected() async throws {
        for symlink in [false, true] {
            let f = try fixture(), project = try await prepared(f), path = try await output(f, project)
            let manifestURL = path.appendingPathComponent("manifest.json")
            var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
            if symlink {
                let assets = try XCTUnwrap(manifest["assets"] as? [[String: Any]]), file = try XCTUnwrap(assets[0]["file"] as? String)
                let payload = path.appendingPathComponent(file)
                try FileManager.default.removeItem(at: payload)
                try FileManager.default.createSymbolicLink(at: payload, withDestinationURL: f.root.appendingPathComponent("原始图片.png"))
            } else { manifest["schemaVersion"] = 99; try JSONSerialization.data(withJSONObject: manifest).write(to: manifestURL) }
            do { _ = try await f.exchange.invoke("inspect_project", arguments: .object(["path": .string(path.path)])); XCTFail("Unsafe package must fail") } catch { }
            let all = try await f.projects.list(); XCTAssertEqual(all.count, 1)
        }
    }
    func testCancelledExportLeavesNoVisibleOrStagedPackage() async throws {
        let f = try fixture(), project = try await prepared(f)
        let task = Task {
            try Task.checkCancellation()
            return try await output(f, project)
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled export must fail") } catch is CancellationError { }
        let files = try FileManager.default.contentsOfDirectory(atPath: f.root.path)
        XCTAssertFalse(files.contains { $0.hasPrefix(".agentshelf-") || $0 == "完整项目.agentshelf" })
    }
    func testPackageImportIdempotencyBindsContentAndReturnsOriginalReceipt() async throws {
        let f = try fixture(), project = try await prepared(f), path = try await output(f, project)
        let args: MediaJSON = .object(["path": .string(path.path), "idempotency_key": .string("roundtrip-once")])
        let first = try await f.exchange.invoke("import_project", arguments: args)
        let second = try await f.exchange.invoke("import_project", arguments: args)
        XCTAssertEqual(first, second)
        let all = try await f.projects.list(); XCTAssertEqual(all.count, 2)
        let manifestURL = path.appendingPathComponent("manifest.json")
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any])
        var drafts = try XCTUnwrap(raw["drafts"] as? [[String: Any]])
        drafts[0]["body"] = "另一个请求内容"; raw["drafts"] = drafts
        try JSONSerialization.data(withJSONObject: raw).write(to: manifestURL)
        do { _ = try await f.exchange.invoke("import_project", arguments: args); XCTFail("Same key with changed content must fail") }
        catch { XCTAssertEqual(error as? AgentServiceError, .idempotencyConflict) }
    }
    func testExportCannotWriteInsideStoresOrThroughTheirSymlinkAlias() async throws {
        let f = try fixture(), project = try await prepared(f)
        let alias = f.root.appendingPathComponent("库的别名")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.root.appendingPathComponent("Media"))
        for folder in [f.root.appendingPathComponent("Media/projects"), f.root.appendingPathComponent("Drafts"), f.root.appendingPathComponent("Projects"), f.root.appendingPathComponent("Agent"), alias] {
            do {
                _ = try await f.exchange.invoke("export_project", arguments: .object(["project_id": .string(project.id), "expected_revision": .number(1), "output": .string(folder.appendingPathComponent(UUID().uuidString + ".json").path)]))
                XCTFail("Store paths must be protected")
            } catch { guard case .invalid = error as? MediaError else { return XCTFail("Unexpected \(error)") } }
        }
        let originals = try await f.projects.list(); XCTAssertEqual(originals, [project])
        _ = try await f.library.listProjects(); _ = try await f.publications.list()
    }
    func testTextOnlyImportFailureReportsAlreadySavedDraftIDs() async throws {
        let f = try fixture(), draft = try await f.publications.create(title: "文案原稿", body: "只有文字")
        let project = try await f.projects.createPrepared(CreativeProject(title: "纯文字", publicationDraftID: draft.id, publicationDraftIDs: [draft.id]))
        let path = try await output(f, project)
        let lock = f.root.appendingPathComponent("Projects/.lock"), protected = f.root.appendingPathComponent("不得改写.txt")
        try Data("保护目标".utf8).write(to: protected); try FileManager.default.removeItem(at: lock)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: protected)
        do { _ = try await f.exchange.invoke("import_project", arguments: .object(["path": .string(path.path)])); XCTFail("Final publish must fail") }
        catch {
            guard case .partialFailure(_, let result) = error as? AgentServiceError, case .object(let fields) = result,
                  case .array(let drafts) = fields["registered_draft_ids"] else { return XCTFail("Missing partial write receipt \(error)") }
            XCTAssertEqual(drafts.count, 1); XCTAssertEqual(fields["attached"], .bool(false))
        }
        XCTAssertEqual(try String(contentsOf: protected, encoding: .utf8), "保护目标")
    }
    func testIdenticalRenderedBytesRetainSeparateArtifactIDsAndDraftPositions() async throws {
        let f = try fixture(), source = try image(f.root), asset = try await f.library.importAsset(from: source)
        let media = try await f.library.createProject(title: "相同画面的两个版本", kind: .image, assetIDs: [asset.id], recipe: ImageRecipe())
        let first = try await f.library.registerArtifact(file: source, project: media, kind: .image)
        let second = try await f.library.registerArtifact(file: source, project: media, kind: .image)
        XCTAssertNotEqual(first.id, second.id); XCTAssertEqual(first.sha256, second.sha256)
        let draft = try await f.publications.create(PublicationDraft(title: "双图文", orderedImageIDs: [first.id, second.id]))
        let project = try await f.projects.createPrepared(CreativeProject(title: "版本引用", assetIDs: [asset.id], imageProjectIDs: [asset.id: media.id], publicationDraftID: draft.id, artifactIDs: [first.id, second.id]))
        let path = try await output(f, project)
        let imported = try await f.exchange.invoke("import_project", arguments: .object(["path": .string(path.path)]))
        guard case .object(let fields) = imported, let json = fields["project"] else { return XCTFail() }
        let copy = try json.decode(CreativeProject.self), loaded = try await f.publications.load(id: XCTUnwrap(copy.publicationDraftID))
        XCTAssertEqual(loaded.orderedImageIDs.count, 2); XCTAssertEqual(Set(loaded.orderedImageIDs).count, 2)
        let artifacts = try await f.library.listArtifacts().filter { loaded.orderedImageIDs.contains($0.id) }
        XCTAssertEqual(artifacts.count, 2); XCTAssertEqual(Set(artifacts.map(\.sha256)), [first.sha256])
        XCTAssertEqual(copy.assetIDs, [asset.id])
    }
}
