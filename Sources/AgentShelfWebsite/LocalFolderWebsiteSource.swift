import Foundation
import CryptoKit
import Darwin
import AgentShelfCore

public actor LocalFolderWebsiteSource: WebsiteProjectSource {
    public nonisolated let location: WebsiteLocation
    private let directory: URL
    private let lockDirectory: URL
    private let assetStore: WebsiteAssetStore
    private let publicationHook: (@Sendable (String) throws -> Void)?

    public init(directory: URL, lockDirectory: URL? = nil, assetStore: WebsiteAssetStore = WebsiteAssetStore()) {
        self.directory = directory.standardizedFileURL; location = .folder(directory)
        self.lockDirectory = lockDirectory ?? AppPaths.cacheDirectory.appendingPathComponent("WebsiteLocks", isDirectory: true)
        self.assetStore = assetStore; publicationHook = nil
    }

    init(directory: URL, lockDirectory: URL, assetStore: WebsiteAssetStore,
         publicationHook: @escaping @Sendable (String) throws -> Void) {
        self.directory = directory.standardizedFileURL; location = .folder(directory)
        self.lockDirectory = lockDirectory; self.assetStore = assetStore; self.publicationHook = publicationHook
    }

    public func load() throws -> WebsiteSnapshot {
        try Task.checkCancellation()
        let root = try openResourceRoot()
        defer { _ = Darwin.close(root.descriptor) }
        var resources: [String: Data] = [:], total = 0
        var enumerationFailed = false
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(at: root.url, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles], errorHandler: { _, _ in enumerationFailed = true; return false }) else { throw WebsiteSourceError.disk }
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            let prefix = root.url.path + "/"
            guard url.standardizedFileURL.path.hasPrefix(prefix) else { throw WebsiteSourceError.invalidPath }
            let path = String(url.standardizedFileURL.path.dropFirst(prefix.count))
            if path.split(separator: "/").contains("node_modules") { enumerator.skipDescendants(); continue }
            let values: URLResourceValues
            do { values = try url.resourceValues(forKeys: Set(keys)) } catch { throw WebsiteSourceError.disk }
            guard values.isSymbolicLink != true else { throw WebsiteSourceError.invalidPath }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true, UniversalWebsitePublication.isBrowserResource(path) else { continue }
            guard resources.count < WebsiteLimits.resourceCount + 2 else { throw WebsiteSourceError.oversized }
            let value = try read(path: path, root: root.descriptor, limit: WebsiteLimits.resourceBytes)
            total += value.count
            guard total <= WebsiteLimits.totalResourceBytes + 2 * WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
            resources[path] = value
        }
        guard !enumerationFailed else { throw WebsiteSourceError.disk }
        guard resources["index.html"] != nil else { throw WebsiteSourceError.missingResource }
        let identified = try UniversalWebsitePublication.document(resources: resources, legacy: resources["content.json"],
            design: resources[UniversalWebsitePublication.manifestPath])
        resources.removeValue(forKey: identified.filename)
        guard resources.count <= WebsiteLimits.resourceCount,
              resources.values.reduce(0, { $0 + $1.count }) <= WebsiteLimits.totalResourceBytes else { throw WebsiteSourceError.oversized }
        let universal = identified.filename == UniversalWebsitePublication.manifestPath
        return WebsiteSnapshot(location: location, contentPath: root.prefix + identified.filename, resourceRoot: root.relativePath,
            revision: universal ? UniversalWebsitePublication.resourceRevision(resources: resources, content: identified.content) : digest(Data(identified.content.utf8)),
            content: identified.content, resources: resources)
    }

    public func save(content: String, expectedRevision: String, message: String) async throws -> WebsiteSaveReceipt {
        try await save(content: content, expectedRevision: expectedRevision, baseline: nil, message: message)
    }

    public func save(content: String, expectedRevision: String, baseline: WebsiteWriteBaseline?, message: String) async throws -> WebsiteSaveReceipt {
        guard content.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        let captured = try load()
        guard captured.revision == expectedRevision else { throw WebsiteSourceError.changed }
        let document = try WebsiteDocument(content: content, originalContent: captured.content)
        try document.validateForSaving()
        let validated = try document.encodedContent()
        if UniversalWebsitePublication.requiresBundle(content: validated) || UniversalWebsitePublication.requiresBundle(content: captured.content) {
            guard let baseline else { throw UniversalWebsitePublicationError.missingBaseline }
            guard baseline == WebsiteWriteBaseline(snapshot: captured) else { throw WebsiteSourceError.changed }
            let package = try await UniversalWebsitePublication.build(snapshot: captured, content: validated, assetStore: assetStore)
            return try savePackage(package, content: validated, captured: captured, baseline: baseline)
        }
        return try saveLegacy(content: validated, expectedRevision: expectedRevision)
    }

    private func saveLegacy(content: String, expectedRevision: String) throws -> WebsiteSaveReceipt {
        let data = Data(content.utf8)
        return try WebsitePrivateFiles.withLock(directory: lockDirectory, name: location.id + ".lock") {
            let root = try openResourceRoot()
            defer { _ = Darwin.close(root.descriptor) }
            let before = try read(path: "content.json", root: root.descriptor, limit: WebsiteLimits.contentBytes)
            guard digest(before) == expectedRevision else { throw WebsiteSourceError.changed }
            guard let original = String(data: before, encoding: .utf8) else { throw WebsiteSourceError.invalidContent }
            let document = try WebsiteDocument(content: content, originalContent: original)
            try document.validateForSaving()
            let target = root.url.appendingPathComponent("content.json")
            guard access(target.path, W_OK) == 0 else { throw WebsiteSourceError.notWritable }
            var metadata = stat()
            guard fstatat(root.descriptor, "content.json", &metadata, AT_SYMLINK_NOFOLLOW) == 0,
                  metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw WebsiteSourceError.invalidPath }
            var coordinationError: NSError?, operationError: Error?
            var saved = false
            NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordinationError) { _ in
                do {
                    try WebsitePrivateFiles.writeAtomic(data, directory: root.descriptor, name: "content.json", permissions: metadata.st_mode) {
                        guard try self.read(path: "content.json", root: root.descriptor, limit: WebsiteLimits.contentBytes) == before else { throw WebsiteSourceError.changed }
                        try self.checkIdentity(root)
                    }
                    saved = true
                } catch { operationError = error }
            }
            if let operationError { throw operationError }
            guard coordinationError == nil, saved else { throw WebsiteSourceError.notWritable }
            return WebsiteSaveReceipt(location: location, revision: digest(data))
        }
    }

    private struct Backup { let data: Data?; let permissions: mode_t }

    private func savePackage(_ package: UniversalWebsitePublication.Package, content: String,
                             captured: WebsiteSnapshot, baseline: WebsiteWriteBaseline) throws -> WebsiteSaveReceipt {
        try WebsitePrivateFiles.withLock(directory: lockDirectory, name: location.id + ".lock") {
            try Task.checkCancellation()
            let current = try load()
            guard current.contentPath == captured.contentPath, current.revision == captured.revision,
                  WebsiteWriteBaseline(snapshot: current) == baseline else { throw WebsiteSourceError.changed }
            let root = try openResourceRoot()
            defer { _ = Darwin.close(root.descriptor) }
            guard root.relativePath == captured.resourceRoot else { throw WebsiteSourceError.changed }
            var backups: [String: Backup] = [:]
            for path in package.files.keys {
                let parent = try openParent(path: path, root: root.descriptor, create: true)
                defer { _ = Darwin.close(parent) }
                let name = (path as NSString).lastPathComponent
                var metadata = stat()
                if fstatat(parent, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw WebsiteSourceError.invalidPath }
                    guard metadata.st_mode & 0o222 != 0 else { throw WebsiteSourceError.notWritable }
                    let old = try read(path: path, root: root.descriptor, limit: WebsiteLimits.resourceBytes)
                    if path.hasPrefix("agentshelf-assets/"), old != package.files[path] { throw WebsiteSourceError.changed }
                    backups[path] = Backup(data: old, permissions: metadata.st_mode)
                } else {
                    guard errno == ENOENT else { throw WebsiteSourceError.invalidPath }
                    backups[path] = Backup(data: nil, permissions: 0o644)
                }
            }
            let ordered = package.files.keys.filter { $0 != package.contentRelativePath }.sorted() + [package.contentRelativePath]
            var written: [String] = []
            do {
                for path in ordered {
                    try Task.checkCancellation()
                    try publicationHook?(path)
                    try checkIdentity(root)
                    if path == package.contentRelativePath {
                        let beforeManifest = try load()
                        guard beforeManifest.content == captured.content, beforeManifest.contentPath == captured.contentPath,
                              beforeManifest.resources == package.resultingResources else { throw WebsiteSourceError.changed }
                    }
                    let backup = backups[path]!, data = package.files[path]!
                    guard try optionalRead(path: path, root: root.descriptor, limit: WebsiteLimits.resourceBytes) == backup.data else { throw WebsiteSourceError.changed }
                    if backup.data == data { continue }
                    let parent = try openParent(path: path, root: root.descriptor, create: false)
                    defer { _ = Darwin.close(parent) }
                    try WebsitePrivateFiles.writeAtomic(data, directory: parent, name: (path as NSString).lastPathComponent, permissions: backup.permissions) {
                        try self.checkIdentity(root)
                        guard try self.optionalRead(path: path, root: root.descriptor, limit: WebsiteLimits.resourceBytes) == backup.data else { throw WebsiteSourceError.changed }
                    }
                    written.append(path)
                }
            } catch {
                var restored = true
                for path in written.reversed() {
                    do {
                        guard try optionalRead(path: path, root: root.descriptor, limit: WebsiteLimits.resourceBytes) == package.files[path] else { restored = false; continue }
                        let parent = try openParent(path: path, root: root.descriptor, create: false)
                        defer { _ = Darwin.close(parent) }
                        let name = (path as NSString).lastPathComponent, backup = backups[path]!
                        if let data = backup.data { try WebsitePrivateFiles.writeAtomic(data, directory: parent, name: name, permissions: backup.permissions) }
                        else if unlinkat(parent, name, 0) != 0 { restored = false }
                    } catch { restored = false }
                }
                if !restored { throw WebsiteSourceError.unconfirmedSave }
                throw error
            }
            let universal = package.contentRelativePath == UniversalWebsitePublication.manifestPath
            let revision = universal ? UniversalWebsitePublication.resourceRevision(resources: package.resultingResources, content: content) : digest(Data(content.utf8))
            return WebsiteSaveReceipt(location: location, revision: revision,
                writeBaseline: WebsiteWriteBaseline(headRevision: nil, resourceDigests: package.resultingResources.mapValues(UniversalWebsitePublication.digest)))
        }
    }

    private struct ResourceRoot {
        let descriptor: Int32
        let url: URL
        let relativePath: String
        var prefix: String { relativePath.isEmpty ? "" : relativePath + "/" }
    }

    private func openResourceRoot() throws -> ResourceRoot {
        let project = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard project >= 0 else { throw errno == ENOENT ? WebsiteSourceError.notFound : WebsiteSourceError.invalidPath }
        defer { _ = Darwin.close(project) }
        let canonical = directory.resolvingSymlinksInPath()
        for path in ["public", ""] {
            guard let root = try candidate(path, project: project, canonical: canonical) else { continue }
            do {
                if let data = try optionalRead(path: "content.json", root: root.descriptor, limit: WebsiteLimits.contentBytes), UniversalWebsitePublication.isLegacyContent(data) { return root }
                _ = Darwin.close(root.descriptor)
            } catch { _ = Darwin.close(root.descriptor); throw error }
        }
        for path in UniversalWebsitePublication.rootCandidates {
            guard let root = try candidate(path, project: project, canonical: canonical) else { continue }
            do {
                if let index = try optionalRead(path: "index.html", root: root.descriptor, limit: WebsiteLimits.resourceBytes), UniversalWebsitePublication.isRenderableHTML(index) { return root }
                _ = Darwin.close(root.descriptor)
            } catch { _ = Darwin.close(root.descriptor); throw error }
        }
        throw UniversalWebsitePublicationError.buildRequired
    }

    private func candidate(_ path: String, project: Int32, canonical: URL) throws -> ResourceRoot? {
        let descriptor = path.isEmpty ? dup(project) : openat(project, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { if errno == ENOENT { return nil }; throw WebsiteSourceError.invalidPath }
        return ResourceRoot(descriptor: descriptor, url: path.isEmpty ? canonical : canonical.appendingPathComponent(path, isDirectory: true), relativePath: path)
    }

    private func checkIdentity(_ root: ResourceRoot) throws {
        let current = try openResourceRoot()
        defer { _ = Darwin.close(current.descriptor) }
        var held = stat(), fresh = stat()
        guard fstat(root.descriptor, &held) == 0, fstat(current.descriptor, &fresh) == 0,
              held.st_dev == fresh.st_dev, held.st_ino == fresh.st_ino, root.relativePath == current.relativePath else { throw WebsiteSourceError.changed }
    }

    private func openParent(path: String, root: Int32, create: Bool) throws -> Int32 {
        guard UniversalWebsitePublication.safePath(path) else { throw WebsiteSourceError.invalidPath }
        var parent = dup(root)
        guard parent >= 0 else { throw WebsiteSourceError.disk }
        do {
            for piece in path.split(separator: "/").dropLast().map(String.init) {
                var next = openat(parent, piece, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                if next < 0, errno == ENOENT, create {
                    guard mkdirat(parent, piece, 0o755) == 0 || errno == EEXIST else { throw WebsiteSourceError.disk }
                    next = openat(parent, piece, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                }
                guard next >= 0 else { throw WebsiteSourceError.invalidPath }
                _ = Darwin.close(parent); parent = next
            }
            return parent
        } catch { _ = Darwin.close(parent); throw error }
    }

    private func read(path: String, root: Int32, limit: Int) throws -> Data {
        let parent = try openParent(path: path, root: root, create: false)
        defer { _ = Darwin.close(parent) }
        let descriptor = openat(parent, (path as NSString).lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw errno == ENOENT ? WebsiteSourceError.missingResource : WebsiteSourceError.invalidPath }
        defer { _ = Darwin.close(descriptor) }
        return try WebsitePrivateFiles.read(descriptor: descriptor, limit: limit)
    }

    private func optionalRead(path: String, root: Int32, limit: Int) throws -> Data? {
        do { return try read(path: path, root: root, limit: limit) }
        catch WebsiteSourceError.missingResource { return nil }
    }

    private func digest(_ data: Data) -> String { UniversalWebsitePublication.digest(data) }
}
