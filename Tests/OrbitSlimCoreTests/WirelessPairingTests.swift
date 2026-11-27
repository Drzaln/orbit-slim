import CoreImage
import Foundation
import Testing
@testable import OrbitSlimCore

@Suite struct WirelessPairingTests {
    @Test func qrPayloadMatchesAndroidStudioFormat() {
        let credentials = PairingCredentials(serviceName: "orbitslim-abc", password: "s3cret")
        #expect(credentials.qrPayload == "WIFI:T:ADB;S:orbitslim-abc;P:s3cret;;")
    }

    @Test func randomCredentialsAreUniqueAndSafe() {
        let a = PairingCredentials.random()
        let b = PairingCredentials.random()
        #expect(a != b)
        #expect(a.serviceName.hasPrefix("orbitslim-"))
        #expect(a.password.count == 12)
        // ';', ':', ',', '"' or '\' would need escaping in the WIFI: payload.
        let reserved = Set(";:,\"\\")
        #expect(!a.serviceName.contains(where: reserved.contains))
        #expect(!a.password.contains(where: reserved.contains))
    }

    @Test func parsesMDNSServices() {
        let output = """
        List of discovered mdns services
        adb-28131FDH2005XL-vWgJpq\t_adb-tls-connect._tcp\t192.168.1.20:37381
        orbitslim-k3m9x2pq\t_adb-tls-pairing._tcp.\t192.168.1.20:41234
        adb-ZY22-xyz\t_adb-tls-connect._tcp\t[fe80::1]:5555
        garbage line
        """
        let services = WirelessPairing.parseMDNSServices(output)
        #expect(services.count == 3)
        #expect(services[0].isConnect)
        #expect(services[0].address == "192.168.1.20:37381")
        #expect(services[1].isPairing)
        #expect(services[1].name == "orbitslim-k3m9x2pq")
        #expect(services[1].port == 41234)
        #expect(services[2].host == "fe80::1")
        #expect(services[2].address == "[fe80::1]:5555")
    }

    @Test func parsesGUIDFromPairOutput() {
        #expect(WirelessPairing.parseGUID("Successfully paired to 192.168.1.20:41234 [guid=adb-28131FDH2005XL-vWgJpq]")
            == "adb-28131FDH2005XL-vWgJpq")
        #expect(WirelessPairing.parseGUID("Successfully paired to 192.168.1.20:41234") == nil)
    }

    @Test func qrImageDecodesBackToPayload() throws {
        let payload = PairingCredentials.random().qrPayload
        let image = try #require(QRCode.cgImage(for: payload, scale: 8))
        let detector = try #require(CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        ))
        let features = detector.features(in: CIImage(cgImage: image)).compactMap { $0 as? CIQRCodeFeature }
        #expect(features.first?.messageString == payload)
    }

    @Test func matrixIsUprightWithFinderPatterns() throws {
        let matrix = try #require(QRCode.matrix(for: "WIFI:T:ADB;S:x;P:y;;"))
        let size = matrix.count
        // CoreImage adds a 1-module quiet zone; finder patterns sit just inside.
        func dark(_ row: Int, _ column: Int) -> Bool { matrix[row][column] }
        let q = 1
        #expect(dark(q, q))                       // top-left
        #expect(dark(q, size - 1 - q))            // top-right
        #expect(dark(size - 1 - q, q))            // bottom-left
        // Finder centre is dark, its separator ring light.
        #expect(dark(q + 3, q + 3))
        #expect(!dark(q + 1, q + 1))
        #expect(QRCode.terminalString(for: "x")?.contains("▀") == true)
    }
}

@Suite struct ScrcpyTests {
    @Test func wirelessGetsLowerBitrate() {
        #expect(ScrcpyService.arguments(serial: "192.168.1.20:5555", title: "Pixel 7", wireless: true)
            == ["--serial=192.168.1.20:5555", "--window-title=Pixel 7", "--video-bit-rate=4M", "--max-size=1280"])
        #expect(ScrcpyService.arguments(serial: "R58N", title: "Galaxy", wireless: false)
            == ["--serial=R58N", "--window-title=Galaxy"])
    }
}
