import AppKit
import AVFoundation
import AVKit
import SwiftUI

/// Use AVKit's Objective-C player class directly, avoiding the SwiftUI
/// VideoPlayer overlay's superclass metadata dependency in packaged apps.
@MainActor
struct NativeVideoPlayer: NSViewRepresentable {
    var player: AVPlayer?

    func makeNSView(context: Context) -> AVKit.AVPlayerView {
        let view = AVKit.AVPlayerView(frame: .zero)
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }

    func updateNSView(_ view: AVKit.AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AVKit.AVPlayerView, context: Context) -> CGSize? {
        // The containing editor/phone mockup owns its bounds. A movie's natural
        // dimensions must not force a larger native split-view minimum width.
        CGSize(width: max(0, proposal.width ?? 320), height: max(0, proposal.height ?? 180))
    }

    static func dismantleNSView(_ view: AVKit.AVPlayerView, coordinator: ()) {
        // Playback ownership belongs to the studio model; detach this surface
        // without stopping a shared player displayed by another surface.
        view.player = nil
    }
}
