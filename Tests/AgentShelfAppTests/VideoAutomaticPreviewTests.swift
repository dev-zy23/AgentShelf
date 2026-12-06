import AVFoundation
import Combine
import Foundation
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class VideoAutomaticPreviewTests:XCTestCase {
    private struct Fixture {
        let directory:URL
        let library:MediaLibrary
        let asset:MediaAsset
        let model:VideoStudioViewModel
        let probe:AutomaticPreviewProbe
    }
    private func fixture()async throws->Fixture {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-AutoPreview-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        addTeardownBlock{try? FileManager.default.removeItem(at:dir)}
        let source=try await CreativeWorkspaceTestSupport.movie(in:dir)
        let library=MediaLibrary(directory:dir.appendingPathComponent("Media"),cacheDirectory:dir.appendingPathComponent("Cache"))
        let asset=try await library.importAsset(from:source),probe=AutomaticPreviewProbe()
        let model=VideoStudioViewModel(library:library,previewPreparer:{recipe,assets in try await probe.prepare(recipe,assets)},previewDebounce:.milliseconds(15))
        addTeardownBlock{@MainActor in await probe.release();try? await model.prepareForTermination()}
        await model.load();_ = try await model.createFromAssets([asset],title:"自动编辑预览")
        model.recipe.width=64;model.recipe.height=64;model.recipe.frameRate=6
        _ = try await model.flush()
        try await wait{!model.previewPreparing && model.previewIsCurrent && model.player != nil}
        return Fixture(directory:dir,library:library,asset:asset,model:model,probe:probe)
    }
    private func wait(_ condition:()async->Bool,timeout:TimeInterval=8,file:StaticString=#filePath,line:UInt=#line)async throws {
        let deadline=Date().addingTimeInterval(timeout)
        while Date()<deadline {if await condition(){return};try await Task.sleep(for:.milliseconds(10))}
        XCTFail("Automatic preview did not settle",file:file,line:line);throw MediaError.invalid("Automatic preview test deadline")
    }

    func testInitialPreviewUsesMemoryWithoutWorkingOrRegisteringAMovie()async throws {
        let f=try await fixture(),plan=try XCTUnwrap(f.model.livePreview),player=try XCTUnwrap(f.model.player)
        XCTAssertFalse(f.model.working);XCTAssertNil(f.model.previewError)
        XCTAssertTrue(player.currentItem?.asset === plan.asset)
        XCTAssertFalse(player.currentItem?.asset is AVURLAsset)
        XCTAssertNil(plan.videoComposition.animationTool)
        let artifacts=try await f.library.listArtifacts();XCTAssertTrue(artifacts.isEmpty)
        XCTAssertFalse(f.model.encodedMovieIsCurrent)
    }

    func testAllCaptionStyleChangesUpdateLayersWithoutReplacingItemAndFocusTheEditedRange()async throws {
        let f=try await fixture(),player=try XCTUnwrap(f.model.player),item=try XCTUnwrap(player.currentItem)
        let before=await f.probe.count
        let caption=VideoTextOverlay(text:"中文标题",start:0.25,end:0.45,fontSize:18,fontName:"Menlo-Regular")
        f.model.recipe.texts=[caption]
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing && f.model.playback.currentTime>=0.25}
        let first=try XCTUnwrap(f.model.livePreview)
        f.model.recipe.texts[0].fontName="Songti SC"
        f.model.recipe.texts[0].fontSize=20
        f.model.recipe.texts[0].colorHex="#FF0000"
        f.model.recipe.texts[0].alignment = .left
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing && f.model.livePreview?.id != first.id}
        XCTAssertTrue(f.model.player === player);XCTAssertTrue(player.currentItem === item)
        XCTAssertTrue(f.model.livePreview?.asset === first.asset)
        XCTAssertEqual(f.model.livePreview?.recipe.texts,f.model.recipe.texts)
        XCTAssertGreaterThanOrEqual(f.model.playback.currentTime,0.25);XCTAssertLessThan(f.model.playback.currentTime,0.45)
        let after=await f.probe.count;XCTAssertEqual(after,before,"Caption edits must not rebuild source tracks")
    }

    func testQueuedInternalTimeJumpDoesNotCancelLaterCaptionFocus()async throws {
        let f=try await fixture(),player=try XCTUnwrap(f.model.player),item=try XCTUnwrap(player.currentItem)
        let before=f.model.playback.transportRevision
        // Post during the registered seek, finish it, then edit without yielding
        // MainActor. Its UI notification handler must run after this edit.
        let token=f.model.playback.beginInternalSeek(on:player,to:item.currentTime())
        NotificationCenter.default.post(name:.AVPlayerItemTimeJumped,object:item)
        f.model.playback.finishInternalSeek(token)
        // AVFoundation may also finish first and publish TimeJumped afterwards.
        let completedToken=f.model.playback.beginInternalSeek(on:player,to:item.currentTime())
        f.model.playback.finishInternalSeek(completedToken)
        f.model.recipe.texts=[VideoTextOverlay(text:"迟到通知仍可定位",start:0.25,end:0.45,fontSize:18)]
        NotificationCenter.default.post(name:.AVPlayerItemTimeJumped,object:item)
        do {
            try await wait{f.model.previewIsCurrent && !f.model.previewPreparing && f.model.playback.currentTime>=0.25}
        } catch {
            XCTFail("Focus state: current=\(f.model.previewIsCurrent), preparing=\(f.model.previewPreparing), time=\(f.model.playback.currentTime), revision=\(f.model.playback.transportRevision), before=\(before), error=\(String(describing:f.model.previewError))")
            throw error
        }
        XCTAssertEqual(f.model.playback.transportRevision,before,"Our queued seek notification must not become user intent")
        XCTAssertLessThan(f.model.playback.currentTime,0.45)
    }

    func testNativeSeekDuringCaptionPreparationTakesPriorityOverAutomaticFocus()async throws {
        let f=try await fixture(),player=try XCTUnwrap(f.model.player)
        f.model.recipe.texts=[VideoTextOverlay(text:"尊重手动位置",start:0.25,end:0.45,fontSize:18)]
        let before=f.model.playback.transportRevision
        // Use AVPlayer directly, like AVKit, rather than the model seek API.
        let completed=await withCheckedContinuation{continuation in
            player.seek(to:CMTime(seconds:0.1,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero){
                continuation.resume(returning:$0)
            }
        }
        XCTAssertTrue(completed)
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing}
        XCTAssertGreaterThan(f.model.playback.transportRevision,before)
        XCTAssertEqual(player.currentTime().seconds,0.1,accuracy:0.025)
        XCTAssertEqual(f.model.playback.currentTime,0.1,accuracy:0.025)
    }

    func testMetadataOnlyChangesSeekOrSaveWithoutPreparingNewSourceTracks()async throws {
        let f=try await fixture(),player=try XCTUnwrap(f.model.player),item=try XCTUnwrap(player.currentItem),before=await f.probe.count
        f.model.title="改名不会重建预览";f.model.recipe.coverTime=0.2
        try await wait{abs(f.model.playback.currentTime-0.2)<0.025}
        try await Task.sleep(for:.milliseconds(300))
        let after=await f.probe.count;XCTAssertEqual(after,before)
        XCTAssertTrue(player.currentItem === item);XCTAssertTrue(f.model.previewIsCurrent)
    }

    func testOnlyNewestPreparePublishesAndBackgroundPrepareDoesNotBlockSwitching()async throws {
        let f=try await fixture()
        await f.probe.holdNext()
        f.model.recipe.width=80
        try await wait{await f.probe.held}
        XCTAssertTrue(f.model.previewPreparing);XCTAssertFalse(f.model.working)
        f.model.recipe.height=96
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing && f.model.livePreview?.recipe.height==96}
        let newest=try XCTUnwrap(f.model.livePreview?.id)
        await f.probe.release();try await Task.sleep(for:.milliseconds(60))
        XCTAssertEqual(f.model.livePreview?.id,newest)
        await f.probe.holdNext();f.model.recipe.width=112
        try await wait{await f.probe.held}
        let otherRecipe=VideoRecipe(clips:[VideoClip(assetID:f.asset.id,trimEnd:f.asset.duration)],width:64,height:64,frameRate:6)
        let other=try await f.library.createProject(title:"切换到新作品",kind:.video,assetIDs:[f.asset.id],recipe:otherRecipe)
        try await f.model.openProject(id:other.id)
        try await wait{f.model.project?.id==other.id && f.model.previewIsCurrent && !f.model.previewPreparing}
        let selected=try XCTUnwrap(f.model.livePreview?.id)
        await f.probe.release();try await Task.sleep(for:.milliseconds(60))
        XCTAssertEqual(f.model.project?.id,other.id);XCTAssertEqual(f.model.livePreview?.id,selected)
    }

    func testReplacingCompositionKeepsCurrentPlayerPositionPauseAndPlaybackSettings()async throws {
        let f=try await fixture()
        let clip=f.model.recipe.clips[0]
        f.model.recipe.clips=(0..<6).map{_ in var c=clip;c.id=UUID().uuidString;return c}
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing}
        let player=try XCTUnwrap(f.model.player),oldItem=try XCTUnwrap(player.currentItem)
        f.model.playback.seek(to:0.7);try await wait{abs(f.model.playback.currentTime-0.7)<0.03}
        player.volume=0.35;player.isMuted=true;player.playImmediately(atRate:0.75)
        try await wait{f.model.playback.currentTime>0.75}
        let before=player.currentTime().seconds
        f.model.recipe.width=80
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing && player.currentItem !== oldItem}
        XCTAssertTrue(f.model.player === player);XCTAssertGreaterThanOrEqual(player.currentTime().seconds,before-0.05)
        XCTAssertEqual(player.rate,0.75,accuracy:0.001);XCTAssertEqual(player.volume,0.35,accuracy:0.001);XCTAssertTrue(player.isMuted)
        f.model.playback.pause();let paused=player.currentTime().seconds
        f.model.recipe.width=96
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing && f.model.livePreview?.recipe.width==96}
        XCTAssertEqual(player.rate,0);XCTAssertEqual(player.currentTime().seconds,paused,accuracy:0.03)
    }

    func testTemporaryInvalidRecipeKeepsPreviousPreviewAndDoesNotAutosaveIt()async throws {
        let f=try await fixture(),player=try XCTUnwrap(f.model.player),plan=try XCTUnwrap(f.model.livePreview?.id),project=try XCTUnwrap(f.model.project)
        f.model.recipe.texts=[VideoTextOverlay(text:"颜色输入到一半",end:0.3,colorHex:"#12")]
        try await wait{f.model.previewError != nil && !f.model.previewPreparing}
        XCTAssertNil(f.model.error);XCTAssertTrue(f.model.player === player);XCTAssertEqual(f.model.livePreview?.id,plan)
        try await Task.sleep(for:.milliseconds(700))
        let stored=try await f.library.project(id:project.id);XCTAssertEqual(stored,project)
        do {_ = try await f.model.flush();XCTFail("Explicit save must still report invalid input")}
        catch {XCTAssertTrue(error is VideoRenderError)}
        f.model.recipe.texts[0].colorHex="#112233"
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing}
        XCTAssertNil(f.model.previewError)
    }

    func testEmptyEditingTimelineClearsOldPictureAndCanStillSaveAndSwitch()async throws {
        let f=try await fixture(),id=try XCTUnwrap(f.model.project?.id)
        f.model.recipe.clips=[]
        XCTAssertNil(f.model.player);XCTAssertNil(f.model.livePreview);XCTAssertFalse(f.model.previewPreparing)
        _ = try await f.model.flush()
        let stored=try await f.library.project(id:id);XCTAssertTrue(try stored.decodeRecipe(VideoRecipe.self).clips.isEmpty)
        f.model.open(nil)
        try await wait{f.model.project==nil && !f.model.switching}
        XCTAssertNil(f.model.player)
    }

    func testCoverCreatesAccurateMovieWithoutReplacingLivePlayerOrRegisteringPreview()async throws {
        let f=try await fixture(),player=try XCTUnwrap(f.model.player),item=try XCTUnwrap(player.currentItem)
        var phases:[String]=[]
        let phaseObservation=f.model.$phase.sink{phases.append($0)}
        defer{phaseObservation.cancel()}
        let result=try await f.model.exportCover(to:f.directory.appendingPathComponent("封面.png"))
        XCTAssertEqual(result.kind,.image);XCTAssertTrue(f.model.encodedMovieIsCurrent)
        try await wait{!f.model.previewPreparing}
        XCTAssertTrue(f.model.player === player);XCTAssertTrue(player.currentItem === item)
        XCTAssertTrue(player.currentItem?.asset is AVComposition)
        let artifacts=try await f.library.listArtifacts();XCTAssertEqual(artifacts.map(\.kind),[.image])
        XCTAssertTrue(phases.contains("正在生成准确封面视频"));XCTAssertTrue(phases.contains("正在提取并登记封面"))
    }

    func testOpeningExternallyCreatedProjectLoadsMetadataForUnboundedClipTrim()async throws {
        let f=try await fixture()
        let file=try await CreativeWorkspaceTestSupport.movie(in:f.directory,name:"外部新增原件",red:140)
        let asset=try await f.library.importAsset(from:file)
        XCTAssertNil(f.model.asset(asset.id))
        let recipe=VideoRecipe(clips:[VideoClip(assetID:asset.id)],width:64,height:64,frameRate:6)
        let project=try await f.library.createProject(title:"外部新时间线",kind:.video,assetIDs:[asset.id],recipe:recipe)
        try await f.model.openProject(id:project.id)
        try await wait{f.model.previewIsCurrent && !f.model.previewPreparing}
        XCTAssertEqual(f.model.asset(asset.id),asset)
        XCTAssertEqual(f.model.timelineClipDurations.first ?? 0,asset.duration ?? 0,accuracy:0.005)
        XCTAssertGreaterThan(f.model.estimatedDuration,0)
    }

    func testSeekBridgeTimeoutAndCancellationCompleteEvenWhenFrameworkNeverCallsBack()async throws {
        let cancellation=PreviewSeekCancellationProbe()
        let timeout=await VideoPreviewSeek.wait(timeout:.milliseconds(20),start:{_ in},cancel:{cancellation.record()})
        XCTAssertEqual(timeout,.timedOut);XCTAssertEqual(cancellation.count,1)
        let started=PreviewSeekCancellationProbe()
        let pending=Task{@MainActor in await VideoPreviewSeek.wait(timeout:.seconds(10),start:{_ in started.record()},cancel:{started.record()})}
        try await wait{started.count==1};pending.cancel()
        let outcome=await pending.value;XCTAssertEqual(outcome,.cancelled);XCTAssertEqual(started.count,2)
    }
}

private actor AutomaticPreviewProbe {
    let renderer=VideoRenderer()
    private(set) var count=0
    private(set) var held=false
    private var hold=false
    private var continuation:CheckedContinuation<Void,Never>?
    func holdNext(){hold=true}
    func release(){continuation?.resume();continuation=nil;held=false;hold=false}
    func prepare(_ recipe:VideoRecipe,_ assets:[String:URL])async throws->VideoPreviewComposition {
        count += 1;let shouldHold=hold;hold=false;let renderer=renderer
        // Deliberately uncooperative: generation checks must reject this result
        // even if a producer ignores cancellation until a newer plan is ready.
        let worker=Task.detached{try await renderer.preparePreview(recipe:recipe,assets:assets)}
        let result=try await worker.value
        if shouldHold {held=true;await withCheckedContinuation{continuation=$0}}
        return result
    }
}
private final class PreviewSeekCancellationProbe:@unchecked Sendable {
    private let lock=NSLock();private var value=0
    var count:Int{lock.lock();defer{lock.unlock()};return value}
    func record(){lock.lock();value += 1;lock.unlock()}
}
