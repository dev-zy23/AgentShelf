import XCTest
@testable import AgentShelfGitHub

final class AccountCatalogTests: XCTestCase {
    private let sha = String(repeating: "b", count: 40)

    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-AccountTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: value) }
        return value
    }

    private func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    @discardableResult
    private func fixture(_ value: Any, name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try JSONSerialization.data(withJSONObject: value).write(to: url, options: .atomic)
        return url
    }

    private func executable(_ body: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("fake-gh")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func account(_ id: Int64, login: String = "dev-zy23") -> [String: Any] {
        ["id": id, "login": login, "name": NSNull(), "html_url": "https://github.com/\(login)"]
    }

    private func repository(_ id: Int64, private isPrivate: Bool = false, defaultBranch: String? = "main") -> [String: Any] {
        ["id": id, "full_name": "dev-zy23/repo\(id)", "name": "repo\(id)", "private": isPrivate,
         "default_branch": defaultBranch as Any? ?? NSNull(), "html_url": "https://github.com/dev-zy23/repo\(id)"]
    }

    private func branch(_ index: Int) -> [String: Any] { ["name": "feature/中文\(index)", "protected": index % 2 == 0] }

    private func commit(_ title: String = "保存中文记录") -> [String: Any] {
        ["sha": sha, "html_url": "https://github.com/dev-zy23/demo/commit/\(sha)",
         "commit": ["message": title, "author": ["name": "测试", "date": "2026-11-29T01:02:03Z"]],
         "files": [["filename": "README.md", "status": "modified", "additions": 1, "deletions": 0]]]
    }

    private func routingPrefix(in directory: URL) -> String {
        """
        printf '%s\\n' "$@" >> \(quote(directory.appendingPathComponent("arguments.txt").path))
        endpoint=''
        selected_page=1
        for argument in "$@"; do
          case "$argument" in
            user|user/repos|repos/*) endpoint="$argument";;
            page=*) selected_page=${argument#page=};;
          esac
        done
        """
    }

    func testAccountCatalogLoadsAccessiblePrivateAndPublicRepositoriesAcrossPages() async throws {
        let dir = try directory()
        let user = try fixture(account(123), name: "account.json", in: dir)
        let first = try fixture((1...100).map { repository(Int64($0), private: $0 % 2 == 0) }, name: "repos1.json", in: dir)
        let second = try fixture([repository(101, private: true, defaultBranch: nil)], name: "repos2.json", in: dir)
        let binary = try executable(routingPrefix(in: dir) + """

        case "$endpoint" in
          user) exec /bin/cat \(quote(user.path));;
          user/repos)
            case "$selected_page" in
              1) exec /bin/cat \(quote(first.path));;
              2) exec /bin/cat \(quote(second.path));;
              *) exit 99;;
            esac;;
          *) exit 99;;
        esac
        """, in: dir)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let userValue = try await service.authenticatedAccount()
        XCTAssertEqual(userValue, GitHubAccount(id: 123, login: "dev-zy23", name: nil, htmlURL: "https://github.com/dev-zy23"))
        let repos = try await service.repositories(accountID: 123)
        XCTAssertEqual(repos.count, 101)
        XCTAssertTrue(repos[1].isPrivate)
        XCTAssertFalse(repos[0].isPrivate)
        XCTAssertNil(repos.last?.defaultBranch)
        let arguments = try String(contentsOf: dir.appendingPathComponent("arguments.txt"), encoding: .utf8)
        for expected in ["--method\nGET", "visibility=all", "affiliation=owner,collaborator,organization_member", "sort=updated", "per_page=100", "page=2"] {
            XCTAssertTrue(arguments.contains(expected), expected)
        }
        XCTAssertFalse(arguments.contains("type="), "GitHub rejects combining type with visibility or affiliation")
    }

    func testBranchesLoadBeyondFirstPageAndEmptyRepositoryHasNoBranches() async throws {
        let dir = try directory()
        let first = try fixture((0..<100).map(branch), name: "branches1.json", in: dir)
        let second = try fixture([branch(100)], name: "branches2.json", in: dir)
        let binary = try executable(routingPrefix(in: dir) + """

        case "$endpoint:$selected_page" in
          repos/dev-zy23/demo/branches:1) exec /bin/cat \(quote(first.path));;
          repos/dev-zy23/demo/branches:2) exec /bin/cat \(quote(second.path));;
          repos/dev-zy23/empty/branches:1) echo '[]';;
          *) exit 99;;
        esac
        """, in: dir)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let branches = try await service.branches(repository: "dev-zy23/demo")
        XCTAssertEqual(branches.count, 101)
        XCTAssertEqual(branches.last?.name, "feature/中文100")
        XCTAssertEqual(branches.first?.isProtected, true)
        let empty = try await service.branches(repository: "dev-zy23/empty")
        XCTAssertTrue(empty.isEmpty)
    }

    func testEmptyRepositoryCatalogAndMalformedCatalogAreDistinct() async throws {
        let dir = try directory()
        let binary = try executable("echo '[]'", in: dir)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let empty = try await service.repositories()
        XCTAssertTrue(empty.isEmpty)
        for response in ["not-json", "{}", "[{\"name\":\"partial\"}]"] {
            _ = try executable("printf '%s' \(quote(response))", in: dir)
            do { _ = try await service.repositories(); XCTFail("Expected invalid response") }
            catch { XCTAssertEqual(error as? GitHubError, .invalidResponse) }
            do { _ = try await service.branches(repository: "dev-zy23/demo"); XCTFail("Expected invalid response") }
            catch { XCTAssertEqual(error as? GitHubError, .invalidResponse) }
        }
    }

    func testCatalogErrorsDistinguishAuthenticationPermissionAndOffline() async throws {
        let dir = try directory()
        let binary = try executable("exit 1", in: dir)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        let errors: [(String, GitHubError)] = [
            ("HTTP 401: Bad credentials", .authentication),
            ("HTTP 403: Resource not accessible by personal access token", .forbidden),
            ("error connecting to api.github.com\\ncheck your internet connection", .network)
        ]
        for (message, expected) in errors {
            _ = try executable("printf '%s' \(quote(message)) >&2\nexit 1", in: dir)
            do { _ = try await service.authenticatedAccount(); XCTFail("Expected failure") }
            catch { XCTAssertEqual(error as? GitHubError, expected) }
            do { _ = try await service.repositories(); XCTFail("Expected failure") }
            catch { XCTAssertEqual(error as? GitHubError, expected) }
            do { _ = try await service.branches(repository: "dev-zy23/demo"); XCTFail("Expected failure") }
            catch { XCTAssertEqual(error as? GitHubError, expected) }
        }
    }

    func testCatalogDeadlineCoversAllPages() async throws {
        let dir = try directory()
        let response = try fixture((1...100).map { repository(Int64($0)) }, name: "repos.json", in: dir)
        let binary = try executable("/bin/sleep 0.08\nexec /bin/cat \(quote(response.path))", in: dir)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary, timeout: 0.15)
        let started = Date()
        do { _ = try await service.repositories(); XCTFail("Expected shared pagination deadline") }
        catch { XCTAssertEqual(error as? GitHubError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testCatalogLimitReportsFailureRatherThanReturningPartialList() async throws {
        let dir = try directory()
        let response = try fixture((1...100).map { repository(Int64($0)) }, name: "repos.json", in: dir)
        let binary = try executable("exec /bin/cat \(quote(response.path))", in: dir)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        do { _ = try await service.repositories(); XCTFail("Expected explicit catalog limit") }
        catch { XCTAssertEqual(error as? GitHubError, .catalogLimit) }
    }

    func testAccountScopedCommitCachesAreIsolatedFromOtherAccountsAndLegacyCLI() async throws {
        let dir = try directory()
        let user = try fixture(account(10), name: "account.json", in: dir)
        let list = try fixture([commit("Legacy")], name: "list.json", in: dir)
        let detail = try fixture(commit("Account A"), name: "detail.json", in: dir)
        let binary = try executable(routingPrefix(in: dir) + """

        case "$endpoint" in
          user) exec /bin/cat \(quote(user.path));;
          repos/dev-zy23/demo/commits) exec /bin/cat \(quote(list.path));;
          repos/dev-zy23/demo/commits/*) exec /bin/cat \(quote(detail.path));;
          *) exit 99;;
        esac
        """, in: dir)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        _ = try await service.recent(repository: "dev-zy23/demo", branch: "main")
        let beforeAccount = await service.cached(repository: "dev-zy23/demo", branch: "main", accountID: 10)
        XCTAssertNil(beforeAccount)
        try fixture([commit("Account A")], name: "list.json", in: dir)
        _ = try await service.recent(repository: "dev-zy23/demo", branch: "main", accountID: 10)
        _ = try await service.detail(repository: "dev-zy23/demo", sha: sha, accountID: 10)
        let missingB = await service.cachedDetail(repository: "dev-zy23/demo", sha: sha, accountID: 20)
        XCTAssertNil(missingB)
        try fixture(account(20, login: "second-user"), name: "account.json", in: dir)
        try fixture([commit("Account B")], name: "list.json", in: dir)
        try fixture(commit("Account B"), name: "detail.json", in: dir)
        _ = try await service.recent(repository: "dev-zy23/demo", branch: "main", accountID: 20)
        _ = try await service.detail(repository: "dev-zy23/demo", sha: sha, accountID: 20)
        let reopened = GitHubService(cacheDirectory: dir, executableURL: binary)
        let legacy = await reopened.cached(repository: "dev-zy23/demo", branch: "main")
        let first = await reopened.cached(repository: "dev-zy23/demo", branch: "main", accountID: 10)
        let second = await reopened.cached(repository: "dev-zy23/demo", branch: "main", accountID: 20)
        let firstDetail = await reopened.cachedDetail(repository: "dev-zy23/demo", sha: sha, accountID: 10)
        let secondDetail = await reopened.cachedDetail(repository: "dev-zy23/demo", sha: sha, accountID: 20)
        XCTAssertEqual(legacy?.commits.first?.title, "Legacy")
        XCTAssertEqual(first?.commits.first?.title, "Account A")
        XCTAssertEqual(second?.commits.first?.title, "Account B")
        XCTAssertEqual(firstDetail?.summary.title, "Account A")
        XCTAssertEqual(secondDetail?.summary.title, "Account B")
        do { _ = try await service.recent(repository: "dev-zy23/demo", branch: "main", accountID: 10); XCTFail("Expected changed account") }
        catch { XCTAssertEqual(error as? GitHubError, .authorizationChanged) }
    }

    func testExternalAccountSwitchDuringRequestDoesNotPublishOrCacheOldAccountResults() async throws {
        let dir = try directory()
        let user = try fixture(account(10), name: "account.json", in: dir)
        let other = try fixture(account(20), name: "other.json", in: dir)
        let list = try fixture([commit()], name: "list.json", in: dir)
        let binary = try executable(routingPrefix(in: dir) + """

        case "$endpoint" in
          user) exec /bin/cat \(quote(user.path));;
          user/repos)
            /bin/cp \(quote(other.path)) \(quote(user.path))
            echo '[]';;
          repos/dev-zy23/demo/commits)
            /bin/cp \(quote(other.path)) \(quote(user.path))
            exec /bin/cat \(quote(list.path));;
          *) exit 99;;
        esac
        """, in: dir)
        let service = GitHubService(cacheDirectory: dir, executableURL: binary)
        do { _ = try await service.repositories(accountID: 10); XCTFail("Expected changed account") }
        catch { XCTAssertEqual(error as? GitHubError, .authorizationChanged) }
        try fixture(account(10), name: "account.json", in: dir)
        do { _ = try await service.recent(repository: "dev-zy23/demo", branch: "main", accountID: 10); XCTFail("Expected changed account") }
        catch { XCTAssertEqual(error as? GitHubError, .authorizationChanged) }
        let cached = await service.cached(repository: "dev-zy23/demo", branch: "main", accountID: 10)
        XCTAssertNil(cached)
    }
}
