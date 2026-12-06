import AppKit
import AVFoundation
import SwiftUI
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class VideoTimelineLayoutTests: XCTestCase {
    func testOverlappingUsesOfTheSameSourceAndRoleKeepTheirOwnNonIntersectingRows() async throws {
        let data = timeline(audioCount: 2), playback = VideoPlaybackObserver()
        let layout = VideoTimelineLayout(recipe: data.recipe, duration: 2, clipDurations: [2], assets: data.assets)
        XCTAssertEqual(data.recipe.audioClips[0].assetID, data.recipe.audioClips[1].assetID)
        XCTAssertEqual(data.recipe.audioClips[0].role, data.recipe.audioClips[1].role)
        let firstModel = try XCTUnwrap(layout.rows.first { $0.id == "audio." + data.recipe.audioClips[0].id })
        let secondModel = try XCTUnwrap(layout.rows.first { $0.id == "audio." + data.recipe.audioClips[1].id })
        XCTAssertEqual(firstModel.blocks.first?.start, secondModel.blocks.first?.start)
        XCTAssertEqual(firstModel.blocks.first?.length, secondModel.blocks.first?.length)
        let measurement = TimelineMeasurements(), window = host(data, playback: playback, measurement: measurement)
        let geometry = try await settled(window, measurement, rows: layout.rows.map(\.id))
        let first = try audioRow(data.recipe.audioClips[0].id, geometry), second = try audioRow(data.recipe.audioClips[1].id, geometry)
        XCTAssertNotEqual(data.recipe.audioClips[0].id, data.recipe.audioClips[1].id)
        XCTAssertFalse(first.intersects(second), "Coincident timing and source must not collapse independent audio clips")
        XCTAssertEqual(second.minY - first.minY, 22, accuracy: 0.1)
        XCTAssertEqual(first.height, 22, accuracy: 0.1); XCTAssertEqual(second.height, 22, accuracy: 0.1)
        XCTAssertEqual(first.minX, second.minX, accuracy: 0.1); XCTAssertEqual(first.width, second.width, accuracy: 0.1)
    }

    func testValidAudioIDsMatchingFixedRowNamesDoNotCollideWithPictureOrTextRows() async throws {
        let original = timeline(audioCount: 2)
        var recipe = original.recipe
        recipe.audioClips[0].id = "picture"; recipe.audioClips[1].id = "text"
        try recipe.validate()
        let data = TimelineData(recipe: recipe, assets: original.assets)
        let layout = VideoTimelineLayout(recipe: recipe, duration: 2, clipDurations: [2], assets: data.assets)
        XCTAssertEqual(Set(layout.rows.map(\.id)).count, 4)
        XCTAssertEqual(layout.rows.map(\.id), ["picture", "audio.picture", "audio.text", "text"])
        let measurement = TimelineMeasurements(), window = host(data, playback: VideoPlaybackObserver(), measurement: measurement)
        let geometry = try await settled(window, measurement, rows: layout.rows.map(\.id))
        XCTAssertFalse(try audioRow("picture", geometry).intersects(row("picture", geometry)))
        XCTAssertFalse(try audioRow("text", geometry).intersects(row("text", geometry)))
    }

    func testZeroSingleAndMultipleAudioTracksUseTheBoundedViewportWithoutLosingContentRows() async throws {
        for (count, expectedHeight) in [(0, 76.0), (1, 76.0), (2, 98.0), (5, 142.0), (128, 142.0)] {
            let data = timeline(audioCount: count), playback = VideoPlaybackObserver()
            let layout = VideoTimelineLayout(recipe: data.recipe, duration: 2, clipDurations: [2], assets: data.assets)
            let measurement = TimelineMeasurements(), window = host(data, playback: playback, measurement: measurement)
            let geometry = try await settled(window, measurement, rows: layout.rows.map(\.id))
            let strip = try region("test.timeline", geometry), viewport = try region("video.timeline.viewport", geometry)
            let footer = try region("video.timeline.duration", geometry)
            XCTAssertEqual(strip.height, expectedHeight, accuracy: 0.1, "Audio clips: \(count)")
            XCTAssertEqual(viewport.height, expectedHeight - 10, accuracy: 0.1)
            XCTAssertEqual(footer.height, 10, accuracy: 0.1)
            XCTAssertEqual(footer.minY, viewport.maxY, accuracy: 0.1)
            XCTAssertEqual(footer.maxY, strip.maxY, accuracy: 0.1)
            XCTAssertEqual(layout.rows.count, max(1, count) + 2)
            let frames = try layout.rows.map { try row($0.id, geometry) }
            for (index, frame) in frames.enumerated() {
                XCTAssertEqual(frame.height, 22, accuracy: 0.1)
                if index > 0 { XCTAssertEqual(frame.minY, frames[index - 1].maxY, accuracy: 0.1) }
                XCTAssertGreaterThan(frame.width, VideoTimelineLayout.leading)
            }
            let first = try XCTUnwrap(frames.first), last = try XCTUnwrap(frames.last)
            XCTAssertEqual(last.maxY - first.minY, layout.contentHeight, accuracy: 0.1)
            XCTAssertEqual(layout.contentHeight, CGFloat(layout.rows.count) * 22, accuracy: 0.1)
            if count > 4 {
                XCTAssertGreaterThan(last.maxY, viewport.maxY, "Extra rows belong to scrollable content, not discarded data")
                let native = try XCTUnwrap(scrollView(window))
                XCTAssertGreaterThan(try XCTUnwrap(native.documentView).bounds.height, native.documentVisibleRect.height)
            }
        }
    }

    func testNativeScrollingRevealsTheLastAudioTrackWhileDurationAndPlayheadCoverageRemainCorrect() async throws {
        let playback = try await actualPlayback(), data = timeline(audioCount: 8)
        let layout = VideoTimelineLayout(recipe: data.recipe, duration: playback.duration, clipDurations: [playback.duration], assets: data.assets)
        let measurement = TimelineMeasurements(), window = host(data, playback: playback.observer, measurement: measurement, duration: playback.duration)
        var geometry = try await settled(window, measurement, rows: layout.rows.map(\.id), playhead: true)
        playback.observer.seek(to: playback.duration * 0.4)
        try await wait { abs(playback.observer.currentTime - playback.duration * 0.4) < 0.025 }
        geometry = try await settled(window, measurement, rows: layout.rows.map(\.id), playhead: true)
        let firstID = try XCTUnwrap(data.recipe.audioClips.first?.id), lastID = try XCTUnwrap(data.recipe.audioClips.last?.id)
        let viewport = try region("video.timeline.viewport", geometry), footer = try region("video.timeline.duration", geometry)
        let beforeLine = try region("video.playhead", geometry), tailBefore = try audioRow(lastID, geometry)
        XCTAssertLessThanOrEqual(tailBefore.intersection(viewport).height, 0)
        let native = try XCTUnwrap(scrollView(window)), document = try XCTUnwrap(native.documentView)
        let low = document.bounds.minY, high = max(low, document.bounds.maxY - native.contentView.bounds.height)
        // Pick the other end from the current top position, independent of NSView flipping.
        let target = abs(native.contentView.bounds.minY - low) < abs(native.contentView.bounds.minY - high) ? high : low
        native.contentView.scroll(to: NSPoint(x: native.contentView.bounds.minX, y: target))
        native.reflectScrolledClipView(native.contentView)
        let after = try await settled(window, measurement, rows: layout.rows.map(\.id), playhead: true, matching: { value in
            guard let tail = value.regions["video.timeline.row.audio." + lastID], let viewport = value.regions["video.timeline.viewport"] else { return false }
            return tail.intersection(viewport).height > 21
        })
        let tail = try audioRow(lastID, after), head = try audioRow(firstID, after)
        let afterViewport = try region("video.timeline.viewport", after), afterFooter = try region("video.timeline.duration", after)
        let afterLine = try region("video.playhead", after)
        XCTAssertEqual(tail.intersection(afterViewport).height, 22, accuracy: 0.1)
        XCTAssertLessThanOrEqual(head.intersection(afterViewport).height, 0)
        assertRect(afterFooter, footer)
        assertRect(afterViewport, viewport)
        XCTAssertEqual(afterLine.midX, beforeLine.midX, accuracy: 0.2)
        XCTAssertEqual(afterLine.height, layout.contentHeight - 4, accuracy: 0.1)
        XCTAssertGreaterThanOrEqual(afterLine.intersection(afterViewport).height, afterViewport.height - 4.1)
        XCTAssertEqual(afterLine.width, 2, accuracy: 0.1)
    }

    func testResizingKeepsTrackRowsAndPausedSeekPositionInsideTheTimelineBounds() async throws {
        let playback = try await actualPlayback(), data = timeline(audioCount: 2)
        let layout = VideoTimelineLayout(recipe: data.recipe, duration: playback.duration, clipDurations: [playback.duration], assets: data.assets)
        let measurement = TimelineMeasurements(), window = host(data, playback: playback.observer, measurement: measurement, duration: playback.duration)
        playback.observer.seek(to: playback.duration * 0.5)
        try await wait { abs(playback.observer.currentTime - playback.duration * 0.5) < 0.025 }
        for width in [320.0, 760.0, 460.0] {
            window.setContentSize(CGSize(width: width, height: 180))
            let geometry = try await settled(window, measurement, rows: layout.rows.map(\.id), playhead: true)
            let viewport = try region("video.timeline.viewport", geometry), footer = try region("video.timeline.duration", geometry)
            let first = try audioRow(data.recipe.audioClips[0].id, geometry), second = try audioRow(data.recipe.audioClips[1].id, geometry)
            let line = try region("video.playhead", geometry)
            XCTAssertEqual(first.height, 22, accuracy: 0.1); XCTAssertEqual(second.height, 22, accuracy: 0.1)
            XCTAssertFalse(first.intersects(second))
            let fraction = playback.observer.currentTime / playback.duration
            let expectedX = first.minX + VideoTimelineLayout.leading + (first.width - VideoTimelineLayout.leading) * fraction
            XCTAssertEqual(line.midX, expectedX, accuracy: 0.2)
            XCTAssertEqual(line.height, layout.contentHeight - 4, accuracy: 0.1)
            XCTAssertGreaterThanOrEqual(line.minX, first.minX + VideoTimelineLayout.leading - 1)
            XCTAssertLessThanOrEqual(line.maxX, first.maxX + 1)
            XCTAssertLessThanOrEqual(line.maxY, footer.minY)
            XCTAssertGreaterThan(line.intersection(viewport).height, 0)
            XCTAssertEqual(try region("test.timeline", geometry).height, 98, accuracy: 0.1)
            XCTAssertEqual(playback.player.rate, 0)
        }
    }

    private struct TimelineData {
        let recipe: VideoRecipe
        let assets: [MediaAsset]
    }
    private func timeline(audioCount: Int) -> TimelineData {
        let id = UUID().uuidString
        let asset = MediaAsset(id: id, kind: .audio, displayName: "同一份配乐.wav", relativePath: "originals/fixture.wav",
            sha256: String(repeating: "0", count: 64), byteCount: 100, duration: 2)
        let audio = (0..<audioCount).map { _ in VideoAudioClip(assetID: id, role: .music, start: 0.25, trimStart: 0.5, trimEnd: 1.5, volume: 0.25) }
        let recipe = VideoRecipe(clips: [VideoClip(assetID: "video-source", trimEnd: 2)], audioClips: audio)
        return TimelineData(recipe: recipe, assets: [asset])
    }
    private func host(_ data: TimelineData, playback: VideoPlaybackObserver, measurement: TimelineMeasurements, duration: Double = 2) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 460, height: 180), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.animationBehavior = .none
        window.contentViewController = NSHostingController(rootView: TimelineGeometryHost(recipe: data.recipe, assets: data.assets,
            duration: duration, playback: playback, measurement: measurement))
        window.setContentSize(CGSize(width: 460, height: 180)); window.orderBack(nil)
        addTeardownBlock { @MainActor in window.contentViewController = nil; window.orderOut(nil); window.close() }
        return window
    }
    private func settled(_ window: NSWindow, _ measurement: TimelineMeasurements, rows: [String], playhead: Bool = false,
                         matching: (TimelineGeometry) -> Bool = { _ in true }) async throws -> TimelineGeometry {
        var required = ["test.timeline", "video.timeline.viewport", "video.timeline.duration"] + rows.map { "video.timeline.row." + $0 }
        if playhead { required.append("video.playhead") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        var previous: TimelineGeometry?, stable = 0
        while ContinuousClock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let value = measurement.value, actual = window.contentView?.bounds.size ?? .zero
            let ready = actual.width > 0 && abs(value.size.width - actual.width) < 1 && abs(value.size.height - actual.height) < 1 &&
                required.allSatisfy { value.regions[$0] != nil } && matching(value)
            if ready, value == previous { stable += 1 } else { stable = 0 }
            if stable >= 2 { return value }
            previous = value; try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("Timeline geometry did not settle; expected \(required.count) regions, measured \(measurement.value.regions.count), size \(measurement.value.size)")
        throw MediaError.invalid("时间线几何测试未就绪。")
    }
    private func row(_ id: String, _ geometry: TimelineGeometry) throws -> CGRect { try region("video.timeline.row." + id, geometry) }
    private func audioRow(_ id: String, _ geometry: TimelineGeometry) throws -> CGRect { try row("audio." + id, geometry) }
    private func region(_ id: String, _ geometry: TimelineGeometry) throws -> CGRect { try XCTUnwrap(geometry.regions[id], id) }
    private func scrollView(_ window: NSWindow) -> NSScrollView? { window.contentView.flatMap { descendants($0).compactMap { $0 as? NSScrollView }.first } }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func assertRect(_ actual: CGRect, _ expected: CGRect, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.minX, expected.minX, accuracy: 0.1, file: file, line: line)
        XCTAssertEqual(actual.minY, expected.minY, accuracy: 0.1, file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: 0.1, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: 0.1, file: file, line: line)
    }
    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw MediaError.invalid("Timeline playback fixture deadline") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private struct PlaybackFixture {
        let player: AVPlayer
        let observer: VideoPlaybackObserver
        let duration: Double
    }
    private func actualPlayback() async throws -> PlaybackFixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-TimelineLayout-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("private.mp4"), writer = try AVAssetWriter(outputURL: source, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        writer.add(input); guard writer.startWriting() else { throw MediaError.disk }; writer.startSession(atSourceTime: .zero)
        for frame in 0..<40 {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !input.isReadyForMoreMediaData, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
            guard input.isReadyForMoreMediaData else { throw MediaError.disk }
            var raw: CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 48, kCVPixelFormatType_32BGRA, nil, &raw) == kCVReturnSuccess, let buffer = raw else { throw MediaError.disk }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let pixels = CVPixelBufferGetBaseAddress(buffer) { memset(pixels, 120, CVPixelBufferGetBytesPerRow(buffer) * 48) }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adapter.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 20)) else { throw MediaError.disk }
        }
        writer.endSession(atSourceTime: CMTime(value: 40, timescale: 20)); input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw MediaError.disk }
        let player = AVPlayer(url: source), observer = VideoPlaybackObserver(); observer.attach(player)
        addTeardownBlock { @MainActor in observer.attach(nil); player.pause(); try? FileManager.default.removeItem(at: directory) }
        try await wait { player.currentItem?.status == .readyToPlay && observer.duration > 0 }
        return PlaybackFixture(player: player, observer: observer, duration: observer.duration)
    }
}

private struct TimelineGeometry: Equatable {
    var size: CGSize = .zero
    var regions: [String: CGRect] = [:]
}
private struct TimelineGeometryKey: PreferenceKey {
    static var defaultValue = TimelineGeometry()
    static func reduce(value: inout TimelineGeometry, nextValue: () -> TimelineGeometry) {
        let next = nextValue()
        if next.size.width > 0, next.size.height > 0 { value.size = next.size }
        value.regions.merge(next.regions, uniquingKeysWith: { _, new in new })
    }
}
@MainActor
private final class TimelineMeasurements: ObservableObject {
    @Published var value = TimelineGeometry()
    private var generation = 0
    func schedule(_ next: TimelineGeometry) {
        guard next.size.width > 0, next.size.height > 0, !next.regions.isEmpty else { return }
        generation += 1; let current = generation
        Task { @MainActor [weak self] in
            guard let self, generation == current else { return }
            if value != next { value = next }
        }
    }
}
private struct TimelineGeometryHost: View {
    let recipe: VideoRecipe
    let assets: [MediaAsset]
    let duration: Double
    let playback: VideoPlaybackObserver
    @ObservedObject var measurement: TimelineMeasurements
    var body: some View {
        VideoTimelineStrip(recipe: recipe, duration: duration, clipDurations: [duration], playback: playback, assets: assets)
            .studioLayoutRegion("test.timeline")
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
            .overlayPreferenceValue(StudioLayoutRegionKey.self) { anchors in
                GeometryReader { geometry in
                    Color.clear.allowsHitTesting(false).preference(key: TimelineGeometryKey.self,
                        value: TimelineGeometry(size: geometry.size, regions: anchors.mapValues { geometry[$0] }))
                }
            }
            .onPreferenceChange(TimelineGeometryKey.self) { measurement.schedule($0) }
    }
}
