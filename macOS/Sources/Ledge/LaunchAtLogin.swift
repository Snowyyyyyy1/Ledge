import AppKit
import ServiceManagement

@MainActor
enum LaunchAtLogin {
    private static var pendingRelaunch = false

    enum State: Equatable {
        case enabled
        case requiresApproval
        case notRegistered
        case notFound
        case unknown

        var isOn: Bool {
            self == .enabled || self == .requiresApproval
        }
    }

    static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    static var state: State {
        switch status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered:
            return .notRegistered
        case .notFound:
            return .notFound
        @unknown default:
            return .unknown
        }
    }

    static var isEnabled: Bool {
        state.isOn
    }

    @discardableResult
    static func apply(_ enabled: Bool) -> Bool {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            AppLog.warning("[Settings] 登录项设置失败: \(error.localizedDescription)")
        }
        return isEnabled
    }

    /// 先让当前实例完整退出,实例锁释放后再启动新实例。
    static func relaunch() {
        pendingRelaunch = true
        NSApplication.shared.terminate(nil)
    }

    static func cancelPendingRelaunch() {
        pendingRelaunch = false
    }

    static func relaunchIfRequested() {
        guard pendingRelaunch else { return }
        pendingRelaunch = false

        let url = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        AppLog.info("[Settings] 已请求重启 Ledge")
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            guard let error else { return }
            AppLog.warning("[Settings] 重启失败: \(error.localizedDescription)")
            AppLog.flush()
        }
    }
}
