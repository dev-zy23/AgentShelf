import AppKit
import AVFoundation
import SwiftUI
import XCTest
import AgentShelfMedia
@testable import AgentShelfApp

@MainActor
final class VideoPlaybackObserverTests:XCTestCase {
    private func directory()throws->URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-Playback-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        addTeardownBlock{try? FileManager.default.removeItem(at:url)};return url
    }
    private func movie(in directory:URL,name:String="video",frames:Int=24)async throws->URL {
        let url=directory.appendingPathComponent(name+".mp4"),writer=try AVAssetWriter(outputURL:url,fileType:.mp4)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:64,AVVideoHeightKey:48])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:64,kCVPixelBufferHeightKey as String:48])
        writer.add(input);guard writer.startWriting() else{throw MediaError.disk};writer.startSession(atSourceTime:.zero)
        for frame in 0..<frames {
            let deadline=Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData,Date()<deadline{try await Task.sleep(for:.milliseconds(2))}
            guard input.isReadyForMoreMediaData else{throw MediaError.disk}
            var pixel:CVPixelBuffer?
            guard CVPixelBufferCreate(kCFAllocatorDefault,64,48,kCVPixelFormatType_32BGRA,nil,&pixel)==kCVReturnSuccess,let pixel else{throw MediaError.disk}
            CVPixelBufferLockBaseAddress(pixel,[])
            let base=try XCTUnwrap(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to:UInt8.self)
            for y in 0..<48{for x in 0..<64{let offset=y*CVPixelBufferGetBytesPerRow(pixel)+x*4;base[offset]=60;base[offset+1]=110;base[offset+2]=160;base[offset+3]=255}}
            CVPixelBufferUnlockBaseAddress(pixel,[])
            guard adaptor.append(pixel,withPresentationTime:CMTime(value:Int64(frame),timescale:20)) else{throw MediaError.disk}
        }
        writer.endSession(atSourceTime:CMTime(value:Int64(frames),timescale:20));input.markAsFinished();await writer.finishWriting()
        guard writer.status == .completed else{throw MediaError.disk};return url
    }
    private func wait(_ condition:()->Bool,timeout:TimeInterval=6,file:StaticString=#filePath,line:UInt=#line)async throws {
        let deadline=Date().addingTimeInterval(timeout)
        while Date()<deadline {if condition(){return};try await Task.sleep(for:.milliseconds(10))}
        XCTFail("AVPlayer did not reach the expected state before the deadline",file:file,line:line);throw MediaError.invalid("Playback test deadline")
    }
    private func ready(_ playback:VideoPlaybackObserver,_ player:AVPlayer)async throws {
        try await wait{player.currentItem?.status == .readyToPlay && playback.duration>0}
    }

    func testActualPlaybackPauseExactSeekAndEndUseThePlayersTime()async throws {
        let dir=try directory(),player=AVPlayer(url:try await movie(in:dir)),playback=VideoPlaybackObserver()
        playback.attach(player);defer{player.pause();playback.attach(nil)}
        try await ready(playback,player)
        player.play();try await wait{playback.isPlaying && playback.currentTime>0.08}
        XCTAssertEqual(playback.currentTime,player.currentTime().seconds,accuracy:0.06)
        playback.pause();let paused=player.currentTime().seconds
        try await wait{!playback.isPlaying};try await Task.sleep(for:.milliseconds(150))
        XCTAssertEqual(playback.currentTime,paused,accuracy:0.025)
        playback.seek(to:0.6)
        try await wait{abs(playback.currentTime-0.6)<0.025}
        XCTAssertEqual(player.rate,0);XCTAssertEqual(playback.currentTime,player.currentTime().seconds,accuracy:0.005)
        playback.seek(to:max(0,playback.duration-0.12));try await wait{playback.currentTime>playback.duration-0.15}
        player.play();try await wait{player.rate==0 && playback.currentTime>=playback.duration-0.04 && !playback.isPlaying}
        XCTAssertEqual(playback.currentTime,player.currentTime().seconds,accuracy:0.005)
    }

    func testNativePausedSeekAndReplacingCurrentItemRefreshWithoutAPlaybackTimer()async throws {
        let dir=try directory(),first=try await movie(in:dir,name:"first",frames:12),second=try await movie(in:dir,name:"second",frames:30)
        let player=AVPlayer(url:first),playback=VideoPlaybackObserver();playback.attach(player)
        defer{player.pause();playback.attach(nil)}
        try await ready(playback,player)
        _ = await player.seek(to:CMTime(seconds:0.25,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero)
        try await wait{abs(playback.currentTime-0.25)<0.025}
        XCTAssertFalse(playback.isPlaying)
        let old=try XCTUnwrap(player.currentItem)
        player.replaceCurrentItem(with:AVPlayerItem(url:second))
        try await wait{player.currentItem?.status == .readyToPlay && playback.duration>1.4 && playback.currentTime<0.02}
        NotificationCenter.default.post(name:.AVPlayerItemDidPlayToEndTime,object:old)
        playback.seek(to:0.8);try await wait{abs(playback.currentTime-0.8)<0.025}
        XCTAssertEqual(playback.currentTime,player.currentTime().seconds,accuracy:0.005)
    }

    func testChangingPlayerAndDetachingIgnoreOldCallbacksAndResetState()async throws {
        let dir=try directory(),url=try await movie(in:dir),first=AVPlayer(url:url),second=AVPlayer(url:url),playback=VideoPlaybackObserver()
        playback.attach(first);try await ready(playback,first)
        first.play();try await wait{playback.currentTime>0.08}
        playback.attach(second);try await ready(playback,second)
        playback.seek(to:0.65);try await wait{abs(playback.currentTime-0.65)<0.025}
        _ = await first.seek(to:CMTime(seconds:0.2,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero)
        NotificationCenter.default.post(name:.AVPlayerItemTimeJumped,object:first.currentItem)
        try await Task.sleep(for:.milliseconds(120))
        XCTAssertEqual(playback.currentTime,second.currentTime().seconds,accuracy:0.005)
        playback.attach(nil)
        XCTAssertEqual(playback.currentTime,0);XCTAssertEqual(playback.duration,0);XCTAssertFalse(playback.isPlaying);XCTAssertFalse(playback.hasPlayer)
        first.pause();second.pause()
    }

    func testItemObservationPreservesMatchingInternalSeekButReplacementAndDetachClearIt()async throws {
        let dir=try directory(),url=try await movie(in:dir),player=AVPlayer(url:url),playback=VideoPlaybackObserver()
        playback.attach(player);defer{player.pause();playback.attach(nil)}
        try await ready(playback,player)
        let b=AVPlayerItem(url:url)
        player.replaceCurrentItem(with:b)
        let target=b.currentTime()
        XCTAssertTrue(target.isNumeric)
        // Model registers B before the queued currentItem KVO refresh observes
        // it. Force that exact refresh synchronously, without yielding.
        let tokenB=playback.beginInternalSeek(on:player,to:target)
        playback.refresh()
        let beforeB=playback.transportRevision
        NotificationCenter.default.post(name:.AVPlayerItemTimeJumped,object:b)
        XCTAssertEqual(playback.transportRevision,beforeB,"Observing B must retain the already registered B seek")

        let c=AVPlayerItem(url:url)
        player.replaceCurrentItem(with:c);playback.refresh()
        let beforeC=playback.transportRevision
        NotificationCenter.default.post(name:.AVPlayerItemTimeJumped,object:c)
        XCTAssertGreaterThan(playback.transportRevision,beforeC,"An old B operation cannot suppress C's native jump")
        playback.finishInternalSeek(tokenB)

        let tokenC=playback.beginInternalSeek(on:player,to:c.currentTime())
        playback.attach(nil)
        let detached=playback.transportRevision
        NotificationCenter.default.post(name:.AVPlayerItemTimeJumped,object:c)
        XCTAssertEqual(playback.transportRevision,detached)
        // Reattaching the same C must not resurrect its pre-detach operation.
        playback.attach(player)
        let reattached=playback.transportRevision
        NotificationCenter.default.post(name:.AVPlayerItemTimeJumped,object:c)
        XCTAssertGreaterThan(playback.transportRevision,reattached,"Detach must clear even a matching item operation")
        playback.finishInternalSeek(tokenC)
        let cancelled=playback.beginInternalSeek(on:player,to:c.currentTime())
        playback.finishInternalSeek(cancelled,succeeded:false)
        let afterCancellation=playback.transportRevision
        NotificationCenter.default.post(name:.AVPlayerItemTimeJumped,object:c)
        XCTAssertGreaterThan(playback.transportRevision,afterCancellation,"Failed or interrupted seeks leave no successful receipt")
    }

    func testObserverIsReleasedWhilePlayerRemainsAliveAndCanAttachAgain()async throws {
        let dir=try directory(),player=AVPlayer(url:try await movie(in:dir))
        var playback:VideoPlaybackObserver?=VideoPlaybackObserver()
        weak var released:VideoPlaybackObserver?
        playback?.attach(player);released=playback
        try await wait{(playback?.duration ?? 0)>0}
        playback=nil
        XCTAssertNil(released,"AVPlayer callbacks and KVO must not retain their observation owner")
        let replacement=VideoPlaybackObserver();replacement.attach(player);try await ready(replacement,player)
        replacement.seek(to:0.35);try await wait{abs(replacement.currentTime-0.35)<0.025}
        replacement.attach(nil);player.pause()
    }

    func testObservedRedLineBoundsActuallyMoveWhenNativePausedSeekCompletes()async throws {
        _ = NSApplication.shared
        let dir=try directory(),player=AVPlayer(url:try await movie(in:dir)),playback=VideoPlaybackObserver()
        playback.attach(player);try await ready(playback,player)
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:300,height:62),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.animationBehavior = .none
        let measurement=VideoPlaybackLineMeasurement()
        let host=NSHostingView(rootView:MeasuredVideoPlaybackLine(playback:playback,duration:playback.duration,measurement:measurement).frame(width:300,height:62))
        window.contentView=host;window.setContentSize(NSSize(width:300,height:62));window.makeKeyAndOrderFront(nil)
        defer{playback.attach(nil);player.pause();window.contentView=nil;window.orderOut(nil);window.close()}
        try await wait{host.layoutSubtreeIfNeeded();return measurement.rect != nil}
        let initial=try XCTUnwrap(measurement.rect)
        XCTAssertEqual(initial.width,2,accuracy:0.1)
        XCTAssertEqual(initial.height,62,accuracy:0.1)
        _ = await player.seek(to:CMTime(seconds:0.6,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero)
        try await wait{abs(playback.currentTime-0.6)<0.025}
        try await wait{host.layoutSubtreeIfNeeded();return measurement.rect.map{$0.midX>initial.midX+70} ?? false}
        let moved=try XCTUnwrap(measurement.rect)
        XCTAssertEqual(initial.midX,34,accuracy:0.1)
        let expected=34+(300-34)*playback.currentTime/playback.duration
        XCTAssertEqual(moved.midX,expected,accuracy:0.2)
        XCTAssertEqual(moved.width,initial.width,accuracy:0.1)
        XCTAssertEqual(moved.height,initial.height,accuracy:0.1)
    }

    func testModelTimelineStaysOnTheRenderedRecipeUntilPreviewIsReplacedOrCleared()async throws {
        let dir=try directory(),source=try await movie(in:dir,frames:10)
        let library=MediaLibrary(directory:dir.appendingPathComponent("Library"),cacheDirectory:dir.appendingPathComponent("Cache"))
        let asset=try await library.importAsset(from:source),model=VideoStudioViewModel(library:library)
        await model.load();_ = try await model.createFromAssets([asset],title:"冻结时间线")
        model.recipe.width=64;model.recipe.height=48;model.recipe.frameRate=20
        _ = try await model.flush();let frozen=model.recipe
        model.render(preview:true);try await wait({model.previewIsCurrent && !model.previewPreparing && model.player != nil},timeout:12)
        XCTAssertNil(model.error);let player=try XCTUnwrap(model.player)
        try await ready(model.playback,player)
        XCTAssertEqual(model.timelineRecipe,frozen);XCTAssertEqual(model.timelineDuration,model.playback.duration,accuracy:0.001)
        let oldDurations=model.timelineClipDurations
        model.recipe.clips[0].speed=2;model.recipe.texts.append(VideoTextOverlay(text:"尚未重新预览",end:0.2))
        XCTAssertFalse(model.previewIsCurrent)
        XCTAssertEqual(model.timelineRecipe,frozen);XCTAssertEqual(model.timelineClipDurations,oldDurations)
        XCTAssertGreaterThan(model.timelineDuration,model.estimatedDuration)
        model.playback.seek(to:0.2);try await wait{abs(model.playback.currentTime-0.2)<0.025}
        model.open(nil);try await wait{model.project==nil && model.player==nil}
        XCTAssertEqual(model.playback.currentTime,0);XCTAssertFalse(model.playback.hasPlayer)
        XCTAssertEqual(model.timelineRecipe,model.recipe);XCTAssertTrue(model.timelineClipDurations.isEmpty)
        try await model.prepareForTermination()
    }
}

private struct VideoPlaybackLineRectKey:PreferenceKey {
    static let defaultValue:CGRect?=nil
    static func reduce(value:inout CGRect?,nextValue:()->CGRect?){if let next=nextValue(){value=next}}
}
@MainActor private final class VideoPlaybackLineMeasurement:ObservableObject {@Published var rect:CGRect?}
@MainActor private struct MeasuredVideoPlaybackLine:View {
    let playback:VideoPlaybackObserver
    let duration:Double
    @ObservedObject var measurement:VideoPlaybackLineMeasurement
    var body:some View {
        VideoPlaybackLine(playback:playback,duration:duration,leading:34,lineHeight:62)
            .overlayPreferenceValue(StudioLayoutRegionKey.self){anchors in
                GeometryReader{geometry in
                    Color.clear.allowsHitTesting(false).preference(key:VideoPlaybackLineRectKey.self,value:anchors["video.playhead"].map{geometry[$0]})
                }
            }
            .onPreferenceChange(VideoPlaybackLineRectKey.self){rect in
                Task{@MainActor in if let rect,measurement.rect != rect{measurement.rect=rect}}
            }
    }
}
