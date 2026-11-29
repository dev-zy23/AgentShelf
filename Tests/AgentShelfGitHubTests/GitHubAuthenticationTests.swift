import XCTest
import Darwin
@testable import AgentShelfGitHub

final class GitHubAuthenticationTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-AuthTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private func executable(in directory: URL, body: String) throws -> URL {
        let url = directory.appendingPathComponent("fake-gh")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func collect(_ authentication: GitHubAuthentication) async throws -> [GitHubAuthEvent] {
        var events: [GitHubAuthEvent] = []
        for try await event in await authentication.start() { events.append(event) }
        return events
    }

    func testDeviceCodeArrivesBeforeExitWithoutTTYOrInputAndOnlyKnownEventsEscape() async throws {
        let dir = try directory()
        let captured = dir.appendingPathComponent("arguments.txt")
        let environment = dir.appendingPathComponent("environment.txt")
        let gate = dir.appendingPathComponent("continue")
        let binary = try executable(in: dir, body: """
            printf '%s\\n' "$@" > \(quote(captured.path))
            printf '%s\\n' "$GH_BROWSER" "$NO_COLOR" > \(quote(environment.path))
            if [ -t 0 ] || [ -t 1 ] || [ -t 2 ]; then exit 9; fi
            /bin/cat >/dev/null
            printf '! First copy your one-time code: AB' >&2
            /bin/sleep 0.04
            printf 'CD-1234\\n' >&2
            printf 'Open this URL to continue in your web browser: https://github.com/login/device\\n' >&2
            while [ ! -f \(quote(gate.path)) ]; do /bin/sleep 0.02; done
            echo 'ghp_this_must_never_be_exposed' >&2
            echo 'Authentication complete.' >&2
            """)
        let authentication = GitHubAuthentication(executableURL: binary, timeout: 2)
        var events: [GitHubAuthEvent] = []
        for try await event in await authentication.start() {
            events.append(event)
            if case let .deviceCode(code, url) = event {
                XCTAssertEqual(code, "ABCD-1234")
                XCTAssertEqual(url.absoluteString, "https://github.com/login/device")
                // The fake command cannot exit before this event reaches the consumer.
                try Data().write(to: gate)
            }
        }
        XCTAssertEqual(events, [.started, .deviceCode("ABCD-1234", URL(string: "https://github.com/login/device")!), .completed])
        XCTAssertFalse(String(describing: events).contains("ghp_"))
        let arguments = try String(contentsOf: captured, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertEqual(Array(arguments.prefix(2)), ["auth", "login"])
        XCTAssertTrue(arguments.contains("--web"))
        XCTAssertTrue(arguments.contains("--skip-ssh-key"))
        XCTAssertTrue(arguments.contains("ssh"))
        XCTAssertFalse(arguments.contains("--with-token"))
        XCTAssertFalse(arguments.contains("--insecure-storage"))
        XCTAssertFalse(arguments.contains("logout"))
        XCTAssertEqual(try String(contentsOf: environment, encoding: .utf8), "/usr/bin/open\n1\n")
    }

    func testCancellationTerminatesPollingProcessWithoutLoggingOutOrChangingExistingData() async throws {
        let dir = try directory()
        let unchanged = dir.appendingPathComponent("existing-auth.txt")
        let pidFile = dir.appendingPathComponent("pid.txt")
        try Data("existing-account".utf8).write(to: unchanged)
        let binary = try executable(in: dir, body: """
            echo $$ > \(quote(pidFile.path))
            echo '! First copy your one-time code: EFGH-5678' >&2
            echo 'Open this URL to continue in your web browser: https://github.com/login/device' >&2
            exec /bin/sleep 30
            """)
        let authentication = GitHubAuthentication(executableURL: binary)
        let started = Date()
        do {
            for try await event in await authentication.start() {
                if case .deviceCode = event { await authentication.cancel() }
                if case .completed = event { XCTFail("Cancelled authorization cannot complete") }
            }
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(try Data(contentsOf: unchanged), Data("existing-account".utf8))
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), -1, "await cancel() must return after the authentication child exits")
    }

    func testTimeoutTerminatesChildAndReturnsPromptly() async throws {
        let dir = try directory()
        let pidFile = dir.appendingPathComponent("pid.txt")
        let binary = try executable(in: dir, body: """
            echo $$ > \(quote(pidFile.path))
            exec /bin/sleep 30
            """)
        let authentication = GitHubAuthentication(executableURL: binary, timeout: 0.3)
        let started = Date()
        do { _ = try await collect(authentication); XCTFail("Expected timeout") }
        catch { XCTAssertEqual(error as? GitHubError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        // A cold-started shell may be terminated before its first instruction.
        // If the fixture ran, its recorded child must already be gone.
        if FileManager.default.fileExists(atPath: pidFile.path) {
            let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
            XCTAssertEqual(kill(pid, 0), -1)
        }
    }

    func testConcurrentCancellationWaitsForTheSameChildToExit() async throws {
        let dir = try directory()
        let pidFile = dir.appendingPathComponent("pid.txt")
        let binary = try executable(in: dir, body: """
            trap '' TERM
            echo $$ > \(quote(pidFile.path))
            echo '! First copy your one-time code: ABCD-1234' >&2
            echo 'Open this URL to continue in your web browser: https://github.com/login/device' >&2
            while :; do :; done
            """)
        let authentication = GitHubAuthentication(executableURL: binary)
        do {
            for try await event in await authentication.start() {
                if case .deviceCode = event {
                    let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
                    let cancellationStarted = Date()
                    let first = Task { await authentication.cancel(); return kill(pid, 0) }
                    try await Task.sleep(nanoseconds: 50_000_000)
                    let second = Task { await authentication.cancel(); return kill(pid, 0) }
                    let secondProbe = await second.value
                    let firstProbe = await first.value
                    XCTAssertEqual(secondProbe, -1, "A concurrent cancel must not return while the first cancellation is still reaping the child")
                    XCTAssertEqual(firstProbe, -1)
                    XCTAssertGreaterThan(Date().timeIntervalSince(cancellationStarted), 0.25,
                        "The code event confirms the TERM trap is installed; cancellation must reach KILL escalation")
                }
            }
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
    }

    func testNetworkAndAuthenticationFailuresNeverExposeRawErrorOrToken() async throws {
        let dir = try directory()
        let cases: [(String, GitHubError)] = [
            ("HTTP 401: bad credentials ghp_private_secret", .authentication),
            ("could not resolve host api.github.com ghp_private_secret", .network),
            ("code has expired ghp_private_secret", .timeout),
            ("unknown flag: --skip-ssh-key ghp_private_secret", .commandFailed)
        ]
        for (message, expected) in cases {
            let binary = try executable(in: dir, body: "printf '%s\\n' \(quote(message)) >&2\nexit 1")
            let authentication = GitHubAuthentication(executableURL: binary)
            do { _ = try await collect(authentication); XCTFail("Expected failure") }
            catch {
                XCTAssertEqual(error as? GitHubError, expected)
                XCTAssertFalse(error.localizedDescription.contains("ghp_private_secret"))
            }
        }
    }

    func testMissingExecutableAndExitZeroWithoutDeviceFlowAreNotSuccess() async throws {
        let dir = try directory()
        do {
            _ = try await collect(GitHubAuthentication(executableURL: dir.appendingPathComponent("missing")))
            XCTFail("Expected missing gh")
        } catch { XCTAssertEqual(error as? GitHubError, .missingCLI) }
        let binary = try executable(in: dir, body: "echo 'Logged in! ghp_do_not_leak' >&2")
        do { _ = try await collect(GitHubAuthentication(executableURL: binary)); XCTFail("Expected unsupported output") }
        catch { XCTAssertEqual(error as? GitHubError, .invalidResponse) }
    }

    func testNonOfficialVerificationURLsAreNeverReturnedOrOpened() async throws {
        let dir = try directory()
        for url in ["https://github.com.evil.test/login/device", "https://github.com/login/device?token=secret", "http://github.com/login/device"] {
            let binary = try executable(in: dir, body: "echo '! First copy your one-time code: ABCD-1234' >&2\necho \(quote("Open this URL: " + url)) >&2")
            let authentication = GitHubAuthentication(executableURL: binary)
            do {
                for try await event in await authentication.start() {
                    if case .deviceCode = event { XCTFail("Unexpected URL: \(url)") }
                }
                XCTFail("Expected unsupported URL")
            } catch { XCTAssertEqual(error as? GitHubError, .invalidResponse) }
        }
    }

    func testReplacingAStreamCancelsOnlyItsOwnOperation() async throws {
        let dir = try directory()
        let gate = dir.appendingPathComponent("finish-new-login")
        let binary = try executable(in: dir, body: """
            echo '! First copy your one-time code: ABCD-1234' >&2
            echo 'Open this URL to continue in your web browser: https://github.com/login/device' >&2
            while [ ! -f \(quote(gate.path)) ]; do /bin/sleep 0.02; done
            """)
        let authentication = GitHubAuthentication(executableURL: binary, timeout: 2)
        let firstStream = await authentication.start()
        let first = Task {
            do { for try await _ in firstStream {}; return false }
            catch { return error is CancellationError }
        }
        var latestEvents: [GitHubAuthEvent] = []
        for try await event in await authentication.start() {
            latestEvents.append(event)
            if case .deviceCode = event {
                let firstWasCancelled = await first.value
                XCTAssertTrue(firstWasCancelled, "The superseded stream must cancel without cancelling this operation")
                try Data().write(to: gate)
            }
        }
        XCTAssertEqual(latestEvents.last, .completed)
    }

    func testEnvironmentTokenFailureExplainsHowToUseExistingConnectionWithoutRevealingValue() async throws {
        let dir = try directory()
        let binary = try executable(in: dir, body: "echo 'The value of the GH_TOKEN environment variable is being used for authentication. token-secret' >&2\nexit 1")
        do { _ = try await collect(GitHubAuthentication(executableURL: binary)); XCTFail("Expected environment conflict") }
        catch {
            XCTAssertTrue(error.localizedDescription.contains("已有连接"))
            XCTAssertFalse(error.localizedDescription.contains("token-secret"))
        }
    }
}
