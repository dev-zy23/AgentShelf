import AVFoundation
import CoreGraphics
import ImageIO
import Foundation
import XCTest
@testable import AgentShelfMedia

final class MediaEditingAgentServiceTests:XCTestCase {
    private struct Fixture {
        let directory:URL
        let library:MediaLibrary
        let projects:CreativeProjectStore
        let publications:PublicationStore
        let service:MediaEditingAgentService
    }
    private func fixture()throws->Fixture {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-MediaEditing-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        addTeardownBlock{try? FileManager.default.removeItem(at:dir)}
        let library=MediaLibrary(directory:dir.appendingPathComponent("Library"),cacheDirectory:dir.appendingPathComponent("Cache"))
        let projects=CreativeProjectStore(directory:dir.appendingPathComponent("Creative")),publications=PublicationStore(directory:dir.appendingPathComponent("Publications"))
        return Fixture(directory:dir,library:library,projects:projects,publications:publications,
            service:MediaEditingAgentService(library:library,projects:projects,publications:publications,directory:dir.appendingPathComponent("Agent")))
    }
    private func fields(_ value:MediaJSON)throws->[String:MediaJSON] {guard case .object(let values)=value else{throw MediaError.disk};return values}
    private func decode<T:Decodable>(_ name:String,_ value:MediaJSON,_ type:T.Type)throws->T {try XCTUnwrap(fields(value)[name]).decode(type)}
    private func image(_ f:Fixture,name:String="原图",red:CGFloat=0.3)throws->URL {
        let url=f.directory.appendingPathComponent(name+".png")
        let c=try XCTUnwrap(CGContext(data:nil,width:16,height:12,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        c.setFillColor(CGColor(red:red,green:0.4,blue:0.7,alpha:1));c.fill(CGRect(x:0,y:0,width:16,height:12))
        let d=try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil));CGImageDestinationAddImage(d,try XCTUnwrap(c.makeImage()),nil)
        guard CGImageDestinationFinalize(d) else{throw MediaError.disk};return url
    }
    private func movie(_ f:Fixture,name:String="原视频",blue:UInt8=40)async throws->URL {
        let url=f.directory.appendingPathComponent(name+".mov"),writer=try AVAssetWriter(outputURL:url,fileType:.mov)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:64,AVVideoHeightKey:48])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:64,kCVPixelBufferHeightKey as String:48])
        writer.add(input);guard writer.startWriting() else{throw MediaError.disk};writer.startSession(atSourceTime:.zero)
        for index in 0..<4 {
            let deadline=Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData,Date()<deadline{try await Task.sleep(for:.milliseconds(2))}
            guard input.isReadyForMoreMediaData else{throw MediaError.disk}
            var pixel:CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault,64,48,kCVPixelFormatType_32BGRA,nil,&pixel)==kCVReturnSuccess,let pixel else{throw MediaError.disk}
            CVPixelBufferLockBaseAddress(pixel,[])
            let base=try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to:UInt8.self)
            for y in 0..<48 {for x in 0..<64 {let o=y*CVPixelBufferGetBytesPerRow(pixel)+x*4;base[o]=blue;base[o+1]=90;base[o+2]=180;base[o+3]=255}}
            CVPixelBufferUnlockBaseAddress(pixel,[])
            guard adaptor.append(pixel,withPresentationTime:CMTime(value:Int64(index),timescale:10)) else{throw MediaError.disk}
        }
        input.markAsFinished();await writer.finishWriting();guard writer.status == .completed else{throw MediaError.disk};return url
    }
    private func imageGraph(_ f:Fixture,recipe:ImageRecipe=ImageRecipe())async throws->(CreativeProject,MediaProject,MediaAsset,URL) {
        let file=try image(f),asset=try await f.library.importAsset(from:file)
        let image=try await f.library.createProject(title:"图片精修",kind:.image,assetIDs:[asset.id],recipe:recipe)
        let root=try await f.projects.createPrepared(CreativeProject(title:"图片创作",assetIDs:[asset.id],imageProjectIDs:[asset.id:image.id]))
        return(root,image,asset,file)
    }
    private func videoGraph(_ f:Fixture,withTitle:Bool=false)async throws->(CreativeProject,MediaProject,MediaAsset,URL) {
        let file=try await movie(f),asset=try await f.library.importAsset(from:file)
        var recipe=VideoRecipe(clips:[VideoClip(assetID:asset.id,trimEnd:asset.duration)])
        if withTitle {recipe.texts=[VideoTextOverlay(text:"手工标题\n保持原样",start:0,end:0.2,x:0.12,y:0.1,width:0.7,fontSize:56,colorHex:"#112233",backgroundHex:"#FFFFFF88",alignment:.left)]}
        let video=try await f.library.createProject(title:"视频精修",kind:.video,assetIDs:recipe.assetIDs,recipe:recipe)
        let root=try await f.projects.createPrepared(CreativeProject(title:"视频创作",assetIDs:[asset.id],videoProjectID:video.id))
        return(root,video,asset,file)
    }
    private func imageUpdate(_ root:CreativeProject,_ image:MediaProject,_ asset:MediaAsset,_ recipe:ImageRecipe,key:String?=nil)throws->MediaJSON {
        var v:[String:MediaJSON]=["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"asset_id":.string(asset.id),"image_revision":.number(Double(image.revision)),"recipe":try MediaJSON(recipe)]
        if let key{v["idempotency_key"] = .string(key)};return .object(v)
    }
    private func videoUpdate(_ root:CreativeProject,_ video:MediaProject,_ recipe:VideoRecipe,key:String?=nil)throws->MediaJSON {
        var v:[String:MediaJSON]=["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"video_revision":.number(Double(video.revision)),"recipe":try MediaJSON(recipe)]
        if let key{v["idempotency_key"] = .string(key)};return .object(v)
    }
    private func wait(_ gate:MediaEditingTestGate)async throws {
        for _ in 0..<500 {if await gate.entered{return};try await Task.sleep(for:.milliseconds(10))}
        XCTFail("Write boundary not reached");throw MediaError.disk
    }

    func testGetToolsAreReadOnlyAndMissingLinksGiveActionableNotReady()async throws {
        let f=try fixture(),asset=try await f.library.importAsset(from:image(f)),root=try await f.projects.create(title:"未建配方",assetIDs:[asset.id])
        for (name,args) in [("get_image_project",MediaJSON.object(["project_id":.string(root.id),"asset_id":.string(asset.id)])),("get_video_project",.object(["project_id":.string(root.id)]))] {
            do {_ = try await f.service.invoke(name,arguments:args);XCTFail("Read must not create a document")}
            catch {let error=try XCTUnwrap(error as? MediaEditingAgentError);XCTAssertEqual(error.code,"not_ready");XCTAssertTrue(error.localizedDescription.contains("create_"))}
        }
        let children=try await f.library.listProjects(),unchanged=try await f.projects.load(id:root.id)
        XCTAssertTrue(children.isEmpty);XCTAssertEqual(unchanged,root)
    }

    func testCreateImageLinksExactOriginalOnceAndPreservesExistingRecipe()async throws {
        let f=try fixture(),asset=try await f.library.importAsset(from:image(f)),root=try await f.projects.create(title:"图片入口",assetIDs:[asset.id])
        let args:MediaJSON = .object(["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"asset_id":.string(asset.id),"title":.string("明确精修"),"idempotency_key":.string("create-image")])
        let result=try await f.service.invoke("create_image_project",arguments:args)
        let saved=try decode("project",result,CreativeProject.self),image=try decode("image_project",result,MediaProject.self)
        XCTAssertEqual(saved.imageProjectIDs[asset.id],image.id);XCTAssertEqual(image.assetIDs,[asset.id]);XCTAssertEqual(image.title,"明确精修")
        let replay=try await f.service.invoke("create_image_project",arguments:args);XCTAssertEqual(replay,result)
        let again=try await f.service.invoke("create_image_project",arguments:.object(["project_id":.string(root.id),"expected_revision":.number(Double(saved.revision)),"asset_id":.string(asset.id),"title":.string("不覆盖")]))
        XCTAssertEqual(try decode("project",again,CreativeProject.self),saved);XCTAssertEqual(try decode("image_project",again,MediaProject.self),image)
        XCTAssertEqual(try fields(again)["created"],.bool(false))
        let children=try await f.library.listProjects(kind:.image);XCTAssertEqual(children.count,1)
    }

    func testImageFullRecipeRoundTripKeepsLayersLocalEditsAndOriginalBytes()async throws {
        let f=try fixture()
        var original=ImageRecipe();original.autoEnhance=true;original.quarterTurns=1;original.flipHorizontal=true
        original.crop=MediaRect(x:0.05,y:0.05,width:0.9,height:0.9)
        original.localEdits=[ImageLocalEdit(kind:.blur,mask:ImageMask(),blurRadius:0.01)]
        original.textLayers=[ImageTextLayer(text:"中文文字\n第二行",color:"#123456",alignment:.center)]
        let(root,image,asset,file)=try await imageGraph(f,recipe:original),bytes=try Data(contentsOf:file)
        var recipe=original;recipe.adjustments.exposure=0.25
        let args=try imageUpdate(root,image,asset,recipe,key:"image-full")
        let result=try await f.service.invoke("update_image_project",arguments:args),saved=try decode("image_project",result,MediaProject.self)
        XCTAssertEqual(try saved.decodeRecipe(ImageRecipe.self),recipe);XCTAssertEqual(saved.revision,image.revision+1)
        XCTAssertEqual(try fields(result)["applied"],.bool(true));XCTAssertEqual(try fields(result)["attached"],.bool(true))
        XCTAssertEqual(try Data(contentsOf:file),bytes)
        let privateOriginal=try await f.library.assetURL(id:asset.id);XCTAssertEqual(try Data(contentsOf:privateOriginal),bytes)
        let replay=try await f.service.invoke("update_image_project",arguments:args);XCTAssertEqual(replay,result)
        do {_ = try await f.service.invoke("update_image_project",arguments:imageUpdate(root,image,asset,original));XCTFail("Stale child must not erase an Agent update")}
        catch {XCTAssertEqual(error as? MediaError,.conflict)}
    }

    func testFullRecipeNoOpDoesNotAdvanceChildOrRootRevisions()async throws {
        let f=try fixture(),(root,image,asset,_)=try await imageGraph(f)
        let result=try await f.service.invoke("update_image_project",arguments:imageUpdate(root,image,asset,ImageRecipe()))
        XCTAssertEqual(try decode("image_project",result,MediaProject.self),image);XCTAssertEqual(try decode("project",result,CreativeProject.self),root)
        XCTAssertEqual(try fields(result)["changed"],.bool(false))
    }

    func testUnknownIncompleteRecipesAndWrongImageSourceAreRejectedWithoutWrites()async throws {
        let f=try fixture(),(root,image,asset,_)=try await imageGraph(f)
        var unknown=try fields(MediaJSON(ImageRecipe()));unknown["future_field"] = .bool(true)
        var incomplete=try fields(MediaJSON(ImageRecipe()));incomplete.removeValue(forKey:"localEdits")
        for raw in [MediaJSON.object(unknown),.object(incomplete)] {
            var args=try fields(imageUpdate(root,image,asset,ImageRecipe()));args["recipe"]=raw
            do {_ = try await f.service.invoke("update_image_project",arguments:.object(args));XCTFail("Whole recipes must reject unknown or missing fields")}catch{}
        }
        let foreign=try await f.library.importAsset(from:self.image(f,name:"外部图片",red:0.9))
        do {_ = try await f.service.invoke("create_image_project",arguments:.object(["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"asset_id":.string(foreign.id)]));XCTFail("Outside original must not be attached implicitly")}catch{}
        let stored=try await f.library.project(id:image.id),unchanged=try await f.projects.load(id:root.id)
        XCTAssertEqual(stored,image);XCTAssertEqual(unchanged,root)
    }

    func testVideoUpdateKeepsAllUnchangedFieldsAndRejectsScopeAndDuration()async throws {
        let f=try fixture(),(root,video,asset,file)=try await videoGraph(f,withTitle:true),bytes=try Data(contentsOf:file)
        var recipe=try video.decodeRecipe(VideoRecipe.self);recipe.width=720;recipe.height=1280;recipe.frameRate=24
        recipe.clips[0].speed=1.25;recipe.duckMusic=false
        let result=try await f.service.invoke("update_video_project",arguments:videoUpdate(root,video,recipe)),saved=try decode("video_project",result,MediaProject.self)
        XCTAssertEqual(try saved.decodeRecipe(VideoRecipe.self),recipe);XCTAssertEqual(try Data(contentsOf:file),bytes)
        let foreign=try await f.library.importAsset(from:movie(f,name:"外部视频",blue:210))
        for bad in [VideoRecipe(clips:[VideoClip(assetID:foreign.id)]),VideoRecipe(clips:[VideoClip(assetID:asset.id,trimEnd:100)])] {
            do {_ = try await f.service.invoke("update_video_project",arguments:videoUpdate(root,saved,bad));XCTFail("Invalid references and trims must fail")}
            catch {XCTAssertTrue(error is AgentServiceError)}
        }
        let stored=try await f.library.project(id:video.id);XCTAssertEqual(stored,saved)
    }

    func testSubtitleImportOnlyAppendsAndExportIncludesManualTitlesWithoutTimelineMutation()async throws {
        let f=try fixture(),(root,video,_,_)=try await videoGraph(f,withTitle:true),before=try video.decodeRecipe(VideoRecipe.self)
        let file=f.directory.appendingPathComponent("中文字幕.srt"),original=Data("1\r\n00:00:00,050 --> 00:00:00,250\r\n新增中文\r\n保留换行\r\n".utf8)
        try original.write(to:file)
        let args:MediaJSON = .object(["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"video_revision":.number(Double(video.revision)),"path":.string(file.path),"idempotency_key":.string("subtitle-import")])
        let result=try await f.service.invoke("import_video_subtitles",arguments:args),saved=try decode("video_project",result,MediaProject.self),recipe=try saved.decodeRecipe(VideoRecipe.self)
        XCTAssertEqual(recipe.texts.count,2);XCTAssertEqual(recipe.texts[0],before.texts[0]);XCTAssertEqual(recipe.texts[1].text,"新增中文\n保留换行")
        var compare=recipe;compare.texts=before.texts;XCTAssertEqual(compare,before)
        let replay=try await f.service.invoke("import_video_subtitles",arguments:args);XCTAssertEqual(replay,result)
        let exported=try await f.service.invoke("export_video_subtitles",arguments:.object(["project_id":.string(root.id),"video_revision":.number(Double(saved.revision))]))
        let srt=try decode("srt",exported,String.self),path=try decode("path",exported,String.self)
        let cues=try SubtitleSRT.parse(srt);XCTAssertEqual(cues.map(\.text),recipe.texts.map(\.text))
        XCTAssertEqual(try String(contentsOfFile:path,encoding:.utf8),srt)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:path)[.posixPermissions] as? NSNumber)?.intValue,0o600)
        XCTAssertEqual(try Data(contentsOf:file),original)
        let latest=try await f.library.project(id:video.id),current=try await f.projects.load(id:root.id)
        XCTAssertEqual(latest,saved);XCTAssertEqual(current,root)
        try Data("1\n00:00:00,000 --> 00:00:00,100\n改了原路径内容\n".utf8).write(to:file)
        do {_ = try await f.service.invoke("import_video_subtitles",arguments:args);XCTFail("Same key must bind actual SRT bytes")}
        catch {XCTAssertEqual(error as? AgentServiceError,.idempotencyConflict)}
    }

    func testSubtitleImportRejectsSymlinksAndInvalidSRTWithoutChangingRecipe()async throws {
        let f=try fixture(),(root,video,_,_)=try await videoGraph(f)
        let bad=f.directory.appendingPathComponent("无效.srt"),link=f.directory.appendingPathComponent("链接.srt")
        try Data("没有时间码".utf8).write(to:bad);try FileManager.default.createSymbolicLink(at:link,withDestinationURL:bad)
        for file in [bad,link] {
            do {_ = try await f.service.invoke("import_video_subtitles",arguments:.object(["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"video_revision":.number(Double(video.revision)),"path":.string(file.path)]));XCTFail("Invalid or linked SRT must fail")}catch{}
        }
        let unchanged=try await f.library.project(id:video.id);XCTAssertEqual(unchanged,video)
    }

    func testRootRelationChangesBeforeChildCASPreventAnyRecipeWrite()async throws {
        let f=try fixture(),(root,image,asset,_)=try await imageGraph(f),gate=MediaEditingTestGate()
        let service=MediaEditingAgentService(library:f.library,projects:f.projects,publications:f.publications,directory:f.directory.appendingPathComponent("Agent"),beforeWrite:{await gate.pause()})
        var recipe=ImageRecipe();recipe.adjustments.exposure=0.4
        let args=try imageUpdate(root,image,asset,recipe),pending=Task{try await service.invoke("update_image_project",arguments:args)}
        try await wait(gate)
        let fork=try await f.library.createProject(title:"新的手工配方",kind:.image,assetIDs:[asset.id],recipe:ImageRecipe())
        var changed=root;changed.imageProjectIDs[asset.id]=fork.id;let saved=try await f.projects.save(changed,expectedRevision:root.revision)
        await gate.release()
        do {_ = try await pending.value;XCTFail("Do not write through a stale root mapping")}
        catch {XCTAssertEqual(error as? MediaError,.conflict)}
        let original=try await f.library.project(id:image.id),latest=try await f.projects.load(id:root.id)
        XCTAssertEqual(original,image);XCTAssertEqual(latest,saved)
    }

    func testRootRelationChangesAfterChildCASReturnAppliedPartialWithoutRollback()async throws {
        let f=try fixture(),(root,video,asset,_)=try await videoGraph(f),gate=MediaEditingTestGate()
        let service=MediaEditingAgentService(library:f.library,projects:f.projects,publications:f.publications,directory:f.directory.appendingPathComponent("Agent"),afterWrite:{await gate.pause()})
        var recipe=try video.decodeRecipe(VideoRecipe.self);recipe.clips[0].speed=1.5
        let args=try videoUpdate(root,video,recipe),pending=Task{try await service.invoke("update_video_project",arguments:args)}
        try await wait(gate)
        let fork=try await f.library.createProject(title:"手工新时间线",kind:.video,assetIDs:[asset.id],recipe:VideoRecipe(clips:[VideoClip(assetID:asset.id)]))
        var changed=root;changed.videoProjectID=fork.id;let saved=try await f.projects.save(changed,expectedRevision:root.revision)
        await gate.release()
        do {_ = try await pending.value;XCTFail("Changed relation requires an honest partial receipt")}
        catch {
            guard case AgentServiceError.partialFailure(_,let receipt)=error else{return XCTFail("Expected partial receipt")}
            XCTAssertEqual(try fields(receipt)["applied"],.bool(true));XCTAssertEqual(try fields(receipt)["attached"],.bool(false))
            XCTAssertEqual(try decode("project",receipt,CreativeProject.self),saved)
        }
        let committed=try await f.library.project(id:video.id),latest=try await f.projects.load(id:root.id),manual=try await f.library.project(id:fork.id)
        XCTAssertEqual(try committed.decodeRecipe(VideoRecipe.self),recipe);XCTAssertEqual(latest,saved);XCTAssertEqual(manual,fork)
    }

    func testLateCancellationAfterChildCASReturnsCommittedReceiptAndReplaysIt()async throws {
        let f=try fixture(),(root,image,asset,_)=try await imageGraph(f),gate=MediaEditingTestGate()
        let service=MediaEditingAgentService(library:f.library,projects:f.projects,publications:f.publications,directory:f.directory.appendingPathComponent("Agent"),afterWrite:{await gate.pause()})
        var recipe=ImageRecipe();recipe.adjustments.exposure=0.2
        let args=try imageUpdate(root,image,asset,recipe,key:"late-cancel"),pending=Task{try await service.invoke("update_image_project",arguments:args)}
        try await wait(gate);pending.cancel();await gate.release()
        let result=try await pending.value
        XCTAssertEqual(try fields(result)["applied"],.bool(true));XCTAssertEqual(try fields(result)["attached"],.bool(true))
        let replay=try await service.invoke("update_image_project",arguments:args);XCTAssertEqual(replay,result)
        let saved=try await f.library.project(id:image.id);XCTAssertEqual(saved.revision,image.revision+1)
    }

    func testCreateImageCancellationKeepsRegisteredChildAndUnchangedMappingWithReplayableFailure()async throws {
        let f=try fixture(),asset=try await f.library.importAsset(from:image(f)),root=try await f.projects.create(title:"取消图片初建",assetIDs:[asset.id]),gate=MediaEditingTestGate()
        let service=MediaEditingAgentService(library:f.library,projects:f.projects,publications:f.publications,directory:f.directory.appendingPathComponent("Agent"),beforeWrite:{await gate.pause()})
        let args:MediaJSON = .object(["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"asset_id":.string(asset.id),"idempotency_key":.string("cancel-create")])
        let pending=Task{try await service.invoke("create_image_project",arguments:args)}
        try await wait(gate);pending.cancel();await gate.release()
        do {_ = try await pending.value;XCTFail("Cancelled relation must not be reported as ready")}
        catch {guard case AgentServiceError.partialFailure(_,let result)=error else{return XCTFail("Expected child receipt")};XCTAssertEqual(try fields(result)["attached"],.bool(false));XCTAssertNotNil(try fields(result)["image_project"])}
        do {_ = try await service.invoke("create_image_project",arguments:args);XCTFail("Do not blindly repeat failed creation")}
        catch {let failure=try XCTUnwrap(error as? AgentFailure);XCTAssertEqual(failure.code,"partial_failure");XCTAssertNotNil(failure.result)}
        let unchanged=try await f.projects.load(id:root.id),children=try await f.library.listProjects(kind:.image)
        XCTAssertEqual(unchanged,root);XCTAssertEqual(children.count,1)
    }

    func testEditingAndRenderingJournalClaimsShareAKeyNamespaceWithoutHoldingLocksAcrossWork()throws {
        let f=try fixture(),journal=AgentMutationJournal(directory:f.directory.appendingPathComponent("Agent/MetadataOperations"))
        let args:MediaJSON = .object(["project_id":.string(UUID().uuidString)])
        let first=try journal.reserve(tool:"update_image_project",arguments:args,key:"same-key")
        XCTAssertNil(try journal.replay(first))
        XCTAssertThrowsError(try journal.reserve(tool:"render_image",arguments:args,key:"same-key")){XCTAssertEqual($0 as? AgentServiceError,.idempotencyConflict)}
        XCTAssertThrowsError(try journal.reserve(tool:"update_image_project",arguments:args,key:"same-key")){XCTAssertEqual($0 as? AgentServiceError,.operationInProgress)}
        let result:MediaJSON = .object(["applied":.bool(true)])
        try journal.complete(first,result:result)
        let completed=try journal.reserve(tool:"update_image_project",arguments:args,key:"same-key");XCTAssertEqual(try journal.replay(completed),result)
    }
}

private actor MediaEditingTestGate {
    private(set) var entered=false
    private var released=false
    private var continuation:CheckedContinuation<Void,Never>?
    func pause()async {entered=true;if released{return};await withCheckedContinuation{continuation=$0}}
    func release(){released=true;continuation?.resume();continuation=nil}
}
