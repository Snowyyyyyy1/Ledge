import AppKit
import Sparkle

/// 应用内更新(SPEC §15)。
///
/// 取代了原来自研的 `UpdateChecker`。那一版能查到新版本、能弹窗,但终点是
/// `NSWorkspace.open(下载链接)` —— 解压、拖进「应用程序」、覆盖旧版、重启全靠人手,
/// 而"自动安装"恰恰是更新机制唯一真正值钱的部分。自己补齐它意味着要写下载、校验、
/// 原子替换、重启接力、失败回滚,以及一个能在被替换的进程里活到最后的外部安装器 ——
/// 那就是 Sparkle 本身。
///
/// **没有 Developer ID 也能用**:Sparkle 验的是 appcast 里的 EdDSA 签名,不是苹果证书。
/// 同一账号下的 MenuStatus 就是 ad-hoc 签名 + Sparkle 自动更新在跑(2026-08-11 核对签名确认)。
/// 代价记在 Ledge.entitlements 里:加固运行时的库校验按 Team ID 匹配,ad-hoc 没有 Team ID,
/// 必须显式关掉库校验才能加载 Sparkle.framework。
@MainActor
final class UpdaterService {
    static let shared = UpdaterService()

    /// 这份包为什么不能更新。不可用时**整条通路停用**,而不是留一个验不了签名的 updater。
    enum Availability: Equatable {
        case available
        /// 构建产物目录里跑的,不是装好的 App
        case buildProducts
        /// 不在 /Applications:Sparkle 要替换的是自己所在的那个 bundle,
        /// 从 DMG、下载目录或随手一放的位置更新只会得到一个失败或错位的结果
        case notInstalled
        /// CI 没注入 SPARKLE_PUBLIC_ED_KEY —— 本地构建的常态
        case missingPublicKey

        var reason: String? {
            switch self {
            case .available: nil
            case .buildProducts: String(localized: "开发构建不支持应用内更新。")
            case .notInstalled: String(localized: "把 Ledge 装到「应用程序」后才能应用内更新。")
            case .missingPublicKey: String(localized: "这份构建没有更新签名公钥,无法验证更新。")
            }
        }
    }

    let availability: Availability
    private let controller: SPUStandardUpdaterController?
    private let presentation: UpdaterPresentationDelegate?
    /// Sparkle 对两个 delegate 都是弱引用,不持有就当场释放
    private let events: UpdaterEventsDelegate?

    private init() {
        let bundle = Bundle.main
        availability = Self.resolveAvailability(bundle: bundle)
        guard availability == .available else {
            controller = nil
            presentation = nil
            events = nil
            return
        }
        let presentation = UpdaterPresentationDelegate()
        let events = UpdaterEventsDelegate()
        // startingUpdater: false —— 权限就绪之前不该有网络活动,由 AppDelegate 显式 start()
        //
        // 两个 delegate 管同一条提示的两头:events 管"静默暂存完成"那一刻(自动下载路径上
        // 唯一的通知点),presentation 管 Sparkle 决定要弹窗的那一刻。
        controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: events,
            userDriverDelegate: presentation
        )
        self.presentation = presentation
        self.events = events
    }

    private static func resolveAvailability(bundle: Bundle) -> Availability {
        let path = bundle.bundleURL.standardizedFileURL.path
        let buildSegments = ["/.build/", "/DerivedData/", "/Build/Products/", "/build/"]
        if buildSegments.contains(where: path.contains) { return .buildProducts }
        // Sparkle replaces the running bundle in place. Restrict updates to the two
        // standard, user-writable application roots instead of assuming every valid
        // install lives in /Applications (~/Applications is also a supported macOS
        // install location).
        let applicationRoots = [
            FileManager.default.urls(for: .applicationDirectory, in: .userDomainMask),
            FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask)
        ]
        .flatMap { $0 }
        .map { $0.standardizedFileURL.path }
        let isInSupportedApplicationRoot = applicationRoots.contains { root in
            path == root || path.hasPrefix(root + "/")
        }
        guard isInSupportedApplicationRoot else { return .notInstalled }
        let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .missingPublicKey
        }
        return .available
    }

    // MARK: - 入口

    /// 启动时按用户设定的频率生效。
    ///
    /// Sparkle 自己按 `updateCheckInterval` 排程,所以「每周」交给它即可;
    /// 「每次启动」不是它的原生概念,需要额外补一次显式的后台检查。
    func start(frequency: UpdateCheckFrequency) {
        guard let updater = controller?.updater else {
            if let reason = availability.reason { AppLog.info("🔄 [Update] 停用:\(reason)") }
            return
        }
        do {
            try updater.start()
        } catch {
            AppLog.info("🔄 [Update] Sparkle 启动失败: \(error.localizedDescription)")
            return
        }
        apply(frequency: frequency)
        if frequency == .everyLaunch { updater.checkForUpdatesInBackground() }
    }

    /// 设置页改频率后立即生效,不必重启
    func apply(frequency: UpdateCheckFrequency) {
        guard let updater = controller?.updater else { return }
        switch frequency {
        case .never:
            updater.automaticallyChecksForUpdates = false
        case .everyLaunch:
            updater.automaticallyChecksForUpdates = true
            // Sparkle 的排程下限是 1 小时;"每次启动"那一次由 start() 显式补
            updater.updateCheckInterval = 3600
        case .weekly:
            updater.automaticallyChecksForUpdates = true
            updater.updateCheckInterval = 7 * 24 * 60 * 60
        }
    }

    /// 设置页的「立即检查」。有没有新版本都由 Sparkle 给出结论 ——
    /// 用户主动点了却什么都不显示是最糟的反馈。
    ///
    /// 后台已经下载暂存好的更新也由它呈现,所以状态栏那条温和提醒点下去走的就是这里。
    func checkNow() {
        controller?.updater.checkForUpdates()
    }

    // MARK: - 温和提醒(SPEC §15)

    /// 后台排程发现、但尚未呈现给用户的版本号。
    ///
    /// 呈现权是我们主动接过来的(见下面的 `ShouldHandleShowingScheduledUpdate` 返回 false),
    /// 换来的是不再打断用户。官方给菜单栏 App 的建议正是"别抢焦点,用温和提示",
    /// 而我们没有 Dock 图标可以打角标——状态栏图标旁那个点就是它的等价物。
    private(set) var pendingUpdateVersion: String?

    /// A staged update or explicit installation survives a refused quit.
    /// Keep the handoff requirement latched across termination retries: Sparkle
    /// does not repeat willInstallUpdate for every retry.
    private(set) var isInstallingUpdateOnQuit = false

    static let pendingUpdateChanged = Notification.Name("LedgePendingUpdateChanged")

    func noteUpdateInstallOnQuit(_ version: String) {
        isInstallingUpdateOnQuit = true
        notePendingUpdate(version)
    }

    /// 幂等:同一个版本重复通知不重复广播,免得每个排程周期都刷一次菜单
    func notePendingUpdate(_ version: String?) {
        guard pendingUpdateVersion != version else { return }
        pendingUpdateVersion = version
        NotificationCenter.default.post(name: Self.pendingUpdateChanged, object: nil)
    }

    var canCheckForUpdates: Bool {
        controller?.updater.canCheckForUpdates ?? false
    }

    static var currentVersionString: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    }
}

/// LSUIElement 应用没有前台身份,Sparkle 的窗口会开在别的 App 后面而看不见 ——
/// 与原来 NSAlert 前必须 `activate(ignoringOtherApps:)` 是同一个坑,换了实现并没有消失。
///
/// 不标 `@MainActor`:`SPUStandardUserDriverDelegate` 协议本身没有 actor 标注
/// (只有 `SPUStandardUserDriver` 类标了 `NS_SWIFT_UI_ACTOR`),隔离的类没法满足它的要求。
/// 回调线程由 Sparkle 管理,统一投递到主 actor,避免把实现细节当成线程契约。
private final class UpdaterPresentationDelegate: NSObject, SPUStandardUserDriverDelegate {
    /// 不声明这一条,Sparkle 会在每次排程检查时打一条 **error 级**警告:
    /// "Background app automatically schedules for update checks but does not implement
    /// gentle reminders. As a result, users may not take notice to update alerts that
    /// show up in the background."(2026-08-15 在 0.1.3 的 unified log 里实测到,每次启动一条。)
    ///
    /// 它警告的是真实处境:`SPUStandardUserDriver` 对后台 App 会**立刻**把更新弹窗开出来,
    /// 但既不激活 App、也可能 `orderBack` 到自家窗口后面(见 setUpActiveUpdateAlertForScheduledUpdate),
    /// 而我们没有 Dock 图标可点、也不进 ⌘Tab —— 一个开在所有窗口背后的弹窗等于没有。
    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// `immediateFocus` 为真时是 Sparkle 判定的"合适时机"(启动 3 秒内),交给它直接呈现;
    /// 其余时刻交回给我们做温和提示——这正是官方对无 Dock 图标 App 的建议:**别抢焦点**。
    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        immediateFocus
    }

    func standardUserDriverWillShowModalAlert() {
        Task { @MainActor in NSApp.activate(ignoringOtherApps: true) }
    }

    /// `handleShowingUpdate == false` 的语义是「**Sparkle 不呈现,交给你**」。
    ///
    /// 此前这里是 `guard handleShowingUpdate else { return }` + 抢焦点。那在当时是自洽的:
    /// 不声明温和提醒,这个参数就恒为 true,于是每次排程更新都把用户手上的活打断一次。
    /// 现在上面那条会在非启动时刻返回 false,这个分支才第一次真正走到,必须补上。
    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state _: SPUUserUpdateState
    ) {
        Task { @MainActor in
            if handleShowingUpdate {
                // Sparkle 自己呈现:LSUIElement 没有前台身份,不抢一下窗口会开在别人后面
                NSApp.activate(ignoringOtherApps: true)
            } else {
                UpdaterService.shared.notePendingUpdate(update.displayVersionString)
            }
        }
    }

    /// 用户已经看到并回应了更新,温和提示的使命结束——留着会变成撤不掉的红点。
    ///
    /// **只挂这一条,不挂 `WillFinishUpdateSession`**,尽管头文件把两者并列点名。
    /// 那条建议假定提示是一次性通知,而这里是个常驻入口:它在
    /// `dismissUpdateInstallation` 里触发,也就覆盖了"用户根本没看见"的结束
    /// (后台下载失败——实测发生过,0.1.3 撞过一次 appcast 的 TLS 失败)。
    /// 那种时候提示恰恰**应该**留着。反过来,所有用户看见了的结束都会先走这一条。
    /// 代价是提示可能停在一个已被撤下的版本上,点一下会得到"已是最新版本";
    /// 比起静默丢掉提示,这个更容易自愈。
    func standardUserDriverDidReceiveUserAttention(forUpdate _: SUAppcastItem) {
        Task { @MainActor in UpdaterService.shared.notePendingUpdate(nil) }
    }
}

/// 自动下载路径上**唯一**的通知点。
///
/// `SUAutomaticallyUpdate: true` 让后台检查走 `SPUAutomaticUpdateDriver`,而它
/// **一个 user driver 方法都不调**:首次发现新版是静默下载并暂存,上面那些钩子一条都不触发。
/// 要到暂存之后的**下一次**检查(`_resumableUpdate != nil`,于是改用
/// `SPUScheduledUpdateDriver`)才走到呈现路径,间隔是 `MAX(常规, impatient)` = 一周。
/// 对一个几乎没人主动退出的菜单栏 App,那就是"发现了,但一周内不告诉你"。
///
/// **必须与 `UpdaterPresentationDelegate` 分成两个类。** `SPUUpdaterDelegate` 标了
/// `NS_SWIFT_UI_ACTOR`,而 `SPUStandardUserDriverDelegate` 没有;合成一个类会让它被推断为
/// 主 actor 隔离,反过来满足不了后者(Swift 6 直接报 "conformance … crosses into
/// main actor-isolated code")。合并省下的那点接线,换不来两套隔离规则打架。
@MainActor
private final class UpdaterEventsDelegate: NSObject, SPUUpdaterDelegate {
    func updater(_: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        // Explicit Install and Relaunch does not require automatic staging.
        UpdaterService.shared.noteUpdateInstallOnQuit(item.displayVersionString)
    }

    /// **返回 `false` = 只拦截、不接管安装**:Sparkle 的排程照跑、退出时照装,
    /// 我们只把状态栏那个点点亮。返回 `true` 会停掉后续所有更新周期,并要求我们自己
    /// 择时调 `immediateInstallHandler` —— 那是接管,不是通知,代价远大于收益。
    func updater(
        _: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock _: @escaping () -> Void
    ) -> Bool {
        UpdaterService.shared.noteUpdateInstallOnQuit(item.displayVersionString)
        return false
    }
}
