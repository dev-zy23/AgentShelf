// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Dispatch
import Darwin
import AgentShelfMedia

enum StudioRefreshProtection {
    static func videoBlocks(projectExists: Bool, dirty: Bool, working: Bool, recording: Bool,
                            uncommittedRecording: Bool, switching: Bool) -> Bool {
        working || recording || uncommittedRecording || switching || (projectExists && dirty)
    }
}

/// Watches metadata directories, not full media files. Events are hints: the
/// workspace always validates committed objects before adopting any change.
final class StudioChangeMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.zy23.AgentShelf.studio-changes", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var sources: [URL: DispatchSourceFileSystemObject] = [:]
    private var directories: [URL] = []
    private var debounce: DispatchWorkItem?
    private var active = false
    private var generation = 0
    private let changed: @Sendable () -> Void
    init(changed: @escaping @Sendable () -> Void) { self.changed = changed; queue.setSpecific(key: queueKey, value: 1) }
    deinit { stop() }

    func start(directories: [URL]) throws {
        try queue.sync {
            stopLocked()
            let targets = directories.map(\.standardizedFileURL)
            self.directories = Array(Set(targets + targets.map { $0.deletingLastPathComponent() }))
            do {
                for directory in self.directories { try MediaFiles.directory(directory) }
                active = true
                try armMissing()
            } catch { stopLocked(); throw error }
        }
    }
    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil { stopLocked() }
        else { queue.sync { stopLocked() } }
    }
    private func stopLocked() {
        active = false; generation += 1; debounce?.cancel(); debounce = nil
        for source in sources.values { source.cancel() }
        sources.removeAll(); directories.removeAll()
    }
    private func armMissing() throws {
        for directory in directories where sources[directory] == nil {
            try MediaFiles.directory(directory)
            let descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else { throw MediaError.disk }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete, .attrib, .extend], queue: queue)
            source.setEventHandler { [weak self] in self?.received(directory) }
            source.setCancelHandler { close(descriptor) }
            sources[directory] = source; source.resume()
        }
    }
    private func received(_ directory: URL) {
        guard active else { return }
        if let source = sources[directory], !source.data.intersection([.rename, .delete]).isEmpty {
            source.cancel(); sources[directory] = nil
        }
        debounce?.cancel()
        let token = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.active, self.generation == token else { return }
            // A parent event also rearms directories replaced by atomic moves.
            try? self.armMissing()
            self.changed()
        }
        debounce = item; queue.asyncAfter(deadline: .now() + .milliseconds(250), execute: item)
    }
}
