import AgentShelfMedia
import SwiftUI

/// Rows follow audio-clip identities rather than roles or source assets: two
/// uses of the same recording must remain independently visible and editable.
struct VideoTimelineLayout {
    struct Block {
        let start: Double
        let length: Double
        let label: String
        let color: Color
    }
    struct Row: Identifiable {
        let id: String
        let label: String
        let detail: String
        let blocks: [Block]
    }
    static let leading: CGFloat = 62
    static let rowHeight: CGFloat = 22
    let rows: [Row]
    var contentHeight: CGFloat { CGFloat(rows.count) * Self.rowHeight }
    var viewportHeight: CGFloat { min(contentHeight, 132) + 10 }

    init(recipe: VideoRecipe, duration: Double, clipDurations: [Double], assets: [MediaAsset]) {
        let total = duration.isFinite ? max(0, duration) : 0
        let catalog = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var cursor = 0.0, pictures: [Block] = []
        for (index, length) in clipDurations.enumerated() where length.isFinite && length > 0 {
            pictures.append(Block(start: cursor, length: length, label: "片段 \(index + 1)", color: .blue))
            cursor += length
        }
        var result = [Row(id: "picture", label: "画面", detail: "视频片段；原声在画面参数中调整", blocks: pictures)]
        for (index, audio) in recipe.audioClips.enumerated() {
            let name = catalog[audio.assetID]?.displayName ?? "素材不可用"
            let end = audio.trimEnd ?? catalog[audio.assetID]?.duration ?? total
            let length = end.isFinite && audio.trimStart.isFinite ? max(0, end - audio.trimStart) : 0
            let audibleEnd = min(total, audio.start + length)
            let range = audio.start.isFinite && audibleEnd > audio.start
                ? String(format: "%.2f–%.2f 秒", audio.start, audibleEnd) : "超出成片范围"
            let muted = audio.volume == 0 ? " · 静音" : ""
            let title = "\(audio.role.label) \(index + 1)"
            result.append(Row(id: "audio." + audio.id, label: title, detail: "\(title) · \(name) · \(range)\(muted)",
                blocks: [Block(start: audio.start, length: length, label: name + muted,
                    color: audio.role == .narration ? .orange : audio.role == .music ? .purple : .green)]))
        }
        if recipe.audioClips.isEmpty {
            result.append(Row(id: "empty-audio", label: "音轨", detail: "尚未添加独立音轨", blocks: []))
        }
        result.append(Row(id: "text", label: "文字", detail: "独立标题与字幕",
            blocks: recipe.texts.map { Block(start: $0.start, length: $0.end - $0.start, label: "文字", color: .yellow) }))
        rows = result
    }
}

@MainActor
struct VideoTimelineStrip: View {
    let recipe: VideoRecipe
    let duration: Double
    let clipDurations: [Double]
    let playback: VideoPlaybackObserver
    var assets: [MediaAsset] = []

    var body: some View {
        let layout = VideoTimelineLayout(recipe: recipe, duration: duration, clipDurations: clipDurations, assets: assets)
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    ForEach(layout.rows) { row in
                        HStack(spacing: 0) {
                            Text(row.label).font(.caption2).lineLimit(1)
                                .frame(width: VideoTimelineLayout.leading, alignment: .leading)
                            Canvas { context, size in
                                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.06)))
                                guard duration.isFinite, duration > 0, size.width > 0 else { return }
                                for block in row.blocks {
                                    guard block.start.isFinite, block.length.isFinite, block.length > 0 else { continue }
                                    let begin = max(0, min(duration, block.start))
                                    let end = max(begin, min(duration, block.start + block.length))
                                    guard end > begin else { continue }
                                    let rect = CGRect(x: begin / duration * size.width, y: 1,
                                        width: max(1, (end - begin) / duration * size.width - 1), height: 16)
                                    context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(block.color.opacity(0.5)))
                                    if rect.width > 45 {
                                        var clipped = context
                                        clipped.clip(to: Path(rect.insetBy(dx: 3, dy: 0)))
                                        clipped.draw(Text(block.label).font(.caption2).foregroundColor(.black), at: CGPoint(x: rect.midX, y: rect.midY))
                                    }
                                }
                            }.frame(height: 18)
                        }
                        .frame(height: VideoTimelineLayout.rowHeight)
                        .studioLayoutRegion("video.timeline.row." + row.id)
                        .help(row.detail)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(row.detail)
                    }
                }
                .overlay(alignment: .topLeading) {
                    VideoPlaybackLine(playback: playback, duration: duration, leading: VideoTimelineLayout.leading,
                        lineHeight: layout.contentHeight - 4, lineWidth: 2)
                }
                .contentShape(Rectangle())
                .overlay {
                    GeometryReader { geometry in
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                                guard duration.isFinite, duration > 0 else { return }
                                let fraction = min(1, max(0, (value.location.x - VideoTimelineLayout.leading) /
                                    max(1, geometry.size.width - VideoTimelineLayout.leading)))
                                playback.seek(to: fraction * duration)
                            })
                            .allowsHitTesting(playback.hasPlayer)
                    }
                }
            }.frame(maxHeight: .infinity)
                .studioLayoutRegion("video.timeline.viewport")
            HStack {
                Spacer()
                Text(String(format: "%.2f 秒", duration.isFinite ? duration : 0)).font(.system(size: 9))
            }.frame(height: 10)
                .studioLayoutRegion("video.timeline.duration")
        }
        .foregroundStyle(.black)
        .frame(height: layout.viewportHeight)
        .accessibilityLabel("视频多轨时间线")
    }
}
