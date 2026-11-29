import Foundation
import Darwin

struct ProcessOutput: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

/// Runs outside the UI executor and drains both pipes while gh is running.
enum ProcessRunner {
    static func run(executable: URL, arguments: [String], timeout: TimeInterval) async throws -> ProcessOutput {
        let operation = ProcessOperation(executable: executable, arguments: arguments, timeout: timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in operation.start(continuation) }
        } onCancel: {
            operation.cancel()
        }
    }
}

private final class ProcessOperation: @unchecked Sendable {
    private static let worker = DispatchQueue(label: "dev.zy23.AgentShelf.gh", qos: .utility, attributes: .concurrent)
    private static let slots = DispatchSemaphore(value: 4)
    private let lock = NSLock()
    private let executable: URL
    private let arguments: [String]
    private let expiresAt: TimeInterval
    private var process: Process?
    private var cancelled = false
    private var timedOut = false
    private var oversized = false
    private var finished = false

    init(executable: URL, arguments: [String], timeout: TimeInterval) {
        self.executable = executable; self.arguments = arguments
        self.expiresAt = ProcessInfo.processInfo.systemUptime + max(0.05, min(20, timeout))
    }

    func cancel() {
        lock.lock(); cancelled = true; stopLocked(); lock.unlock()
    }

    private func stopLocked() {
        guard !finished, let process, process.isRunning else { return }
        kill(process.processIdentifier, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) { [self] in
            lock.lock()
            if !finished, let activeProcess = self.process, activeProcess.isRunning { kill(activeProcess.processIdentifier, SIGKILL) }
            lock.unlock()
        }
    }

    func start(_ continuation: CheckedContinuation<ProcessOutput, Error>) {
        Self.worker.async { [self] in
            // Queueing counts toward the request deadline. A cancelled queued
            // request must not wait for another network process to finish.
            while true {
                lock.lock()
                let stopped = cancelled
                let remaining = expiresAt - ProcessInfo.processInfo.systemUptime
                if stopped || remaining <= 0 { finished = true }
                lock.unlock()
                if stopped { continuation.resume(throwing: CancellationError()); return }
                if remaining <= 0 { continuation.resume(throwing: GitHubError.timeout); return }
                if Self.slots.wait(timeout: .now() + min(0.05, remaining)) == .success { break }
            }
            defer { Self.slots.signal() }
            lock.lock()
            if cancelled {
                finished = true; lock.unlock()
                continuation.resume(throwing: CancellationError()); return
            }
            let remaining = expiresAt - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else {
                finished = true; lock.unlock()
                continuation.resume(throwing: GitHubError.timeout); return
            }
            let child = Process()
            let output = Pipe(), errors = Pipe()
            child.executableURL = executable
            child.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["GH_PROMPT_DISABLED"] = "1"
            environment["GH_PAGER"] = "cat"
            environment["NO_COLOR"] = "1"
            child.environment = environment
            child.standardInput = FileHandle.nullDevice
            child.standardOutput = output; child.standardError = errors
            process = child
            do { try child.run() }
            catch {
                finished = true; lock.unlock()
                continuation.resume(throwing: GitHubError.missingCLI); return
            }
            lock.unlock()

            let stdout = DataBox(), stderr = DataBox()
            let readers = DispatchGroup()
            for (handle, box) in [(output.fileHandleForReading, stdout), (errors.fileHandleForReading, stderr)] {
                readers.enter()
                DispatchQueue.global(qos: .utility).async { [self] in
                    defer { try? handle.close(); readers.leave() }
                    while let data = try? handle.read(upToCount: 65_536), !data.isEmpty {
                        if box.data.count + data.count <= 16 * 1_024 * 1_024 { box.data.append(data) }
                        else {
                            lock.lock(); oversized = true; stopLocked(); lock.unlock()
                        }
                    }
                }
            }
            let deadline = DispatchWorkItem { [self] in
                lock.lock()
                if !finished { timedOut = true; stopLocked() }
                lock.unlock()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + remaining, execute: deadline)
            child.waitUntilExit()
            // Closing the parent writers ensures EOF even on a Foundation launch failure.
            try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
            readers.wait()
            deadline.cancel()
            lock.lock()
            finished = true
            let wasCancelled = cancelled, wasTimedOut = timedOut, wasOversized = oversized
            lock.unlock()
            if wasCancelled { continuation.resume(throwing: CancellationError()) }
            else if wasTimedOut { continuation.resume(throwing: GitHubError.timeout) }
            else if wasOversized { continuation.resume(throwing: GitHubError.invalidResponse) }
            else { continuation.resume(returning: ProcessOutput(status: child.terminationStatus, stdout: stdout.data, stderr: stderr.data)) }
        }
    }
}

private final class DataBox: @unchecked Sendable { var data = Data() }
