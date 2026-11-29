import XCTest
import CryptoKit
@testable import AgentShelfGitHub

final class GitHubCLIInstallerTests: XCTestCase {
    private struct Fixture: Sendable {
        let metadata: Data
        let archive: Data
        let checksums: Data
        let archiveName: String
        let version = "9.8.7"
        var fetch: GitHubCLIInstaller.Fetch {
            { url, _, _ in
                if url.host == "api.github.com" { return metadata }
                if url.lastPathComponent == archiveName { return archive }
                if url.lastPathComponent == "gh_9.8.7_checksums.txt" { return checksums }
                throw GitHubCLIInstallationError.untrustedURL
            }
        }
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-InstallerTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func fixture(in directory: URL, architecture: String = "arm64", script: String = "#!/bin/sh\necho 'gh version 9.8.7 (fixture)'\n",
                         missingExecutable: Bool = false, symlink: Bool = false) async throws -> Fixture {
        let name = "gh_9.8.7_macOS_\(architecture)"
        let root = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        if !missingExecutable {
            let binary = root.appendingPathComponent("bin/gh")
            if symlink { try FileManager.default.createSymbolicLink(atPath: binary.path, withDestinationPath: "/usr/bin/true") }
            else { try script.write(to: binary, atomically: true, encoding: .utf8) }
        }
        try "fixture docs".write(to: root.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let zip = directory.appendingPathComponent(name + ".zip")
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ditto"), arguments: ["-c", "-k", "--keepParent", root.path, zip.path], timeout: 20)
        XCTAssertEqual(result.status, 0)
        let archive = try Data(contentsOf: zip)
        return try makeFixture(archive: archive, archiveName: name + ".zip")
    }

    private func makeFixture(archive: Data, archiveName: String, checksum: String? = nil, assetHost: String = "github.com") throws -> Fixture {
        let sum = checksum ?? SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let checksums = Data((sum + "  " + archiveName + "\n").utf8)
        let assets: [[String: Any]] = [(archiveName, archive.count), ("gh_9.8.7_checksums.txt", checksums.count)].map { name, size in
            ["name": name, "size": size, "browser_download_url": "https://\(assetHost)/cli/cli/releases/download/v9.8.7/\(name)"]
        }
        let metadata = try JSONSerialization.data(withJSONObject: ["tag_name": "v9.8.7", "assets": assets])
        return Fixture(metadata: metadata, archive: archive, checksums: checksums, archiveName: archiveName)
    }

    private func oldTool(in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("installed/bin/gh")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("old tool remains".utf8).write(to: url)
        return url
    }

    func testInstallChecksumsExtractsAndAtomicallyReplacesPrivateBinaryForBothArchitectures() async throws {
        for architecture in ["arm64", "amd64"] {
            let dir = try directory()
            let value = try await fixture(in: dir, architecture: architecture)
            let old = try oldTool(in: dir)
            let installer = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("installed"), architecture: architecture, fetch: value.fetch)
            let installed = try await installer.install()
            XCTAssertEqual(installed, old)
            let output = try await ProcessRunner.run(executable: installed, arguments: ["--version"], timeout: 2)
            XCTAssertEqual(output.status, 0)
            XCTAssertTrue(String(data: output.stdout, encoding: .utf8)?.contains("gh version 9.8.7") == true)
            let permissions = try FileManager.default.attributesOfItem(atPath: installed.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(permissions?.intValue, 0o700)
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            XCTAssertFalse(names.contains(where: { $0.hasPrefix(".gh-install-") }))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("installed/README.md").path))
        }
    }

    func testChecksumMismatchAndUntrustedAssetURLLeaveOldToolUntouched() async throws {
        let dir = try directory()
        let good = try await fixture(in: dir)
        let old = try oldTool(in: dir)
        for (value, expected) in [
            (try makeFixture(archive: good.archive, archiveName: good.archiveName, checksum: String(repeating: "0", count: 64)), GitHubCLIInstallationError.checksumMismatch),
            (try makeFixture(archive: good.archive, archiveName: good.archiveName, assetHost: "evil.example"), .untrustedURL)
        ] {
            let installer = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("installed"), architecture: "arm64", fetch: value.fetch)
            do { _ = try await installer.install(); XCTFail("Expected validation failure") }
            catch { XCTAssertEqual(error as? GitHubCLIInstallationError, expected) }
            XCTAssertEqual(try Data(contentsOf: old), Data("old tool remains".utf8))
        }
    }

    func testMissingExecutableSymlinkAndInvalidArchiveAreRejected() async throws {
        let fixtures = [
            try await fixture(in: directory(), missingExecutable: true),
            try await fixture(in: directory(), symlink: true),
            try makeFixture(archive: Data("invalid zip".utf8), archiveName: "gh_9.8.7_macOS_arm64.zip")
        ]
        for value in fixtures {
            let dir = try directory()
            let installer = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("installed"), architecture: "arm64", fetch: value.fetch)
            do { _ = try await installer.install(); XCTFail("Expected invalid archive") }
            catch { XCTAssertEqual(error as? GitHubCLIInstallationError, .invalidArchive) }
        }
    }

    func testVersionValidationFailureKeepsExistingBinaryAndCleansStaging() async throws {
        let dir = try directory()
        let value = try await fixture(in: dir, script: "#!/bin/sh\necho 'gh version 0.0.1'\nexit 0\n")
        let old = try oldTool(in: dir)
        let installer = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("installed"), architecture: "arm64", fetch: value.fetch)
        do { _ = try await installer.install(); XCTFail("Expected invalid executable") }
        catch { XCTAssertEqual(error as? GitHubCLIInstallationError, .invalidExecutable) }
        XCTAssertEqual(try Data(contentsOf: old), Data("old tool remains".utf8))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains(where: { $0.hasPrefix(".gh-install-") }))
    }

    func testUnsupportedArchitectureNetworkAndDownloadSizeErrors() async throws {
        let dir = try directory()
        let unsupported = GitHubCLIInstaller(installationDirectory: dir, architecture: "mips", fetch: { _, _, _ in throw URLError(.notConnectedToInternet) })
        do { _ = try await unsupported.install(); XCTFail("Expected unsupported architecture") }
        catch { XCTAssertEqual(error as? GitHubCLIInstallationError, .unsupportedArchitecture) }
        let offline = GitHubCLIInstaller(installationDirectory: dir, architecture: "arm64", fetch: { _, _, _ in throw URLError(.notConnectedToInternet) })
        do { _ = try await offline.install(); XCTFail("Expected network failure") }
        catch { XCTAssertEqual(error as? GitHubCLIInstallationError, .network) }
        let oversized = GitHubCLIInstaller(installationDirectory: dir, architecture: "arm64", fetch: { _, limit, _ in Data(repeating: 0, count: limit + 1) })
        do { _ = try await oversized.install(); XCTFail("Expected bounded download") }
        catch { XCTAssertEqual(error as? GitHubCLIInstallationError, .downloadTooLarge) }
    }

    func testCancellationStopsDownloadAndLeavesOldToolUntouched() async throws {
        let dir = try directory()
        let old = try oldTool(in: dir)
        let installer = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("installed"), architecture: "arm64", fetch: { _, _, _ in
            try await Task.sleep(nanoseconds: 10_000_000_000)
            return Data()
        })
        let task = Task { try await installer.install() }
        try await Task.sleep(nanoseconds: 40_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try Data(contentsOf: old), Data("old tool remains".utf8))
    }

    func testTotalDeadlineAlsoCoversExecutableValidation() async throws {
        let dir = try directory()
        let value = try await fixture(in: dir, script: "#!/bin/sh\nexec /bin/sleep 10\n")
        let old = try oldTool(in: dir)
        let installer = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("installed"), architecture: "arm64", timeout: 0.15, fetch: value.fetch)
        let start = Date()
        do { _ = try await installer.install(); XCTFail("Expected installation deadline") }
        catch { XCTAssertEqual(error as? GitHubCLIInstallationError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertEqual(try Data(contentsOf: old), Data("old tool remains".utf8))
    }

    func testAPIRateLimitUsesOnlyVerifiedOfficialHEADTagAndStillChecksSHA() async throws {
        let dir = try directory()
        let value = try await fixture(in: dir)
        let installer = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("installed"), architecture: "arm64", fetch: { url, limit, timeout in
            if url.host == "api.github.com" { throw GitHubCLIInstallationError.rateLimited }
            return try await value.fetch(url, limit, timeout)
        }, resolveLatestTag: { url, _ in
            XCTAssertEqual(url.absoluteString, "https://github.com/cli/cli/releases/latest")
            return URL(string: "https://github.com/cli/cli/releases/tag/v9.8.7")!
        })
        let installed = try await installer.install()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.path))
        let wrong = try makeFixture(archive: value.archive, archiveName: value.archiveName, checksum: String(repeating: "0", count: 64))
        let badSHA = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("other"), architecture: "arm64", fetch: { url, limit, timeout in
            if url.host == "api.github.com" { throw GitHubCLIInstallationError.rateLimited }
            return try await wrong.fetch(url, limit, timeout)
        }, resolveLatestTag: { _, _ in URL(string: "https://github.com/cli/cli/releases/tag/v9.8.7")! })
        do { _ = try await badSHA.install(); XCTFail("Expected checksum validation on fallback") }
        catch { XCTAssertEqual(error as? GitHubCLIInstallationError, .checksumMismatch) }
    }

    func testRateLimitFallbackRejectsForeignHostRepositoryAndMalformedTag() async throws {
        let dir = try directory()
        for url in ["https://evil.example/cli/cli/releases/tag/v9.8.7", "https://github.com/other/project/releases/tag/v9.8.7", "https://github.com/cli/cli/releases/tag/latest", "https://github.com/cli/cli/releases/tag/v9.8.7?redirect=evil"] {
            let installer = GitHubCLIInstaller(installationDirectory: dir.appendingPathComponent("installed"), architecture: "arm64", fetch: { _, _, _ in throw GitHubCLIInstallationError.rateLimited }, resolveLatestTag: { _, _ in URL(string: url)! })
            do { _ = try await installer.install(); XCTFail("Expected untrusted fallback URL") }
            catch { XCTAssertEqual(error as? GitHubCLIInstallationError, .untrustedURL) }
        }
    }
}
