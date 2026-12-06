import Foundation
import XCTest
import CoreGraphics
import ImageIO
@testable import AgentShelfMedia

final class CreativeAgentServiceTests:XCTestCase {
    private struct Fixture {
        let directory:URL
        let library:MediaLibrary
        let projects:CreativeProjectStore
        let publications:PublicationStore
        let service:CreativeAgentService
    }
    private func fixture()throws->Fixture {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-AgentService-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        addTeardownBlock{try? FileManager.default.removeItem(at:directory)}
        let library=MediaLibrary(directory:directory.appendingPathComponent("Library"),cacheDirectory:directory.appendingPathComponent("Cache"))
        let projects=CreativeProjectStore(directory:directory.appendingPathComponent("Projects"))
        let publications=PublicationStore(directory:directory.appendingPathComponent("Publications"))
        return Fixture(directory:directory,library:library,projects:projects,publications:publications,
                       service:CreativeAgentService(library:library,projects:projects,publications:publications,directory:directory.appendingPathComponent("Agent")))
    }
    private func fields(_ json:MediaJSON)throws->[String:MediaJSON] {
        guard case .object(let values)=json else{throw MediaError.disk};return values
    }
    private func value<T:Decodable>(_ name:String,in json:MediaJSON,as type:T.Type)throws->T {
        try XCTUnwrap(fields(json)[name]).decode(type)
    }
    private func create(_ fixture:Fixture,title:String="共同创作")async throws->CreativeProject {
        let result=try await fixture.service.invoke("create_project",arguments:.object(["title":.string(title)]))
        return try value("project",in:result,as:CreativeProject.self)
    }
    private func png(_ fixture:Fixture,red:CGFloat=0.2)throws->URL {
        let url=fixture.directory.appendingPathComponent("Agent 原图.png")
        let context=try XCTUnwrap(CGContext(data:nil,width:16,height:12,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red:red,green:0.4,blue:0.7,alpha:1));context.fill(CGRect(x:0,y:0,width:16,height:12))
        let destination=try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil))
        CGImageDestinationAddImage(destination,try XCTUnwrap(context.makeImage()),nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination));return url
    }
    private func arguments(project:CreativeProject,path:URL,role:String?=nil,key:String?=nil)->MediaJSON {
        var values:[String:MediaJSON]=["path":.string(path.path),"project_id":.string(project.id),"expected_revision":.number(Double(project.revision))]
        if let role{values["role"] = .string(role)};if let key{values["idempotency_key"] = .string(key)}
        return .object(values)
    }

    func testCreateLinksInitialDraftAndDuplicateNamesRemainSeparateIDResults()async throws {
        let f=try fixture(),first=try await create(f,title:"中文同名"),second=try await create(f,title:"中文同名")
        XCTAssertNotEqual(first.id,second.id)
        let draft=try await f.publications.load(id:XCTUnwrap(first.publicationDraftID))
        XCTAssertEqual(first.allPublicationDraftIDs,[draft.id]);XCTAssertEqual(draft.title,"中文同名")
        let listed=try await f.service.invoke("list_projects",arguments:.object(["query":.string("文同")]))
        let values=try value("projects",in:listed,as:[CreativeProject].self)
        XCTAssertEqual(Set(values.map(\.id)),Set([first.id,second.id]))
    }

    func testIdempotencyPersistsAcrossServicesAndRejectsChangedInputs()async throws {
        let f=try fixture(),args:MediaJSON = .object(["title":.string("幂等项目"),"idempotency_key":.string("request-1")])
        let first=try await f.service.invoke("create_project",arguments:args)
        let other=CreativeAgentService(library:f.library,projects:f.projects,publications:f.publications,directory:f.directory.appendingPathComponent("Agent"))
        let second=try await other.invoke("create_project",arguments:args)
        XCTAssertEqual(first,second)
        do {_ = try await other.invoke("create_project",arguments:.object(["title":.string("不同项目"),"idempotency_key":.string("request-1")]));XCTFail("Different input must not reuse a key")}
        catch {XCTAssertEqual(error as? AgentServiceError,.idempotencyConflict)}
        let projects=try await f.projects.list(),drafts=try await f.publications.list()
        XCTAssertEqual(projects.count,1);XCTAssertEqual(drafts.count,1)
    }

    func testConcurrentSameKeyDoesNotCreateDuplicateGraph()async throws {
        let f=try fixture(),args:MediaJSON = .object(["title":.string("并行"),"idempotency_key":.string("concurrent")])
        let other=CreativeAgentService(library:f.library,projects:f.projects,publications:f.publications,directory:f.directory.appendingPathComponent("Agent"))
        let first=Task{try await f.service.invoke("create_project",arguments:args)}
        let second=Task{try await other.invoke("create_project",arguments:args)}
        let outcomes=await [first.result,second.result]
        let successes=outcomes.compactMap{try? $0.get()}
        XCTAssertFalse(successes.isEmpty)
        for case .failure(let error) in outcomes {XCTAssertEqual(error as? AgentServiceError,.operationInProgress)}
        let replay=try await f.service.invoke("create_project",arguments:args)
        XCTAssertEqual(replay,successes.first)
        let projects=try await f.projects.list(),drafts=try await f.publications.list()
        XCTAssertEqual(projects.count,1);XCTAssertEqual(drafts.count,1)
    }

    func testImportCopiesOriginalAttachesByCASAndBindsIdempotencyToFileBytes()async throws {
        let f=try fixture(),project=try await create(f),file=try png(f),original=try Data(contentsOf:file)
        let args=arguments(project:project,path:file,key:"image-input")
        let result=try await f.service.invoke("import_asset",arguments:args)
        let saved=try value("project",in:result,as:CreativeProject.self)
        XCTAssertEqual(saved.revision,project.revision+1);XCTAssertEqual(saved.assetIDs.count,1)
        let source=try await f.library.assetURL(id:XCTUnwrap(saved.assetIDs.first))
        XCTAssertNotEqual(source,file);XCTAssertEqual(try Data(contentsOf:source),original)
        let replay=try await f.service.invoke("import_asset",arguments:args);XCTAssertEqual(replay,result)
        _ = try png(f,red:0.9)
        do {_ = try await f.service.invoke("import_asset",arguments:args);XCTFail("Same path with changed bytes must reject the key")}
        catch {XCTAssertEqual(error as? AgentServiceError,.idempotencyConflict)}
        XCTAssertEqual(try Data(contentsOf:source),original)
        do {_ = try await f.projects.save(project,expectedRevision:project.revision);XCTFail("Stale GUI save must not erase the new link")}
        catch {XCTAssertEqual(error as? MediaError,.conflict)}
    }

    func testMultipleDraftsWechatAndNullPatchKeepOtherDraftAndRejectStaleRevision()async throws {
        let f=try fixture(),project=try await create(f),original=try await f.publications.load(id:XCTUnwrap(project.publicationDraftID))
        let result=try await f.service.invoke("create_draft",arguments:.object(["project_id":.string(project.id),"expected_revision":.number(Double(project.revision)),"platform":.string("wechatChannels"),"format":.string("videoPost"),"body":.string("Agent 中文\r\n草稿"),"idempotency_key":.string("draft-1")]))
        let saved=try value("project",in:result,as:CreativeProject.self),draft=try value("draft",in:result,as:PublicationDraft.self)
        XCTAssertEqual(Set(saved.allPublicationDraftIDs),Set([original.id,draft.id]));XCTAssertEqual(saved.publicationDraftID,draft.id)
        XCTAssertEqual(draft.platform,.wechatChannels);XCTAssertEqual(draft.platform.title,"视频号")
        let updated=try await f.service.invoke("update_draft",arguments:.object(["draft_id":.string(draft.id),"expected_revision":.number(Double(draft.revision)),"patch":.object(["body":.null,"title":.string("人工精修"),"topics":.array([.string("中文")]),"cover_artifact_id":.null])]))
        let latest=try value("draft",in:updated,as:PublicationDraft.self)
        XCTAssertEqual(latest.body,"");XCTAssertEqual(latest.title,"人工精修");XCTAssertEqual(latest.topics,["中文"])
        do {_ = try await f.service.invoke("update_draft",arguments:.object(["draft_id":.string(draft.id),"expected_revision":.number(Double(draft.revision)),"patch":.object(["body":.string("旧 Agent 不应覆盖")])]));XCTFail("Stale updates must fail")}
        catch {XCTAssertEqual(error as? MediaError,.conflict)}
        let unchanged=try await f.publications.load(id:original.id);XCTAssertEqual(unchanged,original)
        let listed=try await f.service.invoke("list_drafts",arguments:.object(["project_id":.string(project.id)]))
        XCTAssertEqual(try value("drafts",in:listed,as:[PublicationDraft].self).count,2)
    }

    func testArtifactRolesScopeAndDraftReferencesAreValidated()async throws {
        let f=try fixture(),project=try await create(f),other=try await create(f,title:"其他项目"),file=try png(f)
        let result=try await f.service.invoke("add_artifact",arguments:arguments(project:project,path:file,role:"cover",key:"cover-1"))
        let saved=try value("project",in:result,as:CreativeProject.self)
        let record=try XCTUnwrap(fields(result)["artifact"]),artifact=try value("artifact",in:record,as:MediaArtifact.self)
        XCTAssertEqual(saved.artifactIDs,[artifact.id]);XCTAssertTrue(saved.assetIDs.contains(artifact.projectID))
        let listed=try await f.service.invoke("list_artifacts",arguments:.object(["project_id":.string(saved.id)]))
        guard case .array(let values)=try fields(listed)["artifacts"] else{return XCTFail("Missing artifacts")}
        XCTAssertEqual(values.count,1);XCTAssertEqual(try fields(values[0])["role"],.string("cover"))
        let original=try await f.publications.load(id:XCTUnwrap(other.publicationDraftID))
        do {_ = try await f.service.invoke("update_draft",arguments:.object(["draft_id":.string(original.id),"expected_revision":.number(Double(original.revision)),"patch":.object(["ordered_image_ids":.array([.string(artifact.id)])])]));XCTFail("Cross-project material must not leak into a draft")}
        catch {XCTAssertTrue(error is AgentServiceError)}
        let unchanged=try await f.publications.load(id:original.id);XCTAssertEqual(unchanged,original)
    }

    func testSubtitleIsImmutableUTF8AttachmentWithPrivatePermissionsAndTamperDetection()async throws {
        let f=try fixture(),project=try await create(f),file=f.directory.appendingPathComponent("字幕.srt")
        let original=Data("1\r\n00:00:00,000 --> 00:00:01,000\r\n中文字幕\r\n".utf8);try original.write(to:file)
        let result=try await f.service.invoke("add_artifact",arguments:arguments(project:project,path:file,role:"subtitle",key:"subtitle-1"))
        let saved=try value("project",in:result,as:CreativeProject.self),id=try XCTUnwrap(saved.attachmentIDs.first)
        let attachment=try await f.service.attachment(id:id),url=try await f.service.attachmentURL(id:id)
        XCTAssertEqual(attachment.projectRevision,saved.revision);XCTAssertEqual(attachment.role,.subtitle)
        XCTAssertEqual(try Data(contentsOf:url),original);XCTAssertEqual(try Data(contentsOf:file),original)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? NSNumber)?.intValue,0o600)
        let listed=try await f.service.invoke("list_artifacts",arguments:.object(["project_id":.string(project.id)]))
        guard case .array(let attachments)=try fields(listed)["attachments"] else{return XCTFail("Missing attachments")};XCTAssertEqual(attachments.count,1)
        try Data("篡改".utf8).write(to:url)
        do {_ = try await f.service.attachmentURL(id:id);XCTFail("Do not export modified attachment bytes")}
        catch {XCTAssertEqual(error as? MediaError,.disk)}
    }

    func testRegisteredAssetCancellationReturnsRecoverableFailureWithoutAttaching()async throws {
        let f=try fixture(),project=try await create(f),file=try png(f),gate=AgentAttachmentTestGate()
        let service=CreativeAgentService(library:f.library,projects:f.projects,publications:f.publications,directory:f.directory.appendingPathComponent("Agent"),beforeAttachment:{await gate.pause()})
        let args=arguments(project:project,path:file,key:"cancel-after-import")
        let pending=Task{try await service.invoke("import_asset",arguments:args)}
        await gate.waitUntilEntered();pending.cancel();await gate.release()
        do {_ = try await pending.value;XCTFail("Cancelled association must fail")}
        catch {
            guard case AgentServiceError.partialFailure(_,let receipt)=error else{return XCTFail("Expected recoverable partial result: \(error)")}
            XCTAssertEqual(try fields(receipt)["attached"],.bool(false));XCTAssertNotNil(try fields(receipt)["asset"])
        }
        let assets=try await f.library.listAssets(),unchanged=try await f.projects.load(id:project.id)
        XCTAssertEqual(assets.count,1);XCTAssertEqual(unchanged,project)
        do {_ = try await service.invoke("import_asset",arguments:args);XCTFail("Replay must return the same failure, not retry a write")}
        catch {guard case AgentServiceError.partialFailure=error else{return XCTFail("Expected stored partial receipt")}}
    }

    func testInvalidInputsUnknownFieldsSymlinksAndRoleMismatchNeverClaimAssociation()async throws {
        let f=try fixture(),project=try await create(f),file=try png(f),link=f.directory.appendingPathComponent("linked.png")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        for args in [arguments(project:project,path:link),.object(["path":.string("relative.png"),"project_id":.string(project.id),"expected_revision":.number(1)])] {
            do {_ = try await f.service.invoke("import_asset",arguments:args);XCTFail("Unsafe input must fail")}catch{}
        }
        do {_ = try await f.service.invoke("create_project",arguments:.object(["title":.string("不应创建"),"unknown":.bool(true)]));XCTFail("Unknown fields must fail")}catch{}
        do {_ = try await f.service.invoke("add_artifact",arguments:arguments(project:project,path:file,role:"video"));XCTFail("Do not accept image as video")}
        catch {guard case AgentServiceError.partialFailure(_,let receipt)=error else{return XCTFail("A complete imported image should be disclosed")};XCTAssertEqual(try fields(receipt)["attached"],.bool(false))}
        let unchanged=try await f.projects.load(id:project.id);XCTAssertEqual(unchanged,project)
        let drafts=try await f.publications.list();XCTAssertEqual(drafts.count,1)
    }

    func testToolSchemasMatchPublicEntryPointsAndCapabilityLimits()async throws {
        let f=try fixture(),tools=CreativeAgentService.tools()
        XCTAssertEqual(Set(tools.map(\.name)).count,14)
        for tool in tools {XCTAssertEqual(try fields(tool.inputSchema)["additionalProperties"],.bool(false))}
        let result=try await f.service.invoke("get_capabilities",arguments:.object([:]))
        XCTAssertEqual(try fields(result)["publishes_to_social_platforms"],.bool(false))
        XCTAssertEqual(try value("platforms",in:result,as:[String].self),["douyin","xiaohongshu","wechatChannels"])
    }

    func testUnknownDraftFieldsAndUnknownPatchAreNeverSilentlyDiscarded()async throws {
        let f=try fixture(),project=try await create(f),draft=try await f.publications.load(id:XCTUnwrap(project.publicationDraftID))
        let args:MediaJSON = .object(["draft_id":.string(draft.id),"expected_revision":.number(Double(draft.revision)),"patch":.object(["future_field":.string("不能丢弃")])])
        do {_ = try await f.service.invoke("update_draft",arguments:args);XCTFail("Unknown patch fields must fail")}catch{}
        let url=f.directory.appendingPathComponent("Publications/"+draft.id+".json")
        var object=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any])
        object["future_field"]=["keep":true]
        let bytes=try JSONSerialization.data(withJSONObject:object,options:.sortedKeys);try bytes.write(to:url)
        do {_ = try await f.publications.save(draft,expectedRevision:draft.revision);XCTFail("Unknown stored fields must not be overwritten")}
        catch {XCTAssertEqual(error as? PublicationError,.invalidDraft)}
        XCTAssertEqual(try Data(contentsOf:url),bytes)
    }

    func testSubtitleRejectsOtherFormatsAndMalformedSRTBeforeProjectMutation()async throws {
        let f=try fixture(),project=try await create(f)
        for (name,text) in [("字幕.vtt","WEBVTT\n\n00:00.000 --> 00:01.000\n文字"),("字幕.txt","普通文字"),("无效.srt","没有时间码")]{
            let file=f.directory.appendingPathComponent(name);try Data(text.utf8).write(to:file)
            do {_ = try await f.service.invoke("add_artifact",arguments:arguments(project:project,path:file,role:"subtitle"));XCTFail("Only valid SRT is accepted")}catch{}
        }
        let unchanged=try await f.projects.load(id:project.id);XCTAssertEqual(unchanged,project)
    }
}

private actor AgentAttachmentTestGate {
    private var entered=false
    private var waiters:[CheckedContinuation<Void,Never>]=[]
    private var continuation:CheckedContinuation<Void,Never>?
    func pause()async {
        entered=true;waiters.forEach{$0.resume()};waiters=[]
        await withCheckedContinuation{continuation=$0}
    }
    func waitUntilEntered()async {
        if entered{return};await withCheckedContinuation{waiters.append($0)}
    }
    func release(){continuation?.resume();continuation=nil}
}
