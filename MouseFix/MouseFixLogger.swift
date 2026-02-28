import Foundation

enum RuntimeConfig {
    static let isDebugLoggingEnabled: Bool = {
        ProcessInfo.processInfo.environment["MOUSEFIX_DEBUG"] == "1"
    }()
}

enum LogLevel: String {
    case error = "ERROR"
    case debug = "DEBUG"
}

enum MouseFixLogger {
    static func error(_ message: @autoclosure () -> String) {
        log(.error, message)
    }

    static func debug(_ message: @autoclosure () -> String) {
        guard RuntimeConfig.isDebugLoggingEnabled else { return }
        log(.debug, message)
    }

    private static func log(_ level: LogLevel, _ message: () -> String) {
        NSLog("[MouseFix][\(level.rawValue)] \(message())")
    }
}
