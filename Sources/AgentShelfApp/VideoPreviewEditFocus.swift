import Foundation
import AgentShelfMedia

/// Identify the edited element by its stable ID, without relying on row order
/// or using a wall-clock estimate of the player's position.
enum VideoPreviewEditFocus {
    static func range(from old:VideoRecipe,to value:VideoRecipe,assets:[MediaAsset])->ClosedRange<Double>? {
        func range(_ start:Double,_ end:Double)->ClosedRange<Double>? {
            guard start.isFinite,end.isFinite,start>=0,end>start else{return nil};return start...end
        }
        let texts=Dictionary(old.texts.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        if let changed=value.texts.first(where:{texts[$0.id] != $0}) {return range(changed.start,changed.end)}
        let sources=Dictionary(assets.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let clips=Dictionary(old.clips.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        let order=old.clips.map(\.id)
        var cursor=0.0
        for (index,clip) in value.clips.enumerated() {
            let length=max(0,(clip.trimEnd ?? sources[clip.assetID]?.duration ?? 0)-clip.trimStart)/max(0.25,clip.speed)
            if clips[clip.id] != clip || (order.indices.contains(index) && order[index] != clip.id) {
                return range(cursor,cursor+length)
            }
            cursor += length
        }
        let audio=Dictionary(old.audioClips.map{($0.id,$0)},uniquingKeysWith:{first,_ in first})
        if let changed=value.audioClips.first(where:{audio[$0.id] != $0}) {
            return range(changed.start,changed.start+max(0,(changed.trimEnd ?? sources[changed.assetID]?.duration ?? 0)-changed.trimStart))
        }
        return nil
    }
}
