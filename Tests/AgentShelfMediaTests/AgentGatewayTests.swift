import XCTest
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
