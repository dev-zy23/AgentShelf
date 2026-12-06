import Foundation
import Darwin

public enum MediaFiles {
    public static func validateID(_ id: String) throws {
        guard UUID(uuidString: id) != nil else { throw MediaError.invalid("项目标识无效。") }
    }
    public static func directory(_ url: URL) throws {
        var s = stat()
        if lstat(url.path, &s) == 0 {
            guard s.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw MediaError.disk }
        } else {
            guard errno == ENOENT else { throw MediaError.disk }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            guard lstat(url.path, &s) == 0, s.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw MediaError.disk }
        }
    }
    public static func withLock<T>(directory: URL, _ body: () throws -> T) throws -> T {
        try Self.directory(directory)
        let fd = open(directory.appendingPathComponent(".lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw MediaError.disk }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw MediaError.disk }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
    public static func read(_ url: URL, limit: Int = MediaLimits.jsonBytes) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw errno == ENOENT ? MediaError.notFound : MediaError.disk }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), s.st_size >= 0, s.st_size <= limit else { throw MediaError.disk }
        var data = Data()
        while data.count <= limit {
            let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }; data.append(chunk)
        }
        guard data.count <= limit, data.count == s.st_size else { throw MediaError.disk }
        return data
    }
    public static func atomicWrite(_ data: Data, to url: URL) throws {
        try directory(url.deletingLastPathComponent())
        let temp = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw MediaError.disk }
        var closed = false
        defer { if !closed { close(fd) }; try? FileManager.default.removeItem(at: temp) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw MediaError.disk }; offset += count
            }
        }
        guard fsync(fd) == 0 else { throw MediaError.disk }
        close(fd); closed = true
        guard rename(temp.path, url.path) == 0 else { throw MediaError.disk }
    }
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try e.encode(value)
        guard data.count <= MediaLimits.jsonBytes else { throw MediaError.invalid("项目过大，请拆成多个项目。") }
        return data
    }
}
