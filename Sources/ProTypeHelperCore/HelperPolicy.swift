import Darwin
import Foundation
import KeyboardCore
import KeyboardHID

/// Pure authorization and console-user resolution rules for the root helper.
public enum HelperPolicy {
    /// Resolves the active interactive console user UID, or `nil` at the login window.
    public static func resolveConsoleUID(user: String?, uid: uid_t) -> uid_t? {
        guard let user, !user.isEmpty, user != "loginwindow", uid >= 501 else { return nil }
        return uid
    }

    /// Whether a client socket may remain open after handling a request.
    public static func shouldKeepConnectionOpen(
        role: PeerIdentity.Role?,
        uid: uid_t,
        consoleUID: uid_t?
    ) -> Bool {
        role != nil && consoleUID == uid
    }

    /// Authorizes a request and normalizes any CLI-controlled fields.
    public static func authorize(
        _ request: HelperRequest,
        uid: uid_t,
        consoleUID: uid_t?,
        role: PeerIdentity.Role?,
        allowCLIConfiguration: Bool
    ) throws -> HelperRequest {
        if request.kind == .status { return request }
        guard consoleUID == uid else {
            throw RazerError.unavailable("Only the logged-in user can control the helper")
        }
        guard let role else {
            throw RazerError.unavailable("Use the signed Pro Type Ultra app or CLI to control the helper")
        }
        var request = request
        switch request.kind {
        case .status:
            return request
        case .hardware:
            guard let packet = request.packet, ProxyPolicy.permits(packet) else {
                throw RazerError.unavailable("That keyboard command is not forwarded by the helper")
            }
            return request
        case .session:
            guard role == .app else {
                throw RazerError.unavailable("Only the Pro Type Ultra app can open a session or record input")
            }
            return request
        case .configure:
            if role == .cli {
                guard allowCLIConfiguration else {
                    throw RazerError.unavailable("CLI configuration is off. Turn on Allow CLI configuration in Pro Type Ultra → Setup → This app.")
                }
                // Only the app can change the opt-in, including when a CLI sends an older settings file.
                request.configuration?.settings.allowCLIConfiguration = true
            }
            return request
        }
    }
}
