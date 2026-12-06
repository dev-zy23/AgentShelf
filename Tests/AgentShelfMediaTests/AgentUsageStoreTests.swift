import XCTest
@testable import AgentShelfMedia

final class AgentUsageStoreTests: XCTestCase {
    func testAggregatesTransportsOutcomesAndUnusedToolsWithoutInputData() async throws {
        let directory = temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = AgentUsageStore(directory: directory)
        try await store.record(tool: "import_asset", transport: "cli", outcome: "succeeded", duration: 0.25)
        try await store.record(tool: "import_asset", transport: "mcp", outcome: "failed", duration: 0.5, errorCode: "conflict")
        try await store.record(tool: "import_asset", transport: "gui", outcome: "cancelled", duration: 0.1, errorCode: "cancelled")
        let value = try await store.snapshot(tools: ["import_asset", "unused"])
        let row = try XCTUnwrap(value.tools.first { $0.name == "import_asset" })
        XCTAssertEqual(row.calls, 3); XCTAssertEqual(row.succeeded, 1); XCTAssertEqual(row.failed, 1); XCTAssertEqual(row.cancelled, 1)
        XCTAssertEqual(row.totalDuration, 0.85, accuracy: 0.00001)
        XCTAssertEqual(row.minDuration, 0.1); XCTAssertEqual(row.maxDuration, 0.5)
        XCTAssertEqual(row.errorCodeCounts, ["conflict": 1, "cancelled": 1]); XCTAssertEqual(row.transports.count, 3)
        let unused = try XCTUnwrap(value.tools.first { $0.name == "unused" })
        XCTAssertEqual(unused.calls, 0); XCTAssertNil(unused.lastUsed)
        let data = try await store.exportJSON(tools: ["unused"])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("arguments")); XCTAssertFalse(text.contains(directory.path))
        let persisted = try await snapshot(store)
        XCTAssertEqual(try JSONDecoder.isoDates.decode(AgentUsageSnapshot.self, from: data), persisted)
    }
    func testDisableStopsWritingAndClearPreservesDisabledWithoutCountingItself() async throws {
        let directory = temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = AgentUsageStore(directory: directory)
        try await store.record(tool: "get_project", transport: "cli", outcome: "succeeded", duration: 1)
        try await store.setEnabled(false)
        let before = try Data(contentsOf: directory.appendingPathComponent("usage.json"))
        try await store.record(tool: "get_project", transport: "cli", outcome: "failed", duration: 2, errorCode: "conflict")
        XCTAssertEqual(before, try Data(contentsOf: directory.appendingPathComponent("usage.json")))
        try await store.clear()
        let cleared = try await store.snapshot(tools: ["get_project"])
        XCTAssertFalse(cleared.enabled); XCTAssertEqual(cleared.tools[0].calls, 0)
        XCTAssertNotNil(cleared.resetAt)
        try await store.setEnabled(true)
        try await store.record(tool: "get_project", transport: "mcp", outcome: "succeeded", duration: 0.5)
        let enabled = try await store.snapshot(tools: ["get_project"])
        XCTAssertTrue(enabled.enabled); XCTAssertEqual(enabled.tools[0].calls, 1)
    }
    func testIndependentStoresSerializeConcurrentUpdates() async throws {
        let directory = temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<40 {
                group.addTask {
                    let store = AgentUsageStore(directory: directory)
                    try await store.record(tool: "list_projects", transport: "mcp", outcome: "succeeded", duration: 0.01)
                }
            }
            try await group.waitForAll()
        }
        let value = try await AgentUsageStore(directory: directory).snapshot(tools: ["list_projects"])
        XCTAssertEqual(value.tools[0].calls, 40); XCTAssertEqual(value.tools[0].succeeded, 40)
        XCTAssertEqual(value.tools[0].totalDuration, 0.4, accuracy: 0.00001)
    }
    func testRejectsNonIdentifierErrorCodesInsteadOfPersistingErrorText() async throws {
        let directory = temporary(); defer { try? FileManager.default.removeItem(at: directory) }
        let store = AgentUsageStore(directory: directory)
        do {
            try await store.record(tool: "get_project", transport: "cli", outcome: "failed", duration: 1, errorCode: "/private/user/input.json")
            XCTFail("Error text must not be stored")
        } catch {}
        let value = try await store.snapshot(tools: ["get_project"])
        XCTAssertEqual(value.tools[0].calls, 0)
    }
    private func snapshot(_ store: AgentUsageStore) async throws -> AgentUsageSnapshot { try await store.snapshot(tools: ["unused"]) }
    private func temporary() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
}

private extension JSONDecoder {
    static var isoDates: JSONDecoder { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }
}
