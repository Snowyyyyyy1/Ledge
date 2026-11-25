import ApplicationServices

// Only the standalone runner compiles these stand-ins. The ownership tests inject
// their effects; reaching the production AX transport is always a test failure.
@MainActor
final class AppConfig {
    static let shared = AppConfig()
    var ownsEnhancedUserInterface = false
}

enum AppLog {
    static func info(_ message: String) {}
    static func warning(_ message: String) {}
}

final class AXExecutor: Sendable {
    static let shared = AXExecutor()
    static let commitTimeout: Float = 0.08

    static func configureTimeout(_ element: AXUIElement, seconds: Float = 0.08) {
        fatalError("Headless ownership tests must not call AX")
    }

    func perform<T: Sendable>(
        pid: pid_t, label: String, _ body: @escaping @Sendable () -> T
    ) async -> T? {
        fatalError("Headless ownership tests must inject reads and writes")
    }

    func noteResult(_ result: AXError, pid: pid_t, context: String) {
        fatalError("Headless ownership tests must not call AX")
    }
}
