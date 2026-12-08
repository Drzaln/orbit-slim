import Foundation

public enum AndroidService {
    public static var sdkRoot: String? { Shell.androidSDKRoot() }

    public static var emulatorPath: String? {
        if let sdk = sdkRoot {
            let candidate = sdk + "/emulator/emulator"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return Shell.findTool("emulator")
    }

    public static var adbPath: String? {
        Shell.findTool("adb")
    }

    public static var avdslimInstalled: Bool {
        Shell.findTool("avdslim") != nil
    }

    // MARK: - Discovery

    public static func listAVDs() async -> [String] {
        guard let emulator = emulatorPath else { return [] }
        guard let result = try? await Shell.run(emulator, ["-list-avds"], timeout: 30),
              result.succeeded else {
            return []
        }
        return result.stdout
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.contains(" ") }
    }

    /// Maps AVD name -> adb serial for every running emulator.
    public static func runningEmulators() async -> [String: String] {
        guard let adb = adbPath else { return [:] }
        guard let result = try? await Shell.run(adb, ["devices"], timeout: 20),
              result.succeeded else {
            return [:]
        }

        let serials = result.stdout
            .split(separator: "\n")
            .dropFirst()
            .compactMap { line -> String? in
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard parts.count >= 2, parts[0].hasPrefix("emulator-") else { return nil }
                return String(parts[0])
            }

        var mapping: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            for serial in serials {
                group.addTask {
                    let reply = try? await Shell.run(adb, ["-s", serial, "emu", "avd", "name"], timeout: 10)
                    guard let stdout = reply?.stdout else { return (serial, nil) }
                    let name = stdout
                        .replacingOccurrences(of: "\r\n", with: "\n")
                        .split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty && $0 != "OK" }
                    return (serial, name)
                }
            }
            for await (serial, name) in group {
                if let name { mapping[name] = serial }
            }
        }
        return mapping
    }

    // MARK: - Physical devices

    struct ADBDeviceLine: Equatable {
        let serial: String
        let state: String
        let fields: [String: String]
    }

    /// Parses `adb devices -l`. State can be multi-word (`no permissions`),
    /// so everything before the first `key:value` token is the state.
    static func parseDeviceList(_ output: String) -> [ADBDeviceLine] {
        output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .compactMap { raw -> ADBDeviceLine? in
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.isEmpty,
                      !line.hasPrefix("List of devices"),
                      !line.hasPrefix("*") else { return nil }
                let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                guard tokens.count >= 2 else { return nil }

                var stateWords: [String] = []
                var fields: [String: String] = [:]
                for token in tokens.dropFirst() {
                    if !stateWords.isEmpty, let colon = token.firstIndex(of: ":") {
                        fields[String(token[..<colon])] = String(token[token.index(after: colon)...])
                    } else if fields.isEmpty {
                        stateWords.append(token)
                    }
                }
                return ADBDeviceLine(
                    serial: tokens[0],
                    state: stateWords.joined(separator: " "),
                    fields: fields
                )
            }
    }

    /// USB serials are opaque strings; wireless ones are `host:port` (adb
    /// connect) or an mDNS name (`adb-<id>._adb-tls-connect._tcp`).
    static func connection(for line: ADBDeviceLine) -> DeviceConnection {
        if line.fields["usb"] != nil { return .usb }
        let serial = line.serial
        if serial.contains("._adb-tls-connect._tcp") || serial.contains("._adb._tcp") {
            return .network
        }
        if let colon = serial.lastIndex(of: ":"), Int(serial[serial.index(after: colon)...]) != nil {
            return .network
        }
        return .usb
    }

    static func isEmulatorSerial(_ serial: String) -> Bool {
        serial.hasPrefix("emulator-")
    }

    /// Every non-emulator adb target: phones over USB, `adb connect` and
    /// Android 11+ wireless debugging.
    public static func physicalDevices() async -> [PhysicalDevice] {
        guard let adb = adbPath,
              let result = try? await Shell.run(adb, ["devices", "-l"], timeout: 20),
              result.succeeded else {
            return []
        }

        let lines = parseDeviceList(result.stdout).filter { !isEmulatorSerial($0.serial) }
        // Forget phones that left, so a reconnect reads fresh properties.
        PropertyCache.shared.retain(Set(lines.filter { $0.state == "device" }.map(\.serial)))
        guard !lines.isEmpty else { return [] }

        var devices: [(device: PhysicalDevice, hardwareSerial: String?)] = []
        await withTaskGroup(of: (PhysicalDevice, String?)?.self) { group in
            for line in lines {
                group.addTask {
                    let state: PhysicalDeviceState
                    switch line.state {
                    case "device": state = .ready
                    case "unauthorized": state = .unauthorized
                    case "offline": state = .unavailable("Offline — reconnect the device")
                    case "": state = .unavailable("Unknown state")
                    default: state = .unavailable(line.state.capitalized)
                    }

                    var name = line.fields["model"]?.replacingOccurrences(of: "_", with: " ")
                    var version: String?
                    var hardwareSerial: String?
                    if state == .ready {
                        let props = await cachedIdentityProperties(serial: line.serial)
                        // ro.serialno identifies a QEMU guest too; skip those
                        // (an emulator reached via `adb connect localhost:5555`).
                        if props["ro.kernel.qemu"] == "1" { return nil }
                        if let model = props["ro.product.model"], !model.isEmpty {
                            let maker = props["ro.product.manufacturer"] ?? ""
                            name = model.localizedCaseInsensitiveContains(maker) || maker.isEmpty
                                ? model
                                : "\(maker.capitalized) \(model)"
                        }
                        version = props["ro.build.version.release"].map { "Android \($0)" }
                        hardwareSerial = props["ro.serialno"]
                    }

                    return (PhysicalDevice(
                        platform: .android,
                        identifier: line.serial,
                        name: name ?? line.serial,
                        model: line.fields["device"],
                        osVersion: version,
                        connection: connection(for: line),
                        state: state
                    ), hardwareSerial)
                }
            }
            for await entry in group {
                if let entry { devices.append((entry.0, entry.1)) }
            }
        }

        // A phone on USB and wireless debugging at once shows up twice; keep
        // the USB entry since it is faster and survives Wi-Fi drops.
        var seen: [String: Int] = [:]
        var unique: [PhysicalDevice] = []
        for entry in devices.sorted(by: { $0.device.connection == .usb && $1.device.connection != .usb }) {
            if let hw = entry.hardwareSerial, !hw.isEmpty {
                if seen[hw] != nil { continue }
                seen[hw] = unique.count
            }
            unique.append(entry.device)
        }
        return unique.sorted {
            if $0.isReady != $1.isReady { return $0.isReady }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Model, maker, version and hardware serial do not change while a phone
    /// stays connected, so polling reads them once per connection.
    static func cachedIdentityProperties(serial: String) async -> [String: String] {
        if let cached = PropertyCache.shared[serial] { return cached }
        let props = await properties(
            serial: serial,
            keys: ["ro.product.manufacturer", "ro.product.model", "ro.build.version.release", "ro.serialno"]
        )
        // An empty answer means the shell call failed; try again next poll.
        if !props.isEmpty { PropertyCache.shared[serial] = props }
        return props
    }

    /// Reads several system properties in one adb round trip.
    static func properties(serial: String, keys: [String]) async -> [String: String] {
        guard let adb = adbPath else { return [:] }
        let allKeys = keys + ["ro.kernel.qemu"]
        // getprop prints exactly one line per key, empty when unset.
        let script = allKeys.map { "getprop \($0)" }.joined(separator: "; ")
        guard let result = try? await Shell.run(
            adb,
            ["-s", serial, "shell", script],
            timeout: 15
        ), result.succeeded else {
            return [:]
        }
        let values = result.stdout
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var output: [String: String] = [:]
        for (key, value) in zip(allKeys, values) where !value.isEmpty {
            output[key] = value
        }
        return output
    }

    /// `adb connect host:port` for devices using legacy `adb tcpip` mode.
    public static func connect(address: String) async throws -> String {
        guard let adb = adbPath else { throw ShellError.toolNotFound("adb") }
        let result = try await Shell.run(adb, ["connect", address], timeout: 30)
        let output = result.combined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.succeeded,
              output.localizedCaseInsensitiveContains("connected to") else {
            throw ShellError.commandFailed(command: "adb connect \(address)", status: result.status, message: output)
        }
        return output
    }

    public static func disconnect(serial: String) async throws {
        guard let adb = adbPath else { throw ShellError.toolNotFound("adb") }
        try await Shell.check(adb, ["disconnect", serial], timeout: 20)
    }

    /// qemu host RSS in MB, keyed by AVD name.
    public static func hostMemoryByAVD() async -> [String: Int] {
        guard let result = try? await Shell.run(
            "/bin/ps",
            ["-axo", "pid=,rss=,command="],
            timeout: 20
        ), result.succeeded else {
            return [:]
        }

        var memory: [String: Int] = [:]
        for line in result.stdout.split(separator: "\n") {
            guard line.contains("qemu-system") else { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard tokens.count > 2 else { continue }
            guard let rssKB = Int(tokens[1]) else { continue }

            var avd: String?
            for index in 0..<(tokens.count - 1) where tokens[index] == "-avd" {
                avd = String(tokens[index + 1])
                break
            }
            if avd == nil {
                for token in tokens where token.hasPrefix("@") {
                    avd = String(token.dropFirst())
                    break
                }
            }
            if let avd {
                memory[avd] = rssKB / 1024
            }
        }
        return memory
    }

    public static func snapshot() async -> [AndroidDevice] {
        let avds = await listAVDs()
        guard !avds.isEmpty else { return [] }

        async let runningTask = runningEmulators()
        async let memoryTask = hostMemoryByAVD()
        let (running, memory) = await (runningTask, memoryTask)

        var devices: [AndroidDevice] = []
        await withTaskGroup(of: (String, String?, Int?, SlimState).self) { group in
            for avd in avds {
                let serial = running[avd]
                let mem = memory[avd]
                group.addTask {
                    let slim: SlimState
                    if let serial {
                        slim = await slimState(serial: serial)
                    } else {
                        slim = .unknown
                    }
                    return (avd, serial, mem, slim)
                }
            }
            for await (avd, serial, mem, slim) in group {
                devices.append(AndroidDevice(
                    avdName: avd,
                    serial: serial,
                    memoryMB: mem,
                    slim: slim
                ))
            }
        }

        devices.sort {
            if $0.isRunning != $1.isRunning { return $0.isRunning }
            return $0.avdName.localizedStandardCompare($1.avdName) == .orderedAscending
        }
        return devices
    }

    /// avdslim disables 45+ packages; stock images expose only a few disabled
    /// system packages. 20 is a safe dividing line between the two.
    public static func slimState(serial: String) async -> SlimState {
        guard let adb = adbPath else { return .unknown }
        guard let result = try? await Shell.run(
            adb,
            ["-s", serial, "shell", "pm", "list", "packages", "-d"],
            timeout: 30
        ), result.succeeded else {
            return .unknown
        }
        let count = result.stdout
            .split(separator: "\n")
            .filter { $0.hasPrefix("package:") }
            .count
        if count >= 20 { return .slim }
        if count > 0 { return .partial(disabled: count, total: 0) }
        return .stock
    }

    // MARK: - Lifecycle

    /// Launch through avdslim when present so `-lowram`, `-memory`, GPU host,
    /// guest debloating and the golden snapshot all apply. Falls back to the
    /// stock emulator with equivalent flags.
    ///
    /// Per-AVD settings are written to `config.ini` first. That is the only
    /// way to keep a camera enabled through `avdslim start`, which injects
    /// `-camera-back none -camera-front none` unless `avdslim.camera=yes`.
    public static func start(
        avd: String,
        settings: AndroidLaunchSettings = AndroidLaunchSettings()
    ) async throws -> URL? {
        try applyLaunchSettings(settings, toAVD: avd)

        let arguments: [String]
        let executable: String
        if let avdslim = Shell.findTool("avdslim") {
            executable = avdslim
            arguments = ["start", avd] + settings.avdslimArguments
        } else if let emulator = emulatorPath {
            executable = emulator
            arguments = ["@\(avd)", "-gpu", "host"] + settings.emulatorArguments()
        } else {
            throw ShellError.toolNotFound("emulator")
        }

        return try Launcher.spawn(
            executable: executable,
            arguments: arguments,
            logName: "avd-\(avd).log"
        ).log
    }

    // MARK: - AVD configuration

    /// Locates `<avd>.avd` across the usual Android homes.
    public static func avdDirectoryURL(for avd: String) -> URL? {
        guard !avd.isEmpty, !avd.contains("/"), !avd.contains("..") else { return nil }

        var seen = Set<String>()
        for root in avdRoots {
            let path = root + "/\(avd).avd"
            guard seen.insert(path).inserted else { continue }
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    /// Locates `<avd>.avd/config.ini` across the usual Android homes.
    public static func avdConfigURL(for avd: String) -> URL? {
        guard let directory = avdDirectoryURL(for: avd) else { return nil }
        let path = directory.appendingPathComponent("config.ini").path
        return FileManager.default.fileExists(atPath: path)
            ? URL(fileURLWithPath: path)
            : nil
    }

    private static var avdRoots: [String] {
        let env = ProcessInfo.processInfo.environment
        var roots: [String] = []
        if let home = env["ANDROID_AVD_HOME"], !home.isEmpty {
            roots.append((home as NSString).expandingTildeInPath)
        }
        if let home = env["ANDROID_USER_HOME"], !home.isEmpty {
            roots.append(((home as NSString).expandingTildeInPath as NSString)
                .appendingPathComponent("avd"))
        }
        roots.append(NSHomeDirectory() + "/.android/avd")
        roots.append(NSHomeDirectory() + "/.config/.android/avd")
        return roots
    }

    /// Merges camera/audio overrides into the AVD config without disturbing
    /// unrelated keys. Changes take effect on the next emulator start.
    public static func applyLaunchSettings(
        _ settings: AndroidLaunchSettings,
        toAVD avd: String
    ) throws {
        let overrides = settings.avdConfigOverrides
        guard !overrides.isEmpty else { return }
        guard let url = avdConfigURL(for: avd) else {
            throw ShellError.commandFailed(
                command: "configure AVD",
                status: -1,
                message: "Could not find the config.ini for \(avd)."
            )
        }

        let original = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        var lines = original
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        for key in overrides.keys.sorted() {
            guard let value = overrides[key] else { continue }
            var replaced = false
            for index in lines.indices {
                let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix(key + "=") else { continue }
                lines[index] = "\(key)=\(value)"
                replaced = true
                break
            }
            if !replaced {
                if lines.last == "" { lines.removeLast() }
                lines.append("\(key)=\(value)")
            }
        }

        var output = lines.joined(separator: "\n")
        if !output.hasSuffix("\n") { output += "\n" }
        try output.write(to: url, atomically: true, encoding: .utf8)
    }

    public static func waitForRunning(
        avd: String,
        timeout: TimeInterval = 300,
        logURL: URL? = nil
    ) async throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let running = await runningEmulators()
            if let serial = running[avd], await isBootCompleted(serial: serial) {
                return serial
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }

        var message = "Timed out waiting for \(avd) to boot."
        if let logURL, let tail = Launcher.logTail(at: logURL) {
            message += "\n\nLast log lines:\n\(tail)"
        }
        throw ShellError.commandFailed(command: "avd \(avd)", status: -1, message: message)
    }

    public static func shutdown(serial: String) async throws {
        guard let adb = adbPath else { throw ShellError.toolNotFound("adb") }
        try await Shell.check(adb, ["-s", serial, "emu", "kill"], timeout: 45)
    }

    /// Waits until adb no longer sees the AVD and the qemu process is gone, so
    /// its data images are closed before they get deleted.
    public static func waitForStop(avd: String, timeout: TimeInterval = 60) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            async let runningTask = runningEmulators()
            async let memoryTask = hostMemoryByAVD()
            let (running, memory) = await (runningTask, memoryTask)
            if running[avd] == nil, memory[avd] == nil { return }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw ShellError.commandFailed(
            command: "stop \(avd)",
            status: -1,
            message: "\(avd) is still running. Stop it and try again."
        )
    }

    /// Deletes the writable disk images, SD card and snapshots so the next
    /// boot copies a fresh userdata partition from the system image. This is
    /// the same clean state as Android Studio's "Wipe Data", without opening
    /// Android Studio. The emulator must be stopped first.
    public static func wipeData(avd: String) async throws {
        guard let directory = avdDirectoryURL(for: avd) else {
            throw ShellError.commandFailed(
                command: "wipe \(avd)",
                status: -1,
                message: "Could not find the AVD folder for \(avd)."
            )
        }

        async let runningTask = runningEmulators()
        async let memoryTask = hostMemoryByAVD()
        let (running, memory) = await (runningTask, memoryTask)
        guard running[avd] == nil, memory[avd] == nil else {
            throw ShellError.commandFailed(
                command: "wipe \(avd)",
                status: -1,
                message: "\(avd) is still running. Stop it before wiping its data."
            )
        }

        try wipeData(inAVDDirectory: directory)
    }

    /// Pure file-removal half of `wipeData(avd:)`, split out for testing.
    static func wipeData(inAVDDirectory directory: URL) throws {
        let fileManager = FileManager.default
        for name in userDataFiles {
            let url = directory.appendingPathComponent(name)
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
        }

        // Snapshots (including avdslim's golden snapshot) carry old app and
        // disk state; removing them forces a cold boot from the wiped image.
        let snapshots = directory.appendingPathComponent("snapshots")
        if fileManager.fileExists(atPath: snapshots.path) {
            try fileManager.removeItem(at: snapshots)
        }
    }

    private static let userDataFiles = [
        "userdata-qemu.img",
        "userdata-qemu.img.qcow2",
        "cache.img",
        "cache.img.qcow2",
        "sdcard.img",
        "sdcard.img.qcow2",
        "bootcompleted.ini",
        "read-snapshot.txt",
    ]

    public static func isBootCompleted(serial: String) async -> Bool {
        guard let adb = adbPath else { return false }
        guard let result = try? await Shell.run(
            adb,
            ["-s", serial, "shell", "getprop", "sys.boot_completed"],
            timeout: 15
        ), result.succeeded else {
            return false
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    public static func slimNow(serial: String) async throws {
        guard avdslimInstalled else { throw ShellError.toolNotFound("avdslim") }
        try await Shell.check("avdslim", ["on", serial], timeout: 300)
    }

    public static func restoreStock(serial: String) async throws {
        guard avdslimInstalled else { throw ShellError.toolNotFound("avdslim") }
        try await Shell.check("avdslim", ["off", serial], timeout: 300)
    }

    // MARK: - Install / launch

    public static func install(apkAt url: URL, serial: String) async throws {
        guard url.pathExtension.lowercased() == "apk" else {
            throw ShellError.commandFailed(
                command: "adb install",
                status: -1,
                message: "\(url.lastPathComponent) is not an .apk file."
            )
        }
        guard let adb = adbPath else { throw ShellError.toolNotFound("adb") }
        let result = try await Shell.run(
            adb,
            ["-s", serial, "install", "-r", url.path],
            timeout: 300
        )
        guard result.succeeded,
              !result.combined.localizedCaseInsensitiveContains("Failure") else {
            throw ShellError.commandFailed(
                command: "adb install \(url.lastPathComponent)",
                status: result.status,
                message: result.combined
            )
        }
    }

    public static func launch(package: String, serial: String) async throws {
        guard let adb = adbPath else { throw ShellError.toolNotFound("adb") }

        let resolved = try? await Shell.run(
            adb,
            [
                "-s", serial, "shell", "cmd", "package",
                "resolve-activity", "--brief",
                "-c", "android.intent.category.LAUNCHER",
                package,
            ],
            timeout: 30
        )

        let component = resolved?.stdout
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { $0.contains("/") && !$0.contains(" ") }

        if let component {
            let started = try await Shell.run(
                adb,
                ["-s", serial, "shell", "am", "start", "-n", component],
                timeout: 45
            )
            if started.succeeded,
               !started.combined.localizedCaseInsensitiveContains("Error") {
                return
            }
        }

        // Fallback for launchers whose component cannot be resolved.
        try await Shell.check(
            adb,
            [
                "-s", serial, "shell", "monkey",
                "-p", package,
                "-c", "android.intent.category.LAUNCHER",
                "1",
            ],
            timeout: 45
        )
    }

    /// Third-party packages only; system packages are noise for a dev launcher.
    public static func installedApps(serial: String) async throws -> [InstalledApp] {
        guard let adb = adbPath else { throw ShellError.toolNotFound("adb") }

        var result = try await Shell.run(
            adb,
            ["-s", serial, "shell", "pm", "list", "packages", "-3", "--show-versioncode"],
            timeout: 60
        )
        if !result.succeeded {
            result = try await Shell.run(
                adb,
                ["-s", serial, "shell", "pm", "list", "packages", "-3"],
                timeout: 60
            )
        }
        guard result.succeeded else {
            throw ShellError.commandFailed(
                command: "pm list packages",
                status: result.status,
                message: result.combined
            )
        }

        var apps: [InstalledApp] = []
        for line in result.stdout.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard let first = fields.first, first.hasPrefix("package:") else { continue }
            let package = String(first.dropFirst("package:".count))
            let version = fields
                .first { $0.hasPrefix("versionCode:") }
                .map { String($0.dropFirst("versionCode:".count)) }
            apps.append(InstalledApp(bundleID: package, name: package, version: version))
        }

        apps.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return apps
    }

    public static func uninstall(package: String, serial: String) async throws {
        guard let adb = adbPath else { throw ShellError.toolNotFound("adb") }
        let result = try await Shell.run(
            adb,
            ["-s", serial, "uninstall", package],
            timeout: 120
        )
        guard result.succeeded,
              !result.combined.localizedCaseInsensitiveContains("Failure") else {
            throw ShellError.commandFailed(
                command: "adb uninstall \(package)",
                status: result.status,
                message: result.combined
            )
        }
    }

    public static func packageIdentifier(ofAPKAt url: URL) async throws -> String {
        guard url.pathExtension.lowercased() == "apk" else {
            throw ShellError.commandFailed(
                command: "read APK",
                status: -1,
                message: "\(url.lastPathComponent) is not an .apk file."
            )
        }

        // Prefer aapt from the newest build-tools, then aapt2, then apkanalyzer.
        if let sdk = sdkRoot {
            let buildTools = sdk + "/build-tools"
            let versions = (try? FileManager.default.contentsOfDirectory(
                atPath: buildTools
            ))?.sorted { $0.localizedStandardCompare($1) == .orderedDescending } ?? []

            for version in versions {
                for tool in ["aapt", "aapt2"] {
                    let path = "\(buildTools)/\(version)/\(tool)"
                    guard FileManager.default.isExecutableFile(atPath: path) else { continue }
                    if let package = try await badgingPackage(path: path, apk: url) {
                        return package
                    }
                }
            }

            let apkanalyzer = sdk + "/cmdline-tools/latest/bin/apkanalyzer"
            if FileManager.default.isExecutableFile(atPath: apkanalyzer) {
                let result = try? await Shell.run(
                    apkanalyzer,
                    ["manifest", "application-id", url.path],
                    timeout: 60
                )
                let package = result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if result?.succeeded == true, !package.isEmpty {
                    return package
                }
            }
        }

        throw ShellError.commandFailed(
            command: "read APK package",
            status: -1,
            message: "Could not read the package id from \(url.lastPathComponent). Is Android build-tools installed?"
        )
    }

    private static func badgingPackage(path: String, apk: URL) async throws -> String? {
        guard let result = try? await Shell.run(
            path,
            ["dump", "badging", apk.path],
            timeout: 60
        ), result.succeeded else {
            return nil
        }
        guard let range = result.stdout.range(
            of: #"package: name='([^']+)'"#,
            options: .regularExpression
        ) else {
            return nil
        }
        let match = String(result.stdout[range])
        return match
            .replacingOccurrences(of: "package: name='", with: "")
            .replacingOccurrences(of: "'", with: "")
    }
}

/// adb serial -> identity properties, for devices currently connected.
final class PropertyCache: @unchecked Sendable {
    static let shared = PropertyCache()
    private let lock = NSLock()
    private var entries: [String: [String: String]] = [:]

    subscript(serial: String) -> [String: String]? {
        get { lock.withLock { entries[serial] } }
        set { lock.withLock { entries[serial] = newValue } }
    }

    func retain(_ serials: Set<String>) {
        lock.withLock { entries = entries.filter { serials.contains($0.key) } }
    }
}
