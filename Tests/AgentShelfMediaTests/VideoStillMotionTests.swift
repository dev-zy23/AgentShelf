// SPDX-License-Identifier: GPL-3.0-only
@preconcurrency import AVFoundation
import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AgentShelfMedia

final class VideoStillMotionTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-StillMotion-Test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func image(in directory: URL, name: String = "source.png", solid: (UInt8, UInt8, UInt8)? = nil,
                       orientation: Int = 1) throws -> URL {
        let w = 160, h = 120
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let o = (y * w + x) * 4
            bytes[o] = solid?.0 ?? UInt8(30 + x * 210 / w)
            bytes[o + 1] = solid?.1 ?? UInt8(30 + y * 210 / h)
            bytes[o + 2] = solid?.2 ?? (((x / 12 + y / 12) % 2 == 0) ? 220 : 40)
        } }
        let data = Data(bytes), provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let pixels = try XCTUnwrap(CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent))
        let url = directory.appendingPathComponent(name)
        let type = name.hasSuffix(".jpg") ? UTType.jpeg : UTType.png
        let writer = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, pixels, [kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 0.98] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return url
    }

    private func movie(from image: URL, in directory: URL) async throws -> URL {
        let lease = try VideoTemporaryResourceLease()
        let temporary = try await VideoStillSource.make(source: image, lease: lease, timeout: 15)
        let url = directory.appendingPathComponent("original-video.mp4")
        try FileManager.default.copyItem(at: temporary, to: url)
        return url
    }

    private func frame(_ asset: AVAsset, composition: AVVideoComposition? = nil, at seconds: Double) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.videoComposition = composition
        generator.appliesPreferredTrackTransform = composition == nil
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 60_000)).image
    }

    private func rgb(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 32 * 32 * 4)
        try bytes.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: 32, height: 32,
                bitsPerComponent: 8, bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: 32, height: 32))
        }
        return bytes.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
    }

    private func difference(_ a: CGImage, _ b: CGImage) throws -> Double {
        let first = try rgb(a), second = try rgb(b)
        return zip(first, second).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(first.count)
    }

    private func assertContiguous(_ preview: VideoPreviewComposition) {
        var cursor = CMTime.zero
        for instruction in preview.videoComposition.instructions {
            XCTAssertEqual(instruction.timeRange.start, cursor)
            XCTAssertGreaterThan(instruction.timeRange.duration, .zero)
            cursor = instruction.timeRange.end
        }
        XCTAssertEqual(cursor.seconds, preview.duration, accuracy: 0.000_000_001)
    }

    func testImageVirtualTrimSpeedPreviewAndMP4PreserveTheOriginal() async throws {
        let root = try directory(), original = try image(in: root)
        let hash = SHA256.hash(data: try Data(contentsOf: original))
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "photo", trimStart: 10, trimEnd: 11.8,
            speed: 0.75, sourceKind: .image)], width: 160, height: 120, frameRate: 20)
        let renderer = VideoRenderer(timeout: 30), assets = ["photo": original]
        let preview = try await renderer.preparePreview(recipe: recipe, assets: assets)
        assertContiguous(preview)
        XCTAssertEqual(preview.duration, 2.4, accuracy: 0.0001)
        let tracks = try await preview.asset.loadTracks(withMediaType: .video)
        let descriptions = try await XCTUnwrap(tracks.first).load(.formatDescriptions)
        let format = try XCTUnwrap(descriptions.first)
        XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String,
            AVVideoColorPrimaries_ITU_R_709_2)
        XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
            AVVideoTransferFunction_ITU_R_709_2)
        XCTAssertEqual(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String,
            AVVideoYCbCrMatrix_ITU_R_709_2)
        let first = try await frame(preview.asset, composition: preview.videoComposition, at: 0.1)
        let last = try await frame(preview.asset, composition: preview.videoComposition, at: 2.2)
        XCTAssertLessThan(try difference(first, last), 2)
        let destination = root.appendingPathComponent("rendered.mp4")
        _ = try await renderer.export(recipe: recipe, assets: assets, to: destination)
        let exported = AVURLAsset(url: destination), duration = try await exported.load(.duration).seconds
        XCTAssertEqual(duration, preview.duration, accuracy: 1.0 / 20)
        let encoded = try await frame(exported, at: 2.1)
        XCTAssertNotNil(first.colorSpace); XCTAssertNotNil(encoded.colorSpace)
        XCTAssertLessThan(try difference(first, encoded), 6)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: original)), hash)
    }

    func testEveryMotionChangesActualPreviewAndExportPixelsForImageAndVideo() async throws {
        let root = try directory(), original = try image(in: root), video = try await movie(from: original, in: root)
        var clips: [VideoClip] = []
        for kind in [VideoClipSourceKind.image, .video] {
            for motion in VideoClipMotion.allCases {
                clips.append(VideoClip(assetID: kind == .image ? "photo" : "movie", trimEnd: 1,
                    sourceKind: kind, motion: motion))
            }
        }
        let recipe = VideoRecipe(clips: clips, width: 160, height: 120, frameRate: 20)
        let renderer = VideoRenderer(timeout: 45), assets = ["photo": original, "movie": video]
        let preview = try await renderer.preparePreview(recipe: recipe, assets: assets)
        assertContiguous(preview)
        let output = try await renderer.export(recipe: recipe, assets: assets, to: root.appendingPathComponent("all-motion.mp4"))
        let encoded = AVURLAsset(url: output)
        for (index, clip) in clips.enumerated() {
            let early = Double(index) + 0.05, late = Double(index) + 0.8
            let first = try await frame(preview.asset, composition: preview.videoComposition, at: early)
            let last = try await frame(preview.asset, composition: preview.videoComposition, at: late)
            XCTAssertGreaterThan(try difference(first, last), 2, "\(clip.resolvedSourceKind) \(String(describing: clip.motion)) must animate decoded frames")
            let encodedFirst = try await frame(encoded, at: early), encodedLast = try await frame(encoded, at: late)
            XCTAssertGreaterThan(try difference(encodedFirst, encodedLast), 2, "Export must contain the same motion")
            XCTAssertLessThan(try difference(last, encodedLast), 12)
        }
    }

    func testMixedImageAndVideoKeepOrderAndExactTimeline() async throws {
        let root = try directory(), red = try image(in: root, solid: (230, 20, 20))
        let blue = try image(in: root, name: "blue.png", solid: (20, 20, 230)), video = try await movie(from: blue, in: root)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "photo", trimEnd: 1.2, speed: 0.8, sourceKind: .image),
            VideoClip(assetID: "movie", trimEnd: 0.6, speed: 1.2),
            VideoClip(assetID: "photo", trimStart: 1, trimEnd: 2.2, speed: 1.5, rotation: 90, sourceKind: .image)],
            width: 160, height: 120, frameRate: 20)
        let preview = try await VideoRenderer().preparePreview(recipe: recipe, assets: ["photo": red, "movie": video])
        assertContiguous(preview)
        XCTAssertEqual(preview.duration, 2.8, accuracy: 0.0001)
        for (time, redExpected) in [(0.3, true), (1.7, false), (2.3, true)] {
            let decoded = try await frame(preview.asset, composition: preview.videoComposition, at: time)
            let bytes = try rgb(decoded), mid = (16 * 32 + 16) * 3
            if redExpected { XCTAssertGreaterThan(bytes[mid], 180); XCTAssertLessThan(bytes[mid + 2], 60) }
            else { XCTAssertGreaterThan(bytes[mid + 2], 180); XCTAssertLessThan(bytes[mid], 60) }
        }
    }

    func testJPEGOrientationIsAppliedBeforeVideoCropAndFit() async throws {
        let root = try directory(), original = try image(in: root, name: "oriented.jpg", orientation: 6)
        let input = try XCTUnwrap(CGImageSourceCreateWithURL(original as CFURL, nil))
        let expected = try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(input, 0,
            [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
             kCGImageSourceThumbnailMaxPixelSize: 160] as CFDictionary))
        XCTAssertEqual(expected.width, 120); XCTAssertEqual(expected.height, 160)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "photo", trimEnd: 1, sourceKind: .image)], width: 120, height: 160, frameRate: 20)
        let preview = try await VideoRenderer().preparePreview(recipe: recipe, assets: ["photo": original])
        let actual = try await frame(preview.asset, composition: preview.videoComposition, at: 0.3)
        XCTAssertLessThan(try difference(expected, actual), 12, "EXIF rotation and vertical orientation must survive the still-to-video conversion")
    }

    func testCaptionOnlyCopyRetainsStillLeaseUntilLastPreviewIsReleased() async throws {
        let root = try directory(), original = try image(in: root)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "photo", trimEnd: 1, sourceKind: .image)], width: 160, height: 120)
        var preview: VideoPreviewComposition? = try await VideoRenderer().preparePreview(recipe: recipe, assets: ["photo": original])
        let location = try XCTUnwrap(preview?.resourceLease?.directory)
        weak var lease = preview?.resourceLease
        var newRecipe = recipe
        newRecipe.texts = [VideoTextOverlay(text: "Private fixture", start: 0, end: 0.8, fontSize: 16)]
        var updated: VideoPreviewComposition? = try preview?.updatingCaptions(recipe: newRecipe)
        preview = nil
        XCTAssertNotNil(lease); XCTAssertTrue(FileManager.default.fileExists(atPath: location.path))
        _ = try await frame(try XCTUnwrap(updated).asset, composition: updated?.videoComposition, at: 0.5)
        updated = nil
        XCTAssertNil(lease)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.path))
    }

    func testCancellationAfterWriterStartsRemovesPartialStillAndPreservesOriginal() async throws {
        let root = try directory(), original = try image(in: root), hash = SHA256.hash(data: try Data(contentsOf: original))
        let lease = try VideoTemporaryResourceLease()
        let task = Task {
            try await VideoStillSource.make(source: original, lease: lease, timeout: 10) {
                // Cancel at the actual writer-start boundary, independent of
                // machine speed and without a startup sleep or busy polling.
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await task.value; XCTFail("The active writer must observe cancellation") }
        catch is CancellationError {} catch { XCTFail("Unexpected cancellation error: \(error)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: lease.directory.path), [])
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: original)), hash)
    }

    @MainActor func testRetainedAssetAndPlayerItemKeepStillAliveWithoutThePreviewValue() async throws {
        let root = try directory(), original = try image(in: root)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "photo", trimEnd: 1, sourceKind: .image)], width: 160, height: 120)
        var preview: VideoPreviewComposition? = try await VideoRenderer().preparePreview(recipe: recipe, assets: ["photo": original])
        let location = try XCTUnwrap(preview?.resourceLease?.directory), composition = try XCTUnwrap(preview?.videoComposition)
        weak var lease = preview?.resourceLease
        var retainedAsset: AVComposition? = preview?.asset
        var item: AVPlayerItem? = autoreleasepool { AVPlayerItem(asset: retainedAsset!) }
        item?.videoComposition = composition
        preview = nil
        XCTAssertNotNil(lease); XCTAssertTrue(FileManager.default.fileExists(atPath: location.path))
        _ = try await frame(try XCTUnwrap(item).asset, composition: composition, at: 0.5)
        item = nil
        XCTAssertNotNil(lease, "The public asset retains its own backing files")
        _ = try await frame(try XCTUnwrap(retainedAsset), composition: composition, at: 0.6)
        retainedAsset = nil
        XCTAssertNil(lease)
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.path))
    }

    func testInvalidStillDoesNotLeaveAnIntermediateMovie() async throws {
        let root = try directory(), original = root.appendingPathComponent("invalid.png")
        try Data("not a picture".utf8).write(to: original)
        let lease = try VideoTemporaryResourceLease()
        do { _ = try await VideoStillSource.make(source: original, lease: lease, timeout: 10); XCTFail("Invalid data must fail") }
        catch let error as VideoRenderError { XCTAssertEqual(error, .unreadableMedia) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: lease.directory.path), [])
    }
}
