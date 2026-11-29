import Foundation
import XCTest
@testable import AgentShelfGitHub

final class ProcessRunnerTests: XCTestCase {
    private func run(_ directory: URL, name: String, timeout: TimeInterval = 4) async throws -> ProcessOutput {
        let script = #"touch "$2"; while [ ! -e "$1" ]; do /bin/sleep 0.02; done"#
        return try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "probe", directory.appendingPathComponent("release").path,
                        directory.appendingPathComponent(name).path], timeout: timeout)
    }

    private func waitForMarkers(_ directory: URL, count: Int) async throws {
        let until = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < until {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            if names.filter({ $0.hasPrefix("started-") }).count >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Independent processes were serialized before reaching their release barrier")
    }

    func testIndependentRequestsReachBarrierConcurrently() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tasks = (0..<3).map { index in Task { try await self.run(directory, name: "started-\(index)") } }
        defer {
            try? Data().write(to: directory.appendingPathComponent("release"))
            tasks.forEach { $0.cancel() }
            try? FileManager.default.removeItem(at: directory)
        }
        try await waitForMarkers(directory, count: 3)
        try Data().write(to: directory.appendingPathComponent("release"))
        for task in tasks { let output = try await task.value; XCTAssertEqual(output.status, 0) }
    }

    func testQueuedCancellationAndDeadlineDoNotWaitForRunningRequests() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let running = (0..<4).map { index in Task { try await self.run(directory, name: "started-\(index)") } }
        defer {
            try? Data().write(to: directory.appendingPathComponent("release"))
            running.forEach { $0.cancel() }
            try? FileManager.default.removeItem(at: directory)
        }
        try await waitForMarkers(directory, count: 4)
        let queued = Task { try await self.run(directory, name: "cancelled", timeout: 3) }
        try await Task.sleep(for: .milliseconds(60))
        queued.cancel()
        let started = ContinuousClock.now
        do { _ = try await queued.value; XCTFail("Expected queued cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
        do { _ = try await run(directory, name: "expired", timeout: 0.15); XCTFail("Expected queue timeout") }
        catch { XCTAssertEqual(error as? GitHubError, .timeout) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("cancelled").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("expired").path))
        try Data().write(to: directory.appendingPathComponent("release"))
        for task in running { let output = try await task.value; XCTAssertEqual(output.status, 0) }
    }
}
