import XCTest
@testable import AgentShelfApp
import AgentShelfGitHub

@MainActor
final class GitHubBrowserModelTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let executable: URL
        let defaults: UserDefaults
        let service: GitHubService
        let model: GitHubBrowserModel
    }

    private func fixture(loadsCommitHistory: Bool = true) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfBrowserTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "AgentShelfBrowserTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        func write(_ value: Any, _ name: String) throws {
            try JSONSerialization.data(withJSONObject: value).write(to: directory.appendingPathComponent(name))
        }
        try write(account(1), "account.json")
        try write([repository("one", id: 1, branch: "main", isPrivate: true), repository("two", id: 2, branch: "develop"), repository("empty", id: 3, branch: "main")], "repos.json")
        try write([["name": "main", "protected": true], ["name": "feature/中文", "protected": false]], "one-branches.json")
        try write([["name": "develop", "protected": false]], "two-branches.json")
        try write([], "empty-branches.json")
        for (name, character) in [("one", "a"), ("feature", "b"), ("two", "c")] {
            let sha = String(repeating: character, count: 40)
            let repo = name == "feature" ? "one" : name
            let commit: [String: Any] = ["sha": sha, "html_url": "https://github.com/test/\(repo)/commit/\(sha)",
                "commit": ["message": "feat: \(name)", "author": ["name": "Tester", "date": "2026-11-29T01:02:03Z"]],
                "files": [["filename": "\(name).swift", "status": "added", "additions": 1, "deletions": 0]]]
            try write([commit], "\(name)-commits.json")
            try write(commit, "\(name)-detail.json")
        }
        let executable = directory.appendingPathComponent("fake-gh")
        let script = """
        #!/bin/sh
        fixture_dir='\(directory.path)'
        if [ -f "$fixture_dir/offline" ]; then
          echo 'error connecting to api.github.com: network is unreachable' >&2
          exit 1
        fi
        endpoint=''
        selected_branch=''
        for argument in "$@"; do
          case "$argument" in
            user|user/repos|repos/*) endpoint="$argument";;
            sha=*) selected_branch="${argument#sha=}";;
          esac
        done
        printf '%s\\n' "$endpoint" >> "$fixture_dir/requests.txt"
        case "$endpoint" in
          user) /bin/cat "$fixture_dir/account.json";;
          user/repos)
            if [ -f "$fixture_dir/delay-repos" ]; then
              /usr/bin/touch "$fixture_dir/repos-started"
              /bin/sleep 0.35
            fi
            /bin/cat "$fixture_dir/repos.json";;
          repos/test/one/branches)
            if [ -f "$fixture_dir/transient-branch-error" ]; then
              /bin/rm "$fixture_dir/transient-branch-error"
              echo 'Get "https://api.github.com/repos/test/one/branches": unexpected EOF' >&2
              exit 1
            fi
            if [ -f "$fixture_dir/branch-error" ]; then
              echo 'HTTP 403 Forbidden' >&2
              exit 1
            fi
            if [ -f "$fixture_dir/delay-one" ]; then
              /usr/bin/touch "$fixture_dir/one-started"
              /bin/sleep 0.35
            fi
            /bin/cat "$fixture_dir/one-branches.json";;
          repos/test/two/branches) /bin/cat "$fixture_dir/two-branches.json";;
          repos/test/empty/branches) /bin/cat "$fixture_dir/empty-branches.json";;
          repos/test/one/commits)
            if [ "$selected_branch" = 'feature/中文' ]; then
              /bin/cat "$fixture_dir/feature-commits.json"
            else
              if [ -f "$fixture_dir/delay-main" ]; then
                /usr/bin/touch "$fixture_dir/main-started"
                /bin/sleep 0.35
              fi
              /bin/cat "$fixture_dir/one-commits.json"
            fi;;
          repos/test/two/commits) /bin/cat "$fixture_dir/two-commits.json";;
          repos/test/one/commits/b*) /bin/cat "$fixture_dir/feature-detail.json";;
          repos/test/one/commits/*) /bin/cat "$fixture_dir/one-detail.json";;
          repos/test/two/commits/*) /bin/cat "$fixture_dir/two-detail.json";;
          *) echo 'HTTP 404' >&2; exit 1;;
        esac
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let service = GitHubService(cacheDirectory: directory, executableURL: executable, timeout: 3)
        let model = GitHubBrowserModel(service: service, defaults: defaults,
            authentication: GitHubAuthentication(executableURL: executable, timeout: 1), openURL: { _ in XCTFail("Current gh identity should not open a browser") }, loadsCommitHistory: loadsCommitHistory)
        return Fixture(directory: directory, executable: executable, defaults: defaults, service: service, model: model)
    }

    private func account(_ id: Int) -> [String: Any] {
        ["id": id, "login": "user\(id)", "name": "User \(id)", "html_url": "https://github.com/user\(id)"]
    }

    private func repository(_ name: String, id: Int, branch: String, isPrivate: Bool = false) -> [String: Any] {
        ["id": id, "full_name": "test/\(name)", "name": name, "private": isPrivate,
         "default_branch": branch, "html_url": "https://github.com/test/\(name)"]
    }

    private func waitFor(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for asynchronous browser state")
    }

    private func restoredModel(_ fixture: Fixture, service: GitHubService? = nil) -> GitHubBrowserModel {
        GitHubBrowserModel(service: service ?? fixture.service, defaults: fixture.defaults,
            openURL: { _ in XCTFail("Startup restore must not begin authorization") }, loadsCommitHistory: false)
    }

    private func saveNondefaultSelection(_ fixture: Fixture) async {
        await fixture.model.bindAccount()
        await fixture.model.chooseRepository("test/one")
        await fixture.model.chooseBranch("feature/中文")
    }

    func testSavedAccountAndSelectionRestoreLocallyWithoutAnyRequest() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        let requests = fixture.directory.appendingPathComponent("requests.txt")
        try Data().write(to: requests)
        let model = restoredModel(fixture)
        await model.restore()
        await Task.yield()
        XCTAssertEqual(model.boundAccount?.id, 1)
        XCTAssertEqual(model.selectedRepository, "test/one")
        XCTAssertEqual(model.selectedBranch, "feature/中文")
        XCTAssertFalse(model.selectionIsReady, "Remembered values are candidates, not verified permissions")
        XCTAssertFalse(model.startupRestoring)
        XCTAssertTrue(model.repositories.isEmpty)
        XCTAssertTrue(model.branches.isEmpty)
        XCTAssertNil(model.snapshot)
        XCTAssertNil(model.requestProgress)
        XCTAssertNil(model.requestStartedAt)
        XCTAssertEqual(try Data(contentsOf: requests), Data(), "Launch and restore must not spawn gh")
    }

    func testManualStartDoesNotSilentlyReplaceRemovedBranchOrItsSavedPreference() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        let saved = fixture.defaults.data(forKey: "github.selection.v1.1")
        try JSONSerialization.data(withJSONObject: [["name": "main", "protected": true]])
            .write(to: fixture.directory.appendingPathComponent("one-branches.json"))
        let model = restoredModel(fixture)
        let started = await model.startLoadingSelection()
        XCTAssertFalse(started)
        XCTAssertFalse(model.selectionIsReady)
        XCTAssertNotNil(model.branchError)
        XCTAssertNil(model.selectedBranch)
        XCTAssertEqual(fixture.defaults.data(forKey: "github.selection.v1.1"), saved)
        await model.chooseBranch("main")
        XCTAssertTrue(model.selectionIsReady)
        XCTAssertEqual(model.selectedBranch, "main")
    }

    func testCancelManualCatalogLoadingSettlesWithoutErrorAndCanStartAgain() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("delay-repos").path, contents: Data())
        let model = restoredModel(fixture)
        let loading = Task { await model.startLoadingSelection() }
        try await waitFor { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("repos-started").path) }
        model.cancelLoadingSelection()
        let started = await loading.value
        XCTAssertFalse(started)
        XCTAssertFalse(model.startupRestoring)
        XCTAssertFalse(model.selectionIsReady)
        XCTAssertNil(model.repositoryError)
        XCTAssertNil(model.branchError)
        XCTAssertNil(model.requestProgress)
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("delay-repos"))
        let restarted = await model.startLoadingSelection()
        XCTAssertTrue(restarted)
        XCTAssertEqual(model.selectedBranch, "feature/中文")
    }

    func testManualStartOnlyPublishesReadySelectionAfterCatalogValidation() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("delay-repos").path, contents: Data())
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("delay-one").path, contents: Data())
        let model = restoredModel(fixture)
        XCTAssertFalse(model.startupRestoring, "Saved preferences must never start loading automatically")
        XCTAssertFalse(model.selectionIsReady)
        XCTAssertEqual(model.selectedRepository, "test/one")
        XCTAssertEqual(model.selectedBranch, "feature/中文")
        XCTAssertNil(model.requestProgress)
        let task = Task { await model.startLoadingSelection() }
        try await waitFor { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("repos-started").path) }
        XCTAssertTrue(model.startupRestoring)
        XCTAssertFalse(model.selectionIsReady)
        XCTAssertEqual(model.selectedRepository, "test/one")
        XCTAssertEqual(model.selectedBranch, "feature/中文")
        XCTAssertEqual(model.requestProgress?.stage, .loadingRepositories)
        XCTAssertNotNil(model.requestStartedAt)
        try await waitFor { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("one-started").path) }
        XCTAssertFalse(model.selectionIsReady)
        XCTAssertEqual(model.selectedRepository, "test/one")
        XCTAssertNil(model.selectedBranch)
        XCTAssertEqual(model.requestProgress?.stage, .loadingBranches)
        _ = await task.value
        XCTAssertFalse(model.startupRestoring)
        XCTAssertTrue(model.selectionIsReady)
        XCTAssertEqual(model.selectionRevision, 1)
        XCTAssertEqual(model.selectedBranch, "feature/中文")
        XCTAssertNil(model.requestProgress)
        XCTAssertNil(model.requestStartedAt)
        XCTAssertNil(model.snapshot, "Website startup must not load obsolete commit history")
        let requests = try String(contentsOf: fixture.directory.appendingPathComponent("requests.txt"), encoding: .utf8)
        XCTAssertFalse(requests.contains("/commits"))
    }

    func testManualStartRecoversFromTransientBranchFailureWithoutRebinding() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        let savedBinding = fixture.defaults.data(forKey: "github.binding.v1")
        let savedSelection = try XCTUnwrap(fixture.defaults.data(forKey: "github.selection.v1.1"))
        let requestsURL = fixture.directory.appendingPathComponent("requests.txt")
        try Data().write(to: requestsURL)
        try Data().write(to: fixture.directory.appendingPathComponent("transient-branch-error"))

        let model = restoredModel(fixture)
        await model.startLoadingSelection()

        XCTAssertTrue(model.selectionIsReady)
        XCTAssertEqual(model.selectedRepository, "test/one")
        XCTAssertEqual(model.selectedBranch, "feature/中文")
        XCTAssertEqual(model.boundAccount?.id, 1)
        XCTAssertFalse(model.identityMismatch)
        XCTAssertFalse(model.startupRestoring)
        XCTAssertNil(model.repositoryError)
        XCTAssertNil(model.branchError)
        XCTAssertNil(model.requestProgress)
        XCTAssertNil(model.snapshot)
        XCTAssertEqual(fixture.defaults.data(forKey: "github.binding.v1"), savedBinding)
        let restoredSelection = try XCTUnwrap(fixture.defaults.data(forKey: "github.selection.v1.1"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: restoredSelection),
                       try JSONDecoder().decode([String: String].self, from: savedSelection))
        let requests = try String(contentsOf: requestsURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(requests.filter { $0 == "repos/test/one/branches" }.count, 2)
        XCTAssertFalse(requests.contains { $0.contains("/commits") })
    }

    func testCancelledManualStartCanBeJoinedAndRetriedExplicitly() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        let saved = try XCTUnwrap(fixture.defaults.data(forKey: "github.selection.v1.1"))
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("delay-repos").path, contents: Data())
        let model = restoredModel(fixture)
        let first = Task { await model.startLoadingSelection() }
        try await waitFor { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("repos-started").path) }
        first.cancel()
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("delay-repos"))
        let replacement = Task { await model.startLoadingSelection() }
        _ = await first.value
        _ = await replacement.value
        XCTAssertTrue(model.selectionIsReady)
        XCTAssertEqual(model.selectedBranch, "feature/中文")
        XCTAssertFalse(model.startupRestoring)
        XCTAssertFalse(model.repositoriesLoading)
        XCTAssertNil(model.repositoryError)
        XCTAssertNil(model.requestProgress)
        let restoredPreference = try XCTUnwrap(fixture.defaults.data(forKey: "github.selection.v1.1"))
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: restoredPreference),
                       try JSONDecoder().decode([String: String].self, from: saved))
    }

    func testBranchRefreshFailurePreservesLastValidatedNondefaultPreference() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        let saved = try XCTUnwrap(fixture.defaults.data(forKey: "github.selection.v1.1"))
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("branch-error").path, contents: Data())
        await fixture.model.refreshRepositories()
        XCTAssertFalse(fixture.model.selectionIsReady)
        XCTAssertNil(fixture.model.selectedBranch)
        XCTAssertNotNil(fixture.model.branchError)
        XCTAssertNil(fixture.model.requestProgress)
        XCTAssertEqual(fixture.defaults.data(forKey: "github.selection.v1.1"), saved, "A failed branch read must not persist branch=nil")
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("branch-error"))
        await fixture.model.refreshRepositories()
        XCTAssertTrue(fixture.model.selectionIsReady)
        XCTAssertEqual(fixture.model.selectedBranch, "feature/中文")
        XCTAssertNil(fixture.model.branchError)
    }

    func testRemovedRepositoryNeverBecomesReadyOnManualStart() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        try JSONSerialization.data(withJSONObject: [repository("two", id: 2, branch: "develop")])
            .write(to: fixture.directory.appendingPathComponent("repos.json"))
        let model = restoredModel(fixture)
        await model.startLoadingSelection()
        XCTAssertFalse(model.selectionIsReady)
        XCTAssertEqual(model.selectionRevision, 0)
        XCTAssertNil(model.selectedRepository)
        XCTAssertNil(model.selectedBranch)
        XCTAssertNotNil(model.repositoryError)
        XCTAssertFalse(model.startupRestoring)
    }

    func testWebsiteBranchChoiceDetectsExternalIdentityChangeBeforeBecomingReady() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        let revision = fixture.model.selectionRevision
        try JSONSerialization.data(withJSONObject: account(2)).write(to: fixture.directory.appendingPathComponent("account.json"))
        await fixture.model.chooseBranch("main")
        XCTAssertTrue(fixture.model.identityMismatch)
        XCTAssertFalse(fixture.model.selectionIsReady)
        XCTAssertEqual(fixture.model.selectionRevision, revision)
        XCTAssertNil(fixture.model.selectedBranch)
        XCTAssertNotNil(fixture.model.bindingError)
    }

    func testManualCatalogTimeoutLeavesExplicitErrorAndStopsProgress() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        await saveNondefaultSelection(fixture)
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("delay-repos").path, contents: Data())
        let service = GitHubService(cacheDirectory: fixture.directory, executableURL: fixture.executable, timeout: 0.1)
        let model = restoredModel(fixture, service: service)
        let start = Date()
        await model.startLoadingSelection()
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5)
        XCTAssertFalse(model.startupRestoring)
        XCTAssertFalse(model.repositoriesLoading)
        XCTAssertFalse(model.selectionIsReady)
        XCTAssertTrue(model.repositoryError?.contains("超时") == true)
        XCTAssertNil(model.requestProgress)
        XCTAssertNil(model.requestStartedAt)
    }

    func testNoSavedBindingSettlesInitialRestoreWithoutNetworkOrSelection() async throws {
        let fixture = try fixture(loadsCommitHistory: false)
        let model = restoredModel(fixture)
        XCTAssertFalse(model.startupRestoring)
        await model.restore()
        XCTAssertFalse(model.startupRestoring)
        XCTAssertNil(model.requestProgress)
        XCTAssertNil(model.boundAccount)
        XCTAssertFalse(model.selectionIsReady)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("requests.txt").path))
    }

    func testExplicitBindingPermissionRepositoryBranchAndCommitFlow() async throws {
        let fixture = try fixture()
        await fixture.model.startLoadingSelection()
        XCTAssertNil(fixture.model.boundAccount, "First launch must not adopt a gh identity silently")
        await fixture.model.bindAccount()
        XCTAssertEqual(fixture.model.boundAccount?.id, 1)
        XCTAssertEqual(fixture.model.repositories.count, 3)
        XCTAssertTrue(fixture.model.repositories[0].isPrivate)
        XCTAssertNil(fixture.model.selectedRepository)
        await fixture.model.chooseRepository("test/one")
        XCTAssertEqual(fixture.model.selectedBranch, "main")
        XCTAssertEqual(fixture.model.snapshot?.commits.first?.title, "feat: one")
        await fixture.model.chooseBranch("feature/中文")
        XCTAssertEqual(fixture.model.snapshot?.branch, "feature/中文")
        XCTAssertEqual(fixture.model.snapshot?.commits.first?.title, "feat: feature")
        await fixture.model.loadCommit(fixture.model.selectedCommit)
        XCTAssertEqual(fixture.model.commitDetail?.files.first?.filename, "feature.swift")
        fixture.model.unbind()
        XCTAssertNil(fixture.model.boundAccount)
        XCTAssertTrue(fixture.model.repositories.isEmpty)
        XCTAssertNil(fixture.model.snapshot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.executable.path), "Local unbind must leave gh intact")
    }

    func testQuickRepositoryAndBranchSwitchesDiscardOldRequests() async throws {
        let fixture = try fixture()
        await fixture.model.bindAccount()
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("delay-one").path, contents: Data())
        let first = Task { await fixture.model.chooseRepository("test/one") }
        try await waitFor { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("one-started").path) }
        await fixture.model.chooseRepository("test/two")
        await first.value
        XCTAssertEqual(fixture.model.selectedRepository, "test/two")
        XCTAssertEqual(fixture.model.branches.map(\.name), ["develop"])
        XCTAssertEqual(fixture.model.snapshot?.repository, "test/two")
        try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent("delay-one"))
        await fixture.model.chooseRepository("test/one")
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("delay-main").path, contents: Data())
        let oldBranch = Task { await fixture.model.chooseBranch("main") }
        try await waitFor { FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent("main-started").path) }
        await fixture.model.chooseBranch("feature/中文")
        await oldBranch.value
        XCTAssertEqual(fixture.model.selectedBranch, "feature/中文")
        XCTAssertEqual(fixture.model.snapshot?.commits.first?.title, "feat: feature")
        XCTAssertFalse(fixture.model.githubLoading)
    }

    func testForceAuthorizationUsesBrowserFlowEvenWithExistingIdentity() async throws {
        let fixture = try fixture()
        let replacement = fixture.directory.appendingPathComponent("next-account.json")
        try JSONSerialization.data(withJSONObject: account(2)).write(to: replacement)
        let originalScript = try String(contentsOf: fixture.executable, encoding: .utf8)
        let prefix = """
        #!/bin/sh
        if [ "$1" = 'auth' ]; then
          printf '%s\\n' '! First copy your one-time code: ABCD-1234' 'https://untrusted.example/login' 'Open this URL to continue: https://github.com/login/device'
          /bin/cp '\(replacement.path)' '\(fixture.directory.appendingPathComponent("account.json").path)'
          exit 0
        fi
        """
        try (prefix + "\n" + originalScript).write(to: fixture.executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.executable.path)
        var opened: [URL] = []
        let model = GitHubBrowserModel(service: fixture.service, defaults: fixture.defaults,
            authentication: GitHubAuthentication(executableURL: fixture.executable, timeout: 2), openURL: { opened.append($0) })
        await model.bindAccount()
        XCTAssertEqual(model.boundAccount?.id, 1)
        XCTAssertTrue(opened.isEmpty)
        await model.bindAccount(forceAuthorization: true)
        XCTAssertEqual(opened.map(\.absoluteString), ["https://github.com/login/device"])
        XCTAssertEqual(model.boundAccount?.id, 2)
        XCTAssertNil(model.bindingError)
        XCTAssertNil(model.deviceCode)
        XCTAssertFalse(model.bindingLoading)
    }

    func testEmptyBranchesClearPreviousCommitAndDetails() async throws {
        let fixture = try fixture()
        await fixture.model.bindAccount()
        await fixture.model.chooseRepository("test/one")
        await fixture.model.loadCommit(fixture.model.selectedCommit)
        XCTAssertNotNil(fixture.model.commitDetail)
        await fixture.model.chooseRepository("test/empty")
        XCTAssertTrue(fixture.model.branches.isEmpty)
        XCTAssertNil(fixture.model.selectedBranch)
        XCTAssertNil(fixture.model.snapshot)
        XCTAssertNil(fixture.model.selectedCommit)
        XCTAssertNil(fixture.model.commitDetail)
        XCTAssertFalse(fixture.model.branchesLoading)
        XCTAssertNil(fixture.model.branchError)
    }

    func testExternalAccountChangeClearsPermissionsAndCannotMixCachedAccounts() async throws {
        let fixture = try fixture()
        await fixture.model.bindAccount()
        await fixture.model.chooseRepository("test/one")
        let original = try XCTUnwrap(fixture.model.snapshot)
        try JSONSerialization.data(withJSONObject: account(2)).write(to: fixture.directory.appendingPathComponent("account.json"))
        await fixture.model.refreshCommits()
        XCTAssertTrue(fixture.model.identityMismatch)
        XCTAssertEqual(fixture.model.boundAccount?.id, 1, "External gh change must not silently rebind the app")
        XCTAssertTrue(fixture.model.repositories.isEmpty)
        XCTAssertTrue(fixture.model.branches.isEmpty)
        XCTAssertNil(fixture.model.snapshot)
        XCTAssertNil(fixture.model.commitDetail)
        await fixture.model.bindAccount()
        XCTAssertEqual(fixture.model.boundAccount?.id, 2)
        XCTAssertFalse(fixture.model.identityMismatch)
        XCTAssertNil(fixture.model.selectedRepository, "Selections are namespaced by bound ID")
        XCTAssertNil(fixture.model.snapshot)
        let wrongAccount = await fixture.service.cached(repository: original.repository, branch: original.branch, accountID: 2)
        XCTAssertNil(wrongAccount)
        let originalAccount = await fixture.service.cached(repository: original.repository, branch: original.branch, accountID: 1)
        XCTAssertEqual(originalAccount?.commits, original.commits)
    }

    func testExplicitOfflineStartOnlyShowsPreviouslyBoundAccountCache() async throws {
        let fixture = try fixture()
        await fixture.model.bindAccount()
        await fixture.model.chooseRepository("test/one")
        FileManager.default.createFile(atPath: fixture.directory.appendingPathComponent("offline").path, contents: Data())
        let restored = GitHubBrowserModel(service: fixture.service, defaults: fixture.defaults, openURL: { _ in XCTFail("Restore must not authorize automatically") }, loadsCommitHistory: true)
        await restored.startLoadingSelection()
        XCTAssertEqual(restored.boundAccount?.id, 1)
        XCTAssertEqual(restored.snapshot?.repository, "test/one")
        XCTAssertTrue(restored.showingCached)
        XCTAssertNotNil(restored.repositoryError)
        XCTAssertTrue(restored.repositories.isEmpty)
        XCTAssertFalse(restored.identityMismatch)
    }

    func testMissingCLIPromptsBeforeInstallationAndSuccessWaitsForBindingChoice() async throws {
        let fixture = try fixture()
        let missing = GitHubService(cacheDirectory: fixture.directory, executableURL: fixture.directory.appendingPathComponent("missing-gh"))
        actor Counter {
            var count = 0
            func increment() { count += 1 }
        }
        let counter = Counter()
        let resultURL = fixture.executable
        let model = GitHubBrowserModel(service: missing, defaults: fixture.defaults, openURL: { _ in XCTFail("Missing CLI must not open browser") }, installCLIAction: {
            await counter.increment()
            return resultURL
        })
        await model.bindAccount()
        XCTAssertTrue(model.installPrompt)
        let before = await counter.count
        XCTAssertEqual(before, 0, "Missing CLI must not install before user confirmation")
        XCTAssertNil(model.boundAccount)
        await model.installCLI()
        let after = await counter.count
        XCTAssertEqual(after, 1)
        XCTAssertFalse(model.installingCLI)
        XCTAssertTrue(model.bindingAfterInstallPrompt)
        XCTAssertNil(model.boundAccount, "Successful installation waits for the explicit binding choice")
    }

    func testInstallerFailureAndCancellationKeepAppUnbound() async throws {
        let fixture = try fixture()
        let failure = GitHubBrowserModel(service: fixture.service, defaults: fixture.defaults, openURL: { _ in }, installCLIAction: { throw GitHubError.network })
        await failure.installCLI()
        XCTAssertNotNil(failure.installError)
        XCTAssertFalse(failure.installingCLI)
        XCTAssertFalse(failure.bindingAfterInstallPrompt)
        XCTAssertNil(failure.boundAccount)
        let cancelled = GitHubBrowserModel(service: fixture.service, defaults: fixture.defaults, openURL: { _ in }, installCLIAction: {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            return URL(fileURLWithPath: "/unused")
        })
        let task = Task { await cancelled.installCLI() }
        try await waitFor { cancelled.installingCLI }
        cancelled.cancelInstallation()
        await task.value
        XCTAssertFalse(cancelled.installingCLI)
        XCTAssertFalse(cancelled.bindingAfterInstallPrompt)
        XCTAssertNil(cancelled.boundAccount)

        let unbound = GitHubBrowserModel(service: fixture.service, defaults: fixture.defaults, openURL: { _ in }, installCLIAction: {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            return URL(fileURLWithPath: "/unused")
        })
        let pendingInstall = Task { await unbound.installCLI() }
        try await waitFor { unbound.installingCLI }
        unbound.unbind()
        await pendingInstall.value
        XCTAssertEqual(unbound.connection, "已解除这台 Mac 上的账号绑定", "A cancelled old installation must not overwrite the latest account state")
        XCTAssertFalse(unbound.bindingAfterInstallPrompt)
    }

    func testTerminationRejectsNewAuthenticationAndInstallation() async throws {
        let fixture = try fixture()
        let model = GitHubBrowserModel(service: fixture.service, defaults: fixture.defaults,
            openURL: { _ in XCTFail("Termination must reject a new authorization") },
            installCLIAction: { XCTFail("Termination must reject a new installation"); throw CancellationError() })
        await model.prepareForTermination()
        await model.bindAccount()
        await model.installCLI()
        XCTAssertNil(model.boundAccount)
        XCTAssertFalse(model.installingCLI)
        XCTAssertFalse(model.bindingLoading)
    }
}
