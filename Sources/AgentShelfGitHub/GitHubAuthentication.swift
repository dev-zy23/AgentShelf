import Darwin
import Foundation

/// The only authentication output exposed to the UI. Credentials stay inside gh.
public enum GitHubAuthEvent: Sendable, Equatable {
    case started
    case deviceCode(String, URL)
    case completed
}

/// Uses gh's non-TTY device flow. The UI opens the verified URL from deviceCode.
/// Source: cli/cli aec38089147ae38264668843fa6126022c56a0e4,
/// internal/authflow/flow.go and pkg/cmd/auth/shared/login_flow.go.
public actor GitHubAuthentication {
    private let executableURL: URL?
    private let timeout: TimeInterval
    private var active: AuthenticationOperation?
    private var operations: [AuthenticationOperation] = []

    public init(executableURL: URL? = nil, timeout: TimeInterval = 600) {
        self.executableURL = executableURL
        self.timeout = timeout.isFinite ? max(0.05, min(600, timeout)) : 600
    }

    public func start() -> AsyncThrowingStream<GitHubAuthEvent, Error> {
        active?.cancel()
        operations.removeAll { $0.isFinished }
        guard let executable = GitHubExecutable.resolve(executableURL) else {
            return AsyncThrowingStream { $0.finish(throwing: GitHubError.missingCLI) }
        }
        let operation = AuthenticationOperation(executable: executable, timeout: timeout)
        active = operation
        operations.append(operation)
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(3)) { continuation in
            continuation.onTermination = { @Sendable _ in operation.cancel() }
            operation.start(continuation)
        }
    }

    /// Returns only after all current/superseded auth children have exited.
    public func cancel() async {
        let pending = operations
        active = nil
        for operation in pending { operation.cancel() }
        for operation in pending { await operation.waitForCompletion() }
        // Keep pending operations visible while awaiting. Concurrent cancel()
        // calls must wait for the same still-running children, and a new start
        // during this await must remain tracked rather than being discarded.
        operations.removeAll { $0.isFinished }
    }
}

/// Independent from the short API request queue: browser approval can take minutes.
/// Nonblocking poll drains both pipes and lets cancellation finish even if a child
/// leaves inherited output descriptors open. No raw output is logged or returned.
private final class AuthenticationOperation: @unchecked Sendable {
    private let lock = NSLock()
    private let executable: URL
    private let timeout: TimeInterval
    private var cancelled = false
    private var finished = false
    private var completionWaiters: [CheckedContinuation<Void, Never>] = []

    init(executable: URL, timeout: TimeInterval) { self.executable = executable; self.timeout = timeout }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }

    func waitForCompletion() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finished { lock.unlock(); continuation.resume() }
            else { completionWaiters.append(continuation); lock.unlock() }
        }
    }

    private func markFinished() {
        lock.lock()
        finished = true
        let waiters = completionWaiters
        completionWaiters = []
        lock.unlock()
        for waiter in waiters { waiter.resume() }
    }

    func start(_ continuation: AsyncThrowingStream<GitHubAuthEvent, Error>.Continuation) {
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { markFinished() }
            if isCancelled { continuation.finish(throwing: CancellationError()); return }
            let process = Process()
            let stdout = Pipe(), stderr = Pipe()
            process.executableURL = executable
            process.arguments = ["auth", "login", "--hostname", "github.com", "--git-protocol", "ssh", "--web", "--skip-ssh-key"]
            var environment = ProcessInfo.processInfo.environment
            // gh prints the URL and polls without asking for Enter when neither
            // input nor output is a TTY. Do not force a terminal or prompt mode.
            environment.removeValue(forKey: "GH_PROMPT_DISABLED")
            environment.removeValue(forKey: "GH_FORCE_TTY")
            environment.removeValue(forKey: "GH_DEBUG")
            environment["GH_BROWSER"] = "/usr/bin/open"
            environment["GH_PAGER"] = "cat"
            environment["NO_COLOR"] = "1"
            environment["CLICOLOR"] = "0"
            environment["TERM"] = "dumb"
            environment["LC_ALL"] = "C"
            environment["LANG"] = "C"
            environment["GH_NO_UPDATE_NOTIFIER"] = "1"
            environment["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = stdout
            process.standardError = stderr
            do { try process.run() }
            catch { continuation.finish(throwing: GitHubError.missingCLI); return }
            continuation.yield(.started)
            try? stdout.fileHandleForWriting.close()
            try? stderr.fileHandleForWriting.close()
            defer {
                try? stdout.fileHandleForReading.close()
                try? stderr.fileHandleForReading.close()
            }
            let descriptors = [stdout.fileHandleForReading.fileDescriptor, stderr.fileHandleForReading.fileDescriptor]
            let parser = AuthenticationOutputParser()
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var terminationAt: TimeInterval?
            var timedOut = false, oversized = false, ioFailed = false
            var totalBytes = 0
            var endedDescriptors = Set<Int32>()
            for descriptor in descriptors {
                let flags = fcntl(descriptor, F_GETFL)
                if flags == -1 || fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == -1 { ioFailed = true }
            }

            func drain(_ descriptor: Int32) {
                guard !endedDescriptors.contains(descriptor), !ioFailed else { return }
                var bytes = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = Darwin.read(descriptor, &bytes, bytes.count)
                    if count > 0 {
                        totalBytes += count
                        if totalBytes > 256 * 1024 { oversized = true; return }
                        if let event = parser.consume(Data(bytes[0..<count])) { continuation.yield(event) }
                    } else if count == 0 { endedDescriptors.insert(descriptor); return }
                    else if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    else if errno != EINTR { ioFailed = true; return }
                }
            }

            while process.isRunning {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= deadline { timedOut = true }
                if isCancelled || timedOut || oversized || ioFailed {
                    if terminationAt == nil {
                        terminationAt = now
                        _ = kill(process.processIdentifier, SIGTERM)
                    } else if now - terminationAt! > 0.3 {
                        _ = kill(process.processIdentifier, SIGKILL)
                    }
                }
                var polls = descriptors.filter { !endedDescriptors.contains($0) }.map { pollfd(fd: $0, events: Int16(POLLIN | POLLHUP), revents: 0) }
                _ = poll(&polls, nfds_t(polls.count), 40)
                for descriptor in descriptors { drain(descriptor) }
            }
            process.waitUntilExit()
            for descriptor in descriptors { drain(descriptor) }
            if isCancelled { continuation.finish(throwing: CancellationError()) }
            else if timedOut { continuation.finish(throwing: GitHubError.timeout) }
            else if oversized || ioFailed { continuation.finish(throwing: GitHubError.invalidResponse) }
            else if process.terminationStatus != 0 { continuation.finish(throwing: parser.failure) }
            else if !parser.didSendDeviceCode { continuation.finish(throwing: GitHubError.invalidResponse) }
            else { continuation.yield(.completed); continuation.finish() }
        }
    }
}

private final class AuthenticationOutputParser {
    private var tail = ""
    private var code: String?
    private var sawOfficialURL = false
    private(set) var didSendDeviceCode = false
    private(set) var failure: Error = GitHubError.authentication
    private static let codePattern = try! NSRegularExpression(pattern: #"(?i)(?:first copy your one-time code:\s*|one-time code\s*\()([A-Z0-9]{4}-[A-Z0-9]{4})(?![A-Z0-9-])"#)
    private static let urlPattern = try! NSRegularExpression(pattern: #"https://github\.com/login/device(?=$|[\s\"'<>)])"#)
    private static let ansiPattern = try! NSRegularExpression(pattern: "\u{001B}\\[[0-?]*[ -/]*[@-~]")

    func consume(_ data: Data) -> GitHubAuthEvent? {
        tail += String(decoding: data, as: UTF8.self)
        if tail.utf8.count > 16 * 1024 { tail = String(tail.suffix(8192)) }
        tail = Self.ansiPattern.stringByReplacingMatches(in: tail, range: NSRange(tail.startIndex..., in: tail), withTemplate: "")
        let range = NSRange(tail.startIndex..., in: tail)
        if code == nil, let match = Self.codePattern.firstMatch(in: tail, range: range), let codeRange = Range(match.range(at: 1), in: tail) {
            code = String(tail[codeRange]).uppercased()
        }
        if !sawOfficialURL { sawOfficialURL = Self.urlPattern.firstMatch(in: tail, range: range) != nil }
        let lower = tail.lowercased()
        if ["no such host", "could not resolve", "network is unreachable", "dial tcp", "failed to connect", "internet connection", "connection refused", "connection reset", "tls handshake", "name resolution", "i/o timeout"].contains(where: lower.contains) {
            failure = GitHubError.network
        } else if ["timed out", "timeout", "expired_token", "code has expired"].contains(where: lower.contains) {
            failure = GitHubError.timeout
        } else if ["unknown flag", "unknown command", "unrecognized option"].contains(where: lower.contains) {
            failure = GitHubError.commandFailed
        } else if lower.contains("environment variable is being used for authentication") {
            failure = AuthenticationFailure.environmentToken
        }
        guard !didSendDeviceCode, let code, sawOfficialURL else { return nil }
        didSendDeviceCode = true
        // Never return arbitrary URLs or raw gh output, even if the output is malformed.
        return .deviceCode(code, URL(string: "https://github.com/login/device")!)
    }
}

private enum AuthenticationFailure: Error, LocalizedError {
    case environmentToken
    var errorDescription: String? {
        "当前启动环境已提供 GitHub 凭据，gh 无法直接替换为浏览器登录。可使用已有连接；如需重新绑定，请从没有设置 GH_TOKEN / GITHUB_TOKEN 的环境启动应用。"
    }
}
