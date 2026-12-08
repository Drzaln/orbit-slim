import Foundation
import Observation
import OrbitSlimCore

struct AppBrowserState: Identifiable {
    let id: String
    let title: String
    let platform: DevicePlatform
    let deviceID: String
    /// Real hardware (devicectl / adb serial) rather than a simulator/emulator.
    var isPhysical = false
    var apps: [InstalledApp] = []
    var isLoading = false
    var error: String?
    var uninstalling: Set<String> = []
}

struct PairingSheetState: Identifiable {
    enum Mode: Hashable { case qr, code }

    let id = UUID()
    var mode: Mode = .qr
    var credentials = PairingCredentials.random()
    var progress: PairingProgress?
    var error: String?
    /// adb serial once the phone is paired and connected.
    var connectedSerial: String?
    var isWorking: Bool { progress != nil && error == nil && connectedSerial == nil }
}

@MainActor
@Observable
final class DeviceStore {
    var simulators: [SimulatorDevice] = []
    var emulators: [AndroidDevice] = []
    var physicalDevices: [PhysicalDevice] = []
    var isRefreshing = false
    var lastError: String?
    var statusMessage: String?
    var appBrowser: AppBrowserState?
    var pairing: PairingSheetState?

    var bootSlim: Bool {
        didSet { UserDefaults.standard.set(bootSlim, forKey: Keys.bootSlim) }
    }
    var launchAfterInstall: Bool {
        didSet { UserDefaults.standard.set(launchAfterInstall, forKey: Keys.launchAfterInstall) }
    }
    var showShutdownSimulators: Bool {
        didSet { UserDefaults.standard.set(showShutdownSimulators, forKey: Keys.showShutdown) }
    }

    var deviceSettings: DeviceSettingsFile

    private var busy: Set<String> = []
    private var pollStarted = false
    private var lastRefreshSummary: String?
    private var flashGeneration = 0
    private var pairingTask: Task<Void, Never>?

    private enum Keys {
        static let bootSlim = "bootSlim"
        static let launchAfterInstall = "launchAfterInstall"
        static let showShutdown = "showShutdownSimulators"
    }

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Keys.bootSlim) == nil {
            defaults.set(true, forKey: Keys.bootSlim)
        }
        if defaults.object(forKey: Keys.launchAfterInstall) == nil {
            defaults.set(true, forKey: Keys.launchAfterInstall)
        }
        if defaults.object(forKey: Keys.showShutdown) == nil {
            defaults.set(true, forKey: Keys.showShutdown)
        }
        bootSlim = defaults.bool(forKey: Keys.bootSlim)
        launchAfterInstall = defaults.bool(forKey: Keys.launchAfterInstall)
        showShutdownSimulators = defaults.bool(forKey: Keys.showShutdown)
        deviceSettings = DeviceSettingsStore.load()
    }

    var visibleSimulators: [SimulatorDevice] {
        showShutdownSimulators ? simulators : simulators.filter(\.isBooted)
    }

    var activeOperations: Int { busy.count }

    func isBusy(_ id: String) -> Bool {
        busy.contains(id)
    }

    // MARK: - Settings

    func androidSettings(for device: AndroidDevice) -> AndroidLaunchSettings {
        deviceSettings.android[device.avdName] ?? AndroidLaunchSettings()
    }

    func update(_ settings: AndroidLaunchSettings, for device: AndroidDevice) {
        deviceSettings.android[device.avdName] = settings
        persistSettings()
    }

    func simslimSettings(for device: SimulatorDevice) -> SimslimSettings {
        deviceSettings.simslim[device.udid] ?? SimslimSettings()
    }

    func update(_ settings: SimslimSettings, for device: SimulatorDevice) {
        deviceSettings.simslim[device.udid] = settings
        persistSettings()
    }

    private func persistSettings() {
        do {
            try DeviceSettingsStore.save(deviceSettings)
        } catch {
            lastError = "Could not save device settings: \(error.localizedDescription)"
        }
    }

    // MARK: - Refresh

    func startPolling() {
        guard !pollStarted else { return }
        pollStarted = true
        AppLog.write("polling started")
        Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.pollInterval ?? Self.backgroundPollInterval
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                await self?.refresh()
            }
        }
    }

    /// Poll briskly only while someone can see the lists or an operation is
    /// in flight; in the background the menu bar icon needs no fresh data.
    static let foregroundPollInterval: TimeInterval = 5
    static let backgroundPollInterval: TimeInterval = 30

    private var visibleSurfaces = 0

    private var pollInterval: TimeInterval {
        visibleSurfaces > 0 || !busy.isEmpty || pairing != nil
            ? Self.foregroundPollInterval
            : Self.backgroundPollInterval
    }

    /// Called by the menu popover and the manager window as they open.
    func surfaceAppeared() async {
        visibleSurfaces += 1
        startPolling()
        await refresh()
    }

    func surfaceDisappeared() {
        visibleSurfaces = max(0, visibleSurfaces - 1)
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let snapshot = await DeviceCatalog.load()
        // Polling runs every 5 s; log only when the picture changes.
        let summary = "sims=\(snapshot.simulators.count) avds=\(snapshot.emulators.count) physical=\(snapshot.physicalDevices.count) errors=\(snapshot.errors)"
        if summary != lastRefreshSummary {
            lastRefreshSummary = summary
            AppLog.write("refresh \(summary)")
        }
        if !snapshot.simulators.isEmpty || simulators.isEmpty {
            simulators = snapshot.simulators
        }
        emulators = snapshot.emulators
        physicalDevices = snapshot.physicalDevices
        if let error = snapshot.errors.first {
            lastError = error
        }
    }

    // MARK: - iOS

    func boot(simulator: SimulatorDevice, slim: Bool? = nil) async {
        let key = simID(simulator)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }

        let preferSlim = slim ?? bootSlim
        do {
            if simulator.isBooted && simulator.slim.isSlim {
                await SimctlService.openSimulatorApp()
                flash("\(simulator.name) is already booted and slim.")
                return
            }

            if preferSlim && SimslimService.isInstalled && simulator.slim.needsSlimming {
                flash("Slimming and booting \(simulator.name)…")
                try await SimslimService.enable(
                    udid: simulator.udid,
                    settings: simslimSettings(for: simulator)
                )
            } else if !simulator.isBooted {
                flash("Booting \(simulator.name)…")
                try await SimctlService.bootAndWait(simulator.udid)
            } else if preferSlim {
                try await SimslimService.enable(
                    udid: simulator.udid,
                    settings: simslimSettings(for: simulator)
                )
            }

            await SimctlService.openSimulatorApp()
            flash("\(simulator.name) is ready.")
        } catch {
            record(error)
        }
        await refresh()
    }

    func bootNormally(simulator: SimulatorDevice) async {
        await boot(simulator: simulator, slim: false)
    }

    func shutdown(simulator: SimulatorDevice) async {
        let key = simID(simulator)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            flash("Shutting down \(simulator.name)…")
            try await SimctlService.shutdown(simulator.udid)
            flash("\(simulator.name) shut down.")
        } catch {
            record(error)
        }
        await refresh()
    }

    func toggleSlim(simulator: SimulatorDevice) async {
        let key = simID(simulator)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }

        do {
            if simulator.slim.isSlim {
                flash("Restoring stock services on \(simulator.name)…")
                try await SimslimService.disable(udid: simulator.udid)
                flash("\(simulator.name) restored to stock.")
            } else {
                flash("Slimming \(simulator.name)… this reboots the simulator.")
                try await SimslimService.enable(
                    udid: simulator.udid,
                    settings: simslimSettings(for: simulator)
                )
                flash("\(simulator.name) is slim.")
            }
            await SimctlService.openSimulatorApp()
        } catch {
            record(error)
        }
        await refresh()
    }

    func install(file: URL, simulator: SimulatorDevice) async {
        let key = simID(simulator)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }

        do {
            if !simulator.isBooted {
                if bootSlim && SimslimService.isInstalled && simulator.slim.needsSlimming {
                    flash("Slimming and booting \(simulator.name)…")
                    try await SimslimService.enable(
                        udid: simulator.udid,
                        settings: simslimSettings(for: simulator)
                    )
                } else {
                    flash("Booting \(simulator.name)…")
                    try await SimctlService.bootAndWait(simulator.udid)
                }
            }

            let bundle = try await SimctlService.bundleIdentifier(ofAppAt: file)
            flash("Installing \(bundle) on \(simulator.name)…")
            try await SimctlService.install(simulator.udid, appAt: file)
            if launchAfterInstall {
                try await SimctlService.launch(simulator.udid, bundleIdentifier: bundle)
            }
            await SimctlService.openSimulatorApp()
            flash(
                launchAfterInstall
                    ? "Launched \(bundle) on \(simulator.name)."
                    : "Installed \(bundle) on \(simulator.name)."
            )
        } catch {
            record(error)
        }
        await refresh()
    }

    // MARK: - Android

    func boot(emulator: AndroidDevice) async {
        let key = androidID(emulator)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }

        do {
            if emulator.isRunning {
                flash("\(emulator.avdName) is already running.")
                return
            }
            flash("Booting \(emulator.avdName) via avdslim…")
            let log = try await AndroidService.start(
                avd: emulator.avdName,
                settings: androidSettings(for: emulator)
            )
            let serial = try await AndroidService.waitForRunning(
                avd: emulator.avdName,
                timeout: 300,
                logURL: log
            )
            flash("\(emulator.avdName) is running on \(serial).")
        } catch {
            record(error)
        }
        await refresh()
    }

    func shutdown(emulator: AndroidDevice) async {
        let key = androidID(emulator)
        guard !busy.contains(key), let serial = emulator.serial else { return }
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            flash("Stopping \(emulator.avdName)…")
            try await AndroidService.shutdown(serial: serial)
            flash("\(emulator.avdName) stopped.")
        } catch {
            record(error)
        }
        await refresh()
    }

    func wipeData(emulator: AndroidDevice) async {
        let key = androidID(emulator)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }

        do {
            if let serial = emulator.serial {
                flash("Stopping \(emulator.avdName)…")
                try await AndroidService.shutdown(serial: serial)
                try await AndroidService.waitForStop(avd: emulator.avdName)
            }
            flash("Wiping data on \(emulator.avdName)…")
            try await AndroidService.wipeData(avd: emulator.avdName)
            flash("\(emulator.avdName) data wiped. The next boot starts fresh.")
        } catch {
            record(error)
        }
        await refresh()
    }

    func toggleSlim(emulator: AndroidDevice) async {
        let key = androidID(emulator)
        guard !busy.contains(key), let serial = emulator.serial else { return }
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            if emulator.slim.isSlim {
                flash("Restoring stock services on \(emulator.avdName)…")
                try await AndroidService.restoreStock(serial: serial)
                flash("\(emulator.avdName) restored to stock.")
            } else {
                flash("Slimming \(emulator.avdName)…")
                try await AndroidService.slimNow(serial: serial)
                flash("\(emulator.avdName) is slim.")
            }
        } catch {
            record(error)
        }
        await refresh()
    }

    func install(file: URL, emulator: AndroidDevice) async {
        let key = androidID(emulator)
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }

        do {
            let package = try await AndroidService.packageIdentifier(ofAPKAt: file)
            var serial = emulator.serial

            if serial == nil {
                flash("Booting \(emulator.avdName) via avdslim…")
                let log = try await AndroidService.start(
                    avd: emulator.avdName,
                    settings: androidSettings(for: emulator)
                )
                serial = try await AndroidService.waitForRunning(
                    avd: emulator.avdName,
                    timeout: 300,
                    logURL: log
                )
            }

            guard let serial else {
                throw ShellError.commandFailed(
                    command: "install",
                    status: -1,
                    message: "No running emulator for \(emulator.avdName)."
                )
            }

            flash("Installing \(package) on \(emulator.avdName)…")
            try await AndroidService.install(apkAt: file, serial: serial)
            if launchAfterInstall {
                try await AndroidService.launch(package: package, serial: serial)
            }
            flash(
                launchAfterInstall
                    ? "Launched \(package) on \(emulator.avdName)."
                    : "Installed \(package) on \(emulator.avdName)."
            )
        } catch {
            record(error)
        }
        await refresh()
    }

    // MARK: - Physical devices

    func install(file: URL, device: PhysicalDevice) async {
        let key = device.id
        guard !busy.contains(key) else { return }
        guard device.isReady else {
            record(message: "\(device.name): \(device.state.label)")
            return
        }
        busy.insert(key)
        defer { busy.remove(key) }

        do {
            switch device.platform {
            case .ios:
                let platforms = await SimctlService.supportedPlatforms(ofAppAt: file)
                if platforms.contains("iPhoneSimulator"), !platforms.contains("iPhoneOS") {
                    throw ShellError.commandFailed(
                        command: "install",
                        status: -1,
                        message: "\(file.lastPathComponent) is a Simulator build. Build for a device (Any iOS Device) and sign it to install on \(device.name)."
                    )
                }
                let bundle = try await SimctlService.bundleIdentifier(ofAppAt: file)
                flash("Installing \(bundle) on \(device.name)…")
                try await DevicectlService.install(device.identifier, appAt: file)
                if launchAfterInstall {
                    flash("Launching \(bundle) on \(device.name)…")
                    try await DevicectlService.launch(device.identifier, bundleIdentifier: bundle)
                }
                flash(launchAfterInstall
                    ? "Launched \(bundle) on \(device.name)."
                    : "Installed \(bundle) on \(device.name).")

            case .android:
                let package = try await AndroidService.packageIdentifier(ofAPKAt: file)
                flash("Installing \(package) on \(device.name)…")
                try await AndroidService.install(apkAt: file, serial: device.identifier)
                if launchAfterInstall {
                    try await AndroidService.launch(package: package, serial: device.identifier)
                }
                flash(launchAfterInstall
                    ? "Launched \(package) on \(device.name)."
                    : "Installed \(package) on \(device.name).")
            }
        } catch {
            record(error)
        }
    }

    func disconnect(device: PhysicalDevice) async {
        guard device.platform == .android, device.connection == .network else { return }
        let key = device.id
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            try await AndroidService.disconnect(serial: device.identifier)
            flash("Disconnected \(device.name).")
        } catch {
            record(error)
        }
        await refresh()
    }

    // MARK: - Wireless pairing

    func beginPairing() {
        pairing = PairingSheetState()
        startQRPairing()
    }

    /// Generates fresh credentials and waits for a phone to scan them.
    func startQRPairing() {
        pairingTask?.cancel()
        let credentials = PairingCredentials.random()
        pairing?.mode = .qr
        pairing?.credentials = credentials
        pairing?.error = nil
        pairing?.connectedSerial = nil
        pairing?.progress = .waitingForScan
        runPairing { progress in
            try await WirelessPairing.pairWithQR(credentials, progress: progress)
        }
    }

    func pairWithCode(address: String, code: String) {
        pairingTask?.cancel()
        pairing?.error = nil
        pairing?.connectedSerial = nil
        runPairing { progress in
            try await WirelessPairing.pairWithCode(address: address, code: code, progress: progress)
        }
    }

    /// Switching to manual entry: stop advertising-wait for the QR code.
    func cancelPairingTaskForCodeEntry() {
        pairingTask?.cancel()
        pairingTask = nil
        pairing?.mode = .code
        pairing?.progress = nil
        pairing?.error = nil
    }

    func cancelPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairing = nil
    }

    private func runPairing(
        _ operation: @escaping @Sendable (@escaping @Sendable (PairingProgress) async -> Void) async throws -> String
    ) {
        let sheetID = pairing?.id
        weak let weakSelf = self
        pairingTask = Task { [weak self] in
            do {
                let serial = try await operation { progress in
                    await weakSelf?.updatePairing(sheetID) { $0.progress = progress }
                }
                await self?.refresh()
                let name = self?.physicalDevices.first { $0.identifier == serial }?.name ?? serial
                self?.updatePairing(sheetID) { $0.connectedSerial = serial }
                self?.flash("Paired \(name) over Wi-Fi.")
            } catch is CancellationError {
                return
            } catch {
                self?.updatePairing(sheetID) { $0.error = error.localizedDescription }
            }
        }
    }

    /// Ignores updates from a sheet that was closed or restarted meanwhile.
    private func updatePairing(_ id: UUID?, _ change: (inout PairingSheetState) -> Void) {
        guard var state = pairing, state.id == id else { return }
        change(&state)
        pairing = state
    }

    // MARK: - Screen mirroring

    func mirror(serial: String, title: String, wireless: Bool) async {
        let key = "mirror:\(serial)"
        guard !busy.contains(key) else { return }
        busy.insert(key)
        defer { busy.remove(key) }
        do {
            flash("Starting scrcpy for \(title)…")
            try await ScrcpyService.mirror(serial: serial, title: title, wireless: wireless)
            flash("Mirroring \(title).")
        } catch {
            record(error)
        }
    }

    // MARK: - Installed apps

    func openApps(simulator: SimulatorDevice) async {
        guard simulator.isBooted else { return }
        appBrowser = AppBrowserState(
            id: simulator.udid,
            title: simulator.name,
            platform: .ios,
            deviceID: simulator.udid
        )
        await reloadApps()
    }

    func openApps(emulator: AndroidDevice) async {
        guard let serial = emulator.serial else { return }
        appBrowser = AppBrowserState(
            id: serial,
            title: emulator.avdName,
            platform: .android,
            deviceID: serial
        )
        await reloadApps()
    }

    func openApps(device: PhysicalDevice) async {
        guard device.isReady else { return }
        appBrowser = AppBrowserState(
            id: device.id,
            title: device.name,
            platform: device.platform,
            deviceID: device.identifier,
            isPhysical: true
        )
        await reloadApps()
    }

    func reloadApps() async {
        guard var browser = appBrowser, !browser.isLoading else { return }
        browser.isLoading = true
        browser.error = nil
        appBrowser = browser

        do {
            let apps: [InstalledApp]
            switch browser.platform {
            case .ios where browser.isPhysical:
                apps = try await DevicectlService.installedApps(udid: browser.deviceID)
            case .ios:
                apps = try await SimctlService.installedApps(udid: browser.deviceID)
            case .android:
                apps = try await AndroidService.installedApps(serial: browser.deviceID)
            }
            guard var latest = appBrowser else { return }
            latest.apps = apps
            latest.isLoading = false
            appBrowser = latest
        } catch {
            guard var latest = appBrowser else { return }
            latest.isLoading = false
            latest.error = error.localizedDescription
            appBrowser = latest
        }
    }

    func uninstall(app: InstalledApp) async {
        guard var browser = appBrowser,
              !browser.uninstalling.contains(app.id) else { return }
        browser.uninstalling.insert(app.id)
        browser.error = nil
        appBrowser = browser

        do {
            switch browser.platform {
            case .ios where browser.isPhysical:
                try await DevicectlService.uninstall(browser.deviceID, bundleID: app.id)
            case .ios:
                try await SimctlService.uninstall(browser.deviceID, bundleID: app.id)
            case .android:
                try await AndroidService.uninstall(package: app.id, serial: browser.deviceID)
            }
            if var latest = appBrowser {
                latest.apps.removeAll { $0.id == app.id }
                latest.uninstalling.remove(app.id)
                appBrowser = latest
            }
            flash("Uninstalled \(app.name).")
        } catch {
            if var latest = appBrowser {
                latest.uninstalling.remove(app.id)
                latest.error = error.localizedDescription
                appBrowser = latest
            }
        }
    }

    func closeApps() {
        appBrowser = nil
    }

    // MARK: - Dropped files

    func installDropped(url: URL) async {
        switch url.pathExtension.lowercased() {
        case "app":
            // Device builds can't run in the Simulator and vice versa, so let
            // the bundle's platform pick the target.
            let platforms = await SimctlService.supportedPlatforms(ofAppAt: url)
            if platforms.contains("iPhoneOS") {
                guard let device = physicalDevices.first(where: { $0.platform == .ios && $0.isReady }) else {
                    record(message: "\(url.lastPathComponent) is a device build. Connect an iPhone or iPad to install it.")
                    return
                }
                await install(file: url, device: device)
                return
            }
            guard let target = simulators.first(where: \.isBooted)
                ?? visibleSimulators.first
                ?? simulators.first else {
                record(message: "No iOS simulators available.")
                return
            }
            await install(file: url, simulator: target)
        case "apk":
            if !emulators.contains(where: \.isRunning),
               let device = physicalDevices.first(where: { $0.platform == .android && $0.isReady }) {
                await install(file: url, device: device)
                return
            }
            guard let target = emulators.first(where: \.isRunning) ?? emulators.first else {
                record(message: "No Android emulators or devices available.")
                return
            }
            await install(file: url, emulator: target)
        default:
            record(message: "Drop an iOS .app bundle or an Android .apk.")
        }
    }

    // MARK: - Diagnostics

    func diagnose() -> String {
        var lines: [String] = []
        lines.append("simslim: \(Shell.findTool("simslim") ?? "not found")")
        lines.append("avdslim: \(Shell.findTool("avdslim") ?? "not found")")
        lines.append("adb: \(AndroidService.adbPath ?? "not found")")
        let physical = physicalDevices
            .map { "\($0.name) [\($0.platform.displayName), \($0.connection.displayName)]" }
            .joined(separator: ", ")
        lines.append("physical devices: \(physical.isEmpty ? "none" : physical)")
        lines.append("scrcpy: \(ScrcpyService.path ?? "not found")")
        lines.append("emulator: \(AndroidService.emulatorPath ?? "not found")")
        lines.append("Android SDK: \(AndroidService.sdkRoot ?? "not found")")
        lines.append("simslim managed labels: \(SimslimManagedLabels.all.count)")
        lines.append("device settings: \(DeviceSettingsStore.fileURL.path)")
        return lines.joined(separator: "\n")
    }

    // MARK: - Helpers

    private func simID(_ device: SimulatorDevice) -> String { "sim:\(device.udid)" }
    private func androidID(_ device: AndroidDevice) -> String { "android:\(device.avdName)" }

    func flash(_ message: String) {
        statusMessage = message
        flashGeneration += 1
        let generation = flashGeneration
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, self.flashGeneration == generation else { return }
            if self.statusMessage == message {
                self.statusMessage = nil
            }
        }
    }

    private func record(_ error: Error) {
        lastError = error.localizedDescription
    }

    private func record(message: String) {
        lastError = message
    }

    func clearError() {
        lastError = nil
    }
}
