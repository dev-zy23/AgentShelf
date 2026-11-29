import AppKit
import SwiftUI
import XCTest
import AgentShelfCore
import AgentShelfGitHub
import AgentShelfWebsite
@testable import AgentShelfApp

/// A hidden hosting view does not run the AppKit sizing pass which exposed this
/// regression. These isolated windows are ordered behind the user's windows,
/// without activating the test process, and closed immediately after measuring.
@MainActor
final class MainViewLayoutTests: XCTestCase {
    private enum Scenario: String {
        case githubCandidate, folderCandidate, emptyNotes
    }

    func testUnstartedGitHubCandidateKeepsSidebarAndSourceControlsInsideWindow() async throws {
        try await verify(.githubCandidate)
    }

    func testUnstartedFolderCandidateKeepsSidebarAndSourceControlsInsideWindow() async throws {
        try await verify(.folderCandidate)
    }

    func testEmptyNotesDirectoryKeepsSidebarAndSearchInsideWindow() async throws {
        try await verify(.emptyNotes)
    }

    private func verify(_ scenario: Scenario) async throws {
        _ = NSApplication.shared
        let previousPolicy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        defer { NSApp.setActivationPolicy(previousPolicy) }

        for requested in [NSSize(width: 1080, height: 680), NSSize(width: 1440, height: 880)] {
            let label = "\(scenario.rawValue) at \(Int(requested.width))×\(Int(requested.height))"
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfLayoutTests-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let suite = "AgentShelfLayoutTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(try JSONEncoder().encode(GitHubBinding(id: 42, login: "layout-test")), forKey: "github.binding.v1")
            defaults.set(try JSONSerialization.data(withJSONObject: ["repository": "layout/site", "branch": "main"]),
                forKey: "github.selection.v1.42")
            defaults.set(scenario == .folderCandidate ? "folder" : "github", forKey: "website.sourceChoice")
            defaults.set(directory.appendingPathComponent("selected-but-not-read").path, forKey: "website.folderPath")
            let browser = GitHubBrowserModel(service: GitHubService(cacheDirectory: directory.appendingPathComponent("cache"),
                executableURL: directory.appendingPathComponent("missing-gh")), defaults: defaults,
                openURL: { _ in XCTFail("Layout must not start authorization") })
            let editor = WebsiteEditorModel(drafts: WebsiteDraftStore(directory: directory.appendingPathComponent("drafts")), defaults: defaults)
            let store = try NoteStore(databaseURL: directory.appendingPathComponent("notes.sqlite3"))
            let model = AppModel(store: store, browser: browser, editor: editor)
            model.section = scenario == .emptyNotes ? .notes : .github
            await model.reloadNotes()

            let coordinator = AppCoordinator.shared
            let previousWindow = coordinator.mainWindow
            let previousDiscard = coordinator.discardMainDraft
            let previousChanges = coordinator.mainHasChanges
            defer {
                coordinator.mainWindow = previousWindow
                coordinator.discardMainDraft = previousDiscard
                coordinator.mainHasChanges = previousChanges
            }

            let window = NSWindow(contentRect: NSRect(origin: .zero, size: requested),
                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.animationBehavior = .none
            window.contentMinSize = NSSize(width: 1080, height: 680)
            let hosting = NSHostingController(rootView: MainView(model: model).frame(minWidth: 1080, minHeight: 680))
            window.contentViewController = hosting
            window.setContentSize(requested)
            window.orderBack(nil)
            defer { window.orderOut(nil); window.close() }

            // Ordering the real window makes SwiftUI's native split controller
            // recompute its minimum height; layoutSubtreeIfNeeded alone does not.
            for _ in 0..<10 {
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertTrue(window.isVisible, label)
            let content = try XCTUnwrap(window.contentView)
            let viewport = content.convert(content.bounds, to: nil)
            let views = descendants(content)
            let split = try XCTUnwrap(views.compactMap { $0 as? NSSplitView }
                .first(where: { ($0.delegate as? NSSplitViewController)?.splitViewItems.count == 3 }), label)
            let controller = try XCTUnwrap(split.delegate as? NSSplitViewController, label)
            let splitFrame = split.convert(split.bounds, to: nil)
            XCTAssertLessThanOrEqual(splitFrame.height, viewport.height + 1,
                "\(label): native split \(splitFrame) exceeds content \(viewport); header and rows will be clipped")
            assertInside(splitFrame, viewport, label + " split")
            for (index, item) in controller.splitViewItems.enumerated() {
                let column = item.viewController.view
                assertInside(column.convert(column.bounds, to: nil), viewport, label + " column \(index) (including its title/header)")
            }

            // Native row geometry also verifies the navigation entries remain
            // clickable; AX can still list them when their frames are offscreen.
            let tables = views.compactMap { $0 as? NSTableView }.filter { $0.numberOfRows >= 2 }
            if let sidebar = tables.first {
                for index in 0..<2 {
                    assertInside(sidebar.convert(sidebar.rect(ofRow: index), to: nil), viewport, label + " sidebar row \(index)")
                }
            } else {
                // Newer SwiftUI List implementations expose hosting cells rather
                // than NSTableView; cover the same two rendered navigation rows.
                let cells = views.filter { String(describing: type(of: $0)).contains("CellHostingView") && $0.bounds.height > 0 }
                XCTAssertGreaterThanOrEqual(cells.count, 2, label + " missing native sidebar rows")
                for (index, cell) in cells.prefix(2).enumerated() {
                    assertInside(cell.convert(cell.bounds, to: nil), viewport, label + " sidebar cell \(index)")
                }
            }

            if scenario == .emptyNotes {
                let fields = views.compactMap { $0 as? NSTextField }.filter { !$0.isHidden && $0.bounds.height > 0 }
                XCTAssertFalse(fields.isEmpty, label + " missing collection search field")
                for field in fields { assertInside(field.convert(field.bounds, to: nil), viewport, label + " search field") }
            } else {
                let sourcePicker = try XCTUnwrap(views.compactMap { $0 as? NSSegmentedControl }
                    .first(where: { $0.segmentCount == 2 }), label + " missing source picker")
                assertInside(sourcePicker.convert(sourcePicker.bounds, to: nil), viewport, label + " source picker")
            }
            XCTAssertNil(editor.preview, label + " must not open website contents")
            XCTAssertFalse(editor.loading, label)
            XCTAssertFalse(browser.selectionIsReady, label + " saved preferences must stay unvalidated")
            XCTAssertNil(browser.requestProgress, label + " must not request remote catalogs")
        }
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func assertInside(_ rect: NSRect, _ viewport: NSRect, _ message: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        let tolerance: CGFloat = 1
        XCTAssertGreaterThan(rect.width, 0, message, file: file, line: line)
        XCTAssertGreaterThan(rect.height, 0, message, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minX, viewport.minX - tolerance, message, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rect.minY, viewport.minY - tolerance, message, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxX, viewport.maxX + tolerance, message, file: file, line: line)
        XCTAssertLessThanOrEqual(rect.maxY, viewport.maxY + tolerance, message, file: file, line: line)
    }
}
