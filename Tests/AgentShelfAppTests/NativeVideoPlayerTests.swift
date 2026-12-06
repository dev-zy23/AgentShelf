import AppKit
import AVFoundation
import AVKit
import SwiftUI
import XCTest
@testable import AgentShelfApp

@MainActor
final class NativeVideoPlayerTests: XCTestCase {
    private func host(_ state: NativePlayerTestState) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.animationBehavior = .none
        window.contentViewController = NSHostingController(rootView: NativePlayerTestHost(state: state).frame(width: 640, height: 360))
        window.setContentSize(NSSize(width: 640, height: 360))
        window.orderFront(nil); window.contentView?.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in
            state.player?.pause(); window.contentViewController = nil; window.orderOut(nil); window.close()
        }
        return window
    }
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func settle(_ condition: () -> Bool, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertTrue(condition(), "The real native player did not become ready")
    }

    func testHostedObjectiveCPlayerDisplaysALocalMovieWithFloatingControlsInsideItsBounds() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-NativePlayer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let movie = try await CreativeWorkspaceTestSupport.movie(in: directory)
        let player = AVPlayer(url: movie), state = NativePlayerTestState(player: player), window = host(state)
        let root = try XCTUnwrap(window.contentView)
        try await settle { self.descendants(root).contains { $0 is AVKit.AVPlayerView } }
        let native = try XCTUnwrap(descendants(root).compactMap { $0 as? AVKit.AVPlayerView }.first)
        XCTAssertTrue(native.player === player)
        XCTAssertEqual(native.controlsStyle, .floating)
        XCTAssertEqual(native.videoGravity, .resizeAspect)
        XCTAssertGreaterThan(native.bounds.width, 0)
        XCTAssertGreaterThan(native.bounds.height, 0)
        player.play()
        try await settle { native.isReadyForDisplay && native.videoBounds.width > 0 && native.videoBounds.height > 0 }
        player.pause()
        let rendered = native.convert(native.bounds, to: root)
        XCTAssertGreaterThan(rendered.width, 0); XCTAssertGreaterThan(rendered.height, 0)
        XCTAssertGreaterThanOrEqual(rendered.minX, -1); XCTAssertLessThanOrEqual(rendered.maxX, root.bounds.maxX + 1)
        XCTAssertGreaterThanOrEqual(rendered.minY, -1); XCTAssertLessThanOrEqual(rendered.maxY, root.bounds.maxY + 1)
    }

    func testUpdatingAndRemovingThePlayerKeepsTheSameNativeView() async throws {
        let first = AVPlayer(), second = AVPlayer(), state = NativePlayerTestState(player: first), window = host(state)
        let root = try XCTUnwrap(window.contentView)
        try await settle { self.descendants(root).contains { $0 is AVKit.AVPlayerView } }
        let native = try XCTUnwrap(descendants(root).compactMap { $0 as? AVKit.AVPlayerView }.first)
        state.player = second
        try await settle { native.player === second }
        XCTAssertTrue(descendants(root).compactMap { $0 as? AVKit.AVPlayerView }.first === native)
        state.player = nil
        try await settle { native.player == nil }
        XCTAssertTrue(descendants(root).compactMap { $0 as? AVKit.AVPlayerView }.first === native)
    }
}

@MainActor
private final class NativePlayerTestState: ObservableObject {
    @Published var player: AVPlayer?
    init(player: AVPlayer?) { self.player = player }
}
private struct NativePlayerTestHost: View {
    @ObservedObject var state: NativePlayerTestState
    var body: some View { NativeVideoPlayer(player: state.player).frame(maxWidth: .infinity, maxHeight: .infinity) }
}
