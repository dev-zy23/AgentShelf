import AppKit
import AVKit
import SwiftUI
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class VideoStudioLayoutTests: XCTestCase {
    private enum Scenario: String, CaseIterable { case empty, singleVideo, mixedMedia }
    private let compact = CGSize(width: 1080, height: 680)
    private let expanded = CGSize(width: 1440, height: 880)

    func testEmptySingleAndMixedVideoPagesReserveThePreviewBeforeTheParameterEditor() async throws {
        for scenario in Scenario.allCases {
            let fixture = try await fixture(scenario)
            let measurement = VideoStudioMeasurements()
            let window = host(fixture.workspace, scenario: scenario, measurement: measurement, size: compact)
            for size in [compact, expanded] {
                window.setContentSize(size)
                let geometry = try await settled(window, measurement, size: size)
                try assertLayout(geometry, scenario: scenario, size: size)
            }
            XCTAssertNil(fixture.workspace.error, scenario.rawValue)
            XCTAssertNil(fixture.workspace.video.error, scenario.rawValue)
        }
    }

    func testResizingTheSameMixedWorkspaceGrowsThePreviewAndRestoresTheCompactLayout() async throws {
        let fixture = try await fixture(.mixedMedia), measurement = VideoStudioMeasurements()
        let window = host(fixture.workspace, scenario: .mixedMedia, measurement: measurement, size: compact)
        let initial = try await settled(window, measurement, size: compact)
        try assertLayout(initial, scenario: .mixedMedia, size: compact)
        window.setContentSize(expanded)
        let larger = try await settled(window, measurement, size: expanded)
        try assertLayout(larger, scenario: .mixedMedia, size: expanded)
        let smallPreview = try XCTUnwrap(initial.regions["video.preview"])
        let largePreview = try XCTUnwrap(larger.regions["video.preview"])
        let availableHeightIncrease = larger.size.height - initial.size.height
        XCTAssertGreaterThan(availableHeightIncrease, 0, "AppKit must offer a larger visible content area for the expansion check")
        XCTAssertGreaterThan(largePreview.height - smallPreview.height, availableHeightIncrease * 0.6,
            "Most actual extra window height must be offered to the preview instead of a growing parameter form")
        XCTAssertGreaterThan(largePreview.height, 380,
            "The preview must use the large workspace rather than retain the former 380-point ceiling")
        window.setContentSize(compact)
        let restored = try await settled(window, measurement, size: compact)
        try assertLayout(restored, scenario: .mixedMedia, size: compact)
        let restoredPreview = try XCTUnwrap(restored.regions["video.preview"])
        XCTAssertEqual(restoredPreview.height, smallPreview.height, accuracy: 2)
        XCTAssertEqual(restoredPreview.width, smallPreview.width, accuracy: 2)
    }

    func testARealComposedMovieUsesTheWholePreviewRegionAtBothWindowSizes() async throws {
        let fixture = try await fixture(.singleVideo)
        let video = fixture.workspace.video
        video.recipe.width = 160; video.recipe.height = 120; video.recipe.frameRate = 20
        video.render(preview: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while (video.previewPreparing || !video.previewIsCurrent || video.player == nil), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(video.previewPreparing, "The private fixture preview must finish within its bounded wait")
        XCTAssertTrue(video.previewIsCurrent)
        XCTAssertNil(video.error)
        let player = try XCTUnwrap(video.player)
        let measurement = VideoStudioMeasurements()
        let window = host(fixture.workspace, scenario: .singleVideo, measurement: measurement, size: compact)
        for size in [compact, expanded, compact] {
            window.setContentSize(size)
            let geometry = try await settled(window, measurement, size: size)
            try assertLayout(geometry, scenario: .singleVideo, size: size)
            let preview = try XCTUnwrap(geometry.regions["video.preview"])
            let native = try XCTUnwrap(descendants(try XCTUnwrap(window.contentView)).compactMap { $0 as? AVPlayerView }.first)
            XCTAssertTrue(native.player === player)
            XCTAssertEqual(native.videoGravity, .resizeAspect)
            XCTAssertEqual(native.bounds.height, preview.height, accuracy: 2,
                "The native player must grow with its measured preview region")
            XCTAssertEqual(native.bounds.width, preview.width, accuracy: 2)
            if size == expanded { XCTAssertGreaterThan(native.bounds.height, 380) }
        }
        player.pause()
    }

    private func fixture(_ scenario: Scenario) async throws -> CreativeWorkspaceTestSupport.Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-VideoLayout-" + UUID().uuidString)
        let fixture = try CreativeWorkspaceTestSupport.fixture(in: directory)
        addTeardownBlock { @MainActor in
            fixture.workspace.stopExternalMonitoring()
            fixture.workspace.video.cancel()
            try? await fixture.workspace.prepareForTermination()
            try? FileManager.default.removeItem(at: directory)
        }
        // Start before mounting, so an on-appear restore cannot replace an already composed preview.
        await fixture.workspace.start()
        switch scenario {
        case .empty: await fixture.workspace.create()
        case .singleVideo:
            let movie = try await CreativeWorkspaceTestSupport.movie(in: directory)
            await fixture.workspace.importFiles([movie])
        case .mixedMedia:
            let first = try CreativeWorkspaceTestSupport.png(in: directory, name: "第一张图片", red: 0.8, blue: 0.1)
            let second = try CreativeWorkspaceTestSupport.png(in: directory, name: "第二张图片", red: 0.1, blue: 0.8)
            let movie = try await CreativeWorkspaceTestSupport.movie(in: directory)
            await fixture.workspace.importFiles([first, movie, second])
        }
        fixture.workspace.page = .video
        XCTAssertNil(fixture.workspace.error, scenario.rawValue)
        XCTAssertNotNil(fixture.workspace.current)
        if scenario == .empty { XCTAssertTrue(fixture.workspace.video.recipe.clips.isEmpty) }
        else {
            XCTAssertFalse(fixture.workspace.video.recipe.clips.isEmpty)
            // Compare the same ready state when resizing. Preparing a live
            // preview temporarily reserves a status row above the video.
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while (fixture.workspace.video.previewPreparing || !fixture.workspace.video.previewIsCurrent), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(fixture.workspace.video.previewIsCurrent)
            XCTAssertFalse(fixture.workspace.video.previewPreparing)
        }
        return fixture
    }

    private func host(_ workspace: CreativeWorkspaceModel, scenario: Scenario,
                      measurement: VideoStudioMeasurements, size: CGSize) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.animationBehavior = .none
        let content = HStack(spacing: 0) {
            Color.clear.frame(width: 215)
            VideoStudioGeometryHost(workspace: workspace, empty: scenario == .empty, measurement: measurement)
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        window.contentViewController = NSHostingController(rootView: content.environment(\.colorScheme, .light))
        window.setContentSize(size); window.orderBack(nil)
        addTeardownBlock { @MainActor in
            window.contentViewController = nil; window.orderOut(nil); window.close()
        }
        return window
    }

    private func settled(_ window: NSWindow, _ measurement: VideoStudioMeasurements, size: CGSize) async throws -> VideoStudioGeometry {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        var previous: VideoStudioGeometry?, stable = 0
        let required = ["video.workspace", "video.header", "video.page", "video.controls", "video.preview", "video.timeline", "video.tabs", "video.editor"]
        while ContinuousClock.now < deadline {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            let current = measurement.value
            // AppKit can constrain a requested 1440×880 window to the screen's
            // visible frame. Measure the allocated content viewport, while the
            // caller still requests both target sizes and checks real growth.
            let actual = window.contentView?.bounds.size ?? .zero
            let ready = actual.width > 215 && actual.height > 0 &&
                abs(current.size.width - (actual.width - 215)) < 1 && abs(current.size.height - actual.height) < 1 &&
                required.allSatisfy { current.regions[$0] != nil }
            if ready, current == previous { stable += 1 } else { stable = 0 }
            if stable >= 2 { return current }
            previous = current
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Video layout did not settle: requested \(Int(size.width))×\(Int(size.height)), actual content \(window.contentView?.bounds.size ?? .zero); got \(measurement.value)")
        throw MediaError.invalid("视频布局测试未取得稳定几何。")
    }

    private func assertLayout(_ geometry: VideoStudioGeometry, scenario: Scenario, size: CGSize,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let label = "\(scenario.rawValue), requested \(Int(size.width))×\(Int(size.height)); actual content \(Int(geometry.size.width + 215))×\(Int(geometry.size.height))"
        let regions = geometry.regions, pane = CGRect(origin: .zero, size: geometry.size)
        let workspace = try XCTUnwrap(regions["video.workspace"], label, file: file, line: line)
        let header = try XCTUnwrap(regions["video.header"], label, file: file, line: line)
        let page = try XCTUnwrap(regions["video.page"], label, file: file, line: line)
        let controls = try XCTUnwrap(regions["video.controls"], label, file: file, line: line)
        let preview = try XCTUnwrap(regions["video.preview"], label, file: file, line: line)
        let timeline = try XCTUnwrap(regions["video.timeline"], label, file: file, line: line)
        let tabs = try XCTUnwrap(regions["video.tabs"], label, file: file, line: line)
        let editor = try XCTUnwrap(regions["video.editor"], label, file: file, line: line)
        assertInside(workspace, pane, label, file: file, line: line)
        XCTAssertEqual(header.minX, workspace.minX, accuracy: 1, label, file: file, line: line)
        XCTAssertEqual(header.minY, workspace.minY, accuracy: 1, label, file: file, line: line)
        XCTAssertEqual(header.maxX, workspace.maxX, accuracy: 1, label, file: file, line: line)
        XCTAssertEqual(controls.minX, header.minX, accuracy: 1, label, file: file, line: line)
        XCTAssertLessThan(controls.maxX, header.maxX - 20, label, file: file, line: line)
        XCTAssertEqual(page.minY, header.maxY, accuracy: 1, label, file: file, line: line)
        XCTAssertEqual(page.maxY, workspace.maxY, accuracy: 1, label, file: file, line: line)
        for region in [preview, timeline, tabs, editor] {
            assertInside(region, page, label, file: file, line: line)
            XCTAssertEqual(region.minX, page.minX, accuracy: 1, label, file: file, line: line)
            XCTAssertEqual(region.maxX, page.maxX, accuracy: 1, label, file: file, line: line)
        }
        XCTAssertLessThanOrEqual(preview.minY - page.minY, 8, label, file: file, line: line)
        XCTAssertGreaterThan(preview.height, editor.height + 20, label, file: file, line: line)
        XCTAssertGreaterThanOrEqual(timeline.minY, preview.maxY, label, file: file, line: line)
        XCTAssertGreaterThanOrEqual(tabs.minY, timeline.maxY, label, file: file, line: line)
        XCTAssertGreaterThanOrEqual(editor.minY, tabs.maxY, label, file: file, line: line)
        XCTAssertEqual(timeline.height, 76, accuracy: 1, label, file: file, line: line)
        XCTAssertGreaterThanOrEqual(editor.height, 99, label, file: file, line: line)
        XCTAssertLessThanOrEqual(editor.height, 147, label, file: file, line: line)
        XCTAssertEqual(editor.maxY, page.maxY, accuracy: 1, label, file: file, line: line)
        if scenario == .empty {
            XCTAssertGreaterThanOrEqual(workspace.minY, 112, label, file: file, line: line)
        } else {
            let creativeHeader = try XCTUnwrap(regions["creative.header"], label, file: file, line: line)
            let creativePage = try XCTUnwrap(regions["creative.page"], label, file: file, line: line)
            XCTAssertEqual(creativeHeader.minX, 0, accuracy: 1, label, file: file, line: line)
            XCTAssertEqual(creativeHeader.minY, 0, accuracy: 1, label, file: file, line: line)
            XCTAssertEqual(creativePage.minY, creativeHeader.maxY, accuracy: 1, label, file: file, line: line)
            XCTAssertEqual(workspace.minY, creativePage.minY + 8, accuracy: 1, label, file: file, line: line)
            XCTAssertEqual(workspace.maxY, creativePage.maxY - 8, accuracy: 1, label, file: file, line: line)
        }
    }
    private func assertInside(_ rect: CGRect, _ viewport: CGRect, _ label: String, file: StaticString, line: UInt) {
        XCTAssertGreaterThan(rect.width, 0, label, file: file, line: line)
        XCTAssertGreaterThan(rect.height, 0, label, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minX, viewport.minX - 1, label, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minY, viewport.minY - 1, label, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxX, viewport.maxX + 1, label, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxY, viewport.maxY + 1, label, file: file, line: line)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}

private struct VideoStudioGeometry: Equatable {
    var size: CGSize = .zero
    var regions: [String: CGRect] = [:]
}
private struct VideoStudioGeometryKey: PreferenceKey {
    static var defaultValue = VideoStudioGeometry()
    static func reduce(value: inout VideoStudioGeometry, nextValue: () -> VideoStudioGeometry) {
        let next = nextValue()
        if next.size.width > 0, next.size.height > 0 { value.size = next.size }
        value.regions.merge(next.regions, uniquingKeysWith: { _, new in new })
    }
}
@MainActor
private final class VideoStudioMeasurements: ObservableObject {
    @Published var value = VideoStudioGeometry()
    private var generation = 0
    func schedule(_ next: VideoStudioGeometry) {
        guard next.size.width > 0, next.size.height > 0, !next.regions.isEmpty else { return }
        generation += 1
        let current = generation
        Task { @MainActor [weak self] in
            guard let self, current == generation else { return }
            if value != next { value = next }
        }
    }
}
private struct VideoStudioGeometryHost: View {
    let workspace: CreativeWorkspaceModel
    let empty: Bool
    @ObservedObject var measurement: VideoStudioMeasurements
    var body: some View {
        Group {
            if empty {
                // The real creative empty page deliberately does not mount a video editor.
                // Exercise the editor's empty branch directly while reserving a conservative
                // creative header budget, in addition to the actual 215-point app sidebar.
                VStack(spacing: 0) {
                    Color.clear.frame(height: 112)
                    VideoStudioView(model: workspace.video, embedded: true, assetIDs: [], subtitleTools: workspace.subtitleTools)
                }
            } else { CreativeWorkspaceView(model: workspace) }
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .overlayPreferenceValue(StudioLayoutRegionKey.self) { anchors in
            GeometryReader { geometry in
                Color.clear.allowsHitTesting(false).preference(key: VideoStudioGeometryKey.self,
                    value: VideoStudioGeometry(size: geometry.size, regions: anchors.mapValues { geometry[$0] }))
            }
        }
        .onPreferenceChange(VideoStudioGeometryKey.self) { measurement.schedule($0) }
    }
}
