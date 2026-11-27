import Foundation

/// Screen mirroring through scrcpy (https://github.com/Genymobile/scrcpy).
public enum ScrcpyService {
    public static var path: String? { Shell.findTool("scrcpy") }
    public static var isInstalled: Bool { path != nil }

    /// Wi-Fi links are slower and jitterier than USB, so wireless sessions get
    /// a lower bitrate and frame size; USB and emulators keep scrcpy's defaults.
    static func arguments(serial: String, title: String, wireless: Bool) -> [String] {
        var arguments = ["--serial=\(serial)", "--window-title=\(title)"]
        if wireless {
            arguments += ["--video-bit-rate=4M", "--max-size=1280"]
        }
        return arguments
    }

    /// Opens a mirror window and returns once scrcpy has survived start-up, so
    /// errors such as an unauthorized device surface here instead of vanishing.
    public static func mirror(serial: String, title: String, wireless: Bool) async throws {
        guard let scrcpy = path else { throw ShellError.toolNotFound("scrcpy") }

        var environment: [String: String] = [:]
        // Use the same adb as OrbitSlim; a second adb version kills the server.
        if let adb = AndroidService.adbPath { environment["ADB"] = adb }

        let safeName = serial.map { $0.isLetter || $0.isNumber ? $0 : "_" }
        let (log, process) = try Launcher.spawn(
            executable: scrcpy,
            arguments: arguments(serial: serial, title: title, wireless: wireless),
            logName: "scrcpy-\(String(safeName)).log",
            environment: environment
        )

        // scrcpy fails fast (bad serial, adb error, no permission); a healthy
        // session keeps running until the window is closed.
        let deadline = Date().addingTimeInterval(2.5)
        while process.isRunning && Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if !process.isRunning && process.terminationStatus != 0 {
            let detail = Launcher.logTail(at: log, lines: 6) ?? ""
            throw ShellError.commandFailed(
                command: "scrcpy",
                status: process.terminationStatus,
                message: "scrcpy exited with code \(process.terminationStatus).\n\(detail)"
            )
        }
    }
}
