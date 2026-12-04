import Foundation

private final class WebsiteResourceBundleMarker: NSObject {}

public struct WebsiteInlineEdit: Codable, Sendable, Equatable {
    public let id: String
    public let value: String
    public let nonce: String
    public init(id: String, value: String, nonce: String) { self.id = id; self.value = value; self.nonce = nonce }
}

public struct WebsitePreview: Sendable, Equatable {
    public let html: String
    public let resources: [String: Data]
    public let bridgeScript: String
    public let pageID: String
    public let nonce: String
    public let editableFieldIDs: Set<String>
    /// Page ID to the site's relative route, used only for native page navigation.
    public let pagePaths: [String: String]
    public let editing: Bool
    public let isUniversal: Bool
    public let entryPath: String
    public let hasUniversalEditor: Bool
    public let pageEntries: [String: String]

    public init(html: String, resources: [String: Data], bridgeScript: String, pageID: String, nonce: String,
                editableFieldIDs: Set<String>, pagePaths: [String: String], editing: Bool,
                isUniversal: Bool = false, entryPath: String = "index.html", hasUniversalEditor: Bool = false,
                pageEntries: [String: String] = [:]) {
        self.html = html; self.resources = resources; self.bridgeScript = bridgeScript
        self.pageID = pageID; self.nonce = nonce; self.editableFieldIDs = editableFieldIDs
        self.pagePaths = pagePaths; self.editing = editing; self.isUniversal = isUniversal
        self.entryPath = entryPath; self.hasUniversalEditor = hasUniversalEditor
        self.pageEntries = pageEntries
    }

    public func validatedEdit(id: String, value: String, nonce: String) throws -> WebsiteInlineEdit {
        guard editing, self.nonce == nonce, editableFieldIDs.contains(id), value.utf8.count <= WebsiteLimits.contentBytes else {
            throw WebsiteSourceError.invalidContent
        }
        return WebsiteInlineEdit(id: id, value: value, nonce: nonce)
    }
}

public enum WebsitePreviewBuilder {
    public static let scheme = "agentshelf-site"
    public static let host = "preview"
    public static let baseURL = URL(string: "agentshelf-site://preview/")!
    public static let contentSecurityPolicy = "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'self'; form-action 'none'; media-src 'none'; worker-src 'none'"

    public static func build(snapshot: WebsiteSnapshot, document: WebsiteDocument, pageID: String, editing: Bool, nonce: String,
                             assetResources: [String: Data] = [:]) throws -> WebsitePreview {
        if document.isUniversal {
            return try buildUniversal(snapshot: snapshot, document: document, pageID: pageID, editing: editing, nonce: nonce, assetResources: assetResources)
        }
        guard document.pages.contains(where: { $0.id == pageID }), !nonce.isEmpty, nonce.utf8.count <= 256,
              let index = snapshot.resources["index.html"], let template = String(data: index, encoding: .utf8),
              template.components(separatedBy: "<!-- ZYAI_SITE_CONTENT -->").count == 2,
              snapshot.resources.count <= WebsiteLimits.resourceCount else { throw WebsiteSourceError.missingResource }
        var resources: [String: Data] = [:], bytes = 0
        for (path, data) in snapshot.resources {
            guard isSafeResourcePath(path) else { throw WebsiteSourceError.invalidPath }
            guard data.count <= WebsiteLimits.resourceBytes else { throw WebsiteSourceError.oversized }
            bytes += data.count
            guard bytes <= WebsiteLimits.totalResourceBytes else { throw WebsiteSourceError.oversized }
            resources[path] = data
        }
        let featuredCard = pageID == "home" && hasFeaturedCard(template: template, resources: resources)
        if featuredCard, editing { pauseFeaturedAutoplay(in: &resources) }
        let content = try document.encodedContent()
        guard content.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        let embedded = "<script type=\"application/json\" id=\"site-content\" data-page=\"\(attribute(pageID))\">\(escapeScriptJSON(content))</script>"
        var html = try removingManagedRuntime(from: template).replacingOccurrences(of: "<!-- ZYAI_SITE_CONTENT -->", with: embedded)
        let policy = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(attribute(contentSecurityPolicy))\"><base href=\"\(baseURL.absoluteString)\">"
        guard let head = html.range(of: #"<head(?:\s[^>]*)?>"#, options: [.regularExpression, .caseInsensitive]) else { throw WebsiteSourceError.missingResource }
        html.insert(contentsOf: policy, at: head.upperBound)
        resources["index.html"] = Data(html.utf8)

        let fields = document.fields.filter { field in
            field.pageID == nil || field.pageID == pageID ||
                (featuredCard && field.pageID == "works" && field.entryIndex != nil &&
                 ["title", "body", "meta"].contains(field.key))
        }.compactMap { field -> [String: Any]? in
            guard let value = document.value(for: field.id) else { return nil }
            return ["id": field.id, "key": field.key, "label": field.label, "value": value,
                    "pageID": field.pageID as Any? ?? NSNull(), "entryIndex": field.entryIndex as Any? ?? NSNull()]
        }
        let configuration: [String: Any] = ["nonce": nonce, "pageID": pageID, "editing": editing,
            "maximumBytes": WebsiteLimits.contentBytes, "fields": fields]
        let configData = try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let url = resourceBundle.url(forResource: "WebsiteEditorBridge", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8) else { throw WebsiteSourceError.missingResource }
        let legacyBridge = script.replacingOccurrences(of: "__AGENTSHELF_EDITOR_CONFIG__", with: escapeScriptJSON(String(decoding: configData, as: UTF8.self)))
        let route = document.universalManifest.pages.first { $0.entryPath == pageID || $0.path == document.pages.first(where: { $0.id == pageID })?.path }?.path
            ?? normalizedPagePath(document.pages.first(where: { $0.id == pageID })?.path ?? "/")
        let bridge = legacyBridge + "\n;\n" + (try universalEditorScript(document: document, pagePath: route, entryPath: "index.html", editing: editing, nonce: nonce))
        resources.merge(assetResources) { _, imported in imported }
        guard resources.count <= WebsiteLimits.resourceCount,
              resources.values.allSatisfy({ $0.count <= WebsiteLimits.resourceBytes }),
              resources.values.reduce(0, { $0 + $1.count }) <= WebsiteLimits.totalResourceBytes,
              resources.keys.allSatisfy(isSafeResourcePath) else { throw WebsiteSourceError.oversized }
        var allowed = Set(fields.compactMap { $0["id"] as? String })
        allowed.insert("/__universal/document")
        return WebsitePreview(html: html, resources: resources, bridgeScript: bridge, pageID: pageID, nonce: nonce,
            editableFieldIDs: allowed,
            pagePaths: Dictionary(uniqueKeysWithValues: document.pages.map { ($0.id, $0.path) }), editing: editing, hasUniversalEditor: true)
    }

    private static func hasFeaturedCard(template: String, resources: [String: Data]) -> Bool {
        guard template.contains("recent-name"), template.contains("recent-description"),
              let data = resources["recent.js"], let script = String(data: data, encoding: .utf8) else { return false }
        return ["window.showRecent", ".recent-name", ".recent-description", "dataset.position", "aria-current"].allSatisfy(script.contains)
    }

    /// Adapt only the in-memory preview of the known carousel renderer. Its
    /// timer is closed over in the page world, so the isolated editing bridge
    /// cannot stop it directly. Manual navigation keeps using the site's code.
    private static func pauseFeaturedAutoplay(in resources: inout [String: Data]) {
        guard let data = resources["recent.js"], var script = String(data: data, encoding: .utf8),
              script.contains("window.showRecent"), script.contains(".recent-name"), script.contains(".recent-description"),
              let expression = try? NSRegularExpression(pattern: #"function\s+schedule\s*\(\s*\)\s*\{\s*clearTimeout\(\s*timer\s*\);"#),
              let callback = try? NSRegularExpression(pattern: #"timer\s*=\s*setTimeout\(\s*next\s*,\s*([0-9]+)\s*\)"#)
        else { return }
        let whole = NSRange(script.startIndex..<script.endIndex, in: script)
        guard expression.numberOfMatches(in: script, range: whole) == 1,
              callback.numberOfMatches(in: script, range: whole) == 1 else { return }
        script = callback.stringByReplacingMatches(in: script, range: whole,
            withTemplate: "timer = setTimeout(() => { if (document.documentElement.dataset.agentshelfEditing !== 'true') next(); }, $1)")
        guard let match = expression.firstMatch(in: script, range: NSRange(script.startIndex..<script.endIndex, in: script)),
              let range = Range(match.range, in: script) else { return }
        script.insert(contentsOf: "\n    if (document.documentElement.dataset.agentshelfEditing === 'true') return;", at: range.upperBound)
        resources["recent.js"] = Data(script.utf8)
    }

    public static func isSafeResourcePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("?"), !path.contains("#"),
              !path.contains("%"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              (path == UniversalWebsitePublication.runtimeLicensePath ||
               WebsiteLimits.resourceExtensions.contains((path as NSString).pathExtension.lowercased())) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Decode exactly once, then reject traversal or ambiguous encoded path segments.
    public static func resourcePath(for url: URL, expectedHost: String = host) -> String? {
        guard url.scheme == scheme, url.host == expectedHost, url.user == nil, url.password == nil, url.port == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let path = components.percentEncodedPath.removingPercentEncoding else { return nil }
        let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let result = relative.isEmpty ? "index.html" : relative
        return isSafeResourcePath(result) ? result : nil
    }

    public static func escapeScriptJSON(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "\\u0026").replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: ">", with: "\\u003e").replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func attribute(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    static var resourceBundle: Bundle {
        // Under Xcode's xctest host, Bundle.main is the developer-tool runner.
        // The module's owning bundle (or another loaded test bundle) contains
        // the package resources; do not rely on a compiled development path.
        let owners = [Bundle.main, Bundle(for: WebsiteResourceBundleMarker.self)] + Bundle.allBundles
        var seen = Set<String>()
        for owner in owners where seen.insert(owner.bundleURL.path).inserted {
            if let resources = findResourceBundle(executableURL: owner.executableURL, mainResourceURL: owner.resourceURL,
                                                 mainBundleURL: owner.bundleURL) { return resources }
        }
        return Bundle.main
    }

    static func findResourceBundle(executableURL: URL?, mainResourceURL: URL?, mainBundleURL: URL) -> Bundle? {
        resourceBundleCandidates(executableURL: executableURL, mainResourceURL: mainResourceURL,
                                 mainBundleURL: mainBundleURL).compactMap(Bundle.init(url:)).first
    }

    static func resourceBundleCandidates(executableURL: URL?, mainResourceURL: URL?, mainBundleURL: URL) -> [URL] {
        let name = "AgentShelf_AgentShelfWebsite.bundle"
        var candidates: [URL] = []
        if let mainResourceURL { candidates.append(mainResourceURL.appendingPathComponent(name)) }
        candidates.append(mainBundleURL.appendingPathComponent("Contents/Resources/" + name))
        candidates.append(mainBundleURL.appendingPathComponent(name))
        if let executableURL {
            // Bundle.main may describe the helper directory rather than its
            // enclosing .app. Resolve CLI symlinks before looking beside the
            // actual executable or in Contents/Resources.
            let directory = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
            candidates.append(directory.appendingPathComponent(name))
            candidates.append(directory.deletingLastPathComponent().appendingPathComponent("Resources/" + name))
        }
        if mainBundleURL.pathExtension == "xctest" {
            // SwiftPM can leave test resources beside its generated test bundle.
            candidates.append(mainBundleURL.deletingLastPathComponent().appendingPathComponent(name))
        }
        var seen = Set<String>()
        return candidates.map(\.standardizedFileURL).filter { seen.insert($0.path).inserted }
    }
}
