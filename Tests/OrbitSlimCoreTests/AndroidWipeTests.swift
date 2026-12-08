import Foundation
import Testing
@testable import OrbitSlimCore

@Suite struct AndroidWipeTests {
    @Test func wipesUserDataAndSnapshots() throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("orbit-slim-wipe-\(UUID().uuidString).avd")
        defer { try? fileManager.removeItem(at: directory) }

        let wiped = [
            "userdata-qemu.img",
            "userdata-qemu.img.qcow2",
            "cache.img",
            "cache.img.qcow2",
            "sdcard.img",
            "sdcard.img.qcow2",
            "bootcompleted.ini",
            "read-snapshot.txt",
        ]
        let kept = [
            "config.ini",
            "encryptionkey.img",
            "system.img.qcow2",
        ]

        try fileManager.createDirectory(
            at: directory.appendingPathComponent("snapshots/default_boot"),
            withIntermediateDirectories: true
        )
        for name in wiped + kept {
            try Data("x".utf8).write(to: directory.appendingPathComponent(name))
        }

        try AndroidService.wipeData(inAVDDirectory: directory)

        for name in wiped {
            #expect(!fileManager.fileExists(atPath: directory.appendingPathComponent(name).path))
        }
        for name in kept {
            #expect(fileManager.fileExists(atPath: directory.appendingPathComponent(name).path))
        }
        #expect(!fileManager.fileExists(atPath: directory.appendingPathComponent("snapshots").path))
    }
}
