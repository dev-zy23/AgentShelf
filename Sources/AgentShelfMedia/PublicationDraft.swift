// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import AgentShelfCore

public enum PublicationPlatform: String, Codable, CaseIterable, Sendable, Identifiable {
    case douyin, xiaohongshu, wechatChannels
    public var id: String { rawValue }
    public var title: String {
        switch self {case .douyin:return "抖音";case .xiaohongshu:return "小红书";case .wechatChannels:return "视频号"}
    }
}

public enum PublicationFormat: String, Codable, CaseIterable, Sendable, Identifiable {
    case imagePost, videoPost
    public var id: String { rawValue }
    public var title: String { self == .imagePost ? "图文" : "视频" }
}

/// Presentation suggestions, never asserted to be platform acceptance limits.
public struct PublicationProfile: Sendable, Equatable {
    public let platform: PublicationPlatform
    public let format: PublicationFormat
    public init(platform: PublicationPlatform, format: PublicationFormat) {
        self.platform = platform; self.format = format
    }
    public var title: String { platform.title + " · " + format.title }
    public var previewNotice: String { "手机模拟预览；实际排版、裁切和发布规则以平台为准。" }
    public var materialHint: String {
        format == .imagePost ? "按下方顺序展示图片，封面使用第一张。" : "选择视频与可选封面；预览播放本机视频。"
    }
}

public struct PublicationDraft: Codable, Sendable, Equatable, Identifiable {
    public let schemaVersion: Int
    public let id: String
    public private(set) var revision: Int
    public var platform: PublicationPlatform
    public var format: PublicationFormat
    public var title: String
    public var body: String
    public var topics: [String]
    public var orderedImageIDs: [String]
    public var videoArtifactID: String?
    public var coverArtifactID: String?
    public let createdAt: Date
    public private(set) var updatedAt: Date

    public init(id: String = UUID().uuidString.lowercased(), revision: Int = 0,
                platform: PublicationPlatform = .xiaohongshu, format: PublicationFormat = .imagePost,
                title: String = "", body: String = "", topics: [String] = [],
                orderedImageIDs: [String] = [], videoArtifactID: String? = nil,
                coverArtifactID: String? = nil, createdAt: Date = Date(), updatedAt: Date? = nil) {
        schemaVersion = 1; self.id = id; self.revision = revision
        self.platform = platform; self.format = format; self.title = title; self.body = body
        self.topics = topics; self.orderedImageIDs = orderedImageIDs
        self.videoArtifactID = videoArtifactID; self.coverArtifactID = coverArtifactID
        self.createdAt = createdAt; self.updatedAt = updatedAt ?? createdAt
    }

    private enum CodingKeys:String,CodingKey,CaseIterable {
        case schemaVersion,id,revision,platform,format,title,body,topics,orderedImageIDs,videoArtifactID,coverArtifactID,createdAt,updatedAt
    }
    private struct AnyKey:CodingKey {
        let stringValue:String;var intValue:Int?{nil}
        init?(stringValue:String){self.stringValue=stringValue}
        init?(intValue:Int){return nil}
    }
    public init(from decoder:Decoder)throws {
        let raw=try decoder.container(keyedBy:AnyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).isSubset(of:Set(CodingKeys.allCases.map(\.rawValue))) else{throw PublicationError.invalidDraft}
        let values=try decoder.container(keyedBy:CodingKeys.self)
        schemaVersion=try values.decode(Int.self,forKey:.schemaVersion)
        id=try values.decode(String.self,forKey:.id);revision=try values.decode(Int.self,forKey:.revision)
        platform=try values.decode(PublicationPlatform.self,forKey:.platform);format=try values.decode(PublicationFormat.self,forKey:.format)
        title=try values.decode(String.self,forKey:.title);body=try values.decode(String.self,forKey:.body)
        topics=try values.decode([String].self,forKey:.topics);orderedImageIDs=try values.decode([String].self,forKey:.orderedImageIDs)
        videoArtifactID=try values.decodeIfPresent(String.self,forKey:.videoArtifactID);coverArtifactID=try values.decodeIfPresent(String.self,forKey:.coverArtifactID)
        createdAt=try values.decode(Date.self,forKey:.createdAt);updatedAt=try values.decode(Date.self,forKey:.updatedAt)
    }

    public var profile: PublicationProfile { PublicationProfile(platform: platform, format: format) }
    public var referencedArtifactIDs: [String] {
        var result = orderedImageIDs
        for id in [videoArtifactID, coverArtifactID].compactMap({ $0 }) where !result.contains(id) { result.append(id) }
        return result
    }
    public var exportArtifactIDs: [String] {
        guard format == .videoPost else { return orderedImageIDs }
        var ids: [String] = []
        for id in [videoArtifactID, coverArtifactID].compactMap({ $0 }) where !ids.contains(id) { ids.append(id) }
        return ids
    }
    public var copyText: String {
        let tags = topics.map { $0.hasPrefix("#") ? $0 : "#" + $0 }.joined(separator: " ")
        return [title, body, tags].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    public var materialWarnings: [String] {
        switch format {
        case .imagePost: return orderedImageIDs.isEmpty ? ["尚未添加图片，可以先保存文案草稿。"] : []
        case .videoPost: return videoArtifactID == nil ? ["尚未选择视频，可以先保存文案草稿。"] : []
        }
    }

    public func validated() throws -> PublicationDraft {
        guard schemaVersion == 1, UUID(uuidString: id) != nil, revision >= 0,
              title.utf8.count + body.utf8.count + topics.reduce(0, { $0 + $1.utf8.count }) <= 10 * 1024 * 1024,
              orderedImageIDs.count <= 10_000, topics.count <= 10_000,
              Set(orderedImageIDs).count == orderedImageIDs.count,
              referencedArtifactIDs.allSatisfy(Self.validArtifactID),
              createdAt.timeIntervalSince1970.isFinite, updatedAt.timeIntervalSince1970.isFinite
        else { throw PublicationError.invalidDraft }
        _ = try MediaFiles.encode(self)
        return self
    }
    private static func validArtifactID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 200 && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
    }
    fileprivate mutating func advance(from existing: PublicationDraft?) throws {
        guard revision < Int.max else { throw PublicationError.invalidDraft }
        revision = (existing?.revision ?? 0) + 1
        updatedAt = Date()
    }
}

public enum PublicationError: Error, LocalizedError, Equatable {
    case invalidDraft, notFound, destinationExists, missingArtifact(String), unsafeFile
    public var errorDescription: String? {
        switch self {
        case .invalidDraft: return "内容草稿格式无效，或超过本机草稿存储容量。"
        case .notFound: return "内容草稿已不存在。"
        case .destinationExists: return "导出位置已存在，请选择新文件夹，以免覆盖现有内容。"
        case .missingArtifact: return "部分素材已不存在，请重新选择素材后导出。"
        case .unsafeFile: return "无法安全读取或写入这个文件，请选择普通本机文件和新的导出位置。"
        }
    }
}

public struct PublicationExportReceipt: Codable, Sendable, Equatable {
    public let draftID: String
    public let revision: Int
    public let destination: URL
    public let files: [String]
}

/// Standalone JSON store shared by GUI and Agent calls. Every update requires
/// the caller's revision; the file lock also coordinates independent processes.
public actor PublicationStore {
    public let directory: URL
    private let decoder: JSONDecoder
    public init(directory: URL = AppPaths.applicationSupport.appendingPathComponent("PublicationDrafts", isDirectory: true)) {
        self.directory = directory.standardizedFileURL
        decoder = JSONDecoder()
    }

    public func list() throws -> [PublicationDraft] {
        try withLock {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
                .map { try read(id: $0.deletingPathExtension().lastPathComponent) }
                .sorted { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
        }
    }
    public func load(id: String) throws -> PublicationDraft { try withLock { try read(id: id) } }

    public func create(platform: PublicationPlatform = .xiaohongshu, format: PublicationFormat = .imagePost,
                       title: String = "", body: String = "") throws -> PublicationDraft {
        try create(PublicationDraft(platform: platform, format: format, title: title, body: body))
    }
    public func create(_ draft: PublicationDraft) throws -> PublicationDraft {
        try withLock {
            var value = try draft.validated()
            guard !FileManager.default.fileExists(atPath: try draftURL(id: value.id).path) else { throw MediaError.conflict }
            guard value.revision == 0 else { throw PublicationError.invalidDraft }
            try value.advance(from: nil); try write(value); return try read(id: value.id)
        }
    }
    public func save(_ draft: PublicationDraft, expectedRevision: Int) throws -> PublicationDraft {
        try withLock {
            var value = try draft.validated(); let existing = try read(id: value.id)
            guard existing.revision == expectedRevision, draft.revision == expectedRevision,
                  existing.createdAt == draft.createdAt else { throw MediaError.conflict }
            try value.advance(from: existing); try write(value); return try read(id: value.id)
        }
    }
    public func remove(id: String, expectedRevision: Int) throws {
        try withLock {
            guard try read(id: id).revision == expectedRevision else { throw MediaError.conflict }
            try FileManager.default.removeItem(at: draftURL(id: id))
        }
    }

    /// The caller resolves IDs exclusively through MediaLibrary. The package
    /// contains copies and relative filenames, never private library paths.
    public func exportPackage(id: String, expectedRevision: Int, to destination: URL,
                              artifacts: [String: URL]) throws -> PublicationExportReceipt {
        let draft = try withLock { try read(id: id) }
        guard draft.revision == expectedRevision else { throw MediaError.conflict }
        let destination = destination.standardizedFileURL
        guard destination.isFileURL, !destination.path.hasPrefix(directory.path + "/"), destination != directory else {
            throw PublicationError.unsafeFile
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw PublicationError.destinationExists }
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".agentshelf-export-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: stage) } }
        var files = ["publication.json", "文案.txt", "说明.txt"]
        var assetFiles: [String: String] = [:]
        for (index, artifactID) in draft.exportArtifactIDs.enumerated() {
            try Task.checkCancellation()
            guard let source = artifacts[artifactID], source.isFileURL else { throw PublicationError.missingArtifact(artifactID) }
            let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw PublicationError.unsafeFile }
            let ext = source.pathExtension.lowercased()
            let safeExtension = !ext.isEmpty && ext.count <= 12 && ext.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) ? ext : "bin"
            let name = String(format: "%03d", index + 1) + "." + safeExtension
            try copy(source: source, destination: stage.appendingPathComponent(name))
            files.append(name); assetFiles[artifactID] = name
        }
        struct PackageManifest: Encodable {
            let draft: PublicationDraft
            let artifactFiles: [String: String]
            let previewOnly: Bool
        }
        var packageDraft = draft
        if draft.format == .imagePost { packageDraft.videoArtifactID = nil; packageDraft.coverArtifactID = nil }
        else { packageDraft.orderedImageIDs = [] }
        try MediaFiles.encode(PackageManifest(draft: packageDraft, artifactFiles: assetFiles, previewOnly: true))
            .write(to: stage.appendingPathComponent("publication.json"), options: .atomic)
        try Data(draft.copyText.utf8).write(to: stage.appendingPathComponent("文案.txt"), options: .atomic)
        let notice = "\(draft.profile.title)\n草稿版本：\(draft.revision)\n\(draft.profile.previewNotice)\n此包仅包含文案与素材副本，尚未向平台发布。素材文件顺序和用途见 publication.json。原件未修改。\n"
        try Data(notice.utf8).write(to: stage.appendingPathComponent("说明.txt"), options: .atomic)
        try withLock {
            try Task.checkCancellation()
            guard try read(id: id).revision == expectedRevision else { throw MediaError.conflict }
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw PublicationError.destinationExists }
            try FileManager.default.moveItem(at: stage, to: destination)
        }
        committed = true
        return PublicationExportReceipt(draftID: id, revision: draft.revision, destination: destination, files: files)
    }

    private func draftURL(id: String) throws -> URL {
        guard UUID(uuidString: id) != nil else { throw PublicationError.invalidDraft }
        return directory.appendingPathComponent(id + ".json")
    }
    private func read(id: String) throws -> PublicationDraft {
        let url = try draftURL(id: id)
        guard FileManager.default.fileExists(atPath: url.path) else { throw PublicationError.notFound }
        let value = try decoder.decode(PublicationDraft.self, from: MediaFiles.read(url)).validated()
        guard value.id == id else { throw PublicationError.invalidDraft }
        return value
    }
    private func write(_ draft: PublicationDraft) throws {
        try Task.checkCancellation()
        let url = try draftURL(id: draft.id)
        try MediaFiles.atomicWrite(MediaFiles.encode(draft), to: url)
    }
    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try Task.checkCancellation()
        return try MediaFiles.withLock(directory: directory) {
            try Task.checkCancellation()
            return try body()
        }
    }
    private func copy(source: URL, destination: URL) throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw PublicationError.unsafeFile
        }
        let input = try FileHandle(forReadingFrom: source), output = try FileHandle(forWritingTo: destination)
        defer { try? input.close(); try? output.close() }
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation(); try output.write(contentsOf: chunk)
        }
    }
}
