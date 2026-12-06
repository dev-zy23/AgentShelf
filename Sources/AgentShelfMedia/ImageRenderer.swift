import AppKit
import CoreImage
import CoreText
import ImageIO
import UniformTypeIdentifiers
import Darwin

public enum ImageRenderError: Error, LocalizedError, Sendable {
    case invalidRecipe(String), invalidImage, oversized, renderFailed, exportFailed, sourceOverwrite, outputExists
    public var errorDescription: String? {
        switch self {
        case .invalidRecipe(let message): return message
        case .invalidImage: return "无法读取这张图片，请检查格式与文件是否完整。"
        case .oversized: return "图片超过本版渲染上限（\(MediaLimits.imagePixels / 1_000_000) MP、单边 \(MediaLimits.imageEdge) 像素）。"
        case .renderFailed: return "图片处理失败，原图和项目均未改变。"
        case .exportFailed: return "图片导出失败，请检查目标目录和磁盘空间。"
        case .sourceOverwrite: return "导出必须使用新文件，不能覆盖原图。"
        case .outputExists: return "目标文件已存在，请选择新的文件名；已有图片不会被覆盖。"
        }
    }
}

public enum ImageExportFormat: String, CaseIterable, Codable, Sendable { case png, jpeg }
public struct ImageRenderResult: @unchecked Sendable {
    public let cgImage: CGImage
    public var width: Int { cgImage.width }
    public var height: Int { cgImage.height }
}
public struct ImageExportResult: Sendable {
    public let url: URL
    public let width: Int
    public let height: Int
}

public actor ImageRenderer {
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let context: CIContext
    public init() {
        context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!,
                                      .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, .cacheIntermediates: false])
    }
    public func preview(sourceURL: URL, recipe: ImageRecipe, maxDimension: Int = 1600) async throws -> ImageRenderResult {
        guard (64...4096).contains(maxDimension) else { throw ImageRenderError.invalidRecipe("预览尺寸无效。") }
        return try render(sourceURL: sourceURL, recipe: recipe, maxDimension: maxDimension)
    }
    public func export(sourceURL: URL, recipe: ImageRecipe, to destination: URL, format: ImageExportFormat = .png) async throws -> ImageExportResult {
        guard destination.isFileURL, sourceURL.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL else { throw ImageRenderError.sourceOverwrite }
        var metadata = stat()
        guard lstat(destination.path, &metadata) != 0 else { throw ImageRenderError.outputExists }
        guard errno == ENOENT else { throw ImageRenderError.exportFailed }
        let rendered = try render(sourceURL: sourceURL, recipe: recipe, maxDimension: nil)
        try Task.checkCancellation()
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".agentshelf-image-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw ImageRenderError.exportFailed }
        _ = Darwin.close(descriptor)
        let image = format == .jpeg ? try flattened(rendered.cgImage) : rendered.cgImage
        let type = format == .png ? UTType.png.identifier : UTType.jpeg.identifier
        guard let output = CGImageDestinationCreateWithURL(temporary as CFURL, type as CFString, 1, nil) else { throw ImageRenderError.exportFailed }
        CGImageDestinationAddImage(output, image, [kCGImagePropertyOrientation: 1, kCGImageDestinationLossyCompressionQuality: 0.94] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw ImageRenderError.exportFailed }
        try Task.checkCancellation()
        guard chmod(temporary.path, 0o600) == 0 else { throw ImageRenderError.exportFailed }
        // Hard-link a completed same-directory temporary file: creation is
        // atomic and EEXIST can never overwrite another original or export.
        guard Darwin.link(temporary.path, destination.path) == 0 else {
            if errno == EEXIST { throw ImageRenderError.outputExists }
            throw ImageRenderError.exportFailed
        }
        return ImageExportResult(url: destination, width: image.width, height: image.height)
    }
    private func load(_ source: CGImageSource, maxDimension: Int?) throws -> CGImage {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { throw ImageRenderError.invalidImage }
        guard width <= MediaLimits.imageEdge, height <= MediaLimits.imageEdge,
              Int64(width) * Int64(height) <= Int64(MediaLimits.imagePixels) else { throw ImageRenderError.oversized }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension ?? max(width, height), kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw ImageRenderError.invalidImage }
        return image
    }
    private func render(sourceURL: URL, recipe: ImageRecipe, maxDimension: Int?) throws -> ImageRenderResult {
        try recipe.validate(); try Task.checkCancellation()
        guard sourceURL.isFileURL, let source = CGImageSourceCreateWithURL(sourceURL as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0 else { throw ImageRenderError.invalidImage }
        var image = CIImage(cgImage: try load(source, maxDimension: maxDimension))
        if recipe.autoEnhance {
            let analysis = CIImage(cgImage: try load(source, maxDimension: 1024))
            for filter in analysis.autoAdjustmentFilters(options: [.enhance: true, .redEye: false, .crop: false, .level: false]) {
                try Task.checkCancellation(); filter.setValue(image, forKey: kCIInputImageKey)
                if let result = filter.outputImage { image = result.cropped(to: image.extent) }
            }
        }
        image = adjusted(image, recipe.adjustments)
        for edit in recipe.localEdits {
            try Task.checkCancellation()
            let mask = try maskImage(edit.mask, extent: image.extent)
            let changed: CIImage
            switch edit.kind {
            case .adjustment: changed = adjusted(image, edit.adjustments)
            case .blur: changed = image.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: edit.blurRadius * max(image.extent.width, image.extent.height)]).cropped(to: image.extent)
            case .clone:
                guard let point = edit.cloneSource else { throw ImageRenderError.invalidRecipe("缺少仿制取样点。") }
                let target = edit.mask.bounds
                let dx = (target.x + target.width / 2 - point.x) * image.extent.width
                let dy = (point.y - target.y - target.height / 2) * image.extent.height
                changed = image.clampedToExtent().transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: image.extent)
            }
            image = changed.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask]).cropped(to: image.extent)
        }
        if let crop = recipe.crop {
            let rect = CGRect(x: crop.x * image.extent.width, y: (1 - crop.y - crop.height) * image.extent.height,
                              width: crop.width * image.extent.width, height: crop.height * image.extent.height).integral.intersection(image.extent)
            guard rect.width >= 1, rect.height >= 1 else { throw ImageRenderError.invalidRecipe("裁剪区域过小。") }
            image = image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        }
        for _ in 0..<recipe.quarterTurns { image = image.oriented(.right) }
        if recipe.flipHorizontal { image = image.oriented(.upMirrored) }
        if recipe.flipVertical { image = image.oriented(.downMirrored) }
        let extent = image.extent.integral
        image = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        try Task.checkCancellation()
        guard let pixels = context.createCGImage(image, from: CGRect(origin: .zero, size: extent.size), format: .RGBA8, colorSpace: colorSpace) else { throw ImageRenderError.renderFailed }
        let result = try overlayText(recipe.textLayers, on: pixels)
        try Task.checkCancellation()
        return ImageRenderResult(cgImage: result)
    }
    private func adjusted(_ image: CIImage, _ value: ImageAdjustments) -> CIImage {
        var result = image
        if value.exposure != 0 { result = result.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: value.exposure]) }
        if value.brightness != 0 || value.contrast != 1 || value.saturation != 1 {
            result = result.applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: value.brightness, kCIInputContrastKey: value.contrast, kCIInputSaturationKey: value.saturation])
        }
        if value.highlights != 0 || value.shadows != 0 { result = result.applyingFilter("CIHighlightShadowAdjust", parameters: ["inputHighlightAmount": 1 - value.highlights * 0.8, "inputShadowAmount": value.shadows]) }
        if value.temperature != 0 || value.tint != 0 { result = result.applyingFilter("CITemperatureAndTint", parameters: ["inputNeutral": CIVector(x: 6500, y: 0), "inputTargetNeutral": CIVector(x: 6500 - value.temperature * 2500, y: -value.tint * 100)]) }
        if value.vibrance != 0 { result = result.applyingFilter("CIVibrance", parameters: ["inputAmount": value.vibrance]) }
        if value.sharpness != 0 { result = result.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: value.sharpness]) }
        return result
    }
    private func maskImage(_ mask: ImageMask, extent: CGRect) throws -> CIImage {
        let width = Int(extent.width), height = Int(extent.height)
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { throw ImageRenderError.renderFailed }
        canvas.setFillColor(gray: 0, alpha: 1); canvas.fill(extent)
        canvas.setFillColor(gray: 1, alpha: 1)
        if mask.shape == .ellipse {
            canvas.fillEllipse(in: CGRect(x: mask.bounds.x * extent.width, y: (1 - mask.bounds.y - mask.bounds.height) * extent.height, width: mask.bounds.width * extent.width, height: mask.bounds.height * extent.height))
        } else {
            canvas.beginPath()
            for (index, point) in mask.points.enumerated() {
                let value = CGPoint(x: point.x * extent.width, y: (1 - point.y) * extent.height)
                if index == 0 { canvas.move(to: value) } else { canvas.addLine(to: value) }
            }
            canvas.closePath(); canvas.fillPath()
        }
        guard let image = canvas.makeImage() else { throw ImageRenderError.renderFailed }
        let result = CIImage(cgImage: image)
        return mask.feather > 0 ? result.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: mask.feather * max(extent.width, extent.height)]).cropped(to: extent) : result
    }
    private func overlayText(_ layers: [ImageTextLayer], on image: CGImage) throws -> CGImage {
        guard !layers.isEmpty else { return image }
        guard let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw ImageRenderError.renderFailed }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        for layer in layers {
            try Task.checkCancellation()
            let size = layer.fontSize * Double(image.width)
            var font = CTFontCreateWithName(layer.fontName as CFString, size, nil)
            if layer.bold, let bold = CTFontCreateCopyWithSymbolicTraits(font, size, nil, .boldTrait, .boldTrait) { font = bold }
            var alignment: CTTextAlignment = layer.alignment == .center ? .center : layer.alignment == .right ? .right : .left
            let style = withUnsafePointer(to: &alignment) { pointer in CTParagraphStyleCreate([CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: pointer)], 1) }
            let attributes: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): try color(layer.color), .init(kCTParagraphStyleAttributeName as String): style]
            let text = NSAttributedString(string: layer.text, attributes: attributes)
            let frame = layer.frame
            let rect = CGRect(x: frame.x * Double(image.width), y: (1 - frame.y - frame.height) * Double(image.height), width: frame.width * Double(image.width), height: frame.height * Double(image.height))
            let setter = CTFramesetterCreateWithAttributedString(text)
            let layout = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil)
            guard CTFrameGetVisibleStringRange(layout).length == text.length else { throw ImageRenderError.invalidRecipe("文字超出了文字框，请缩小字号或增大文字框。") }
            CTFrameDraw(layout, canvas)
        }
        guard let result = canvas.makeImage() else { throw ImageRenderError.renderFailed }; return result
    }
    private func color(_ hex: String) throws -> CGColor {
        guard let value = UInt64(hex.dropFirst(), radix: 16) else { throw ImageRenderError.invalidRecipe("颜色无效。") }
        let alpha = hex.count == 9 ? Double(value & 255) / 255 : 1
        let rgb = hex.count == 9 ? value >> 8 : value
        return CGColor(colorSpace: colorSpace, components: [Double((rgb >> 16) & 255) / 255, Double((rgb >> 8) & 255) / 255, Double(rgb & 255) / 255, alpha])!
    }
    private func flattened(_ image: CGImage) throws -> CGImage {
        guard let canvas = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw ImageRenderError.renderFailed }
        canvas.setFillColor(CGColor(gray: 1, alpha: 1)); canvas.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = canvas.makeImage() else { throw ImageRenderError.renderFailed }; return result
    }
}
