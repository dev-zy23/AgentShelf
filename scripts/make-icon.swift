#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

enum IconError: Error, CustomStringConvertible {
    case usage, sourceMissing(String), invalidSource(String), graphics, png
    var description: String {
        switch self {
        case .usage: return "Usage: swift scripts/make-icon.swift PATH/AppIcon.iconset [PATH/master.png]"
        case .sourceMissing(let path): return "Could not read the app icon master PNG: \(path)"
        case .invalidSource(let path): return "The app icon master must be a decodable square PNG at least 1024 × 1024 pixels: \(path)"
        case .graphics: return "Could not create an AppKit bitmap context."
        case .png: return "Could not encode an icon as PNG."
        }
    }
}

struct IconMaster {
    let data: Data
    let image: NSImage
    let colorSpace: CGColorSpace
    let pixels: Int

    init(url: URL) throws {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch { throw IconError.sourceMissing(url.path) }
        let pngSignature = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        guard data.starts(with: pngSignature), let bitmap = NSBitmapImageRep(data: data),
              bitmap.pixelsWide >= 1024, bitmap.pixelsWide == bitmap.pixelsHigh,
              let cgImage = bitmap.cgImage else { throw IconError.invalidSource(url.path) }
        self.data = data
        pixels = bitmap.pixelsWide
        image = NSImage(cgImage: cgImage, size: NSSize(width: pixels, height: pixels))
        if let sourceSpace = cgImage.colorSpace, sourceSpace.model == .rgb {
            colorSpace = sourceSpace
        } else {
            colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        }
    }
}

func iconPNG(master: IconMaster, pixels: Int) throws -> Data {
    // Preserve the master byte-for-byte when an output matches its dimensions.
    if pixels == master.pixels { return master.data }
    guard let bitmap = CGContext(data: nil, width: pixels, height: pixels,
        bitsPerComponent: 8, bytesPerRow: 0, space: master.colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw IconError.graphics }
    let context = NSGraphicsContext(cgContext: bitmap, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    defer { NSGraphicsContext.restoreGraphicsState() }
    context.imageInterpolation = .high
    context.shouldAntialias = true
    bitmap.interpolationQuality = .high
    let side = CGFloat(pixels)
    let canvas = NSRect(x: 0, y: 0, width: side, height: side)
    bitmap.clear(canvas)
    // The master owns its shape, padding, shadow and centering. Scale the complete
    // square directly; adding another mask or inset would change the artwork.
    master.image.draw(in: canvas, from: .zero, operation: .copy, fraction: 1)
    context.flushGraphics()
    guard let image = bitmap.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { throw IconError.png }
    return data
}

do {
    guard (2...3).contains(CommandLine.arguments.count) else { throw IconError.usage }
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    guard directory.pathExtension == "iconset" else { throw IconError.usage }
    let projectRoot = URL(fileURLWithPath: #filePath).standardizedFileURL.resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent()
    let masterURL = CommandLine.arguments.count == 3
        ? URL(fileURLWithPath: CommandLine.arguments[2])
        : projectRoot.appendingPathComponent("assets/app-icon-v1.png")
    let master = try IconMaster(url: masterURL)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        for multiplier in [1, 2] {
            let suffix = multiplier == 2 ? "@2x" : ""
            let output = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
            try autoreleasepool { try iconPNG(master: master, pixels: size * multiplier).write(to: output, options: .atomic) }
        }
    }
    print("Generated 10 icon images from \(masterURL.lastPathComponent): \(directory.path)")
} catch {
    let message = (error as? IconError)?.description ?? "Could not write icon images. Check the output directory and permissions."
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
