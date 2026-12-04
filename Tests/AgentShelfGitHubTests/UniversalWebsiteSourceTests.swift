import CryptoKit
import XCTest
import AgentShelfWebsite
@testable import AgentShelfGitHub

final class UniversalWebsiteSourceTests: XCTestCase {
    private let html = "<!doctype html><html><head><meta charset=\"utf-8\"></head><body><h1>原始文字</h1></body></html>"
    private let head = String(repeating: "1", count: 40)
    private let nextHead = String(repeating: "3", count: 40)
    private let tree = String(repeating: "2", count: 40)
    private let legacy = #"{"schemaVersion":1,"site":{"name":"Test","navigation":[{"page":"home","label":"首页","path":""},{"page":"works","label":"作品","path":"works/"},{"page":"solutions","label":"方案","path":"solutions/"},{"page":"notes","label":"随笔","path":"notes/"},{"page":"about","label":"关于","path":"about/"}]},"pages":{"home":{"title":"原始文字"},"works":{"entries":[]},"solutions":{"entries":[]},"notes":{"entries":[]},"about":{"intro":"介绍"}}}"#

    private struct Fixture {
        let directory: URL
        let executable: URL
        func source(timeout: TimeInterval = 10) -> GitHubWebsiteSource {
            GitHubWebsiteSource(service: GitHubService(cacheDirectory: directory, executableURL: executable), accountID: 123,
                repository: "fixture/site", branch: "main", cacheDirectory: directory, timeout: timeout,
                assetStore: WebsiteAssetStore(directory: directory.appendingPathComponent("private-assets")))
        }
    }

    private func fixture(files: [String: Data]? = nil) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-UniversalSourceTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("requests"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        var responses: [String: Any] = ["user": ["id": 123], "repos/fixture/site/pages": ["html_url": "https://fixture.github.io/site/"]]
        var entries: [[String: Any]] = []
        for (path, data) in files ?? ["dist/index.html": Data(html.utf8), "dist/nested/index.html": Data(html.utf8), "dist/app.mjs": Data("export const value=1;".utf8)] {
            var blob = Data("blob \(data.count)\0".utf8); blob.append(data)
            let sha = Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
            entries.append(["path": path, "mode": "100644", "type": "blob", "sha": sha, "size": data.count])
            responses["repos/fixture/site/git/blobs/" + sha] = ["sha": sha, "size": data.count, "encoding": "base64", "content": data.base64EncodedString()]
        }
        responses["repos/fixture/site/git/trees/" + tree] = ["truncated": false, "tree": entries]
        try JSONSerialization.data(withJSONObject: responses).write(to: directory.appendingPathComponent("responses.json"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("configuration.json"))
        let executable = directory.appendingPathComponent("fake-gh")
        try #"""
        #!/usr/bin/python3
        import base64, hashlib, json, os, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        config = json.loads((root/'configuration.json').read_text())
        responses = json.loads((root/'responses.json').read_text())
        args = sys.argv[1:]
        method = args[args.index('--method')+1]
        endpoint = args[args.index('--method')+2]
        record = {'method':method,'endpoint':endpoint,'arguments':args}
        if '--input' in args:
            path = pathlib.Path(args[args.index('--input')+1])
            record.update(input=json.loads(path.read_text()),inputPath=str(path),inputMode=path.stat().st_mode & 0o777,directoryMode=path.parent.stat().st_mode & 0o777)
        log=root/'requests'/(str(time.time_ns())+'-'+str(os.getpid()))
        log.with_suffix('.tmp').write_text(json.dumps(record));log.with_suffix('.tmp').replace(log.with_suffix('.json'))
        if method != 'GET':
            if method != 'POST' or endpoint != 'graphql':
                print('HTTP 403 unexpected mutation',file=sys.stderr);sys.exit(1)
            if config.get('postBarrier'):
                started=root/'mutation-started.json'
                started.with_suffix('.tmp').write_text(json.dumps(record));started.with_suffix('.tmp').replace(started)
                while not (root/'release-mutation').exists():time.sleep(0.01)
            if config.get('postSleep'):time.sleep(config['postSleep'])
            if config.get('semanticError'):
                print(json.dumps({'errors':[config['semanticError']]}));print('gh: mutation failed',file=sys.stderr);sys.exit(1)
            if config.get('postError'):
                print(config['postError'],file=sys.stderr);sys.exit(1)
            if config.get('invalidResponse'):print('unconfirmed');sys.exit(0)
            values={entry['path']:entry for entry in responses['repos/fixture/site/git/trees/'+'2'*40]['tree']}
            for file in record['input']['variables']['input']['fileChanges']['additions']:
                data=base64.b64decode(file['contents']);sha=hashlib.sha1(('blob '+str(len(data))+'\0').encode()+data).hexdigest()
                values[file['path']]={'path':file['path'],'mode':'100644','type':'blob','sha':sha,'size':len(data)}
                responses['repos/fixture/site/git/blobs/'+sha]={'sha':sha,'size':len(data),'encoding':'base64','content':file['contents']}
            responses['repos/fixture/site/git/trees/'+'2'*40]={'truncated':False,'tree':list(values.values())}
            (root/'responses.json').write_text(json.dumps(responses))
            config['head']='3'*40;(root/'configuration.json').write_text(json.dumps(config))
            print(json.dumps({'data':{'createCommitOnBranch':{'commit':{'oid':'3'*40,'url':'https://github.com/fixture/site/commit/'+'3'*40}}}}));sys.exit(0)
        if endpoint=='user' and config.get('changeAccountAfterMutation'):
            prior=[json.loads(path.read_text()) for path in (root/'requests').glob('*.json')]
            if any(item['method']=='POST' for item in prior):print('{"id":999}');sys.exit(0)
        if endpoint=='repos/fixture/site/commits/main':
            print(json.dumps({'sha':config.get('head','1'*40),'commit':{'tree':{'sha':'2'*40}}}));sys.exit(0)
        if endpoint not in responses:print('HTTP 404 Not Found',file=sys.stderr);sys.exit(1)
        print(json.dumps(responses[endpoint]))
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return Fixture(directory: directory, executable: executable)
    }

    private func configure(_ fixture: Fixture, _ config: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: config).write(to: fixture.directory.appendingPathComponent("configuration.json"), options: .atomic)
    }

    private func requests(_ fixture: Fixture) throws -> [[String: Any]] {
        try FileManager.default.contentsOfDirectory(at: fixture.directory.appendingPathComponent("requests"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: $0)) as? [String: Any])
            }
    }

    private func styled(_ content: String) throws -> String {
        var document = try WebsiteDocument(content: content), manifest = document.universalManifest
        manifest.patches.append(.init(id: "heading", pagePath: "/", anchor: .init(selector: "h1", tag: "h1"), style: .init(fontSize: 28, color: "#336699")))
        try document.replaceUniversalManifest(content: UniversalWebsiteDocument(manifest: manifest).encodedContent())
        return try document.encodedContent()
    }

    func testGenericLoadDiscoversAllHTMLRoutesAndCachesOnlyAllowedBuildResources() async throws {
        let fixture = try fixture(files: ["out/index.html": Data(html.utf8), "out/nested/index.html": Data(html.utf8),
            "out/data/list.json": Data("[1,2]".utf8), "out/app.mjs": Data("export const value=1".utf8),
            "out/package.json": Data("SECRET".utf8), "out/tsconfig.json": Data("SECRET".utf8), "out/node_modules/private.js": Data("SECRET".utf8)])
        let source = fixture.source(), snapshot = try await source.load()
        XCTAssertEqual(snapshot.contentPath, "out/agentshelf.design.json")
        XCTAssertEqual(snapshot.resourceRoot, "out")
        XCTAssertEqual(snapshot.revision, head)
        XCTAssertEqual(Set(try WebsiteDocument(content: snapshot.content).pages.map(\.id)), ["/", "/nested/"])
        XCTAssertEqual(Set(snapshot.resources.keys), ["index.html", "nested/index.html", "data/list.json", "app.mjs"])
        let cached = await source.cached()
        XCTAssertEqual(cached, snapshot)
        XCTAssertFalse(try requests(fixture).contains { $0["method"] as? String != "GET" })
    }

    func testBundleUsesOnePrivateGraphQLMutationWithExactHeadAndAllFilesThenReloads() async throws {
        let fixture = try fixture(), source = fixture.source()
        let snapshot = try await source.load(), content = try styled(snapshot.content)
        let receipt = try await source.save(content: content, expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "feat: style heading")
        let writes = try requests(fixture).filter { $0["method"] as? String != "GET" }
        XCTAssertEqual(writes.count, 1)
        let request = try XCTUnwrap(writes.first)
        XCTAssertEqual(request["method"] as? String, "POST")
        XCTAssertEqual(request["endpoint"] as? String, "graphql")
        XCTAssertEqual(request["inputMode"] as? Int, 0o600)
        XCTAssertEqual(request["directoryMode"] as? Int, 0o700)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(request["inputPath"] as? String)))
        let input = try XCTUnwrap(request["input"] as? [String: Any])
        let variables = try XCTUnwrap(input["variables"] as? [String: Any])
        let mutation = try XCTUnwrap(variables["input"] as? [String: Any])
        XCTAssertEqual(mutation["expectedHeadOid"] as? String, head)
        XCTAssertEqual((mutation["branch"] as? [String: String])?["repositoryNameWithOwner"], "fixture/site")
        XCTAssertEqual((mutation["branch"] as? [String: String])?["refName"], "main")
        let changes = try XCTUnwrap(mutation["fileChanges"] as? [String: Any])
        let additions = try XCTUnwrap(changes["additions"] as? [[String: String]])
        XCTAssertEqual(Set(additions.compactMap { $0["path"] }), ["dist/agentshelf.design.json", "dist/agentshelf-runtime.js", "dist/agentshelf-LICENSE.txt", "dist/index.html", "dist/nested/index.html"])
        let repositoryRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let license = try Data(contentsOf: repositoryRoot.appendingPathComponent("LICENSE"))
        let encodedLicense = try XCTUnwrap(additions.first { $0["path"] == "dist/agentshelf-LICENSE.txt" }?["contents"])
        XCTAssertEqual(try XCTUnwrap(Data(base64Encoded: encodedLicense)), license, "The single commit must include the complete project license without rewriting its bytes")
        XCTAssertEqual(receipt.revision, nextHead)
        XCTAssertEqual(receipt.commitSHA, nextHead)
        let loaded = try await source.load()
        XCTAssertEqual(loaded.content, content)
        XCTAssertEqual(loaded.resources[UniversalWebsitePublication.runtimeLicensePath], license)
        XCTAssertEqual(receipt.writeBaseline, WebsiteWriteBaseline(snapshot: loaded))
        XCTAssertEqual(loaded.revision, nextHead)
    }

    func testLegacyBundleRequiresTheExactResourceHeadEvenWhenContentBlobDidNotChange() async throws {
        let fixture = try fixture(files: ["public/content.json": Data(legacy.utf8), "public/index.html": Data((html + "<!-- ZYAI_SITE_CONTENT -->").utf8)])
        let source = fixture.source(), snapshot = try await source.load()
        try configure(fixture, ["head": String(repeating: "4", count: 40)])
        do { _ = try await source.save(content: styled(snapshot.content), expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "feat: style heading"); XCTFail("Expected exact-head conflict") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .changed) }
        XCTAssertFalse(try requests(fixture).contains { $0["method"] as? String != "GET" })
    }

    func testMissingBaselineCannotFallBackToSingleFilePUT() async throws {
        let fixture = try fixture(), source = fixture.source(), snapshot = try await source.load()
        do { _ = try await source.save(content: styled(snapshot.content), expectedRevision: snapshot.revision, message: "feat: style heading"); XCTFail("Expected baseline requirement") }
        catch { XCTAssertTrue(error is UniversalWebsitePublicationError) }
        XCTAssertFalse(try requests(fixture).contains { $0["method"] as? String != "GET" })
    }

    func testGraphQLSemanticConflictAndPermissionErrorsAreNotRetriedEvenWhenGhExitsNonzero() async throws {
        for (error, expected) in [(["type": "STALE_DATA", "message": "Expected head oid does not match"], WebsiteSourceError.changed),
                                  (["type": "FORBIDDEN", "message": "Protected branch"], WebsiteSourceError.notWritable)] {
            let fixture = try fixture(), source = fixture.source(), snapshot = try await source.load()
            try configure(fixture, ["semanticError": error])
            do { _ = try await source.save(content: styled(snapshot.content), expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "feat: style heading"); XCTFail("Expected mutation failure") }
            catch { XCTAssertEqual(error as? WebsiteSourceError, expected) }
            XCTAssertEqual(try requests(fixture).filter { $0["method"] as? String == "POST" }.count, 1)
        }
    }

    func testUnknownMutationResultAndChangedAccountPreserveUnconfirmedStateWithoutRetry() async throws {
        for config: [String: Any] in [["invalidResponse": true], ["postError": "unexpected EOF"], ["changeAccountAfterMutation": true]] {
            let fixture = try fixture(), source = fixture.source(), snapshot = try await source.load()
            try configure(fixture, config)
            do { _ = try await source.save(content: styled(snapshot.content), expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "feat: style heading"); XCTFail("Expected unconfirmed result") }
            catch { XCTAssertEqual(error as? WebsiteSourceError, .unconfirmedSave) }
            XCTAssertEqual(try requests(fixture).filter { $0["method"] as? String == "POST" }.count, 1)
        }
    }

    func testCancellationDuringMutationIsUnconfirmedAndNeverRetried() async throws {
        let fixture = try fixture(), source = fixture.source(), snapshot = try await source.load(), content = try styled(snapshot.content)
        let started = fixture.directory.appendingPathComponent("mutation-started.json")
        let release = fixture.directory.appendingPathComponent("release-mutation")
        try configure(fixture, ["postBarrier": true])
        let saving = Task { try await source.save(content: content, expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "feat: style heading") }
        defer {
            saving.cancel()
            try? Data().write(to: release)
        }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: started.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard FileManager.default.fileExists(atPath: started.path) else {
            saving.cancel()
            _ = try? await saving.value
            XCTFail("The GraphQL mutation did not reach its durable startup barrier within five seconds")
            return
        }
        // The fake has read the private input and atomically published a copy
        // before signalling startup. Observe that copy, never an in-flight .tmp
        // log or the source-owned input file after cancellation removes it.
        let observed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: started)) as? [String: Any])
        XCTAssertEqual(observed["method"] as? String, "POST")
        XCTAssertEqual(observed["endpoint"] as? String, "graphql")
        let inputPath = try XCTUnwrap(observed["inputPath"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inputPath))
        XCTAssertEqual(try requests(fixture).filter { $0["method"] as? String == "POST" }.count, 1)
        saving.cancel()
        do { _ = try await saving.value; XCTFail("Expected unconfirmed cancellation") }
        catch { XCTAssertEqual(error as? WebsiteSourceError, .unconfirmedSave) }
        XCTAssertEqual(try requests(fixture).filter { $0["method"] as? String == "POST" }.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inputPath), "The source must clean its private request once the cancelled mutation returns")
    }

    func testOversizedSingleCommitIsRejectedBeforeAnyMutation() async throws {
        let largeHTML = Data(("<html><head></head><body>" + String(repeating: "x", count: 3_400_000) + "</body></html>").utf8)
        let fixture = try fixture(files: ["index.html": largeHTML, "second.html": largeHTML]), source = fixture.source()
        let snapshot = try await source.load()
        do { _ = try await source.save(content: styled(snapshot.content), expectedRevision: snapshot.revision, baseline: .init(snapshot: snapshot), message: "feat: style heading"); XCTFail("Expected bounded mutation size") }
        catch { XCTAssertTrue(error is UniversalWebsitePublicationError) }
        XCTAssertFalse(try requests(fixture).contains { $0["method"] as? String != "GET" })
    }
}
