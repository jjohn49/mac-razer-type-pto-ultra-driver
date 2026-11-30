import Darwin
import Foundation
import XCTest
@testable import KeyboardCore
@testable import ProTypeHelperCore

final class ConfigurationStoreTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("protype-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testSaveAndLoadCreatesPrivateDirectoryAndFile() throws {
        let root = try makeTempRoot()
        let dir = root.appendingPathComponent("ProTypeUltra")
        var settings = Settings()
        settings.remappingEnabled = true
        settings.allowCLIConfiguration = true
        let expected = HelperConfiguration(enabled: true, deviceID: "631:USB:1", settings: settings)

        try ConfigurationStore.save(expected, to: dir, requiredOwner: getuid())

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        XCTAssertEqual(dirAttrs[.posixPermissions] as? Int, 0o700)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: ConfigurationStore.url(in: dir).path)
        XCTAssertEqual(fileAttrs[.posixPermissions] as? Int, 0o600)

        let loaded = ConfigurationStore.load(from: dir, requiredOwner: getuid())
        XCTAssertEqual(loaded, expected)
    }

    func testTightensLegacy0755DirectoryTo0700() throws {
        let root = try makeTempRoot()
        let dir = root.appendingPathComponent("ProTypeUltra")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let config = HelperConfiguration(enabled: true, deviceID: nil, settings: Settings())

        try ConfigurationStore.save(config, to: dir, requiredOwner: getuid())

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        XCTAssertEqual(dirAttrs[.posixPermissions] as? Int, 0o700)
    }

    func testRejectsGroupOrWorldWritableDirectoryAndSymlinks() throws {
        let root = try makeTempRoot()
        let writableDir = root.appendingPathComponent("Writable")
        try FileManager.default.createDirectory(at: writableDir, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(writableDir.path, 0o777), 0)
        let config = HelperConfiguration(enabled: true, deviceID: nil, settings: Settings())
        XCTAssertThrowsError(try ConfigurationStore.save(config, to: writableDir, requiredOwner: getuid()))

        // Symlinked directory must be rejected.
        let realDir = root.appendingPathComponent("Real")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let linkDir = root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        XCTAssertThrowsError(try ConfigurationStore.save(config, to: linkDir, requiredOwner: getuid()))

        // Symlinked configuration.json must not be loaded.
        let external = root.appendingPathComponent("external.json")
        try JSONEncoder().encode(config).write(to: external)
        try FileManager.default.createSymbolicLink(at: ConfigurationStore.url(in: realDir), withDestinationURL: external)
        let loaded = ConfigurationStore.load(from: realDir, requiredOwner: getuid())
        XCTAssertFalse(loaded.enabled)
    }

    func testRejectsWrongOwner() throws {
        let root = try makeTempRoot()
        let dir = root.appendingPathComponent("ProTypeUltra")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let config = HelperConfiguration(enabled: true, deviceID: nil, settings: Settings())
        let wrongOwner: uid_t = getuid() == 0 ? 501 : 0
        XCTAssertThrowsError(try ConfigurationStore.save(config, to: dir, requiredOwner: wrongOwner))
        XCTAssertFalse(ConfigurationStore.load(from: dir, requiredOwner: wrongOwner).enabled)
    }
}
