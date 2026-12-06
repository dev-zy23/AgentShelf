import Foundation

public struct ImagePoint: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct ImageAdjustments: Codable, Sendable, Equatable {
    public var exposure = 0.0
    public var brightness = 0.0
    public var contrast = 1.0
    public var saturation = 1.0
    public var vibrance = 0.0
    public var temperature = 0.0
    public var tint = 0.0
    public var highlights = 0.0
    public var shadows = 0.0
    public var sharpness = 0.0
    public init() {}
    public func validate() throws {
        let values = [(exposure, -4.0...4.0), (brightness, -0.5...0.5), (contrast, 0.5...1.8),
                      (saturation, 0.0...2.0), (vibrance, -1.0...1.0), (temperature, -1.0...1.0),
                      (tint, -1.0...1.0), (highlights, 0.0...1.0), (shadows, 0.0...1.0), (sharpness, 0.0...1.0)]
        guard values.allSatisfy({ $0.0.isFinite && $0.1.contains($0.0) }) else { throw ImageRenderError.invalidRecipe("图片调整参数超出范围。") }
    }
}

public enum ImagePreset: String, CaseIterable, Codable, Sendable {
    case original, naturalLight, soft, warm, clear
    public var title: String {
        switch self { case .original: return "原始"; case .naturalLight: return "自然光"; case .soft: return "柔和"; case .warm: return "微暖"; case .clear: return "清透" }
    }
    public var adjustments: ImageAdjustments {
        var value = ImageAdjustments()
        switch self {
        case .original: break
        case .naturalLight: value.exposure = 0.12; value.shadows = 0.22; value.highlights = 0.18; value.vibrance = 0.12; value.temperature = 0.04
        case .soft: value.contrast = 0.94; value.shadows = 0.13; value.highlights = 0.22; value.saturation = 0.96
        case .warm: value.temperature = 0.18; value.vibrance = 0.08; value.exposure = 0.06; value.highlights = 0.12
        case .clear: value.contrast = 1.06; value.vibrance = 0.15; value.highlights = 0.12; value.sharpness = 0.22
        }
        return value
    }
}

public struct ImageMask: Codable, Sendable, Equatable {
    public enum Shape: String, Codable, Sendable { case ellipse, polygon }
    public var shape: Shape
    public var bounds: MediaRect
    public var points: [ImagePoint]
    public var feather: Double
    public init(shape: Shape = .ellipse, bounds: MediaRect = .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5), points: [ImagePoint] = [], feather: Double = 0.015) {
        self.shape = shape; self.bounds = bounds; self.points = points; self.feather = feather
    }
    public func validate() throws {
        try ImageRecipe.validateRect(bounds)
        guard feather.isFinite, (0...0.15).contains(feather), points.count <= 512,
              points.allSatisfy(ImageRecipe.validPoint), shape != .polygon || points.count >= 3 else { throw ImageRenderError.invalidRecipe("局部选区无效。") }
        if shape == .polygon {
            let minX = points.map(\.x).min()!, maxX = points.map(\.x).max()!, minY = points.map(\.y).min()!, maxY = points.map(\.y).max()!
            guard abs(bounds.x - minX) < 0.00001, abs(bounds.y - minY) < 0.00001,
                  abs(bounds.width - (maxX - minX)) < 0.00001, abs(bounds.height - (maxY - minY)) < 0.00001 else { throw ImageRenderError.invalidRecipe("手绘选区边界与顶点不一致。") }
        }
    }
}

public struct ImageLocalEdit: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case adjustment, blur, clone }
    public var id: String
    public var kind: Kind
    public var mask: ImageMask
    public var adjustments: ImageAdjustments
    public var blurRadius: Double
    public var cloneSource: ImagePoint?
    public init(id: String = UUID().uuidString, kind: Kind, mask: ImageMask, adjustments: ImageAdjustments = .init(), blurRadius: Double = 0.012, cloneSource: ImagePoint? = nil) {
        self.id = id; self.kind = kind; self.mask = mask; self.adjustments = adjustments; self.blurRadius = blurRadius; self.cloneSource = cloneSource
    }
}

public struct ImageTextLayer: Codable, Sendable, Equatable, Identifiable {
    public enum Alignment: String, Codable, Sendable { case left, center, right }
    public var id: String
    public var text: String
    public var frame: MediaRect
    /// Fraction of output canvas width, so thumbnail and full-size export agree.
    public var fontSize: Double
    public var fontName: String
    public var bold: Bool
    public var color: String
    public var alignment: Alignment
    public init(id: String = UUID().uuidString, text: String = "输入文字", frame: MediaRect = .init(x: 0.1, y: 0.1, width: 0.8, height: 0.25), fontSize: Double = 0.04, fontName: String = "PingFang SC", bold: Bool = false, color: String = "#FFFFFF", alignment: Alignment = .left) {
        self.id = id; self.text = text; self.frame = frame; self.fontSize = fontSize; self.fontName = fontName; self.bold = bold; self.color = color; self.alignment = alignment
    }
}

public struct ImageRecipe: Codable, Sendable, Equatable {
    public var version = 1
    public var adjustments = ImageAdjustments()
    public var autoEnhance = false
    public var crop: MediaRect?
    public var quarterTurns = 0
    public var flipHorizontal = false
    public var flipVertical = false
    public var localEdits: [ImageLocalEdit] = []
    public var textLayers: [ImageTextLayer] = []
    public init() {}
    public func validate() throws {
        guard version == 1, (0...3).contains(quarterTurns), localEdits.count <= 64, textLayers.count <= 64 else { throw ImageRenderError.invalidRecipe("图片配方版本或图层数量无效。") }
        try adjustments.validate()
        if let crop { try Self.validateRect(crop) }
        var ids = Set<String>()
        for edit in localEdits {
            guard UUID(uuidString: edit.id) != nil, ids.insert(edit.id).inserted, edit.blurRadius.isFinite,
                  (0...0.1).contains(edit.blurRadius) else { throw ImageRenderError.invalidRecipe("局部调整参数无效。") }
            try edit.mask.validate(); try edit.adjustments.validate()
            if edit.kind == .clone {
                guard let point = edit.cloneSource, Self.validPoint(point) else { throw ImageRenderError.invalidRecipe("请先选择仿制取样点。") }
            }
        }
        for layer in textLayers {
            guard UUID(uuidString: layer.id) != nil, ids.insert(layer.id).inserted, layer.text.utf8.count <= 65_536,
                  !layer.text.contains("\0"), layer.fontSize.isFinite, (0.005...0.3).contains(layer.fontSize),
                  layer.fontName.utf8.count <= 256, layer.color.range(of: #"^#[0-9a-fA-F]{6}(?:[0-9a-fA-F]{2})?$"#, options: .regularExpression) != nil else { throw ImageRenderError.invalidRecipe("文字图层参数无效。") }
            try Self.validateRect(layer.frame)
        }
    }
    public static func validPoint(_ point: ImagePoint) -> Bool { point.x.isFinite && point.y.isFinite && (0...1).contains(point.x) && (0...1).contains(point.y) }
    public static func validateRect(_ rect: MediaRect) throws {
        guard [rect.x, rect.y, rect.width, rect.height].allSatisfy(\.isFinite), rect.x >= 0, rect.y >= 0,
              rect.width > 0, rect.height > 0, rect.x + rect.width <= 1.000001, rect.y + rect.height <= 1.000001 else { throw ImageRenderError.invalidRecipe("选区须位于图片范围内。") }
    }
    public func sourcePoint(fromOutput point: ImagePoint) -> ImagePoint {
        var x = flipHorizontal ? 1 - point.x : point.x, y = flipVertical ? 1 - point.y : point.y
        switch quarterTurns { case 1: (x, y) = (y, 1 - x); case 2: (x, y) = (1 - x, 1 - y); case 3: (x, y) = (1 - y, x); default: break }
        let area = crop ?? MediaRect(x: 0, y: 0, width: 1, height: 1)
        return ImagePoint(x: min(1, max(0, area.x + x * area.width)), y: min(1, max(0, area.y + y * area.height)))
    }
}
