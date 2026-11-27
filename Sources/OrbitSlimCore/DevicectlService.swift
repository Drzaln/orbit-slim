import Foundation

/// Physical iPhone/iPad support through `xcrun devicectl` (Xcode 15+).
/// Works for both USB and network-paired devices; CoreDevice creates the
/// tunnel on demand, so we never manage the connection ourselves.
public enum DevicectlService {
    private static let xcrun = "/usr/bin/xcrun"

    /// Runs a devicectl subcommand with `--json-output -` and returns the
    /// `result` object. devicectl writes only JSON to stdout under `--quiet`.
    private static func json(
        _ arguments: [String],
        timeout: TimeInterval
    ) async throws -> [String: Any] {
        let result = try await Shell.run(
            xcrun,
            ["devicectl"] + arguments + ["--quiet", "--json-output", "-"],
            timeout: timeout
        )
        let object = result.stdout.data(using: .utf8)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

        guard result.succeeded,
              let object,
              (object["info"] as? [String: Any])?["outcome"] as? String != "failed" else {
            throw ShellError.commandFailed(
                command: "devicectl \(arguments.prefix(3).joined(separator: " "))",
                status: result.status,
                message: errorMessage(from: object) ?? result.combined
            )
        }
        return object["result"] as? [String: Any] ?? [:]
    }

    private static func errorMessage(from object: [String: Any]?) -> String? {
        guard let error = object?["error"] as? [String: Any] else { return nil }
        let info = error["userInfo"] as? [String: Any]
        let description = (info?["NSLocalizedDescription"] as? [String: Any])?["string"] as? String
        let reason = (info?["NSLocalizedFailureReason"] as? [String: Any])?["string"] as? String
        let parts = [description, reason].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: - Discovery

    /// Physical devices that are reachable right now. Paired devices that are
    /// unplugged / off the network are omitted, the same way Xcode greys them out.
    public static func list() async -> [PhysicalDevice] {
        guard let result = try? await json(["list", "devices"], timeout: 30),
              let entries = result["devices"] as? [[String: Any]] else {
            return []
        }
        return entries.compactMap(parse).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func parse(_ entry: [String: Any]) -> PhysicalDevice? {
        let hardware = entry["hardwareProperties"] as? [String: Any] ?? [:]
        let properties = entry["deviceProperties"] as? [String: Any] ?? [:]
        let connection = entry["connectionProperties"] as? [String: Any] ?? [:]

        guard hardware["reality"] as? String == "physical",
              let udid = hardware["udid"] as? String ?? entry["identifier"] as? String else {
            return nil
        }

        let transport = connection["transportType"] as? String
        let tunnel = connection["tunnelState"] as? String
        // No transport (or an unavailable tunnel) means "paired, not here".
        guard let transport, tunnel != "unavailable" else { return nil }

        let kind: DeviceConnection
        switch transport {
        case "wired": kind = .usb
        case "localNetwork", "network": kind = .network
        default: kind = .unknown
        }

        let state: PhysicalDeviceState
        if let pairing = connection["pairingState"] as? String, pairing != "paired" {
            state = .unavailable("Not paired — trust this Mac on the device")
        } else if properties["developerModeStatus"] as? String == "disabled" {
            state = .unavailable("Developer Mode is off")
        } else {
            state = .ready
        }

        let platform = hardware["platform"] as? String ?? "iOS"
        let osVersion = (properties["osVersionNumber"] as? String).map { "\(platform) \($0)" }

        return PhysicalDevice(
            platform: .ios,
            identifier: udid,
            name: properties["name"] as? String ?? hardware["marketingName"] as? String ?? udid,
            model: hardware["marketingName"] as? String,
            osVersion: osVersion,
            connection: kind,
            state: state
        )
    }

    // MARK: - Apps

    public static func install(_ udid: String, appAt url: URL) async throws {
        guard url.pathExtension.lowercased() == "app" else {
            throw ShellError.commandFailed(
                command: "devicectl install",
                status: -1,
                message: "\(url.lastPathComponent) is not a .app bundle."
            )
        }
        _ = try await json(
            ["device", "install", "app", "--device", udid, url.path],
            timeout: 600
        )
    }

    public static func launch(_ udid: String, bundleIdentifier: String) async throws {
        _ = try await json(
            [
                "device", "process", "launch",
                "--device", udid,
                "--terminate-existing",
                bundleIdentifier,
            ],
            timeout: 90
        )
    }

    /// Developer-installed and removable apps; devicectl's defaults already
    /// exclude Apple's built-in apps.
    public static func installedApps(udid: String) async throws -> [InstalledApp] {
        let result = try await json(
            ["device", "info", "apps", "--device", udid],
            timeout: 120
        )
        let entries = result["apps"] as? [[String: Any]] ?? []
        var apps: [InstalledApp] = []
        for entry in entries {
            guard let bundleID = entry["bundleIdentifier"] as? String,
                  entry["hidden"] as? Bool != true,
                  entry["appClip"] as? Bool != true else { continue }
            apps.append(InstalledApp(
                bundleID: bundleID,
                name: entry["name"] as? String ?? bundleID,
                version: entry["version"] as? String ?? entry["bundleVersion"] as? String
            ))
        }
        apps.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return apps
    }

    public static func uninstall(_ udid: String, bundleID: String) async throws {
        _ = try await json(
            ["device", "uninstall", "app", "--device", udid, bundleID],
            timeout: 120
        )
    }
}
