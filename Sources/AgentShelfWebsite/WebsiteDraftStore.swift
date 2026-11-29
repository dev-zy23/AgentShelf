import Foundation
import CryptoKit
import Darwin
import AgentShelfCore

public struct WebsiteDraft: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let location: WebsiteLocation
    public let contentPath: String
    public let baseRevision: String
    public let baseContent: String
    public let content: String
    public let savedAt: Date
    public let receipt: WebsiteSaveReceipt?
    public var hasChanges: Bool { content != baseContent }
    public init(id: String, location: WebsiteLocation, contentPath: String, baseRevision: String,
                baseContent: String, content: String, savedAt: Date, receipt: WebsiteSaveReceipt? = nil) {
        self.id = id; self.location = location; self.contentPath = contentPath; self.baseRevision = baseRevision
        self.baseContent = baseContent; self.content = content; self.savedAt = savedAt; self.receipt = receipt
    }
    private enum CodingKeys: String, CodingKey { case id, location, contentPath, baseRevision, baseContent, content, savedAt, receipt, hasChanges }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        location = try values.decode(WebsiteLocation.self, forKey: .location)
        contentPath = try values.decode(String.self, forKey: .contentPath)
        baseRevision = try values.decode(String.self, forKey: .baseRevision)
        baseContent = try values.decode(String.self, forKey: .baseContent)
        content = try values.decode(String.self, forKey: .content)
        savedAt = try values.decode(Date.self, forKey: .savedAt)
        receipt = try values.decodeIfPresent(WebsiteSaveReceipt.self, forKey: .receipt)
    }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(location, forKey: .location)
        try values.encode(contentPath, forKey: .contentPath); try values.encode(baseRevision, forKey: .baseRevision)
        try values.encode(baseContent, forKey: .baseContent); try values.encode(content, forKey: .content)
        try values.encode(savedAt, forKey: .savedAt); try values.encodeIfPresent(receipt, forKey: .receipt)
        try values.encode(hasChanges, forKey: .hasChanges)
    }
}

public struct WebsiteDraftSummary: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let location: WebsiteLocation
    public let contentPath: String
    public let savedAt: Date
    public let hasChanges: Bool
    public let receipt: WebsiteSaveReceipt?
    public init(id: String, location: WebsiteLocation, contentPath: String, savedAt: Date, hasChanges: Bool, receipt: WebsiteSaveReceipt?) {
        self.id = id; self.location = location; self.contentPath = contentPath; self.savedAt = savedAt
        self.hasChanges = hasChanges; self.receipt = receipt
    }
}

public actor WebsiteDraftStore {
    private let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    public init(directory: URL = AppPaths.applicationSupport.appendingPathComponent("WebsiteDrafts", isDirectory: true)) {
        self.directory = directory.standardizedFileURL
    }

    public func save(snapshot: WebsiteSnapshot, content: String) throws -> WebsiteDraft {
        try Task.checkCancellation()
        try Self.validatePath(snapshot.contentPath)
        guard !snapshot.revision.isEmpty else { throw WebsiteSourceError.badDraft }
        _ = try WebsiteDocument(content: content, originalContent: snapshot.content)
        let id = Self.identifier(location: snapshot.location, contentPath: snapshot.contentPath)
        return try WebsitePrivateFiles.withLock(directory: directory) {
            try Task.checkCancellation()
            let existing = try existingDraft(id: id)
            if let existing, existing.receipt != nil, existing.baseRevision != snapshot.revision {
                // A GUI still holding the pre-submission snapshot must first adopt
                // the Agent's new base, rather than roll its receipt back.
                throw WebsiteSourceError.badDraft
            }
            let value = WebsiteDraft(id: id, location: snapshot.location, contentPath: snapshot.contentPath,
                baseRevision: snapshot.revision, baseContent: snapshot.content, content: content,
                savedAt: Date(), receipt: existing?.receipt)
            try write(value)
            return value
        }
    }

    public func draft(id: String) throws -> WebsiteDraft {
        try Self.validateID(id)
        return try WebsitePrivateFiles.withLock(directory: directory) {
            guard let value = try existingDraft(id: id) else { throw WebsiteSourceError.notFound }
            return value
        }
    }

    public func list() throws -> [WebsiteDraftSummary] {
        try WebsitePrivateFiles.withLock(directory: directory) {
            let urls: [URL]
            do { urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) }
            catch { throw WebsiteSourceError.disk }
            return try urls.filter { $0.pathExtension == "json" }.map { url in
                let id = url.deletingPathExtension().lastPathComponent
                try Self.validateID(id)
                let data = try WebsitePrivateFiles.read(url: url, limit: 16 * WebsiteLimits.contentBytes)
                guard let value = try? decoder.decode(WebsiteDraftSummary.self, from: data), value.id == id,
                      Self.identifier(location: value.location, contentPath: value.contentPath) == id
                else { throw WebsiteSourceError.badDraft }
                return value
            }.sorted { $0.savedAt == $1.savedAt ? $0.id < $1.id : $0.savedAt > $1.savedAt }
        }
    }

    public func markSubmitted(id: String, expectedContent: String, receipt: WebsiteSaveReceipt) throws -> WebsiteDraft {
        try Self.validateID(id)
        return try WebsitePrivateFiles.withLock(directory: directory) {
            guard let existing = try existingDraft(id: id) else { throw WebsiteSourceError.notFound }
            guard existing.content == expectedContent, existing.location == receipt.location, !receipt.revision.isEmpty
            else { throw WebsiteSourceError.badDraft }
            let value = WebsiteDraft(id: existing.id, location: existing.location, contentPath: existing.contentPath,
                baseRevision: receipt.revision, baseContent: existing.content, content: existing.content,
                savedAt: Date(), receipt: receipt)
            try write(value)
            return value
        }
    }

    /// Removal is an explicit user action; drafts are never evicted as a cache.
    public func remove(id: String) throws {
        try Self.validateID(id)
        try WebsitePrivateFiles.withLock(directory: directory) {
            let url = directory.appendingPathComponent(id + ".json")
            _ = try WebsitePrivateFiles.read(url: url, limit: 16 * WebsiteLimits.contentBytes)
            guard Darwin.unlink(url.path) == 0 else { throw WebsiteSourceError.disk }
        }
    }

    public func adoptSnapshot(_ snapshot: WebsiteSnapshot, id: String, expectedContent: String, expectedReceipt: WebsiteSaveReceipt?) throws -> WebsiteDraft {
        try Self.validateID(id)
        _ = try WebsiteDocument(content: snapshot.content)
        return try WebsitePrivateFiles.withLock(directory: directory) {
            guard let current = try existingDraft(id: id), !current.hasChanges,
                  current.content == expectedContent, current.receipt == expectedReceipt,
                  current.location == snapshot.location, current.contentPath == snapshot.contentPath
            else { throw WebsiteSourceError.badDraft }
            let value = WebsiteDraft(id: id, location: snapshot.location, contentPath: snapshot.contentPath,
                baseRevision: snapshot.revision, baseContent: snapshot.content, content: snapshot.content, savedAt: Date())
            try write(value)
            return value
        }
    }

    public func rebasePendingAfterSubmission(id: String, expectedContent: String, expectedBaseRevision: String,
        submittedContent: String, receipt: WebsiteSaveReceipt) throws -> WebsiteDraft {
        try Self.validateID(id)
        return try WebsitePrivateFiles.withLock(directory: directory) {
            guard let current = try existingDraft(id: id), current.content == expectedContent,
                  current.baseRevision == expectedBaseRevision, current.location == receipt.location
            else { throw WebsiteSourceError.badDraft }
            _ = try WebsiteDocument(content: current.content, originalContent: submittedContent)
            let value = WebsiteDraft(id: current.id, location: current.location, contentPath: current.contentPath,
                baseRevision: receipt.revision, baseContent: submittedContent, content: current.content,
                savedAt: Date(), receipt: receipt)
            try write(value)
            return value
        }
    }

    private func existingDraft(id: String) throws -> WebsiteDraft? {
        let url = directory.appendingPathComponent(id + ".json")
        let data: Data
        do { data = try WebsitePrivateFiles.read(url: url, limit: 16 * WebsiteLimits.contentBytes) }
        catch WebsiteSourceError.notFound { return nil }
        guard let value = try? decoder.decode(WebsiteDraft.self, from: data), value.id == id,
              Self.identifier(location: value.location, contentPath: value.contentPath) == id,
              !value.baseRevision.isEmpty, value.receipt == nil || value.receipt?.location == value.location
        else { throw WebsiteSourceError.badDraft }
        try Self.validatePath(value.contentPath)
        _ = try WebsiteDocument(content: value.content, originalContent: value.baseContent)
        return value
    }

    private func write(_ value: WebsiteDraft) throws {
        do {
            let data = try encoder.encode(value)
            try WebsitePrivateFiles.writeAtomic(data, to: directory.appendingPathComponent(value.id + ".json"))
        } catch let error as WebsiteSourceError { throw error }
        catch { throw WebsiteSourceError.disk }
    }

    private static func identifier(location: WebsiteLocation, contentPath: String) -> String {
        SHA256.hash(data: Data((location.id + "\n" + contentPath).utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func validateID(_ id: String) throws {
        guard id.count == 64, id.unicodeScalars.allSatisfy(CharacterSet(charactersIn: "0123456789abcdef").contains)
        else { throw WebsiteSourceError.badDraft }
    }
    private static func validatePath(_ path: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.hasPrefix("/"), !path.contains("\\"), !parts.isEmpty,
              path.utf8.count <= 4096, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }), parts.last == "content.json"
        else { throw WebsiteSourceError.invalidPath }
    }
}

/// Shared only by the website persistence implementations. Lock files are stable
/// inodes; the JSON being atomically replaced is deliberately not the lock inode.
enum WebsitePrivateFiles {
    static func withLock<T>(directory: URL, name: String = ".lock", operation: () throws -> T) throws -> T {
        var metadata = stat()
        if lstat(directory.path, &metadata) == 0 {
            guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw WebsiteSourceError.invalidPath }
        } else if errno != ENOENT { throw WebsiteSourceError.disk }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch { throw WebsiteSourceError.disk }
        let descriptor = Darwin.open(directory.appendingPathComponent(name).path, O_RDWR | O_CREAT | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw WebsiteSourceError.invalidPath }
        defer { _ = Darwin.close(descriptor) }
        var lockMetadata = stat()
        guard fstat(descriptor, &lockMetadata) == 0,
              lockMetadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw WebsiteSourceError.invalidPath }
        guard fchmod(descriptor, mode_t(0o600)) == 0 else { throw WebsiteSourceError.disk }
        while flock(descriptor, LOCK_EX) != 0 { if errno != EINTR { throw WebsiteSourceError.disk } }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try operation()
    }

    static func read(url: URL, limit: Int) throws -> Data {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw errno == ENOENT ? WebsiteSourceError.notFound : WebsiteSourceError.invalidPath }
        defer { _ = Darwin.close(descriptor) }
        return try read(descriptor: descriptor, limit: limit)
    }

    static func read(descriptor: Int32, limit: Int) throws -> Data {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw WebsiteSourceError.disk }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw WebsiteSourceError.invalidPath }
        guard metadata.st_size >= 0, metadata.st_size <= limit else { throw WebsiteSourceError.oversized }
        var result = Data(), bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            if count == 0 { return result }
            if count < 0 { if errno == EINTR { continue }; throw WebsiteSourceError.disk }
            guard result.count + count <= limit else { throw WebsiteSourceError.oversized }
            result.append(contentsOf: bytes.prefix(count))
        }
    }

    static func writeAtomic(_ data: Data, to url: URL) throws {
        let directory = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { throw WebsiteSourceError.invalidPath }
        defer { _ = Darwin.close(directory) }
        try writeAtomic(data, directory: directory, name: url.lastPathComponent)
    }

    static func writeAtomic(_ data: Data, directory: Int32, name: String, permissions: mode_t = 0o600, beforeReplace: () throws -> Void = {}) throws {
        let temporary = ".agentshelf-" + UUID().uuidString + ".tmp"
        let descriptor = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw WebsiteSourceError.disk }
        defer { _ = Darwin.close(descriptor); _ = unlinkat(directory, temporary, 0) }
        guard fchmod(descriptor, permissions & 0o777) == 0 else { throw WebsiteSourceError.disk }
        try data.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let count = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: written), buffer.count - written)
                if count < 0 { if errno == EINTR { continue }; throw WebsiteSourceError.disk }
                guard count > 0 else { throw WebsiteSourceError.disk }
                written += count
            }
        }
        guard fsync(descriptor) == 0 else { throw WebsiteSourceError.disk }
        try beforeReplace()
        guard renameat(directory, temporary, directory, name) == 0 else { throw WebsiteSourceError.disk }
        _ = fsync(directory)
    }
}
