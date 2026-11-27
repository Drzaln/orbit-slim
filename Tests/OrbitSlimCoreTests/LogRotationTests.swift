import Foundation
import Testing
@testable import OrbitSlimCore

@Suite struct LogRotationTests {
    @Test func rotatesOnlyPastTheLimit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("app.log")
        let previous = dir.appendingPathComponent("app.log.1")

        try Data(count: 10).write(to: log)
        LogRotation.rotateIfNeeded(log, limit: 100)
        #expect(FileManager.default.fileExists(atPath: log.path))
        #expect(!FileManager.default.fileExists(atPath: previous.path))

        try Data(count: 200).write(to: log)
        try Data(count: 5).write(to: previous)
        LogRotation.rotateIfNeeded(log, limit: 100)
        #expect(!FileManager.default.fileExists(atPath: log.path))
        let rotated = try FileManager.default.attributesOfItem(atPath: previous.path)[.size] as? UInt64
        #expect(rotated == 200)
    }
}
