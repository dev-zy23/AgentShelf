import Foundation
import CryptoKit
import Darwin
import AgentShelfCore

public actor LocalFolderWebsiteSource: WebsiteProjectSource {
    public nonisolated let location: WebsiteLocation
    private let directory: URL
    private let lockDirectory: URL

    public init(directory: URL, lockDirectory: URL? = nil) {
        self.directory = directory.standardizedFileURL
        location = .folder(directory)
        self.lockDirectory = lockDirectory ?? AppPaths.cacheDirectory.appendingPathComponent("WebsiteLocks", isDirectory: true)
    }

    public func load() throws -> WebsiteSnapshot {
        let root = try openResourceRoot()
        defer { _ = Darwin.close(root.descriptor) }
        let data = try read(path: "content.json", root: root.descriptor, limit: WebsiteLimits.contentBytes)
        guard let content = String(data: data, encoding: .utf8) else { throw WebsiteSourceError.invalidContent }
        _ = try WebsiteDocument(content: content)
        var resources: [String: Data] = [:], total = 0
        var enumerationFailed = false
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(at: root.url, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles], errorHandler: { _, _ in enumerationFailed = true; return false })
        else { throw WebsiteSourceError.disk }
        for case let url as URL in enumerator {
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: Set(keys)) }
            catch { throw WebsiteSourceError.disk }
            guard values.isSymbolicLink != true else { throw WebsiteSourceError.invalidPath }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true, WebsiteLimits.resourceExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let prefix = root.url.path + "/"
            guard url.standardizedFileURL.path.hasPrefix(prefix) else { throw WebsiteSourceError.invalidPath }
            let path = String(url.standardizedFileURL.path.dropFirst(prefix.count))
            try validateRelativePath(path)
            guard resources.count < WebsiteLimits.resourceCount else { throw WebsiteSourceError.oversized }
            let value = try read(path: path, root: root.descriptor, limit: WebsiteLimits.resourceBytes)
            total += value.count
            guard total <= WebsiteLimits.totalResourceBytes else { throw WebsiteSourceError.oversized }
            resources[path] = value
        }
        guard !enumerationFailed else { throw WebsiteSourceError.disk }
        guard resources["index.html"] != nil else { throw WebsiteSourceError.missingResource }
        return WebsiteSnapshot(location: location, contentPath: root.contentPath, resourceRoot: root.relativePath,
            revision: digest(data), content: content, resources: resources)
    }

    public func save(content: String, expectedRevision: String, message: String) throws -> WebsiteSaveReceipt {
        guard let data = content.data(using: .utf8), data.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        return try WebsitePrivateFiles.withLock(directory: lockDirectory, name: location.id + ".lock") {
            let root = try openResourceRoot()
            defer { _ = Darwin.close(root.descriptor) }
            let before = try read(path: "content.json", root: root.descriptor, limit: WebsiteLimits.contentBytes)
            guard digest(before) == expectedRevision else { throw WebsiteSourceError.changed }
            guard let original = String(data: before, encoding: .utf8) else { throw WebsiteSourceError.invalidContent }
            let document = try WebsiteDocument(content: content, originalContent: original)
            try document.validateForSaving()
            // Coordinate with native document writers, then recheck immediately
            // before rename for editors which do not participate in coordination.
            let target = root.url.appendingPathComponent("content.json")
            guard access(target.path, W_OK) == 0 else { throw WebsiteSourceError.notWritable }
            var originalMetadata = stat()
            guard fstatat(root.descriptor, "content.json", &originalMetadata, AT_SYMLINK_NOFOLLOW) == 0,
                  originalMetadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
            else { throw WebsiteSourceError.invalidPath }
            var coordinationError: NSError?, operationError: Error?
            var saved = false
            NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordinationError) { _ in
                do {
                    try WebsitePrivateFiles.writeAtomic(data, directory: root.descriptor, name: "content.json", permissions: originalMetadata.st_mode) {
                        let latest = try read(path: "content.json", root: root.descriptor, limit: WebsiteLimits.contentBytes)
                        guard digest(latest) == expectedRevision else { throw WebsiteSourceError.changed }
                        // A directory renamed/replaced outside our process must
                        // not redirect the save away from the selected project.
                        let current = try openResourceRoot()
                        defer { _ = Darwin.close(current.descriptor) }
                        var held = stat(), fresh = stat()
                        guard fstat(root.descriptor, &held) == 0, fstat(current.descriptor, &fresh) == 0,
                              held.st_dev == fresh.st_dev, held.st_ino == fresh.st_ino,
                              root.contentPath == current.contentPath else { throw WebsiteSourceError.changed }
                    }
                    saved = true
                } catch { operationError = error }
            }
            if let operationError { throw operationError }
            guard coordinationError == nil, saved else { throw WebsiteSourceError.notWritable }
            return WebsiteSaveReceipt(location: location, revision: digest(data))
        }
    }

    private struct ResourceRoot {
        let descriptor: Int32
        let url: URL
        let relativePath: String
        let contentPath: String
    }

    private func openResourceRoot() throws -> ResourceRoot {
        let project = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard project >= 0 else { throw errno == ENOENT ? WebsiteSourceError.notFound : WebsiteSourceError.invalidPath }
        let canonical = directory.resolvingSymlinksInPath()
        let publicDirectory = openat(project, "public", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if publicDirectory >= 0 {
            let content = openat(publicDirectory, "content.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            if content >= 0 {
                _ = Darwin.close(content); _ = Darwin.close(project)
                return ResourceRoot(descriptor: publicDirectory, url: canonical.appendingPathComponent("public", isDirectory: true), relativePath: "public", contentPath: "public/content.json")
            }
            let failure = errno
            _ = Darwin.close(publicDirectory)
            if failure != ENOENT { _ = Darwin.close(project); throw WebsiteSourceError.invalidPath }
        } else if errno != ENOENT {
            _ = Darwin.close(project); throw WebsiteSourceError.invalidPath
        }
        let content = openat(project, "content.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard content >= 0 else {
            let failure = errno; _ = Darwin.close(project)
            throw failure == ENOENT ? WebsiteSourceError.unsupported : WebsiteSourceError.invalidPath
        }
        _ = Darwin.close(content)
        return ResourceRoot(descriptor: project, url: canonical, relativePath: "", contentPath: "content.json")
    }

    private func read(path: String, root: Int32, limit: Int) throws -> Data {
        try validateRelativePath(path)
        let pieces = path.split(separator: "/").map(String.init)
        var parent = dup(root)
        guard parent >= 0 else { throw WebsiteSourceError.disk }
        defer { _ = Darwin.close(parent) }
        for piece in pieces.dropLast() {
            let next = openat(parent, piece, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else { throw WebsiteSourceError.invalidPath }
            _ = Darwin.close(parent); parent = next
        }
        let descriptor = openat(parent, pieces.last!, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw errno == ENOENT ? WebsiteSourceError.missingResource : WebsiteSourceError.invalidPath }
        defer { _ = Darwin.close(descriptor) }
        return try WebsitePrivateFiles.read(descriptor: descriptor, limit: limit)
    }

    private func validateRelativePath(_ path: String) throws {
        let pieces = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.hasPrefix("/"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !pieces.isEmpty, pieces.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") })
        else { throw WebsiteSourceError.invalidPath }
    }

    private func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
