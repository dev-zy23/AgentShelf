import AppKit
import AVFoundation
import AVKit
import QuartzCore
import SwiftUI
import AgentShelfMedia

/// Use AVKit's Objective-C player class directly, avoiding the SwiftUI
/// VideoPlayer overlay's superclass metadata dependency in packaged apps.
@MainActor
struct NativeVideoPlayer: NSViewRepresentable {
    var player: AVPlayer?
    var preview: VideoPreviewComposition? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVKit.AVPlayerView {
        let view = CaptionPlayerView(frame: .zero)
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.player = player
        view.layoutChanged = { [weak view, weak coordinator = context.coordinator] in
            guard let view else { return }; coordinator?.refresh(view)
        }
        context.coordinator.update(view, preview: preview)
        return view
    }

    func updateNSView(_ view: AVKit.AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
        context.coordinator.update(view, preview: preview)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AVKit.AVPlayerView, context: Context) -> CGSize? {
        // The containing editor/phone mockup owns its bounds. A movie's natural
        // dimensions must not force a larger native split-view minimum width.
        CGSize(width: max(0, proposal.width ?? 320), height: max(0, proposal.height ?? 180))
    }

    static func dismantleNSView(_ view: AVKit.AVPlayerView, coordinator: Coordinator) {
        // Playback ownership belongs to the studio model; detach this surface
        // without stopping a shared player displayed by another surface.
        coordinator.invalidate()
        (view as? CaptionPlayerView)?.layoutChanged = nil
        view.player = nil
    }

    @MainActor
    final class Coordinator: NSObject {
        private weak var view: AVKit.AVPlayerView?
        private weak var observedPlayer: AVPlayer?
        private weak var observedItem: AVPlayerItem?
        private var preview: VideoPreviewComposition?
        private var observations: [NSKeyValueObservation] = []
        private var itemObservations: [NSKeyValueObservation] = []
        private let itemNotifications = CaptionNotificationLifetime()
        private var overlay: CaptionOverlayView?
        private var clock: AVSynchronizedLayer?
        private var captionID: UUID?
        private var refreshing = false

        func update(_ view: AVKit.AVPlayerView, preview: VideoPreviewComposition?) {
            guard let preview else { invalidate(); return }
            if self.view !== view || observedPlayer !== view.player {
                invalidate(); self.view = view; observedPlayer = view.player
                observations = [
                    view.observe(\.videoBounds, options: [.initial, .new]) { [weak self, weak view] _, _ in self?.requestRefresh(view) },
                    view.observe(\.isReadyForDisplay, options: [.new]) { [weak self, weak view] _, _ in self?.requestRefresh(view) }
                ]
                if let player = view.player {
                    observations.append(player.observe(\.currentItem, options: [.initial, .new]) { [weak self, weak view] _, _ in self?.requestRefresh(view) })
                }
            }
            self.preview = preview
            refresh(view)
        }
        private nonisolated func requestRefresh(_ view: AVKit.AVPlayerView?) {
            Task { @MainActor [weak self, weak view] in
                guard let self, let view else { return }; self.refresh(view)
            }
        }
        func refresh(_ view: AVKit.AVPlayerView) {
            guard self.view === view, !refreshing else { return }
            refreshing = true; defer { refreshing = false }
            observeItem(view.player?.currentItem, view: view)
            guard let preview, let item = view.player?.currentItem,
                  item.asset === preview.asset, preview.videoComposition.animationTool == nil,
                  item.videoComposition?.animationTool == nil,
                  preview.canvasSize.width.isFinite, preview.canvasSize.height.isFinite,
                  preview.canvasSize.width > 0, preview.canvasSize.height > 0,
                  let parent = view.contentOverlayView else { removeOverlay(); return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            if overlay?.superview !== parent || clock?.playerItem !== item {
                removeOverlay()
                let overlay = CaptionOverlayView(frame: .zero)
                overlay.identifier = NSUserInterfaceItemIdentifier("agentshelf.video.captions")
                overlay.wantsLayer = true; overlay.layer?.name = "agentshelf.video.captions.overlay"
                overlay.layer?.masksToBounds = true
                let clock = AVSynchronizedLayer(playerItem: item)
                clock.name = "agentshelf.video.captions.clock"; clock.isGeometryFlipped = false
                overlay.layer?.addSublayer(clock); parent.addSubview(overlay)
                self.overlay = overlay; self.clock = clock
            }
            guard let overlay, let clock else { return }
            if captionID != preview.id {
                clock.sublayers?.forEach { $0.removeFromSuperlayer() }
                for caption in preview.captions { clock.addSublayer(caption.makeLayer()) }
                captionID = preview.id
            }
            // videoBounds includes letterboxing and is expressed in AVPlayerView
            // coordinates. The overlay may use a different/flipped coordinate system.
            let frame = parent.convert(view.videoBounds, from: view)
            guard frame.origin.x.isFinite, frame.origin.y.isFinite, frame.width.isFinite, frame.height.isFinite,
                  frame.width > 0, frame.height > 0 else { overlay.isHidden = true; return }
            overlay.frame = frame; overlay.isHidden = false
            let canvas = preview.canvasSize
            let scale = min(overlay.bounds.width / canvas.width, overlay.bounds.height / canvas.height)
            clock.bounds = CGRect(origin: .zero, size: canvas); clock.anchorPoint = .zero
            clock.position = CGPoint(x: (overlay.bounds.width - canvas.width * scale) / 2,
                                     y: (overlay.bounds.height - canvas.height * scale) / 2)
            clock.transform = CATransform3DMakeScale(scale, scale, 1)
            overlay.needsDisplay = true
        }
        private func observeItem(_ item: AVPlayerItem?, view: AVKit.AVPlayerView) {
            guard observedItem !== item else { return }
            itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
            itemNotifications.clear()
            observedItem = item
            guard let item else { return }
            itemObservations = [
                item.observe(\.status, options: [.new]) { [weak self, weak view] _, _ in self?.requestRefresh(view) },
                item.observe(\.presentationSize, options: [.new]) { [weak self, weak view] _, _ in self?.requestRefresh(view) },
                item.observe(\.videoComposition, options: [.new]) { [weak self, weak view] _, _ in self?.requestRefresh(view) }
            ]
            for name in [Notification.Name.AVPlayerItemTimeJumped, .AVPlayerItemDidPlayToEndTime] {
                itemNotifications.tokens.append(NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self, weak view] _ in self?.requestRefresh(view) })
            }
        }
        private func removeOverlay() {
            clock?.playerItem = nil; clock?.removeAllAnimations(); clock?.removeFromSuperlayer()
            overlay?.removeFromSuperview(); overlay = nil; clock = nil; captionID = nil
        }
        func invalidate() {
            observations.forEach { $0.invalidate() }; observations.removeAll()
            itemObservations.forEach { $0.invalidate() }; itemObservations.removeAll()
            itemNotifications.clear()
            removeOverlay(); view = nil; observedPlayer = nil; observedItem = nil; preview = nil
        }
    }
}

private final class CaptionNotificationLifetime {
    var tokens: [NSObjectProtocol] = []
    func clear() { tokens.forEach { NotificationCenter.default.removeObserver($0) }; tokens.removeAll() }
    deinit { clear() }
}

@MainActor
private final class CaptionPlayerView: AVKit.AVPlayerView {
    var layoutChanged: (() -> Void)?
    override func layout() { super.layout(); layoutChanged?() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); layoutChanged?() }
}

/// An unflipped, noninteractive canvas keeps shared export coordinates bottom-left.
@MainActor
private final class CaptionOverlayView: NSView {
    override var isFlipped: Bool { false }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
