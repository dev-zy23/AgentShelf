import Foundation
import CryptoKit
import Darwin
import ImageIO
import AVFoundation
import UniformTypeIdentifiers
import AgentShelfCore

/// Local immutable files and revision-checked editing documents. Website
/// budgets deliberately do not apply to full-resolution photos or movies.
public actor MediaLibrary {
    public let directory: URL
    public let cacheDirectory: URL
    public init(directory: URL = AppPaths.applicationSupport.appendingPathComponent("MediaLibrary", isDirectory: true),
                cacheDirectory: URL = AppPaths.cacheDirectory.appendingPathComponent("Media", isDirectory: true)) {
        self.directory=directory.standardizedFileURL; self.cacheDirectory=cacheDirectory.standardizedFileURL
    }
    private func folder(_ name: String) throws -> URL {
        try MediaFiles.directory(directory)
        let result=directory.appendingPathComponent(name, isDirectory: true); try MediaFiles.directory(result); return result
    }
    private func records<T: Decodable & Identifiable>(_ type: T.Type, folder name: String) throws -> [T] where T.ID == String {
        let url=try folder(name)
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.map { file in
                try MediaFiles.validateID(file.deletingPathExtension().lastPathComponent)
                let value = try JSONDecoder().decode(type, from: MediaFiles.read(file))
                guard value.id == file.deletingPathExtension().lastPathComponent else { throw MediaError.disk }
                return value
            }
    }
    private func record<T: Decodable & Identifiable>(_ type: T.Type, id: String, folder name: String) throws -> T where T.ID == String {
        try MediaFiles.validateID(id)
        let value = try JSONDecoder().decode(type, from: MediaFiles.read(try folder(name).appendingPathComponent(id+".json")))
        guard value.id == id else { throw MediaError.disk }
        return value
    }
    private func put<T: Encodable>(_ value: T, id: String, folder name: String) throws {
        try MediaFiles.validateID(id)
        try MediaFiles.atomicWrite(MediaFiles.encode(value), to: try folder(name).appendingPathComponent(id+".json"))
    }
    public func listAssets() throws -> [MediaAsset] {
        try MediaFiles.withLock(directory: directory) { try records(MediaAsset.self, folder: "assets").sorted { $0.createdAt > $1.createdAt } }
    }
    public func listArtifacts() throws -> [MediaArtifact] {
        try MediaFiles.withLock(directory: directory) { try records(MediaArtifact.self, folder: "artifacts").sorted { $0.createdAt > $1.createdAt } }
    }
    public func listProjects(kind: MediaKind? = nil) throws -> [MediaProject] {
        try MediaFiles.withLock(directory: directory) {
            try records(MediaProject.self, folder: "projects").filter { kind == nil || $0.kind == kind }.sorted { $0.updatedAt > $1.updatedAt }
        }
    }
    public func project(id: String) throws -> MediaProject {
        try MediaFiles.withLock(directory: directory) { try record(MediaProject.self, id: id, folder: "projects") }
    }
    public func createProject<T: Encodable>(title: String, kind: MediaKind, assetIDs: [String], recipe: T) throws -> MediaProject {
        try MediaFiles.withLock(directory: directory) {
            let value=MediaProject(title: title, kind: kind, assetIDs: assetIDs, recipe: try MediaJSON(recipe))
            try validateProject(value)
            try put(value, id: value.id, folder: "projects"); return value
        }
    }
    public func saveProject(_ value: MediaProject, expectedRevision: Int) throws -> MediaProject {
        try MediaFiles.withLock(directory: directory) {
            let old=try record(MediaProject.self, id: value.id, folder: "projects")
            guard old.revision == expectedRevision, value.revision == expectedRevision,
                  old.kind == value.kind, old.createdAt == value.createdAt else { throw MediaError.conflict }
            try validateProject(value)
            var next=value; next.revision=old.revision+1; next.updatedAt=Date()
            try put(next, id: next.id, folder: "projects"); return next
        }
    }
    private func validateProject(_ value: MediaProject) throws {
        try MediaFiles.validateID(value.id)
        guard !value.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.title.utf8.count <= 1024,
              value.revision > 0, value.revision < Int.max, !value.assetIDs.isEmpty, value.assetIDs.count <= 256,
              Set(value.assetIDs).count == value.assetIDs.count, case .object = value.recipe else {
            throw MediaError.invalid("请填写项目名称，并选择有效素材。")
        }
        for id in value.assetIDs { _ = try record(MediaAsset.self, id: id, folder: "assets") }
        _ = try MediaFiles.encode(value)
    }
    public func assetURL(id: String) throws -> URL {
        try MediaFiles.withLock(directory: directory) {
            let a=try record(MediaAsset.self, id: id, folder: "assets")
            return try checkedFile(a.relativePath, expectedBytes: a.byteCount)
        }
    }
    public func artifactURL(id: String) throws -> URL {
        try MediaFiles.withLock(directory: directory) {
            let a=try record(MediaArtifact.self, id: id, folder: "artifacts")
            return try checkedFile(a.relativePath, expectedBytes: a.byteCount)
        }
    }
    private func checkedFile(_ path: String, expectedBytes: Int64) throws -> URL {
        let parts=path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, ["originals","renders"].contains(String(parts[0])),
              !parts[1].contains("\\"), !parts[1].hasPrefix("."), parts[1].count < 160 else { throw MediaError.disk }
        let parent=try folder(String(parts[0])), file=parent.appendingPathComponent(String(parts[1]))
        var s=stat()
        guard lstat(file.path,&s)==0, s.st_mode & mode_t(S_IFMT)==mode_t(S_IFREG), s.st_size==expectedBytes else { throw MediaError.notFound }
        return file
    }
    public func importAsset(from source: URL, displayName: String? = nil, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> MediaAsset {
        let temp=try folder("temp").appendingPathComponent(UUID().uuidString+"."+Self.safeExtension(source.pathExtension))
        defer { try? FileManager.default.removeItem(at: temp) }
        let worker=Task.detached(priority: .userInitiated) { try Self.copyAndHash(source: source, to: temp, progress: progress) }
        let copied=try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        let info=try await Self.inspect(temp)
        try Task.checkCancellation()
        return try MediaFiles.withLock(directory: directory) {
            if let old=try records(MediaAsset.self, folder: "assets").first(where: { $0.sha256 == copied.hash && $0.kind == info.kind }) {
                _ = try checkedFile(old.relativePath, expectedBytes: old.byteCount); return old
            }
            let ext=info.ext ?? Self.safeExtension(source.pathExtension)
            let name=copied.hash+"."+ext, target=try folder("originals").appendingPathComponent(name)
            try installImmutable(temp: temp, target: target, hash: copied.hash, bytes: copied.bytes)
            let value=MediaAsset(kind: info.kind, displayName: String((displayName ?? source.lastPathComponent).replacingOccurrences(of: "\0", with: "").prefix(200)),
                relativePath: "originals/"+name, sha256: copied.hash, byteCount: copied.bytes,
                width: info.width, height: info.height, duration: info.duration)
            try put(value, id: value.id, folder: "assets"); return value
        }
    }
    public func artifact(fromAssetID id: String, reuseExisting: Bool = true, displayName: String? = nil) throws -> MediaArtifact {
        try MediaFiles.withLock(directory: directory) {
            let a=try record(MediaAsset.self, id: id, folder: "assets")
            _ = try checkedFile(a.relativePath, expectedBytes: a.byteCount)
            if reuseExisting, let old=try records(MediaArtifact.self, folder: "artifacts").first(where: { $0.projectID == a.id && $0.projectRevision == 0 }) { return old }
            let value=MediaArtifact(projectID: a.id, projectRevision: 0, kind: a.kind, displayName: String((displayName ?? a.displayName).replacingOccurrences(of: "\0", with: "").prefix(200)),
                relativePath: a.relativePath, sha256: a.sha256, byteCount: a.byteCount, width: a.width, height: a.height, duration: a.duration)
            try put(value, id: value.id, folder: "artifacts"); return value
        }
    }
    public func registerArtifact(file source: URL, project snapshot: MediaProject, kind: MediaKind) async throws -> MediaArtifact {
        let temp=try folder("temp").appendingPathComponent(UUID().uuidString+"."+Self.safeExtension(source.pathExtension))
        defer { try? FileManager.default.removeItem(at: temp) }
        let worker=Task.detached(priority: .utility) { try Self.copyAndHash(source: source, to: temp, progress: { _ in }) }
        let copied=try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        let info=try await Self.inspect(temp)
        try Task.checkCancellation()
        guard info.kind == kind else { throw MediaError.invalid("导出结果的格式与项目不一致。") }
        return try MediaFiles.withLock(directory: directory) {
            let current=try record(MediaProject.self, id: snapshot.id, folder: "projects")
            guard current.revision >= snapshot.revision, current.kind == snapshot.kind, current.createdAt == snapshot.createdAt else { throw MediaError.conflict }
            let ext=info.ext ?? Self.safeExtension(source.pathExtension), name=copied.hash+"."+ext
            try installImmutable(temp: temp, target: try folder("renders").appendingPathComponent(name), hash: copied.hash, bytes: copied.bytes)
            let value=MediaArtifact(projectID: snapshot.id, projectRevision: snapshot.revision, kind: kind,
                displayName: snapshot.title+"."+ext, relativePath: "renders/"+name, sha256: copied.hash,
                byteCount: copied.bytes, width: info.width, height: info.height, duration: info.duration)
            try put(value, id: value.id, folder: "artifacts"); return value
        }
    }
    private func installImmutable(temp: URL, target: URL, hash: String, bytes: Int64) throws {
        var s=stat()
        if lstat(target.path,&s)==0 {
            guard s.st_mode & mode_t(S_IFMT)==mode_t(S_IFREG), s.st_size==bytes,
                  try Self.hashFile(target)==hash else { throw MediaError.disk }
        } else {
            guard errno==ENOENT, rename(temp.path,target.path)==0 else { throw MediaError.disk }
        }
    }
    private static func safeExtension(_ value: String) -> String {
        let v=value.lowercased(); return !v.isEmpty && v.count <= 8 && v.allSatisfy({ $0.isASCII && $0.isLetter || $0.isNumber }) ? v : "bin"
    }
    private static func copyAndHash(source: URL, to target: URL, progress: @Sendable (Double)->Void) throws -> (hash:String,bytes:Int64) {
        let fd=open(source.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK)
        guard fd>=0 else { throw MediaError.invalid("无法打开所选素材，请选择本机普通文件。") }
        let input=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer{try? input.close()}
        var before=stat()
        guard fstat(fd,&before)==0, before.st_mode & mode_t(S_IFMT)==mode_t(S_IFREG), before.st_size>0,
              before.st_size <= MediaLimits.fileBytes else { throw MediaError.invalid("请选择不超过 20 GiB 的非空媒体文件。") }
        let outFD=open(target.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
        guard outFD>=0 else{throw MediaError.disk}
        let output=FileHandle(fileDescriptor:outFD,closeOnDealloc:true);defer{try? output.close()}
        var hash=SHA256(),total:Int64=0
        while true {
            try Task.checkCancellation()
            let chunk=try input.read(upToCount:1024*1024) ?? Data();if chunk.isEmpty{break}
            total += Int64(chunk.count);guard total<=before.st_size else{throw MediaError.invalid("素材在导入期间发生变化，请重试。")}
            hash.update(data:chunk);try output.write(contentsOf:chunk);progress(Double(total)/Double(before.st_size))
        }
        var after=stat()
        guard total==before.st_size, fstat(fd,&after)==0, before.st_size==after.st_size,
              before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec else {
            throw MediaError.invalid("素材在导入期间发生变化，请重试。")
        }
        try output.synchronize()
        return(hash.finalize().map{String(format:"%02x",$0)}.joined(),total)
    }
    private static func hashFile(_ url:URL)throws->String {
        let fd=open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK);guard fd>=0 else{throw MediaError.disk}
        let input=FileHandle(fileDescriptor:fd,closeOnDealloc:true);defer{try? input.close()};var hash=SHA256()
        while true {try Task.checkCancellation();let data=try input.read(upToCount:1024*1024) ?? Data();if data.isEmpty{break};hash.update(data:data)}
        return hash.finalize().map{String(format:"%02x",$0)}.joined()
    }
    private struct Inspection {let kind:MediaKind;let ext:String?;let width:Int?;let height:Int?;let duration:Double?}
    private static func inspect(_ url:URL) async throws -> Inspection {
        if let src=CGImageSourceCreateWithURL(url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),
           let identifier=CGImageSourceGetType(src),UTType(identifier as String)?.conforms(to:.image)==true {
            guard CGImageSourceGetCount(src)==1, let p=CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
                  let w=(p[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, let h=(p[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  w>0,h>0,w<=MediaLimits.imageEdge,h<=MediaLimits.imageEdge,Int64(w)*Int64(h)<=MediaLimits.imagePixels else {
                throw MediaError.invalid("图片需要是单帧，边长不超过 16384 像素，总计不超过 6400 万像素。")
            }
            let orientation=(p[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let swap=(5...8).contains(orientation), type=CGImageSourceGetType(src) as String?
            let ext=type.flatMap{UTType($0)?.preferredFilenameExtension}
            return Inspection(kind:.image,ext:ext,width:swap ? h:w,height:swap ? w:h,duration:nil)
        }
        let asset=AVURLAsset(url:url)
        do {
            let playable=try await asset.load(.isPlayable),duration=try await asset.load(.duration).seconds
            guard playable,duration.isFinite,duration>0,duration<=24*60*60 else{throw MediaError.unsupported("无法读取此音视频，或时长超过 24 小时。")}
            let videos=try await asset.loadTracks(withMediaType:.video)
            if let track=videos.first {
                let size=try await track.load(.naturalSize), transform=try await track.load(.preferredTransform)
                let rect=CGRect(origin:.zero,size:size).applying(transform)
                return Inspection(kind:.video,ext:nil,width:Int(abs(rect.width).rounded()),height:Int(abs(rect.height).rounded()),duration:duration)
            }
            guard !(try await asset.loadTracks(withMediaType:.audio)).isEmpty else{throw MediaError.unsupported("素材没有可播放的音轨或画面。")}
            return Inspection(kind:.audio,ext:nil,width:nil,height:nil,duration:duration)
        } catch is CancellationError {throw CancellationError()}
        catch let e as MediaError {throw e}
        catch {throw MediaError.unsupported("系统无法解码此素材，请选择常见图片、MP4、MOV、WAV 或 M4A 文件。")}
    }
}
