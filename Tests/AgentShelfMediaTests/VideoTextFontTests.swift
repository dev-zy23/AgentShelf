import AVFoundation
import CryptoKit
import Foundation
import XCTest
@testable import AgentShelfMedia

final class VideoTextFontTests:XCTestCase {
    private let legacyJSON="""
    {"formatVersion":1,"clips":[{"id":"clip-1","assetID":"asset-1","trimStart":0,"speed":1,"rotation":0,"crop":{"x":0,"y":0,"width":1,"height":1},"contentMode":"fit","originalVolume":1,"fadeIn":0,"fadeOut":0}],"audioClips":[],"texts":[{"id":"text-1","text":"旧中文标题","start":0,"end":0.2,"x":0.08,"y":0.78,"width":0.84,"fontSize":48,"colorHex":"#FFFFFF","backgroundHex":"#00000099","alignment":"center"}],"width":1080,"height":1920,"frameRate":30,"coverTime":0,"duckMusic":true,"duckedMusicVolume":0.2,"duckOriginalAudio":false}
    """
    private func fields(_ value:MediaJSON)throws->[String:MediaJSON]{guard case .object(let fields)=value else{throw MediaError.disk};return fields}
    private func decode<T:Decodable>(_ key:String,_ value:MediaJSON,_ type:T.Type)throws->T {try XCTUnwrap(fields(value)[key]).decode(type)}

    func testLegacyRecipeStillOmitsFontFieldAndPreservesCanonicalBytesAndDigest()throws {
        let original=try JSONDecoder().decode(MediaJSON.self,from:Data(legacyJSON.utf8))
        let recipe=try original.decode(VideoRecipe.self);try recipe.validate()
        XCTAssertNil(recipe.texts[0].fontName);XCTAssertEqual(recipe.texts[0].resolvedFontName,"Helvetica")
        let encoded=try MediaJSON(recipe)
        XCTAssertEqual(encoded,original,"Old Agent recipe round-trip equality must remain exact")
        let before=try MediaFiles.encode(original),after=try MediaFiles.encode(encoded)
        XCTAssertEqual(after,before)
        XCTAssertEqual(SHA256.hash(data:after),SHA256.hash(data:before))
        XCTAssertFalse(String(decoding:after,as:UTF8.self).contains("fontName"))
    }

    func testSpecifiedFontRoundTripsWhileNilOverlayStillOmitsItsField()throws {
        var recipe=try JSONDecoder().decode(VideoRecipe.self,from:Data(legacyJSON.utf8))
        recipe.texts[0].fontName="Songti SC"
        recipe.texts.append(VideoTextOverlay(id:"text-2",text:"默认字体",end:0.2))
        try recipe.validate()
        let json=try MediaJSON(recipe),decoded=try json.decode(VideoRecipe.self)
        XCTAssertEqual(decoded,recipe);XCTAssertEqual(decoded.texts[0].resolvedFontName,"Songti SC")
        guard case .array(let overlays)=try fields(json)["texts"] else{return XCTFail("Missing text array")}
        XCTAssertEqual(try fields(overlays[0])["fontName"],.string("Songti SC"))
        XCTAssertNil(try fields(overlays[1])["fontName"])
        var trimmed=decoded.texts[0];trimmed.fontName="  PingFangSC-Regular  "
        XCTAssertEqual(trimmed.resolvedFontName,"PingFangSC-Regular")
    }

    func testBlankOversizedAndControlFontNamesFailValidation()throws {
        for name in ["","   ","Helvetica\0","Helvetica\n","Helvetica\r\n","\tSongti SC",String(repeating:"a",count:129),String(repeating:"中",count:43)] {
            var recipe=try JSONDecoder().decode(VideoRecipe.self,from:Data(legacyJSON.utf8));recipe.texts[0].fontName=name
            XCTAssertThrowsError(try recipe.validate(),"Unsafe name must fail: \(name.debugDescription)")
        }
    }

    func testFontParameterDefaultsToLegacyFontAndUsesTheInitializerTail()throws {
        let legacy=VideoTextOverlay(text:"旧调用仍兼容"),chosen=VideoTextOverlay(text:"新调用",alignment:.left,fontName:"PingFangSC-Regular")
        XCTAssertNil(legacy.fontName);XCTAssertEqual(legacy.resolvedFontName,"Helvetica")
        XCTAssertEqual(chosen.fontName,"PingFangSC-Regular");XCTAssertEqual(chosen.alignment,.left)
        var recipe=VideoRecipe(clips:[VideoClip(assetID:"source")],texts:[chosen]);try recipe.validate()
        recipe.texts[0].fontName=nil;try recipe.validate()
    }

    func testAgentGetUpdateAndLegacyRequestKeepFontAndUnknownFieldProtection()async throws {
        let directory=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-VideoFonts-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        defer{try? FileManager.default.removeItem(at:directory)}
        let source=try await movie(directory),originalBytes=try Data(contentsOf:source)
        let library=MediaLibrary(directory:directory.appendingPathComponent("Media"),cacheDirectory:directory.appendingPathComponent("Cache"))
        let projects=CreativeProjectStore(directory:directory.appendingPathComponent("Creative")),publications=PublicationStore(directory:directory.appendingPathComponent("Publications"))
        let asset=try await library.importAsset(from:source)
        let legacy=VideoRecipe(clips:[VideoClip(assetID:asset.id,trimEnd:asset.duration)],texts:[VideoTextOverlay(text:"中文标题",end:0.2)])
        let initial=try await library.createProject(title:"字体兼容",kind:.video,assetIDs:legacy.assetIDs,recipe:legacy)
        let root=try await projects.createPrepared(CreativeProject(title:"字体创作",assetIDs:[asset.id],videoProjectID:initial.id))
        let service=MediaEditingAgentService(library:library,projects:projects,publications:publications,directory:directory.appendingPathComponent("Agent"))
        let response=try await service.invoke("get_video_project",arguments:.object(["project_id":.string(root.id)]))
        let document=try decode("video_project",response,MediaProject.self)
        XCTAssertEqual(document.recipe,try MediaJSON(legacy))
        var recipe=try document.decodeRecipe(VideoRecipe.self);recipe.texts[0].fontName="Songti SC"
        func arguments(_ revision:Int,_ raw:MediaJSON)->MediaJSON {
            .object(["project_id":.string(root.id),"expected_revision":.number(Double(root.revision)),"video_revision":.number(Double(revision)),"recipe":raw])
        }
        let updated=try await service.invoke("update_video_project",arguments:arguments(document.revision,try MediaJSON(recipe)))
        let saved=try decode("video_project",updated,MediaProject.self)
        XCTAssertEqual(try saved.decodeRecipe(VideoRecipe.self),recipe)
        let reread=try await service.invoke("get_video_project",arguments:.object(["project_id":.string(root.id)]))
        XCTAssertEqual(try decode("video_project",reread,MediaProject.self).recipe,try MediaJSON(recipe))
        var raw=try fields(MediaJSON(recipe))
        guard case .array(var texts)=raw["texts"] else{return XCTFail("Missing text array")}
        var first=try fields(texts[0]);first["fontFilePath"] = .string("unapproved.ttf");texts[0] = .object(first);raw["texts"] = .array(texts)
        do {_ = try await service.invoke("update_video_project",arguments:arguments(saved.revision,.object(raw)));XCTFail("New font support must not authorize arbitrary font-file fields")}
        catch {XCTAssertTrue(error is AgentServiceError)}
        let legacyUpdate=try await service.invoke("update_video_project",arguments:arguments(saved.revision,try MediaJSON(legacy)))
        let cleared=try decode("video_project",legacyUpdate,MediaProject.self)
        XCTAssertEqual(cleared.recipe,try MediaJSON(legacy));XCTAssertNil(try cleared.decodeRecipe(VideoRecipe.self).texts[0].fontName)
        XCTAssertEqual(try Data(contentsOf:source),originalBytes)
    }

    private func movie(_ directory:URL)async throws->URL {
        let url=directory.appendingPathComponent("fixture.mp4"),writer=try AVAssetWriter(outputURL:url,fileType:.mp4)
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
            if let base=CVPixelBufferGetBaseAddress(pixel){memset(base,120,CVPixelBufferGetBytesPerRow(pixel)*48)}
            CVPixelBufferUnlockBaseAddress(pixel,[])
            guard adaptor.append(pixel,withPresentationTime:CMTime(value:Int64(index),timescale:10)) else{throw MediaError.disk}
        }
        writer.endSession(atSourceTime:CMTime(value:4,timescale:10));input.markAsFinished();await writer.finishWriting()
        guard writer.status == .completed else{throw MediaError.disk};return url
    }
}
