import AppKit
import SwiftUI
import XCTest
import AgentShelfCore
import AgentShelfGitHub
import AgentShelfWebsite
@testable import AgentShelfApp

@MainActor
final class NoteCollectionScrollTests: XCTestCase {
    private struct Fixture {
        let model: AppModel
        let window: NSWindow
        let hosting: NSViewController
    }

    private enum NativeList {
        case table(NSTableView)
        case collection(NSCollectionView)

        var view: NSView {
            switch self { case let .table(view): return view; case let .collection(view): return view }
        }
        var count: Int {
            switch self {
            case let .table(table): return table.numberOfRows
            case let .collection(collection):
                return collection.numberOfSections > 0 ? collection.numberOfItems(inSection: 0) : 0
            }
        }
        func frame(of index: Int) -> NSRect? {
            guard index >= 0, index < count else { return nil }
            switch self {
            case let .table(table): return table.rect(ofRow: index)
            case let .collection(collection):
                return collection.collectionViewLayout?.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame
            }
        }
        func scrollToBottom() {
            guard count > 0 else { return }
            switch self {
            case let .table(table): table.scrollRowToVisible(count - 1)
            case let .collection(collection):
                collection.scrollToItems(at: [IndexPath(item: count - 1, section: 0)], scrollPosition: .bottom)
            }
            if let scroll = view.enclosingScrollView { scroll.reflectScrolledClipView(scroll.contentView) }
        }
        var firstRowIsVisible: Bool {
            guard let first = frame(of: 0) else { return false }
            return view.visibleRect.intersection(first).height >= first.height - 1
        }
        var firstRowTopGap: CGFloat {
            guard let first = frame(of: 0) else { return .infinity }
            return view.isFlipped ? first.minY - view.visibleRect.minY : view.visibleRect.maxY - first.maxY
        }
    }

    func testNewAndConsecutiveSavesRevealFirstRowAfterDirectoryWasScrolledToBottom() async throws {
        let fixture = try await fixture(recordCount: 54)
        let initial = try await waitForList(fixture, count: 54)
        XCTAssertTrue(initial.firstRowIsVisible)
        let topGap = max(0, initial.firstRowTopGap)
        try await scrollToBottom(fixture)

        let first = try await fixture.model.create(body: "第一段新收藏\n第二行保持原文", title: "本次新建一", source: nil)
        try await assertRevealed(first.id, fixture: fixture, count: 55, maximumTopGap: topGap + 2)
        XCTAssertEqual(fixture.model.current?.id, first.id)

        // Save-and-continue reuses the same main window and native list. Each
        // successful save must reveal its own record even after another scroll.
        try await scrollToBottom(fixture)
        let second = try await fixture.model.create(body: "第二段连续收藏", title: "本次新建二", source: nil)
        try await assertRevealed(second.id, fixture: fixture, count: 56, maximumTopGap: topGap + 2)
        XCTAssertEqual(fixture.model.current?.id, second.id)

        // A normal refresh must not replay the previous reveal or jump back to
        // the selected record after the user deliberately scrolls away.
        try await scrollToBottom(fixture)
        let beforeRefresh = try XCTUnwrap(nativeList(in: fixture)).view.visibleRect.origin
        await fixture.model.reloadNotes()
        try await settle(fixture)
        let afterRefresh = try XCTUnwrap(nativeList(in: fixture))
        XCTAssertEqual(afterRefresh.view.visibleRect.minY, beforeRefresh.y, accuracy: 2)
        XCTAssertFalse(afterRefresh.firstRowIsVisible, "Ordinary reloads must preserve the user's reading position")
        XCTAssertNil(fixture.model.noteListReveal)
    }

    func testAppendingToSelectedOldBottomRecordRevealsItAndRepeatedAppendUsesNewRequest() async throws {
        let fixture = try await fixture(recordCount: 54)
        let initial = try await waitForList(fixture, count: 54)
        let topGap = max(0, initial.firstRowTopGap)
        let oldest = try XCTUnwrap(fixture.model.notes.last?.id)
        try await scrollToBottom(fixture)
        fixture.model.selectedIDs = [oldest]
        await fixture.model.selectNote(oldest)
        try await settle(fixture)

        _ = try await fixture.model.create(body: "第一次追加：原收藏移到目录顶部", title: nil, source: nil, appendTo: oldest)
        try await assertRevealed(oldest, fixture: fixture, count: 54, maximumTopGap: topGap + 2)

        // The ID is unchanged. A token, rather than the note ID alone, must make
        // a second explicit append reveal the record again.
        try await scrollToBottom(fixture)
        _ = try await fixture.model.create(body: "第二次追加到同一条收藏", title: nil, source: nil, appendTo: oldest)
        try await assertRevealed(oldest, fixture: fixture, count: 54, maximumTopGap: topGap + 2)
        XCTAssertEqual(fixture.model.current?.followUps.count, 2)
    }

    func testFirstSaveIsRevealedAfterEmptyDirectoryMountsItsNativeList() async throws {
        let fixture = try await fixture(recordCount: 0)
        XCTAssertNil(nativeList(in: fixture), "Only the two-row navigation sidebar exists before the first save")
        let first = try await fixture.model.create(body: "从空目录收藏的第一段中文", title: "第一条", source: nil)
        try await assertRevealed(first.id, fixture: fixture, count: 1, maximumTopGap: 18)
        XCTAssertEqual(fixture.model.current?.id, first.id)
    }

    private func fixture(recordCount: Int) async throws -> Fixture {
        _ = NSApplication.shared
        let previousPolicy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelfScrollTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "AgentShelfScrollTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let browser = GitHubBrowserModel(service: GitHubService(cacheDirectory: directory.appendingPathComponent("cache"),
            executableURL: directory.appendingPathComponent("missing-gh")), defaults: defaults,
            openURL: { _ in XCTFail("A collection scroll test must not authorize GitHub") })
        let editor = WebsiteEditorModel(drafts: WebsiteDraftStore(directory: directory.appendingPathComponent("drafts")), defaults: defaults)
        let store = try NoteStore(databaseURL: directory.appendingPathComponent("notes.sqlite3"))
        for index in 0..<recordCount {
            _ = try await store.create(body: "目录回归原文 \(index)\n用于验证真实滚动位置。", title: "已有收藏 \(index)")
        }
        let model = AppModel(store: store, browser: browser, editor: editor)
        model.section = .notes
        await model.reloadNotes()
        let coordinator = AppCoordinator.shared
        let previousWindow = coordinator.mainWindow
        let previousDiscard = coordinator.discardMainDraft
        let previousChanges = coordinator.mainHasChanges
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 880),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.contentMinSize = NSSize(width: 1080, height: 680)
        let hosting = NSHostingController(rootView: MainView(model: model).frame(minWidth: 1080, minHeight: 680))
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 1440, height: 880))
        window.orderBack(nil)
        let fixture = Fixture(model: model, window: window, hosting: hosting)
        addTeardownBlock { @MainActor in
            window.orderOut(nil); window.close()
            coordinator.mainWindow = previousWindow
            coordinator.discardMainDraft = previousDiscard
            coordinator.mainHasChanges = previousChanges
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            NSApp.setActivationPolicy(previousPolicy)
        }
        try await settle(fixture)
        XCTAssertTrue(window.isVisible)
        return fixture
    }

    private func nativeList(in fixture: Fixture) -> NativeList? {
        let lists = descendants(fixture.hosting.view).compactMap { view -> NativeList? in
            guard !view.isHiddenOrHasHiddenAncestor, view.bounds.height > 0 else { return nil }
            if let table = view as? NSTableView { return .table(table) }
            if let collection = view as? NSCollectionView { return .collection(collection) }
            return nil
        }.sorted { $0.view.convert($0.view.bounds, to: nil).minX < $1.view.convert($1.view.bounds, to: nil).minX }
        guard let sidebar = lists.first else { return nil }
        let sidebarRight = sidebar.view.convert(sidebar.view.bounds, to: nil).maxX
        return lists.dropFirst().first {
            $0.view.convert($0.view.bounds, to: nil).minX >= sidebarRight - 2
        }
    }

    private func waitForList(_ fixture: Fixture, count: Int) async throws -> NativeList {
        for _ in 0..<150 {
            fixture.window.contentView?.layoutSubtreeIfNeeded()
            fixture.window.displayIfNeeded()
            if let list = nativeList(in: fixture), list.count == count { return list }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("The native middle directory did not display \(count) records")
        return try XCTUnwrap(nativeList(in: fixture))
    }

    private func scrollToBottom(_ fixture: Fixture) async throws {
        let list = try XCTUnwrap(nativeList(in: fixture))
        list.scrollToBottom()
        try await settle(fixture)
        let updated = try XCTUnwrap(nativeList(in: fixture))
        let last = try XCTUnwrap(updated.frame(of: updated.count - 1))
        XCTAssertGreaterThan(updated.view.visibleRect.intersection(last).height, 0, "The test must actually reach the bottom")
        XCTAssertFalse(updated.firstRowIsVisible, "The test must move the first record fully out of view before saving")
    }

    private func assertRevealed(_ id: String, fixture: Fixture, count: Int, maximumTopGap: CGFloat) async throws {
        _ = try await waitForList(fixture, count: count)
        for _ in 0..<150 {
            fixture.window.contentView?.layoutSubtreeIfNeeded()
            fixture.window.displayIfNeeded()
            if let list = nativeList(in: fixture), fixture.model.notes.first?.id == id,
               list.firstRowIsVisible, list.firstRowTopGap >= -1, list.firstRowTopGap <= maximumTopGap,
               fixture.model.noteListReveal == nil { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let list = try XCTUnwrap(nativeList(in: fixture))
        XCTAssertEqual(fixture.model.notes.first?.id, id)
        XCTAssertTrue(list.firstRowIsVisible, "Saved first record is outside native visibleRect \(list.view.visibleRect)")
        XCTAssertGreaterThanOrEqual(list.firstRowTopGap, -1)
        XCTAssertLessThanOrEqual(list.firstRowTopGap, maximumTopGap, "New record must be at the visible top without mouse input")
        XCTAssertNil(fixture.model.noteListReveal, "Only the displayed request should be acknowledged")
    }

    private func settle(_ fixture: Fixture) async throws {
        for _ in 0..<10 {
            fixture.window.contentView?.layoutSubtreeIfNeeded()
            fixture.window.displayIfNeeded()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
