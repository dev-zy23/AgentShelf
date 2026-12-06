import AVFoundation
import Combine
import Foundation
import SwiftUI

/// The native player is the clock. No wall-clock timer extrapolates playback;
/// every notification, periodic callback and completed seek reads currentTime.
@MainActor
final class VideoPlaybackObserver:ObservableObject {
    @Published private(set) var currentTime=0.0
    @Published private(set) var duration=0.0
    @Published private(set) var isPlaying=false
    @Published private(set) var hasPlayer=false
    var transportRevision:UInt64{transport.revision}
    private let transport=VideoPlaybackSeekAttribution()
    private var lifetime:VideoPlaybackObservationLifetime?
    private weak var observedItem:AVPlayerItem?
    private var generation:UInt64=0
    private var itemGeneration:UInt64=0
    private var seekGeneration:UInt64=0

    func attach(_ player:AVPlayer?) {
        if lifetime?.player === player {refresh();return}
        generation &+= 1;itemGeneration &+= 1;seekGeneration &+= 1
        lifetime?.cancel();lifetime=nil;observedItem=nil;transport.observe(nil)
        setTime(0);setDuration(0)
        if isPlaying{isPlaying=false};if hasPlayer != (player != nil){hasPlayer=player != nil}
        guard let player else{return}
        let lifetime=VideoPlaybackObservationLifetime(player:player),generation=generation
        self.lifetime=lifetime
        lifetime.periodic=player.addPeriodicTimeObserver(forInterval:CMTime(value:1,timescale:30),queue:.main){[weak self,weak player] _ in
            Task{@MainActor in
                guard let self,let player,self.generation==generation,self.lifetime?.player === player else{return}
                self.refresh()
            }
        }
        lifetime.playerObservations=[
            player.observe(\.currentItem,options:[.initial,.new]){[weak self,weak player] _,_ in
                Task{@MainActor in
                    guard let self,let player,self.generation==generation,self.lifetime?.player === player else{return}
                    self.refresh()
                }
            },
            player.observe(\.rate,options:[.initial,.new]){[weak self,weak player] _,_ in
                Task{@MainActor in
                    guard let self,let player,self.generation==generation,self.lifetime?.player === player else{return}
                    self.refresh()
                }
            },
            player.observe(\.timeControlStatus,options:[.new]){[weak self,weak player] _,_ in
                Task{@MainActor in
                    guard let self,let player,self.generation==generation,self.lifetime?.player === player else{return}
                    self.refresh()
                }
            }
        ]
        refresh()
    }

    func refresh() {
        guard let player=lifetime?.player else{return}
        observeItemIfNeeded(player.currentItem)
        let seconds=player.currentTime().seconds
        setTime(seconds.isFinite ? max(0,seconds):0)
        let secondsDuration=player.currentItem?.duration.seconds ?? 0
        setDuration(secondsDuration.isFinite && secondsDuration>0 ? secondsDuration:0)
        let playing=player.timeControlStatus == .playing && player.rate != 0
        if isPlaying != playing{isPlaying=playing}
    }
    func pause(){lifetime?.player.pause();refresh()}
    func seek(to seconds:Double,userInitiated:Bool=true) {
        guard seconds.isFinite,let player=lifetime?.player else{return}
        let target=duration>0 ? min(duration,max(0,seconds)):max(0,seconds)
        if userInitiated{transport.recordUserIntent()}
        seekGeneration &+= 1
        let generation=generation,seek=seekGeneration,item=player.currentItem
        seekInternally(on:player,to:CMTime(seconds:target,preferredTimescale:600)){[weak self,weak player,weak item] _ in
            Task{@MainActor in
                guard let self,let player,self.generation==generation,self.seekGeneration==seek,
                      self.lifetime?.player === player,player.currentItem === item else{return}
                self.refresh()
            }
        }
    }
    func beginInternalSeek(on player:AVPlayer,to time:CMTime)->UUID {
        transport.begin(item:player.currentItem.map(ObjectIdentifier.init),target:time)
    }
    func finishInternalSeek(_ token:UUID,succeeded:Bool=true){transport.finish(token,succeeded:succeeded)}
    func seekInternally(on player:AVPlayer,to time:CMTime,completion:@escaping @Sendable (Bool)->Void) {
        let token=beginInternalSeek(on:player,to:time),transport=transport
        player.seek(to:time,toleranceBefore:.zero,toleranceAfter:.zero){finished in
            transport.finish(token,succeeded:finished);completion(finished)
        }
    }
    private func observeItemIfNeeded(_ item:AVPlayerItem?) {
        guard observedItem !== item else{return}
        lifetime?.clearItem();observedItem=item;itemGeneration &+= 1;seekGeneration &+= 1
        transport.observe(item.map(ObjectIdentifier.init))
        guard let item,let lifetime else{return}
        let generation=generation,itemGeneration=itemGeneration
        lifetime.itemObservations=[
            item.observe(\.duration,options:[.initial,.new]){[weak self,weak item] _,_ in
                Task{@MainActor in
                    guard let self,let item,self.generation==generation,self.itemGeneration==itemGeneration,self.observedItem === item else{return}
                    self.refresh()
                }
            },
            item.observe(\.status,options:[.new]){[weak self,weak item] _,_ in
                Task{@MainActor in
                    guard let self,let item,self.generation==generation,self.itemGeneration==itemGeneration,self.observedItem === item else{return}
                    self.refresh()
                }
            }
        ]
        for name in [Notification.Name.AVPlayerItemTimeJumped,.AVPlayerItemDidPlayToEndTime,.AVPlayerItemFailedToPlayToEndTime] {
            let transport=transport
            lifetime.itemNotifications.append(NotificationCenter.default.addObserver(forName:name,object:item,queue:nil){[weak self,weak item] _ in
                // Attribute at posting time, before the UI hop. A completed
                // internal seek's queued notification must not become a new
                // user action just because MainActor processes it later.
                if name == .AVPlayerItemTimeJumped,let item {
                    transport.timeJumped(item:ObjectIdentifier(item),time:item.currentTime())
                }
                Task{@MainActor in
                    guard let self,let item,self.generation==generation,self.itemGeneration==itemGeneration,self.observedItem === item else{return}
                    self.refresh()
                }
            })
        }
    }
    private func setTime(_ value:Double){if currentTime != value{currentTime=value}}
    private func setDuration(_ value:Double){if duration != value{duration=value}}
}

/// Notification posting can happen off the main thread. Keep its seek
/// attribution atomic; UI clock publication remains on MainActor.
private final class VideoPlaybackSeekAttribution:@unchecked Sendable {
    private struct InternalSeek {
        let token:UUID
        let item:ObjectIdentifier?
        let target:CMTime
        var completed=false
        var consumed=false
    }
    private let lock=NSLock()
    private var value:UInt64=0
    private var item:ObjectIdentifier?
    private var internalSeeks:[InternalSeek]=[]
    var revision:UInt64{lock.lock();defer{lock.unlock()};return value}
    func observe(_ item:ObjectIdentifier?){
        lock.lock();defer{lock.unlock()};self.item=item
        // Item KVO may arrive after restoration already registered its seek.
        if let item{internalSeeks.removeAll{$0.item != item}}else{internalSeeks=[]}
    }
    func recordUserIntent(){lock.lock();value &+= 1;lock.unlock()}
    func begin(item:ObjectIdentifier?,target:CMTime)->UUID {
        lock.lock();defer{lock.unlock()}
        let token=UUID();internalSeeks.append(InternalSeek(token:token,item:item,target:target))
        // Retain successful receipts until their notification arrives, but never
        // let missing framework notifications grow an unbounded history.
        if internalSeeks.count>16{internalSeeks.removeFirst(internalSeeks.count-16)}
        return token
    }
    func finish(_ token:UUID,succeeded:Bool){
        lock.lock();defer{lock.unlock()}
        guard let index=internalSeeks.firstIndex(where:{$0.token==token}) else{return}
        if !succeeded || internalSeeks[index].consumed{internalSeeks.remove(at:index)}
        else{internalSeeks[index].completed=true}
    }
    func timeJumped(item:ObjectIdentifier,time:CMTime) {
        lock.lock();defer{lock.unlock()}
        guard self.item==item else{return}
        if let index=internalSeeks.lastIndex(where:{!$0.consumed && $0.item==item && CMTimeCompare($0.target,time)==0}) {
            if internalSeeks[index].completed{internalSeeks.remove(at:index)}
            else{internalSeeks[index].consumed=true}
            return
        }
        // A genuinely different native jump supersedes old unconsumed receipts;
        // they must not hide a later user seek back to an old internal target.
        internalSeeks.removeAll{$0.completed}
        value &+= 1
    }
}

/// Cleanup is independent of MainActor deinitialization. AVPlayer requires the
/// observer token to be removed from the exact player that created it.
private final class VideoPlaybackObservationLifetime {
    let player:AVPlayer
    var periodic:Any?
    var playerObservations:[NSKeyValueObservation]=[]
    var itemObservations:[NSKeyValueObservation]=[]
    var itemNotifications:[NSObjectProtocol]=[]
    init(player:AVPlayer){self.player=player}
    func clearItem(){itemObservations.forEach{$0.invalidate()};itemObservations=[];itemNotifications.forEach{NotificationCenter.default.removeObserver($0)};itemNotifications=[]}
    func cancel(){
        clearItem();playerObservations.forEach{$0.invalidate()};playerObservations=[]
        if let periodic{player.removeTimeObserver(periodic);self.periodic=nil}
    }
    deinit{cancel()}
}

/// A separate observed overlay invalidates only the red line and its AX value.
/// The timeline's clip drawing and the rest of the editor do not run at 30 Hz.
@MainActor
struct VideoPlaybackLine:View {
    @ObservedObject var playback:VideoPlaybackObserver
    let duration:Double
    var leading:CGFloat=40
    var lineHeight:CGFloat=84
    var lineWidth:CGFloat=2
    var body:some View {
        GeometryReader{geometry in
            if playback.hasPlayer {
                let left=min(geometry.size.width,max(0,leading)),available=max(0,geometry.size.width-left)
                let fraction=duration.isFinite && duration>0 ? min(1,max(0,playback.currentTime/duration)):0
                let height=min(geometry.size.height,max(0,lineHeight))
                Color.red.frame(width:max(0,lineWidth),height:height)
                    .studioLayoutRegion("video.playhead")
                    .position(x:left+available*fraction,y:height/2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel("播放位置")
        .accessibilityValue(String(format:"%.2f 秒",playback.currentTime))
    }
}
