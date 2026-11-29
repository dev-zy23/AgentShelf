import Foundation
import CoreFoundation

public struct WebsitePage: Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let path: String
    public init(id: String, label: String, path: String) { self.id = id; self.label = label; self.path = path }
}

public struct WebsiteTextField: Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let pageID: String?
    public let entryIndex: Int?
    public let key: String
    public init(id: String, label: String, pageID: String?, entryIndex: Int?, key: String) {
        self.id = id; self.label = label; self.pageID = pageID; self.entryIndex = entryIndex; self.key = key
    }
}

public struct WebsiteTextChange: Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let pageID: String?
    public let oldValue: String
    public let newValue: String
    public init(id: String, label: String, pageID: String?, oldValue: String, newValue: String) {
        self.id = id; self.label = label; self.pageID = pageID; self.oldValue = oldValue; self.newValue = newValue
    }
}

/// An adapter for the site's explicit text schema. JSON outside the text manifest
/// remains opaque, including image paths, versions and future metadata.
public struct WebsiteDocument: Sendable {
    private var root: WebsiteJSON
    private let initial: WebsiteJSON
    private let baseline: WebsiteJSON
    private let initialContent: String
    private let baselineContent: String
    public let fields: [WebsiteTextField]

    public init(content: String, originalContent: String? = nil) throws {
        let parsed = try Self.parse(content)
        let manifest = try Self.manifest(parsed)
        let baselineContent = originalContent ?? content
        let original = try Self.parse(baselineContent)
        let originalManifest = try Self.manifest(original)
        guard manifest.map(\.id) == originalManifest.map(\.id),
              try Self.masked(parsed, fields: manifest) == Self.masked(original, fields: originalManifest)
        else { throw WebsiteSourceError.invalidContent }
        root = parsed; initial = parsed; baseline = original
        initialContent = content; self.baselineContent = baselineContent; fields = manifest
    }

    public var pages: [WebsitePage] {
        guard case .array(let navigation)? = root.value(at: ["site", "navigation"]) else { return [] }
        return navigation.compactMap { value in
            guard let id = value.value(at: ["page"])?.string,
                  let label = value.value(at: ["label"])?.string,
                  let path = value.value(at: ["path"])?.string else { return nil }
            return WebsitePage(id: id, label: label, path: path)
        }
    }

    public var isChanged: Bool { root != baseline }

    public func value(for id: String) -> String? {
        guard fields.contains(where: { $0.id == id }) else { return nil }
        return root.value(at: Self.components(id))?.string
    }

    public mutating func setValue(_ value: String, for id: String) throws {
        guard fields.contains(where: { $0.id == id }) else { throw WebsiteSourceError.invalidContent }
        guard value.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        let previous = root
        try root.replaceString(at: Self.components(id), with: value)
        do { _ = try encodedContent() }
        catch { root = previous; throw error }
    }

    public func encodedContent() throws -> String {
        if root == initial { return initialContent }
        if root == baseline { return baselineContent }
        guard let data = try? JSONSerialization.data(withJSONObject: root.object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let result = String(data: data, encoding: .utf8) else { throw WebsiteSourceError.invalidContent }
        guard data.count + (result.hasSuffix("\n") ? 0 : 1) <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        return result + (result.hasSuffix("\n") ? "" : "\n")
    }

    public func changes() -> [WebsiteTextChange] {
        fields.compactMap { field in
            let path = Self.components(field.id)
            guard let before = baseline.value(at: path)?.string, let after = root.value(at: path)?.string,
                  before != after else { return nil }
            return WebsiteTextChange(id: field.id, label: field.label, pageID: field.pageID, oldValue: before, newValue: after)
        }
    }

    public func validateForSaving() throws {
        let required = fields.filter {
            $0.id == "/site/name" || $0.id.hasPrefix("/site/navigation/") || $0.key == "title"
        }
        guard required.allSatisfy({ !(value(for: $0.id) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw WebsiteSourceError.invalidContent }
        _ = try encodedContent()
    }

    private static func parse(_ content: String) throws -> WebsiteJSON {
        guard content.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        guard let data = content.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data), let parsed = WebsiteJSON(value),
              case .object = parsed else { throw WebsiteSourceError.invalidContent }
        return parsed
    }

    private static func components(_ pointer: String) -> [String] {
        pointer.split(separator: "/", omittingEmptySubsequences: true).map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
    }

    private static func masked(_ value: WebsiteJSON, fields: [WebsiteTextField]) throws -> WebsiteJSON {
        var result = value
        for field in fields { try result.replaceString(at: components(field.id), with: "") }
        return result
    }

    private static func manifest(_ root: WebsiteJSON) throws -> [WebsiteTextField] {
        guard root.value(at: ["schemaVersion"])?.number?.intValue == 1,
              root.value(at: ["schemaVersion"])?.number?.doubleValue == 1,
              root.value(at: ["site", "name"])?.string != nil,
              case .array(let navigation)? = root.value(at: ["site", "navigation"]),
              case .object(let pageValues)? = root.value(at: ["pages"])
        else { throw WebsiteSourceError.unsupported }
        let pageIDs = ["home", "works", "solutions", "notes", "about"]
        var seen = Set<String>(), labels: [String: String] = [:]
        var result = [WebsiteTextField(id: "/site/name", label: "网站名称", pageID: nil, entryIndex: nil, key: "name")]
        for (index, item) in navigation.enumerated() {
            guard let page = item.value(at: ["page"])?.string, pageIDs.contains(page), seen.insert(page).inserted,
                  let label = item.value(at: ["label"])?.string, item.value(at: ["path"])?.string != nil
            else { throw WebsiteSourceError.unsupported }
            labels[page] = label
            result.append(WebsiteTextField(id: "/site/navigation/\(index)/label", label: "导航 · \(label)", pageID: nil, entryIndex: nil, key: "label"))
        }
        guard seen == Set(pageIDs) else { throw WebsiteSourceError.unsupported }
        let homeKeys = ["eyebrow", "title", "intro", "thought", "workNote", "recentTitle", "recentIntro", "practiceTitle", "practiceNote", "afterTitle", "afterNote"]
        let aboutKeys = ["intro", "applications", "workflows", "prototypes", "email", "telegram", "x", "github"]
        let entryKeys = ["title", "meta", "body", "description", "detail"]
        let names = ["eyebrow": "页眉", "title": "标题", "intro": "介绍", "thought": "想法", "workNote": "作品说明",
            "recentTitle": "近期作品标题", "recentIntro": "近期作品介绍", "practiceTitle": "实践标题", "practiceNote": "实践说明",
            "afterTitle": "过程标题", "afterNote": "过程说明", "applications": "应用介绍", "workflows": "协作介绍",
            "prototypes": "原型介绍", "email": "邮箱", "telegram": "Telegram", "x": "X", "github": "GitHub",
            "meta": "副标题", "body": "摘要", "description": "描述", "detail": "详情"]
        func add(_ key: String, path: String, page: String, index: Int? = nil) throws {
            guard root.value(at: components(path))?.string != nil else { throw WebsiteSourceError.invalidContent }
            let entry = index.map { " · 第 \($0 + 1) 项" } ?? ""
            result.append(WebsiteTextField(id: path, label: "\(labels[page] ?? page)\(entry) · \(names[key] ?? key)", pageID: page, entryIndex: index, key: key))
        }
        for page in pageIDs {
            guard case .object(let values)? = pageValues[page] else { throw WebsiteSourceError.unsupported }
            let keys = page == "home" ? homeKeys : page == "about" ? aboutKeys : ["intro"]
            for key in keys where values[key] != nil { try add(key, path: "/pages/\(page)/\(key)", page: page) }
            if page == "home", values["title"]?.string == nil { throw WebsiteSourceError.unsupported }
            if ["works", "solutions", "notes"].contains(page) {
                guard case .array(let entries)? = values["entries"] else { throw WebsiteSourceError.unsupported }
                for (index, entry) in entries.enumerated() {
                    guard case .object(let values) = entry, values["title"]?.string != nil else { throw WebsiteSourceError.unsupported }
                    for key in entryKeys where values[key] != nil { try add(key, path: "/pages/\(page)/entries/\(index)/\(key)", page: page, index: index) }
                }
            }
            if page == "about", let contacts = values["contacts"] {
                guard case .object(let values) = contacts else { throw WebsiteSourceError.invalidContent }
                for key in ["email", "telegram", "x", "github"] where values[key] != nil {
                    try add(key, path: "/pages/about/contacts/\(key)", page: page)
                }
            }
        }
        return result
    }
}

/// Foundation's immutable NSNumber retains integer precision; bool is kept as a
/// distinct JSON type so a read-only `true` cannot be replaced by numeric `1`.
private indirect enum WebsiteJSON: @unchecked Sendable, Equatable {
    case object([String: WebsiteJSON]), array([WebsiteJSON]), string(String), number(NSNumber), bool(Bool), null
    init?(_ value: Any) {
        if let value = value as? [String: Any] {
            var parsed: [String: WebsiteJSON] = [:]
            for (key, value) in value { guard let child = WebsiteJSON(value) else { return nil }; parsed[key] = child }
            self = .object(parsed)
        } else if let value = value as? [Any] {
            var parsed: [WebsiteJSON] = []
            for value in value { guard let child = WebsiteJSON(value) else { return nil }; parsed.append(child) }
            self = .array(parsed)
        } else if let value = value as? String { self = .string(value) }
        else if let value = value as? NSNumber {
            self = CFGetTypeID(value) == CFBooleanGetTypeID() ? .bool(value.boolValue) : .number(value)
        } else if value is NSNull { self = .null }
        else { return nil }
    }
    var object: Any {
        switch self {
        case .object(let values): return values.mapValues(\.object)
        case .array(let values): return values.map(\.object)
        case .string(let value): return value
        case .number(let value): return value
        case .bool(let value): return value
        case .null: return NSNull()
        }
    }
    var string: String? { if case .string(let value) = self { return value }; return nil }
    var number: NSNumber? { if case .number(let value) = self { return value }; return nil }
    func value(at path: [String]) -> WebsiteJSON? {
        guard let first = path.first else { return self }
        switch self {
        case .object(let values): return values[first]?.value(at: Array(path.dropFirst()))
        case .array(let values):
            guard let index = Int(first), values.indices.contains(index) else { return nil }
            return values[index].value(at: Array(path.dropFirst()))
        default: return nil
        }
    }
    mutating func replaceString(at path: [String], with value: String) throws {
        guard let first = path.first else {
            guard case .string = self else { throw WebsiteSourceError.invalidContent }
            self = .string(value); return
        }
        switch self {
        case .object(var values):
            guard var child = values[first] else { throw WebsiteSourceError.invalidContent }
            try child.replaceString(at: Array(path.dropFirst()), with: value)
            values[first] = child; self = .object(values)
        case .array(var values):
            guard let index = Int(first), values.indices.contains(index) else { throw WebsiteSourceError.invalidContent }
            try values[index].replaceString(at: Array(path.dropFirst()), with: value)
            self = .array(values)
        default: throw WebsiteSourceError.invalidContent
        }
    }
}
