import Foundation
import CryptoKit
import Darwin
import Security

/// Authorizes the process identified by the Unix socket's kernel audit token.
public enum PeerIdentity {
    public enum Role: String, CaseIterable, Sendable {
        case app = "local.protypeultra.app"
        case cli = "local.protypeultra.cli"
        case output = "local.protypeultra.output"
    }

    private enum SigningIdentity {
        case team(String)
        case certificate(Data)
        case adHoc
        case unavailable
    }

    private static let identity: SigningIdentity = {
        var code: SecCode?
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any] else { return .unavailable }
        if let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String {
            return .team(team)
        }
        if let certificates = dictionary[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leaf = certificates.first {
            return .certificate(SecCertificateCopyData(leaf) as Data)
        }
        let flags = dictionary[kSecCodeInfoFlags as String] as? UInt32 ?? 0
        return flags & SecCodeSignatureFlags.adhoc.rawValue != 0 ? .adHoc : .unavailable
    }()

    /// Ad-hoc builds can distinguish identifiers but those identifiers are not authenticated.
    public static var enforced: Bool {
        if case .adHoc = identity { return false }
        return true
    }

    static func requirement(team: String, identifier: String) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and (identifier \"\(identifier)\")"
    }

    static func requirement(leafCertificate: Data, identifier: String) -> String {
        let hash = Insecure.SHA1.hash(data: leafCertificate).map { String(format: "%02x", $0) }.joined()
        return "certificate leaf = H\"\(hash)\" and (identifier \"\(identifier)\")"
    }

    private static func signingRequirement(identifier: String) -> SecRequirement? {
        let source: String
        switch identity {
        case .team(let team): source = requirement(team: team, identifier: identifier)
        case .certificate(let certificate): source = requirement(leafCertificate: certificate, identifier: identifier)
        case .adHoc: source = "identifier \"\(identifier)\""
        case .unavailable: return nil
        }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(source as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    private static let controllers: [(Role, SecRequirement)] = [Role.app, .cli].compactMap { role in
        signingRequirement(identifier: role.rawValue).map { (role, $0) }
    }

    public static func role(fd: Int32) -> Role? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout<audit_token_t>.size else { return nil }
        let data = withUnsafeBytes(of: &token) { Data($0) }
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: data] as CFDictionary, [], &code) == errSecSuccess,
              let code else { return nil }
        return controllers.first { SecCodeCheckValidity(code, [], $0.1) == errSecSuccess }?.0
    }

    public static func verifyStaticBinary(at url: URL, identifier: String) -> Bool {
        guard url.isFileURL else { return false }
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        guard enforced else { return true }
        guard let requirement = signingRequirement(identifier: identifier) else { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }
}
