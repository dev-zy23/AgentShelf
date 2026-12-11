// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import XCTest
import AgentShelfMedia
@testable import AgentShelfCLI

final class VideoMotionCommandTests:XCTestCase {
    private struct Fixture {
        let root:URL,library:MediaLibrary,projects:CreativeProjectStore,gateway:AgentGateway
        func run(_ arguments:[String])async throws->MediaJSON {
            let output=MotionCommandOutput()
            try await MediaCommands.run(arguments,library:library,projects:projects,gateway:gateway,output:{output.receive($0)})
            return try JSONDecoder().decode(MediaJSON.self,from:output.data())
        }
    }
    private func fixture()throws->Fixture {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-MotionCLI-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        addTeardownBlock{try? FileManager.default.removeItem(at:root)}
        let library=MediaLibrary(directory:root.appendingPathComponent("Media"),cacheDirectory:root.appendingPathComponent("Cache"))
        let projects=CreativeProjectStore(directory:root.appendingPathComponent("Projects")),drafts=PublicationStore(directory:root.appendingPathComponent("Drafts"))
        let service=CreativeAgentService(library:library,projects:projects,publications:drafts,directory:root.appendingPathComponent("Agent"))
        let usage=AgentUsageStore(directory:root.appendingPathComponent("Usage"))
        return Fixture(root:root,library:library,projects:projects,gateway:AgentGateway(service:service,usage:usage))
    }
    private func png(_ f:Fixture)throws->URL {
        let file=f.root.appendingPathComponent("original.png")
        let context=try XCTUnwrap(CGContext(data:nil,width:64,height:48,bitsPerComponent:8,bytesPerRow:256,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red:0.2,green:0.5,blue:0.8,alpha:1));context.fill(CGRect(x:0,y:0,width:64,height:48))
        let output=try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL,"public.png" as CFString,1,nil))
        CGImageDestinationAddImage(output,try XCTUnwrap(context.makeImage()),nil)
        guard CGImageDestinationFinalize(output) else{throw MediaError.disk};return file
    }
    private func movie(_ f:Fixture)async throws->URL {
        let file=f.root.appendingPathComponent("original.mov"),writer=try AVAssetWriter(outputURL:file,fileType:.mov)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:64,AVVideoHeightKey:48])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        writer.add(input);guard writer.startWriting() else{throw MediaError.disk};writer.startSession(atSourceTime:.zero)
        for index in 0..<6 {
            let deadline=Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData,Date()<deadline{try await Task.sleep(for:.milliseconds(2))}
            guard input.isReadyForMoreMediaData else{throw MediaError.disk}
            var optional:CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault,64,48,kCVPixelFormatType_32BGRA,nil,&optional)==kCVReturnSuccess,let pixel=optional else{throw MediaError.disk}
            CVPixelBufferLockBaseAddress(pixel,[])
            let bytes=try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to:UInt8.self)
            for y in 0..<48{for x in 0..<64{let offset=y*CVPixelBufferGetBytesPerRow(pixel)+x*4;bytes[offset]=160;bytes[offset+1]=90;bytes[offset+2]=60;bytes[offset+3]=255}}
            CVPixelBufferUnlockBaseAddress(pixel,[])
            guard adaptor.append(pixel,withPresentationTime:CMTime(value:Int64(index),timescale:20)) else{throw MediaError.disk}
        }
        writer.endSession(atSourceTime:CMTime(value:6,timescale:20));input.markAsFinished();await writer.finishWriting()
        guard writer.status == .completed else{throw MediaError.disk};return file
    }
    private func save(_ f:Fixture,_ recipe:VideoRecipe,name:String="recipe")throws->URL {
        let file=f.root.appendingPathComponent(name+".json");try JSONEncoder().encode(recipe).write(to:file);return file
    }
    private func object(_ value:MediaJSON)throws->[String:MediaJSON] {
        guard case .object(let fields)=value else{throw MediaError.disk};return fields
    }

    func testImageCreateDefaultsToImageEditorAndOnlyExplicitVideoRecipeRequestsASlideshow()async throws {
        let f=try fixture(),file=try png(f),asset=try await f.library.importAsset(from:file)
        let original=try Data(contentsOf:file)
        let normal=try await f.run(["create","--asset",asset.id,"--json"]).decode(MediaProject.self)
        XCTAssertEqual(normal.kind,.image);XCTAssertEqual(try normal.decodeRecipe(ImageRecipe.self),ImageRecipe())
        let recipe=VideoRecipe(clips:[VideoClip(assetID:asset.id,trimEnd:0.4,sourceKind:.image,motion:.zoomOut)],width:64,height:48,frameRate:20)
        let path=try save(f,recipe)
        let slideshow=try await f.run(["create","--asset",asset.id,"--file",path.path,"--json"]).decode(MediaProject.self)
        XCTAssertEqual(slideshow.kind,.video);XCTAssertEqual(try slideshow.decodeRecipe(VideoRecipe.self),recipe)
        let loaded=try await f.run(["show",slideshow.id,"--json"]).decode(MediaProject.self)
        XCTAssertEqual(loaded,slideshow);XCTAssertEqual(try Data(contentsOf:file),original)
        let roots=try await f.projects.list();XCTAssertTrue(roots.isEmpty,"Standalone media create must not guess a creative owner")
    }

    func testMixedRecipeAssociatesUpdatesAndRendersThroughTheActualCLICommands()async throws {
        let f=try fixture(),image=try await f.library.importAsset(from:png(f)),video=try await f.library.importAsset(from:movie(f))
        let parent=try await f.projects.create(title:"CLI混合",assetIDs:[image.id,video.id])
        var recipe=VideoRecipe(clips:[VideoClip(assetID:image.id,trimEnd:0.3,sourceKind:.image,motion:.panRight),
            VideoClip(assetID:video.id,trimEnd:0.2)],texts:[VideoTextOverlay(text:"图文动画",end:0.4,fontSize:16,
                animation:VideoTextAnimation(enter:.pop,exit:.pop,enterDuration:0.1,exitDuration:0.1))],width:64,height:48,frameRate:20)
        let initial=try save(f,recipe)
        let result=try await f.run(["create","--asset",image.id,"--project",parent.id,"--project-revision","1","--file",initial.path,"--json"])
        let linked=try XCTUnwrap(result["project"]).decode(CreativeProject.self),document=try XCTUnwrap(result["video_project"]).decode(MediaProject.self)
        XCTAssertEqual(linked.videoProjectID,document.id);XCTAssertEqual(try document.decodeRecipe(VideoRecipe.self),recipe)
        recipe.clips[0].motion = .pop;recipe.texts[0].animation?.exit = .none
        let updatedFile=try save(f,recipe,name:"updated")
        let saved=try await f.run(["update",document.id,"--revision",String(document.revision),"--file",updatedFile.path,"--json"]).decode(MediaProject.self)
        XCTAssertEqual(try saved.decodeRecipe(VideoRecipe.self),recipe)
        let output=f.root.appendingPathComponent("mixed.mp4")
        let artifact=try await f.run(["render",saved.id,"--revision",String(saved.revision),"--output",output.path,"--json"]).decode(MediaArtifact.self)
        XCTAssertEqual(artifact.kind,.video);XCTAssertEqual(artifact.projectRevision,saved.revision)
        let duration=try await AVURLAsset(url:output).load(.duration).seconds
        XCTAssertEqual(duration,0.5,accuracy:0.06)
    }

    func testCLIFailsTypeSpoofingMissingImageDurationAndUnknownFieldsBeforeCreatingADocument()async throws {
        let f=try fixture(),image=try await f.library.importAsset(from:png(f)),video=try await f.library.importAsset(from:movie(f))
        let bad=[VideoRecipe(clips:[VideoClip(assetID:image.id,trimEnd:0.2)]),
            VideoRecipe(clips:[VideoClip(assetID:video.id,trimEnd:0.2,sourceKind:.image)]),
            VideoRecipe(clips:[VideoClip(assetID:image.id,sourceKind:.image)])]
        for (index,recipe) in bad.enumerated() {
            let file=try save(f,recipe,name:"invalid-\(index)")
            do{_ = try await f.run(["create","--asset",image.id,"--file",file.path,"--json"]);XCTFail("Recipe and true media kind must agree")}
            catch{}
        }
        let valid=VideoRecipe(clips:[VideoClip(assetID:image.id,trimEnd:0.2,sourceKind:.image)])
        var raw=try object(MediaJSON(valid));guard case .array(var clips)=raw["clips"] else{return XCTFail("No clips")}
        var clip=try object(clips[0]);clip["motionScript"] = .string("refuse");clips[0] = .object(clip);raw["clips"] = .array(clips)
        let file=f.root.appendingPathComponent("unknown.json");try JSONEncoder().encode(MediaJSON.object(raw)).write(to:file)
        do{_ = try await f.run(["create","--asset",image.id,"--file",file.path,"--json"]);XCTFail("Unknown fields cannot be dropped silently")}
        catch{}
        let documents=try await f.library.listProjects();XCTAssertTrue(documents.isEmpty)
    }

    func testLegacyVideoCLIRecipeStaysWithoutNewOptionalJSONFields()async throws {
        let f=try fixture(),asset=try await f.library.importAsset(from:movie(f))
        let document=try await f.run(["create","--asset",asset.id,"--json"])
        guard case .array(let clips)=document["recipe"]?["clips"] else{return XCTFail("No clips")}
        XCTAssertNil(clips.first?["sourceKind"]);XCTAssertNil(clips.first?["motion"])
        let typed=try document.decode(MediaProject.self),recipe=try typed.decodeRecipe(VideoRecipe.self)
        let raw=try MediaJSON(recipe);XCTAssertEqual(raw,document["recipe"])
    }
}

private final class MotionCommandOutput:@unchecked Sendable {
    private let lock=NSLock();private var bytes:Data?
    func receive(_ data:Data){lock.lock();bytes=data;lock.unlock()}
    func data()throws->Data{lock.lock();defer{lock.unlock()};return try XCTUnwrap(bytes)}
}

private extension MediaJSON {
    subscript(_ key:String)->MediaJSON? {
        guard case .object(let fields)=self else{return nil};return fields[key]
    }
}
