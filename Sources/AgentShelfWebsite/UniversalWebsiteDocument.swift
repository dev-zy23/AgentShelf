import Foundation

public struct UniversalWebsitePage: Codable, Sendable, Equatable {
    public var path: String
    public var entryPath: String
    public var title: String?
    public init(path: String, entryPath: String, title: String? = nil) {
        self.path = path; self.entryPath = entryPath; self.title = title
    }
}

/// The selector only proposes candidates. The runtime must also verify tag and
/// the exact direct text-node value, and reject missing or ambiguous matches.
public struct UniversalDOMAnchor: Codable, Sendable, Equatable {
    public var selector: String
    public var tag: String
    public var textNodeIndex: Int?
    public var exact: String?
    public var prefix: String?
    public var suffix: String?
    public init(selector: String, tag: String, textNodeIndex: Int? = nil, exact: String? = nil,
                prefix: String? = nil, suffix: String? = nil) {
        self.selector = selector; self.tag = tag; self.textNodeIndex = textNodeIndex
        self.exact = exact; self.prefix = prefix; self.suffix = suffix
    }
}

public struct UniversalTypography: Codable, Sendable, Equatable {
    public enum Font: String, Codable, Sendable { case system, sansSerif, serif, monospace }
    public enum Alignment: String, Codable, Sendable { case left, center, right, justify }
    public var font: Font?
    public var fontSize: Double?
    public var color: String?
    public var alignment: Alignment?
    public var weight: Int?
    public init(font: Font? = nil, fontSize: Double? = nil, color: String? = nil,
                alignment: Alignment? = nil, weight: Int? = nil) {
        self.font = font; self.fontSize = fontSize; self.color = color
        self.alignment = alignment; self.weight = weight
    }
}

public struct UniversalElementPosition: Codable, Sendable, Equatable {
    public enum CoordinateSpace: String, Codable, Sendable { case relative }
    public enum Breakpoint: String, Codable, Sendable { case base, compact }
    public var container: UniversalDOMAnchor
    public var x: Double
    public var y: Double
    public var width: Double?
    public var coordinateSpace: CoordinateSpace
    public var breakpoint: Breakpoint
    public init(container: UniversalDOMAnchor, x: Double, y: Double, width: Double? = nil,
                coordinateSpace: CoordinateSpace = .relative, breakpoint: Breakpoint = .base) {
        self.container = container; self.x = x; self.y = y; self.width = width
        self.coordinateSpace = coordinateSpace; self.breakpoint = breakpoint
    }
}

public struct UniversalWebsiteAsset: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var path: String
    public var mimeType: String
    public var width: Int
    public var height: Int
    public var byteCount: Int
    public init(id: String, path: String, mimeType: String, width: Int, height: Int, byteCount: Int) {
        self.id = id; self.path = path; self.mimeType = mimeType
        self.width = width; self.height = height; self.byteCount = byteCount
    }
}

public struct UniversalElementTarget: Codable, Sendable, Equatable {
    public var id: String
    public var pagePath: String
    public var anchor: UniversalDOMAnchor
    public init(id: String, pagePath: String, anchor: UniversalDOMAnchor) {
        self.id = id; self.pagePath = pagePath; self.anchor = anchor
    }
}

public struct UniversalElementPatch: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var pagePath: String
    public var anchor: UniversalDOMAnchor
    public var text: String?
    public var style: UniversalTypography?
    public var imageAsset: String?
    public var position: UniversalElementPosition?
    public init(id: String, pagePath: String, anchor: UniversalDOMAnchor, text: String? = nil,
                style: UniversalTypography? = nil, imageAsset: String? = nil, position: UniversalElementPosition? = nil) {
        self.id = id; self.pagePath = pagePath; self.anchor = anchor; self.text = text
        self.style = style; self.imageAsset = imageAsset; self.position = position
    }
    public var target: UniversalElementTarget { .init(id: id, pagePath: pagePath, anchor: anchor) }
}

public struct UniversalInsertedText: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var pagePath: String
    public var text: String
    public var style: UniversalTypography?
    public var position: UniversalElementPosition
    public init(id: String = UUID().uuidString, pagePath: String, text: String,
                style: UniversalTypography? = nil, position: UniversalElementPosition) {
        self.id = id; self.pagePath = pagePath; self.text = text; self.style = style; self.position = position
    }
}

public struct UniversalWebsiteManifest: Codable, Sendable, Equatable {
    public var formatVersion: Int
    public var runtimeVersion: Int
    public var pages: [UniversalWebsitePage]
    public var patches: [UniversalElementPatch]
    public var insertions: [UniversalInsertedText]
    public var assets: [UniversalWebsiteAsset]
    public init(formatVersion: Int = 1, runtimeVersion: Int = 1, pages: [UniversalWebsitePage],
                patches: [UniversalElementPatch] = [], insertions: [UniversalInsertedText] = [], assets: [UniversalWebsiteAsset] = []) {
        self.formatVersion = formatVersion; self.runtimeVersion = runtimeVersion; self.pages = pages
        self.patches = patches; self.insertions = insertions; self.assets = assets
    }
}

/// Native callers and the isolated web bridge share the same validated changes.
public enum UniversalWebsiteOperation: Sendable, Equatable {
    case setText(target: UniversalElementTarget, value: String)
    case setStyle(target: UniversalElementTarget, style: UniversalTypography)
    case replaceImage(target: UniversalElementTarget, assetID: String)
    case setPosition(target: UniversalElementTarget, position: UniversalElementPosition)
    case insertText(UniversalInsertedText)
    case removeInsertion(id: String)
    case removePatch(id: String)
}

public struct UniversalWebsiteChange: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Hashable { case patch, insertion, asset, page }
    public let id: String
    public let kind: Kind
    public let pagePath: String?
    public let before: String?
    public let after: String?
}

/// Portable edits over a rendered DOM. This document does not infer framework
/// source code and never stores a live DOM serialization or executable CSS/HTML.
public struct UniversalWebsiteDocument: Sendable {
    public static let manifestPath = "agentshelf.design.json"
    public static let runtimePath = "agentshelf-runtime.js"
    public private(set) var manifest: UniversalWebsiteManifest
    private let baseline: UniversalWebsiteManifest
    private let initial: UniversalWebsiteManifest
    private let initialContent: String
    private let baselineContent: String
    private var undoHistory: [UniversalWebsiteManifest] = []
    private var redoHistory: [UniversalWebsiteManifest] = []
    private var coalescingKey: String?
    private var discoveredPages: [UniversalWebsitePage] = []
    private var assetRegistry: [UniversalWebsiteAsset]
    private static let historyLimit = 50

    public init(manifest: UniversalWebsiteManifest) throws {
        try Self.validate(manifest)
        let content = try Self.encode(manifest)
        self.manifest = manifest; baseline = manifest; initial = manifest
        assetRegistry = manifest.assets
        initialContent = content; baselineContent = content
    }

    public init(content: String, originalContent: String? = nil) throws {
        let value = try Self.decode(content)
        let originalContent = originalContent ?? content
        let original = try Self.decode(originalContent)
        manifest = value; initial = value; baseline = original
        assetRegistry = value.assets
        initialContent = content; baselineContent = originalContent
    }

    /// Discovery/import catalogs stay available to the bridge without becoming
    /// source changes until an actual element references their new metadata.
    public var persistentManifest: UniversalWebsiteManifest {
        var value = manifest
        let referencedPages = Set(value.patches.map(\.pagePath) + value.insertions.map(\.pagePath))
        let transientPaths = Set(discoveredPages.map(\.path))
        value.pages.removeAll { transientPaths.contains($0.path) && !referencedPages.contains($0.path) }
        let existingAssets = Set(baseline.assets.map(\.id))
        let referencedAssets = Set(value.patches.compactMap(\.imageAsset))
        value.assets.removeAll { !existingAssets.contains($0.id) && !referencedAssets.contains($0.id) }
        return value
    }
    public var isChanged: Bool { persistentManifest != baseline }
    public var canUndo: Bool { !undoHistory.isEmpty }
    public var canRedo: Bool { !redoHistory.isEmpty }

    public func encodedContent() throws -> String {
        let value = persistentManifest
        if value == initial { return initialContent }
        if value == baseline { return baselineContent }
        return try Self.encode(value)
    }

    public func validateForSaving() throws { try Self.validate(persistentManifest) }

    /// Whole-manifest bridge messages cannot invent entry files or claim that
    /// arbitrary image paths have been approved by the native importer.
    public mutating func replaceManifest(content: String, coalescingKey: String? = nil) throws {
        let candidate = try Self.decode(content)
        guard candidate.pages == manifest.pages, candidate.assets == manifest.assets,
              candidate.formatVersion == manifest.formatVersion, candidate.runtimeVersion == manifest.runtimeVersion
        else { throw WebsiteSourceError.invalidContent }
        try commit(candidate, coalescingKey: coalescingKey)
    }

    public mutating func registerAsset(_ asset: UniversalWebsiteAsset, coalescingKey: String? = nil) throws {
        var next = manifest
        if let existing = next.assets.first(where: { $0.id == asset.id }) {
            guard existing == asset else { throw WebsiteSourceError.changed }
            return
        }
        next.assets.append(asset)
        try Self.validate(next)
        manifest = next; assetRegistry = next.assets
        self.coalescingKey = nil
    }

    /// Advancing a saved baseline must not revoke catalogs already approved for
    /// the still-mounted editor. Inherit metadata only, never prior patches or
    /// source bytes. Unused imports and visited routes remain memory-only.
    public mutating func inheritCatalog(from prior: UniversalWebsiteDocument) throws {
        let currentPages = Dictionary(uniqueKeysWithValues: manifest.pages.map { ($0.path, $0) })
        let currentAssets = Dictionary(uniqueKeysWithValues: manifest.assets.map { ($0.id, $0) })
        let approvedEntries = Set(manifest.pages.map(\.entryPath))
        var next = manifest
        var inheritedPages = prior.manifest.pages
        var inheritedAssets = prior.manifest.assets
        for page in prior.manifest.pages {
            if let current = currentPages[page.path] {
                guard current == page else { throw WebsiteSourceError.changed }
            } else {
                guard approvedEntries.contains(page.entryPath) else { throw WebsiteSourceError.invalidPath }
            }
        }
        for asset in prior.manifest.assets {
            if let current = currentAssets[asset.id], current != asset { throw WebsiteSourceError.changed }
        }
        let priorPaths = Set(inheritedPages.map(\.path)), priorAssets = Set(inheritedAssets.map(\.id))
        inheritedPages += manifest.pages.filter { !priorPaths.contains($0.path) }
        inheritedAssets += manifest.assets.filter { !priorAssets.contains($0.id) }
        next.pages = inheritedPages; next.assets = inheritedAssets
        try Self.validate(next)
        let baselinePaths = Set(baseline.pages.map(\.path))
        let priorDiscoveredPaths = Set(prior.discoveredPages.map(\.path))
        var discovered = discoveredPages
        for page in prior.manifest.pages where !baselinePaths.contains(page.path) &&
            (currentPages[page.path] == nil || priorDiscoveredPaths.contains(page.path)) &&
            !discovered.contains(where: { $0.path == page.path }) {
            discovered.append(page)
        }
        manifest = next; assetRegistry = inheritedAssets; discoveredPages = discovered; coalescingKey = nil
    }

    /// Visiting a client-side route is not a user-authored page insertion. It
    /// may only reuse a previously approved HTML entry and has no undo step.
    public mutating func discoverPage(_ page: UniversalWebsitePage) throws {
        if let existing = manifest.pages.first(where: { $0.path == page.path }) {
            guard existing.entryPath == page.entryPath else { throw WebsiteSourceError.changed }
            return
        }
        guard manifest.pages.contains(where: { $0.entryPath == page.entryPath }) else { throw WebsiteSourceError.invalidPath }
        var next = manifest
        next.pages.append(page)
        try Self.validate(next)
        discoveredPages.append(page); manifest = next; coalescingKey = nil
    }

    public mutating func registerPage(_ page: UniversalWebsitePage) throws {
        var next = manifest
        if let existing = next.pages.first(where: { $0.path == page.path }) {
            guard existing == page else { throw WebsiteSourceError.changed }
            return
        }
        next.pages.append(page)
        try commit(next, coalescingKey: nil)
    }

    public mutating func apply(_ operation: UniversalWebsiteOperation, coalescingKey: String? = nil) throws {
        var next = manifest
        switch operation {
        case let .setText(target, value):
            try update(target, in: &next) { $0.text = value }
        case let .setStyle(target, style):
            try update(target, in: &next) { $0.style = style }
        case let .replaceImage(target, assetID):
            try update(target, in: &next) { $0.imageAsset = assetID }
        case let .setPosition(target, position):
            try update(target, in: &next) { $0.position = position }
        case let .insertText(element):
            if let index = next.insertions.firstIndex(where: { $0.id == element.id }) { next.insertions[index] = element }
            else { next.insertions.append(element) }
        case let .removeInsertion(id):
            next.insertions.removeAll(where: { $0.id == id })
        case let .removePatch(id):
            next.patches.removeAll(where: { $0.id == id })
        }
        try commit(next, coalescingKey: coalescingKey)
    }

    public mutating func finishUndoGroup() { coalescingKey = nil }
    @discardableResult public mutating func undo() -> Bool {
        guard let previous = undoHistory.popLast() else { return false }
        redoHistory.append(manifest); manifest = restoringCatalogs(to: previous); coalescingKey = nil
        return true
    }
    @discardableResult public mutating func redo() -> Bool {
        guard let next = redoHistory.popLast() else { return false }
        undoHistory.append(manifest); manifest = restoringCatalogs(to: next); coalescingKey = nil
        return true
    }

    public func changes() -> [UniversalWebsiteChange] {
        let current = persistentManifest
        var result: [UniversalWebsiteChange] = []
        appendChanges(baseline.patches, current.patches, kind: .patch, page: { $0.pagePath }, into: &result)
        appendChanges(baseline.insertions, current.insertions, kind: .insertion, page: { $0.pagePath }, into: &result)
        appendChanges(baseline.assets, current.assets, kind: .asset, page: { _ in nil }, into: &result)
        let oldPages = Dictionary(uniqueKeysWithValues: baseline.pages.map { ($0.path, $0) })
        let newPages = Dictionary(uniqueKeysWithValues: current.pages.map { ($0.path, $0) })
        for id in Set(oldPages.keys).union(newPages.keys).sorted() where oldPages[id] != newPages[id] {
            result.append(.init(id: "page:" + id, kind: .page, pagePath: id,
                before: oldPages[id].flatMap { try? Self.encode($0) }, after: newPages[id].flatMap { try? Self.encode($0) }))
        }
        return result
    }

    private func restoringCatalogs(to value: UniversalWebsiteManifest) -> UniversalWebsiteManifest {
        var value = value
        for page in discoveredPages where !value.pages.contains(where: { $0.path == page.path }) { value.pages.append(page) }
        value.assets = assetRegistry
        return value
    }

    private func appendChanges<T: Identifiable & Encodable & Equatable>(_ before: [T], _ after: [T],
        kind: UniversalWebsiteChange.Kind, page: (T) -> String?, into changes: inout [UniversalWebsiteChange]) where T.ID == String {
        let old = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0) })
        let new = Dictionary(uniqueKeysWithValues: after.map { ($0.id, $0) })
        for id in Set(old.keys).union(new.keys).sorted() where old[id] != new[id] {
            changes.append(.init(id: kind.rawValue + ":" + id, kind: kind, pagePath: new[id].flatMap(page) ?? old[id].flatMap(page),
                before: old[id].flatMap { try? Self.encode($0) }, after: new[id].flatMap { try? Self.encode($0) }))
        }
    }

    private func update(_ target: UniversalElementTarget, in value: inout UniversalWebsiteManifest,
                        mutate: (inout UniversalElementPatch) -> Void) throws {
        if let index = value.patches.firstIndex(where: { $0.id == target.id }) {
            guard value.patches[index].target == target else { throw WebsiteSourceError.changed }
            mutate(&value.patches[index])
        } else {
            var patch = UniversalElementPatch(id: target.id, pagePath: target.pagePath, anchor: target.anchor)
            mutate(&patch); value.patches.append(patch)
        }
    }

    private mutating func commit(_ next: UniversalWebsiteManifest, coalescingKey: String?) throws {
        try Self.validate(next)
        guard next != manifest else { return }
        if coalescingKey == nil || coalescingKey != self.coalescingKey {
            undoHistory.append(manifest)
            if undoHistory.count > Self.historyLimit { undoHistory.removeFirst(undoHistory.count - Self.historyLimit) }
        }
        manifest = next; redoHistory = []; self.coalescingKey = coalescingKey
    }

    private static func decode(_ content: String) throws -> UniversalWebsiteManifest {
        guard content.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        guard let data = content.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data)
        else { throw WebsiteSourceError.invalidContent }
        try validateJSONShape(json)
        guard let value = try? JSONDecoder().decode(UniversalWebsiteManifest.self, from: data)
        else { throw WebsiteSourceError.invalidContent }
        try validate(value)
        return value
    }

    private static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), data.count + 1 <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    public static func validate(_ value: UniversalWebsiteManifest) throws {
        guard value.formatVersion == 1, value.runtimeVersion == 1, !value.pages.isEmpty, value.pages.count <= 512,
              value.patches.count + value.insertions.count <= 2048, value.assets.count <= WebsiteLimits.resourceCount
        else { throw WebsiteSourceError.invalidContent }
        var pagePaths = Set<String>()
        for page in value.pages {
            guard validRoute(page.path), pagePaths.insert(page.path).inserted,
                  validRelativePath(page.entryPath), ["html", "htm"].contains((page.entryPath as NSString).pathExtension.lowercased()),
                  (page.title?.utf8.count ?? 0) <= 512 else { throw WebsiteSourceError.invalidPath }
        }
        var assetIDs = Set<String>(), totalBytes = 0
        for asset in value.assets {
            try validate(asset: asset)
            guard assetIDs.insert(asset.id).inserted else { throw WebsiteSourceError.invalidContent }
            totalBytes += asset.byteCount
            guard totalBytes <= WebsiteLimits.totalResourceBytes else { throw WebsiteSourceError.oversized }
        }
        var ids = Set<String>()
        for patch in value.patches {
            guard validID(patch.id), ids.insert(patch.id).inserted, pagePaths.contains(patch.pagePath),
                  patch.text != nil || patch.style != nil || patch.imageAsset != nil || patch.position != nil
            else { throw WebsiteSourceError.invalidContent }
            try validate(anchor: patch.anchor)
            if let text = patch.text {
                guard patch.anchor.textNodeIndex != nil, patch.anchor.exact != nil else { throw WebsiteSourceError.invalidContent }
                try validateText(text)
            }
            if let style = patch.style { try validate(style: style) }
            if let image = patch.imageAsset {
                guard patch.anchor.tag == "img", assetIDs.contains(image), patch.text == nil else { throw WebsiteSourceError.invalidContent }
            }
            if let position = patch.position { try validate(position: position) }
        }
        for element in value.insertions {
            guard UUID(uuidString: element.id) != nil, ids.insert(element.id).inserted, pagePaths.contains(element.pagePath)
            else { throw WebsiteSourceError.invalidContent }
            try validateText(element.text)
            if let style = element.style { try validate(style: style) }
            try validate(position: element.position)
        }
        _ = try encode(value)
    }

    public static func validate(asset: UniversalWebsiteAsset) throws {
        let extensions = ["image/png": "png", "image/jpeg": "jpg", "image/webp": "webp"]
        guard asset.id.count == 64, asset.id.unicodeScalars.allSatisfy(CharacterSet(charactersIn: "0123456789abcdef").contains),
              let suffix = extensions[asset.mimeType], asset.path == "agentshelf-assets/" + asset.id + "." + suffix,
              asset.width > 0, asset.height > 0, asset.width <= 8192, asset.height <= 8192,
              Int64(asset.width) * Int64(asset.height) <= 16_000_000,
              asset.byteCount > 0, asset.byteCount <= WebsiteLimits.resourceBytes else { throw WebsiteSourceError.invalidContent }
    }

    private static func validateText(_ text: String) throws {
        guard text.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        guard !text.contains("\0") else { throw WebsiteSourceError.invalidContent }
    }
    private static func validate(anchor: UniversalDOMAnchor) throws {
        let tagCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        guard !anchor.selector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, anchor.selector.utf8.count <= 4096,
              !anchor.selector.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !anchor.tag.isEmpty, anchor.tag.count <= 64, anchor.tag.unicodeScalars.allSatisfy(tagCharacters.contains),
              !["script", "style", "iframe", "frame", "object", "embed", "link", "meta", "base"].contains(anchor.tag),
              anchor.textNodeIndex.map({ (0...10_000).contains($0) }) ?? true,
              (anchor.exact?.utf8.count ?? 0) <= WebsiteLimits.contentBytes,
              (anchor.prefix?.utf8.count ?? 0) <= 512, (anchor.suffix?.utf8.count ?? 0) <= 512
        else { throw WebsiteSourceError.invalidContent }
    }
    private static func validate(style: UniversalTypography) throws {
        guard style.font != nil || style.fontSize != nil || style.color != nil || style.alignment != nil || style.weight != nil
        else { throw WebsiteSourceError.invalidContent }
        if let size = style.fontSize, !size.isFinite || !(8...200).contains(size) { throw WebsiteSourceError.invalidContent }
        if let weight = style.weight, !(100...900).contains(weight) || weight % 100 != 0 { throw WebsiteSourceError.invalidContent }
        if let color = style.color {
            guard [7, 9].contains(color.utf8.count), color.first == "#",
                  color.dropFirst().unicodeScalars.allSatisfy(CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains)
            else { throw WebsiteSourceError.invalidContent }
        }
    }
    private static func validate(position: UniversalElementPosition) throws {
        try validate(anchor: position.container)
        guard position.x.isFinite, position.y.isFinite, (0...1).contains(position.x), (0...1).contains(position.y)
        else { throw WebsiteSourceError.invalidContent }
        if let width = position.width {
            guard width.isFinite, width > 0, width <= 1, position.x + width <= 1.000001 else { throw WebsiteSourceError.invalidContent }
        }
    }
    private static func validID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && !value.contains(where: { $0.isWhitespace || $0.isNewline }) &&
            !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    private static func validRoute(_ value: String) -> Bool {
        guard value.hasPrefix("/"), !value.hasPrefix("//"), value.utf8.count <= 4096, !value.contains("\\"),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let parts = URLComponents(string: value), parts.scheme == nil, parts.host == nil,
              let path = parts.percentEncodedPath.removingPercentEncoding else { return false }
        return !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
    }
    static func validRelativePath(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("/"), !value.contains("\\"), !value.contains(":"), !value.contains("%"),
              !value.contains("?"), !value.contains("#"), value.utf8.count <= 4096,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        return value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }

    /// Reject unknown executable-looking or future properties rather than
    /// preserving unchecked raw JSON through the exact-byte no-change path.
    private static func validateJSONShape(_ json: Any) throws {
        func object(_ value: Any, keys: Set<String>) throws -> [String: Any] {
            guard let result = value as? [String: Any], Set(result.keys).isSubset(of: keys) else { throw WebsiteSourceError.invalidContent }
            return result
        }
        let anchorKeys: Set<String> = ["selector", "tag", "textNodeIndex", "exact", "prefix", "suffix"]
        func anchor(_ value: Any) throws { _ = try object(value, keys: anchorKeys) }
        func style(_ value: Any) throws { _ = try object(value, keys: ["font", "fontSize", "color", "alignment", "weight"]) }
        func position(_ value: Any) throws {
            let value = try object(value, keys: ["container", "x", "y", "width", "coordinateSpace", "breakpoint"])
            if let container = value["container"] { try anchor(container) }
        }
        let root = try object(json, keys: ["formatVersion", "runtimeVersion", "pages", "patches", "insertions", "assets"])
        for value in root["pages"] as? [Any] ?? [] { _ = try object(value, keys: ["path", "entryPath", "title"]) }
        for value in root["assets"] as? [Any] ?? [] { _ = try object(value, keys: ["id", "path", "mimeType", "width", "height", "byteCount"]) }
        for value in root["patches"] as? [Any] ?? [] {
            let value = try object(value, keys: ["id", "pagePath", "anchor", "text", "style", "imageAsset", "position"])
            if let candidate = value["anchor"] { try anchor(candidate) }
            if let candidate = value["style"], !(candidate is NSNull) { try style(candidate) }
            if let candidate = value["position"], !(candidate is NSNull) { try position(candidate) }
        }
        for value in root["insertions"] as? [Any] ?? [] {
            let value = try object(value, keys: ["id", "pagePath", "text", "style", "position"])
            if let candidate = value["style"], !(candidate is NSNull) { try style(candidate) }
            if let candidate = value["position"] { try position(candidate) }
        }
    }
}
