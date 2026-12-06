// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI
import AVKit
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

/// These windows are actually ordered behind other apps: hidden hosting views
/// do not execute the same AppKit/SwiftUI sizing pass as an onscreen window.
@MainActor
final class PublicationPhoneLayoutTests: XCTestCase {
    private final class Measurements { var frames: [PublicationPhoneRegion: CGRect] = [:] }

    func testPhoneKeepsPortraitRatioAndVisibleChromeInWideShortAndNarrowWindows() async throws {
        for size in [CGSize(width: 300, height: 640), CGSize(width: 620, height: 340),
                     CGSize(width: 320, height: 920), CGSize(width: 420, height: 540)] {
            let measurements = Measurements()
            let draft = PublicationDraft(title: "自然光里的日常", body: "这段中文正文应保留在手机内容区。\n第二行也不挤出外壳。")
            let root = PublicationPhonePanel(draft: draft, urls: [:], mode: .constant(.feed), selectedImage: .constant(0),
                                            onLayout: { measurements.frames = $0 })
            let (window, _) = try await show(root, size: size)
            defer { window.orderOut(nil); window.close() }
            try assertPhone(measurements.frames, window: window)
            let body = try XCTUnwrap(measurements.frames[.bodyText])
            let content = try XCTUnwrap(measurements.frames[.contentViewport])
            XCTAssertGreaterThan(body.intersection(content).height, 1, "The actual rendered caption must be reachable in the viewport")
        }
    }

    func testDouyinFeedCaptionStaysInsideThePhoneForBothImageAndVideo() async throws {
        for format in PublicationFormat.allCases {
            let measurements = Measurements()
            let draft = PublicationDraft(platform: .douyin, format: format, title: "竖屏标题",
                                         body: "用真实文字检查缩放\n这不是宽屏卡片", topics: ["生活"])
            let root = PublicationPhonePanel(draft: draft, urls: [:], mode: .constant(.feed), selectedImage: .constant(0),
                                            onLayout: { measurements.frames = $0 })
            let (window, _) = try await show(root, size: CGSize(width: 650, height: 350))
            defer { window.orderOut(nil); window.close() }
            try assertPhone(measurements.frames, window: window)
            let body = try XCTUnwrap(measurements.frames[.bodyText])
            let content = try XCTUnwrap(measurements.frames[.contentViewport])
            assertInside(body, content, "Feed caption must not be clipped by the bottom navigation")
            if format == .videoPost {
                let video = try XCTUnwrap(measurements.frames[.video])
                XCTAssertEqual(video.width / video.height, 9 / 16, accuracy: 0.002)
            }
        }
    }

    func testStudioAt850ContentWidthKeepsPhoneControlsAndNativeEditorInside1080Window() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfPhoneLayout-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = MediaLibrary(directory: directory.appendingPathComponent("library"), cacheDirectory: directory.appendingPathComponent("cache"))
        let model = PublicationStudioModel(library: library, store: PublicationStore(directory: directory.appendingPathComponent("drafts")))
        _ = try await model.create(title: "Phone layout title", body: "保持原生编辑器可见")
        let measurements = Measurements()
        let root = HStack(spacing: 0) {
            Text("创作项目").frame(width: 230)
            PublicationStudioView(model: model, managesDraftSelection: false, phoneLayoutObserver: { measurements.frames = $0 })
        }
        let (window, hosting) = try await show(root, size: CGSize(width: 1080, height: 680))
        defer { window.orderOut(nil); window.close() }
        try assertPhone(measurements.frames, window: window)
        let viewport = CGRect(origin: .zero, size: try XCTUnwrap(window.contentView).bounds.size)
        let title = try XCTUnwrap(descendants(hosting).compactMap { $0 as? NSTextField }.first { $0.stringValue == "Phone layout title" })
        assertInside(title.convert(title.bounds, to: nil), viewport, "Native title editor should not be pushed offscreen")
        let picker = try XCTUnwrap(descendants(hosting).compactMap { $0 as? NSSegmentedControl }.first { $0.segmentCount == 2 })
        assertInside(picker.convert(picker.bounds, to: nil), viewport, "Preview position picker should stay outside the scaled phone")
        try await model.prepareForTermination()
    }

    func testRealNativeVideoPlayerRetainsAspectFitWhenPhoneContainerResizes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfPhoneVideo-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let videoURL = try await movie(in: folder)
        let id = UUID().uuidString, measurements = Measurements()
        let draft = PublicationDraft(platform: .douyin, format: .videoPost, title: "横向原视频", body: "保留视频比例", videoArtifactID: id)
        let root = PublicationPhonePanel(draft: draft, urls: [id: videoURL], mode: .constant(.feed), selectedImage: .constant(0),
                                        onLayout: { measurements.frames = $0 })
        let (window, hosting) = try await show(root, size: CGSize(width: 360, height: 700))
        defer { window.orderOut(nil); window.close() }
        for size in [CGSize(width: 360, height: 700), CGSize(width: 610, height: 350)] {
            window.setContentSize(size)
            try await settle(window)
            try assertPhone(measurements.frames, window: window)
            let video = try XCTUnwrap(measurements.frames[.video])
            XCTAssertEqual(video.width / video.height, 9 / 16, accuracy: 0.002)
            let players = descendants(hosting).compactMap { $0 as? AVPlayerView }
            XCTAssertFalse(players.isEmpty, "The actual native player must be mounted")
            for player in players { XCTAssertEqual(player.videoGravity, .resizeAspect, "A landscape source must letterbox, never stretch") }
        }
    }

    private func show<Content: View>(_ root: Content, size: CGSize) async throws -> (NSWindow, NSView) {
        _ = NSApplication.shared
        let previous = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        defer { NSApp.setActivationPolicy(previous) }
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.animationBehavior = .none
        let hosting = NSHostingController(rootView: root.environment(\.colorScheme, .light))
        window.contentViewController = hosting; window.setContentSize(size); window.orderBack(nil)
        try await settle(window)
        XCTAssertTrue(window.isVisible)
        return (window, hosting.view)
    }
    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<12 {
            window.contentView?.layoutSubtreeIfNeeded(); window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    private func assertPhone(_ frames: [PublicationPhoneRegion: CGRect], window: NSWindow,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let native = try XCTUnwrap(window.contentView, file: file, line: line)
        let visible = CGRect(origin: .zero, size: native.bounds.size)
        let available = try XCTUnwrap(frames[.availableCanvas], file: file, line: line)
        let canvas = try XCTUnwrap(frames[.canvas], file: file, line: line)
        XCTAssertEqual(canvas.width / canvas.height, 393 / 852, accuracy: 0.001, file: file, line: line)
        assertInside(canvas, available, "Fixed portrait canvas must fit its actual viewport", file: file, line: line)
        assertInside(canvas, visible, "Phone must fit the native window", file: file, line: line)
        XCTAssertTrue(abs(canvas.width - available.width) < 1 || abs(canvas.height - available.height) < 1,
                      "Use available width or height without distorting the other dimension", file: file, line: line)
        for region in [PublicationPhoneRegion.status, .pageHeader, .contentViewport, .footer] {
            assertInside(try XCTUnwrap(frames[region], file: file, line: line), canvas, "Phone region \(region)", file: file, line: line)
        }
        assertInside(try XCTUnwrap(frames[.controls], file: file, line: line), visible, "Unscaled preview controls", file: file, line: line)
    }
    private func assertInside(_ rect: CGRect, _ viewport: CGRect, _ message: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThan(rect.width, 0, message, file: file, line: line)
        XCTAssertGreaterThan(rect.height, 0, message, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minX, viewport.minX - 1, message, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minY, viewport.minY - 1, message, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxX, viewport.maxX + 1, message, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxY, viewport.maxY + 1, message, file: file, line: line)
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func movie(in folder: URL) async throws -> URL {
        let url = folder.appendingPathComponent("landscape.mov"), writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 96, AVVideoHeightKey: 48])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 96, kCVPixelBufferHeightKey as String: 48
        ])
        writer.add(input); XCTAssertTrue(writer.startWriting()); writer.startSession(atSourceTime: .zero)
        for index in 0..<3 {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 96, 48, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
            let pixel = try XCTUnwrap(buffer); CVPixelBufferLockBaseAddress(pixel, [])
            memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)), 90, CVPixelBufferGetDataSize(pixel))
            CVPixelBufferUnlockBaseAddress(pixel, [])
            XCTAssertTrue(adaptor.append(pixel, withPresentationTime: CMTime(value: Int64(index), timescale: 20)))
        }
        input.markAsFinished(); await writer.finishWriting(); XCTAssertEqual(writer.status, .completed)
        return url
    }
}
