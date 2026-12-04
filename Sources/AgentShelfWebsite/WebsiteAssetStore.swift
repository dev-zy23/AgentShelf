import Foundation
import CryptoKit
import Darwin
import ImageIO
import AgentShelfCore

/// Private immutable originals. A manifest holds only their verified descriptor;
/// typing and draft autosave never encode or duplicate image bytes.
public actor WebsiteAssetStore {
    private let directory: URL
    public init(directory: URL = AppPaths.applicationSupport.appendingPathComponent("WebsiteAssets", isDirectory: true)) {
        self.directory = directory.standardizedFileURL
    }

    public func importImage(data: Data, mimeType: String) throws -> UniversalWebsiteAsset {
        try Task.checkCancellation()
        let descriptor = try Self.inspect(data, mimeType: mimeType, decode: true)
        return try WebsitePrivateFiles.withLock(directory: directory) {
            try Task.checkCancellation()
            let file = privateURL(for: descriptor)
            var metadata = stat()
            if lstat(file.path, &metadata) == 0 {
                guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw WebsiteSourceError.invalidPath }
                let existing = try WebsitePrivateFiles.read(url: file, limit: WebsiteLimits.resourceBytes)
                guard existing == data else { throw WebsiteSourceError.changed }
            } else {
                guard errno == ENOENT else { throw WebsiteSourceError.disk }
                try WebsitePrivateFiles.writeAtomic(data, to: file)
            }
            return descriptor
        }
    }

    public func data(for asset: UniversalWebsiteAsset) throws -> Data {
        try UniversalWebsiteDocument.validate(asset: asset)
        return try WebsitePrivateFiles.withLock(directory: directory) {
            try Task.checkCancellation()
            let value = try WebsitePrivateFiles.read(url: privateURL(for: asset), limit: WebsiteLimits.resourceBytes)
            // Recheck content addressing and metadata before exposing a resource
            // to the preview or a source change set. No full decode on autosave.
            guard try Self.inspect(value, mimeType: asset.mimeType, decode: false) == asset else { throw WebsiteSourceError.changed }
            return value
        }
    }

    private func privateURL(for asset: UniversalWebsiteAsset) -> URL {
        directory.appendingPathComponent((asset.path as NSString).lastPathComponent)
    }

    private static func inspect(_ data: Data, mimeType: String, decode: Bool) throws -> UniversalWebsiteAsset {
        guard !data.isEmpty else { throw WebsiteSourceError.invalidContent }
        guard data.count <= WebsiteLimits.resourceBytes else { throw WebsiteSourceError.oversized }
        let formats: [String: (suffix: String, types: Set<String>)] = [
            "image/png": ("png", ["public.png"]),
            "image/jpeg": ("jpg", ["public.jpeg"]),
            "image/webp": ("webp", ["org.webmproject.webp", "public.webp"])
        ]
        guard let format = formats[mimeType],
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source) as String?, format.types.contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        else { throw WebsiteSourceError.invalidContent }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let asset = UniversalWebsiteAsset(id: digest, path: "agentshelf-assets/" + digest + "." + format.suffix,
            mimeType: mimeType, width: width, height: height, byteCount: data.count)
        // Enforce dimensions before asking ImageIO to allocate decoded pixels.
        try UniversalWebsiteDocument.validate(asset: asset)
        if decode {
            guard let image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary), image.width == width, image.height == height,
                CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw WebsiteSourceError.invalidContent }
        }
        return asset
    }
}
