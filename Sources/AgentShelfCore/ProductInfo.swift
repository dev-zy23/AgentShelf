import Foundation

public enum ProductInfo {
    public static let name = "AgentShelf"
    public static let version = "0.2.11"
    public static let bundleIdentifier = "dev.zy23.AgentShelf"
}

public enum AppPaths {
    public static var applicationSupport: URL {
        if let path = ProcessInfo.processInfo.environment["AGENTSHELF_DATA_DIRECTORY"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(ProductInfo.name, isDirectory: true)
    }
    public static var databaseURL: URL { applicationSupport.appendingPathComponent("notes.sqlite3") }
    public static var cacheDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["AGENTSHELF_CACHE_DIRECTORY"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(ProductInfo.name, isDirectory: true)
    }
}
