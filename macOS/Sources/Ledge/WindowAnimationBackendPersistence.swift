import Foundation

/// Keeps the persisted backend key and its invalid-value fallback in one
/// place so configuration loading can be tested without constructing AppConfig.
enum WindowAnimationBackendPersistence {
    static let key = "LedgeWindowAnimationBackend"
    static let defaultValue: WindowAnimationBackend = .default

    static func load(from defaults: UserDefaults) -> WindowAnimationBackend {
        guard let raw = defaults.string(forKey: key),
              let backend = WindowAnimationBackend(rawValue: raw) else {
            return defaultValue
        }
        return backend
    }

    static func save(_ backend: WindowAnimationBackend, to defaults: UserDefaults) {
        defaults.set(backend.rawValue, forKey: key)
    }
}
