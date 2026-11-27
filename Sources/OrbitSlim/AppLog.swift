import Foundation
import OrbitSlimCore

/// Minimal file logger. Menu-bar apps have no terminal attached, so runtime
/// failures would otherwise be invisible. Capped by `LogRotation`.
enum AppLog {
    private static let queue = DispatchQueue(label: "orbitslim.log")
    private static let url: URL = {
        let dir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Logs/OrbitSlim", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("app.log")
    }()
    nonisolated(unsafe) private static var writesSinceCheck = 0

    static func write(_ message: String) {
        queue.async {
            // Checking the size on every write is wasteful; every 100 is plenty.
            if writesSinceCheck == 0 { LogRotation.rotateIfNeeded(url) }
            writesSinceCheck = (writesSinceCheck + 1) % 100

            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil)
            }
            let stamp = ISO8601DateFormatter().string(from: Date())
            guard let data = "[\(stamp)] \(message)\n".data(using: .utf8),
                  let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}
