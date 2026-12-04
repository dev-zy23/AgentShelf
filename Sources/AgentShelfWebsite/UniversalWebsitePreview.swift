import Foundation

/// Capabilities are introduced as independently verified application updates.
public enum WebsiteEditorCapabilities {
    public static let typography = false
    public static let images = false
    public static let positioning = false
    public static let insertion = false
}

extension WebsitePreviewBuilder {
    static func removingManagedRuntime(from html: String) throws -> String {
        let managed = try NSRegularExpression(pattern: #"(?s)<!--\s*AgentShelf:runtime:start\s*-->.*?<!--\s*AgentShelf:runtime:end\s*-->"#)
        return managed.stringByReplacingMatches(in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "")
    }
    static func normalizedPagePath(_ path: String) -> String {
        let value = path.isEmpty ? "/" : (path.hasPrefix("/") ? path : "/" + path)
        return value == "/index.html" || value == "/index.htm" ? "/" : value
    }

    static func universalEditorScript(document: WebsiteDocument, pagePath: String, entryPath: String,
                                      editing: Bool, nonce: String) throws -> String {
        let manifest = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document.universalManifest))
        let depth = max(0, entryPath.split(separator: "/").count - 1)
        let config: [String: Any] = [
            "nonce": nonce, "pagePath": normalizedPagePath(pagePath), "document": manifest, "editing": editing,
            "routeMode": document.isUniversal ? "location" : "declared",
            "assetRootPath": depth == 0 ? "./" : String(repeating: "../", count: depth),
            "maximumTextBytes": WebsiteLimits.contentBytes,
            "capabilities": ["text": true, "typography": WebsiteEditorCapabilities.typography,
                             "images": WebsiteEditorCapabilities.images, "positioning": WebsiteEditorCapabilities.positioning,
                             "insertion": WebsiteEditorCapabilities.insertion]
        ]
        let json = try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let runtimeURL = resourceBundle.url(forResource: "UniversalWebsiteRuntime", withExtension: "js"),
              let editorURL = resourceBundle.url(forResource: "UniversalWebsiteEditorBridge", withExtension: "js") else {
            throw WebsiteSourceError.missingResource
        }
        let runtime = try String(contentsOf: runtimeURL, encoding: .utf8)
        let editor = try String(contentsOf: editorURL, encoding: .utf8)
        return runtime + "\n;\n" + editor.replacingOccurrences(of: "__AGENTSHELF_UNIVERSAL_CONFIG__",
            with: escapeScriptJSON(String(decoding: json, as: UTF8.self)))
    }

    static func buildUniversal(snapshot: WebsiteSnapshot, document: WebsiteDocument, pageID: String,
                               editing: Bool, nonce: String, assetResources: [String: Data]) throws -> WebsitePreview {
        guard !nonce.isEmpty, nonce.utf8.count <= 256,
              let page = document.universalManifest.pages.first(where: { $0.path == pageID }),
              let data = snapshot.resources[page.entryPath], let original = String(data: data, encoding: .utf8)
        else { throw WebsiteSourceError.missingResource }
        var resources = snapshot.resources
        resources.merge(assetResources) { _, imported in imported }
        var size = 0
        for (path, bytes) in resources {
            guard isSafeResourcePath(path) else { throw WebsiteSourceError.invalidPath }
            guard bytes.count <= WebsiteLimits.resourceBytes else { throw WebsiteSourceError.oversized }
            size += bytes.count
        }
        guard size <= WebsiteLimits.totalResourceBytes, resources.count <= WebsiteLimits.resourceCount else {
            throw WebsiteSourceError.oversized
        }
        // Preview uses its isolated editor. The production bootstrap is retained
        // in the source snapshot, but must not apply a second copy of the edits.
        var html = try removingManagedRuntime(from: original)
        let parent = (page.entryPath as NSString).deletingLastPathComponent
        let base = parent.isEmpty ? baseURL : baseURL.appendingPathComponent(parent, isDirectory: true)
        let policy = "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; frame-src 'none'; object-src 'none'; base-uri 'self'; form-action 'none'; media-src 'none'; worker-src 'none'"
        let prefix = "<meta http-equiv=\"Content-Security-Policy\" content=\"\(policy)\"><base data-agentshelf-preview href=\"\(base.absoluteString)\">"
        if let head = html.range(of: #"<head(?:\s[^>]*)?>"#, options: [.regularExpression, .caseInsensitive]) {
            html.insert(contentsOf: prefix, at: head.upperBound)
        } else { html = "<head>" + prefix + "</head>" + html }
        resources[page.entryPath] = Data(html.utf8)
        return WebsitePreview(html: html, resources: resources,
            bridgeScript: try universalEditorScript(document: document, pagePath: page.path, entryPath: page.entryPath, editing: editing, nonce: nonce),
            pageID: pageID, nonce: nonce, editableFieldIDs: ["/__universal/document"],
            pagePaths: Dictionary(uniqueKeysWithValues: document.pages.map { ($0.id, $0.path) }),
            editing: editing, isUniversal: true, entryPath: page.entryPath, hasUniversalEditor: true,
            pageEntries: Dictionary(uniqueKeysWithValues: document.universalManifest.pages.map { ($0.path, $0.entryPath) }))
    }
}
