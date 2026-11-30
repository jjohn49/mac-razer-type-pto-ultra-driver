import os

/// Privacy-safe structured diagnostics for `protype-helper`.
/// Never logs keycodes, characters, profile names, or macro contents.
public enum HelperLog {
    public static let service = Logger(subsystem: "local.protypeultra.helper", category: "service")
    public static let lighting = Logger(subsystem: "local.protypeultra.helper", category: "lighting")
    public static let output = Logger(subsystem: "local.protypeultra.helper", category: "output")
}
