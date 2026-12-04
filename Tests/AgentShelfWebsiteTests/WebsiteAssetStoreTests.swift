import CoreGraphics
import ImageIO
import XCTest
@testable import AgentShelfWebsite

final class WebsiteAssetStoreTests: XCTestCase {
    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-AssetTests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: value) }
        return value
    }
    private func png(width: Int = 4, height: Int = 3) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.1, green: 0.6, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    func testImportStoresOneVerifiedPrivateOriginalAndOnlyMetadataGoesInManifest() async throws {
        let directory = try directory(), data = try png()
        let store = WebsiteAssetStore(directory: directory)
        let first = try await store.importImage(data: data, mimeType: "image/png")
        let second = try await store.importImage(data: data, mimeType: "image/png")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.width, 4); XCTAssertEqual(first.height, 3)
        XCTAssertEqual(first.byteCount, data.count)
        XCTAssertEqual(first.id.count, 64)
        XCTAssertEqual(first.path, "agentshelf-assets/" + first.id + ".png")
        let restored = try await store.data(for: first)
        XCTAssertEqual(restored, data)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "png" }.count, 1)
        let file = directory.appendingPathComponent(first.id + ".png")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(first), as: UTF8.self).contains("base64"))
    }

    func testTwoStoresDeduplicateConcurrentImportsWithoutCorruptingTheAsset() async throws {
        let directory = try directory(), image = try png()
        let first = WebsiteAssetStore(directory: directory), second = WebsiteAssetStore(directory: directory)
        async let a = first.importImage(data: image, mimeType: "image/png")
        async let b = second.importImage(data: image, mimeType: "image/png")
        let results = try await [a, b]
        XCTAssertEqual(results[0], results[1])
        let bytes = try await second.data(for: results[0])
        XCTAssertEqual(bytes, image)
    }

    func testMalformedSpoofedAndOversizedImagesNeverCreateAnAsset() async throws {
        let directory = try directory(), image = try png(), store = WebsiteAssetStore(directory: directory)
        for (data, mime) in [(Data("not an image".utf8), "image/png"), (image, "image/jpeg"), (image, "image/svg+xml"),
                             (Data(image.prefix(20)), "image/png"), (Data(repeating: 0, count: WebsiteLimits.resourceBytes + 1), "image/png")] {
            do { _ = try await store.importImage(data: data, mimeType: mime); XCTFail("Expected image rejection") }
            catch { }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testChangedBytesAndForgedMetadataAreRejectedOnRead() async throws {
        let directory = try directory(), image = try png(), store = WebsiteAssetStore(directory: directory)
        let asset = try await store.importImage(data: image, mimeType: "image/png")
        var forged = asset; forged.width = 5
        do { _ = try await store.data(for: forged); XCTFail("Expected metadata mismatch") } catch { }
        try Data("replaced".utf8).write(to: directory.appendingPathComponent(asset.id + ".png"))
        do { _ = try await store.data(for: asset); XCTFail("Expected changed asset rejection") } catch { }
    }

    func testSymlinkAssetCannotEscapeThePrivateStore() async throws {
        let directory = try directory(), image = try png(), store = WebsiteAssetStore(directory: directory)
        let asset = try await store.importImage(data: image, mimeType: "image/png")
        let file = directory.appendingPathComponent(asset.id + ".png")
        let outside = directory.appendingPathComponent("outside.bin")
        try image.write(to: outside)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        do { _ = try await store.data(for: asset); XCTFail("Expected symlink rejection") } catch { }
        do { _ = try await store.importImage(data: image, mimeType: "image/png"); XCTFail("Expected symlink rejection") } catch { }
        XCTAssertEqual(try Data(contentsOf: outside), image)
    }
}
