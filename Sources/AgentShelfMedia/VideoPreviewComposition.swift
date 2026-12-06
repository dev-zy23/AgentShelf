// SPDX-License-Identifier: GPL-3.0-only
@preconcurrency import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import QuartzCore

/// The composition and its instructions are immutable copies after preparation.
/// AVPlayer owns playback; no export session or material-library write is needed.
public struct VideoPreviewComposition: @unchecked Sendable {
    public let id: UUID
    public let asset: AVComposition
    public let videoComposition: AVVideoComposition
    public let audioMix: AVAudioMix
    public let duration: Double
    public let recipe: VideoRecipe
    public let captions: [VideoCaptionLayout]
    public var canvasSize: CGSize { CGSize(width: recipe.width, height: recipe.height) }

    init(id: UUID = UUID(), asset: AVComposition, videoComposition: AVVideoComposition,
                audioMix: AVAudioMix, duration: Double, recipe: VideoRecipe, captions: [VideoCaptionLayout]) {
        self.id = id; self.asset = asset; self.videoComposition = videoComposition
        self.audioMix = audioMix; self.duration = duration; self.recipe = recipe; self.captions = captions
    }

    /// Caption edits retain the player's asset, composition and audio track IDs.
    public func updatingCaptions(recipe value: VideoRecipe) throws -> VideoPreviewComposition {
        var underlying = value
        underlying.texts = recipe.texts; underlying.coverTime = recipe.coverTime
        guard underlying == recipe else { throw VideoRenderError.invalidRecipe("画面或音轨已修改，需要更新视频预览。") }
        try value.validate()
        return VideoPreviewComposition(asset: asset, videoComposition: videoComposition, audioMix: audioMix,
            duration: duration, recipe: value, captions: try VideoCaptionRenderer.layout(recipe: value, duration: duration, previous: self))
    }
}

/// CoreAnimation coordinates: the origin is the bottom-left of the output canvas.
/// CGImage/CGColor are immutable. Every consumer creates its own mutable layers.
public struct VideoCaptionLayout: @unchecked Sendable {
    public let id: String
    public let start: Double
    public let end: Double
    public let frame: CGRect
    public let image: CGImage
    public let backgroundColor: CGColor?
    public init(id: String, start: Double, end: Double, frame: CGRect, image: CGImage, backgroundColor: CGColor?) {
        self.id = id; self.start = start; self.end = end; self.frame = frame
        self.image = image; self.backgroundColor = backgroundColor
    }

    public func makeLayer() -> CALayer {
        let layer = CALayer()
        layer.name = "agentshelf.caption." + id
        layer.frame = frame; layer.contents = image; layer.backgroundColor = backgroundColor
        layer.contentsScale = 1; layer.opacity = 0
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        let length = end - start, edge = min(0.01, length / 4) / length
        animation.values = [0, 1, 1, 0]; animation.keyTimes = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
        animation.beginTime = AVCoreAnimationBeginTimeAtZero + start
        animation.duration = length; animation.fillMode = .both; animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: "timed-caption")
        return layer
    }
}

/// One layout implementation supplies both live playback and encoded captions.
public enum VideoCaptionRenderer {
    public static func layout(recipe: VideoRecipe, duration: Double) throws -> [VideoCaptionLayout] {
        try layout(recipe: recipe, duration: duration, previous: nil)
    }

    fileprivate static func layout(recipe: VideoRecipe, duration: Double, previous: VideoPreviewComposition?) throws -> [VideoCaptionLayout] {
        try recipe.validate()
        guard duration.isFinite, duration > 0 else { throw VideoRenderError.invalidRecipe("视频预览时长无效。") }
        var cached: [String: (VideoTextOverlay, VideoCaptionLayout)] = [:]
        if let previous, previous.duration == duration, previous.canvasSize == CGSize(width: recipe.width, height: recipe.height) {
            for (text, caption) in zip(previous.recipe.texts, previous.captions) where text.id == caption.id {
                cached[text.id] = (text, caption)
            }
        }
        return try recipe.texts.map { value in
            try Task.checkCancellation()
            if let (text, caption) = cached[value.id], text == value { return caption }
            guard value.start < duration else { throw VideoRenderError.invalidRecipe("文字显示时间必须位于时间线内。") }
            let end = min(value.end, duration), font = CTFontCreateWithName(value.resolvedFontName as CFString, value.fontSize, nil)
            var alignment: CTTextAlignment = value.alignment == .left ? .left : value.alignment == .right ? .right : .center
            let paragraph = withUnsafePointer(to: &alignment) { pointer in
                let setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: pointer)
                return CTParagraphStyleCreate([setting], 1)
            }
            let attributes: [NSAttributedString.Key: Any] = [NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(value.colorHex),
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph]
            let attributed = NSAttributedString(string: value.text, attributes: attributes)
            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let width = value.width * Double(recipe.width)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(), nil,
                CGSize(width: width, height: .greatestFiniteMagnitude), nil)
            let height = min(Double(recipe.height) * (1 - value.y), max(value.fontSize * 1.4, ceil(measured.height) + value.fontSize * 0.35))
            guard let bitmap = CGContext(data: nil, width: max(1, Int(ceil(width))), height: max(1, Int(ceil(height))),
                bitsPerComponent: 8, bytesPerRow: max(1, Int(ceil(width))) * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw VideoRenderError.exportFailed }
            bitmap.textMatrix = .identity
            let path = CGPath(rect: CGRect(x: 0, y: 0, width: width, height: height), transform: nil)
            CTFrameDraw(CTFramesetterCreateFrame(framesetter, CFRange(), path, nil), bitmap)
            guard let image = bitmap.makeImage() else { throw VideoRenderError.exportFailed }
            let frame = CGRect(x: value.x * Double(recipe.width), y: Double(recipe.height) * (1 - value.y) - height, width: width, height: height)
            return VideoCaptionLayout(id: value.id, start: value.start, end: end, frame: frame,
                image: image, backgroundColor: value.backgroundHex.map(color))
        }
    }

    private static func color(_ value: String) -> CGColor {
        let digits = String(value.dropFirst()), number = UInt64(digits, radix: 16) ?? 0
        let hasAlpha = digits.count == 8
        let r = (number >> (hasAlpha ? 24 : 16)) & 255, g = (number >> (hasAlpha ? 16 : 8)) & 255
        let b = (number >> (hasAlpha ? 8 : 0)) & 255, a = hasAlpha ? number & 255 : 255
        return CGColor(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, alpha: Double(a) / 255)
    }
}
