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
    public static let universalFieldID = "/__universal/document"
    private var root: WebsiteJSON
    private let initial: WebsiteJSON
    private let baseline: WebsiteJSON
    private let initialContent: String
    private let baselineContent: String
    private var universalDocument: UniversalWebsiteDocument
    public let isUniversal: Bool
    public let fields: [WebsiteTextField]

    public init(content: String, originalContent: String? = nil) throws {
        let parsed = try Self.parse(content)
        if case .array? = parsed.value(at: ["pages"]), parsed.value(at: ["formatVersion"]) != nil {
            let document = try UniversalWebsiteDocument(content: content, originalContent: originalContent)
            let original = try Self.parse(originalContent ?? content)
            root = parsed; initial = parsed; baseline = original
            initialContent = content; baselineContent = originalContent ?? content
            universalDocument = document; isUniversal = true
            fields = [WebsiteTextField(id: Self.universalFieldID, label: "网页设计", pageID: nil, entryIndex: nil, key: "document")]
            return
        }
        let manifest = try Self.manifest(parsed)
        let baselineContent = originalContent ?? content
        let original = try Self.parse(baselineContent)
        let originalManifest = try Self.manifest(original)
        guard manifest.map(\.id) == originalManifest.map(\.id),
              try Self.masked(parsed, fields: manifest) == Self.masked(original, fields: originalManifest)
        else { throw WebsiteSourceError.invalidContent }
        root = parsed; initial = parsed; baseline = original
        initialContent = content; self.baselineContent = baselineContent; fields = manifest
        isUniversal = false
        if parsed.value(at: ["_agentshelf"]) != nil || original.value(at: ["_agentshelf"]) != nil {
            let currentDesign = try Self.legacyDesign(parsed), originalDesign = try Self.legacyDesign(original)
            universalDocument = try UniversalWebsiteDocument(content: Self.designContent(currentDesign),
                originalContent: Self.designContent(originalDesign))
        } else {
            universalDocument = try UniversalWebsiteDocument(manifest: Self.legacyDesign(parsed))
        }
        // A restored pending draft can contain newly imported but unused image
        // descriptors. Keep its native registry without persisting phantom edits.
        let normalizedDocument = universalDocument
        try commitUniversal(normalizedDocument)
    }

    public var pages: [WebsitePage] {
        if isUniversal {
            let manifest = universalDocument.manifest
            return manifest.pages.map { WebsitePage(id: $0.path, label: $0.title ?? $0.path, path: $0.path) }
        }
        guard case .array(let navigation)? = root.value(at: ["site", "navigation"]) else { return [] }
        return navigation.compactMap { value in
            guard let id = value.value(at: ["page"])?.string,
                  let label = value.value(at: ["label"])?.string,
                  let path = value.value(at: ["path"])?.string else { return nil }
            return WebsitePage(id: id, label: label, path: path)
        }
    }

    public var isChanged: Bool { isUniversal ? universalDocument.isChanged : root != baseline }
    public var universalManifest: UniversalWebsiteManifest { universalDocument.manifest }
    public var persistentUniversalManifest: UniversalWebsiteManifest { universalDocument.persistentManifest }
    public var hasUniversalEdits: Bool {
        let manifest = persistentUniversalManifest
        return !manifest.patches.isEmpty || !manifest.insertions.isEmpty || !manifest.assets.isEmpty
    }
    public var usesUniversalRuntime: Bool { isUniversal || root.value(at: ["_agentshelf"]) != nil }

    public func value(for id: String) -> String? {
        if id == Self.universalFieldID { return try? universalDocument.encodedContent() }
        guard fields.contains(where: { $0.id == id }) else { return nil }
        return root.value(at: Self.components(id))?.string
    }

    public mutating func setValue(_ value: String, for id: String) throws {
        if id == Self.universalFieldID { try replaceUniversalManifest(content: value); return }
        guard fields.contains(where: { $0.id == id }) else { throw WebsiteSourceError.invalidContent }
        guard value.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        let previous = root
        try root.replaceString(at: Self.components(id), with: value)
        do { _ = try encodedContent() }
        catch { root = previous; throw error }
    }

    public func encodedContent() throws -> String {
        if isUniversal { return try universalDocument.encodedContent() }
        if root == initial { return initialContent }
        if root == baseline { return baselineContent }
        guard let data = try? JSONSerialization.data(withJSONObject: root.object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let result = String(data: data, encoding: .utf8) else { throw WebsiteSourceError.invalidContent }
        guard data.count + (result.hasSuffix("\n") ? 0 : 1) <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        return result + (result.hasSuffix("\n") ? "" : "\n")
    }

    public func changes() -> [WebsiteTextChange] {
        let textChanges = isUniversal ? [] : fields.compactMap { field -> WebsiteTextChange? in
            let path = Self.components(field.id)
            guard let before = baseline.value(at: path)?.string, let after = root.value(at: path)?.string,
                  before != after else { return nil }
            return WebsiteTextChange(id: field.id, label: field.label, pageID: field.pageID, oldValue: before, newValue: after)
        }
        return textChanges + universalDocument.changes().map { change in
            let names: [UniversalWebsiteChange.Kind: String] = [.patch: "网页元素", .insertion: "插入文字", .asset: "图片资源", .page: "网页入口"]
            return WebsiteTextChange(id: "universal:" + change.id, label: names[change.kind] ?? "网页设计", pageID: change.pagePath,
                oldValue: Self.designSummary(change.before), newValue: Self.designSummary(change.after))
        }
    }

    public func validateForSaving() throws {
        try universalDocument.validateForSaving()
        if isUniversal { return }
        let required = fields.filter {
            $0.id == "/site/name" || $0.id.hasPrefix("/site/navigation/") || $0.key == "title"
        }
        guard required.allSatisfy({ !(value(for: $0.id) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw WebsiteSourceError.invalidContent }
        _ = try encodedContent()
    }

    public mutating func replaceUniversalManifest(content: String, coalescingKey: String? = nil) throws {
        var document = universalDocument
        try document.replaceManifest(content: content, coalescingKey: coalescingKey)
        try commitUniversal(document)
    }

    public mutating func registerUniversalAsset(_ asset: UniversalWebsiteAsset) throws {
        var document = universalDocument
        try document.registerAsset(asset)
        try commitUniversal(document)
    }

    public mutating func inheritUniversalCatalog(from prior: WebsiteDocument) throws {
        guard isUniversal == prior.isUniversal else { throw WebsiteSourceError.invalidContent }
        var document = universalDocument
        try document.inheritCatalog(from: prior.universalDocument)
        try commitUniversal(document)
    }

    public mutating func discoverUniversalPage(_ page: UniversalWebsitePage) throws {
        guard isUniversal else { throw WebsiteSourceError.unsupported }
        var document = universalDocument
        try document.discoverPage(page)
        try commitUniversal(document)
    }

    public mutating func applyUniversalOperation(_ operation: UniversalWebsiteOperation, coalescingKey: String? = nil) throws {
        var document = universalDocument
        try document.apply(operation, coalescingKey: coalescingKey)
        try commitUniversal(document)
    }

    private mutating func commitUniversal(_ document: UniversalWebsiteDocument) throws {
        let previous = root, previousDocument = universalDocument
        if !isUniversal {
            guard case .object(var object) = root else { throw WebsiteSourceError.invalidContent }
            let manifest = document.persistentManifest
            if manifest.patches.isEmpty && manifest.insertions.isEmpty && manifest.assets.isEmpty { object.removeValue(forKey: "_agentshelf") }
            else {
                let content = try document.encodedContent()
                object["_agentshelf"] = try Self.parse(content)
            }
            root = .object(object)
        }
        universalDocument = document
        do { _ = try encodedContent() }
        catch { root = previous; universalDocument = previousDocument; throw error }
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
        if case .object(var object) = result { object.removeValue(forKey: "_agentshelf"); result = .object(object) }
        for field in fields { try result.replaceString(at: components(field.id), with: "") }
        return result
    }

    private static func legacyDesign(_ root: WebsiteJSON) throws -> UniversalWebsiteManifest {
        guard case .array(let navigation)? = root.value(at: ["site", "navigation"]) else { throw WebsiteSourceError.invalidContent }
        let pages = try navigation.map { item -> UniversalWebsitePage in
            guard let path = item.value(at: ["path"])?.string else { throw WebsiteSourceError.invalidContent }
            return UniversalWebsitePage(path: path.hasPrefix("/") ? path : "/" + path, entryPath: "index.html")
        }
        let empty = UniversalWebsiteManifest(pages: pages)
        try UniversalWebsiteDocument.validate(empty)
        if let design = root.value(at: ["_agentshelf"]) {
            let manifest = try UniversalWebsiteDocument(content: designContent(design)).manifest
            let expected = Dictionary(uniqueKeysWithValues: pages.map { ($0.path, $0.entryPath) })
            guard manifest.pages.count == expected.count,
                  manifest.pages.allSatisfy({ expected[$0.path] == $0.entryPath }) else { throw WebsiteSourceError.invalidContent }
            return manifest
        }
        return empty
    }

    private static func designContent(_ manifest: UniversalWebsiteManifest) throws -> String {
        try UniversalWebsiteDocument(manifest: manifest).encodedContent()
    }
    private static func designContent(_ value: WebsiteJSON) throws -> String {
        guard case .object = value, let data = try? JSONSerialization.data(withJSONObject: value.object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { throw WebsiteSourceError.invalidContent }
        return String(decoding: data, as: UTF8.self)
    }
    private static func designSummary(_ content: String?) -> String {
        guard let content, let value = try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any] else { return "无" }
        var lines: [String] = []
        if let text = value["text"] as? String { lines.append("文字：\n" + text) }
        if let style = value["style"] as? [String: Any] {
            let names = [("font", "字体"), ("fontSize", "字号"), ("color", "颜色"), ("alignment", "对齐"), ("weight", "字重")]
            lines.append(contentsOf: names.compactMap { key, label in style[key].map { label + "：" + String(describing: $0) } })
        }
        if let asset = value["imageAsset"] as? String { lines.append("图片：" + String(asset.prefix(12))) }
        if let position = value["position"] as? [String: Any], let x = position["x"] as? Double, let y = position["y"] as? Double {
            lines.append(String(format: "位置：%.1f%% / %.1f%%", x * 100, y * 100))
            if let width = position["width"] as? Double { lines.append(String(format: "宽度：%.1f%%", width * 100)) }
            if let breakpoint = position["breakpoint"] as? String { lines.append("布局：" + (breakpoint == "compact" ? "窄屏" : "宽屏")) }
        }
        if let mime = value["mimeType"] as? String {
            lines.append("图片格式：" + mime)
            if let width = value["width"] as? Int, let height = value["height"] as? Int { lines.append("尺寸：\(width) × \(height)") }
        }
        if let entry = value["entryPath"] as? String { lines.append("入口：" + entry) }
        return lines.isEmpty ? "恢复网页默认呈现" : lines.joined(separator: "\n")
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
