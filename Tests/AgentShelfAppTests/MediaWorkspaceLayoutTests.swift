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
    private enum EmptyScenario: String, CaseIterable {
        case noProject, newEmptyProject, imageProjectOnEmptyVideoPage, videoProjectOnEmptyImagePage
    }

    func testEmptyWorkspacePagesKeepTheirRealHeaderAtTopLeadingAndFillTheRemainingPane() async throws {
        _ = NSApplication.shared
        for size in [NSSize(width:1080,height:680),NSSize(width:1440,height:880)] {
            for scenario in EmptyScenario.allCases {
                let directory=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-EmptyStudioLayout-"+UUID().uuidString)
                let fixture=try CreativeWorkspaceTestSupport.fixture(in:directory)
                let workspace=fixture.workspace
                switch scenario {
                case .noProject: await workspace.start()
                case .newEmptyProject: await workspace.create()
                case .imageProjectOnEmptyVideoPage:
                    let image=try CreativeWorkspaceTestSupport.png(in:directory,name:"只有图片",red:0.8,blue:0.1)
                    await workspace.importFiles([image]);workspace.page = .video
                case .videoProjectOnEmptyImagePage:
                    let video=try await CreativeWorkspaceTestSupport.movie(in:directory)
                    await workspace.importFiles([video]);workspace.page = .image
                }
                XCTAssertNil(workspace.error,"\(scenario.rawValue), \(size)")
                if scenario == .noProject {XCTAssertNil(workspace.current)}else{XCTAssertNotNil(workspace.current)}
                let measurement=MediaWorkspaceGeometryMeasurement()
                // Keep the actual application window budgets. The independent
                // pane harness resolves anchors in one SwiftUI host; the full
                // MainView test below separately verifies native navigation.
                let content=HStack(spacing:0){
                    Color.clear.frame(width:215)
                    MediaWorkspaceGeometryHost(workspace:workspace,measurement:measurement)
                        .frame(minWidth:0,maxWidth:.infinity,maxHeight:.infinity)
                }.frame(width:size.width,height:size.height)
                let window=NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
                window.isReleasedWhenClosed=false;window.animationBehavior = .none
                defer {
                    window.contentViewController=nil;window.orderOut(nil);window.close()
                    try? FileManager.default.removeItem(at:directory)
                }
                window.contentViewController=NSHostingController(rootView:content)
                window.setContentSize(size);window.orderBack(nil)
                for _ in 0..<100 {
                    window.contentView?.layoutSubtreeIfNeeded()
                    if measurement.value.regions["creative.projectControls"] != nil,
                       measurement.value.regions["creative.page"] != nil {break}
                    try await Task.sleep(for:.milliseconds(20))
                }
                let label="\(scenario.rawValue), \(Int(size.width))×\(Int(size.height))"
                let regions=measurement.value.regions
                let pane=try XCTUnwrap(regions["creative.workspace"],label)
                let header=try XCTUnwrap(regions["creative.header"],label)
                let controls=try XCTUnwrap(regions["creative.projectControls"],label)
                let page=try XCTUnwrap(regions["creative.page"],label)
                XCTAssertEqual(pane.minX,0,accuracy:1,label)
                XCTAssertEqual(pane.minY,0,accuracy:1,label)
                XCTAssertEqual(pane.width,size.width-215,accuracy:1,label)
                XCTAssertEqual(pane.height,size.height,accuracy:1,label)
                XCTAssertEqual(header.minX,pane.minX,accuracy:1,label)
                XCTAssertEqual(header.minY,pane.minY,accuracy:1,label)
                XCTAssertEqual(header.maxX,pane.maxX,accuracy:1,label)
                XCTAssertGreaterThanOrEqual(controls.minX,header.minX-1,label)
                XCTAssertLessThanOrEqual(controls.minX,header.minX+16,label)
                XCTAssertGreaterThanOrEqual(controls.minY,header.minY-1,label)
                XCTAssertLessThanOrEqual(controls.minY,header.minY+16,label)
                XCTAssertLessThan(controls.maxX,header.maxX-32,label)
                XCTAssertEqual(page.minX,pane.minX,accuracy:1,label)
                XCTAssertEqual(page.maxX,pane.maxX,accuracy:1,label)
                XCTAssertEqual(page.minY,header.maxY,accuracy:1,label)
                XCTAssertEqual(page.maxY,pane.maxY,accuracy:1,label)
                XCTAssertGreaterThan(page.height,pane.height*0.55,label)
                if scenario == .noProject {XCTAssertNil(regions["creative.tabs"],label)}
                else {
                    let tabs=try XCTUnwrap(regions["creative.tabs"],label)
                    XCTAssertGreaterThanOrEqual(tabs.minY,header.minY-1,label)
                    XCTAssertLessThanOrEqual(tabs.maxY,header.maxY+1,label)
                }
                try await workspace.prepareForTermination()
            }
        }
    }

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

private struct MediaWorkspaceResolvedGeometry: Equatable {
    var size: CGSize = .zero
    var regions: [String:CGRect] = [:]
}
private struct MediaWorkspaceResolvedGeometryKey: PreferenceKey {
    static let defaultValue=MediaWorkspaceResolvedGeometry()
    static func reduce(value:inout MediaWorkspaceResolvedGeometry,nextValue:()->MediaWorkspaceResolvedGeometry){
        let next=nextValue()
        if next.size.width>0,next.size.height>0 {value.size=next.size}
        value.regions.merge(next.regions,uniquingKeysWith:{_,new in new})
    }
}
@MainActor
private final class MediaWorkspaceGeometryMeasurement: ObservableObject {
    @Published var value=MediaWorkspaceResolvedGeometry()
    private var updateGeneration=0
    func schedule(_ next:MediaWorkspaceResolvedGeometry) {
        // Empty/default sibling preferences must not erase the resolved pane.
        // Defer publication beyond SwiftUI's layout pass and coalesce probes.
        guard next.size.width>0,next.size.height>0,!next.regions.isEmpty else{return}
        updateGeneration += 1
        let generation=updateGeneration
        Task{@MainActor [weak self] in
            guard let self,self.updateGeneration==generation else{return}
            if self.value != next {self.value=next}
        }
    }
}
private struct MediaWorkspaceGeometryHost: View {
    let workspace:CreativeWorkspaceModel
    @ObservedObject var measurement:MediaWorkspaceGeometryMeasurement
    var body:some View {
        CreativeWorkspaceView(model:workspace).frame(minWidth:0,maxWidth:.infinity,maxHeight:.infinity)
            .overlayPreferenceValue(StudioLayoutRegionKey.self){anchors in
                GeometryReader{geometry in
                    Color.clear.allowsHitTesting(false)
                        .preference(key:MediaWorkspaceResolvedGeometryKey.self,
                            value:MediaWorkspaceResolvedGeometry(size:geometry.size,regions:anchors.mapValues{geometry[$0]}))
                }
            }
            .onPreferenceChange(MediaWorkspaceResolvedGeometryKey.self){value in
                measurement.schedule(value)
            }
    }
}
