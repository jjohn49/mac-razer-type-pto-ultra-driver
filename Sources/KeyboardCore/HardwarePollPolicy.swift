import Foundation

public enum HardwarePollKind: Equatable, Sendable {
    case none
    case batteryOnly
    case full
}

/// Decides when the menu-bar app should query hardware status over USB/2.4 GHz.
/// Periodic polls stay lightweight (battery + charging only), run less often on the
/// 2.4 GHz receiver, and wait for a short pause in typing so control transfers do not
/// compete with keystrokes on the wireless link.
public enum HardwarePollPolicy {
    public static let wiredInterval: Double = 300
    public static let wirelessInterval: Double = 600
    public static let minimumIdleSeconds: Double = 5

    public static func nextPoll(
        now: Double,
        lastAttempt: Double?,
        hasSnapshot: Bool,
        wireless: Bool,
        idleSeconds: Double,
        busy: Bool,
        force: Bool
    ) -> HardwarePollKind {
        guard !busy else { return .none }
        if force { return .full }
        guard let lastAttempt else { return .full }
        let interval = wireless ? wirelessInterval : wiredInterval
        guard now - lastAttempt >= interval else { return .none }
        guard idleSeconds >= minimumIdleSeconds else { return .none }
        return hasSnapshot ? .batteryOnly : .full
    }
}
