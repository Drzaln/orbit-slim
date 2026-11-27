import Foundation
import Testing
@testable import OrbitSlimCore

@Suite struct DevicectlParsingTests {
    /// Shape taken from `xcrun devicectl list devices --json-output` (jsonVersion 5).
    private func entry(
        reality: String = "physical",
        transport: String?,
        tunnel: String,
        pairing: String = "paired",
        developerMode: String = "enabled"
    ) -> [String: Any] {
        var connection: [String: Any] = ["pairingState": pairing, "tunnelState": tunnel]
        if let transport { connection["transportType"] = transport }
        return [
            "identifier": "7664EA9B-59A8-53A7-A807-41D7575E5597",
            "connectionProperties": connection,
            "deviceProperties": [
                "name": "The phone",
                "osVersionNumber": "27.2",
                "developerModeStatus": developerMode,
            ],
            "hardwareProperties": [
                "marketingName": "iPhone 11",
                "platform": "iOS",
                "reality": reality,
                "udid": "00008030-00014C1C3468C02E",
            ],
        ]
    }

    @Test func wiredDeviceIsReadyOverUSB() throws {
        let device = try #require(DevicectlService.parse(entry(transport: "wired", tunnel: "disconnected")))
        #expect(device.identifier == "00008030-00014C1C3468C02E")
        #expect(device.name == "The phone")
        #expect(device.model == "iPhone 11")
        #expect(device.osVersion == "iOS 27.2")
        #expect(device.connection == .usb)
        #expect(device.isReady)
        #expect(device.id == "ios:00008030-00014C1C3468C02E")
    }

    @Test func networkDeviceIsWiFi() throws {
        let device = try #require(DevicectlService.parse(entry(transport: "localNetwork", tunnel: "connected")))
        #expect(device.connection == .network)
        #expect(device.isReady)
    }

    @Test func pairedButAbsentDeviceIsHidden() {
        // Exactly what an unplugged, paired iPhone reports.
        #expect(DevicectlService.parse(entry(transport: nil, tunnel: "unavailable")) == nil)
        #expect(DevicectlService.parse(entry(transport: "localNetwork", tunnel: "unavailable")) == nil)
    }

    @Test func simulatorsAreIgnored() {
        #expect(DevicectlService.parse(entry(reality: "simulated", transport: "sameMachine", tunnel: "disconnected")) == nil)
    }

    @Test func developerModeOffIsShownButNotReady() throws {
        let device = try #require(DevicectlService.parse(entry(transport: "wired", tunnel: "disconnected", developerMode: "disabled")))
        #expect(device.state == .unavailable("Developer Mode is off"))
    }

    @Test func untrustedDeviceIsNotReady() throws {
        let device = try #require(DevicectlService.parse(entry(transport: "wired", tunnel: "disconnected", pairing: "unpaired")))
        #expect(!device.isReady)
    }
}

@Suite struct ADBParsingTests {
    private let sample = """
    List of devices attached
    emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:1
    R58N12ABCDE            device usb:1-1 product:o1sxeea model:SM_G991B device:o1s transport_id:2
    192.168.1.20:5555      device product:panther model:Pixel_7 device:panther transport_id:3
    adb-28131FDH2005XL-vWgJpq._adb-tls-connect._tcp device product:husky model:Pixel_8_Pro device:husky transport_id:4
    0123456789ABCDEF       unauthorized usb:1-2 transport_id:5
    ZY22ABCDEF             no permissions (user in plugdev group); see [http://developer.android.com/tools/device.html] usb:1-3 transport_id:6
    192.168.1.30:5555      offline transport_id:7

    """

    @Test func parsesAllLines() {
        let lines = AndroidService.parseDeviceList(sample)
        #expect(lines.map(\.serial) == [
            "emulator-5554",
            "R58N12ABCDE",
            "192.168.1.20:5555",
            "adb-28131FDH2005XL-vWgJpq._adb-tls-connect._tcp",
            "0123456789ABCDEF",
            "ZY22ABCDEF",
            "192.168.1.30:5555",
        ])
        #expect(lines[1].state == "device")
        #expect(lines[1].fields["model"] == "SM_G991B")
        #expect(lines[1].fields["usb"] == "1-1")
        #expect(lines[4].state == "unauthorized")
        #expect(lines[5].state.hasPrefix("no permissions"))
        #expect(lines[6].state == "offline")
    }

    @Test func ignoresDaemonBanner() {
        let output = """
        * daemon not running; starting now at tcp:5037
        * daemon started successfully
        List of devices attached
        R58N12ABCDE device usb:1-1 model:SM_G991B

        """
        #expect(AndroidService.parseDeviceList(output).map(\.serial) == ["R58N12ABCDE"])
    }

    @Test func classifiesConnection() {
        let lines = AndroidService.parseDeviceList(sample)
        let kinds = lines.map(AndroidService.connection(for:))
        #expect(kinds[1] == .usb)
        #expect(kinds[2] == .network)
        #expect(kinds[3] == .network)
        #expect(kinds[4] == .usb)
        #expect(kinds[6] == .network)
    }

    @Test func emulatorSerialsAreExcluded() {
        #expect(AndroidService.isEmulatorSerial("emulator-5554"))
        #expect(!AndroidService.isEmulatorSerial("R58N12ABCDE"))
        #expect(!AndroidService.isEmulatorSerial("192.168.1.20:5555"))
    }
}
