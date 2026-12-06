import Foundation
import XCTest
import CoreGraphics
import ImageIO
import CryptoKit
@testable import AgentShelfMedia

final class MediaLibraryTests: XCTestCase {
    private struct Recipe: Codable, Sendable, Equatable { var amount: Double }
    private func fixture() throws -> (URL, URL, MediaLibrary) {
        let d=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-Media-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:d,withIntermediateDirectories:true)
        let file=d.appendingPathComponent("照片.png")
        let context=try XCTUnwrap(CGContext(data:nil,width:12,height:8,bitsPerComponent:8,bytesPerRow:0,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red:0.2,green:0.4,blue:0.7,alpha:1));context.fill(CGRect(x:0,y:0,width:12,height:8))
        let destination=try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL,"public.png" as CFString,1,nil))
        CGImageDestinationAddImage(destination,try XCTUnwrap(context.makeImage()),nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        addTeardownBlock{try? FileManager.default.removeItem(at:d)}
        return(d,file,MediaLibrary(directory:d.appendingPathComponent("library"),cacheDirectory:d.appendingPathComponent("cache")))
    }
    func testImportDeduplicatesImmutableCopyAndDoesNotTouchOriginal() async throws {
        let(_,file,library)=try fixture(),original=try Data(contentsOf:file)
        let a=try await library.importAsset(from:file),b=try await library.importAsset(from:file)
        XCTAssertEqual(a,b);XCTAssertEqual(a.kind,.image);XCTAssertEqual(a.width,12);XCTAssertEqual(a.height,8)
        let url=try await library.assetURL(id:a.id)
        XCTAssertNotEqual(url,file);XCTAssertEqual(try Data(contentsOf:url),original)
        XCTAssertEqual(try Data(contentsOf:file),original)
        XCTAssertEqual(a.sha256,SHA256.hash(data:original).map{String(format:"%02x",$0)}.joined())
        let list=try await library.listAssets();XCTAssertEqual(list.count,1)
    }
    func testTwoStoresRejectStaleAgentUpdateAndKeepNewRecipe() async throws {
        let(d,file,a)=try fixture(),b=MediaLibrary(directory:d.appendingPathComponent("library"))
        let asset=try await a.importAsset(from:file)
        var initial=try await a.createProject(title:"自然光",kind:.image,assetIDs:[asset.id],recipe:Recipe(amount:0.1))
        var other=try await b.project(id:initial.id)
        try initial.setRecipe(Recipe(amount:0.4));let saved=try await a.saveProject(initial,expectedRevision:1)
        XCTAssertEqual(saved.revision,2)
        try other.setRecipe(Recipe(amount:0.8))
        do{_ = try await b.saveProject(other,expectedRevision:1);XCTFail("Expected revision conflict")}
        catch{XCTAssertEqual(error as? MediaError,.conflict)}
        let current=try await b.project(id:initial.id)
        XCTAssertEqual(try current.decodeRecipe(Recipe.self),Recipe(amount:0.4))
    }
    func testFrozenExportStaysOnItsProjectRevisionAndNewEditsSurvive() async throws {
        let(_,file,library)=try fixture(),asset=try await library.importAsset(from:file)
        let frozen=try await library.createProject(title:"封面",kind:.image,assetIDs:[asset.id],recipe:Recipe(amount:0.1))
        var newer=frozen;try newer.setRecipe(Recipe(amount:0.9));_ = try await library.saveProject(newer,expectedRevision:1)
        let artifact=try await library.registerArtifact(file:file,project:frozen,kind:.image)
        XCTAssertEqual(artifact.projectRevision,1)
        let current=try await library.project(id:frozen.id);XCTAssertEqual(current.revision,2)
        XCTAssertEqual(try current.decodeRecipe(Recipe.self).amount,0.9)
        let published=try await library.artifactURL(id:artifact.id)
        XCTAssertEqual(try Data(contentsOf:published),try Data(contentsOf:file))
    }
    func testOriginalAssetCanBecomeReusableArtifactWithoutAnEditingProject() async throws {
        let(_,file,library)=try fixture(),asset=try await library.importAsset(from:file)
        let artifact=try await library.artifact(fromAssetID:asset.id)
        XCTAssertEqual(artifact.projectRevision,0);XCTAssertEqual(artifact.sha256,asset.sha256)
        let a=try await library.assetURL(id:asset.id),b=try await library.artifactURL(id:artifact.id)
        XCTAssertEqual(a,b)
        let again=try await library.artifact(fromAssetID:asset.id);XCTAssertEqual(artifact,again)
    }
    func testInvalidFileAndMissingReferencesNeverCreateAProject() async throws {
        let(d,_,library)=try fixture(),bad=d.appendingPathComponent("bad.png")
        try Data("not an image".utf8).write(to:bad)
        do{_ = try await library.importAsset(from:bad);XCTFail("Expected invalid media") }catch{}
        do{_ = try await library.createProject(title:"失效",kind:.image,assetIDs:[UUID().uuidString],recipe:Recipe(amount:1));XCTFail("Expected missing asset") }catch{}
        let assets=try await library.listAssets(),projects=try await library.listProjects()
        XCTAssertTrue(assets.isEmpty);XCTAssertTrue(projects.isEmpty)
    }
    func testOriginalSymlinkIsRejectedAndPrivateMetadataHasRestrictedPermissions() async throws {
        let(d,file,library)=try fixture(),link=d.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        do{_ = try await library.importAsset(from:link);XCTFail("Expected symlink refusal") }catch{}
        let asset=try await library.importAsset(from:file)
        let path=d.appendingPathComponent("library/assets/"+asset.id+".json")
        let attrs=try FileManager.default.attributesOfItem(atPath:path.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue,0o600)
    }
}
