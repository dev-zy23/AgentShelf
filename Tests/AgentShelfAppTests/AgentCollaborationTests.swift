// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
import AgentShelfMedia
import AgentShelfCore
@testable import AgentShelfApp

@MainActor
final class AgentCollaborationTests: XCTestCase {
    private func setup(createProject: Bool = true) async throws -> (CreativeWorkspaceTestSupport.Fixture, AgentCollaborationModel, AgentGateway, AgentUsageStore) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfCollaboration-" + UUID().uuidString)
        let fixture = try CreativeWorkspaceTestSupport.fixture(in: directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        addTeardownBlock { try? await fixture.workspace.prepareForTermination() }
        let usage = AgentUsageStore(directory: directory.appendingPathComponent("usage"))
        let service = CreativeAgentService(library: fixture.library, projects: fixture.store, publications: fixture.publications,
                                           directory: directory.appendingPathComponent("agent"))
        let exchange = AgentExchangeService(library: fixture.library, projects: fixture.store, publications: fixture.publications,
                                             directory: directory.appendingPathComponent("agent"))
        let gateway = AgentGateway(service: service, exchange: exchange, usage: usage)
        let model = AgentCollaborationModel(workspace: fixture.workspace, gateway: gateway, usage: usage,
            helperURL: directory.appendingPathComponent("App With Spaces.app/Contents/Helpers/agentshelf"))
        if createProject { await fixture.workspace.create() }
        XCTAssertNil(fixture.workspace.error)
        return (fixture, model, gateway, usage)
    }

    func testAppendAndReplaceAreExplicitAndPreserveRawCodeAndWhitespace() throws {
        let existing = PublicationDraft(title: "旧标题", body: "原文\n", topics: ["摄影"])
        var input = AgentCopyInput(title: "新标题", body: "  中文\n```swift\n  code\n```\n", topics: ["摄影", "自然光"])
        guard case .object(let appended) = input.patch(existing: existing) else { return XCTFail() }
        XCTAssertEqual(appended["title"], .string("旧标题"))
        XCTAssertEqual(appended["body"], .string(existing.body + "\n\n" + input.body))
        XCTAssertEqual(appended["topics"], .array([.string("摄影"), .string("自然光")]))
        input.mode = .replace
        guard case .object(let replaced) = input.patch(existing: existing) else { return XCTFail() }
        XCTAssertEqual(replaced["title"], .string("新标题"))
        XCTAssertEqual(replaced["body"], .string(input.body))
        XCTAssertEqual(existing.body, "原文\n")
    }

    func testAgentTextImportUsesGatewayAndReloadsTheSameDraftID() async throws {
        let (f, model, _, usage) = try await setup()
        f.workspace.publication.draft?.title = "已有标题"
        f.workspace.publication.draft?.body = "已有正文"
        f.workspace.publication.draft?.topics = ["摄影"]
        let draftID = try XCTUnwrap(f.workspace.publication.draft?.id)
        model.input = AgentCopyInput(title: "Agent 标题", body: "Agent 中文回答\n", topics: ["摄影", "自然光"])
        await model.importCopy()
        XCTAssertNil(model.error)
        XCTAssertEqual(f.workspace.publication.draft?.id, draftID)
        XCTAssertEqual(f.workspace.publication.draft?.title, "已有标题")
        XCTAssertEqual(f.workspace.publication.draft?.body, "已有正文\n\nAgent 中文回答\n")
        XCTAssertEqual(f.workspace.publication.draft?.topics, ["摄影", "自然光"])
        XCTAssertEqual(f.workspace.page, .publication)
        let persisted = try await f.publications.load(id: draftID)
        XCTAssertEqual(persisted, f.workspace.publication.draft)
        let snapshot = try await usage.snapshot(tools: AgentGateway.tools().map(\.name))
        XCTAssertEqual(snapshot.tools.first { $0.name == "update_draft" }?.succeeded, 1)
        XCTAssertEqual(snapshot.tools.first { $0.name == "update_draft" }?.transports.first?.transport, "gui")
    }

    func testPlatformDraftChoicesAreScopedToTheirProjectAndPersistSelection() async throws {
        let (f, model, _, _) = try await setup()
        let originalProjectID = try XCTUnwrap(f.workspace.current?.id)
        await model.createDraft(platform: .douyin, format: .videoPost)
        XCTAssertNil(model.error)
        let douyin = try XCTUnwrap(f.workspace.publication.draft)
        await model.createDraft(platform: .wechatChannels, format: .videoPost)
        XCTAssertNil(model.error)
        XCTAssertEqual(f.workspace.publicationChoices.count, 3)
        XCTAssertEqual(Set(f.workspace.publicationChoices.map(\.platform)), Set(PublicationPlatform.allCases))
        try await f.workspace.selectPublication(douyin.id)
        let stored = try await f.store.load(id: originalProjectID)
        XCTAssertEqual(stored.publicationDraftID, douyin.id)
        await f.workspace.create()
        XCTAssertNil(f.workspace.error)
        XCTAssertEqual(f.workspace.publicationChoices.count, 1)
        XCTAssertFalse(f.workspace.publicationChoices.contains { $0.id == douyin.id })
        do { try await f.workspace.selectPublication(douyin.id); XCTFail("Another project's draft must not leak through the picker") }
        catch { XCTAssertTrue(error is MediaError) }
    }

    func testReadAgentUpdatesForceReloadsUnchangedPublicationID() async throws {
        let (f, model, gateway, _) = try await setup()
        let initial = try XCTUnwrap(f.workspace.publication.draft)
        _ = try await gateway.invoke("update_draft", arguments: .object([
            "draft_id": .string(initial.id), "expected_revision": .number(Double(initial.revision)),
            "patch": .object(["body": .string("CLI 新正文")])
        ]), transport: "cli")
        XCTAssertEqual(f.workspace.publication.draft?.body, initial.body)
        await model.readUpdates()
        XCTAssertNil(model.error)
        XCTAssertEqual(f.workspace.publication.draft?.id, initial.id)
        XCTAssertEqual(f.workspace.publication.draft?.body, "CLI 新正文")
        XCTAssertGreaterThan(try XCTUnwrap(f.workspace.publication.draft?.revision), initial.revision)
    }

    func testReadUpdatesPreservesUnsavedTextOnCASConflict() async throws {
        let (f, model, _, _) = try await setup()
        var agent = try XCTUnwrap(f.workspace.publication.draft)
        agent.body = "Agent 已保存"
        _ = try await f.publications.save(agent, expectedRevision: agent.revision)
        f.workspace.publication.draft?.body = "用户未保存输入"
        await model.readUpdates()
        XCTAssertNotNil(model.error)
        XCTAssertEqual(f.workspace.publication.draft?.body, "用户未保存输入")
        let kept = try await f.publications.load(id: agent.id)
        XCTAssertEqual(kept.body, "Agent 已保存")
    }

    func testReadAgentUpdatesForceReloadsImageRecipeWithTheSameID() async throws {
        let (f, model, _, _) = try await setup()
        let source = try CreativeWorkspaceTestSupport.png(in: f.directory, name: "原图", red: 0.6, blue: 0.1)
        await f.workspace.importFiles([source]); XCTAssertNil(f.workspace.error)
        var updated = try XCTUnwrap(f.workspace.image.project)
        let imageID = updated.id
        var recipe = try updated.decodeRecipe(ImageRecipe.self); recipe.adjustments.brightness = 0.22
        try updated.setRecipe(recipe)
        let advanced = try await f.library.saveProject(updated, expectedRevision: updated.revision)
        await model.readUpdates()
        XCTAssertNil(model.error)
        XCTAssertEqual(f.workspace.image.project?.id, imageID)
        XCTAssertEqual(f.workspace.image.project?.revision, advanced.revision)
        XCTAssertEqual(f.workspace.image.recipe.adjustments.brightness, 0.22, accuracy: 0.001)
    }

    func testExplicitProjectArtifactIDsExposeImportedOutputWithoutExposingUnrelatedArtifacts() async throws {
        let (f, model, _, _) = try await setup()
        let source = try CreativeWorkspaceTestSupport.png(in: f.directory, name: "Agent 成品", red: 0.4, blue: 0.6)
        await f.workspace.importFiles([source])
        let assetID = try XCTUnwrap(f.workspace.images.first?.id)
        let external = try await f.library.createProject(title: "独立成品来源", kind: .image, assetIDs: [assetID], recipe: ImageRecipe())
        let artifact = try await f.library.registerArtifact(file: source, project: external, kind: .image)
        var project = try XCTUnwrap(f.workspace.current); project.artifactIDs.append(artifact.id)
        _ = try await f.store.save(project, expectedRevision: project.revision)
        await model.readUpdates()
        XCTAssertNil(model.error)
        XCTAssertTrue(f.workspace.publication.availableImages.contains { $0.id == artifact.id })
        XCTAssertFalse(f.workspace.current?.imageProjectIDs.values.contains(external.id) == true)
    }

    func testProjectPackageInspectionAndImportOpenANewCopyAndPreserveOriginal() async throws {
        let (f, model, gateway, _) = try await setup()
        f.workspace.publication.draft?.body = "项目包里的中文正文"
        try await f.workspace.flush()
        let original = try XCTUnwrap(f.workspace.current), destination = f.directory.appendingPathComponent("项目.agentshelf")
        _ = try await gateway.invoke("export_project", arguments: .object([
            "project_id": .string(original.id), "expected_revision": .number(Double(original.revision)), "output": .string(destination.path)
        ]), transport: "gui")
        await model.inspectPackage(at: destination)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.sheet, .importPackage)
        await model.importInspectedPackage()
        XCTAssertNil(model.error)
        XCTAssertNotEqual(f.workspace.current?.id, original.id)
        XCTAssertEqual(f.workspace.publication.draft?.body, "项目包里的中文正文")
        let kept = try await f.store.load(id: original.id)
        XCTAssertEqual(kept, original)
    }

    func testUsageControlsPauseAndClearOnlyAggregates() async throws {
        let (f, model, gateway, _) = try await setup()
        let projectID = try XCTUnwrap(f.workspace.current?.id)
        _ = try await gateway.invoke("get_project", arguments: .object(["project_id": .string(projectID)]), transport: "mcp")
        await model.refreshUsage()
        XCTAssertEqual(model.usageSnapshot?.tools.first { $0.name == "get_project" }?.calls, 1)
        XCTAssertTrue(model.usageSnapshot?.tools.contains { $0.calls == 0 } == true)
        await model.setUsageEnabled(false)
        _ = try await gateway.invoke("get_project", arguments: .object(["project_id": .string(projectID)]), transport: "cli")
        await model.refreshUsage()
        XCTAssertEqual(model.usageSnapshot?.tools.first { $0.name == "get_project" }?.calls, 1)
        await model.clearUsage()
        XCTAssertFalse(model.usageSnapshot?.enabled ?? true)
        XCTAssertNotNil(model.usageSnapshot?.resetAt)
        XCTAssertTrue(model.usageSnapshot?.tools.allSatisfy { $0.calls == 0 } == true)
        let kept = try await f.store.load(id: projectID)
        XCTAssertEqual(kept.id, projectID)
    }

    func testMCPConfigurationUsesAbsoluteHelperAndNativeArgumentArray() async throws {
        let (_, model, _, _) = try await setup()
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(model.configurationJSON.utf8)) as? [String: Any])
        let servers = try XCTUnwrap(config["mcpServers"] as? [String: Any]), server = try XCTUnwrap(servers["AgentShelf"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, model.helperURL.path)
        XCTAssertTrue(model.helperURL.path.hasPrefix("/"))
        XCTAssertEqual(server["args"] as? [String], ["mcp"])
        let environment = try XCTUnwrap(server["env"] as? [String: String])
        XCTAssertEqual(environment["AGENTSHELF_DATA_DIRECTORY"], AppPaths.applicationSupport.path)
        XCTAssertEqual(environment["AGENTSHELF_CACHE_DIRECTORY"], AppPaths.cacheDirectory.path)
    }

    func testReadUpdatesDiscoversAgentCreatedProjectsWhenNothingWasSelected() async throws {
        let (f, model, gateway, usage) = try await setup(createProject: false)
        XCTAssertNil(f.workspace.current)
        let result = try await gateway.invoke("create_project", arguments: .object(["title": .string("Agent 新建的项目")]), transport: "cli")
        guard case .object(let object) = result, let projectValue = object["project"] else { return XCTFail() }
        let project = try projectValue.decode(CreativeProject.self)
        await model.readUpdates()
        XCTAssertNil(model.error)
        XCTAssertEqual(f.workspace.current?.id, project.id)
        XCTAssertTrue(f.workspace.projects.contains { $0.id == project.id })
        let snapshot = try await usage.snapshot(tools: AgentGateway.tools().map(\.name))
        XCTAssertEqual(snapshot.tools.first { $0.name == "list_projects" }?.succeeded, 1)
    }

    func testReadUpdatesRefreshesProjectMenuWithoutSwitchingAnExistingSelection() async throws {
        let (f, model, gateway, _) = try await setup()
        let selected = try XCTUnwrap(f.workspace.current?.id)
        _ = try await gateway.invoke("create_project", arguments: .object(["title": .string("另一个 Agent 项目")]), transport: "mcp")
        await model.readUpdates()
        XCTAssertNil(model.error)
        XCTAssertEqual(f.workspace.current?.id, selected)
        XCTAssertEqual(f.workspace.projects.count, 2)
        XCTAssertTrue(f.workspace.projects.contains { $0.title == "另一个 Agent 项目" })
    }

    func testLocalInterfaceCheckValidatesHelperAndSeparatesBusinessSuccessFromMCPUsage() async throws {
        let (f, model, gateway, usage) = try await setup()
        await model.checkLocalInterface()
        XCTAssertNotNil(model.error)
        XCTAssertNil(model.interfaceCheck)
        try FileManager.default.createDirectory(at: model.helperURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: model.helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: model.helperURL.path)
        await model.checkLocalInterface()
        XCTAssertNil(model.error)
        XCTAssertEqual(model.interfaceCheck?.version, ProductInfo.version)
        XCTAssertEqual(model.interfaceCheck?.toolCount, AgentGateway.tools().count)
        XCTAssertEqual(model.interfaceCheck?.mcpCalls, 0, "Business self-check must not fabricate an external MCP connection")
        XCTAssertNil(model.interfaceCheck?.lastMCPUse)
        let projectID = try XCTUnwrap(f.workspace.current?.id)
        _ = try await gateway.invoke("get_project", arguments: .object(["project_id": .string(projectID)]), transport: "mcp")
        await model.checkLocalInterface()
        XCTAssertEqual(model.interfaceCheck?.mcpCalls, 1)
        XCTAssertNotNil(model.interfaceCheck?.lastMCPUse)
        let snapshot = try await usage.snapshot(tools: AgentGateway.tools().map(\.name))
        XCTAssertEqual(snapshot.tools.first { $0.name == "get_capabilities" }?.succeeded, 2)
        XCTAssertTrue(model.notice?.contains("不表示外部") == true)
    }

    func testHandoffPrefersAccountedAgentCallsAndPreservesCustomDirectoryEnvironment() async throws {
        let (f, _, gateway, usage) = try await setup()
        let helper = f.directory.appendingPathComponent("Agent's App.app/Contents/Helpers/agentshelf")
        let model = AgentCollaborationModel(workspace: f.workspace, gateway: gateway, usage: usage, helperURL: helper)
        let project = try XCTUnwrap(f.workspace.current), text = model.handoffText(project: project)
        XCTAssertTrue(text.contains("agent call get_project --stdin --json"))
        XCTAssertTrue(text.contains("agent call list_assets --stdin --json"))
        XCTAssertTrue(text.contains("env AGENTSHELF_DATA_DIRECTORY="))
        XCTAssertTrue(text.contains("AGENTSHELF_CACHE_DIRECTORY="))
        XCTAssertTrue(text.contains("'\\''"), "A quoted helper path must stay shell-safe in copied instructions")
        XCTAssertTrue(text.contains(project.id))
        XCTAssertFalse(text.contains(" project show "))
        XCTAssertFalse(text.contains(" project context "))
        XCTAssertTrue(text.contains("expected_revision"))
    }

    func testUsageRowsRetainPerToolSuccessDenominatorSourcesAndFailureCodes() async throws {
        let (f, model, gateway, _) = try await setup()
        let projectID = try XCTUnwrap(f.workspace.current?.id)
        for source in ["cli", "mcp"] {
            _ = try await gateway.invoke("get_project", arguments: .object(["project_id": .string(projectID)]), transport: source)
        }
        do {
            _ = try await gateway.invoke("get_project", arguments: .object(["project_id": .string(UUID().uuidString)]), transport: "gui")
            XCTFail()
        } catch { }
        await model.refreshUsage()
        let row = try XCTUnwrap(model.usageSnapshot?.tools.first { $0.name == "get_project" })
        XCTAssertEqual(row.calls, 3)
        XCTAssertEqual(row.succeeded, 2)
        XCTAssertEqual(row.failed, 1)
        XCTAssertEqual(Double(row.succeeded) / Double(row.calls), 2 / 3, accuracy: 0.0001)
        XCTAssertEqual(Set(row.transports.map(\.transport)), Set(["cli", "mcp", "gui"]))
        XCTAssertTrue(row.transports.allSatisfy { $0.calls == 1 })
        XCTAssertEqual(row.errorCodeCounts["not_found"], 1)
        XCTAssertGreaterThanOrEqual(row.maxDuration, row.minDuration)
    }

    private actor OperationGate {
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var entered = false
        func hold() async {
            entered = true
            await withCheckedContinuation { waiting = $0 }
        }
        func release() { waiting?.resume(); waiting = nil }
    }
    private func waitForGate(_ gate: OperationGate) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !(await gate.entered), Date() < deadline { await Task.yield() }
        let entered = await gate.entered
        XCTAssertTrue(entered, "The real operation task must enter its asynchronous resource")
    }

    func testConcurrentGUICancellationWaitsForTaskCleanupBeforeUnlockingWorkspace() async throws {
        let (f, model, _, _) = try await setup(), gate = OperationGate()
        let request = Task {
            try await model.operation {
                await gate.hold()
                try Task.checkCancellation()
                return "unfinished"
            }
        }
        try await waitForGate(gate)
        var firstFinished = false, secondFinished = false
        let first = Task { await model.cancelAndWait(); firstFinished = true }
        let second = Task { await model.cancelAndWait(); secondFinished = true }
        let deadline = Date().addingTimeInterval(3)
        while !model.cancelRequested, Date() < deadline { await Task.yield() }
        XCTAssertTrue(model.cancelRequested)
        XCTAssertTrue(model.working)
        XCTAssertTrue(f.workspace.agentWorking)
        XCTAssertFalse(firstFinished)
        XCTAssertFalse(secondFinished)
        await gate.release()
        await first.value; await second.value
        do { _ = try await request.value; XCTFail("Cancellation must reach the owned task") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(model.working)
        XCTAssertFalse(model.cancelRequested)
        XCTAssertFalse(f.workspace.agentWorking)
    }

    func testLateGUICancellationDoesNotDiscardACompletedBusinessReceipt() async throws {
        let (f, model, _, _) = try await setup(), gate = OperationGate()
        let request = Task {
            try await model.operation {
                // A committed operation may return its receipt despite a late
                // cancellation, just like the production gateway contract.
                await gate.hold()
                return MediaJSON.object(["completed": .bool(true)])
            }
        }
        try await waitForGate(gate)
        let cancellation = Task { await model.cancelAndWait() }
        let deadline = Date().addingTimeInterval(3)
        while !model.cancelRequested, Date() < deadline { await Task.yield() }
        await gate.release(); await cancellation.value
        let receipt = try await request.value
        XCTAssertEqual(receipt, MediaJSON.object(["completed": .bool(true)]))
        XCTAssertFalse(model.working)
        XCTAssertFalse(f.workspace.agentWorking)
    }

    func testOpeningLegacySingleDraftProjectDoesNotRewriteItsBytesOrRevision() async throws {
        let (f, _, _, _) = try await setup()
        let original = try XCTUnwrap(f.workspace.current)
        let encoded = try JSONEncoder().encode(original)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "publicationDraftIDs")
        legacy.removeValue(forKey: "artifactIDs")
        legacy.removeValue(forKey: "attachmentIDs")
        let bytes = try JSONSerialization.data(withJSONObject: legacy, options: [.sortedKeys])
        let path = await f.store.directory.appendingPathComponent(original.id + ".json")
        try MediaFiles.atomicWrite(bytes, to: path)
        let reopened = CreativeWorkspaceModel(library: f.library, store: f.store, image: ImageStudioModel(library: f.library),
            video: VideoStudioViewModel(library: f.library), publication: PublicationStudioModel(library: f.library, store: f.publications))
        await reopened.start()
        XCTAssertNil(reopened.error)
        XCTAssertEqual(reopened.current?.id, original.id)
        XCTAssertEqual(reopened.current?.revision, original.revision)
        XCTAssertEqual(reopened.publicationChoices.map(\.id), [try XCTUnwrap(original.publicationDraftID)])
        XCTAssertEqual(try Data(contentsOf: path), bytes, "Reading a valid 0.2.1 project must not perform a migration write")
        try await reopened.prepareForTermination()
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }
}
