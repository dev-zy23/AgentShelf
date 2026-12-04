import XCTest
@testable import AgentShelfGitHub

final class GitHubServiceTests: XCTestCase {
    private let sha = String(repeating: "a", count: 40)

    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-GitHubTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: value) }
        return value
    }

    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private func executable(in directory: URL, body: String) throws -> URL {
        let url = directory.appendingPathComponent("fake-gh")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func countedExecutable(in directory: URL, body: String) throws -> URL {
        let counter = directory.appendingPathComponent("request-count")
        return try executable(in: directory, body: """
        counter=\(quote(counter.path))
        count=0
        if [ -f "$counter" ]; then count=$(/bin/cat "$counter"); fi
        count=$((count + 1))
        printf '%s' "$count" > "$counter"
        \(body)
        """)
    }

    private func requestCount(in directory: URL) -> Int {
        Int((try? String(contentsOf: directory.appendingPathComponent("request-count"), encoding: .utf8)) ?? "") ?? 0
    }

    private func commit(files: [[String: Any]]? = nil, message: String = "feat: 保存中文问答\n\n正文") -> [String: Any] {
        var result: [String: Any] = ["sha": sha, "html_url": "https://github.com/dev-zy23/demo/commit/\(sha)",
            "commit": ["message": message, "author": ["name": "测试用户", "date": "2026-11-29T01:02:03Z"]]]
        if let files { result["files"] = files }
        return result
    }

    private func fixture(_ object: Any, in directory: URL, name: String = "response.json") throws -> URL {
        let file = directory.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        return file
    }

    func testRecentUsesExplicitGETAndLiteralBranchAndPreservesCacheOnFailure() async throws {
        let dir = try directory()
        let response = try fixture([commit()], in: dir)
        let args = dir.appendingPathComponent("args.txt")
        let binary = try executable(in: dir, body: "printf '%s\\n' \"$@\" > \(quote(args.path))\n/bin/cat \(quote(response.path))")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let branch = "feature/中文;$(touch ignored)"
        let snapshot = try await service.recent(repository: "dev-zy23/demo", branch: branch)
        XCTAssertEqual(snapshot.commits.count, 1)
        XCTAssertEqual(snapshot.commits.first?.title, "feat: 保存中文问答")
        XCTAssertEqual(snapshot.commits.first?.shortSHA, "aaaaaaa")
        let captured = try String(contentsOf: args, encoding: .utf8).components(separatedBy: .newlines)
        XCTAssertTrue(captured.contains("--method"))
        XCTAssertTrue(captured.contains("GET"))
        XCTAssertTrue(captured.contains("sha=" + branch))
        XCTAssertTrue(captured.contains("per_page=30"))
        _ = try executable(in: dir, body: "echo 'dial tcp: network is unreachable' >&2\nexit 1")
        do { _ = try await service.recent(repository: "dev-zy23/demo", branch: branch); XCTFail("Expected offline error") }
        catch { XCTAssertEqual(error as? GitHubError, .network) }
        let reopened = GitHubService(cacheDirectory: dir, executableURL: binary)
        let cached = await reopened.cached(repository: "dev-zy23/demo", branch: branch)
        XCTAssertEqual(cached?.commits, snapshot.commits)
        XCTAssertEqual(cached?.repository, "dev-zy23/demo")
    }

    func testCommitDetailLoadsAllFourFilePagesAndCanReopenOffline() async throws {
        let dir = try directory()
        let files: [[String: Any]] = (0..<301).map { ["filename": "Sources/中文\($0).swift", "status": "modified", "additions": 2, "deletions": 1] }
        var cases = "selected_page=1\nfor argument in \"$@\"; do\ncase \"$argument\" in page=*) selected_page=${argument#page=};; esac\ndone\ncase \"$selected_page\" in\n"
        for page in 1...4 {
            let start = (page - 1) * 100
            let response = try fixture(commit(files: Array(files[start..<min(start + 100, files.count)])), in: dir, name: "page\(page).json")
            cases += "\(page)) /bin/cat \(quote(response.path));;\n"
        }
        cases += "*) exit 1;;\nesac"
        let args = dir.appendingPathComponent("detail-args.txt")
        let binary = try executable(in: dir, body: "printf '%s\\n' \"$@\" >> \(quote(args.path))\n" + cases)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let detail = try await service.detail(repository: "dev-zy23/demo", sha: "aaaaaaa")
        XCTAssertEqual(detail.files.count, 301)
        XCTAssertEqual(detail.files.last?.filename, "Sources/中文300.swift")
        XCTAssertFalse(detail.filesTruncated)
        let captured = try String(contentsOf: args, encoding: .utf8)
        XCTAssertTrue(captured.contains("per_page=100"))
        XCTAssertTrue(captured.contains("page=4"))
        try FileManager.default.removeItem(at: binary)
        let reopened = GitHubService(cacheDirectory: dir, executableURL: binary)
        let cached = await reopened.cachedDetail(repository: "dev-zy23/demo", sha: "aaaaaaa")
        XCTAssertEqual(cached, detail)
        let full = await reopened.cachedDetail(repository: "dev-zy23/demo", sha: sha)
        XCTAssertEqual(full, detail)
    }

    func testMissingAuthenticationAndNetworkAreDistinctAndDoNotExposeRawError() async throws {
        let dir = try directory()
        let missing = GitHubService(cacheDirectory: dir, executableURL: dir.appendingPathComponent("missing"))
        let missingStatus = await missing.connectionStatus()
        XCTAssertFalse(missingStatus.isConnected)
        XCTAssertTrue(missingStatus.message.contains("未找到"))
        let binary = try executable(in: dir, body: "echo 'HTTP 401: Bad credentials secret-token-value' >&2\nexit 1")
        let auth = GitHubService(cacheDirectory: dir, executableURL: binary)
        let authStatus = await auth.connectionStatus()
        XCTAssertTrue(authStatus.message.contains("认证"))
        XCTAssertFalse(authStatus.message.contains("secret-token-value"))
        do { _ = try await auth.recent(repository: "dev-zy23/demo", branch: "main"); XCTFail("Expected authentication failure") }
        catch { XCTAssertEqual(error as? GitHubError, .authentication) }
        for message in [
            "error connecting to api.github.com: dial tcp: no such host",
            "error connecting to api.github.com\ncheck your internet connection or https://githubstatus.com",
            "check your internet connection or https://githubstatus.com",
            "temporary failure in name resolution"
        ] {
            _ = try executable(in: dir, body: "printf '%s\\n' \(quote(message)) >&2\nexit 1")
            let offline = await auth.connectionStatus()
            XCTAssertTrue(offline.message.contains("网络"), message)
            do { _ = try await auth.recent(repository: "dev-zy23/demo", branch: "main"); XCTFail("Expected network failure: \(message)") }
            catch { XCTAssertEqual(error as? GitHubError, .network, message) }
        }
    }

    func testHTTP502And503ReportTemporaryServiceFailureAndPreserveCachedData() async throws {
        let dir = try directory()
        let response = try fixture([commit()], in: dir)
        let binary = try executable(in: dir, body: "/bin/cat \(quote(response.path))")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let initial = try await service.recent(repository: "dev-zy23/demo", branch: "main")
        for status in [502, 503] {
            let message = "gh: service unavailable (HTTP \(status))\nGeneric proxy hint: run gh auth login"
            _ = try executable(in: dir, body: "printf '%s\\n' \(quote(message)) >&2\nexit 1")
            do { _ = try await service.recent(repository: "dev-zy23/demo", branch: "main"); XCTFail("Expected temporary server error") }
            catch { XCTAssertEqual(error as? GitHubError, .serviceUnavailable) }
            let connection = await service.connectionStatus()
            XCTAssertTrue(connection.message.contains("稍后重试"))
            XCTAssertFalse(connection.message.contains("重新绑定"))
            XCTAssertFalse(connection.message.contains("gh auth status"))
            do { _ = try await service.request(endpoint: "user"); XCTFail("Expected preserved server response") }
            catch let failure as GitHubRequestFailure {
                XCTAssertEqual(failure.statusCode, status)
                XCTAssertEqual(failure.error, .serviceUnavailable)
            }
            let cached = await service.cached(repository: "dev-zy23/demo", branch: "main")
            XCTAssertEqual(cached?.commits, initial.commits)
        }
    }

    func testActualHTTPAuthenticationPermissionAndMissingStatusRemainDistinctFromServerAndNetwork() async throws {
        let dir = try directory()
        let binary = try executable(in: dir, body: "exit 1")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let cases: [(String, GitHubError)] = [
            ("gh: Bad credentials (HTTP 401), trace id 503", .authentication),
            ("HTTP/2 403 Forbidden, trace id 401", .forbidden),
            ("HTTP 404 Not Found, trace id 502", .notFound),
            ("connection failed: proxy refused the connection", .network),
            ("unrecognized command failure, trace id 503601", .commandFailed)
        ]
        for (message, expected) in cases {
            _ = try executable(in: dir, body: "printf '%s\\n' \(quote(message)) >&2\nexit 1")
            do { _ = try await service.recent(repository: "dev-zy23/demo", branch: "main"); XCTFail("Expected \(expected)") }
            catch { XCTAssertEqual(error as? GitHubError, expected) }
        }
    }

    func testReadOnlyGETRecoversOnceFromExplicitTransientTransportAndServerFailures() async throws {
        let dir = try directory()
        let response = try fixture([commit()], in: dir)
        for message in ["unexpected EOF", "proxyconnect tcp: EOF", "stream error: stream ID 401; INTERNAL_ERROR; trace 503; received from peer",
                        "http2: server sent GOAWAY and closed the connection", "gh: Bad Gateway (HTTP 502)"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("request-count"))
            let binary = try countedExecutable(in: dir, body: """
            if [ "$count" = 1 ]; then printf '%s\\n' \(quote(message)) >&2; exit 1; fi
            /bin/cat \(quote(response.path))
            """)
            let service = GitHubService(cacheDirectory: dir, executableURL: binary)
            let result = try await service.recent(repository: "dev-zy23/demo", branch: "main")
            XCTAssertEqual(result.commits.first?.sha, sha)
            XCTAssertEqual(requestCount(in: dir), 2, message)
        }
    }

    func testPUTAndAuthenticationCommandsNeverRetryUncertainTransportFailure() async throws {
        let dir = try directory()
        let binary = try countedExecutable(in: dir, body: "echo 'unexpected EOF' >&2\nexit 1")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        do {
            _ = try await service.request(method: "PUT", endpoint: "repos/test/site/contents/content.json")
            XCTFail("Expected an uncertain write transport failure")
        } catch let failure as GitHubRequestFailure {
            XCTAssertEqual(failure.error, .network)
        }
        XCTAssertEqual(requestCount(in: dir), 1, "A failed PUT must never be repeated")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("request-count"))
        let status = await service.connectionStatus()
        XCTAssertFalse(status.isConnected)
        XCTAssertTrue(status.message.contains("网络"))
        XCTAssertEqual(requestCount(in: dir), 1, "An auth operation is not a read-only API GET")
    }

    func testAuthenticationPermissionUnknownAndOtherHTTP4xxFailuresAreNotRetried() async throws {
        let dir = try directory()
        let cases: [(String, GitHubError)] = [
            ("gh: Bad credentials (HTTP 401)", .authentication),
            ("gh: Forbidden (HTTP 403)", .forbidden),
            ("gh: Not Found (HTTP 404)", .notFound),
            ("HTTP 429 Too Many Requests, unexpected EOF, trace 503", .commandFailed),
            ("unclassified failure, trace 401403404503", .commandFailed)
        ]
        for (message, expected) in cases {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("request-count"))
            let binary = try countedExecutable(in: dir, body: "printf '%s\\n' \(quote(message)) >&2\nexit 1")
            let service = GitHubService(cacheDirectory: dir, executableURL: binary)
            do { _ = try await service.recent(repository: "dev-zy23/demo", branch: "main"); XCTFail("Expected \(expected)") }
            catch { XCTAssertEqual(error as? GitHubError, expected) }
            XCTAssertEqual(requestCount(in: dir), 1, message)
        }
        XCTAssertFalse(GitHubError.commandFailed.localizedDescription.contains("gh auth status"))
        XCTAssertFalse(GitHubError.commandFailed.localizedDescription.contains("重新绑定"))
    }

    func testReadRetryAndBackoffShareTheOriginalTotalDeadline() async throws {
        let dir = try directory()
        let binary = try countedExecutable(in: dir, body: """
        if [ "$count" = 1 ]; then /bin/sleep 0.6; echo 'unexpected EOF' >&2; exit 1; fi
        exec /bin/sleep 10
        """)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary, timeout: 2)
        let started = Date()
        do { _ = try await service.recent(repository: "dev-zy23/demo", branch: "main"); XCTFail("Expected shared deadline") }
        catch { XCTAssertEqual(error as? GitHubError, .timeout) }
        XCTAssertEqual(requestCount(in: dir), 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5, "The second request must only use the budget left by the first request and backoff")
    }

    func testCancellationStopsReadRetryBeforeASecondAttempt() async throws {
        let dir = try directory()
        let started = dir.appendingPathComponent("first-attempt-started")
        let release = dir.appendingPathComponent("release-first-attempt")
        let binary = try countedExecutable(in: dir, body: """
        if [ "$count" = 1 ]; then
          echo 'unexpected EOF' >&2
          : > \(quote(started.path))
          while [ ! -f \(quote(release.path)) ]; do /bin/sleep 0.01; done
        fi
        exit 1
        """)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let task = Task { try await service.recent(repository: "dev-zy23/demo", branch: "main") }
        defer { task.cancel() }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: started.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: started.path) else {
            task.cancel()
            _ = try? await task.value
            XCTFail("The first read attempt did not reach its explicit startup barrier within five seconds")
            return
        }
        XCTAssertEqual(requestCount(in: dir), 1)
        // Hold the first transient failure at the process boundary until the
        // cancellation is set. No scheduler-speed assumption or backoff race.
        task.cancel()
        try Data().write(to: release)
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(requestCount(in: dir), 1)
    }

    func testTimeoutTerminatesChildAndReturnsPromptly() async throws {
        let dir = try directory()
        let binary = try executable(in: dir, body: "exec /bin/sleep 10")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary, timeout: 0.1)
        let started = Date()
        do { _ = try await service.recent(repository: "dev-zy23/demo", branch: "main"); XCTFail("Expected timeout") }
        catch { XCTAssertEqual(error as? GitHubError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testDetailDeadlineCoversAllPages() async throws {
        let dir = try directory()
        let files: [[String: Any]] = (0..<100).map { ["filename": "file\($0).swift", "status": "added", "additions": 1, "deletions": 0] }
        let response = try fixture(commit(files: files), in: dir)
        let binary = try executable(in: dir, body: "/bin/sleep 0.08\nexec /bin/cat \(quote(response.path))")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary, timeout: 0.15)
        let started = Date()
        do { _ = try await service.detail(repository: "dev-zy23/demo", sha: sha); XCTFail("Expected shared pagination deadline") }
        catch { XCTAssertEqual(error as? GitHubError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        let cached = await service.cachedDetail(repository: "dev-zy23/demo", sha: sha)
        XCTAssertNil(cached, "A timed-out partial file list must not be cached as complete")
    }

    func testCancellationTerminatesChild() async throws {
        let dir = try directory()
        let binary = try executable(in: dir, body: "exec /bin/sleep 10")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let task = Task { try await service.recent(repository: "dev-zy23/demo", branch: "main") }
        try await Task.sleep(nanoseconds: 80_000_000)
        let started = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testInvalidInputAndInvalidJSONDoNotReplaceCache() async throws {
        let dir = try directory()
        let response = try fixture([commit()], in: dir)
        let binary = try executable(in: dir, body: "/bin/cat \(quote(response.path))")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        _ = try await service.recent(repository: "dev-zy23/demo", branch: "main")
        do { _ = try await service.recent(repository: "../demo", branch: "main"); XCTFail("Expected invalid repo") }
        catch { XCTAssertEqual(error as? GitHubError, .invalidInput) }
        do { _ = try await service.detail(repository: "dev-zy23/demo", sha: "--bad"); XCTFail("Expected invalid SHA") }
        catch { XCTAssertEqual(error as? GitHubError, .invalidInput) }
        _ = try executable(in: dir, body: "echo 'not JSON'")
        do { _ = try await service.recent(repository: "dev-zy23/demo", branch: "main"); XCTFail("Expected invalid JSON") }
        catch { XCTAssertEqual(error as? GitHubError, .invalidResponse) }
        let cached = await service.cached(repository: "dev-zy23/demo", branch: "main")
        XCTAssertEqual(cached?.commits.count, 1)
        let corrupt = dir.appendingPathComponent("github")
        for file in try FileManager.default.contentsOfDirectory(at: corrupt, includingPropertiesForKeys: nil) {
            try Data("corrupt".utf8).write(to: file)
        }
        let afterCorruption = await service.cached(repository: "dev-zy23/demo", branch: "main")
        XCTAssertNil(afterCorruption)
    }

    func testCacheBoundedToTenRepositoryPages() async throws {
        let dir = try directory()
        let response = try fixture([commit()], in: dir)
        let binary = try executable(in: dir, body: "/bin/cat \(quote(response.path))")
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        for index in 0..<13 { _ = try await service.recent(repository: "dev-zy23/repo\(index)", branch: "main") }
        let pages = try FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("github"), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("page-") }
        XCTAssertEqual(pages.count, 10)
    }
}
