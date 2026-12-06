import AppKit
import SwiftUI
import XCTest
import AgentShelfCore
import AgentShelfMedia
import AgentShelfGitHub
import AgentShelfWebsite
@testable import AgentShelfApp

@MainActor
final class MediaWorkspaceLayoutTests: XCTestCase {
    func testCreativeWorkspaceFitsBothSupportedWindowSizesWithoutAThirdNavigationColumn() async throws {
        _ = NSApplication.shared
        for size in [NSSize(width:1080,height:680),NSSize(width:1440,height:880)] {
            let directory=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-MediaLayout-"+UUID().uuidString)
            try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
            defer{try? FileManager.default.removeItem(at:directory)}
            let suite="AgentShelf-MediaLayout."+UUID().uuidString,defaults=try XCTUnwrap(UserDefaults(suiteName:suite))
            defer{defaults.removePersistentDomain(forName:suite)}
            let browser=GitHubBrowserModel(service:GitHubService(cacheDirectory:directory.appendingPathComponent("github"),
                executableURL:directory.appendingPathComponent("missing-gh")),defaults:defaults,openURL:{_ in XCTFail("No authorization in media layout")})
            let editor=WebsiteEditorModel(drafts:WebsiteDraftStore(directory:directory.appendingPathComponent("drafts")),defaults:defaults)
            let fixture=try CreativeWorkspaceTestSupport.fixture(in:directory.appendingPathComponent("creation"))
            let first=try CreativeWorkspaceTestSupport.png(in:fixture.directory,name:"第一张真实图片",red:0.8,blue:0.1)
            let second=try CreativeWorkspaceTestSupport.png(in:fixture.directory,name:"第二张真实图片",red:0.1,blue:0.8)
            let video=try await CreativeWorkspaceTestSupport.movie(in:fixture.directory)
            await fixture.workspace.importFiles([first,second,video])
            XCTAssertNil(fixture.workspace.error)
            XCTAssertEqual(fixture.workspace.projectAssets.count,3)
            let model=AppModel(store:try NoteStore(databaseURL:directory.appendingPathComponent("notes.sqlite3")),browser:browser,editor:editor,
                media:fixture.library,creative:fixture.workspace)
            model.section = .studio
            let coordinator=AppCoordinator.shared,previousWindow=AppCoordinator.shared.mainWindow
            let previousDiscard=coordinator.discardMainDraft,previousChanges=coordinator.mainHasChanges
            defer{coordinator.mainWindow=previousWindow;coordinator.discardMainDraft=previousDiscard;coordinator.mainHasChanges=previousChanges}
            let window=NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false;window.animationBehavior = .none
            window.contentViewController=NSHostingController(rootView:MainView(model:model).frame(minWidth:1080,minHeight:680))
            window.setContentSize(size);window.orderBack(nil)
            for page in CreativeWorkspaceModel.Page.allCases {
                fixture.workspace.page=page
                for _ in 0..<10 {window.contentView?.layoutSubtreeIfNeeded();try await Task.sleep(for:.milliseconds(20))}
                let root=try XCTUnwrap(window.contentView),viewport=root.convert(root.bounds,to:nil)
                let splits=descendants(root).compactMap{$0 as? NSSplitView}
                let navigation=try XCTUnwrap(splits.first{($0.delegate as? NSSplitViewController)?.splitViewItems.count==2})
                XCTAssertFalse(splits.contains{($0.delegate as? NSSplitViewController)?.splitViewItems.count==3},"\(page.rawValue), \(size)")
                let controller=try XCTUnwrap(navigation.delegate as? NSSplitViewController)
                for item in controller.splitViewItems {
                    let view=item.viewController.view,rect=view.convert(view.bounds,to:nil)
                    assertInside(rect,viewport:viewport,context:"\(page.rawValue), \(size)")
                }
                for split in splits {
                    for view in split.arrangedSubviews {
                        assertInside(view.convert(view.bounds,to:nil),viewport:viewport,context:"\(page.rawValue) nested split, \(size)")
                    }
                }
            }
            try await fixture.workspace.prepareForTermination()
            window.contentViewController=nil;window.orderOut(nil);window.close()
        }
    }
    private func assertInside(_ rect:NSRect,viewport:NSRect,context:String,file:StaticString=#filePath,line:UInt=#line) {
        XCTAssertGreaterThanOrEqual(rect.minX,viewport.minX-1,context,file:file,line:line)
        XCTAssertLessThanOrEqual(rect.maxX,viewport.maxX+1,context,file:file,line:line)
        XCTAssertGreaterThanOrEqual(rect.minY,viewport.minY-1,context,file:file,line:line)
        XCTAssertLessThanOrEqual(rect.maxY,viewport.maxY+1,context,file:file,line:line)
    }
    private func descendants(_ view:NSView)->[NSView] { [view]+view.subviews.flatMap(descendants) }
}
