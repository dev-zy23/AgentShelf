import XCTest
import CoreGraphics
import ImageIO
@testable import AgentShelfMedia

final class AgentGatewayTests: XCTestCase {
    func testUnifiedCapabilitiesAndSuccessFailureCancellationCounters() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        let gateway = fixture.gateway()
        let capabilities = try await gateway.invoke("get_capabilities", arguments: .object([:]), transport: "cli")
        guard case .object(let object) = capabilities, case .array(let definitions) = object["tools"] else { return XCTFail("Capabilities must include schemas") }
        XCTAssertEqual(definitions.count, AgentGateway.tools().count)
        XCTAssertTrue(AgentGateway.tools().contains { $0.name == "import_project" })
        XCTAssertEqual(object["transports"], .array([.string("cli"), .string("mcp_stdio"), .string("gui")]))
        do { _ = try await gateway.invoke("get_project", arguments: .object([:]), transport: "mcp"); XCTFail("Missing project id") }
        catch { XCTAssertEqual(AgentFailure(error).code, "invalid_arguments") }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await gateway.invoke("list_projects", arguments: .object([:]), transport: "gui")
        }
        do { _ = try await task.value; XCTFail("Expected cancellation") } catch { XCTAssertTrue(error is CancellationError) }
        let value = try await fixture.usage.snapshot(tools: AgentGateway.tools().map(\.name))
        XCTAssertEqual(value.tools.first { $0.name == "get_capabilities" }?.succeeded, 1)
        XCTAssertEqual(value.tools.first { $0.name == "get_project" }?.errorCodeCounts, ["invalid_arguments": 1])
        XCTAssertEqual(value.tools.first { $0.name == "list_projects" }?.cancelled, 1)
        XCTAssertEqual(value.tools.first { $0.name == "import_project" }?.calls, 0)
    }
    func testUsageDiskFailureDoesNotConvertCompletedBusinessCallIntoFailure() async throws {
        let fixture = Fixture(); defer { fixture.remove() }
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        let blocked = fixture.folder.appendingPathComponent("not-a-directory")
        try Data("occupied".utf8).write(to: blocked)
        let gateway = fixture.gateway(usage: AgentUsageStore(directory: blocked))
        let result = try await gateway.invoke("list_projects", arguments: .object([:]), transport: "gui")
        guard case .object(let object) = result else { return XCTFail("Object result expected") }
        XCTAssertEqual(object["projects"], .array([]))
        XCTAssertEqual(object["usage_warning"], .string("usage_recording_failed"))
        let warning = await gateway.lastUsageRecordingError
        XCTAssertEqual(warning, "usage_recording_failed")
    }
    func testImplicitServicesAndUsageShareInjectedStores() async throws {
        let f = Fixture(); defer { f.remove() }
        let library = MediaLibrary(directory: f.folder.appendingPathComponent("library"), cacheDirectory: f.folder.appendingPathComponent("cache"))
        let projects = CreativeProjectStore(directory: f.folder.appendingPathComponent("projects"))
        let publications = PublicationStore(directory: f.folder.appendingPathComponent("drafts"))
        let gateway = AgentGateway(service: CreativeAgentService(library: library, projects: projects, publications: publications, directory: f.folder.appendingPathComponent("Agent")))
        func object(_ value: MediaJSON) throws -> [String: MediaJSON] { guard case .object(let fields) = value else { throw MediaError.disk }; return fields }
        let creation = try await gateway.invoke("create_project", arguments: .object(["title": .string("隔离媒体协作")]), transport: "cli")
        let initial = try XCTUnwrap(object(creation)["project"]).decode(CreativeProject.self)
        let source = f.folder.appendingPathComponent("source.png")
        let context = try XCTUnwrap(CGContext(data: nil, width: 24, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.3, green: 0.6, blue: 0.7, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 24, height: 32))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(source as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil); XCTAssertTrue(CGImageDestinationFinalize(destination))
        let imported = try await gateway.invoke("import_asset", arguments: .object(["project_id": .string(initial.id), "expected_revision": .number(Double(initial.revision)), "path": .string(source.path)]), transport: "cli")
        let linked = try XCTUnwrap(object(imported)["project"]).decode(CreativeProject.self), assetID = try XCTUnwrap(linked.assetIDs.first)
        let prepared = try await gateway.invoke("create_image_project", arguments: .object(["project_id": .string(linked.id), "expected_revision": .number(Double(linked.revision)), "asset_id": .string(assetID)]), transport: "mcp")
        let parent = try XCTUnwrap(object(prepared)["project"]).decode(CreativeProject.self)
        let image = try XCTUnwrap(object(prepared)["image_project"]).decode(MediaProject.self)
        let rendered = try await gateway.invoke("render_image", arguments: .object(["project_id": .string(parent.id), "expected_revision": .number(Double(parent.revision)), "asset_id": .string(assetID), "image_revision": .number(Double(image.revision)), "format": .string("png")]), transport: "mcp")
        let fields = try object(rendered)
        guard case .string(let path) = fields["path"] else { return XCTFail() }
        XCTAssertTrue(path.hasPrefix(f.folder.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let saved = try XCTUnwrap(fields["project"]).decode(CreativeProject.self), output = f.folder.appendingPathComponent("portable.agentshelf")
        _ = try await gateway.invoke("export_project", arguments: .object(["project_id": .string(saved.id), "expected_revision": .number(Double(saved.revision)), "output": .string(output.path)]), transport: "cli")
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("manifest.json").path))
        let stats = try await AgentUsageStore(directory: f.folder.appendingPathComponent("AgentUsage")).snapshot(tools: AgentGateway.tools().map(\.name))
        XCTAssertEqual(stats.tools.first { $0.name == "render_image" }?.succeeded, 1)
        XCTAssertEqual(stats.tools.first { $0.name == "create_image_project" }?.succeeded, 1); XCTAssertEqual(stats.tools.count, 28)
    }
    func testPersistedFailuresRetainNotReadyAndPartialResults() throws {
        let ready = AgentFailure(MediaEditingAgentError.notReady("先准备配方"))
        let replay = AgentFailure(try JSONDecoder().decode(AgentFailure.self, from: JSONEncoder().encode(ready)))
        XCTAssertEqual(replay.code, "not_ready")
        let partial = AgentFailure(AgentServiceError.partialFailure(message: "已保存，请核对", result: .object(["applied": .bool(true)])))
        let restored = AgentFailure(try JSONDecoder().decode(AgentFailure.self, from: JSONEncoder().encode(partial)))
        XCTAssertEqual(restored.code, "partial_failure"); XCTAssertEqual(restored.result, partial.result)
    }
    private struct Fixture {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var usage: AgentUsageStore { AgentUsageStore(directory: folder.appendingPathComponent("usage")) }
        func gateway(usage custom: AgentUsageStore? = nil) -> AgentGateway {
            let library = MediaLibrary(directory: folder.appendingPathComponent("library"), cacheDirectory: folder.appendingPathComponent("cache"))
            let projects = CreativeProjectStore(directory: folder.appendingPathComponent("projects"))
            let publications = PublicationStore(directory: folder.appendingPathComponent("publications"))
            let journal = folder.appendingPathComponent("agent")
            return AgentGateway(service: CreativeAgentService(library: library, projects: projects, publications: publications, directory: journal),
                exchange: AgentExchangeService(library: library, projects: projects, publications: publications, directory: journal), usage: custom ?? usage)
        }
        func remove() { try? FileManager.default.removeItem(at: folder) }
    }
}
