import Foundation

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

    public static func build(snapshot: WebsiteSnapshot, document: WebsiteDocument, pageID: String, editing: Bool, nonce: String) throws -> WebsitePreview {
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
        let content = try document.encodedContent()
        guard content.utf8.count <= WebsiteLimits.contentBytes else { throw WebsiteSourceError.oversized }
        let embedded = "<script type=\"application/json\" id=\"site-content\" data-page=\"\(attribute(pageID))\">\(escapeScriptJSON(content))</script>"
        var html = template.replacingOccurrences(of: "<!-- ZYAI_SITE_CONTENT -->", with: embedded)
        let policy = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(attribute(contentSecurityPolicy))\"><base href=\"\(baseURL.absoluteString)\">"
        guard let head = html.range(of: #"<head(?:\s[^>]*)?>"#, options: [.regularExpression, .caseInsensitive]) else { throw WebsiteSourceError.missingResource }
        html.insert(contentsOf: policy, at: head.upperBound)
        resources["index.html"] = Data(html.utf8)

        let fields = document.fields.filter { $0.pageID == nil || $0.pageID == pageID }.compactMap { field -> [String: Any]? in
            guard let value = document.value(for: field.id) else { return nil }
            return ["id": field.id, "key": field.key, "label": field.label, "value": value,
                    "pageID": field.pageID as Any? ?? NSNull(), "entryIndex": field.entryIndex as Any? ?? NSNull()]
        }
        let configuration: [String: Any] = ["nonce": nonce, "pageID": pageID, "editing": editing,
            "maximumBytes": WebsiteLimits.contentBytes, "fields": fields]
        let configData = try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let url = resourceBundle.url(forResource: "WebsiteEditorBridge", withExtension: "js"),
              let script = try? String(contentsOf: url, encoding: .utf8) else { throw WebsiteSourceError.missingResource }
        let bridge = script.replacingOccurrences(of: "__AGENTSHELF_EDITOR_CONFIG__", with: escapeScriptJSON(String(decoding: configData, as: UTF8.self)))
        return WebsitePreview(html: html, resources: resources, bridgeScript: bridge, pageID: pageID, nonce: nonce,
            editableFieldIDs: Set(fields.compactMap { $0["id"] as? String }),
            pagePaths: Dictionary(uniqueKeysWithValues: document.pages.map { ($0.id, $0.path) }), editing: editing)
    }

    public static func isSafeResourcePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("?"), !path.contains("#"),
              !path.contains("%"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              WebsiteLimits.resourceExtensions.contains((path as NSString).pathExtension.lowercased()) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// Decode exactly once, then reject traversal or ambiguous encoded path segments.
    public static func resourcePath(for url: URL) -> String? {
        guard url.scheme == scheme, url.host == host, url.user == nil, url.password == nil, url.port == nil,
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

    private static var resourceBundle: Bundle {
        let name = "AgentShelf_AgentShelfWebsite.bundle"
        let candidates = [Bundle.main.resourceURL?.appendingPathComponent(name),
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/" + name)]
        for case let candidate? in candidates { if let bundle = Bundle(url: candidate) { return bundle } }
        return .module
    }
}
