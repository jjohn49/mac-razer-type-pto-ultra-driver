import XCTest
@testable import KeyboardCore
@testable import KeyboardHID
@testable import ProTypeHelperCore

final class HelperPolicyTests: XCTestCase {
    func testResolveConsoleUIDRejectsLoginWindowEmptyAndSystemUsers() {
        XCTAssertNil(HelperPolicy.resolveConsoleUID(user: nil, uid: 0))
        XCTAssertNil(HelperPolicy.resolveConsoleUID(user: "", uid: 501))
        XCTAssertNil(HelperPolicy.resolveConsoleUID(user: "loginwindow", uid: 0))
        XCTAssertNil(HelperPolicy.resolveConsoleUID(user: "loginwindow", uid: 501))
        XCTAssertNil(HelperPolicy.resolveConsoleUID(user: "root", uid: 0))
        XCTAssertNil(HelperPolicy.resolveConsoleUID(user: "_spotlight", uid: 89))
        XCTAssertNil(HelperPolicy.resolveConsoleUID(user: "legacy", uid: 500))
        XCTAssertEqual(HelperPolicy.resolveConsoleUID(user: "hugh", uid: 501), 501)
    }

    func testStatusAllowedForAnyPeerEvenAtLoginWindow() throws {
        let reply = try HelperPolicy.authorize(.status, uid: 502, consoleUID: nil, role: nil, allowCLIConfiguration: false)
        XCTAssertEqual(reply.kind, .status)
        XCTAssertFalse(HelperPolicy.shouldKeepConnectionOpen(role: nil, uid: 502, consoleUID: nil))
        XCTAssertFalse(HelperPolicy.shouldKeepConnectionOpen(role: .app, uid: 501, consoleUID: nil))
        XCTAssertFalse(HelperPolicy.shouldKeepConnectionOpen(role: .app, uid: 502, consoleUID: 501))
        XCTAssertTrue(HelperPolicy.shouldKeepConnectionOpen(role: .app, uid: 501, consoleUID: 501))
    }

    func testSessionRestrictedStrictlyToConsoleUserApp() throws {
        let session = HelperRequest.session(frontmostApplication: "com.apple.Terminal", recording: true)
        XCTAssertNoThrow(try HelperPolicy.authorize(session, uid: 501, consoleUID: 501, role: .app, allowCLIConfiguration: false))
        XCTAssertThrowsError(try HelperPolicy.authorize(session, uid: 501, consoleUID: 501, role: .cli, allowCLIConfiguration: true))
        XCTAssertThrowsError(try HelperPolicy.authorize(session, uid: 501, consoleUID: 501, role: nil, allowCLIConfiguration: true))
        XCTAssertThrowsError(try HelperPolicy.authorize(session, uid: 502, consoleUID: 501, role: .app, allowCLIConfiguration: true))
        XCTAssertThrowsError(try HelperPolicy.authorize(session, uid: 0, consoleUID: nil, role: .app, allowCLIConfiguration: true))
    }

    func testConfigureRequiresOptInForCLIAndPreservesOptInFlag() throws {
        var settings = Settings()
        settings.allowCLIConfiguration = false
        let request = HelperRequest.configure(HelperConfiguration(enabled: true, deviceID: nil, settings: settings))

        // App can always configure regardless of CLI opt-in.
        let fromApp = try HelperPolicy.authorize(request, uid: 501, consoleUID: 501, role: .app, allowCLIConfiguration: false)
        XCTAssertEqual(fromApp.configuration?.settings.allowCLIConfiguration, false)

        // CLI is refused when opt-in is disabled.
        XCTAssertThrowsError(try HelperPolicy.authorize(request, uid: 501, consoleUID: 501, role: .cli, allowCLIConfiguration: false))

        // CLI is permitted when opt-in is enabled, and cannot accidentally turn off opt-in via an older file.
        let fromCLI = try HelperPolicy.authorize(request, uid: 501, consoleUID: 501, role: .cli, allowCLIConfiguration: true)
        XCTAssertEqual(fromCLI.configuration?.settings.allowCLIConfiguration, true)
    }

    func testHardwareEnforcesConsoleUserRoleAndProxyPolicy() throws {
        let allowed = HelperRequest.hardware(try RazerCommand.firmware.packet(transaction: 0x1F))
        let forbidden = HelperRequest.hardware(try RazerCommand(0x00, 0x04, [3, 0]).packet(transaction: 0x1F))

        XCTAssertNoThrow(try HelperPolicy.authorize(allowed, uid: 501, consoleUID: 501, role: .app, allowCLIConfiguration: false))
        XCTAssertNoThrow(try HelperPolicy.authorize(allowed, uid: 501, consoleUID: 501, role: .cli, allowCLIConfiguration: false))
        XCTAssertThrowsError(try HelperPolicy.authorize(allowed, uid: 501, consoleUID: 501, role: nil, allowCLIConfiguration: false))
        XCTAssertThrowsError(try HelperPolicy.authorize(allowed, uid: 502, consoleUID: 501, role: .cli, allowCLIConfiguration: false))
        XCTAssertThrowsError(try HelperPolicy.authorize(forbidden, uid: 501, consoleUID: 501, role: .app, allowCLIConfiguration: false))
    }
}
