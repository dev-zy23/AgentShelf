import AVFoundation
import CoreVideo
import Foundation
import XCTest
@testable import AgentShelfMedia

final class AgentVideoProjectTests:XCTestCase {
    private struct Fixture {
        let directory:URL
        let library:MediaLibrary
        let projects:CreativeProjectStore
        let publications:PublicationStore
        let service:CreativeAgentService
    }
    private func fixture()throws->Fixture {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-AgentVideo-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        addTeardownBlock{try? FileManager.default.removeItem(at:directory)}
        let library=MediaLibrary(directory:directory.appendingPathComponent("Library"),cacheDirectory:directory.appendingPathComponent("Cache"))
        let projects=CreativeProjectStore(directory:directory.appendingPathComponent("Projects"))
        let publications=PublicationStore(directory:directory.appendingPathComponent("Drafts"))
        let service=CreativeAgentService(library:library,projects:projects,publications:publications,directory:directory.appendingPathComponent("Agent"))
        return Fixture(directory:directory,library:library,projects:projects,publications:publications,service:service)
    }
    private func object(_ value:MediaJSON)throws->[String:MediaJSON] {
        guard case .object(let fields)=value else{throw MediaError.disk};return fields
    }
    private func decoded<T:Decodable>(_ key:String,_ result:MediaJSON,_ type:T.Type)throws->T {
        try XCTUnwrap(object(result)[key]).decode(type)
    }
    private func movie(_ f:Fixture,name:String="video",color:UInt8=40)async throws->URL {
        let url=f.directory.appendingPathComponent(name+".mov")
        let writer=try AVAssetWriter(outputURL:url,fileType:.mov)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:64,AVVideoHeightKey:48])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:64,kCVPixelBufferHeightKey as String:48])
        writer.add(input);guard writer.startWriting() else{throw MediaError.disk};writer.startSession(atSourceTime:.zero)
        for index in 0..<4 {
            let deadline=Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData,Date()<deadline{try await Task.sleep(for:.milliseconds(2))}
            guard input.isReadyForMoreMediaData else{throw MediaError.disk}
            var buffer:CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault,64,48,kCVPixelFormatType_32BGRA,nil,&buffer)==kCVReturnSuccess,let buffer else{throw MediaError.disk}
            CVPixelBufferLockBaseAddress(buffer,[])
            let base=try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to:UInt8.self)
            for y in 0..<48 {for x in 0..<64 {
                let offset=y*CVPixelBufferGetBytesPerRow(buffer)+x*4
                base[offset]=color;base[offset+1]=80;base[offset+2]=180;base[offset+3]=255
            }}
            CVPixelBufferUnlockBaseAddress(buffer,[])
            guard adaptor.append(buffer,withPresentationTime:CMTime(value:Int64(index),timescale:10)) else{throw MediaError.disk}
        }
        input.markAsFinished();await writer.finishWriting()
        guard writer.status == .completed else{throw MediaError.disk};return url
    }
    private func audio(_ f:Fixture)throws->URL {
        let file=f.directory.appendingPathComponent("audio.wav"),samples=800
        var data=Data("RIFF".utf8)
        func u32(_ value:UInt32){var v=value.littleEndian;withUnsafeBytes(of:&v){data.append(contentsOf:$0)}}
        func u16(_ value:UInt16){var v=value.littleEndian;withUnsafeBytes(of:&v){data.append(contentsOf:$0)}}
        u32(UInt32(36+samples*2));data.append(Data("WAVEfmt ".utf8));u32(16);u16(1);u16(1)
        u32(8000);u32(16000);u16(2);u16(16);data.append(Data("data".utf8));u32(UInt32(samples*2))
        data.append(Data(repeating:0,count:samples*2));try data.write(to:file);return file
    }
    private func importArguments(_ root:CreativeProject,_ file:URL,key:String?=nil)->MediaJSON {
        var values:[String:MediaJSON]=["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"path":.string(file.path)]
        if let key{values["idempotency_key"] = .string(key)};return .object(values)
    }
    private func attachArguments(_ root:CreativeProject,_ video:MediaProject,key:String?=nil)->MediaJSON {
        var values:[String:MediaJSON]=["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"video_project_id":.string(video.id),"video_revision":.number(Double(video.revision))]
        if let key{values["idempotency_key"] = .string(key)};return .object(values)
    }
    private func gated(_ f:Fixture,_ gate:AgentVideoAttachmentGate)->CreativeAgentService {
        CreativeAgentService(library:f.library,projects:f.projects,publications:f.publications,directory:f.directory.appendingPathComponent("Agent"),beforeAttachment:{await gate.pause()})
    }
    private func waitForEntry(_ gate:AgentVideoAttachmentGate)async throws {
        for _ in 0..<500 {
            if await gate.hasEntered{return};try await Task.sleep(for:.milliseconds(10))
        }
        XCTFail("Attachment boundary was not reached");throw MediaError.disk
    }

    func testFirstVideoImportCreatesReadyDefaultTimelineAndReplayDoesNotDuplicateIt()async throws {
        let f=try fixture(),root=try await f.projects.create(title:"首段导入"),file=try await movie(f)
        let original=try Data(contentsOf:file),args=importArguments(root,file,key:"first-video")
        let result=try await f.service.invoke("import_asset",arguments:args)
        let saved=try decoded("project",result,CreativeProject.self),video=try decoded("video_project",result,MediaProject.self)
        let recipe=try video.decodeRecipe(VideoRecipe.self)
        XCTAssertEqual(saved.revision,root.revision+1);XCTAssertEqual(saved.videoProjectID,video.id)
        XCTAssertEqual(recipe.clips.map(\.assetID),saved.assetIDs)
        XCTAssertEqual(recipe.width,1080);XCTAssertEqual(recipe.height,1920);XCTAssertEqual(recipe.frameRate,30)
        XCTAssertEqual(try object(result)["video_project_created"],.bool(true))
        XCTAssertEqual(try Data(contentsOf:file),original)
        let replay=try await f.service.invoke("import_asset",arguments:args);XCTAssertEqual(replay,result)
        let again=try await f.service.invoke("import_asset",arguments:importArguments(saved,file))
        XCTAssertEqual(try decoded("video_project",again,MediaProject.self),video)
        XCTAssertEqual(try object(again)["video_project_created"],.bool(false))
        let children=try await f.library.listProjects(kind:.video);XCTAssertEqual(children.count,1)
        let inspected=try await f.service.invoke("get_project",arguments:.object(["project_id":.string(root.id)]))
        XCTAssertEqual(try decoded("video_project",inspected,MediaProject.self),video)
    }

    func testImportNewVideoPreservesEveryExistingCutAndDoesNotAppendIt()async throws {
        let f=try fixture(),root=try await f.projects.create(title:"保留剪辑")
        let first=try await movie(f,name:"first",color:20),second=try await movie(f,name:"second",color:210)
        let imported=try await f.service.invoke("import_asset",arguments:importArguments(root,first))
        let current=try decoded("project",imported,CreativeProject.self)
        var video=try decoded("video_project",imported,MediaProject.self),recipe=try video.decodeRecipe(VideoRecipe.self)
        recipe.clips[0].trimStart=0.05;recipe.clips[0].trimEnd=0.25;recipe.clips[0].speed=1.25
        recipe.width=720;recipe.height=1280;recipe.frameRate=24;recipe.duckMusic=false
        recipe.texts=[VideoTextOverlay(text:"保留字幕",start:0,end:0.1)]
        try video.setRecipe(recipe);let edited=try await f.library.saveProject(video,expectedRevision:video.revision)
        let result=try await f.service.invoke("import_asset",arguments:importArguments(current,second))
        let saved=try decoded("project",result,CreativeProject.self)
        XCTAssertEqual(saved.assetIDs.count,2);XCTAssertEqual(saved.videoProjectID,edited.id)
        XCTAssertEqual(try decoded("video_project",result,MediaProject.self),edited)
        let untouched=try await f.library.project(id:edited.id);XCTAssertEqual(untouched,edited)
        XCTAssertEqual(try untouched.decodeRecipe(VideoRecipe.self),recipe)
    }

    func testEnsureRepairsHistoricalMaterialOnlyProjectInSourceOrderAndExistingLinkIsNoOp()async throws {
        let f=try fixture(),first=try await f.library.importAsset(from:movie(f,name:"one",color:10)),second=try await f.library.importAsset(from:movie(f,name:"two",color:200))
        let sound=try await f.library.importAsset(from:audio(f))
        let root=try await f.projects.create(title:"历史导入",assetIDs:[second.id,sound.id,first.id])
        let empty=try await f.service.invoke("get_project",arguments:.object(["project_id":.string(root.id)]))
        XCTAssertEqual(try object(empty)["video_project"],.null)
        let args:MediaJSON = .object(["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"title":.string("独立标题"),"idempotency_key":.string("repair")])
        let result=try await f.service.invoke("create_video_project",arguments:args)
        let saved=try decoded("project",result,CreativeProject.self),video=try decoded("video_project",result,MediaProject.self)
        XCTAssertEqual(video.title,"独立标题");XCTAssertEqual(try video.decodeRecipe(VideoRecipe.self).clips.map(\.assetID),[second.id,first.id])
        XCTAssertEqual(saved.assetIDs,root.assetIDs);XCTAssertEqual(try object(result)["created"],.bool(true))
        let replay=try await f.service.invoke("create_video_project",arguments:args);XCTAssertEqual(replay,result)
        let noOp=try await f.service.ensureVideoProject(projectID:saved.id,expectedRevision:saved.revision,title:"不得改已有标题")
        XCTAssertEqual(try decoded("project",noOp,CreativeProject.self),saved)
        XCTAssertEqual(try decoded("video_project",noOp,MediaProject.self),video)
        XCTAssertEqual(try object(noOp)["created"],.bool(false))
    }

    func testEnsureRejectsEmptyAudioOnlyAndStaleRootWithoutCreatingTimeline()async throws {
        let f=try fixture(),empty=try await f.projects.create(title:"空项目")
        let sound=try await f.library.importAsset(from:audio(f)),audioOnly=try await f.projects.create(title:"只有声音",assetIDs:[sound.id])
        for root in [empty,audioOnly] {
            do {_ = try await f.service.ensureVideoProject(projectID:root.id,expectedRevision:root.revision);XCTFail("No video source exists")}
            catch {XCTAssertTrue(error is AgentServiceError)}
            let unchanged=try await f.projects.load(id:root.id);XCTAssertEqual(unchanged,root)
        }
        do {_ = try await f.service.ensureVideoProject(projectID:empty.id,expectedRevision:empty.revision+1);XCTFail("Stale root must fail")}
        catch {XCTAssertEqual(error as? MediaError,.conflict)}
        let children=try await f.library.listProjects(kind:.video);XCTAssertTrue(children.isEmpty)
    }

    func testAttachExistingAgentVideoAndRepeatSameIDWithoutRevisionBump()async throws {
        let f=try fixture(),asset=try await f.library.importAsset(from:movie(f))
        let root=try await f.projects.create(title:"已有独立视频",assetIDs:[asset.id])
        var recipe=VideoRecipe(clips:[VideoClip(assetID:asset.id,trimEnd:asset.duration)])
        recipe.texts=[VideoTextOverlay(text:"Agent 已有配方",start:0,end:0.1)]
        let video=try await f.library.createProject(title:"独立剪辑",kind:.video,assetIDs:recipe.assetIDs,recipe:recipe)
        let args=attachArguments(root,video,key:"attach-existing")
        let result=try await f.service.invoke("attach_video_project",arguments:args)
        let saved=try decoded("project",result,CreativeProject.self)
        XCTAssertEqual(saved.videoProjectID,video.id);XCTAssertEqual(saved.revision,root.revision+1)
        XCTAssertEqual(try decoded("video_project",result,MediaProject.self),video);XCTAssertEqual(try object(result)["created"],.bool(false))
        let replay=try await f.service.invoke("attach_video_project",arguments:args);XCTAssertEqual(replay,result)
        let noOp=try await f.service.invoke("attach_video_project",arguments:attachArguments(saved,video))
        XCTAssertEqual(try decoded("project",noOp,CreativeProject.self),saved)
        let children=try await f.library.listProjects(kind:.video);XCTAssertEqual(children,[video])
    }

    func testAttachRejectsWrongKindForeignSourceAndWrongVideoRevision()async throws {
        let f=try fixture(),first=try await f.library.importAsset(from:movie(f,name:"inside",color:10)),outside=try await f.library.importAsset(from:movie(f,name:"outside",color:220))
        let root=try await f.projects.create(title:"关联校验",assetIDs:[first.id])
        let image=try await f.library.createProject(title:"错误类型",kind:.image,assetIDs:[first.id],recipe:ImageRecipe())
        let foreign=try await f.library.createProject(title:"包外原件",kind:.video,assetIDs:[outside.id],recipe:VideoRecipe(clips:[VideoClip(assetID:outside.id)]))
        let valid=try await f.library.createProject(title:"准确修订",kind:.video,assetIDs:[first.id],recipe:VideoRecipe(clips:[VideoClip(assetID:first.id)]))
        for target in [image,foreign] {
            do {_ = try await f.service.invoke("attach_video_project",arguments:attachArguments(root,target));XCTFail("Unsafe link must fail")}
            catch {XCTAssertTrue(error is AgentServiceError)}
        }
        var fields=try object(attachArguments(root,valid));fields["video_revision"] = .number(Double(valid.revision+1))
        do {_ = try await f.service.invoke("attach_video_project",arguments:.object(fields));XCTFail("Video revision is mandatory CAS input")}
        catch {XCTAssertEqual(error as? MediaError,.conflict)}
        let unchanged=try await f.projects.load(id:root.id);XCTAssertEqual(unchanged,root)
    }

    func testAttachDoesNotReplaceDifferentLinkedTimelineOrMutateEitherRecipe()async throws {
        let f=try fixture(),asset=try await f.library.importAsset(from:movie(f))
        var root=try await f.projects.create(title:"保护已有剪辑",assetIDs:[asset.id])
        let first=try await f.library.createProject(title:"原剪辑",kind:.video,assetIDs:[asset.id],recipe:VideoRecipe(clips:[VideoClip(assetID:asset.id,trimStart:0.05,trimEnd:0.2)]))
        let second=try await f.library.createProject(title:"外部独立剪辑",kind:.video,assetIDs:[asset.id],recipe:VideoRecipe(clips:[VideoClip(assetID:asset.id)]))
        root.videoProjectID=first.id;root=try await f.projects.save(root,expectedRevision:root.revision)
        do {_ = try await f.service.invoke("attach_video_project",arguments:attachArguments(root,second));XCTFail("Different existing link must be preserved")}
        catch {XCTAssertTrue(error.localizedDescription.contains("不会替换"))}
        let unchanged=try await f.projects.load(id:root.id),kept=try await f.library.project(id:first.id),spare=try await f.library.project(id:second.id)
        XCTAssertEqual(unchanged,root);XCTAssertEqual(kept,first);XCTAssertEqual(spare,second)
    }

    func testAttachAndGetRejectUnknownRecipeFieldsMismatchedAssetListsAndOutOfRangeTrim()async throws {
        let f=try fixture(),video=try await f.library.importAsset(from:movie(f)),sound=try await f.library.importAsset(from:audio(f))
        var root=try await f.projects.create(title:"完整配方校验",assetIDs:[video.id,sound.id])
        let recipe=VideoRecipe(clips:[VideoClip(assetID:video.id)])
        var unknown=try object(MediaJSON(recipe));unknown["future_field"] = .bool(true)
        let extra=try await f.library.createProject(title:"未知字段",kind:.video,assetIDs:[video.id],recipe:MediaJSON.object(unknown))
        let inconsistent=try await f.library.createProject(title:"引用不一致",kind:.video,assetIDs:[video.id,sound.id],recipe:recipe)
        let wrongClip=try await f.library.createProject(title:"声音当画面",kind:.video,assetIDs:[sound.id],recipe:VideoRecipe(clips:[VideoClip(assetID:sound.id)]))
        let outsideTime=try await f.library.createProject(title:"超出时长",kind:.video,assetIDs:[video.id],recipe:VideoRecipe(clips:[VideoClip(assetID:video.id,trimEnd:100)]))
        for doc in [extra,inconsistent,wrongClip,outsideTime] {
            do {_ = try await f.service.invoke("attach_video_project",arguments:attachArguments(root,doc));XCTFail("Malformed recipes must not be linked")}
            catch {XCTAssertTrue(error is AgentServiceError)}
        }
        root.videoProjectID=extra.id;root=try await f.projects.save(root,expectedRevision:root.revision)
        do {_ = try await f.service.invoke("get_project",arguments:.object(["project_id":.string(root.id)]));XCTFail("Do not expose an unchecked recipe as ready")}
        catch {XCTAssertTrue(error is AgentServiceError)}
    }

    func testVideoImportCASConflictReturnsBothRegisteredObjectsAndKeepsManualRoot()async throws {
        let f=try fixture(),root=try await f.projects.create(title:"CAS 基准"),file=try await movie(f),gate=AgentVideoAttachmentGate()
        let service=gated(f,gate),args=importArguments(root,file,key:"video-cas-conflict")
        let pending=Task{try await service.invoke("import_asset",arguments:args)}
        try await waitForEntry(gate)
        var manual=root;manual.title="较新的手工修改";let saved=try await f.projects.save(manual,expectedRevision:root.revision)
        await gate.release()
        do {_ = try await pending.value;XCTFail("Stale root association must fail")}
        catch {
            guard case AgentServiceError.partialFailure(_,let receipt)=error else{return XCTFail("Expected partial result: \(error)")}
            XCTAssertEqual(try object(receipt)["attached"],.bool(false))
            XCTAssertNotNil(try object(receipt)["asset"]);XCTAssertNotNil(try object(receipt)["video_project"])
        }
        let current=try await f.projects.load(id:root.id);XCTAssertEqual(current,saved);XCTAssertNil(current.videoProjectID)
        let assets=try await f.library.listAssets(),docs=try await f.library.listProjects(kind:.video)
        XCTAssertEqual(assets.count,1);XCTAssertEqual(docs.count,1)
    }

    func testEnsureCancellationAfterDocumentCreationReturnsPartialAndKeepsOriginalRoot()async throws {
        let f=try fixture(),asset=try await f.library.importAsset(from:movie(f)),root=try await f.projects.create(title:"可取消初建",assetIDs:[asset.id]),gate=AgentVideoAttachmentGate()
        let service=gated(f,gate)
        let pending=Task{try await service.ensureVideoProject(projectID:root.id,expectedRevision:root.revision)}
        try await waitForEntry(gate);pending.cancel();await gate.release()
        do {_ = try await pending.value;XCTFail("Cancelled root write must not report success")}
        catch {
            guard case AgentServiceError.partialFailure(_,let receipt)=error else{return XCTFail("Expected retained video receipt")}
            XCTAssertEqual(try object(receipt)["attached"],.bool(false));XCTAssertEqual(try object(receipt)["created"],.bool(true))
            XCTAssertEqual(try decoded("project",receipt,CreativeProject.self),root)
            XCTAssertNotNil(try object(receipt)["video_project"])
        }
        let unchanged=try await f.projects.load(id:root.id);XCTAssertEqual(unchanged,root)
        let docs=try await f.library.listProjects(kind:.video);XCTAssertEqual(docs.count,1)
    }

    func testAttachRechecksTargetRevisionAfterAwaitingAttachmentBoundary()async throws {
        let f=try fixture(),asset=try await f.library.importAsset(from:movie(f)),root=try await f.projects.create(title:"目标修订竞态",assetIDs:[asset.id]),gate=AgentVideoAttachmentGate()
        let video=try await f.library.createProject(title:"初始目标",kind:.video,assetIDs:[asset.id],recipe:VideoRecipe(clips:[VideoClip(assetID:asset.id)]))
        let service=gated(f,gate)
        let pending=Task{try await service.invoke("attach_video_project",arguments:attachArguments(root,video))}
        try await waitForEntry(gate)
        var edited=video;edited.title="较新的目标配方";let saved=try await f.library.saveProject(edited,expectedRevision:video.revision)
        await gate.release()
        do {_ = try await pending.value;XCTFail("A changed target revision must not be silently attached")}
        catch {guard case AgentServiceError.partialFailure=error else{return XCTFail("Expected existing target receipt")}}
        let unchanged=try await f.projects.load(id:root.id),latest=try await f.library.project(id:video.id)
        XCTAssertEqual(unchanged,root);XCTAssertEqual(latest,saved)
    }
}

private actor AgentVideoAttachmentGate {
    private(set) var hasEntered=false
    private var released=false
    private var continuation:CheckedContinuation<Void,Never>?
    func pause()async {
        hasEntered=true
        if released{return}
        await withCheckedContinuation{continuation=$0}
    }
    func release(){released=true;continuation?.resume();continuation=nil}
}
