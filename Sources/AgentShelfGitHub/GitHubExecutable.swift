import Foundation
import AgentShelfCore

/// Shared executable lookup for read-only API requests and the graphical login adapter.
enum GitHubExecutable {
    static func resolve(_ override: URL?) -> URL? {
        if let override {
            return FileManager.default.isExecutableFile(atPath: override.path) ? override : nil
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        var paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        paths += [AppPaths.applicationSupport.appendingPathComponent("Tools/gh/bin").path,
                  home.appendingPathComponent(".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        for directory in paths where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent("gh")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return nil
    }
}
