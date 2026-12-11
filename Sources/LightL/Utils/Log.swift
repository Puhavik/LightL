import os

/// Unified logging (Console.app, `log show --predicate 'subsystem == "com.puhavik.LightL"'`).
/// Never log selected text, translations or the API key.
enum Log {
    private static let subsystem = "com.puhavik.LightL"

    static let app = Logger(subsystem: subsystem, category: "app")
    static let hotkeys = Logger(subsystem: subsystem, category: "hotkeys")
    static let keychain = Logger(subsystem: subsystem, category: "keychain")
    static let requests = Logger(subsystem: subsystem, category: "requests")
}
