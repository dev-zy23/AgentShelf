// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import AgentShelfMedia

final class VideoMotionAgentTests:XCTestCase {
    private struct Fixture {
        let root:URL,library:MediaLibrary,projects:CreativeProjectStore,publications:PublicationStore
        let agent:CreativeAgentService,editing:MediaEditingAgentService,exchange:AgentExchangeService,rendering:MediaRenderAgentService
    }
    private func fixture()throws->Fixture {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-MotionAgent-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock{try? FileManager.default.removeItem(at:root)}
        let library=MediaLibrary(directory:root.appendingPathComponent("Media"),cacheDirectory:root.appendingPathComponent("Cache"))
        let projects=CreativeProjectStore(directory:root.appendingPathComponent("Projects")),publications=PublicationStore(directory:root.appendingPathComponent("Drafts"))
        let directory=root.appendingPathComponent("Agent")
        return Fixture(root:root,library:library,projects:projects,publications:publications,
            agent:CreativeAgentService(library:library,projects:projects,publications:publications,directory:directory),
            editing:MediaEditingAgentService(library:library,projects:projects,publications:publications,directory:directory),
            exchange:AgentExchangeService(library:library,projects:projects,publications:publications,directory:directory),
            rendering:MediaRenderAgentService(library:library,projects:projects,publications:publications,directory:directory))
    }
    private func object(_ value:MediaJSON)throws->[String:MediaJSON] {
        guard case .object(let fields)=value else{throw MediaError.disk};return fields
    }
    private func decode<T:Decodable>(_ key:String,_ value:MediaJSON,_ type:T.Type)throws->T {
        try XCTUnwrap(object(value)[key]).decode(type)
    }
    private func image(_ f:Fixture,_ name:String="photo",red:CGFloat=0.8)throws->URL {
        let url=f.root.appendingPathComponent(name+".png")
        let context=try XCTUnwrap(CGContext(data:nil,width:64,height:48,bitsPerComponent:8,bytesPerRow:256,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red:red,green:0.3,blue:0.6,alpha:1));context.fill(CGRect(x:0,y:0,width:64,height:48))
        let output=try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL,"public.png" as CFString,1,nil))
        CGImageDestinationAddImage(output,try XCTUnwrap(context.makeImage()),nil)
        guard CGImageDestinationFinalize(output) else{throw MediaError.disk};return url
    }
    private func movie(_ f:Fixture)async throws->URL {
        let url=f.root.appendingPathComponent("movie.mov"),writer=try AVAssetWriter(outputURL:url,fileType:.mov)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:64,AVVideoHeightKey:48])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        writer.add(input);guard writer.startWriting() else{throw MediaError.disk};writer.startSession(atSourceTime:.zero)
        for index in 0..<8 {
            let deadline=Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData,Date()<deadline{try await Task.sleep(for:.milliseconds(2))}
            guard input.isReadyForMoreMediaData else{throw MediaError.disk}
            var optional:CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault,64,48,kCVPixelFormatType_32BGRA,nil,&optional)==kCVReturnSuccess,let pixel=optional else{throw MediaError.disk}
            CVPixelBufferLockBaseAddress(pixel,[])
            let pointer=try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to:UInt8.self)
            for y in 0..<48{for x in 0..<64{let offset=y*CVPixelBufferGetBytesPerRow(pixel)+x*4;pointer[offset]=90;pointer[offset+1]=160;pointer[offset+2]=40;pointer[offset+3]=255}}
            CVPixelBufferUnlockBaseAddress(pixel,[])
            guard adaptor.append(pixel,withPresentationTime:CMTime(value:Int64(index),timescale:20)) else{throw MediaError.disk}
        }
        writer.endSession(atSourceTime:CMTime(value:8,timescale:20));input.markAsFinished();await writer.finishWriting()
        guard writer.status == .completed else{throw MediaError.disk};return url
    }
    private func update(_ project:CreativeProject,_ document:MediaProject,_ recipe:MediaJSON,key:String?=nil)->MediaJSON {
        var fields:[String:MediaJSON]=["project_id":.string(project.id),"expected_revision":.number(Double(project.revision)),
            "video_revision":.number(Double(document.revision)),"recipe":recipe]
        if let key{fields["idempotency_key"] = .string(key)};return .object(fields)
    }
    private func graph(_ f:Fixture,mixed:Bool=false)async throws->(CreativeProject,MediaProject,MediaAsset,VideoRecipe) {
        let asset=try await f.library.importAsset(from:image(f))
        var assets=[asset.id]
        var recipe=VideoRecipe(clips:[VideoClip(assetID:asset.id,trimEnd:0.4,sourceKind:.image,motion:.zoomIn)],
            texts:[VideoTextOverlay(text:"图片成片",end:0.35,fontSize:16,animation:VideoTextAnimation(enter:.pop,exit:.pop,enterDuration:0.1,exitDuration:0.1))],
            width:64,height:48,frameRate:20)
        if mixed {
            let video=try await f.library.importAsset(from:movie(f));assets.append(video.id)
            recipe.clips.append(VideoClip(assetID:video.id,trimEnd:0.3,motion:.panLeft))
        }
        let document=try await f.library.createProject(title:"图片与运动",kind:.video,assetIDs:recipe.assetIDs,recipe:recipe)
        let project=try await f.projects.createPrepared(CreativeProject(title:"混合素材",assetIDs:assets,videoProjectID:document.id))
        return(project,document,asset,recipe)
    }

    func testImageImportDoesNotCreateATimelineButExplicitCreationSupportsImagesAndIsIdempotent()async throws {
        let f=try fixture(),source=try image(f),project=try await f.projects.create(title:"主动图片时间线")
        let imported=try await f.agent.invoke("import_asset",arguments:.object(["project_id":.string(project.id),
            "expected_revision":.number(Double(project.revision)),"path":.string(source.path)]))
        let attached=try decode("project",imported,CreativeProject.self)
        XCTAssertNil(attached.videoProjectID)
        let before=try await f.library.listProjects();XCTAssertTrue(before.isEmpty)
        let args:MediaJSON = .object(["project_id":.string(project.id),"expected_revision":.number(Double(attached.revision)),"idempotency_key":.string("explicit-slideshow")])
        let created=try await f.agent.invoke("create_video_project",arguments:args)
        let document=try decode("video_project",created,MediaProject.self),linked=try decode("project",created,CreativeProject.self)
        let recipe=try document.decodeRecipe(VideoRecipe.self),clip=try XCTUnwrap(recipe.clips.first)
        XCTAssertEqual(clip.resolvedSourceKind,.image);XCTAssertEqual(clip.trimEnd,3);XCTAssertEqual(linked.videoProjectID,document.id)
        XCTAssertEqual(recipe.clips.map(\.assetID),attached.assetIDs)
        let replay=try await f.agent.invoke("create_video_project",arguments:args);XCTAssertEqual(replay,created)
        let after=try await f.library.listProjects();XCTAssertEqual(after.count,1)
    }

    func testExplicitMixedCreationPreservesProjectOrderAndFirstVideoImportKeepsItsLegacyBehavior()async throws {
        let f=try fixture(),first=try await f.library.importAsset(from:image(f,"first"))
        let videoURL=try await movie(f),video=try await f.library.importAsset(from:videoURL)
        let last=try await f.library.importAsset(from:image(f,"last",red:0.2))
        let project=try await f.projects.create(title:"明确混合",assetIDs:[first.id,video.id,last.id])
        let result=try await f.agent.invoke("create_video_project",arguments:.object(["project_id":.string(project.id),"expected_revision":.number(1)]))
        let document=try decode("video_project",result,MediaProject.self),recipe=try document.decodeRecipe(VideoRecipe.self)
        XCTAssertEqual(recipe.clips.map(\.assetID),project.assetIDs)
        XCTAssertEqual(recipe.clips.map(\.resolvedSourceKind),[.image,.video,.image])
        XCTAssertNil(recipe.clips[1].sourceKind,"Ordinary video defaults must preserve legacy JSON")
        let automatic=try await f.projects.create(title:"旧自动视频行为",assetIDs:[first.id])
        let imported=try await f.agent.invoke("import_asset",arguments:.object(["project_id":.string(automatic.id),"expected_revision":.number(1),"path":.string(videoURL.path)]))
        let initial=try decode("video_project",imported,MediaProject.self),oldRecipe=try initial.decodeRecipe(VideoRecipe.self)
        XCTAssertEqual(oldRecipe.clips.map(\.assetID),[video.id]);XCTAssertNil(oldRecipe.clips[0].sourceKind)
    }

    func testAgentUpdateAndGetPreserveMotionAnimationAndExactRecipeWithCASAndReplay()async throws {
        let f=try fixture(),(project,document,asset,initial)=try await graph(f,mixed:true)
        let source=try await f.library.assetURL(id:asset.id),before=try Data(contentsOf:source)
        var recipe=initial;recipe.clips[0].motion = .pop;recipe.texts[0].animation = VideoTextAnimation(enter:.pop,exit:.none,enterDuration:0.2,exitDuration:0.3)
        let args=try update(project,document,MediaJSON(recipe),key:"motion-update")
        let result=try await f.editing.invoke("update_video_project",arguments:args)
        let saved=try decode("video_project",result,MediaProject.self)
        XCTAssertEqual(try saved.decodeRecipe(VideoRecipe.self),recipe);XCTAssertEqual(saved.revision,document.revision+1)
        let got=try await f.editing.invoke("get_video_project",arguments:.object(["project_id":.string(project.id)]))
        XCTAssertEqual(try decode("video_project",got,MediaProject.self),saved)
        let replay=try await f.editing.invoke("update_video_project",arguments:args);XCTAssertEqual(replay,result)
        do{_ = try await f.editing.invoke("update_video_project",arguments:update(project,document,try MediaJSON(initial)));XCTFail("Old revision must fail")}
        catch{XCTAssertEqual(error as? MediaError,.conflict)}
        XCTAssertEqual(try Data(contentsOf:source),before)
    }

    func testMismatchedSourceKindsImageAudioAndUnknownNestedFieldsAreRejectedBeforeCAS()async throws {
        let f=try fixture(),(project,document,_,initial)=try await graph(f,mixed:true)
        var invalid:[VideoRecipe]=[]
        var imageAsVideo=initial;imageAsVideo.clips[0].sourceKind=nil;invalid.append(imageAsVideo)
        var videoAsImage=initial;videoAsImage.clips[1].sourceKind = .image;invalid.append(videoAsImage)
        var missingDuration=initial;missingDuration.clips[0].trimEnd=nil;invalid.append(missingDuration)
        var imageAudio=initial;imageAudio.audioClips=[VideoAudioClip(assetID:initial.clips[0].assetID,trimEnd:0.2)];invalid.append(imageAudio)
        for recipe in invalid {
            do{_ = try await f.editing.invoke("update_video_project",arguments:update(project,document,try MediaJSON(recipe)));XCTFail("Source kind/duration must be validated")}
            catch{}
        }
        var raw=try object(MediaJSON(initial))
        guard case .array(var texts)=raw["texts"] else{return XCTFail("Missing texts")}
        var text=try object(texts[0]),animation=try object(XCTUnwrap(text["animation"]))
        animation["arbitrary_script"] = .string("refuse");text["animation"] = .object(animation);texts[0] = .object(text);raw["texts"] = .array(texts)
        do{_ = try await f.editing.invoke("update_video_project",arguments:update(project,document,.object(raw)));XCTFail("Unknown nested animation fields cannot disappear silently")}
        catch{}
        let current=try await f.library.project(id:document.id);XCTAssertEqual(current,document)
        let schema=try XCTUnwrap(MediaEditingAgentService.tools().first{$0.name=="update_video_project"}).inputSchema
        let clipProperties=schema["properties"]?["recipe"]?["properties"]?["clips"]?["items"]?["properties"]
        XCTAssertNotNil(clipProperties?["sourceKind"]);XCTAssertNotNil(clipProperties?["motion"])
        XCTAssertEqual(schema["properties"]?["recipe"]?["properties"]?["texts"]?["items"]?["properties"]?["animation"]?["additionalProperties"],.bool(false))
    }

    func testImageOnlyAgentRenderProducesAnImmutableVideoArtifact()async throws {
        let f=try fixture(),(project,document,asset,_)=try await graph(f)
        let url=try await f.library.assetURL(id:asset.id),before=try Data(contentsOf:url)
        let result=try await f.rendering.invoke("render_video",arguments:.object(["project_id":.string(project.id),
            "expected_revision":.number(Double(project.revision)),"video_revision":.number(Double(document.revision))]))
        let artifact=try decode("artifact",result,MediaArtifact.self)
        XCTAssertEqual(artifact.kind,.video);XCTAssertEqual(artifact.projectID,document.id);XCTAssertEqual(artifact.projectRevision,document.revision)
        let output=try await f.library.artifactURL(id:artifact.id),duration=try await AVURLAsset(url:output).load(.duration).seconds
        XCTAssertEqual(duration,0.4,accuracy:0.06)
        let current=try await f.projects.load(id:project.id);XCTAssertTrue(current.artifactIDs.contains(artifact.id))
        XCTAssertEqual(try Data(contentsOf:url),before)
    }

    func testMixedProjectPackageRoundTripPreservesMotionAnimationAndRemapsSourceIDs()async throws {
        let f=try fixture(),(project,_,asset,recipe)=try await graph(f,mixed:true)
        let source=try await f.library.assetURL(id:asset.id),bytes=try Data(contentsOf:source)
        let path=f.root.appendingPathComponent("mixed.agentshelf")
        _ = try await f.exchange.invoke("export_project",arguments:.object(["project_id":.string(project.id),"expected_revision":.number(1),"output":.string(path.path)]))
        _ = try await f.exchange.invoke("inspect_project",arguments:.object(["path":.string(path.path)]))
        let result=try await f.exchange.invoke("import_project",arguments:.object(["path":.string(path.path)]))
        let copy=try decode("project",result,CreativeProject.self)
        let copied=try await f.library.project(id:XCTUnwrap(copy.videoProjectID)),newRecipe=try copied.decodeRecipe(VideoRecipe.self)
        XCTAssertNotEqual(copy.id,project.id);XCTAssertEqual(newRecipe.clips.map(\.resolvedSourceKind),recipe.clips.map(\.resolvedSourceKind))
        XCTAssertEqual(newRecipe.clips.map(\.motion),recipe.clips.map(\.motion));XCTAssertEqual(newRecipe.texts,recipe.texts)
        XCTAssertTrue(Set(newRecipe.assetIDs).isSubset(of:Set(copy.assetIDs)))
        XCTAssertEqual(try Data(contentsOf:source),bytes)
        let original=try await f.projects.load(id:project.id);XCTAssertEqual(original,project)
    }

    func testPackageRejectsAnImageDisguisedAsVideoWithoutImportingUserLibraryData()async throws {
        let f=try fixture(),(project,_,_,_)=try await graph(f)
        let path=f.root.appendingPathComponent("forged.agentshelf")
        _ = try await f.exchange.invoke("export_project",arguments:.object(["project_id":.string(project.id),"expected_revision":.number(1),"output":.string(path.path)]))
        let manifest=path.appendingPathComponent("manifest.json")
        var raw=try object(JSONDecoder().decode(MediaJSON.self,from:Data(contentsOf:manifest)))
        guard case .array(var documents)=raw["mediaProjects"] else{return XCTFail("Missing editing documents")}
        var document=try object(documents[0]),recipe=try object(XCTUnwrap(document["recipe"]))
        guard case .array(var clips)=recipe["clips"] else{return XCTFail("Missing clips")}
        var clip=try object(clips[0]);clip["sourceKind"] = .string("video");clips[0] = .object(clip)
        recipe["clips"] = .array(clips);document["recipe"] = .object(recipe);documents[0] = .object(document);raw["mediaProjects"] = .array(documents)
        try JSONEncoder().encode(MediaJSON.object(raw)).write(to:manifest)
        let before=try await f.library.listProjects(),roots=try await f.projects.list()
        do{_ = try await f.exchange.invoke("import_project",arguments:.object(["path":.string(path.path)]));XCTFail("Forged media kind must fail before library mutation")}
        catch{}
        let after=try await f.library.listProjects(),afterRoots=try await f.projects.list()
        XCTAssertEqual(after,before);XCTAssertEqual(afterRoots,roots)
    }
}

private extension MediaJSON {
    subscript(_ key:String)->MediaJSON? {
        guard case .object(let fields)=self else{return nil};return fields[key]
    }
}
