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
    private(set) var transportRevision:UInt64=0
    private var lifetime:VideoPlaybackObservationLifetime?
    private weak var observedItem:AVPlayerItem?
    private var generation:UInt64=0
    private var itemGeneration:UInt64=0
    private var seekGeneration:UInt64=0

    func attach(_ player:AVPlayer?) {
        if lifetime?.player === player {refresh();return}
        generation &+= 1;itemGeneration &+= 1;seekGeneration &+= 1
        lifetime?.cancel();lifetime=nil;observedItem=nil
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
    func seek(to seconds:Double) {
        guard seconds.isFinite,let player=lifetime?.player else{return}
        let target=duration>0 ? min(duration,max(0,seconds)):max(0,seconds)
        transportRevision &+= 1
        seekGeneration &+= 1
        let generation=generation,seek=seekGeneration,item=player.currentItem
        player.seek(to:CMTime(seconds:target,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:.zero){[weak self,weak player,weak item] _ in
            Task{@MainActor in
                guard let self,let player,self.generation==generation,self.seekGeneration==seek,
                      self.lifetime?.player === player,player.currentItem === item else{return}
                self.refresh()
            }
        }
    }
    private func observeItemIfNeeded(_ item:AVPlayerItem?) {
        guard observedItem !== item else{return}
        lifetime?.clearItem();observedItem=item;itemGeneration &+= 1;seekGeneration &+= 1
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
            lifetime.itemNotifications.append(NotificationCenter.default.addObserver(forName:name,object:item,queue:.main){[weak self,weak item] _ in
                Task{@MainActor in
                    guard let self,let item,self.generation==generation,self.itemGeneration==itemGeneration,self.observedItem === item else{return}
                    if name == .AVPlayerItemTimeJumped{self.transportRevision &+= 1}
                    self.refresh()
                }
            })
        }
    }
    private func setTime(_ value:Double){if currentTime != value{currentTime=value}}
    private func setDuration(_ value:Double){if duration != value{duration=value}}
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
