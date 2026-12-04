import Foundation
import CryptoKit
import AgentShelfCore
import AgentShelfWebsite

/// Renderable website resources read from one immutable Git commit.
public actor GitHubWebsiteSource: WebsiteProjectSource {
    public nonisolated let location: WebsiteLocation
    private let service: GitHubService
    private let accountID: Int64
    private let repository: String
    private let branch: String
    private let cacheDirectory: URL
    private let timeout: TimeInterval
    private let assetStore: WebsiteAssetStore

    public init(service: GitHubService = GitHubService(), accountID: Int64, repository: String, branch: String,
                cacheDirectory: URL = AppPaths.cacheDirectory, timeout: TimeInterval = 60,
                assetStore: WebsiteAssetStore = WebsiteAssetStore()) {
        self.service = service; self.accountID = accountID; self.repository = repository; self.branch = branch
        self.location = .github(accountID: accountID, repository: repository, branch: branch)
        self.cacheDirectory = cacheDirectory.appendingPathComponent("website-github", isDirectory: true)
        self.timeout = timeout.isFinite ? max(0.05, min(120, timeout)) : 60
        self.assetStore = assetStore
    }

    public func load() async throws -> WebsiteSnapshot {
        try await load(progress: nil)
    }

    public func load(progress: WebsiteLoadProgressHandler?) async throws -> WebsiteSnapshot {
        try validateLocation()
        let deadline = deadline()
        try await report(.init(stage: .checkingAccount), progress: progress, deadline: deadline)
        try await verifyAccount(deadline)
        let previous = await cached()
        let captured = try await capture(deadline: deadline, includeResources: true, progress: progress, cachedResources: previous?.resources ?? [:])
        try await report(.init(stage: .validating, detail: "正在核对账号与完整网站快照"), progress: progress, deadline: deadline)
        var websiteURL = previous?.websiteURL
        if deadline - ProcessInfo.processInfo.systemUptime > 0.2 {
            do {
                let pages: WebsitePages = try await get("repos/\(repository)/pages", deadline: deadline, requestLimit: 1.5)
                websiteURL = safeWebURL(pages.html_url)
            } catch is CancellationError { throw CancellationError() }
            catch { /* Pages metadata is optional and never blocks editing a valid snapshot. */ }
        }
        try await verifyAccount(deadline)
        try Task.checkCancellation()
        let snapshot = WebsiteSnapshot(location: location, contentPath: captured.contentPath, resourceRoot: captured.resourceRoot,
            revision: captured.revision, headRevision: captured.head, content: captured.content,
            resources: captured.resources, websiteURL: websiteURL)
        cache(snapshot)
        return snapshot
    }

    public func cached() async -> WebsiteSnapshot? {
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return nil }
        for file in files.filter({ $0.lastPathComponent.hasPrefix(location.id + "-") && $0.pathExtension == "json" }).sorted(by: newer) {
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 64 * 1_024 * 1_024,
                  let data = try? Data(contentsOf: file), let value = try? JSONDecoder().decode(WebsiteSnapshot.self, from: data),
                  value.location == location, validSHA(value.revision), value.headRevision.map(validSHA) == true,
                  validContentPath(value.contentPath, root: value.resourceRoot),
                  (try? WebsiteDocument(content: value.content)) != nil,
                  validResources(value.resources), value.content.utf8.count <= WebsiteLimits.contentBytes else { continue }
            return value
        }
        return nil
    }

    public func save(content: String, expectedRevision: String, message: String) async throws -> WebsiteSaveReceipt {
        try await save(content: content, expectedRevision: expectedRevision, baseline: nil, message: message)
    }

    public func save(content: String, expectedRevision: String, baseline: WebsiteWriteBaseline?, message: String) async throws -> WebsiteSaveReceipt {
        try validateLocation()
        guard validSHA(expectedRevision) else { throw WebsiteSourceError.changed }
        guard content.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, message.utf8.count <= 4_096 else { throw GitHubError.invalidInput }
        let deadline = deadline()
        try await verifyAccount(deadline)
        let old = try await capture(deadline: deadline, includeResources: baseline != nil || UniversalWebsitePublication.requiresBundle(content: content))
        guard old.revision == expectedRevision else { throw WebsiteSourceError.changed }
        let document = try WebsiteDocument(content: content, originalContent: old.content)
        try document.validateForSaving()
        let validated = try document.encodedContent()
        guard validated.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        if UniversalWebsitePublication.requiresBundle(content: validated) || UniversalWebsitePublication.requiresBundle(content: old.content) {
            guard let baseline else { throw UniversalWebsitePublicationError.missingBaseline }
            let snapshot = WebsiteSnapshot(location: location, contentPath: old.contentPath, resourceRoot: old.resourceRoot,
                revision: old.revision, headRevision: old.head, content: old.content, resources: old.resources)
            guard baseline.headRevision == old.head, baseline == WebsiteWriteBaseline(snapshot: snapshot) else { throw WebsiteSourceError.changed }
            let package = try await UniversalWebsitePublication.build(snapshot: snapshot, content: validated, assetStore: assetStore)
            return try await savePackage(package, content: validated, captured: old, message: message, deadline: deadline)
        }
        try await verifyAccount(deadline)
        let inputDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-WebsiteSave-" + UUID().uuidString)
        let input = inputDirectory.appendingPathComponent("request.json")
        do {
            try FileManager.default.createDirectory(at: inputDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let payload: [String: String] = ["message": message, "branch": branch, "sha": expectedRevision,
                "content": Data(validated.utf8).base64EncodedString()]
            try JSONEncoder().encode(payload).write(to: input, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        } catch {
            try? FileManager.default.removeItem(at: inputDirectory)
            throw WebsiteSourceError.disk
        }
        defer { try? FileManager.default.removeItem(at: inputDirectory) }
        try Task.checkCancellation()
        let remaining = try remaining(deadline)
        do {
            let data = try await service.request(method: "PUT", endpoint: "repos/\(repository)/contents/\(try encodedPath(old.contentPath))",
                inputFile: input, timeout: remaining)
            guard let response = try? JSONDecoder().decode(WebsitePutResponse.self, from: data),
                  validSHA(response.content.sha), validSHA(response.commit.sha),
                  let url = safeGitHubURL(response.commit.html_url) else { throw WebsiteSourceError.unconfirmedSave }
            // The write may already have succeeded if credentials change during it. Do not ask callers to retry blindly.
            do { try await verifyAccount(deadline) }
            catch { throw WebsiteSourceError.unconfirmedSave }
            return WebsiteSaveReceipt(location: location, revision: response.content.sha, commitSHA: response.commit.sha, commitURL: url)
        } catch let error as WebsiteSourceError { throw error }
        catch let failure as GitHubRequestFailure {
            if failure.statusCode == 409 || failure.statusCode == 422 { throw WebsiteSourceError.changed }
            if failure.statusCode == 401 { throw GitHubError.authentication }
            if failure.statusCode == 403 || failure.statusCode == 404 { throw WebsiteSourceError.notWritable }
            throw WebsiteSourceError.unconfirmedSave
        } catch { throw WebsiteSourceError.unconfirmedSave }
    }

    private func savePackage(_ package: UniversalWebsitePublication.Package, content: String,
                             captured: Captured, message: String, deadline: TimeInterval) async throws -> WebsiteSaveReceipt {
        let prefix = captured.resourceRoot.isEmpty ? "" : captured.resourceRoot + "/"
        let additions = package.files.keys.sorted().map { ["path": prefix + $0, "contents": package.files[$0]!.base64EncodedString()] }
        let query = "mutation($input:CreateCommitOnBranchInput!){createCommitOnBranch(input:$input){commit{oid url}}}"
        let payload: [String: Any] = ["query": query, "variables": ["input": [
            "branch": ["repositoryNameWithOwner": repository, "refName": branch],
            "expectedHeadOid": captured.head, "message": ["headline": message],
            "clientMutationId": UUID().uuidString, "fileChanges": ["additions": additions]
        ]]]
        let encoded = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        // A bounded first implementation deliberately fails before sending a
        // large mutation instead of splitting it into partially published PUTs.
        guard encoded.count <= 8 * 1_024 * 1_024 else { throw UniversalWebsitePublicationError.requestTooLarge }
        try await verifyAccount(deadline)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-WebsiteBundle-" + UUID().uuidString)
        let input = directory.appendingPathComponent("request.json")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try encoded.write(to: input, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        } catch { try? FileManager.default.removeItem(at: directory); throw WebsiteSourceError.disk }
        defer { try? FileManager.default.removeItem(at: directory) }
        try Task.checkCancellation()
        let budget = try remaining(deadline)
        do {
            let data = try await service.request(method: "POST", endpoint: "graphql", inputFile: input, timeout: budget)
            guard let envelope = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw WebsiteSourceError.unconfirmedSave }
            let result = (envelope["data"] as? [String: Any])?["createCommitOnBranch"] as? [String: Any]
            let commit = result?["commit"] as? [String: Any]
            if let sha = commit?["oid"] as? String, validSHA(sha),
               let link = commit?["url"] as? String, let url = safeGitHubURL(link),
               url.path.lowercased() == "/\(repository)/commit/\(sha)".lowercased() {
                do { try await verifyAccount(deadline) } catch { throw WebsiteSourceError.unconfirmedSave }
                let isUniversal = package.contentRelativePath == UniversalWebsitePublication.manifestPath
                var object = Data("blob \(content.utf8.count)\0".utf8); object.append(contentsOf: content.utf8)
                let revision = isUniversal ? sha : Insecure.SHA1.hash(data: object).map { String(format: "%02x", $0) }.joined()
                let baseline = WebsiteWriteBaseline(headRevision: sha, resourceDigests: package.resultingResources.mapValues(UniversalWebsitePublication.digest))
                cache(WebsiteSnapshot(location: location, contentPath: captured.contentPath, resourceRoot: captured.resourceRoot,
                    revision: revision, headRevision: sha, content: content, resources: package.resultingResources))
                return WebsiteSaveReceipt(location: location, revision: revision, commitSHA: sha, commitURL: url, writeBaseline: baseline)
            }
            if let errors = envelope["errors"] as? [[String: Any]], !errors.isEmpty {
                for error in errors {
                    let type = ((error["type"] as? String) ?? ((error["extensions"] as? [String: Any])?["code"] as? String) ?? "").uppercased()
                    let message = (error["message"] as? String ?? "").lowercased()
                    if type == "STALE_DATA" || (message.contains("expected") && (message.contains("head") || message.contains("oid"))) {
                        throw WebsiteSourceError.changed
                    }
                    if type == "UNAUTHORIZED" { throw GitHubError.authentication }
                    if ["FORBIDDEN", "NOT_FOUND"].contains(type) { throw WebsiteSourceError.notWritable }
                }
            }
            throw WebsiteSourceError.unconfirmedSave
        } catch let known as WebsiteSourceError { throw known }
        catch let failure as GitHubRequestFailure {
            if failure.statusCode == 409 { throw WebsiteSourceError.changed }
            if failure.statusCode == 401 { throw GitHubError.authentication }
            if failure.statusCode == 403 || failure.statusCode == 404 { throw WebsiteSourceError.notWritable }
            throw WebsiteSourceError.unconfirmedSave
        } catch let known as GitHubError where known == .authentication { throw known }
        catch { throw WebsiteSourceError.unconfirmedSave }
    }

    public func publicationStatus(receipt: WebsiteSaveReceipt) async throws -> WebsitePublicationStatus {
        try validateLocation()
        guard receipt.location == location else { throw WebsiteSourceError.invalidPath }
        guard let sha = receipt.commitSHA, validSHA(sha) else {
            return WebsitePublicationStatus(state: .notConfigured, message: "没有可检查的 GitHub 提交；保存文件不会自动代表网站已发布。")
        }
        let deadline = deadline()
        try await verifyAccount(deadline)
        var runs: [WebsiteWorkflowRun] = []
        for page in 1...10 {
            let response: WebsiteWorkflowRuns = try await get("repos/\(repository)/actions/runs",
                fields: ["head_sha=\(sha)", "branch=\(branch)", "per_page=100", "page=\(page)"], deadline: deadline)
            guard response.total_count >= 0, response.workflow_runs.count <= 100 else { throw GitHubError.invalidResponse }
            if response.total_count > 1_000 {
                try await verifyAccount(deadline)
                return WebsitePublicationStatus(state: .unknown, message: "此提交的运行记录超过可检查范围，尚无法确认部署结果。请打开 Actions 检查。",
                    detailsURL: URL(string: "https://github.com/\(repository)/actions"))
            }
            runs += response.workflow_runs.filter { $0.head_sha == sha && ($0.head_branch == nil || $0.head_branch == branch) && deployment($0.name, $0.path) }
            if response.workflow_runs.count < 100 { break }
        }
        try await verifyAccount(deadline)
        if runs.isEmpty {
            return WebsitePublicationStatus(state: .notConfigured,
                message: "此提交尚无可识别的部署或 Pages 运行。请确认当前分支已配置自动发布；提交成功尚不代表网站上线。")
        }
        let latest = Dictionary(grouping: runs, by: { $0.workflow_id }).values.compactMap {
            $0.max { lhs, rhs in (lhs.id, lhs.run_attempt ?? 1) < (rhs.id, rhs.run_attempt ?? 1) }
        }
        let url = latest.sorted { $0.id > $1.id }.first.flatMap { safeGitHubURL($0.html_url) }
        if latest.contains(where: { $0.status == "completed" && !["success", "skipped", "neutral"].contains($0.conclusion ?? "") }) {
            return WebsitePublicationStatus(state: .failed, message: "对应提交的部署工作流失败或已取消。请打开运行详情检查，草稿与提交仍然保留。", detailsURL: url)
        }
        if latest.contains(where: { $0.status == "in_progress" }) {
            return WebsitePublicationStatus(state: .running, message: "对应提交正在部署，完成后再刷新网站。", detailsURL: url)
        }
        if latest.contains(where: { ["queued", "waiting", "requested", "pending"].contains($0.status) }) {
            return WebsitePublicationStatus(state: .pending, message: "对应提交的部署正在排队或等待批准。", detailsURL: url)
        }
        if latest.allSatisfy({ $0.status == "completed" && $0.conclusion == "success" }) {
            return WebsitePublicationStatus(state: .succeeded, message: "对应提交的部署工作流已成功。请刷新网页核对最新文字。", detailsURL: url)
        }
        if latest.allSatisfy({ $0.status == "completed" && ["skipped", "neutral"].contains($0.conclusion ?? "") }) {
            return WebsitePublicationStatus(state: .notConfigured, message: "此提交的部署被跳过，当前分支尚未发布。请检查工作流分支条件。", detailsURL: url)
        }
        return WebsitePublicationStatus(state: .unknown, message: "尚无法确认此提交的网站发布结果，请检查部署运行详情。", detailsURL: url)
    }

    private struct Captured {
        let head: String, contentPath: String, resourceRoot: String, revision: String, content: String
        let resources: [String: Data]
    }

    private func capture(deadline: TimeInterval, includeResources: Bool, progress: WebsiteLoadProgressHandler? = nil,
                         cachedResources: [String: Data] = [:]) async throws -> Captured {
        try await report(.init(stage: .resolvingBranch), progress: progress, deadline: deadline)
        let commit: WebsiteCommit = try await get("repos/\(repository)/commits/\(try encodedComponent(branch))", deadline: deadline)
        guard validSHA(commit.sha), validSHA(commit.commit.tree.sha) else { throw GitHubError.invalidResponse }
        try await report(.init(stage: .listingFiles), progress: progress, deadline: deadline)
        let tree: WebsiteTree = try await get("repos/\(repository)/git/trees/\(commit.commit.tree.sha)", fields: ["recursive=1"], deadline: deadline)
        guard !tree.truncated, tree.tree.count <= 100_000 else { throw WebsiteSourceError.oversized }
        try await report(.init(stage: .readingContent), progress: progress, deadline: deadline)
        let blobs = tree.tree.filter { $0.type == "blob" && ["100644", "100755"].contains($0.mode) && safePath($0.path) }
        var preloaded: [String: Data] = [:]
        var selectedRoot: String?, legacyData: Data?
        for candidate in ["public/content.json", "content.json"] {
            guard let entry = blobs.first(where: { $0.path == candidate }), let size = entry.size, size <= WebsiteLimits.contentBytes else { continue }
            let data = try await blob(entry, limit: WebsiteLimits.contentBytes, deadline: deadline)
            preloaded[candidate] = data
            if UniversalWebsitePublication.isLegacyContent(data) {
                selectedRoot = candidate == "public/content.json" ? "public" : ""
                legacyData = data
                if !includeResources {
                    guard let content = String(data: data, encoding: .utf8) else { throw WebsiteSourceError.invalidContent }
                    _ = try WebsiteDocument(content: content)
                    return Captured(head: commit.sha, contentPath: candidate, resourceRoot: selectedRoot!, revision: entry.sha, content: content, resources: [:])
                }
                break
            }
        }
        if selectedRoot == nil {
            for root in UniversalWebsitePublication.rootCandidates {
                let path = root.isEmpty ? "index.html" : root + "/index.html"
                guard let entry = blobs.first(where: { $0.path == path }) else { continue }
                let data: Data
                if let cached = cachedResources["index.html"], verifiedBlob(cached, entry: entry) { data = cached }
                else { data = try await blob(entry, limit: WebsiteLimits.resourceBytes, deadline: deadline) }
                preloaded[path] = data
                if UniversalWebsitePublication.isRenderableHTML(data) { selectedRoot = root; break }
            }
        }
        guard let root = selectedRoot else { throw UniversalWebsitePublicationError.buildRequired }
        let prefix = root.isEmpty ? "" : root + "/"
        let designPath = prefix + UniversalWebsitePublication.manifestPath
        let contentPath = prefix + "content.json"
        if legacyData == nil { legacyData = preloaded[contentPath] }
        let entries = blobs.compactMap { entry -> (String, WebsiteTree.Entry)? in
            guard let relative = relativeResource(entry.path, root: root), UniversalWebsitePublication.isBrowserResource(relative) else { return nil }
            return (relative, entry)
        }
        guard entries.count <= WebsiteLimits.resourceCount + 2 else { throw WebsiteSourceError.oversized }
        guard entries.contains(where: { $0.0 == "index.html" }) else { throw WebsiteSourceError.missingResource }
        var declaredTotal = 0
        for (_, entry) in entries {
            guard let size = entry.size, size >= 0, size <= WebsiteLimits.resourceBytes,
                  declaredTotal + size <= WebsiteLimits.totalResourceBytes + 2 * WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
            declaredTotal += size
        }
        guard Set(entries.map(\.0)).count == entries.count else { throw GitHubError.invalidResponse }
        let metadataPaths: Set<String> = [contentPath, designPath]
        let reportedTotal = entries.filter { !metadataPaths.contains($0.1.path) }.count
        var resources: [String: Data] = [:], completed = 0
        var pending: [(String, WebsiteTree.Entry)] = []
        try await report(.init(stage: .downloadingResources, completed: 0, total: reportedTotal), progress: progress, deadline: deadline)
        for (path, entry) in entries.sorted(by: { $0.0 < $1.0 }) {
            if let data = preloaded[entry.path] {
                resources[path] = data
            } else if let data = cachedResources[path], verifiedBlob(data, entry: entry) {
                resources[path] = data
            } else { pending.append((path, entry)); continue }
            if !metadataPaths.contains(entry.path) {
                completed += 1
                try await report(.init(stage: .downloadingResources, completed: completed, total: reportedTotal, detail: path), progress: progress, deadline: deadline)
            }
        }
        try await withThrowingTaskGroup(of: DownloadedResource.self) { group in
            var next = 0
            func schedule() {
                let (path, entry) = pending[next]; next += 1
                group.addTask { [self] in
                    let data = try await blob(entry, limit: WebsiteLimits.resourceBytes, deadline: deadline)
                    return DownloadedResource(path: path, data: data)
                }
            }
            for _ in 0..<min(3, pending.count) { schedule() }
            do {
                while let result = try await group.next() {
                    _ = try remaining(deadline)
                    guard resources[result.path] == nil else { throw GitHubError.invalidResponse }
                    resources[result.path] = result.data
                    if !metadataPaths.contains(prefix + result.path) {
                        completed += 1
                        try await report(.init(stage: .downloadingResources, completed: completed, total: reportedTotal, detail: result.path), progress: progress, deadline: deadline)
                    }
                    if next < pending.count { schedule() }
                }
            } catch { group.cancelAll(); throw error }
        }
        let identified = try UniversalWebsitePublication.document(resources: resources, legacy: resources["content.json"], design: resources[UniversalWebsitePublication.manifestPath])
        resources.removeValue(forKey: identified.filename)
        guard validResources(resources) else { throw WebsiteSourceError.oversized }
        let revision: String
        if identified.filename == "content.json", let entry = blobs.first(where: { $0.path == contentPath }) { revision = entry.sha }
        else { revision = commit.sha }
        return Captured(head: commit.sha, contentPath: prefix + identified.filename, resourceRoot: root, revision: revision, content: identified.content, resources: resources)
    }

    private func blob(_ entry: WebsiteTree.Entry, limit: Int, deadline: TimeInterval) async throws -> Data {
        guard validSHA(entry.sha), let size = entry.size, size >= 0, size <= limit else { throw WebsiteSourceError.oversized }
        let value: WebsiteBlob = try await get("repos/\(repository)/git/blobs/\(entry.sha)", deadline: deadline)
        let base64 = value.content.filter { !$0.isWhitespace }
        guard value.encoding == "base64", value.sha == entry.sha, value.size == size,
              let data = Data(base64Encoded: base64), data.count == size else { throw GitHubError.invalidResponse }
        guard verifiedBlob(data, entry: entry) else { throw GitHubError.invalidResponse }
        return data
    }

    private struct DownloadedResource: Sendable { let path: String; let data: Data }

    private func verifiedBlob(_ data: Data, entry: WebsiteTree.Entry) -> Bool {
        guard validSHA(entry.sha), data.count == entry.size else { return false }
        var object = Data("blob \(data.count)\0".utf8); object.append(data)
        return Insecure.SHA1.hash(data: object).map({ String(format: "%02x", $0) }).joined() == entry.sha
    }

    private func report(_ value: WebsiteLoadProgress, progress: WebsiteLoadProgressHandler?, deadline: TimeInterval) async throws {
        _ = try remaining(deadline)
        await progress?(value)
        _ = try remaining(deadline)
    }

    private func verifyAccount(_ deadline: TimeInterval) async throws {
        let value: WebsiteAccount = try await get("user", deadline: deadline)
        guard value.id == accountID else { throw GitHubError.authorizationChanged }
    }

    private func get<T: Decodable>(_ endpoint: String, fields: [String] = [], deadline: TimeInterval, requestLimit: TimeInterval = 20) async throws -> T {
        do {
            let data = try await service.request(endpoint: endpoint, fields: fields, timeout: min(requestLimit, try remaining(deadline)))
            do { return try JSONDecoder().decode(T.self, from: data) }
            catch { throw GitHubError.invalidResponse }
        } catch let failure as GitHubRequestFailure { throw failure.error }
    }

    private func deadline() -> TimeInterval { ProcessInfo.processInfo.systemUptime + timeout }
    private func remaining(_ deadline: TimeInterval) throws -> TimeInterval {
        try Task.checkCancellation()
        let value = deadline - ProcessInfo.processInfo.systemUptime
        guard value > 0 else { throw GitHubError.timeout }
        return value
    }
    private func validSHA(_ value: String) -> Bool {
        value.count == 40 && value.unicodeScalars.allSatisfy(CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains)
    }
    private func validateLocation() throws {
        let components = repository.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard accountID > 0, components.count == 2,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains) }),
              repository.utf8.count <= 240, !branch.isEmpty, branch.utf8.count <= 1_024,
              !branch.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw GitHubError.invalidInput }
    }
    private func encodedComponent(_ value: String) throws -> String {
        guard let encoded = value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) else { throw WebsiteSourceError.invalidPath }
        return encoded
    }
    private func encodedPath(_ value: String) throws -> String {
        guard safePath(value) else { throw WebsiteSourceError.invalidPath }
        return try value.split(separator: "/").map { try encodedComponent(String($0)) }.joined(separator: "/")
    }
    private func safePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") &&
        !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }
    private func relativeResource(_ path: String, root: String) -> String? {
        guard safePath(path), root.isEmpty || path.hasPrefix(root + "/") else { return nil }
        let relative = root.isEmpty ? path : String(path.dropFirst(root.count + 1))
        return safePath(relative) ? relative : nil
    }
    private func validContentPath(_ path: String, root: String) -> Bool {
        UniversalWebsitePublication.rootCandidates.contains(root) &&
            ["content.json", UniversalWebsitePublication.manifestPath].contains(root.isEmpty ? path : String(path.dropFirst(root.count + 1))) &&
            (root.isEmpty || path.hasPrefix(root + "/")) && safePath(path)
    }
    private func validResources(_ values: [String: Data]) -> Bool {
        values.count <= WebsiteLimits.resourceCount && values["index.html"] != nil &&
        values.allSatisfy { UniversalWebsitePublication.isBrowserResource($0.key) && $0.value.count <= WebsiteLimits.resourceBytes } &&
        values.values.reduce(0, { $0 + $1.count }) <= WebsiteLimits.totalResourceBytes
    }
    private func safeWebURL(_ value: String) -> URL? {
        guard let url = URL(string: value), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
    private func safeGitHubURL(_ value: String) -> URL? { safeWebURL(value).flatMap { $0.host == "github.com" ? $0 : nil } }
    private func deployment(_ name: String, _ path: String?) -> Bool {
        let value = (name + " " + (path ?? "")).lowercased()
        return ["deploy", "pages", "website"].contains(where: value.contains) ||
            (value.contains("publish") && (value.contains("site") || value.contains("web")))
    }
    private func newer(_ lhs: URL, _ rhs: URL) -> Bool {
        ((try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >
        ((try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
    }
    private func cache(_ snapshot: WebsiteSnapshot) {
        guard let head = snapshot.headRevision, let data = try? JSONEncoder().encode(snapshot), data.count <= 64 * 1_024 * 1_024 else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let target = cacheDirectory.appendingPathComponent(location.id + "-" + head + ".json")
            try data.write(to: target, options: .atomic)
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            let files = try manager.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
                .filter { $0.pathExtension == "json" }.sorted(by: newer)
            var bytes = 0
            for (index, file) in files.enumerated() {
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 64 * 1_024 * 1_024
                if index >= 5 || bytes + size > 64 * 1_024 * 1_024 { try? manager.removeItem(at: file) }
                else { bytes += size }
            }
        } catch { /* A reconstructable cache must not turn a valid read into a failure. */ }
    }
}

private struct WebsiteAccount: Decodable { let id: Int64 }
private struct WebsiteCommit: Decodable {
    struct Commit: Decodable { struct Tree: Decodable { let sha: String }; let tree: Tree }
    let sha: String; let commit: Commit
}
private struct WebsiteTree: Decodable {
    struct Entry: Decodable, Sendable { let path: String; let mode: String; let type: String; let sha: String; let size: Int? }
    let truncated: Bool; let tree: [Entry]
}
private struct WebsiteBlob: Decodable { let sha: String; let size: Int; let encoding: String; let content: String }
private struct WebsitePages: Decodable { let html_url: String }
private struct WebsitePutResponse: Decodable {
    struct Content: Decodable { let sha: String }
    struct Commit: Decodable { let sha: String; let html_url: String }
    let content: Content; let commit: Commit
}
private struct WebsiteWorkflowRuns: Decodable { let total_count: Int; let workflow_runs: [WebsiteWorkflowRun] }
private struct WebsiteWorkflowRun: Decodable {
    let id: Int64; let workflow_id: Int64; let name: String; let path: String?
    let head_sha: String; let head_branch: String?; let status: String; let conclusion: String?
    let html_url: String; let run_attempt: Int?
}
