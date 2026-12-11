import AppKit
import AVFoundation
import AVKit
import QuartzCore
import SwiftUI
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class NativeVideoCaptionTests: XCTestCase {
    func testPopAnimationFollowsPausedSeeksAndBackwardSeekOnTheSynchronizedClock() async throws {
        let f = try await fixture()
        var recipe = f.preview.recipe
        recipe.texts[0].animation = VideoTextAnimation(enter: .pop, exit: .pop, enterDuration: 0.25, exitDuration: 0.25)
        let animated = try f.preview.updatingCaptions(recipe: recipe)
        let state = CaptionTestState(player: f.player, preview: animated)
        let window = host(state, size: CGSize(width: 640, height: 360))
        let native = try await mounted(window, player: f.player)
        let layer = try caption(native, id: "caption-one")
        XCTAssertNotNil(layer.animation(forKey: "timed-caption-scale"))
        for (time, lower, upper) in [(0.44, 0.64, 0.95), (0.55, 1.02, 1.14),
                                      (0.8, 0.99, 1.01), (1.16, 0.64, 0.96), (0.44, 0.64, 0.95)] {
            try await seek(f.player, to: time)
            try await wait {
                CATransaction.flush()
                guard let presentation = layer.presentation() else { return false }
                return presentation.opacity > 0.95 && presentation.transform.m11 >= lower && presentation.transform.m11 <= upper
            }
            XCTAssertEqual(f.player.rate, 0)
        }
        try await seek(f.player, to: 1.4)
        try await wait { CATransaction.flush(); return (layer.presentation()?.opacity ?? 1) < 0.05 }
    }

    func testCaptionCanvasFollowsTheActualLetterboxedVideoBoundsAndResizesWithoutStretching() async throws {
        let f = try await fixture(), state = CaptionTestState(player: f.player, preview: f.preview)
        let window = host(state, size: CGSize(width: 640, height: 480))
        let native = try await mounted(window, player: f.player)
        try await wait { native.videoBounds.width > 0 && self.overlay(native)?.isHidden == false }
        for size in [CGSize(width: 640, height: 480), CGSize(width: 800, height: 360), CGSize(width: 480, height: 640)] {
            window.setContentSize(size)
            try await wait {
                window.contentView?.layoutSubtreeIfNeeded()
                guard let overlay = self.overlay(native), let parent = native.contentOverlayView else { return false }
                let expected = parent.convert(native.videoBounds, from: native)
                return overlay.frame.width > 0 && abs(overlay.frame.width - expected.width) < 1 && abs(overlay.frame.height - expected.height) < 1
            }
            let overlay = try XCTUnwrap(overlay(native)), parent = try XCTUnwrap(native.contentOverlayView)
            let expected = parent.convert(native.videoBounds, from: native)
            assertRect(overlay.frame, expected)
            XCTAssertFalse(overlay.isFlipped)
            let clock = try clock(native)
            XCTAssertTrue(clock.playerItem === f.player.currentItem)
            let scale = min(overlay.bounds.width / f.preview.canvasSize.width, overlay.bounds.height / f.preview.canvasSize.height)
            XCTAssertEqual(clock.transform.m11, scale, accuracy: 0.001)
            XCTAssertEqual(clock.transform.m22, scale, accuracy: 0.001)
            let layout = try XCTUnwrap(f.preview.captions.first), caption = try caption(native, id: layout.id)
            assertRect(caption.frame, layout.frame)
            let actual = clock.convert(caption.frame, to: try XCTUnwrap(overlay.layer))
            let target = CGRect(x: (overlay.bounds.width - f.preview.canvasSize.width * scale) / 2 + layout.frame.minX * scale,
                y: (overlay.bounds.height - f.preview.canvasSize.height * scale) / 2 + layout.frame.minY * scale,
                width: layout.frame.width * scale, height: layout.frame.height * scale)
            assertRect(actual, target)
            XCTAssertNil(overlay.hitTest(CGPoint(x: overlay.bounds.midX, y: overlay.bounds.midY)), "Captions must not intercept native playback controls")
        }
    }

    func testPausedExactSeeksShowAndHideTheSynchronizedCaptionIncludingBackwardSeek() async throws {
        let f = try await fixture(), state = CaptionTestState(player: f.player, preview: f.preview)
        let window = host(state, size: CGSize(width: 640, height: 360))
        let native = try await mounted(window, player: f.player)
        try await wait { self.overlay(native)?.isHidden == false }
        let layer = try caption(native, id: "caption-one")
        XCTAssertNotNil(layer.animation(forKey: "timed-caption"))
        for (time, visible) in [(0.1, false), (0.7, true), (1.5, false), (0.7, true)] {
            try await seek(f.player, to: time)
            try await wait {
                CATransaction.flush()
                guard let opacity = layer.presentation()?.opacity else { return false }
                return visible ? opacity > 0.95 : opacity < 0.05
            }
            XCTAssertEqual(f.player.rate, 0, "Inspecting/editing a paused caption must not start playback")
        }
    }

    func testCaptionOnlyUpdateKeepsTheNativeViewPlayerItemAndSynchronizedClock() async throws {
        let f = try await fixture(), state = CaptionTestState(player: f.player, preview: f.preview)
        let window = host(state, size: CGSize(width: 640, height: 360))
        let native = try await mounted(window, player: f.player)
        let item = try XCTUnwrap(f.player.currentItem), originalClock = try clock(native)
        try await seek(f.player, to: 0.7)
        var recipe = f.preview.recipe
        recipe.texts[0].text = "即时更改右对齐中文"
        recipe.texts[0].alignment = .right; recipe.texts[0].fontName = "Menlo"
        recipe.texts[0].fontSize = 28; recipe.texts[0].colorHex = "#FF0000"
        recipe.texts[0].x = 0.2; recipe.texts[0].width = 0.5
        let updated = try f.preview.updatingCaptions(recipe: recipe)
        state.preview = updated
        let expected = try XCTUnwrap(updated.captions.first)
        // CALayer derives frame from bounds/position, so 72.2 can read back as
        // 72.19999999999999. Await the real updated geometry without exact ==.
        try await wait { self.sameGeometry(self.captionIfMounted(native, id: expected.id)?.frame, expected.frame) }
        let current = try caption(native, id: expected.id)
        let contents = try XCTUnwrap(current.contents) as AnyObject
        XCTAssertTrue(contents === expected.image)
        XCTAssertTrue(try clock(native) === originalClock)
        XCTAssertTrue(f.player.currentItem === item)
        XCTAssertTrue(native.player === f.player)
        XCTAssertEqual(f.player.currentTime().seconds, 0.7, accuracy: 0.025)
        XCTAssertEqual(f.player.rate, 0)
        XCTAssertTrue(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? AVPlayerView }.first === native)
    }

    func testMismatchedItemRemovesOldCaptionsAndMatchingReplacementAttachesOnlyToTheNewItem() async throws {
        let f = try await fixture(), state = CaptionTestState(player: f.player, preview: f.preview)
        let window = host(state, size: CGSize(width: 640, height: 360))
        let native = try await mounted(window, player: f.player)
        let previousClock = try clock(native), previousItem = try XCTUnwrap(f.player.currentItem)
        let replacement = try await VideoRenderer().preparePreview(recipe: f.preview.recipe, assets: ["source": f.source])
        state.preview = replacement
        try await wait { self.overlay(native) == nil }
        XCTAssertNil(previousClock.playerItem); XCTAssertNil(previousClock.superlayer)
        let item = playerItem(replacement)
        f.player.replaceCurrentItem(with: item)
        try await wait { self.clockIfMounted(native)?.playerItem === item }
        let currentClock = try clock(native)
        XCTAssertFalse(currentClock === previousClock)
        NotificationCenter.default.post(name: .AVPlayerItemTimeJumped, object: previousItem)
        XCTAssertTrue(currentClock.playerItem === item)
        XCTAssertEqual(overlayCount(native), 1)
        state.preview = nil
        try await wait { self.overlay(native) == nil }
        XCTAssertNil(currentClock.playerItem); XCTAssertTrue(native.player === f.player)
    }

    func testLegacyBurnedMovieNeverGetsACaptionOverlayAndDismantlingDoesNotStopSharedPlayback() async throws {
        let f = try await fixture(), state = CaptionTestState(player: f.player, preview: f.preview)
        let window = host(state, size: CGSize(width: 640, height: 360))
        let native = try await mounted(window, player: f.player)
        let oldClock = try clock(native)
        let movie = try await VideoRenderer().export(recipe: f.preview.recipe, assets: ["source": f.source], to: f.directory.appendingPathComponent("burned.mp4"))
        let legacy = AVPlayer(url: movie)
        state.player = legacy
        try await wait { native.player === legacy && self.overlay(native) == nil }
        XCTAssertNil(oldClock.playerItem)
        state.preview = nil
        try await wait { legacy.currentItem?.status == .readyToPlay }
        legacy.play()
        try await wait { legacy.rate > 0 }
        let rate = legacy.rate
        state.visible = false
        try await wait { native.player == nil }
        XCTAssertEqual(legacy.rate, rate, accuracy: 0.01)
        legacy.pause()
    }

    private struct Fixture {
        let directory: URL
        let source: URL
        let preview: VideoPreviewComposition
        let player: AVPlayer
    }
    private func fixture() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-NativeCaptions-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let source = try await movie(in: directory)
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "source")], texts: [VideoTextOverlay(id: "caption-one", text: "同步中文标题",
            start: 0.4, end: 1.2, x: 0.1, y: 0.1, width: 0.7, fontSize: 20, colorHex: "#FFFFFF", backgroundHex: "#102030CC", alignment: .left)],
            width: 320, height: 180, frameRate: 20)
        let preview = try await VideoRenderer().preparePreview(recipe: recipe, assets: ["source": source])
        let player = AVPlayer(playerItem: playerItem(preview))
        addTeardownBlock { @MainActor in player.pause() }
        return Fixture(directory: directory, source: source, preview: preview, player: player)
    }
    private func playerItem(_ preview: VideoPreviewComposition) -> AVPlayerItem {
        let item = AVPlayerItem(asset: preview.asset)
        item.videoComposition = preview.videoComposition; item.audioMix = preview.audioMix
        return item
    }
    private func host(_ state: CaptionTestState, size: CGSize) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.animationBehavior = .none
        window.contentViewController = NSHostingController(rootView: CaptionTestHost(state: state))
        window.setContentSize(size); window.orderBack(nil)
        addTeardownBlock { @MainActor in window.contentViewController = nil; window.orderOut(nil); window.close() }
        return window
    }
    private func mounted(_ window: NSWindow, player: AVPlayer) async throws -> AVPlayerView {
        try await wait {
            window.contentView?.layoutSubtreeIfNeeded()
            return player.currentItem?.status == .readyToPlay && self.descendants(window.contentView!).compactMap { $0 as? AVPlayerView }.first.map { self.overlay($0) != nil } == true
        }
        return try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? AVPlayerView }.first)
    }
    private func overlay(_ native: AVPlayerView) -> NSView? {
        descendants(native).first { $0.identifier?.rawValue == "agentshelf.video.captions" }
    }
    private func overlayCount(_ native: AVPlayerView) -> Int { descendants(native).filter { $0.identifier?.rawValue == "agentshelf.video.captions" }.count }
    private func clock(_ native: AVPlayerView) throws -> AVSynchronizedLayer {
        try XCTUnwrap(clockIfMounted(native))
    }
    private func caption(_ native: AVPlayerView, id: String) throws -> CALayer {
        try XCTUnwrap(captionIfMounted(native, id: id))
    }
    private func clockIfMounted(_ native: AVPlayerView) -> AVSynchronizedLayer? { overlay(native)?.layer?.sublayers?.compactMap { $0 as? AVSynchronizedLayer }.first }
    private func captionIfMounted(_ native: AVPlayerView, id: String) -> CALayer? { clockIfMounted(native)?.sublayers?.first { $0.name == "agentshelf.caption." + id } }
    private func sameGeometry(_ actual: CGRect?, _ expected: CGRect) -> Bool {
        guard let actual else { return false }
        return abs(actual.minX - expected.minX) < 0.000001 && abs(actual.minY - expected.minY) < 0.000001 &&
            abs(actual.width - expected.width) < 0.000001 && abs(actual.height - expected.height) < 0.000001
    }
    private func seek(_ player: AVPlayer, to seconds: Double) async throws {
        let finished = await withCheckedContinuation { continuation in
            player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(finished)
        try await wait { abs(player.currentTime().seconds - seconds) < 0.025 }
    }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw MediaError.invalid("Native caption fixture did not reach the requested state") }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
    private func assertRect(_ actual: CGRect, _ expected: CGRect, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: 1, file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: 1, file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: 1, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: 1, file: file, line: line)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func movie(in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("source.mp4"), writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        writer.add(input); guard writer.startWriting() else { throw MediaError.disk }; writer.startSession(atSourceTime: .zero)
        for frame in 0..<40 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !input.isReadyForMoreMediaData, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            guard input.isReadyForMoreMediaData else { throw MediaError.disk }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess, let buffer else { throw MediaError.disk }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let address = CVPixelBufferGetBaseAddress(buffer) { memset(address, 90, CVPixelBufferGetBytesPerRow(buffer) * 48) }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adapter.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 20)) else { throw MediaError.disk }
        }
        writer.endSession(atSourceTime: CMTime(value: 40, timescale: 20)); input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw MediaError.disk }; return url
    }
}

@MainActor
private final class CaptionTestState: ObservableObject {
    @Published var player: AVPlayer?
    @Published var preview: VideoPreviewComposition?
    @Published var visible = true
    init(player: AVPlayer?, preview: VideoPreviewComposition?) { self.player = player; self.preview = preview }
}
private struct CaptionTestHost: View {
    @ObservedObject var state: CaptionTestState
    var body: some View {
        Group {
            if state.visible { NativeVideoPlayer(player: state.player, preview: state.preview) }
            else { Color.clear }
        }.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    }
}
