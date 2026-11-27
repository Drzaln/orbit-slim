import Foundation

/// Bonjour discovery through macOS's own mDNSResponder (`dns-sd`).
///
/// adb's built-in mDNS client ("adb discovery") often sees nothing on macOS,
/// for example when a VPN such as Tailscale adds utun interfaces, even though
/// the phone's services are visible on Wi-Fi. mDNSResponder handles those
/// setups, so pairing uses it alongside `adb mdns services`.
enum Bonjour {
    static let dnsSD = "/usr/bin/dns-sd"

    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: dnsSD) }

    /// Services of `type` (e.g. `_adb-tls-pairing._tcp`) resolved to IPv4 where possible.
    static func services(type: String, browseFor seconds: TimeInterval = 1.5) async -> [MDNSService] {
        guard isAvailable else { return [] }
        let names = parseBrowse(await capture(["-B", type, "local."], for: seconds), type: type)
        return await withTaskGroup(of: MDNSService?.self) { group in
            for name in Set(names) {
                group.addTask { await resolve(name: name, type: type) }
            }
            var found: [MDNSService] = []
            for await service in group {
                if let service { found.append(service) }
            }
            return found.sorted { $0.name < $1.name }
        }
    }

    static func resolve(name: String, type: String) async -> MDNSService? {
        let output = await capture(["-L", name, type, "local."], for: 3) { $0.contains("can be reached at") }
        guard let (hostname, port) = parseResolve(output) else { return nil }
        let host = await ipv4(for: hostname) ?? hostname
        return MDNSService(name: name, type: type, host: host, port: port)
    }

    static func ipv4(for hostname: String) async -> String? {
        let output = await capture(["-G", "v4", hostname], for: 3) { parseAddress($0) != nil }
        return parseAddress(output)
    }

    // MARK: - Parsing

    /// Lines look like ` 6:20:18.993  Add  2  15 local.  _adb-tls-connect._tcp.  adb-XYZ-abc`.
    static func parseBrowse(_ output: String, type: String) -> [String] {
        var names: [String] = []
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let typeIndex = fields.firstIndex(where: { $0.hasPrefix(type) }),
                  fields.contains("Add"),
                  typeIndex + 1 < fields.count else { continue }
            // Instance names may contain spaces.
            names.append(fields[(typeIndex + 1)...].joined(separator: " "))
        }
        return names
    }

    /// `… can be reached at Android.local.:39299 (interface 15)`.
    static func parseResolve(_ output: String) -> (host: String, port: Int)? {
        guard let range = output.range(of: #"can be reached at (\S+):(\d+)"#, options: .regularExpression) else {
            return nil
        }
        let target = output[range].dropFirst("can be reached at ".count)
        guard let colon = target.lastIndex(of: ":"),
              let port = Int(target[target.index(after: colon)...]) else { return nil }
        var host = String(target[..<colon])
        if host.hasSuffix(".") { host.removeLast() }
        return (host, port)
    }

    /// The first IPv4 address in `dns-sd -G v4` output.
    static func parseAddress(_ output: String) -> String? {
        for line in output.split(separator: "\n") where line.contains(" Add ") {
            for field in line.split(separator: " ") {
                let parts = field.split(separator: ".")
                if parts.count == 4, parts.allSatisfy({ UInt8($0) != nil }) {
                    return String(field)
                }
            }
        }
        return nil
    }

    // MARK: - Process

    /// dns-sd never exits on its own: run it for up to `seconds`, stopping
    /// early once `done` matches the output so far.
    static func capture(
        _ arguments: [String],
        for seconds: TimeInterval,
        until done: @Sendable (String) -> Bool = { _ in false }
    ) async -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("orbitslim-dnssd-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: url) else { return "" }
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: dnsSD)
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "" }

        let deadline = Date().addingTimeInterval(seconds)
        var output = ""
        while process.isRunning && Date() < deadline && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 150_000_000)
            output = (try? String(contentsOf: url, encoding: .utf8)) ?? output
            if done(output) { break }
        }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        return (try? String(contentsOf: url, encoding: .utf8)) ?? output
    }
}
