import Foundation

public enum MediaKind: String, Codable, Sendable, CaseIterable { case image, video, audio }

public enum MediaLimits {
    public static let imagePixels: Int64 = 64_000_000
    public static let imageEdge = 16_384
    public static let jsonBytes = 4 * 1024 * 1024
    public static let fileBytes: Int64 = 20 * 1024 * 1024 * 1024
}

public struct MediaRect: Codable, Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public init(x: Double = 0, y: Double = 0, width: Double = 1, height: Double = 1) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
    public func validate() throws {
        guard [x,y,width,height].allSatisfy(\.isFinite), x >= 0, y >= 0, width > 0, height > 0,
              x + width <= 1.000001, y + height <= 1.000001 else { throw MediaError.invalid("选区超出了图片范围。") }
    }
}

/// Recipes remain readable JSON for both the app and an external Agent.
public enum MediaJSON: Codable, Sendable, Equatable {
    case object([String: MediaJSON]), array([MediaJSON]), string(String), number(Double), bool(Bool), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self), v.isFinite { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: MediaJSON].self) { self = .object(v) }
        else { self = .array(try c.decode([MediaJSON].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): guard v.isFinite else { throw MediaError.invalid("参数必须是有限数值。") }; try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public init<T: Encodable>(_ value: T) throws { self = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value)) }
    public func decode<T: Decodable>(_ type: T.Type) throws -> T { try JSONDecoder().decode(type, from: JSONEncoder().encode(self)) }
}

public struct MediaAsset: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: MediaKind
    public let displayName: String
    public let relativePath: String
    public let sha256: String
    public let byteCount: Int64
    public let width: Int?
    public let height: Int?
    public let duration: Double?
    public let createdAt: Date
    public init(id: String = UUID().uuidString, kind: MediaKind, displayName: String, relativePath: String, sha256: String,
                byteCount: Int64, width: Int? = nil, height: Int? = nil, duration: Double? = nil, createdAt: Date = Date()) {
        self.id=id;self.kind=kind;self.displayName=displayName;self.relativePath=relativePath;self.sha256=sha256
        self.byteCount=byteCount;self.width=width;self.height=height;self.duration=duration;self.createdAt=createdAt
    }
}

public struct MediaProject: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String
    public var kind: MediaKind
    public var assetIDs: [String]
    public var recipe: MediaJSON
    public var revision: Int
    public var createdAt: Date
    public var updatedAt: Date
    public init(id: String = UUID().uuidString, title: String, kind: MediaKind, assetIDs: [String], recipe: MediaJSON,
                revision: Int = 1, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id=id;self.title=title;self.kind=kind;self.assetIDs=assetIDs;self.recipe=recipe
        self.revision=revision;self.createdAt=createdAt;self.updatedAt=updatedAt
    }
    public func decodeRecipe<T: Decodable>(_ type: T.Type) throws -> T { try recipe.decode(type) }
    public mutating func setRecipe<T: Encodable>(_ value: T) throws { recipe = try MediaJSON(value) }
}

public struct MediaArtifact: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let projectID: String
    public let projectRevision: Int
    public let kind: MediaKind
    public let displayName: String
    public let relativePath: String
    public let sha256: String
    public let byteCount: Int64
    public let width: Int?
    public let height: Int?
    public let duration: Double?
    public let createdAt: Date
    public init(id: String = UUID().uuidString, projectID: String, projectRevision: Int, kind: MediaKind, displayName: String,
                relativePath: String, sha256: String, byteCount: Int64, width: Int? = nil, height: Int? = nil,
                duration: Double? = nil, createdAt: Date = Date()) {
        self.id=id;self.projectID=projectID;self.projectRevision=projectRevision;self.kind=kind;self.displayName=displayName
        self.relativePath=relativePath;self.sha256=sha256;self.byteCount=byteCount;self.width=width;self.height=height
        self.duration=duration;self.createdAt=createdAt
    }
}

public enum MediaError: LocalizedError, Equatable, Sendable {
    case invalid(String), unsupported(String), notFound, conflict, disk, cancelled
    public var errorDescription: String? {
        switch self {
        case .invalid(let s), .unsupported(let s): return s
        case .notFound: return "找不到这份素材或项目，请刷新目录。"
        case .conflict: return "这个项目已被其他窗口或 Agent 修改。当前编辑已保留，请重新读取或另存为新项目。"
        case .disk: return "保存失败，请检查磁盘空间和文件权限。原件与已有项目仍保留。"
        case .cancelled: return "已取消处理，原件和项目仍保留。"
        }
    }
}
