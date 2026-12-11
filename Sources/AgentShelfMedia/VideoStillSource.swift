// SPDX-License-Identifier: GPL-3.0-only
@preconcurrency import AVFoundation
import CoreImage
import Foundation
import ImageIO
import ObjectiveC

private var videoTemporaryResourceKey: UInt8 = 0

/// A composition still references its backing files after preparation. Copies
/// of the preview share this lease, including caption-only preview updates.
final class VideoTemporaryResourceLease: @unchecked Sendable {
    let directory: URL
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentShelf-Still-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        } catch { throw VideoRenderError.disk }
    }
    func attach(to owner: AnyObject) {
        objc_setAssociatedObject(owner, &videoTemporaryResourceKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// One reusable, silent second is stretched to the image clip's virtual trim
/// duration by AVComposition. Long stills do not allocate one frame per second
/// of the timeline or leave generated media in the material library.
enum VideoStillSource {
    static func make(source: URL, lease: VideoTemporaryResourceLease,
                     timeout: TimeInterval, onWriting: @Sendable () -> Void = {}) async throws -> URL {
        try Task.checkCancellation()
        guard source.isFileURL,
              (try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({ $0.isRegularFile == true && $0.isSymbolicLink != true }) == true,
              let input = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(input) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { throw VideoRenderError.unreadableMedia }
        guard width <= MediaLimits.imageEdge, height <= MediaLimits.imageEdge,
              Int64(width) * Int64(height) <= MediaLimits.imagePixels else {
            throw VideoRenderError.invalidRecipe("图片超过本版像素上限，请先缩小图片。")
        }
        // Decode with EXIF orientation applied; H.264 intermediates need even
        // dimensions. Downsampling is bounded independently of source metadata.
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 4096,
            kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary) else {
            throw VideoRenderError.unreadableMedia
        }
        try Task.checkCancellation()
        let w = max(2, image.width / 2 * 2), h = max(2, image.height / 2 * 2)
        var storage: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &storage) == kCVReturnSuccess,
              let buffer = storage else { throw VideoRenderError.exportFailed }
        let context = CIContext(options: [.cacheIntermediates: false])
        let pixels = CIImage(cgImage: image).transformed(by: CGAffineTransform(scaleX: CGFloat(w) / CGFloat(image.width), y: CGFloat(h) / CGFloat(image.height)))
        context.render(pixels.composited(over: CIImage(color: .black).cropped(to: pixels.extent)), to: buffer,
            bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        try Task.checkCancellation()
        let output = lease.directory.appendingPathComponent(UUID().uuidString + ".mp4")
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: output, fileType: .mp4) }
        catch { throw VideoRenderError.disk }
        writer.movieTimeScale = 60_000
        // Untagged H.264 is interpreted differently by live composition and
        // MP4 export (notably SD matrix defaults). Name the encoding space so
        // both paths carry the same transfer function, primaries and matrix.
        let track = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoExpectedSourceFrameRateKey: 30, AVVideoMaxKeyFrameIntervalKey: 30]])
        track.mediaTimeScale = 60_000
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: track, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(track) else { throw VideoRenderError.unsupportedExport }
        writer.add(track)
        let box = VideoStillWriterBox(writer), deadline = ProcessInfo.processInfo.systemUptime + timeout
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation(); try box.start(); onWriting()
                for index in 0..<30 {
                    while !track.isReadyForMoreMediaData {
                        try Task.checkCancellation()
                        guard ProcessInfo.processInfo.systemUptime < deadline else { throw VideoRenderError.timedOut }
                        guard writer.status == .writing else { throw VideoRenderError.exportFailed }
                        try await Task.sleep(for: .milliseconds(2))
                    }
                    try Task.checkCancellation()
                    guard ProcessInfo.processInfo.systemUptime < deadline else { throw VideoRenderError.timedOut }
                    guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index * 2_000), timescale: 60_000)) else {
                        throw VideoRenderError.exportFailed
                    }
                }
                writer.endSession(atSourceTime: CMTime(value: 60_000, timescale: 60_000)); track.markAsFinished()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { await writer.finishWriting() }
                    group.addTask {
                        let remaining = deadline - ProcessInfo.processInfo.systemUptime
                        guard remaining > 0 else { box.cancel(); throw VideoRenderError.timedOut }
                        try await Task.sleep(for: .seconds(remaining)); box.cancel(); throw VideoRenderError.timedOut
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
                try Task.checkCancellation()
                guard writer.status == .completed else { throw VideoRenderError.exportFailed }
            } onCancel: { box.cancel() }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
            return output
        } catch {
            box.cancel(); try? FileManager.default.removeItem(at: output)
            try Task.checkCancellation()
            throw error
        }
    }
}

private final class VideoStillWriterBox: @unchecked Sendable {
    let writer: AVAssetWriter
    private let lock = NSLock()
    private var cancelled = false
    private var started = false
    init(_ writer: AVAssetWriter) { self.writer = writer }
    func start() throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }
        guard writer.startWriting() else { throw VideoRenderError.exportFailed }
        writer.startSession(atSourceTime: .zero); started = true
    }
    func cancel() {
        lock.lock(); cancelled = true
        let active = started && writer.status == .writing
        lock.unlock()
        if active { writer.cancelWriting() }
    }
}
