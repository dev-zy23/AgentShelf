import Foundation

public enum VideoContentMode: String, Codable, Sendable, CaseIterable { case fit, fill }
public enum VideoAudioRole: String, Codable, Sendable, CaseIterable { case narration, ambience, music }
public enum VideoTextAlignment: String, Codable, Sendable, CaseIterable { case left, center, right }
public enum VideoClipSourceKind: String, Codable, Sendable, CaseIterable { case image, video }
public enum VideoClipMotion: String, Codable, Sendable, CaseIterable { case zoomIn, zoomOut, panLeft, panRight, pop }
public enum VideoTextTransition: String, Codable, Sendable, CaseIterable { case none, pop }

public struct VideoTextAnimation: Codable, Sendable, Equatable {
    public var enter: VideoTextTransition
    public var exit: VideoTextTransition
    public var enterDuration: Double
    public var exitDuration: Double
    public init(enter: VideoTextTransition = .none, exit: VideoTextTransition = .none,
                enterDuration: Double = 0.3, exitDuration: Double = 0.3) {
        self.enter = enter; self.exit = exit
        self.enterDuration = enterDuration; self.exitDuration = exitDuration
    }
}

public struct VideoClip: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var assetID: String
    public var trimStart: Double
    public var trimEnd: Double?
    public var speed: Double
    public var rotation: Int
    /// Normalized top-left coordinates in the source's displayed orientation.
    public var crop: MediaRect
    public var contentMode: VideoContentMode
    public var originalVolume: Double
    public var fadeIn: Double
    public var fadeOut: Double
    /// Missing fields preserve the original video-only recipe encoding.
    public var sourceKind: VideoClipSourceKind?
    public var motion: VideoClipMotion?
    public var resolvedSourceKind: VideoClipSourceKind { sourceKind ?? .video }
    public init(id: String = UUID().uuidString, assetID: String, trimStart: Double = 0, trimEnd: Double? = nil,
                speed: Double = 1, rotation: Int = 0, crop: MediaRect = .init(x: 0, y: 0, width: 1, height: 1),
                contentMode: VideoContentMode = .fit, originalVolume: Double = 1, fadeIn: Double = 0, fadeOut: Double = 0,
                sourceKind: VideoClipSourceKind? = nil, motion: VideoClipMotion? = nil) {
        self.id = id; self.assetID = assetID; self.trimStart = trimStart; self.trimEnd = trimEnd
        self.speed = speed; self.rotation = rotation; self.crop = crop; self.contentMode = contentMode
        self.originalVolume = originalVolume; self.fadeIn = fadeIn; self.fadeOut = fadeOut
        self.sourceKind = sourceKind; self.motion = motion
    }
}

public struct VideoAudioClip: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var assetID: String
    public var role: VideoAudioRole
    public var start: Double
    public var trimStart: Double
    public var trimEnd: Double?
    public var volume: Double
    public var fadeIn: Double
    public var fadeOut: Double
    public init(id: String = UUID().uuidString, assetID: String, role: VideoAudioRole = .music,
                start: Double = 0, trimStart: Double = 0, trimEnd: Double? = nil,
                volume: Double = 1, fadeIn: Double = 0, fadeOut: Double = 0) {
        self.id = id; self.assetID = assetID; self.role = role; self.start = start
        self.trimStart = trimStart; self.trimEnd = trimEnd; self.volume = volume; self.fadeIn = fadeIn; self.fadeOut = fadeOut
    }
}

public struct VideoTextOverlay: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var text: String
    public var start: Double
    public var end: Double
    public var x: Double
    public var y: Double
    public var width: Double
    public var fontSize: Double
    public var colorHex: String
    public var backgroundHex: String?
    public var alignment: VideoTextAlignment
    /// Nil preserves the original Helvetica rendering and stays absent in JSON.
    public var fontName: String?
    public var animation: VideoTextAnimation?
    public var resolvedFontName: String { fontName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Helvetica" }
    public init(id: String = UUID().uuidString, text: String, start: Double = 0, end: Double = 5,
                x: Double = 0.08, y: Double = 0.78, width: Double = 0.84, fontSize: Double = 48,
                colorHex: String = "#FFFFFF", backgroundHex: String? = "#00000099",
                alignment: VideoTextAlignment = .center, fontName: String? = nil, animation: VideoTextAnimation? = nil) {
        self.id = id; self.text = text; self.start = start; self.end = end
        self.x = x; self.y = y; self.width = width; self.fontSize = fontSize
        self.colorHex = colorHex; self.backgroundHex = backgroundHex; self.alignment = alignment
        self.fontName = fontName; self.animation = animation
    }
}

/// Value semantics freeze a complete export independently of subsequent edits.
public struct VideoRecipe: Codable, Sendable, Equatable {
    public var formatVersion: Int
    public var clips: [VideoClip]
    public var audioClips: [VideoAudioClip]
    public var texts: [VideoTextOverlay]
    public var width: Int
    public var height: Int
    public var frameRate: Int
    public var coverTime: Double
    public var duckMusic: Bool
    public var duckedMusicVolume: Double
    public var duckOriginalAudio: Bool
    public init(clips: [VideoClip] = [], audioClips: [VideoAudioClip] = [], texts: [VideoTextOverlay] = [],
                width: Int = 1080, height: Int = 1920, frameRate: Int = 30, coverTime: Double = 0,
                duckMusic: Bool = true, duckedMusicVolume: Double = 0.2, duckOriginalAudio: Bool = false) {
        formatVersion = 1; self.clips = clips; self.audioClips = audioClips; self.texts = texts
        self.width = width; self.height = height; self.frameRate = frameRate; self.coverTime = coverTime
        self.duckMusic = duckMusic; self.duckedMusicVolume = duckedMusicVolume; self.duckOriginalAudio = duckOriginalAudio
    }
    public var assetIDs: [String] { Array(Set(clips.map(\.assetID) + audioClips.map(\.assetID))).sorted() }

    public func validate() throws {
        func finite(_ values: Double...) -> Bool { values.allSatisfy(\.isFinite) }
        func trim(_ start: Double, _ end: Double?) -> Bool { finite(start) && start >= 0 && (end == nil || (end!.isFinite && end! > start)) }
        func gain(_ volume: Double, _ fadeIn: Double, _ fadeOut: Double) -> Bool {
            finite(volume, fadeIn, fadeOut) && (0...1).contains(volume) && fadeIn >= 0 && fadeOut >= 0
        }
        guard formatVersion == 1, !clips.isEmpty, clips.count <= 512, audioClips.count <= 128, texts.count <= 2_048,
              (16...4096).contains(width), (16...4096).contains(height), width % 2 == 0, height % 2 == 0,
              (1...60).contains(frameRate), coverTime.isFinite, coverTime >= 0,
              duckedMusicVolume.isFinite, (0...1).contains(duckedMusicVolume)
        else { throw VideoRenderError.invalidRecipe("请添加视频片段；输出尺寸需为 16–4096 的偶数，帧率为 1–60。") }
        let ids = clips.map(\.id) + audioClips.map(\.id) + texts.map(\.id)
        guard ids.allSatisfy({ !$0.isEmpty }), Set(ids).count == ids.count else { throw VideoRenderError.invalidRecipe("时间线元素标识重复。") }
        for clip in clips {
            let c = clip.crop
            guard !clip.assetID.isEmpty, trim(clip.trimStart, clip.trimEnd), finite(clip.speed), (0.25...4).contains(clip.speed),
                  [0, 90, 180, 270].contains(clip.rotation), finite(c.x, c.y, c.width, c.height), c.x >= 0, c.y >= 0,
                  c.width > 0, c.height > 0, c.x + c.width <= 1.000_001, c.y + c.height <= 1.000_001,
                  gain(clip.originalVolume, clip.fadeIn, clip.fadeOut)
            else { throw VideoRenderError.invalidRecipe("片段的裁切、速度、时间或音量无效。") }
            if clip.resolvedSourceKind == .image {
                guard let end = clip.trimEnd, end - clip.trimStart <= 86_400 else {
                    throw VideoRenderError.invalidRecipe("图片片段需要明确的结束时间，显示时长不能超过 24 小时。")
                }
            }
        }
        for audio in audioClips {
            guard !audio.assetID.isEmpty, finite(audio.start), audio.start >= 0, trim(audio.trimStart, audio.trimEnd),
                  gain(audio.volume, audio.fadeIn, audio.fadeOut)
            else { throw VideoRenderError.invalidRecipe("音轨的起始位置、剪切范围或音量无效。") }
        }
        for text in texts {
            if let animation = text.animation {
                for (transition, duration) in [(animation.enter, animation.enterDuration), (animation.exit, animation.exitDuration)]
                    where transition != .none {
                    guard duration.isFinite, duration > 0, duration <= 10 else {
                        throw VideoRenderError.invalidRecipe("文字动画时长需大于 0 且不超过 10 秒。")
                    }
                }
            }
            if let fontName = text.fontName {
                guard !fontName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, fontName.utf8.count <= 128,
                      !fontName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw VideoRenderError.invalidRecipe("字体名称不能为空、超过 128 字节或包含控制字符。")
                }
            }
            guard !text.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.text.utf8.count <= 32_768,
                  finite(text.start, text.end, text.x, text.y, text.width, text.fontSize), text.start >= 0, text.end > text.start,
                  text.x >= 0, text.y >= 0, text.y < 1, text.width > 0, text.x + text.width <= 1.000_001,
                  (8...512).contains(text.fontSize), Self.validColor(text.colorHex), text.backgroundHex.map(Self.validColor) ?? true
            else { throw VideoRenderError.invalidRecipe("文字内容、显示时间、位置、字号或颜色无效。") }
        }
    }

    static func validColor(_ value: String) -> Bool {
        [7, 9].contains(value.utf8.count) && value.first == "#" && value.dropFirst().allSatisfy(\.isHexDigit)
    }
}

public enum VideoRenderError: Error, LocalizedError, Equatable {
    case invalidRecipe(String), missingAsset(String), unreadableMedia, missingVideo, missingAudio, unsupportedExport, outputExists, timedOut, exportFailed, disk
    public var errorDescription: String? {
        switch self {
        case .invalidRecipe(let message): return message
        case .missingAsset: return "时间线中的原始素材不可用，请从媒体库重新选择。"
        case .unreadableMedia: return "无法读取这个本机媒体文件，或剪切时间超出素材范围。"
        case .missingVideo: return "所选片段没有可读取的视频轨。"
        case .missingAudio: return "所选音频素材没有可读取的音轨。"
        case .unsupportedExport: return "当前素材组合无法导出 MP4，请检查编码格式与输出尺寸。"
        case .outputExists: return "目标文件已存在，请选择新文件名以保留已有成品。"
        case .timedOut: return "视频处理超过本次等待时间，原件和配方仍保留。"
        case .exportFailed: return "视频合成失败，原件和配方仍保留；请检查素材与可用磁盘空间。"
        case .disk: return "无法保存成品，请检查目标目录与可用磁盘空间。"
        }
    }
}
