import Foundation
import Security
import XCTest
@testable import KeyboardHID

final class PeerIdentityTests: XCTestCase {
    func testEachRoleHasItsOwnIdentifierAndTeamRequirement() {
        XCTAssertEqual(PeerIdentity.Role.allCases.map(\.rawValue),
                       ["local.protypeultra.app", "local.protypeultra.cli", "local.protypeultra.output"])
        for role in PeerIdentity.Role.allCases {
            let source = PeerIdentity.requirement(team: "ABCDE12345", identifier: role.rawValue)
            XCTAssertEqual(source, "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\" and (identifier \"\(role.rawValue)\")")
            assertValidRequirement(source)
        }
    }

    func testSelfSignedRequirementUsesExactLeafSHA1AndIdentifier() {
        let source = PeerIdentity.requirement(leafCertificate: Data("abc".utf8), identifier: PeerIdentity.Role.app.rawValue)
        XCTAssertEqual(source, "certificate leaf = H\"a9993e364706816aba3e25717850c26c9cd0d89d\" and (identifier \"local.protypeultra.app\")")
        assertValidRequirement(source)
    }

    func testUntrustedSocketIsRejected() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { fds.forEach { close($0) } }
        XCTAssertNil(PeerIdentity.role(fd: fds[1]))
    }

    func testStaticVerificationRejectsDirectoriesAndSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let link = directory.appendingPathComponent("output")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/bin/echo"))
        XCTAssertFalse(PeerIdentity.verifyStaticBinary(at: link, identifier: PeerIdentity.Role.output.rawValue))
        XCTAssertFalse(PeerIdentity.verifyStaticBinary(at: directory, identifier: PeerIdentity.Role.output.rawValue))
        XCTAssertFalse(PeerIdentity.verifyStaticBinary(at: directory.appendingPathComponent("missing"), identifier: PeerIdentity.Role.output.rawValue))
    }

    private func assertValidRequirement(_ source: String, file: StaticString = #filePath, line: UInt = #line) {
        var requirement: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(source as CFString, [], &requirement), errSecSuccess, file: file, line: line)
        XCTAssertNotNil(requirement, file: file, line: line)
    }
}
