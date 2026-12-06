import XCTest
import CryptoKit
import Darwin
import AgentShelfCore
import AgentShelfWebsite
@testable import AgentShelfGitHub

final class GitHubWebsiteSourceTests: XCTestCase {
    private let accountID: Int64 = 123
    private let head = String(repeating: "1", count: 40)
    private let treeSHA = String(repeating: "2", count: 40)
    private let commitSHA = String(repeating: "3", count: 40)
    private let original = #"{"schemaVersion":1,"site":{"name":"Test","navigation":[{"page":"home","label":"首页","path":""},{"page":"works","label":"作品","path":"works/"},{"page":"solutions","label":"方案","path":"solutions/"},{"page":"notes","label":"随笔","path":"notes/"},{"page":"about","label":"关于","path":"about/"}]},"pages":{"home":{"title":"原始标题"},"works":{"entries":[]},"solutions":{"entries":[]},"notes":{"entries":[]},"about":{"intro":"介绍"}}}"#

    private struct Server {
        let directory: URL
        let executable: URL
        let revision: String
        let contentPath: String
        let content: String
        let responses: [String: Any]
        var service: GitHubService { GitHubService(cacheDirectory: directory, executableURL: executable) }
        var logURL: URL { directory.appendingPathComponent("requests.json") }
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-WebsiteTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func write(_ value: Any, to url: URL) throws { try JSONSerialization.data(withJSONObject: value).write(to: url, options: .atomic) }
    private func hash(_ data: Data) -> String {
        var object = Data("blob \(data.count)\0".utf8); object.append(data)
        return Insecure.SHA1.hash(data: object).map { String(format: "%02x", $0) }.joined()
    }
    private func requests(_ server: Server) throws -> [[String: Any]] {
        guard FileManager.default.fileExists(atPath: server.logURL.path) else { return [] }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: server.logURL)) as? [[String: Any]])
    }
    private func configure(_ server: Server, _ changes: [String: Any]) throws {
        let url = server.directory.appendingPathComponent("configuration.json")
        var config = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
        config.merge(changes) { _, new in new }
        try write(config, to: url)
    }
    private func server(root: String = "public", extraEntries: [[String: Any]] = []) throws -> Server {
        let dir = try directory()
        let contentPath = root.isEmpty ? "content.json" : root + "/content.json"
        var responses: [String: Any] = [
            "user": ["id": accountID],
            "repos/dev-zy23/demo/commits/main": ["sha": head, "commit": ["tree": ["sha": treeSHA]]],
            "repos/dev-zy23/demo/pages": ["html_url": "https://dev-zy23.github.io/demo/"],
            "repos/dev-zy23/demo/actions/runs": ["total_count": 0, "workflow_runs": []]
        ]
        var entries: [[String: Any]] = []
        let resources: [String: Data] = [contentPath: Data(original.utf8),
            (root.isEmpty ? "" : root + "/") + "index.html": Data("<!doctype html><title>Site</title><!-- ZYAI_SITE_CONTENT -->".utf8),
            (root.isEmpty ? "" : root + "/") + "assets/中文.png": Data([0, 1, 2, 255]),
            (root.isEmpty ? "" : root + "/") + "space.js": Data("document.title='Preview'".utf8)]
        for (path, data) in resources {
            let sha = hash(data)
            entries.append(["path": path, "mode": "100644", "type": "blob", "sha": sha, "size": data.count])
            responses["repos/dev-zy23/demo/git/blobs/" + sha] = ["sha": sha, "size": data.count, "encoding": "base64", "content": data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])]
        }
        entries += extraEntries
        responses["repos/dev-zy23/demo/git/trees/" + treeSHA] = ["truncated": false, "tree": entries]
        try write(responses, to: dir.appendingPathComponent("responses.json"))
        try write([:], to: dir.appendingPathComponent("configuration.json"))
        let binary = dir.appendingPathComponent("fake-gh")
        let code = #"""
        #!/usr/bin/python3
        import sys, json, os, pathlib, base64, hashlib, time, fcntl, atexit
        root = pathlib.Path(__file__).parent
        config = json.loads((root/'configuration.json').read_text())
        responses = json.loads((root/'responses.json').read_text())
        args = sys.argv[1:]
        method = args[args.index('--method')+1]
        endpoint = args[args.index('--method')+2]
        record = {'method':method,'endpoint':endpoint,'args':args}
        record['pid'] = os.getpid()
        if '--input' in args:
            path = pathlib.Path(args[args.index('--input')+1])
            record['input'] = json.loads(path.read_text())
            record['inputMode'] = path.stat().st_mode & 0o777
            record['directoryMode'] = path.parent.stat().st_mode & 0o777
            record['inputPath'] = str(path)
        def update_log(update):
            with (root/'requests.lock').open('a') as lock:
                fcntl.flock(lock,fcntl.LOCK_EX)
                logs = json.loads((root/'requests.json').read_text()) if (root/'requests.json').exists() else []
                update(logs)
                temporary = root/('requests-'+str(os.getpid())+'.tmp')
                temporary.write_text(json.dumps(logs))
                temporary.replace(root/'requests.json')
                return logs
        def append(logs):
            endpoints = config.get('resourceEndpoints',[])
            if endpoint in endpoints:
                record['activeResourcesAtStart'] = 1 + sum(1 for request in logs if request['endpoint'] in endpoints and not request.get('finished'))
            logs.append(record)
        logs = update_log(append)
        def finish():
            def mark(logs):
                for request in logs:
                    if request.get('pid') == os.getpid(): request['finished'] = True
            update_log(mark)
        atexit.register(finish)
        delay = config.get('sleeps',{}).get(endpoint,0)
        if delay: time.sleep(delay)
        if endpoint == 'user' and config.get('userIDs'):
            count = sum(1 for r in logs if r['endpoint']=='user')
            ids = config['userIDs']
            print(json.dumps({'id':ids[min(count-1,len(ids)-1)]})); sys.exit(0)
        if method == 'PUT':
            if config.get('putSleep'): time.sleep(config['putSleep'])
            if config.get('putError'):
                print(config['putError'],file=sys.stderr); sys.exit(1)
            if config.get('putInvalidJSON'): print('unconfirmed'); sys.exit(0)
            value = base64.b64decode(record['input']['content'])
            sha = hashlib.sha1(('blob '+str(len(value))+'\0').encode()+value).hexdigest()
            print(json.dumps({'content':{'sha':sha},'commit':{'sha':'3'*40,'html_url':'https://github.com/dev-zy23/demo/commit/'+'3'*40}}))
            sys.exit(0)
        if endpoint in config.get('errors',{}):
            print(config['errors'][endpoint],file=sys.stderr); sys.exit(1)
        if endpoint not in responses:
            print('HTTP 404 Not Found',file=sys.stderr); sys.exit(1)
        print(json.dumps(responses[endpoint]))
        """#
        try code.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        return Server(directory: dir, executable: binary, revision: hash(Data(original.utf8)), contentPath: contentPath,
                      content: original, responses: responses)
    }
    private func source(_ server: Server, accountID: Int64 = 123, branch: String = "main", timeout: TimeInterval = 60) -> GitHubWebsiteSource {
        GitHubWebsiteSource(service: server.service, accountID: accountID, repository: "dev-zy23/demo", branch: branch,
                            cacheDirectory: server.directory, timeout: timeout)
    }

    private func resourceFixtures(_ server: Server, additional: Int = 0, delay: TimeInterval = 0) throws -> [String: String] {
        var responses = server.responses
        let treeEndpoint = "repos/dev-zy23/demo/git/trees/" + treeSHA
        var tree = try XCTUnwrap(responses[treeEndpoint] as? [String: Any])
        var entries = try XCTUnwrap(tree["tree"] as? [[String: Any]])
        for index in 0..<additional {
            let data = Data("test-image-\(index)".utf8), path = "public/assets/extra\(index).png"
            let sha = hash(data)
            entries.append(["path": path, "mode": "100644", "type": "blob", "sha": sha, "size": data.count])
            responses["repos/dev-zy23/demo/git/blobs/" + sha] = ["sha": sha, "size": data.count, "encoding": "base64", "content": data.base64EncodedString()]
        }
        tree["tree"] = entries; responses[treeEndpoint] = tree
        try write(responses, to: server.directory.appendingPathComponent("responses.json"))
        let resources = Dictionary(uniqueKeysWithValues: entries.compactMap { entry -> (String, String)? in
            guard let path = entry["path"] as? String, path != server.contentPath, let sha = entry["sha"] as? String else { return nil }
            return (path, sha)
        })
        let endpoints = resources.values.map { "repos/dev-zy23/demo/git/blobs/" + $0 }
        try configure(server, ["resourceEndpoints": endpoints, "sleeps": Dictionary(uniqueKeysWithValues: endpoints.map { ($0, delay) })])
        return resources
    }

    func testLoadReportsRealPhasesAndUsesAtMostThreeConcurrentResourceRequests() async throws {
        let server = try server()
        let resources = try resourceFixtures(server, additional: 6, delay: 0.15)
        let recorder = WebsiteProgressRecorder()
        let snapshot = try await source(server).load { await recorder.append($0) }
        XCTAssertEqual(snapshot.resources.count, resources.count)
        let progress = await recorder.values()
        XCTAssertEqual(Array(progress.prefix(4)).map(\.stage), [.checkingAccount, .resolvingBranch, .listingFiles, .readingContent])
        let downloads = progress.filter { $0.stage == .downloadingResources }
        XCTAssertEqual(downloads.map(\.completed), (0...resources.count).map(Optional.some))
        XCTAssertTrue(downloads.allSatisfy { $0.total == resources.count })
        XCTAssertEqual(progress.last?.stage, .validating)
        var maximum = 0
        for request in try requests(server) where resources.values.contains(where: { request["endpoint"] as? String == "repos/dev-zy23/demo/git/blobs/" + $0 }) {
            maximum = max(maximum, try XCTUnwrap(request["activeResourcesAtStart"] as? Int))
        }
        XCTAssertGreaterThanOrEqual(maximum, 2, "Slow independent resource requests should overlap")
        XCTAssertLessThanOrEqual(maximum, 3)
        XCTAssertFalse(try requests(server).contains { $0["method"] as? String != "GET" })
    }

    func testRefreshReusesOnlyExactCachedBlobDataAndRefetchesHashMismatch() async throws {
        let server = try server()
        let resources = try resourceFixtures(server)
        let source = source(server)
        _ = try await source.load()
        let firstCount = try requests(server).count
        _ = try await source.load()
        let refreshed = try requests(server).dropFirst(firstCount)
        XCTAssertEqual(refreshed.filter { ($0["endpoint"] as? String)?.contains("/git/blobs/") == true }.count, 1, "Only content.json needs another blob read when all resources match")
        let cache = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: server.directory.appendingPathComponent("website-github"), includingPropertiesForKeys: nil).first)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cache)) as? [String: Any])
        var data = try XCTUnwrap(object["resources"] as? [String: String])
        let original = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(data["space.js"])))
        data["space.js"] = Data(repeating: 0, count: original.count).base64EncodedString()
        object["resources"] = data
        try write(object, to: cache)
        let beforeRepair = try requests(server).count
        let repaired = try await source.load()
        XCTAssertEqual(repaired.resources["space.js"], original)
        let repairCalls = try requests(server).dropFirst(beforeRepair).compactMap { $0["endpoint"] as? String }
        let scriptSHA = try XCTUnwrap(resources["public/space.js"])
        XCTAssertTrue(repairCalls.contains("repos/dev-zy23/demo/git/blobs/" + scriptSHA))
        XCTAssertEqual(repairCalls.filter { $0.contains("/git/blobs/") }.count, 2)
    }

    func testOverallLoadDeadlineBoundsAllResourceWavesAndDoesNotCachePartialResult() async throws {
        let server = try server()
        _ = try resourceFixtures(server, additional: 6, delay: 1.5)
        let recorder = WebsiteProgressRecorder()
        let source = source(server, timeout: 3)
        let started = Date()
        do { _ = try await source.load { await recorder.append($0) }; XCTFail("Expected overall timeout") }
        catch { XCTAssertEqual(error as? GitHubError, .timeout) }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        let progress = await recorder.values()
        XCTAssertTrue(progress.contains { $0.stage == .downloadingResources })
        XCTAssertFalse(progress.contains { $0.stage == .validating })
        let cached = await source.cached()
        XCTAssertNil(cached)
    }

    func testCancellingResourceLoadReapsActiveChildrenAndPreservesNoPartialCache() async throws {
        let server = try server()
        let resources = try resourceFixtures(server, additional: 3, delay: 10)
        let source = source(server)
        let task = Task { try await source.load() }
        for _ in 0..<150 {
            if try requests(server).contains(where: { request in resources.values.contains { request["endpoint"] as? String == "repos/dev-zy23/demo/git/blobs/" + $0 } }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let active = try requests(server).filter { request in resources.values.contains { request["endpoint"] as? String == "repos/dev-zy23/demo/git/blobs/" + $0 } }
        XCTAssertFalse(active.isEmpty)
        let cancelled = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(Date().timeIntervalSince(cancelled), 2)
        for record in active {
            let pid = try XCTUnwrap(record["pid"] as? Int32)
            XCTAssertEqual(kill(pid, 0), -1)
        }
        let cached = await source.cached()
        XCTAssertNil(cached)
    }

    func testSnapshotUsesFixedHeadAndBlobSHAIncludingBinaryResourcesAndExcludesHiddenFiles() async throws {
        let secretSHA = String(repeating: "9", count: 40)
        let server = try server(extraEntries: [
            ["path": "public/.private/secret.js", "type": "blob", "mode": "100644", "sha": secretSHA, "size": 10],
            ["path": ".env", "type": "blob", "mode": "100644", "sha": secretSHA, "size": 10]
        ])
        let value = try await source(server).load()
        XCTAssertEqual(value.headRevision, head)
        XCTAssertEqual(value.revision, server.revision)
        XCTAssertEqual(value.content, original)
        XCTAssertEqual(value.contentPath, "public/content.json")
        XCTAssertEqual(value.resources["assets/中文.png"], Data([0, 1, 2, 255]))
        XCTAssertEqual(value.websiteURL?.absoluteString, "https://dev-zy23.github.io/demo/")
        XCTAssertNil(value.resources["content.json"])
        let log = try requests(server)
        XCTAssertEqual(log.filter { ($0["endpoint"] as? String)?.contains("/commits/") == true }.count, 1)
        XCTAssertFalse(log.contains { ($0["endpoint"] as? String)?.contains(secretSHA) == true })
        XCTAssertTrue(log.contains { ($0["endpoint"] as? String) == "repos/dev-zy23/demo/git/trees/" + treeSHA })
        XCTAssertFalse(log.contains { ($0["endpoint"] as? String)?.contains("/contents/") == true })
    }

    func testRootContentDetectionAndOptionalPagesFailureDoNotBlockPreview() async throws {
        let server = try server(root: "")
        try configure(server, ["errors": ["repos/dev-zy23/demo/pages": "HTTP 403 Forbidden"]])
        let snapshot = try await source(server).load()
        XCTAssertEqual(snapshot.contentPath, "content.json")
        XCTAssertEqual(snapshot.resourceRoot, "")
        XCTAssertNotNil(snapshot.resources["index.html"])
        XCTAssertNil(snapshot.websiteURL)
    }

    func testTruncatedAndOversizedResourceTreesNeverProducePartialSnapshot() async throws {
        let server = try server()
        var responses = server.responses
        var tree = try XCTUnwrap(responses["repos/dev-zy23/demo/git/trees/" + treeSHA] as? [String: Any])
        tree["truncated"] = true
        responses["repos/dev-zy23/demo/git/trees/" + treeSHA] = tree
        try write(responses, to: server.directory.appendingPathComponent("responses.json"))
        do { _ = try await source(server).load(); XCTFail("Expected truncated rejection") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .oversized) }
        tree["truncated"] = false
        var entries = try XCTUnwrap(tree["tree"] as? [[String: Any]])
        entries += (0..<129).map { ["path": "public/assets/file\($0).png", "type": "blob", "mode": "100644", "sha": String(repeating: "9", count: 40), "size": 1] }
        tree["tree"] = entries
        responses["repos/dev-zy23/demo/git/trees/" + treeSHA] = tree
        try write(responses, to: server.directory.appendingPathComponent("responses.json"))
        do { _ = try await source(server).load(); XCTFail("Expected count rejection") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .oversized) }
        let cached = await source(server).cached()
        XCTAssertNil(cached)
    }

    func testAccountChangeRejectsSnapshotAndDoesNotReuseOtherAccountCache() async throws {
        let server = try server()
        let first = source(server)
        _ = try await first.load()
        let isolated = await source(server, accountID: 456).cached()
        XCTAssertNil(isolated)
        try configure(server, ["userIDs": [456]])
        do { _ = try await first.load(); XCTFail("Expected account change") }
        catch { XCTAssertEqual(error as? GitHubError, .authorizationChanged) }
        let previous = await first.cached()
        XCTAssertEqual(previous?.revision, server.revision)
    }

    func testSingleContentsPUTUsesPrivateInputFileBranchAndCASWithoutBodyInArguments() async throws {
        let server = try server()
        let updated = original.replacingOccurrences(of: "原始标题", with: "修改后的中文标题")
        let receipt = try await source(server).save(content: updated, expectedRevision: server.revision, message: "docs(site): update home title")
        XCTAssertEqual(receipt.revision, hash(Data(updated.utf8)))
        XCTAssertEqual(receipt.commitSHA, commitSHA)
        let puts = try requests(server).filter { $0["method"] as? String == "PUT" }
        XCTAssertEqual(puts.count, 1)
        let put = try XCTUnwrap(puts.first)
        let input = try XCTUnwrap(put["input"] as? [String: String])
        XCTAssertEqual(input["branch"], "main")
        XCTAssertEqual(input["sha"], server.revision)
        XCTAssertEqual(input["content"], Data(updated.utf8).base64EncodedString())
        XCTAssertEqual(put["inputMode"] as? Int, 0o600)
        XCTAssertEqual(put["directoryMode"] as? Int, 0o700)
        let args = try XCTUnwrap(put["args"] as? [String])
        XCTAssertFalse(args.joined().contains("修改后的中文标题"))
        XCTAssertFalse(args.joined().contains(Data(updated.utf8).base64EncodedString()))
        XCTAssertEqual(put["endpoint"] as? String, "repos/dev-zy23/demo/contents/public/content.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(put["inputPath"] as? String)))
    }

    func testStaleRevisionAndReadonlyStructureChangeAreRejectedBeforePUT() async throws {
        let server = try server()
        do { _ = try await source(server).save(content: original, expectedRevision: String(repeating: "9", count: 40), message: "docs: update title"); XCTFail("Expected CAS mismatch") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .changed) }
        let structural = original.replacingOccurrences(of: #""path":"works/""#, with: #""path":"changed/""#)
        do { _ = try await source(server).save(content: structural, expectedRevision: server.revision, message: "docs: update title"); XCTFail("Expected structural rejection") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .invalidContent) }
        XCTAssertFalse(try requests(server).contains { $0["method"] as? String == "PUT" })
    }

    func testConcurrentCASConflictAndUncertainWriteAreNotRetried() async throws {
        let server = try server()
        let updated = original.replacingOccurrences(of: "原始标题", with: "新标题")
        try configure(server, ["putError": "HTTP 409 Conflict"])
        do { _ = try await source(server).save(content: updated, expectedRevision: server.revision, message: "docs: update title"); XCTFail("Expected conflict") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .changed) }
        try configure(server, ["putError": "dial tcp: network is unreachable"])
        do { _ = try await source(server).save(content: updated, expectedRevision: server.revision, message: "docs: update title"); XCTFail("Expected uncertain write") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .unconfirmedSave) }
        XCTAssertEqual(try requests(server).filter { $0["method"] as? String == "PUT" }.count, 2)
    }

    func testWriteTimeoutPreservesUnconfirmedStateInsteadOfRetrying() async throws {
        let server = try server()
        try configure(server, ["putSleep": 10])
        let updated = original.replacingOccurrences(of: "原始标题", with: "新标题")
        // The total budget includes account/head/content preflight processes.
        // Give those normal local requests room under a busy full-suite run,
        // while the ten-second PUT response still exceeds the shared deadline.
        let adapter = source(server, timeout: 3)
        let saving = Task { try await adapter.save(content: updated, expectedRevision: server.revision, message: "docs: update title") }
        defer { saving.cancel() }
        let startupDeadline = ProcessInfo.processInfo.systemUptime + 5
        var began = false
        while ProcessInfo.processInfo.systemUptime < startupDeadline {
            // The fixture atomically publishes this durable record only after
            // it has opened the private input and entered the actual PUT.
            if try requests(server).contains(where: { $0["method"] as? String == "PUT" }) { began = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard began else {
            saving.cancel()
            _ = try? await saving.value
            XCTFail("The timeout fixture never reached its PUT-start barrier; preflight exhausted the test budget")
            return
        }
        XCTAssertEqual(try requests(server).filter { $0["method"] as? String == "PUT" }.count, 1)
        do { _ = try await saving.value; XCTFail("Expected uncertain timeout after PUT started") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .unconfirmedSave) }
        XCTAssertEqual(try requests(server).filter { $0["method"] as? String == "PUT" }.count, 1)
    }

    func testCancellationAfterPUTStartsIsUnconfirmedAndNeverRetried() async throws {
        let server = try server()
        try configure(server, ["putSleep": 10])
        let source = source(server)
        let updated = original.replacingOccurrences(of: "原始标题", with: "新标题")
        let task = Task { try await source.save(content: updated, expectedRevision: server.revision, message: "docs: update title") }
        for _ in 0..<100 {
            if (try? requests(server).contains(where: { $0["method"] as? String == "PUT" })) == true { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(try requests(server).filter { $0["method"] as? String == "PUT" }.count, 1)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected uncertain cancellation") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .unconfirmedSave) }
        XCTAssertEqual(try requests(server).filter { $0["method"] as? String == "PUT" }.count, 1)
    }

    func testChangedAccountAfterSnapshotReadNeverCachesTheResult() async throws {
        let server = try server()
        try configure(server, ["userIDs": [123, 456]])
        let source = source(server)
        do { _ = try await source.load(); XCTFail("Expected changed account after reading resources") }
        catch { XCTAssertEqual(error as? GitHubError, .authorizationChanged) }
        let cached = await source.cached()
        XCTAssertNil(cached)
    }

    func testInvalidBase64AndOversizedBlobAreRejectedBeforePreview() async throws {
        let server = try server()
        var responses = server.responses
        let endpoint = "repos/dev-zy23/demo/git/blobs/" + server.revision
        var blob = try XCTUnwrap(responses[endpoint] as? [String: Any])
        blob["content"] = "not base64!"
        responses[endpoint] = blob
        try write(responses, to: server.directory.appendingPathComponent("responses.json"))
        do { _ = try await source(server).load(); XCTFail("Expected invalid base64") }
        catch { XCTAssertEqual(error as? GitHubError, .invalidResponse) }
        responses = server.responses
        var tree = try XCTUnwrap(responses["repos/dev-zy23/demo/git/trees/" + treeSHA] as? [String: Any])
        var entries = try XCTUnwrap(tree["tree"] as? [[String: Any]])
        entries.append(["path": "public/assets/large.png", "mode": "100644", "type": "blob", "sha": String(repeating: "9", count: 40), "size": WebsiteLimits.resourceBytes + 1])
        tree["tree"] = entries
        responses["repos/dev-zy23/demo/git/trees/" + treeSHA] = tree
        try write(responses, to: server.directory.appendingPathComponent("responses.json"))
        do { _ = try await source(server).load(); XCTFail("Expected declared size limit") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .oversized) }
    }

    private func run(id: Int, status: String, conclusion: String? = nil, name: String = "Deploy Pages", sha: String? = nil, attempt: Int = 1) -> [String: Any] {
        ["id": id, "workflow_id": 10, "name": name, "path": ".github/workflows/\(name == "Tests" ? "tests" : "deploy").yml",
         "head_sha": sha ?? commitSHA, "head_branch": "main", "status": status, "conclusion": conclusion as Any? ?? NSNull(),
         "html_url": "https://github.com/dev-zy23/demo/actions/runs/\(id)", "run_attempt": attempt]
    }
    func testPublicationTracksOnlyMatchingDeploymentRunAndDoesNotConfuseCommitWithDeployment() async throws {
        let server = try server()
        let source = source(server)
        let receipt = WebsiteSaveReceipt(location: source.location, revision: server.revision, commitSHA: commitSHA)
        var responses = server.responses
        let scenarios: [([[String: Any]], WebsitePublicationStatus.State)] = [
            ([], .notConfigured),
            ([run(id: 1, status: "completed", conclusion: "success", name: "Tests")], .notConfigured),
            ([run(id: 1, status: "completed", conclusion: "success", sha: head)], .notConfigured),
            ([run(id: 1, status: "queued")], .pending),
            ([run(id: 1, status: "in_progress")], .running),
            ([run(id: 1, status: "completed", conclusion: "failure")], .failed),
            ([run(id: 1, status: "completed", conclusion: "skipped")], .notConfigured),
            ([run(id: 1, status: "completed", conclusion: "failure"), run(id: 2, status: "completed", conclusion: "success", attempt: 2)], .succeeded),
            ([run(id: 1, status: "completed", conclusion: "success", attempt: 3), run(id: 2, status: "in_progress", attempt: 1)], .running)
        ]
        for (runs, expected) in scenarios {
            responses["repos/dev-zy23/demo/actions/runs"] = ["total_count": runs.count, "workflow_runs": runs]
            try write(responses, to: server.directory.appendingPathComponent("responses.json"))
            let result = try await source.publicationStatus(receipt: receipt)
            XCTAssertEqual(result.state, expected)
        }
        let log = try requests(server)
        let request = try XCTUnwrap(log.first { $0["endpoint"] as? String == "repos/dev-zy23/demo/actions/runs" })
        let args = try XCTUnwrap(request["args"] as? [String])
        XCTAssertTrue(args.contains("head_sha=" + commitSHA))
        XCTAssertTrue(args.contains("branch=main"))
    }

    func testWebsiteCacheIsBoundedAndSeparatedByBranch() async throws {
        let server = try server()
        var responses = server.responses
        for index in 0..<7 {
            responses["repos/dev-zy23/demo/commits/branch\(index)"] = responses["repos/dev-zy23/demo/commits/main"]
        }
        try write(responses, to: server.directory.appendingPathComponent("responses.json"))
        for index in 0..<7 { _ = try await source(server, branch: "branch\(index)").load() }
        let cache = server.directory.appendingPathComponent("website-github")
        let files = try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.fileSizeKey])
        XCTAssertLessThanOrEqual(files.count, 5)
        XCTAssertLessThanOrEqual(try files.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }, 64 * 1_024 * 1_024)
        let absent = await source(server, branch: "unseen").cached()
        XCTAssertNil(absent)
        let latest = await source(server, branch: "branch6").cached()
        XCTAssertEqual(latest?.location.branch, "branch6")
        let oversizedCache = cache.appendingPathComponent("old-oversized.json")
        XCTAssertTrue(FileManager.default.createFile(atPath: oversizedCache.path, contents: nil))
        let handle = try FileHandle(forWritingTo: oversizedCache)
        try handle.truncate(atOffset: UInt64(64 * 1_024 * 1_024))
        try handle.close()
        _ = try await source(server, branch: "branch6").load()
        XCTAssertFalse(FileManager.default.fileExists(atPath: oversizedCache.path), "Byte budget must evict a cache file even when file count is small")
    }
}

private actor WebsiteProgressRecorder {
    private var events: [WebsiteLoadProgress] = []
    func append(_ value: WebsiteLoadProgress) { events.append(value) }
    func values() -> [WebsiteLoadProgress] { events }
}
