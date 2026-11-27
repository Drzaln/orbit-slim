import Foundation

/// Starts long-lived tools (emulator, scrcpy) detached from the caller, with
/// output appended to `~/Library/Logs/OrbitSlim/<logName>`.
enum Launcher {
    static var logDirectory: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Logs/OrbitSlim", isDirectory: true)
    }

    @discardableResult
    static func spawn(
        executable: String,
        arguments: [String],
        logName: String,
        environment extra: [String: String] = [:]
    ) throws -> (log: URL, process: Process) {
        let fm = FileManager.default
        try fm.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        let logURL = logDirectory.appendingPathComponent(logName)
        LogRotation.rotateIfNeeded(logURL)
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }

        let handle = try FileHandle(forWritingTo: logURL)
        _ = try handle.seekToEnd()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = Shell.environment.merging(extra) { _, new in new }
        process.standardOutput = handle
        process.standardError = handle

        LauncherRegistry.shared.retain(process, handle: handle)
        do {
            try process.run()
        } catch {
            LauncherRegistry.shared.release(process, handle: handle)
            throw error
        }
        return (logURL, process)
    }

    static func logTail(at url: URL, lines: Int = 20) -> String? {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
            .split(separator: "\n")
            .suffix(lines)
            .joined(separator: "\n")
    }
}

/// Size cap for OrbitSlim's logs: past `limit`, the file moves to
/// `<name>.1` (replacing the previous one) and a fresh file starts.
public enum LogRotation {
    public static let defaultLimit: UInt64 = 2 * 1024 * 1024

    public static func rotateIfNeeded(_ url: URL, limit: UInt64 = defaultLimit) {
        let fm = FileManager.default
        guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? UInt64,
              size > limit else { return }
        let previous = url.appendingPathExtension("1")
        try? fm.removeItem(at: previous)
        try? fm.moveItem(at: url, to: previous)
    }
}

/// Keeps detached Process objects (and their log handles) alive until exit.
final class LauncherRegistry: @unchecked Sendable {
    static let shared = LauncherRegistry()
    private let lock = NSLock()
    private var processes: [Process] = []
    private var handles: [FileHandle] = []

    func retain(_ process: Process, handle: FileHandle) {
        lock.lock()
        processes.append(process)
        handles.append(handle)
        lock.unlock()

        process.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.lock.lock()
            self.processes.removeAll { $0 === finished }
            if let index = self.handles.firstIndex(where: { $0 === handle }) {
                try? self.handles[index].close()
                self.handles.remove(at: index)
            }
            self.lock.unlock()
        }
    }

    func release(_ process: Process, handle: FileHandle) {
        lock.lock()
        processes.removeAll { $0 === process }
        if let index = handles.firstIndex(where: { $0 === handle }) {
            try? handles[index].close()
            handles.remove(at: index)
        }
        lock.unlock()
    }
}
