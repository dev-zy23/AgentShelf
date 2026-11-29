import Foundation
import CryptoKit
import Darwin
import AgentShelfCore

public enum GitHubCLIInstallationError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedArchitecture, invalidRelease, untrustedURL, downloadTooLarge
    case checksumMismatch, invalidArchive, invalidExecutable, network, timeout, disk, requestRejected, rateLimited, installationInProgress

    public var errorDescription: String? {
        switch self {
        case .unsupportedArchitecture: return "此 Mac 的处理器架构暂不支持自动安装 GitHub CLI。"
        case .invalidRelease: return "GitHub 官方版本信息无法读取，或没有适用于此 Mac 的安装包。"
        case .untrustedURL: return "下载地址不属于 GitHub CLI 官方发布源，已停止安装。"
        case .downloadTooLarge: return "GitHub CLI 下载或解压大小超过限制，已停止安装。"
        case .checksumMismatch: return "GitHub CLI 安装包的 SHA256 校验不匹配，已停止安装。"
        case .invalidArchive: return "GitHub CLI 安装包无法安全解压，或缺少 gh 可执行文件。"
        case .invalidExecutable: return "下载的 GitHub CLI 无法运行或版本不匹配，已保留原有工具。"
        case .network: return "无法从 GitHub 官方源下载，请检查网络后重试。"
        case .timeout: return "GitHub CLI 下载或安装超时，请稍后重试。"
        case .disk: return "无法保存 GitHub CLI，请检查可用磁盘空间和文件权限。"
        case .requestRejected, .rateLimited: return "GitHub 官方下载源暂时拒绝了请求，可能受到访问频率限制，请稍后重试。"
        case .installationInProgress: return "GitHub CLI 正在安装，请等待完成。"
        }
    }
}

/// Installs the official, checksummed gh binary in the app's private Tools directory.
/// No shell, sudo, package manager, global PATH edit, or account mutation is involved.
public actor GitHubCLIInstaller {
    public typealias Fetch = @Sendable (_ url: URL, _ maximumBytes: Int, _ timeout: TimeInterval) async throws -> Data
    public typealias ResolveLatestTag = @Sendable (_ url: URL, _ timeout: TimeInterval) async throws -> URL
    public static var isAvailable: Bool { GitHubExecutable.resolve(nil) != nil }
    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "amd64"
        #else
        return "unsupported"
        #endif
    }

    private let installationDirectory: URL
    private let architecture: String
    private let timeout: TimeInterval
    private let fetch: Fetch
    private let resolveLatestTag: ResolveLatestTag
    private var installing = false
    private static let latest = URL(string: "https://api.github.com/repos/cli/cli/releases/latest")!
    private static let archiveLimit = 100 * 1_024 * 1_024

    public init(installationDirectory: URL? = nil, architecture: String? = nil, timeout: TimeInterval = 120,
                fetch: Fetch? = nil, resolveLatestTag: ResolveLatestTag? = nil) {
        self.installationDirectory = installationDirectory ?? AppPaths.applicationSupport.appendingPathComponent("Tools/gh", isDirectory: true)
        self.architecture = architecture ?? Self.currentArchitecture
        self.timeout = max(0.05, min(120, timeout))
        self.fetch = fetch ?? { url, limit, timeout in try await OfficialGitHubDownload.fetch(url, limit: limit, timeout: timeout) }
        self.resolveLatestTag = resolveLatestTag ?? { url, timeout in try await OfficialGitHubDownload.resolveLatest(url, timeout: timeout) }
    }

    public func install() async throws -> URL {
        guard !installing else { throw GitHubCLIInstallationError.installationInProgress }
        guard ["arm64", "amd64"].contains(architecture) else { throw GitHubCLIInstallationError.unsupportedArchitecture }
        installing = true
        defer { installing = false }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        do {
            let release: InstallerRelease
            var fromLimitedAPI = false
            do {
                let metadata = try await download(Self.latest, limit: 2 * 1_024 * 1_024, deadline: deadline)
                do { release = try JSONDecoder().decode(InstallerRelease.self, from: metadata) }
                catch { throw GitHubCLIInstallationError.invalidRelease }
            } catch GitHubCLIInstallationError.rateLimited {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw GitHubCLIInstallationError.timeout }
                let latestURL = URL(string: "https://github.com/cli/cli/releases/latest")!
                let finalURL = try await resolveLatestTag(latestURL, remaining)
                try Task.checkCancellation()
                guard finalURL.scheme == "https", finalURL.host == "github.com", finalURL.user == nil,
                      finalURL.password == nil, finalURL.port == nil, finalURL.query == nil, finalURL.fragment == nil,
                      finalURL.path.range(of: #"^/cli/cli/releases/tag/v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil
                else { throw GitHubCLIInstallationError.untrustedURL }
                let tag = finalURL.lastPathComponent
                let version = String(tag.dropFirst())
                let names = ["gh_\(version)_macOS_\(architecture).zip", "gh_\(version)_checksums.txt"]
                release = InstallerRelease(tag_name: tag, assets: names.map {
                    InstallerRelease.Asset(name: $0, size: 0, browser_download_url: "https://github.com/cli/cli/releases/download/\(tag)/\($0)")
                })
                fromLimitedAPI = true
            }
            guard release.tag_name.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else { throw GitHubCLIInstallationError.invalidRelease }
            let version = String(release.tag_name.dropFirst())
            let archiveName = "gh_\(version)_macOS_\(architecture).zip"
            let checksumsName = "gh_\(version)_checksums.txt"
            guard let archive = release.assets.first(where: { $0.name == archiveName }),
                  let checksums = release.assets.first(where: { $0.name == checksumsName }),
                  fromLimitedAPI || (archive.size > 0 && archive.size <= Self.archiveLimit &&
                                    checksums.size > 0 && checksums.size <= 1_024 * 1_024) else { throw GitHubCLIInstallationError.invalidRelease }
            let archiveURL = try officialAsset(archive.browser_download_url, tag: release.tag_name, name: archiveName)
            let checksumsURL = try officialAsset(checksums.browser_download_url, tag: release.tag_name, name: checksumsName)
            let checksumData = try await download(checksumsURL, limit: 1_024 * 1_024, deadline: deadline)
            let expectedHash = try checksum(checksumData, filename: archiveName)
            let archiveData = try await download(archiveURL, limit: Self.archiveLimit, deadline: deadline)
            guard fromLimitedAPI || archiveData.count == archive.size else { throw GitHubCLIInstallationError.checksumMismatch }
            let actualHash = SHA256.hash(data: archiveData).map { String(format: "%02x", $0) }.joined()
            guard actualHash == expectedHash else { throw GitHubCLIInstallationError.checksumMismatch }
            let root = String(archiveName.dropLast(4))
            try InstallerZip.validate(archiveData, root: root)
            try Task.checkCancellation()
            return try await stageAndInstall(archiveData, root: root, version: version, deadline: deadline)
        } catch is CancellationError { throw CancellationError() }
        catch let error as GitHubCLIInstallationError { throw error }
        catch let error as URLError {
            if Task.isCancelled { throw CancellationError() }
            throw error.code == .timedOut ? GitHubCLIInstallationError.timeout : GitHubCLIInstallationError.network
        } catch { throw GitHubCLIInstallationError.network }
    }

    private func download(_ url: URL, limit: Int, deadline: TimeInterval) async throws -> Data {
        try Task.checkCancellation()
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw GitHubCLIInstallationError.timeout }
        let value = try await fetch(url, limit, remaining)
        try Task.checkCancellation()
        guard value.count <= limit else { throw GitHubCLIInstallationError.downloadTooLarge }
        guard ProcessInfo.processInfo.systemUptime <= deadline else { throw GitHubCLIInstallationError.timeout }
        return value
    }

    private func officialAsset(_ value: String, tag: String, name: String) throws -> URL {
        guard let url = URL(string: value), url.scheme == "https", url.host == "github.com",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.path == "/cli/cli/releases/download/\(tag)/\(name)" else { throw GitHubCLIInstallationError.untrustedURL }
        return url
    }

    private func checksum(_ data: Data, filename: String) throws -> String {
        guard let text = String(data: data, encoding: .utf8) else { throw GitHubCLIInstallationError.checksumMismatch }
        let matches = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let pieces = line.split(whereSeparator: \.isWhitespace)
            guard pieces.count == 2, pieces[1] == filename || pieces[1] == "*" + filename,
                  pieces[0].count == 64, pieces[0].allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
            return String(pieces[0]).lowercased()
        }
        guard matches.count == 1, let value = matches.first else { throw GitHubCLIInstallationError.checksumMismatch }
        return value
    }

    private func remainingBudget(_ deadline: TimeInterval) throws -> TimeInterval {
        let value = deadline - ProcessInfo.processInfo.systemUptime
        guard value > 0 else { throw GitHubCLIInstallationError.timeout }
        return value
    }

    private func stageAndInstall(_ archive: Data, root: String, version: String, deadline: TimeInterval) async throws -> URL {
        _ = try remainingBudget(deadline)
        let manager = FileManager.default
        let parent = installationDirectory.deletingLastPathComponent()
        let stage = parent.appendingPathComponent(".gh-install-" + UUID().uuidString, isDirectory: true)
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { throw GitHubCLIInstallationError.disk }
        defer { try? manager.removeItem(at: stage) }
        let zip = stage.appendingPathComponent("release.zip")
        let extracted = stage.appendingPathComponent("extracted", isDirectory: true)
        do { try archive.write(to: zip, options: .atomic) }
        catch { throw GitHubCLIInstallationError.disk }
        do {
            let unpack = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/ditto"),
                arguments: ["-x", "-k", zip.path, extracted.path], timeout: remainingBudget(deadline))
            guard unpack.status == 0 else { throw GitHubCLIInstallationError.invalidArchive }
        } catch is CancellationError { throw CancellationError() }
        catch GitHubError.timeout { throw GitHubCLIInstallationError.timeout }
        catch let error as GitHubCLIInstallationError { throw error }
        catch { throw GitHubCLIInstallationError.invalidArchive }
        let executable = extracted.appendingPathComponent(root + "/bin/gh")
        do {
            let attributes = try manager.attributesOfItem(atPath: executable.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= 128 * 1_024 * 1_024 else {
                throw GitHubCLIInstallationError.invalidArchive
            }
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        } catch let error as GitHubCLIInstallationError { throw error }
        catch { throw GitHubCLIInstallationError.invalidArchive }
        do {
            let output = try await ProcessRunner.run(executable: executable, arguments: ["--version"], timeout: remainingBudget(deadline))
            guard output.status == 0, let text = String(data: output.stdout, encoding: .utf8),
                  let first = text.components(separatedBy: .newlines).first,
                  first == "gh version " + version || first.hasPrefix("gh version " + version + " ")
            else { throw GitHubCLIInstallationError.invalidExecutable }
        } catch is CancellationError { throw CancellationError() }
        catch GitHubError.timeout { throw GitHubCLIInstallationError.timeout }
        catch GitHubCLIInstallationError.timeout { throw GitHubCLIInstallationError.timeout }
        catch { throw GitHubCLIInstallationError.invalidExecutable }
        try Task.checkCancellation()
        _ = try remainingBudget(deadline)
        let bin = installationDirectory.appendingPathComponent("bin", isDirectory: true)
        let destination = bin.appendingPathComponent("gh")
        do {
            try manager.createDirectory(at: bin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Source and target share a filesystem; rename replaces only after all validation passes.
            guard Darwin.rename(executable.path, destination.path) == 0 else { throw GitHubCLIInstallationError.disk }
        } catch { throw GitHubCLIInstallationError.disk }
        return destination
    }
}

private struct InstallerRelease: Decodable {
    struct Asset: Decodable { let name: String; let size: Int; let browser_download_url: String }
    let tag_name: String
    let assets: [Asset]
}

/// Validate central and local paths before ditto sees the archive, and bound expansion.
private enum InstallerZip {
    static func validate(_ data: Data, root: String) throws {
        func word(_ offset: Int) -> UInt16? {
            guard offset >= 0, offset + 2 <= data.count else { return nil }
            return UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
        }
        func dword(_ offset: Int) -> UInt32? {
            guard let low = word(offset), let high = word(offset + 2) else { return nil }
            return UInt32(low) | UInt32(high) << 16
        }
        guard data.count >= 22, let end = stride(from: data.count - 22, through: max(0, data.count - 65_557), by: -1)
            .first(where: { dword($0) == 0x06054b50 }), word(end + 4) == 0, word(end + 6) == 0,
              let count = word(end + 10), count > 0, count < 10_000, word(end + 8) == count,
              let centralStart = dword(end + 16), let centralSize = dword(end + 12),
              Int(centralStart) + Int(centralSize) <= end else { throw GitHubCLIInstallationError.invalidArchive }
        var cursor = Int(centralStart), totalSize: UInt64 = 0, hasExecutable = false
        for _ in 0..<count {
            guard dword(cursor) == 0x02014b50, let flags = word(cursor + 8), flags & 1 == 0,
                  let compressed = dword(cursor + 20), let size = dword(cursor + 24),
                  let nameLength = word(cursor + 28), let extraLength = word(cursor + 30), let commentLength = word(cursor + 32),
                  let attributes = dword(cursor + 38), let localOffset = dword(cursor + 42),
                  cursor + 46 + Int(nameLength) <= data.count else { throw GitHubCLIInstallationError.invalidArchive }
            let nameData = data[(cursor + 46)..<(cursor + 46 + Int(nameLength))]
            guard let name = String(data: nameData, encoding: .utf8), name.hasPrefix(root + "/"),
                  !name.contains("\\"), !name.hasPrefix("/"), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !name.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
                  (attributes >> 16) & 0xf000 != 0xa000 else { throw GitHubCLIInstallationError.invalidArchive }
            let local = Int(localOffset)
            guard dword(local) == 0x04034b50, let localNameLength = word(local + 26), let localExtraLength = word(local + 28),
                  local + 30 + Int(localNameLength) + Int(localExtraLength) + Int(compressed) <= Int(centralStart),
                  data[(local + 30)..<(local + 30 + Int(localNameLength))] == nameData else { throw GitHubCLIInstallationError.invalidArchive }
            totalSize += UInt64(size)
            guard totalSize <= 256 * 1_024 * 1_024 else { throw GitHubCLIInstallationError.downloadTooLarge }
            if name == root + "/bin/gh" { hasExecutable = true }
            cursor += 46 + Int(nameLength) + Int(extraLength) + Int(commentLength)
        }
        guard hasExecutable, cursor == Int(centralStart) + Int(centralSize) else { throw GitHubCLIInstallationError.invalidArchive }
    }
}

private enum OfficialGitHubDownload {
    static func fetch(_ url: URL, limit: Int, timeout: TimeInterval) async throws -> Data {
        let operation = DownloadOperation(limit: limit, timeout: timeout, head: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.start(url) { continuation.resume(with: $0.map(\.data)) }
            }
        } onCancel: { operation.cancel() }
    }

    static func resolveLatest(_ url: URL, timeout: TimeInterval) async throws -> URL {
        let operation = DownloadOperation(limit: 0, timeout: timeout, head: true)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.start(url) { continuation.resume(with: $0.map(\.url)) }
            }
        } onCancel: { operation.cancel() }
    }
}

private struct InstallerDownload { let data: Data; let url: URL }

private final class DownloadOperation: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private let timeout: TimeInterval
    private var data = Data()
    private var completion: ((Result<InstallerDownload, Error>) -> Void)?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var failure: Error?
    private var redirectCount = 0
    private let head: Bool
    private var finalURL: URL?

    init(limit: Int, timeout: TimeInterval, head: Bool) { self.limit = limit; self.timeout = timeout; self.head = head }

    func start(_ url: URL, completion: @escaping (Result<InstallerDownload, Error>) -> Void) {
        lock.lock()
        if cancelled { lock.unlock(); completion(.failure(CancellationError())); return }
        self.completion = completion
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = min(60, timeout)
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        self.session = session
        var request = URLRequest(url: url)
        request.httpMethod = head ? "HEAD" : "GET"
        request.setValue("AgentShelf GitHub CLI Installer", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let task = session.dataTask(with: request)
        self.task = task
        lock.unlock()
        task.resume()
    }

    func cancel() { lock.lock(); cancelled = true; let task = task; lock.unlock(); task?.cancel() }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); defer { lock.unlock() }
        guard let response = response as? HTTPURLResponse else {
            failure = GitHubCLIInstallationError.requestRejected; completionHandler(.cancel); return
        }
        guard (200...299).contains(response.statusCode) else {
            failure = [403, 429].contains(response.statusCode) ? GitHubCLIInstallationError.rateLimited : GitHubCLIInstallationError.requestRejected
            completionHandler(.cancel); return
        }
        guard head || response.expectedContentLength <= Int64(limit) else {
            failure = GitHubCLIInstallationError.downloadTooLarge; completionHandler(.cancel); return
        }
        finalURL = response.url
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive value: Data) {
        lock.lock()
        if data.count + value.count > limit { failure = GitHubCLIInstallationError.downloadTooLarge; lock.unlock(); dataTask.cancel(); return }
        data.append(value)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock(); defer { lock.unlock() }
        redirectCount += 1
        let url = request.url
        let approved = url?.scheme == "https" && url?.user == nil && url?.password == nil && url?.port == nil &&
            (url?.host == "github.com" || (!head && (url?.host == "release-assets.githubusercontent.com" || url?.host == "objects.githubusercontent.com")))
        guard approved, redirectCount <= 8 else {
            failure = GitHubCLIInstallationError.untrustedURL; completionHandler(nil); task.cancel(); return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let completion = self.completion
        self.completion = nil
        let result: Result<InstallerDownload, Error>
        if cancelled { result = .failure(CancellationError()) }
        else if let failure { result = .failure(failure) }
        else if let error { result = .failure(error) }
        else if let finalURL { result = .success(InstallerDownload(data: data, url: finalURL)) }
        else { result = .failure(GitHubCLIInstallationError.network) }
        self.task = nil; self.session = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        completion?(result)
    }
}
