import CoreGraphics
import ImageIO
import XCTest
@testable import AgentShelfMedia

final class ImageRendererTests: XCTestCase {
    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-ImageTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: value) }; return value
    }
    private func fixture(width: Int = 120, height: Int = 80, split: Bool = false) throws -> URL {
        let url = try directory().appendingPathComponent("original.png")
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(CGColor(gray: 0.25, alpha: 1)); canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if split {
            canvas.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); canvas.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
            canvas.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); canvas.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
        }
        let image = try XCTUnwrap(canvas.makeImage()), destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil); XCTAssertTrue(CGImageDestinationFinalize(destination)); return url
    }
    private func pixels(_ image: CGImage) throws -> [UInt8] {
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let canvas = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4, space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: data, count: image.width * image.height * 4))
    }
    private func decoded(_ url: URL) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func testRecipeRoundTripPreservesChineseAndRejectsUnsafeParameters() throws {
        var recipe = ImageRecipe()
        recipe.textLayers = [.init(text: "中文\n第二行  ")]
        let restored = try JSONDecoder().decode(ImageRecipe.self, from: JSONEncoder().encode(recipe))
        XCTAssertEqual(restored, recipe); XCTAssertEqual(restored.textLayers[0].text, "中文\n第二行  ")
        recipe.adjustments.exposure = .nan; XCTAssertThrowsError(try recipe.validate())
        recipe = ImageRecipe(); recipe.crop = .init(x: 0.9, y: 0, width: 0.5, height: 1); XCTAssertThrowsError(try recipe.validate())
        recipe = ImageRecipe(); recipe.localEdits = [.init(kind: .clone, mask: .init())]; XCTAssertThrowsError(try recipe.validate())
    }

    func testExposureAndNaturalAdjustmentsChangePixelsWithoutChangingTheOriginal() async throws {
        let url = try fixture(), original = try Data(contentsOf: url), renderer = ImageRenderer()
        let before = try await renderer.preview(sourceURL: url, recipe: .init())
        var recipe = ImageRecipe(); recipe.adjustments = ImagePreset.naturalLight.adjustments; recipe.adjustments.exposure = 0.8
        let after = try await renderer.preview(sourceURL: url, recipe: recipe)
        let a = try pixels(before.cgImage), b = try pixels(after.cgImage)
        XCTAssertGreaterThan(Int(b[0]) + Int(b[1]) + Int(b[2]), Int(a[0]) + Int(a[1]) + Int(a[2]))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testPositiveTemperatureAddsWarmthToNeutralPixels() async throws {
        let source = try fixture(), renderer = ImageRenderer()
        var recipe = ImageRecipe(); recipe.adjustments.temperature = 0.8
        let result = try await renderer.preview(sourceURL: source, recipe: recipe)
        let data = try pixels(result.cgImage)
        XCTAssertGreaterThan(data[0], data[2], "The warm side of the temperature control must increase red relative to blue")
        recipe.adjustments.temperature = 0; recipe.adjustments.tint = 0.6
        let tinted = try await renderer.preview(sourceURL: source, recipe: recipe)
        let color = try pixels(tinted.cgImage)
        XCTAssertGreaterThan(Int(color[0]) + Int(color[2]), Int(color[1]) * 2, "Positive tint must move toward magenta")
    }

    func testCropRotationAndFullSizeExportUseTheOriginalPixels() async throws {
        let url = try fixture(split: true), renderer = ImageRenderer()
        var recipe = ImageRecipe(); recipe.crop = .init(x: 0.25, y: 0, width: 0.5, height: 1); recipe.quarterTurns = 1; recipe.flipHorizontal = true
        let preview = try await renderer.preview(sourceURL: url, recipe: recipe, maxDimension: 64)
        XCTAssertLessThanOrEqual(max(preview.width, preview.height), 64)
        let output = url.deletingLastPathComponent().appendingPathComponent("cropped.png")
        let result = try await renderer.export(sourceURL: url, recipe: recipe, to: output)
        XCTAssertEqual(result.width, 80); XCTAssertEqual(result.height, 60)
        let stored = try decoded(output); XCTAssertEqual(stored.width, 80); XCTAssertEqual(stored.height, 60)
        XCTAssertEqual(try decoded(url).width, 120)
    }

    func testCloneCopiesTheChosenSourceOnlyInsideItsMask() async throws {
        let url = try fixture(split: true), renderer = ImageRenderer()
        var recipe = ImageRecipe()
        recipe.localEdits = [.init(kind: .clone, mask: .init(bounds: .init(x: 0.6, y: 0.2, width: 0.3, height: 0.6), feather: 0), cloneSource: .init(x: 0.2, y: 0.5))]
        let result = try await renderer.preview(sourceURL: url, recipe: recipe)
        let data = try pixels(result.cgImage)
        let center = (40 * result.width + 90) * 4
        XCTAssertGreaterThan(data[center], 220); XCTAssertLessThan(data[center + 2], 35)
        let outside = (40 * result.width + 115) * 4
        XCTAssertLessThan(data[outside], 35); XCTAssertGreaterThan(data[outside + 2], 220)
    }

    func testPolygonBlurSoftensTheBoundaryAndKeepsOutsidePixels() async throws {
        let url = try fixture(split: true), renderer = ImageRenderer()
        let points = [ImagePoint(x: 0.4, y: 0.1), .init(x: 0.6, y: 0.1), .init(x: 0.6, y: 0.9), .init(x: 0.4, y: 0.9)]
        var recipe = ImageRecipe(); recipe.localEdits = [.init(kind: .blur, mask: .init(shape: .polygon, bounds: .init(x: 0.4, y: 0.1, width: 0.2, height: 0.8), points: points, feather: 0), blurRadius: 0.05)]
        let result = try await renderer.preview(sourceURL: url, recipe: recipe)
        let data = try pixels(result.cgImage), edge = (40 * result.width + 59) * 4, outside = (40 * result.width + 10) * 4
        XCTAssertGreaterThan(data[edge + 2], 20); XCTAssertLessThan(data[edge], 250)
        XCTAssertGreaterThan(data[outside], 230); XCTAssertLessThan(data[outside + 2], 20)
    }

    func testChineseTextUsesTheSameCoreTextLayoutInPreviewAndPNGExport() async throws {
        let url = try fixture(width: 640, height: 400), renderer = ImageRenderer()
        var recipe = ImageRecipe(); recipe.textLayers = [.init(text: "中文精修\n自然光", frame: .init(x: 0.1, y: 0.1, width: 0.8, height: 0.6), fontSize: 0.06)]
        let before = try await renderer.preview(sourceURL: url, recipe: .init(), maxDimension: 640)
        let preview = try await renderer.preview(sourceURL: url, recipe: recipe, maxDimension: 640)
        let a = try pixels(before.cgImage), b = try pixels(preview.cgImage)
        XCTAssertNotEqual(a, b)
        XCTAssertGreaterThan(b.filter { $0 > 220 }.count, a.filter { $0 > 220 }.count)
        let destination = url.deletingLastPathComponent().appendingPathComponent("中文.png")
        _ = try await renderer.export(sourceURL: url, recipe: recipe, to: destination)
        XCTAssertEqual(try pixels(decoded(destination)), b)
    }

    func testCancellationDoesNotCreateAnOutputAndExportCannotOverwriteTheSource() async throws {
        let url = try fixture(), renderer = ImageRenderer(), before = try Data(contentsOf: url)
        let output = url.deletingLastPathComponent().appendingPathComponent("cancelled.png")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await renderer.export(sourceURL: url, recipe: .init(), to: output)
        }
        do { _ = try await task.value; XCTFail("A cancelled export must stop") } catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        do { _ = try await renderer.export(sourceURL: url, recipe: .init(), to: url); XCTFail("Original must remain immutable") }
        catch { XCTAssertEqual((error as? ImageRenderError)?.errorDescription, ImageRenderError.sourceOverwrite.errorDescription) }
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testExportNeverReplacesAnExistingFileAndNewFilesArePrivate() async throws {
        let source = try fixture(), renderer = ImageRenderer(), directory = source.deletingLastPathComponent()
        let existing = directory.appendingPathComponent("another-original.png"), sentinel = Data("keep existing bytes".utf8)
        try sentinel.write(to: existing)
        do { _ = try await renderer.export(sourceURL: source, recipe: .init(), to: existing); XCTFail("Existing outputs must not be replaced") }
        catch { XCTAssertEqual((error as? ImageRenderError)?.errorDescription, ImageRenderError.outputExists.errorDescription) }
        XCTAssertEqual(try Data(contentsOf: existing), sentinel)
        let fresh = directory.appendingPathComponent("new.png")
        _ = try await renderer.export(sourceURL: source, recipe: .init(), to: fresh)
        let attributes = try FileManager.default.attributesOfItem(atPath: fresh.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).allSatisfy { !$0.hasPrefix(".agentshelf-image-") })
    }

    func testOutputSelectionMapsBackThroughCropRotationAndFlips() throws {
        var recipe = ImageRecipe(); recipe.crop = .init(x: 0.2, y: 0.1, width: 0.6, height: 0.8); recipe.quarterTurns = 1; recipe.flipHorizontal = true
        let point = recipe.sourcePoint(fromOutput: .init(x: 0, y: 0))
        XCTAssertEqual(point.x, 0.2, accuracy: 0.00001); XCTAssertEqual(point.y, 0.1, accuracy: 0.00001)
    }
}
