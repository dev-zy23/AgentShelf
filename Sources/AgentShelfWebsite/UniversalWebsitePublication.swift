import Foundation
import CryptoKit

public enum UniversalWebsitePublicationError: Error, LocalizedError, Sendable {
    case buildRequired, missingBaseline, invalidRuntime, requestTooLarge
    public var errorDescription: String? {
        switch self {
        case .buildRequired: return "这个项目还没有可预览的 HTML 构建产物。请先用项目自己的工具构建，再选择生成的 dist、build、out 或静态网站目录；应用不会自动运行构建命令。"
        case .missingBaseline: return "这份修改涉及网页或图片，但缺少完整资源基准。请重新打开来源并核对草稿，不能只凭文案版本覆盖网站。"
        case .invalidRuntime: return "缺少可发布的网页编辑运行时，尚未写入来源。"
        case .requestTooLarge: return "这组网页与图片超出单次 GitHub 提交预算。草稿已保留，请减少本次图片或分开核对提交。"
        }
    }
}

/// Pure resource planning shared by local and GitHub publication. Files in a
/// Package are relative to the captured resource root, never native file paths.
public enum UniversalWebsitePublication {
    public static let manifestPath = UniversalWebsiteDocument.manifestPath
    public static let runtimePath = UniversalWebsiteDocument.runtimePath
    public static let runtimeLicensePath = "agentshelf-LICENSE.txt"
    public static let rootCandidates = ["", "public", "dist", "build", "out"]
    private static let startMarker = "<!-- AgentShelf:runtime:start -->"
    private static let endMarker = "<!-- AgentShelf:runtime:end -->"

    public struct Package: Sendable {
        public let files: [String: Data]
        public let resultingResources: [String: Data]
        public let contentRelativePath: String
    }

    public static func safePath(_ path: String) -> Bool {
        UniversalWebsiteDocument.validRelativePath(path) && !path.split(separator: "/").contains("node_modules")
    }

    public static func isBrowserResource(_ path: String) -> Bool {
        guard safePath(path) else { return false }
        if path == runtimeLicensePath { return true }
        let name = (path as NSString).lastPathComponent.lowercased()
        let excluded: Set<String> = ["package.json", "package-lock.json", "npm-shrinkwrap.json", "composer.json", "composer.lock",
            "deno.json", "deno.jsonc", "bun.lock", "bun.lockb", "yarn.lock", "pnpm-lock.yaml", "jsconfig.json"]
        guard !excluded.contains(name), !name.hasPrefix("tsconfig"), !name.hasSuffix(".config.js"),
              !name.hasSuffix(".config.mjs"), !name.hasSuffix(".config.json") else { return false }
        return WebsiteLimits.resourceExtensions.union(["json", "mjs", "htm"]).contains((path as NSString).pathExtension.lowercased())
    }

    public static func isRenderableHTML(_ data: Data) -> Bool {
        guard let html = String(data: data, encoding: .utf8), !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let sourceEntry = #"(?i)<script\b[^>]*\bsrc\s*=\s*["'][^"']*\.(?:tsx?|jsx|vue)(?:[?#][^"']*)?["']"#
        return html.range(of: sourceEntry, options: .regularExpression) == nil && !html.contains("%PUBLIC_URL%")
    }

    public static func emptyManifest(resources: [String: Data]) throws -> String {
        let paths = resources.keys.filter { ["html", "htm"].contains(($0 as NSString).pathExtension.lowercased()) }.sorted()
        let pages = paths.map { path -> UniversalWebsitePage in
            let route: String
            if path == "index.html" || path == "index.htm" { route = "/" }
            else if path.hasSuffix("/index.html") { route = "/" + String(path.dropLast("index.html".count)) }
            else if path.hasSuffix("/index.htm") { route = "/" + String(path.dropLast("index.htm".count)) }
            else { route = "/" + path }
            return UniversalWebsitePage(path: route, entryPath: path)
        }
        guard !pages.isEmpty else { throw UniversalWebsitePublicationError.buildRequired }
        return try UniversalWebsiteDocument(manifest: .init(pages: pages)).encodedContent()
    }

    public static func isLegacyContent(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return (root["schemaVersion"] as? NSNumber)?.intValue == 1 && root["site"] != nil && root["pages"] != nil
    }

    /// Recognized legacy content keeps its original source identity. Other
    /// content.json files remain ordinary same-origin browser resources.
    public static func document(resources: [String: Data], legacy: Data?, design: Data?) throws -> (content: String, filename: String) {
        guard let index = resources["index.html"], isRenderableHTML(index) else { throw UniversalWebsitePublicationError.buildRequired }
        if let legacy, isLegacyContent(legacy) || String(decoding: index, as: UTF8.self).contains("<!-- ZYAI_SITE_CONTENT -->") {
            guard let content = String(data: legacy, encoding: .utf8) else { throw WebsiteSourceError.invalidContent }
            _ = try WebsiteDocument(content: content)
            return (content, "content.json")
        }
        if let design {
            guard let content = String(data: design, encoding: .utf8) else { throw WebsiteSourceError.invalidContent }
            let parsed = try UniversalWebsiteDocument(content: content)
            for page in parsed.manifest.pages where resources[page.entryPath] == nil { throw WebsiteSourceError.missingResource }
            return (content, manifestPath)
        }
        return (try emptyManifest(resources: resources), manifestPath)
    }

    public static func requiresBundle(content: String) -> Bool {
        guard let data = content.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return root["formatVersion"] != nil || root["_agentshelf"] != nil
    }

    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func resourceRevision(resources: [String: Data], content: String) -> String {
        var value = Data(content.utf8)
        for path in resources.keys.sorted() {
            value.append(0); value.append(contentsOf: path.utf8); value.append(0)
            value.append(contentsOf: digest(resources[path]!).utf8)
        }
        return digest(value)
    }

    public static func build(snapshot: WebsiteSnapshot, content: String,
                             assetStore: WebsiteAssetStore = WebsiteAssetStore()) async throws -> Package {
        try Task.checkCancellation()
        let document = try WebsiteDocument(content: content, originalContent: snapshot.content)
        try document.validateForSaving()
        let manifest = document.universalManifest
        try UniversalWebsiteDocument.validate(manifest)
        let prefix = snapshot.resourceRoot.isEmpty ? "" : snapshot.resourceRoot + "/"
        guard snapshot.contentPath.hasPrefix(prefix) else { throw WebsiteSourceError.invalidPath }
        let filename = String(snapshot.contentPath.dropFirst(prefix.count))
        guard ["content.json", manifestPath].contains(filename) else { throw WebsiteSourceError.invalidPath }
        if let existing = snapshot.resources[runtimePath], !String(decoding: existing, as: UTF8.self).contains("__agentShelfUniversalRuntime") {
            throw WebsiteSourceError.changed
        }
        let legacy = filename == "content.json"
        let license = try runtimeLicenseData()
        if let existing = snapshot.resources[runtimeLicensePath], existing != license { throw WebsiteSourceError.changed }
        var files: [String: Data] = [filename: Data(try document.encodedContent().utf8),
                                   runtimePath: try runtimeData(), runtimeLicensePath: license]
        for entry in Set(manifest.pages.map(\.entryPath)) {
            guard safePath(entry), let html = snapshot.resources[entry] else { throw WebsiteSourceError.missingResource }
            files[entry] = try bootstrapHTML(html, entryPath: entry, manifestFilename: filename, legacy: legacy)
        }
        let referenced = Set(manifest.patches.compactMap(\.imageAsset))
        for asset in manifest.assets where referenced.contains(asset.id) {
            try Task.checkCancellation()
            if let existing = snapshot.resources[asset.path], existing.count == asset.byteCount, digest(existing) == asset.id {
                files[asset.path] = existing
            } else { files[asset.path] = try await assetStore.data(for: asset) }
        }
        var resources = snapshot.resources
        for (path, data) in files {
            guard safePath(path), data.count <= (path == filename ? WebsiteLimits.contentBytes : WebsiteLimits.resourceBytes) else { throw WebsiteSourceError.oversized }
            if path != filename { resources[path] = data }
        }
        guard resources.count <= WebsiteLimits.resourceCount,
              resources.values.reduce(0, { $0 + $1.count }) <= WebsiteLimits.totalResourceBytes else { throw WebsiteSourceError.oversized }
        return Package(files: files, resultingResources: resources, contentRelativePath: filename)
    }

    public static func bootstrapHTML(_ data: Data, entryPath: String, manifestFilename: String, legacy: Bool) throws -> Data {
        guard safePath(entryPath), ["content.json", manifestPath].contains(manifestFilename),
              var html = String(data: data, encoding: .utf8) else { throw WebsiteSourceError.invalidPath }
        let starts = html.components(separatedBy: startMarker).count - 1
        let ends = html.components(separatedBy: endMarker).count - 1
        guard starts == ends, starts <= 1 else { throw WebsiteSourceError.invalidContent }
        if starts == 1 {
            guard let start = html.range(of: startMarker), let end = html.range(of: endMarker), start.lowerBound < end.lowerBound else { throw WebsiteSourceError.invalidContent }
            html.removeSubrange(start.lowerBound..<end.upperBound)
        }
        let up = String(repeating: "../", count: max(0, entryPath.split(separator: "/").count - 1))
        let key = legacy ? " data-manifest-key=\"_agentshelf\"" : ""
        let script = startMarker + "<script defer data-agentshelf-runtime src=\"" + up + runtimePath + "\" data-manifest=\"" + manifestFilename + "\"" + key + "></script>" + endMarker
        if let body = html.range(of: "</body>", options: [.caseInsensitive, .backwards]) { html.insert(contentsOf: script, at: body.lowerBound) }
        else { html += script }
        return Data(html.utf8)
    }

    private static func runtimeData() throws -> Data {
        guard let url = WebsitePreviewBuilder.resourceBundle.url(forResource: "UniversalWebsiteRuntime", withExtension: "js"),
              let data = try? Data(contentsOf: url), !data.isEmpty else { throw UniversalWebsitePublicationError.invalidRuntime }
        return data
    }

    private static func runtimeLicenseData() throws -> Data {
        guard let url = WebsitePreviewBuilder.resourceBundle.url(forResource: "AgentshelfRuntimeLicense", withExtension: "txt"),
              let data = try? Data(contentsOf: url), !data.isEmpty else { throw UniversalWebsitePublicationError.invalidRuntime }
        return data
    }
}
