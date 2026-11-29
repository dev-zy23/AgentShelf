import AppKit
import XCTest
import SwiftUI
import WebKit
@testable import AgentShelfApp

@MainActor
final class WebsiteFullscreenControllerTests: XCTestCase {
    private func window() -> FullscreenWindowStub {
        _ = NSApplication.shared
        let window = FullscreenWindowStub(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func post(_ name: NSNotification.Name, _ window: NSWindow) { NotificationCenter.default.post(name: name, object: window) }

    func testOwnNativeTransitionRejectsDuplicateToggleAndRestoresOnExit() {
        let window = window(), controller = WebsiteFullscreenController()
        controller.attach(window)
        controller.enter()
        XCTAssertTrue(controller.isPresented)
        XCTAssertTrue(controller.isTransitioning)
        XCTAssertEqual(window.toggleCount, 1)
        controller.toggle()
        XCTAssertEqual(window.toggleCount, 1)
        post(NSWindow.willEnterFullScreenNotification, window)
        window.simulatedStyle.insert(.fullScreen)
        post(NSWindow.didEnterFullScreenNotification, window)
        XCTAssertFalse(controller.isTransitioning)
        controller.exit()
        XCTAssertEqual(window.toggleCount, 2)
        XCTAssertTrue(controller.isTransitioning)
        post(NSWindow.willExitFullScreenNotification, window)
        window.simulatedStyle.remove(.fullScreen)
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertFalse(controller.isPresented)
        XCTAssertFalse(controller.isTransitioning)
    }

    func testAlreadyNativeFullscreenKeepsNativeSpaceWhenLeavingCanvas() {
        let window = window(), controller = WebsiteFullscreenController()
        window.simulatedStyle.insert(.fullScreen)
        controller.attach(window)
        controller.enter()
        XCTAssertTrue(controller.isPresented)
        XCTAssertFalse(controller.isTransitioning)
        XCTAssertEqual(window.toggleCount, 0)
        controller.exit()
        XCTAssertFalse(controller.isPresented)
        XCTAssertTrue(window.styleMask.contains(.fullScreen))
        XCTAssertEqual(window.toggleCount, 0)
    }

    func testNotificationsAreWindowScopedAndExternalExitAndCloseResetPresentation() {
        let window = window(), other = self.window(), controller = WebsiteFullscreenController()
        window.simulatedStyle.insert(.fullScreen)
        controller.attach(window)
        controller.enter()
        post(NSWindow.didExitFullScreenNotification, other)
        XCTAssertTrue(controller.isPresented)
        post(NSWindow.didExitFullScreenNotification, window)
        XCTAssertFalse(controller.isPresented)
        controller.enter()
        XCTAssertTrue(controller.isPresented)
        post(NSWindow.willCloseNotification, window)
        XCTAssertFalse(controller.isPresented)
        XCTAssertNil(controller.window)
        controller.attach(other)
        post(NSWindow.willEnterFullScreenNotification, window)
        XCTAssertFalse(controller.isTransitioning, "Detached window notifications must not change the new window")
    }

    func testGuardPreservesOriginalDelegateAndRecoversFromNativeFailures() {
        let window = window(), controller = WebsiteFullscreenController(), original = FullscreenDelegateSpy()
        window.delegate = original
        AppCoordinator.shared.protectMainWindow(window, fullscreen: controller)
        let guardDelegate = window.delegate
        AppCoordinator.shared.protectMainWindow(window, fullscreen: controller)
        XCTAssertTrue(window.delegate === guardDelegate)
        controller.enter()
        window.delegate?.windowDidFailToEnterFullScreen?(window)
        XCTAssertFalse(controller.isPresented)
        XCTAssertFalse(controller.isTransitioning)
        XCTAssertNotNil(controller.errorMessage)
        XCTAssertEqual(original.failedEntries, 1)
        controller.enter()
        window.simulatedStyle.insert(.fullScreen)
        post(NSWindow.didEnterFullScreenNotification, window)
        controller.exit()
        window.delegate?.windowDidFailToExitFullScreen?(window)
        XCTAssertTrue(controller.isPresented)
        XCTAssertFalse(controller.isTransitioning)
        XCTAssertEqual(original.failedExits, 1)
        controller.exit()
        XCTAssertEqual(window.toggleCount, 4, "An exit failure must permit a later retry")
    }

    func testNativeSplitSidebarsCollapseAndRestoreWithoutReplacingWebView() {
        let window = window(), controller = WebsiteFullscreenController()
        let split = NSSplitViewController()
        split.splitView.isVertical = true
        let first = NSSplitViewItem(sidebarWithViewController: NSViewController())
        let second = NSSplitViewItem(viewController: NSViewController())
        first.viewController.view = NSView(); second.viewController.view = NSView()
        let detail = NSViewController(), webView = WKWebView()
        detail.view = webView
        split.addSplitViewItem(first); split.addSplitViewItem(second); split.addSplitViewItem(NSSplitViewItem(viewController: detail))
        window.contentViewController = split
        window.simulatedStyle.insert(.fullScreen)
        let firstCollapsed = first.isCollapsed, secondCollapsed = second.isCollapsed
        let secondCouldCollapse = second.canCollapse
        controller.attach(window); controller.enter()
        XCTAssertTrue(first.isCollapsed)
        XCTAssertTrue(second.isCollapsed)
        XCTAssertTrue(split.splitViewItems.last?.viewController.view === webView)
        second.isCollapsed = false
        post(NSWindow.didUpdateNotification, window)
        XCTAssertTrue(second.isCollapsed, "A native layout update must not reopen a source sidebar")
        controller.exit()
        XCTAssertEqual(first.isCollapsed, firstCollapsed)
        XCTAssertEqual(second.isCollapsed, secondCollapsed)
        XCTAssertEqual(second.canCollapse, secondCouldCollapse)
        XCTAssertTrue(detail.view === webView)
    }

    func testLateExitFailureAfterSuccessfulExitDoesNotReportAnError() {
        let window = window(), controller = WebsiteFullscreenController()
        controller.attach(window); controller.enter()
        window.simulatedStyle.insert(.fullScreen)
        post(NSWindow.didEnterFullScreenNotification, window)
        controller.exit()
        window.simulatedStyle.remove(.fullScreen)
        post(NSWindow.didExitFullScreenNotification, window)
        controller.nativeExitFailed(window)
        XCTAssertNil(controller.errorMessage)
        XCTAssertFalse(controller.isPresented)
        XCTAssertFalse(controller.isTransitioning)
    }

    func testEscapeIsConsumedOnceForPresentedWindowAndLeavesModifiedEventsAlone() throws {
        let window = window(), controller = WebsiteFullscreenController()
        window.simulatedStyle.insert(.fullScreen)
        controller.attach(window); controller.enter()
        let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(escape.window === window)
        XCTAssertNil(controller.handleEscape(escape))
        XCTAssertFalse(controller.isPresented)
        XCTAssertTrue(window.styleMask.contains(.fullScreen), "Escape must preserve native full screen which the user entered earlier")
        XCTAssertTrue(controller.handleEscape(escape) === escape)
        controller.enter()
        let modified = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        XCTAssertTrue(controller.handleEscape(modified) === modified)
        XCTAssertTrue(controller.isPresented)
    }

    func testSwiftUIThreeColumnHostCollapsesActualNavigationSplit() async throws {
        let window = window(), controller = WebsiteFullscreenController(), webView = WKWebView()
        window.setContentSize(NSSize(width: 1440, height: 900))
        let host = NSHostingController(rootView: NavigationSplitView {
            Text("第一栏").navigationSplitViewColumnWidth(220)
        } content: {
            Text("第二栏").navigationSplitViewColumnWidth(300)
        } detail: {
            FullscreenWebViewFixture(webView: webView)
        })
        window.contentViewController = host
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 50_000_000)
        window.contentView?.layoutSubtreeIfNeeded()
        var splits: [NSSplitView] = []
        func visit(_ view: NSView) {
            if let split = view as? NSSplitView { splits.append(split) }
            for child in view.subviews { visit(child) }
        }
        if let view = window.contentView { visit(view) }
        let native = splits.compactMap { $0.delegate as? NSSplitViewController }.first { $0.splitViewItems.count == 3 }
        let navigation = try XCTUnwrap(native, "Expected an actual native three-column SwiftUI split; delegates: \(splits.map { String(describing: type(of: $0.delegate)) })")
        window.simulatedStyle.insert(.fullScreen)
        controller.attach(window); controller.enter()
        XCTAssertTrue(navigation.splitViewItems[0].isCollapsed)
        XCTAssertTrue(navigation.splitViewItems[1].isCollapsed)
        XCTAssertFalse(navigation.splitViewItems[2].isCollapsed)
        window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(navigation.splitViewItems[2].viewController.view.frame.width,
            navigation.splitView.bounds.width * 0.95, "The web pane must actually receive the sidebar space")
        controller.exit()
        XCTAssertFalse(navigation.splitViewItems[0].isCollapsed)
        XCTAssertFalse(navigation.splitViewItems[1].isCollapsed)
    }
}

@MainActor
private struct FullscreenWebViewFixture: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

@MainActor
private final class FullscreenWindowStub: NSWindow {
    var toggleCount = 0
    var simulatedStyle: NSWindow.StyleMask = [.titled, .closable, .resizable]
    override var styleMask: NSWindow.StyleMask {
        get { simulatedStyle }
        set { simulatedStyle = newValue }
    }
    override func toggleFullScreen(_ sender: Any?) { toggleCount += 1 }
}

@MainActor
private final class FullscreenDelegateSpy: NSObject, NSWindowDelegate {
    var failedEntries = 0
    var failedExits = 0
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { failedEntries += 1 }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { failedExits += 1 }
}
