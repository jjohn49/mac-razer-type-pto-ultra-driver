import Foundation

/// Modifier flags normalized from platform keyboard events.
public struct ShortcutModifiers: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let control = ShortcutModifiers(rawValue: 1 << 0)
    public static let shift = ShortcutModifiers(rawValue: 1 << 1)
    public static let option = ShortcutModifiers(rawValue: 1 << 2)
    public static let command = ShortcutModifiers(rawValue: 1 << 3)
}

public enum ShortcutCaptureResult: Equatable, Sendable {
    case pending
    case captured([Key])
    case unsupportedKey
}

/// Pure state machine for recording a single key or modifier chord from macOS virtual key codes.
public struct ShortcutRecorder: Sendable {
    private var heldModifiers = Set<Key>()
    private var recordedModifiers = Set<Key>()

    public init() {}

    public mutating func reset() {
        heldModifiers.removeAll()
        recordedModifiers.removeAll()
    }

    public mutating func handleFlagsChanged(keyCode: UInt16, modifiers: ShortcutModifiers) -> ShortcutCaptureResult {
        if keyCode == 57 {
            reset()
            return .captured([Key(57)])
        }
        guard let modifier = Self.modifiers.first(where: { $0.code == keyCode }) else {
            return .pending
        }
        if !modifiers.contains(modifier.flag) {
            heldModifiers.subtract(Self.modifiers.filter { $0.flag == modifier.flag }.map(\.key))
        } else if !heldModifiers.insert(modifier.key).inserted {
            heldModifiers.remove(modifier.key)
        } else {
            recordedModifiers.insert(modifier.key)
        }
        if heldModifiers.isEmpty, !recordedModifiers.isEmpty {
            let captured = Self.sorted(recordedModifiers)
            reset()
            return .captured(captured)
        }
        return .pending
    }

    public mutating func handleKeyDown(keyCode: UInt16, modifiers: ShortcutModifiers) -> ShortcutCaptureResult {
        guard let usage = Self.virtualKeys[keyCode] else {
            reset()
            return .unsupportedKey
        }
        var active = heldModifiers
        for item in Self.modifiers where modifiers.contains(item.flag) {
            if !Self.modifiers.contains(where: { $0.flag == item.flag && active.contains($0.key) }) {
                active.insert(item.key)
            }
        }
        let captured = Self.sorted(active) + [Key(usage)]
        reset()
        return .captured(captured)
    }

    private static func sorted(_ modifiers: Set<Key>) -> [Key] {
        modifiers.sorted { $0.usage < $1.usage }
    }

    public static let modifiers: [(code: UInt16, flag: ShortcutModifiers, key: Key)] = [
        (59, .control, Key(224)), (56, .shift, Key(225)), (58, .option, Key(226)), (55, .command, Key(227)),
        (62, .control, Key(228)), (60, .shift, Key(229)), (61, .option, Key(230)), (54, .command, Key(231))
    ]

    // macOS ANSI virtual key codes mapped to keyboard-page HID usages.
    public static let virtualKeys: [UInt16: UInt32] = [
        0: 4, 1: 22, 2: 7, 3: 9, 4: 11, 5: 10, 6: 29, 7: 27, 8: 6, 9: 25, 10: 100, 11: 5,
        12: 20, 13: 26, 14: 8, 15: 21, 16: 28, 17: 23, 18: 30, 19: 31, 20: 32, 21: 33, 22: 35, 23: 34,
        24: 46, 25: 38, 26: 36, 27: 45, 28: 37, 29: 39, 30: 48, 31: 18, 32: 24, 33: 47, 34: 12,
        35: 19, 36: 40, 37: 15, 38: 13, 39: 52, 40: 14, 41: 51, 42: 49, 43: 54, 44: 56, 45: 17,
        46: 16, 47: 55, 48: 43, 49: 44, 50: 53, 51: 42, 53: 41,
        64: 108, 65: 99, 67: 85, 69: 87, 71: 83, 75: 84, 76: 88, 78: 86, 79: 109, 80: 110,
        82: 98, 83: 89, 84: 90, 85: 91, 86: 92, 87: 93, 88: 94, 89: 95, 90: 111, 91: 96, 92: 97,
        96: 62, 97: 63, 98: 64, 99: 60, 100: 65, 101: 66, 103: 68, 105: 104, 106: 107, 107: 105,
        109: 67, 111: 69, 113: 106, 114: 73, 115: 74, 116: 75, 117: 76, 118: 61, 119: 77, 120: 59,
        121: 78, 122: 58, 123: 80, 124: 79, 125: 81, 126: 82
    ]
}
