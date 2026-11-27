import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// A service from `adb mdns services`.
public struct MDNSService: Equatable, Sendable {
    public let name: String
    public let type: String
    public let host: String
    public let port: Int

    public var address: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    public var isPairing: Bool { type.hasPrefix("_adb-tls-pairing._tcp") }
    public var isConnect: Bool { type.hasPrefix("_adb-tls-connect._tcp") }
}

/// What the QR code carries: Android Studio's `WIFI:T:ADB;S:<name>;P:<password>;;`.
/// The phone scans it, then advertises `_adb-tls-pairing._tcp` under `name`.
public struct PairingCredentials: Equatable, Sendable {
    public let serviceName: String
    public let password: String

    public init(serviceName: String, password: String) {
        self.serviceName = serviceName
        self.password = password
    }

    public static func random() -> PairingCredentials {
        let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
        func token(_ length: Int) -> String {
            String((0..<length).map { _ in alphabet.randomElement()! })
        }
        return PairingCredentials(serviceName: "orbitslim-\(token(8))", password: token(12))
    }

    public var qrPayload: String {
        "WIFI:T:ADB;S:\(serviceName);P:\(password);;"
    }
}

public enum PairingProgress: Equatable, Sendable {
    case waitingForScan
    case pairing(address: String)
    case connecting
}

public enum WirelessPairing {
    // MARK: - mDNS

    /// adb prints `name\ttype\thost:port`, one service per line.
    static func parseMDNSServices(_ output: String) -> [MDNSService] {
        output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n")
            .compactMap { raw -> MDNSService? in
                let fields = raw
                    .split(whereSeparator: { $0 == "\t" || $0 == " " })
                    .map(String.init)
                guard fields.count >= 3,
                      fields[1].hasPrefix("_adb"),
                      let colon = fields[2].lastIndex(of: ":"),
                      let port = Int(fields[2][fields[2].index(after: colon)...]) else {
                    return nil
                }
                var host = String(fields[2][..<colon])
                if host.hasPrefix("["), host.hasSuffix("]") {
                    host = String(host.dropFirst().dropLast())
                }
                return MDNSService(name: fields[0], type: fields[1], host: host, port: port)
            }
    }

    static let pairingType = "_adb-tls-pairing._tcp"
    static let connectType = "_adb-tls-connect._tcp"

    /// Services seen by adb and by macOS Bonjour, merged by name and type.
    /// adb's own mDNS client misses phones on some Macs (VPNs such as
    /// Tailscale are a common trigger), so Bonjour is always consulted too.
    public static func services(type: String? = nil) async -> [MDNSService] {
        async let fromADB = adbServices()
        let bonjourTypes = type.map { [$0] } ?? [pairingType, connectType]
        var merged = await fromADB.filter { service in type.map { service.type.hasPrefix($0) } ?? true }
        for bonjourType in bonjourTypes {
            for service in await Bonjour.services(type: bonjourType)
            where !merged.contains(where: { $0.name == service.name && $0.type.hasPrefix(bonjourType) }) {
                merged.append(service)
            }
        }
        return merged
    }

    static func adbServices() async -> [MDNSService] {
        guard let adb = AndroidService.adbPath,
              let result = try? await Shell.run(adb, ["mdns", "services"], timeout: 10),
              result.succeeded else {
            return []
        }
        return parseMDNSServices(result.stdout)
    }

    // MARK: - Pairing

    /// `adb pair` exits 0 on some failures, so the output is the source of truth.
    /// Returns the device's mDNS guid (`adb-<serial>-<suffix>`) when adb reports one.
    @discardableResult
    public static func pair(address: String, code: String) async throws -> String? {
        guard let adb = AndroidService.adbPath else { throw ShellError.toolNotFound("adb") }
        let result = try await Shell.run(adb, ["pair", address, code], timeout: 45)
        let output = result.combined.trimmingCharacters(in: .whitespacesAndNewlines)
        guard output.localizedCaseInsensitiveContains("Successfully paired") else {
            throw ShellError.commandFailed(
                command: "adb pair \(address)",
                status: result.status,
                message: friendlyPairError(output, address: address)
            )
        }
        return parseGUID(output)
    }

    static func friendlyPairError(_ output: String, address: String) -> String {
        let lower = output.lowercased()
        if lower.contains("wrong password") {
            return "Wrong pairing code. Codes expire when the dialog on the phone closes; open it again and use the new code."
        }
        if lower.contains("protocol fault") || lower.contains("connection refused")
            || lower.contains("unable to connect") || lower.contains("failed to connect") {
            return "Could not reach \(address). Use the IP address & port from the pairing dialog (it differs from the Wireless debugging port), and keep that dialog open."
        }
        return output.isEmpty ? "Pairing failed." : output
    }

    static func parseGUID(_ output: String) -> String? {
        guard let range = output.range(of: #"guid=([^\]\s]+)"#, options: .regularExpression) else {
            return nil
        }
        return String(output[range].dropFirst("guid=".count))
    }

    /// The QR flow: wait for the phone to advertise our service name, pair with
    /// the embedded password, then wait for adb's auto-connect (or connect
    /// ourselves). Returns the adb serial of the connected device.
    public static func pairWithQR(
        _ credentials: PairingCredentials,
        timeout: TimeInterval = 120,
        progress: @escaping @Sendable (PairingProgress) async -> Void = { _ in }
    ) async throws -> String {
        await progress(.waitingForScan)
        let deadline = Date().addingTimeInterval(timeout)
        var service: MDNSService?
        while service == nil {
            try Task.checkCancellation()
            service = await services(type: pairingType).first { $0.name == credentials.serviceName }
            if service == nil {
                guard Date() < deadline else {
                    throw ShellError.commandFailed(
                        command: "adb pair",
                        status: -1,
                        message: "No phone answered the QR code. QR pairing needs the phone and this Mac on the same Wi-Fi (a VPN like Tailscale alone is not enough), on a network that allows device discovery. Otherwise use a pairing code."
                    )
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        guard let service else { throw CancellationError() }

        await progress(.pairing(address: service.address))
        let guid = try await pair(address: service.address, code: credentials.password)

        await progress(.connecting)
        return try await waitForConnection(host: service.host, guid: guid)
    }

    /// The pairing-code flow, with the address and code shown on the phone.
    public static func pairWithCode(
        address: String,
        code: String,
        progress: @escaping @Sendable (PairingProgress) async -> Void = { _ in }
    ) async throws -> String {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        await progress(.pairing(address: trimmed))
        let guid = try await pair(address: trimmed, code: code.filter(\.isNumber))
        await progress(.connecting)
        let host = trimmed.lastIndex(of: ":").map { String(trimmed[..<$0]) } ?? trimmed
        return try await waitForConnection(
            host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
            guid: guid
        )
    }

    /// The pairing port differs from the debugging port, so after pairing we
    /// look for the phone's `_adb-tls-connect._tcp` service. adb usually
    /// connects to it on its own within a few seconds.
    static func waitForConnection(host: String, guid: String?, timeout: TimeInterval = 30) async throws -> String {
        guard let adb = AndroidService.adbPath else { throw ShellError.toolNotFound("adb") }
        let deadline = Date().addingTimeInterval(timeout)
        var hosts: Set<String> = [host]
        var attemptedConnect = false

        while Date() < deadline {
            try Task.checkCancellation()
            if let result = try? await Shell.run(adb, ["devices", "-l"], timeout: 15) {
                let match = AndroidService.parseDeviceList(result.stdout).first { line in
                    guard line.state == "device" else { return false }
                    if let guid, line.serial.hasPrefix(guid) { return true }
                    return hosts.contains { line.serial.hasPrefix($0 + ":") || line.serial.hasPrefix("[\($0)]:") }
                }
                if let match { return match.serial }
            }

            // adb's auto-connect relies on its own mDNS, which may see nothing.
            if !attemptedConnect,
               let connect = await services(type: connectType).first(where: { service in
                   service.host == host || (guid.map { service.name == $0 } ?? false)
               }) {
                attemptedConnect = true
                hosts.insert(connect.host)
                _ = try? await AndroidService.connect(address: connect.address)
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }

        throw ShellError.commandFailed(
            command: "adb connect",
            status: -1,
            message: "Paired, but the phone did not connect. Keep Wireless debugging on; it should appear within a minute, or reconnect it from Wireless debugging on the phone."
        )
    }
}

// MARK: - QR rendering

public enum QRCode {
    /// Module matrix (true = dark), including CoreImage's quiet zone.
    public static func matrix(for text: String) -> [[Bool]]? {
        guard let image = cgImage(for: text, scale: 1) else { return nil }
        let width = image.width
        let height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (0..<height).map { row in
            (0..<width).map { column in pixels[row * width + column] < 128 }
        }
    }

    /// A crisp, unsmoothed QR image; `scale` is pixels per module.
    public static func cgImage(for text: String, scale: CGFloat = 10) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale)) else {
            return nil
        }
        return CIContext(options: [.useSoftwareRenderer: true])
            .createCGImage(output, from: output.extent)
    }

    /// Two modules per character using half blocks. Colors are forced to
    /// black-on-white so the code scans in dark terminal themes too.
    public static func terminalString(for text: String) -> String? {
        guard let matrix = matrix(for: text) else { return nil }
        let white = "\u{1B}[47m\u{1B}[30m"
        let reset = "\u{1B}[0m"
        var lines: [String] = []
        for row in stride(from: 0, to: matrix.count, by: 2) {
            var line = white
            for column in matrix[row].indices {
                let top = matrix[row][column]
                let bottom = row + 1 < matrix.count ? matrix[row + 1][column] : false
                switch (top, bottom) {
                case (true, true): line += "█"
                case (true, false): line += "▀"
                case (false, true): line += "▄"
                case (false, false): line += " "
                }
            }
            lines.append(line + reset)
        }
        return lines.joined(separator: "\n")
    }
}
