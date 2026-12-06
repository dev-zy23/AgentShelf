import Foundation
import AgentShelfCore
import Darwin

/// A shared creation groups immutable source assets and independently versioned
/// image/video/publication documents. It does not flatten their editing data.
public struct CreativeProject: Codable, Sendable, Equatable, Identifiable {
    public var schemaVersion: Int
    public var id: String
    public var title: String
    public var assetIDs: [String]
    public var imageProjectIDs: [String: String]
    public var videoProjectID: String?
    public var publicationDraftID: String?
    public var publicationDraftIDs: [String]
    public var artifactIDs: [String]
    public var attachmentIDs: [String]
    public var revision: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var imageProjectIDsByAsset: [String: String] {
        get { imageProjectIDs }
        set { imageProjectIDs = newValue }
    }
    public var allPublicationDraftIDs: [String] {
        var seen=Set<String>()
        return ([publicationDraftID].compactMap{$0}+publicationDraftIDs).filter{seen.insert($0).inserted}
    }

    public init(id: String = UUID().uuidString, title: String, assetIDs: [String] = [],
                imageProjectIDs: [String: String] = [:], videoProjectID: String? = nil, publicationDraftID: String? = nil,
                revision: Int = 1, createdAt: Date = Date(), updatedAt: Date = Date(), schemaVersion: Int = 1,
                publicationDraftIDs: [String] = [], artifactIDs: [String] = [], attachmentIDs: [String] = []) {
        self.schemaVersion = schemaVersion; self.id = id; self.title = title; self.assetIDs = assetIDs
        self.imageProjectIDs = imageProjectIDs; self.videoProjectID = videoProjectID; self.publicationDraftID = publicationDraftID
        self.revision = revision; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.publicationDraftIDs=publicationDraftIDs;self.artifactIDs=artifactIDs;self.attachmentIDs=attachmentIDs
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion, id, title, assetIDs, imageProjectIDs, videoProjectID, publicationDraftID, revision, createdAt, updatedAt
        case publicationDraftIDs, artifactIDs, attachmentIDs
    }
    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }
    public init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: AnyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).isSubset(of: Set(CodingKeys.allCases.map(\.rawValue))) else {
            throw MediaError.unsupported("这份创作项目含当前版本不认识的字段，原文件未改变。")
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        guard schemaVersion == 1 else { throw MediaError.unsupported("这份创作项目来自更新的格式，请更新应用后再编辑。") }
        id = try values.decode(String.self, forKey: .id); title = try values.decode(String.self, forKey: .title)
        assetIDs = try values.decode([String].self, forKey: .assetIDs)
        imageProjectIDs = try values.decodeIfPresent([String: String].self, forKey: .imageProjectIDs) ?? [:]
        videoProjectID = try values.decodeIfPresent(String.self, forKey: .videoProjectID)
        publicationDraftID = try values.decodeIfPresent(String.self, forKey: .publicationDraftID)
        publicationDraftIDs = try values.decodeIfPresent([String].self, forKey: .publicationDraftIDs) ?? []
        artifactIDs = try values.decodeIfPresent([String].self, forKey: .artifactIDs) ?? []
        attachmentIDs = try values.decodeIfPresent([String].self, forKey: .attachmentIDs) ?? []
        revision = try values.decode(Int.self, forKey: .revision)
        createdAt = try values.decode(Date.self, forKey: .createdAt); updatedAt = try values.decode(Date.self, forKey: .updatedAt)
    }
}

public actor CreativeProjectStore {
    public let directory: URL
    public init(directory: URL = AppPaths.applicationSupport.appendingPathComponent("CreativeProjects", isDirectory: true)) {
        self.directory = directory.standardizedFileURL
    }
    public func create(title: String, assetIDs: [String] = []) throws -> CreativeProject {
        try createPrepared(CreativeProject(title:title,assetIDs:assetIDs))
    }
    /// Publish a fully linked new graph only after its dependencies exist.
    /// Referenced stores are checked by the caller; this store never upserts.
    public func createPrepared(_ value: CreativeProject) throws -> CreativeProject {
        try Task.checkCancellation()
        let project = try normalized(value)
        guard project.revision == 1 else {throw MediaError.invalid("新创作项目必须从修订 1 开始。")}
        return try MediaFiles.withLock(directory: directory) {
            try Task.checkCancellation()
            var info=stat()
            guard lstat(url(project.id).path,&info) != 0,errno == ENOENT else{throw MediaError.conflict}
            try MediaFiles.atomicWrite(MediaFiles.encode(project), to: url(project.id))
            return project
        }
    }
    public func list() throws -> [CreativeProject] {
        try MediaFiles.withLock(directory: directory) {
            try Task.checkCancellation()
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return try files.filter { $0.pathExtension == "json" }.map { file in
                try read(file.deletingPathExtension().lastPathComponent)
            }.sorted { $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt }
        }
    }
    public func load(id: String) throws -> CreativeProject {
        let id = try canonicalID(id)
        return try MediaFiles.withLock(directory: directory) { try Task.checkCancellation(); return try read(id) }
    }
    public func save(_ project: CreativeProject, expectedRevision: Int) throws -> CreativeProject {
        let candidate = try normalized(project)
        return try MediaFiles.withLock(directory: directory) {
            try Task.checkCancellation()
            let current = try read(candidate.id)
            guard current.revision == expectedRevision, candidate.revision == expectedRevision,
                  candidate.createdAt == current.createdAt, candidate.schemaVersion == current.schemaVersion else { throw MediaError.conflict }
            var saved = candidate
            saved.revision = current.revision + 1; saved.updatedAt = Date()
            try MediaFiles.atomicWrite(MediaFiles.encode(saved), to: url(saved.id))
            return saved
        }
    }
    private func url(_ id: String) -> URL { directory.appendingPathComponent(id + ".json") }
    private func read(_ id: String) throws -> CreativeProject {
        let id = try canonicalID(id)
        let value = try normalized(JSONDecoder().decode(CreativeProject.self, from: MediaFiles.read(url(id))))
        guard value.id == id else { throw MediaError.invalid("创作项目标识与文件不一致，原文件未改变。") }
        return value
    }
    private func canonicalID(_ id: String) throws -> String {
        guard let value = UUID(uuidString: id) else { throw MediaError.invalid("创作项目引用标识无效。") }
        return value.uuidString
    }
    private func referenceID(_ id: String) throws -> String {
        guard UUID(uuidString: id) != nil else { throw MediaError.invalid("创作项目引用标识无效。") }
        return id
    }
    private func normalized(_ value: CreativeProject) throws -> CreativeProject {
        guard value.schemaVersion == 1 else { throw MediaError.unsupported("不支持这份创作项目的格式版本。") }
        guard !value.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.title.utf8.count <= 1024,
              !value.title.contains("\0"), value.revision > 0, value.revision < Int.max,
              value.assetIDs.count <= 256, value.imageProjectIDs.count <= 256,
              value.publicationDraftIDs.count <= 256,value.artifactIDs.count <= 512,value.attachmentIDs.count <= 512,
              value.createdAt.timeIntervalSince1970.isFinite, value.updatedAt.timeIntervalSince1970.isFinite else { throw MediaError.invalid("创作项目名称、修订或素材数量无效。") }
        var result = value, seen = Set<String>()
        result.id = try canonicalID(value.id)
        result.assetIDs = try value.assetIDs.map(referenceID).filter { seen.insert($0).inserted }
        var images: [String: String] = [:]
        for (asset, project) in value.imageProjectIDs {
            let key = try referenceID(asset), reference = try referenceID(project)
            guard seen.contains(key) else { throw MediaError.invalid("图片精修引用了不属于此创作项目的素材。") }
            if let existing = images[key], existing != reference { throw MediaError.invalid("同一素材包含冲突的图片项目引用。") }
            images[key] = reference
        }
        result.imageProjectIDs = images
        result.videoProjectID = try value.videoProjectID.map(referenceID)
        result.publicationDraftID = try value.publicationDraftID.map(referenceID)
        func references(_ values:[String]) throws -> [String] {
            var seen=Set<String>()
            return try values.map(referenceID).filter{seen.insert($0).inserted}
        }
        result.publicationDraftIDs = try references(value.allPublicationDraftIDs)
        guard result.publicationDraftIDs.count<=256 else{throw MediaError.invalid("内容草稿数量超过单项目限制。")}
        result.artifactIDs = try references(value.artifactIDs)
        result.attachmentIDs = try references(value.attachmentIDs)
        return result
    }
}
