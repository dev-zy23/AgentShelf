import Foundation
import CryptoKit
import AgentShelfCore

public actor GitHubService {
    public static let maximumCatalogItems = 10_000
    private let cacheDirectory: URL
    private let executableURL: URL?
    private let timeout: TimeInterval
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(cacheDirectory: URL = AppPaths.cacheDirectory, executableURL: URL? = nil, timeout: TimeInterval = 20) {
        self.cacheDirectory = cacheDirectory.appendingPathComponent("github", isDirectory: true)
        self.executableURL = executableURL
        self.timeout = timeout
        encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    }

    public func connectionStatus() async -> GitHubConnection {
        do {
            _ = try await command(["auth", "status", "--hostname", "github.com"])
            return GitHubConnection(isConnected: true, message: "GitHub CLI 已连接")
        } catch is CancellationError {
            return GitHubConnection(isConnected: false, message: "连接检查已取消")
        } catch {
            return GitHubConnection(isConnected: false, message: error.localizedDescription)
        }
    }

    public func authenticatedAccount() async throws -> GitHubAccount {
        try await account(deadline: requestDeadline())
    }

    public func repositories(accountID: Int64? = nil) async throws -> [GitHubRepository] {
        let deadline = requestDeadline()
        try await verifyAccount(accountID, deadline: deadline)
        let raw: [APIRepository] = try await catalog(endpoint: "user/repos", fields: [
            "visibility=all", "affiliation=owner,collaborator,organization_member", "sort=updated"
        ], deadline: deadline)
        let values = try raw.map { repository -> GitHubRepository in
            guard repository.id > 0, !repository.name.isEmpty,
                  (try? validatedRepository(repository.full_name)) != nil,
                  validGitHubURL(repository.html_url) else { throw GitHubError.invalidResponse }
            return GitHubRepository(id: repository.id, fullName: repository.full_name, name: repository.name,
                isPrivate: repository.private, defaultBranch: repository.default_branch, htmlURL: repository.html_url)
        }
        try await verifyAccount(accountID, deadline: deadline)
        var seen: Set<Int64> = []
        return values.filter { seen.insert($0.id).inserted }
    }

    public func branches(repository: String, accountID: Int64? = nil) async throws -> [GitHubBranch] {
        let repo = try validatedRepository(repository)
        let deadline = requestDeadline()
        try await verifyAccount(accountID, deadline: deadline)
        let raw: [APIBranch] = try await catalog(endpoint: "repos/\(repo)/branches", fields: [], deadline: deadline)
        let values = try raw.map { branch -> GitHubBranch in
            guard (try? validated(repository: repo, branch: branch.name)) != nil else { throw GitHubError.invalidResponse }
            return GitHubBranch(name: branch.name, isProtected: branch.protected)
        }
        try await verifyAccount(accountID, deadline: deadline)
        var seen: Set<String> = []
        return values.filter { seen.insert($0.name).inserted }
    }

    public func cached(repository: String, branch: String, accountID: Int64? = nil) -> GitHubSnapshot? {
        guard accountID == nil || accountID! > 0 else { return nil }
        guard let input = try? validated(repository: repository, branch: branch) else { return nil }
        let value: GitHubSnapshot? = readCache(prefix: "page", key: scoped("\(input.repository)\n\(input.branch)", accountID: accountID))
        guard value?.repository == input.repository, value?.branch == input.branch else { return nil }
        return value
    }

    public func cachedDetail(repository: String, sha: String, accountID: Int64? = nil) -> CommitDetail? {
        guard accountID == nil || accountID! > 0 else { return nil }
        guard let repo = try? validatedRepository(repository), validSHA(sha) else { return nil }
        let value: CommitDetail? = readCache(prefix: "detail", key: scoped("\(repo)\n\(sha.lowercased())", accountID: accountID))
        guard value?.summary.sha.lowercased().hasPrefix(sha.lowercased()) == true else { return nil }
        return value
    }

    public func recent(repository: String, branch: String, accountID: Int64? = nil) async throws -> GitHubSnapshot {
        let input = try validated(repository: repository, branch: branch)
        let deadline = requestDeadline()
        try await verifyAccount(accountID, deadline: deadline)
        let data = try await command(["api", "--hostname", "github.com", "--method", "GET",
            "repos/\(input.repository)/commits", "-f", "sha=\(input.branch)", "-f", "per_page=30",
            "-H", "Accept: application/vnd.github+json"], requestTimeout: remaining(deadline))
        let raw: [APICommit] = try decode(data)
        guard raw.count <= 30 else { throw GitHubError.invalidResponse }
        let snapshot = GitHubSnapshot(repository: input.repository, branch: input.branch,
                                      commits: try raw.map { try $0.summary() }, refreshedAt: Date())
        try await verifyAccount(accountID, deadline: deadline)
        saveCache(snapshot, prefix: "page", key: scoped("\(input.repository)\n\(input.branch)", accountID: accountID), limit: 10)
        return snapshot
    }

    public func detail(repository: String, sha: String, accountID: Int64? = nil) async throws -> CommitDetail {
        let repo = try validatedRepository(repository)
        guard validSHA(sha) else { throw GitHubError.invalidInput }
        var files: [ChangedFile] = [], summary: CommitSummary?
        var truncated = false
        let deadline = requestDeadline()
        try await verifyAccount(accountID, deadline: deadline)
        for page in 1...30 {
            let remaining = try remaining(deadline)
            let data = try await command(["api", "--hostname", "github.com", "--method", "GET",
                "repos/\(repo)/commits/\(sha)", "-f", "per_page=100", "-f", "page=\(page)",
                "-H", "Accept: application/vnd.github+json"], requestTimeout: remaining)
            let commit: APICommit = try decode(data)
            let current = try commit.summary()
            if let summary, current.sha != summary.sha { throw GitHubError.invalidResponse }
            summary = current
            let pageFiles = commit.files ?? []
            guard pageFiles.count <= 100 else { throw GitHubError.invalidResponse }
            files.append(contentsOf: pageFiles.map { ChangedFile(filename: $0.filename, status: $0.status,
                                                                 additions: $0.additions, deletions: $0.deletions) })
            if pageFiles.count < 100 { break }
            if page == 30 { truncated = true }
        }
        guard let summary else { throw GitHubError.invalidResponse }
        let value = CommitDetail(summary: summary, files: files, filesTruncated: truncated)
        try await verifyAccount(accountID, deadline: deadline)
        saveCache(value, prefix: "detail", key: scoped("\(repo)\n\(sha.lowercased())", accountID: accountID), limit: 30)
        if summary.sha.lowercased() != sha.lowercased() {
            // An abbreviated SHA remains usable offline and is bounded by the same cache budget.
            saveCache(value, prefix: "detail", key: scoped("\(repo)\n\(summary.sha.lowercased())", accountID: accountID), limit: 30)
        }
        return value
    }

    private func requestDeadline() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime + max(0.05, min(20, timeout))
    }

    private func remaining(_ deadline: TimeInterval) throws -> TimeInterval {
        let value = deadline - ProcessInfo.processInfo.systemUptime
        guard value > 0 else { throw GitHubError.timeout }
        return value
    }

    private func account(deadline: TimeInterval) async throws -> GitHubAccount {
        let raw: APIAccount = try decode(try await command([
            "api", "--hostname", "github.com", "--method", "GET", "user", "-H", "Accept: application/vnd.github+json"
        ], requestTimeout: remaining(deadline)))
        guard raw.id > 0, !raw.login.isEmpty, raw.login.utf8.count <= 1_024,
              !raw.login.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              validGitHubURL(raw.html_url) else { throw GitHubError.invalidResponse }
        return GitHubAccount(id: raw.id, login: raw.login, name: raw.name, htmlURL: raw.html_url)
    }

    private func verifyAccount(_ accountID: Int64?, deadline: TimeInterval) async throws {
        guard let accountID else { return }
        guard accountID > 0 else { throw GitHubError.invalidInput }
        guard try await account(deadline: deadline).id == accountID else { throw GitHubError.authorizationChanged }
    }

    private func scoped(_ key: String, accountID: Int64?) -> String {
        accountID.map { "account:\($0)\n" + key } ?? key
    }

    private func validGitHubURL(_ value: String) -> Bool {
        guard let url = URL(string: value) else { return false }
        return url.scheme == "https" && url.host == "github.com"
    }

    /// No partial catalog is returned on timeout or limit; callers can safely label the result complete.
    private func catalog<T: Decodable>(endpoint: String, fields: [String], deadline: TimeInterval) async throws -> [T] {
        var values: [T] = []
        for page in 1...(Self.maximumCatalogItems / 100 + 1) {
            var arguments = ["api", "--hostname", "github.com", "--method", "GET", endpoint,
                "-f", "per_page=100", "-f", "page=\(page)", "-H", "Accept: application/vnd.github+json"]
            for field in fields { arguments += ["-f", field] }
            let batch: [T] = try decode(try await command(arguments, requestTimeout: remaining(deadline)))
            guard batch.count <= 100 else { throw GitHubError.invalidResponse }
            guard values.count + batch.count <= Self.maximumCatalogItems else { throw GitHubError.catalogLimit }
            values.append(contentsOf: batch)
            if batch.count < 100 { return values }
        }
        throw GitHubError.catalogLimit
    }

    private func validatedRepository(_ repository: String) throws -> String {
        let repo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = repo.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard pieces.count == 2, !pieces.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              pieces.allSatisfy({ $0.unicodeScalars.allSatisfy(allowed.contains) }), repo.utf8.count <= 240
        else { throw GitHubError.invalidInput }
        return repo
    }

    private func validated(repository: String, branch: String) throws -> (repository: String, branch: String) {
        let repo = try validatedRepository(repository)
        let branch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty, branch.utf8.count <= 1_024,
              !branch.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw GitHubError.invalidInput }
        return (repo, branch)
    }

    private func validSHA(_ value: String) -> Bool {
        (7...40).contains(value.count) && value.unicodeScalars.allSatisfy(CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains)
    }

    /// Shared by the website adapter; mutations use a private JSON input file, never body text in argv.
    func request(method: String = "GET", endpoint: String, fields: [String] = [], inputFile: URL? = nil,
                 timeout: TimeInterval = 20) async throws -> Data {
        guard ["GET", "PUT", "POST", "PATCH"].contains(method), !endpoint.hasPrefix("/"), !endpoint.contains("://") else { throw GitHubError.invalidInput }
        var arguments = ["api", "--hostname", "github.com", "--method", method, endpoint,
                         "-H", "Accept: application/vnd.github+json"]
        for field in fields { arguments += ["-f", field] }
        if let inputFile { arguments += ["--input", inputFile.path] }
        return try await command(arguments, requestTimeout: timeout, preserveStatus: true)
    }

    private func command(_ arguments: [String], requestTimeout: TimeInterval? = nil, preserveStatus: Bool = false) async throws -> Data {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0.05, min(20, requestTimeout ?? timeout))
        let method = arguments.firstIndex(of: "--method").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        let readOnlyGET = arguments.first == "api" && method == "GET"
        for attempt in 0...1 {
            try Task.checkCancellation()
            let budget = deadline - ProcessInfo.processInfo.systemUptime
            guard budget > 0 else { throw GitHubError.timeout }
            do {
                return try await commandOnce(arguments, timeout: budget, preserveStatus: preserveStatus)
            } catch {
                let reason = (error as? GitHubRequestFailure)?.error ?? (error as? GitHubError)
                guard readOnlyGET, attempt == 0, reason == .network || reason == .serviceUnavailable else { throw error }
                try Task.checkCancellation()
                // Backoff and both executions share the original deadline. Mutations,
                // auth operations and unclassified errors never enter this branch.
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0.1 else { throw error }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        throw GitHubError.timeout
    }

    private func commandOnce(_ arguments: [String], timeout: TimeInterval, preserveStatus: Bool) async throws -> Data {
        guard let executable = GitHubExecutable.resolve(executableURL) else { throw GitHubError.missingCLI }
        let output = try await ProcessRunner.run(executable: executable, arguments: arguments, timeout: timeout)
        try Task.checkCancellation()
        if output.status != 0, let method = arguments.firstIndex(of: "--method"), method + 2 < arguments.count,
           arguments[method + 1] == "POST", arguments[method + 2] == "graphql",
           let envelope = try? JSONSerialization.jsonObject(with: output.stdout) as? [String: Any], envelope["errors"] is [[String: Any]] {
            // gh exits nonzero for GraphQL semantic errors. Preserve the typed
            // envelope for mutation-specific conflict/permission classification.
            return output.stdout
        }
        guard output.status == 0 else {
            let text = String(data: output.stderr, encoding: .utf8)?.lowercased() ?? ""
            let httpStatus = httpStatusCode(text)
            let error = classify(text: text, status: output.status, authCommand: arguments.first == "auth", httpStatus: httpStatus)
            if preserveStatus {
                throw GitHubRequestFailure(statusCode: httpStatus, error: error)
            }
            throw error
        }
        return output.stdout
    }

    private func httpStatusCode(_ text: String) -> Int? {
        let expression = try? NSRegularExpression(pattern: #"\bhttp(?:/[0-9.]+)?\s+([1-5][0-9]{2})(?![0-9])"#)
        let match = expression?.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        return match.flatMap { Range($0.range(at: 1), in: text) }.flatMap { Int(text[$0]) }
    }

    private func classify(text: String, status: Int32, authCommand: Bool, httpStatus: Int?) -> GitHubError {
        // A real HTTP response outranks incidental numbers or generic login hints in stderr.
        switch httpStatus {
        case let code? where (500...599).contains(code): return .serviceUnavailable
        case 401?: return .authentication
        case 403?: return .forbidden
        case 404?, 409?, 422?: return .notFound
        case let code? where (400...499).contains(code): return .commandFailed
        default: break
        }
        if text.contains("bad credentials") || text.contains("not logged") || text.contains("auth login") || text.contains("token is invalid") { return .authentication }
        let networkMessages = ["could not resolve", "no such host", "network is unreachable", "dial tcp",
            "connection refused", "connection reset", "tls handshake", "i/o timeout", "failed to connect",
            "error connecting", "check your internet connection", "temporary failure in name resolution", "connection failed",
            "unexpected eof", "proxyconnect", "http2: stream error", "stream error: stream id",
            "http2: server sent goaway", "http2: client connection lost"]
        if networkMessages.contains(where: text.contains) { return .network }
        if text.contains("resource not accessible") || text.contains("saml enforcement") { return .forbidden }
        if authCommand || status == 4 { return .authentication }
        return .commandFailed
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do { return try decoder.decode(T.self, from: data) }
        catch { throw GitHubError.invalidResponse }
    }

    private func cacheURL(prefix: String, key: String) -> URL {
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent("\(prefix)-\(hash).json")
    }

    private func readCache<T: Decodable>(prefix: String, key: String) -> T? {
        let url = cacheURL(prefix: prefix, key: key)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1_024 * 1_024,
              let data = try? Data(contentsOf: url), let value = try? decoder.decode(T.self, from: data) else { return nil }
        return value
    }

    private func saveCache<T: Encodable>(_ value: T, prefix: String, key: String, limit: Int) {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let url = cacheURL(prefix: prefix, key: key)
            try encoder.encode(value).write(to: url, options: .atomic)
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let urls = try manager.contentsOfDirectory(at: cacheDirectory,
                includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
                .filter { $0.lastPathComponent.hasPrefix(prefix + "-") && $0.pathExtension == "json" }
                .sorted {
                    let first = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let second = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return first > second
                }
            for old in urls.dropFirst(limit) { try? manager.removeItem(at: old) }
        } catch { /* Cache is reconstructable; a cache failure must not hide a valid response. */ }
    }
}

struct GitHubRequestFailure: Error, Sendable {
    let statusCode: Int?
    let error: GitHubError
}

private struct APIAccount: Decodable {
    let id: Int64
    let login: String
    let name: String?
    let html_url: String
}

private struct APIRepository: Decodable {
    let id: Int64
    let full_name: String
    let name: String
    let `private`: Bool
    let default_branch: String?
    let html_url: String
}

private struct APIBranch: Decodable {
    let name: String
    let `protected`: Bool
}

private struct APICommit: Decodable {
    struct Metadata: Decodable {
        struct Author: Decodable { let name: String; let date: Date }
        let message: String
        let author: Author?
        let committer: Author?
    }
    struct File: Decodable {
        let filename: String, status: String
        let additions: Int, deletions: Int
    }
    let sha: String
    let html_url: String
    let commit: Metadata
    let files: [File]?

    func summary() throws -> CommitSummary {
        guard sha.count == 40, sha.unicodeScalars.allSatisfy(CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains),
              let url = URL(string: html_url), url.scheme == "https", url.host == "github.com",
              let author = commit.author ?? commit.committer else { throw GitHubError.invalidResponse }
        return CommitSummary(sha: sha, message: commit.message, authorName: author.name, date: author.date, htmlURL: html_url)
    }
}
