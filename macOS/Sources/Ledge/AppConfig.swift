import AppKit
import Combine

/// 配置中心(单例)。每个 `@Published` 在 `didSet` 里落盘 UserDefaults。
///
/// 通知分两类,加新字段前必须先分清(fork 在这里踩过坑):
/// - **影响窗口控制行为**的项走 `notifyWindowControl()`,否则设置存下来但运行时永不生效;
/// - **纯持久化**的项不发通知,否则每次写入都触发一次全量 session 重建。
@MainActor
final class AppConfig: ObservableObject {
    static let shared = AppConfig()

    /// 影响吸附/悬停/动画行为的设置已变化
    static let windowControlChanged = Notification.Name("LedgeWindowControlChanged")

    private enum Key {
        static let allowedBundleIDs = "LedgeAllowedBundleIDs"
        static let hoverDelayMS = "LedgeHoverDelayMS"
        static let hoverToleranceX = "LedgeHoverToleranceX"
        static let hoverToleranceY = "LedgeHoverToleranceY"
        static let collapseDwellMS = "LedgeCollapseDwellMS"
        static let ownsEnhancedUserInterface = AnimationDriverMigrationKeys.deprecatedEnhancedUI
        static let slideDurationMS = AnimationDriverMigrationKeys.slideDurationMS
        static let fixedAnimationDriverMigrationVersion = AnimationDriverMigrationKeys.version
        static let windowAnimationStyle = "LedgeWindowAnimationStyle"
        static let windowAnimationBackend = WindowAnimationBackendPersistence.key
        static let launchAtLogin = "LedgeLaunchAtLogin"
        static let showInMenuBar = "LedgeShowInMenuBar"
        static let revealHotkeyEnabled = "LedgeRevealHotkeyEnabled"
        static let revealHotkey = "LedgeRevealHotkey"
        static let stowHotkeyEnabled = "LedgeStowHotkeyEnabled"
        static let stowHotkey = "LedgeStowHotkey"
        static let updateCheckFrequency = "LedgeUpdateCheckFrequency"
        static let crashReportConsent = "LedgeCrashReportConsent"
        static let didGuideFirstRun = "LedgeDidGuideFirstRun"
        static let indicatorShowTab = "LedgeIndicatorShowTab"
        static let indicatorOpacity = "LedgeIndicatorOpacity"
        static let indicatorRailWidth = "LedgeIndicatorRailWidth"
        static let indicatorIconSize = "LedgeIndicatorIconSize"
        static let indicatorUsesCustomColor = "LedgeIndicatorUsesCustomColor"
        static let indicatorCustomColor = "LedgeIndicatorCustomColor"
        static let pinnedWindowOutline = "LedgePinnedWindowOutline"
        /// 系统键,不加 Ledge 前缀:per-app 语言就是靠它生效的
        static let appleLanguages = "AppleLanguages"
    }

    /// 快捷键变化需要重新注册系统热键
    static let hotkeyChanged = Notification.Name("LedgeHotkeyChanged")

    /// 菜单栏图标可见性变化。状态栏 item 必须真正从系统状态栏移除/重新创建，
    /// 不能只把 button 做成透明，否则菜单栏仍然会留下不可见的占位。
    static let menuBarIconVisibilityChanged = Notification.Name("LedgeMenuBarIconVisibilityChanged")

    /// 指示条外观已变化。**本文件头注那两类之外的第三类**,单独一条通道:
    /// 外观不影响窗口控制,走 `windowControlChanged` 会触发全量 session 重建——
    /// 而这几项是拖滑块调的,一次拖动几十帧,等于每帧重建一次;但它又必须抵达
    /// **已经在屏上**的指示条,纯持久化则运行时永不生效。两类都不合身,所以有第三条。
    static let indicatorAppearanceChanged = Notification.Name("LedgeIndicatorAppearanceChanged")

    // MARK: - 受管应用(影响窗口控制)

    @Published var allowedBundleIDs: Set<String> = [] {
        didSet {
            persist(allowedBundleIDs.sorted(), Key.allowedBundleIDs)
            notifyWindowControl()
        }
    }

    // MARK: - 交互(影响窗口控制)

    /// 指示条悬停多久后展开真实窗口
    @Published var hoverDelayMS: Int = EdgeFeel.balanced.hoverDelayMS {
        didSet { persist(hoverDelayMS, Key.hoverDelayMS); notifyWindowControl() }
    }
    /// 判定"鼠标仍在窗口区域"的水平缓冲
    @Published var hoverToleranceX: Double = EdgeFeel.balanced.tolerance {
        didSet { persist(hoverToleranceX, Key.hoverToleranceX); notifyWindowControl() }
    }
    @Published var hoverToleranceY: Double = EdgeFeel.balanced.tolerance {
        didSet { persist(hoverToleranceY, Key.hoverToleranceY); notifyWindowControl() }
    }
    /// 鼠标离开窗口后持续多久才折叠
    @Published var collapseDwellMS: Int = EdgeFeel.balanced.collapseDwellMS {
        didSet { persist(collapseDwellMS, Key.collapseDwellMS); notifyWindowControl() }
    }

    /// Legacy compatibility bit. The old animation path temporarily changed
    /// another app's `AXEnhancedUserInterface`, which made animation ownership
    /// oscillate when that app restored the attribute. The current driver
    /// never mutates it, so persisted opt-ins are intentionally migrated off.
    @Published private(set) var ownsEnhancedUserInterface: Bool = false {
        didSet { persist(ownsEnhancedUserInterface, Key.ownsEnhancedUserInterface); notifyWindowControl() }
    }
    /// 滑动时长基准。0 = 关闭 Ledge 的逐帧动画并直接提交终点。
    @Published var slideDurationMS: Int = AnimationDriverMigration.baselineDurationMS {
        didSet { persist(slideDurationMS, Key.slideDurationMS); notifyWindowControl() }
    }

    /// Curve used by Ledge-owned per-frame geometry animation. `classic` is
    /// deliberately the default to preserve the pre-style behavior.
    @Published var windowAnimationStyle: WindowAnimationStyle = .classic {
        didSet {
            persist(windowAnimationStyle.rawValue, Key.windowAnimationStyle)
            notifyWindowControl()
        }
    }

    /// The classic path remains the default. The overlay path is an explicit
    /// opt-in because it requires Screen Recording permission and captures the
    /// target window for the duration of the handoff.
    @Published var windowAnimationBackend: WindowAnimationBackend = .default {
        didSet {
            guard loaded else { return }
            WindowAnimationBackendPersistence.save(windowAnimationBackend, to: defaults)
            notifyWindowControl()
        }
    }

    // MARK: - 快捷键(影响系统热键注册)

    @Published var revealHotkeyEnabled: Bool = true {
        didSet { persist(revealHotkeyEnabled, Key.revealHotkeyEnabled); notifyHotkey() }
    }
    @Published var revealHotkey: GlobalHotkeys.Choice = .optionCommandS {
        didSet { persist(revealHotkey.rawValue, Key.revealHotkey); notifyHotkey() }
    }

    /// 收纳当前窗口。**默认开**:它的价值恰恰在于"这个 App 还没加进受管列表",
    /// 默认关掉等于要求用户先发现它才用得上。
    @Published var stowHotkeyEnabled: Bool = true {
        didSet { persist(stowHotkeyEnabled, Key.stowHotkeyEnabled); notifyHotkey() }
    }
    @Published var stowHotkey: GlobalHotkeys.Choice = .optionCommandBackslash {
        didSet { persist(stowHotkey.rawValue, Key.stowHotkey); notifyHotkey() }
    }

    // MARK: - 纯持久化(不发通知)

    @Published var launchAtLogin: Bool = false {
        didSet { persist(launchAtLogin, Key.launchAtLogin) }
    }

    /// 是否在 macOS 菜单栏保留 Ledge 的状态项。默认开启，避免用户首次启动后
    /// 找不到设置入口；关闭后可以从 Finder 再次打开应用恢复入口。
    @Published var showInMenuBar: Bool = true {
        didSet {
            persist(showInMenuBar, Key.showInMenuBar)
            notifyMenuBarIconVisibility()
        }
    }

    @Published var updateCheckFrequency: UpdateCheckFrequency = .weekly {
        didSet { persist(updateCheckFrequency.rawValue, Key.updateCheckFrequency) }
    }

    /// 崩溃报告上传的同意状态。默认"未问过"——首次真的发现崩溃才弹询问,
    /// 不在 onboarding 里预支一个用户还没理由回答的问题(SPEC §16)。
    ///
    /// 管线反应挂在 **didSet** 而不是设置页的 onChange:onChange 只在设置页
    /// 存在时活着,首崩弹窗里点「不上传」是程序化赋值,走不到它——在途上传
    /// 就不会被取消(2026-08-16 Codex 第六轮,追根后的真洞)。didSet 让
    /// "谁改的、从哪改的"都触发同一个反应,单一漏斗是结构不是约定。
    @Published var crashReportConsent: CrashReportConsent = .unasked {
        didSet {
            persist(crashReportConsent.rawValue, Key.crashReportConsent)
            if loaded { CrashReportPipeline.consentDidChange() }
        }
    }

    /// 首次运行的那一次指引是否已经给过。
    ///
    /// 不是 `@Published`:它不是设置项,改它不该引起任何界面刷新;读写都只在启动路径上各一次。
    /// 用"给过没有"而不是"列表空不空"作判据——用户可能有意清空列表,那不该让指引再冒出来。
    var didGuideFirstRun: Bool {
        get {
            guard defaults.object(forKey: Key.didGuideFirstRun) != nil else { return false }
            guard let value = ConfigBounds.bool(defaults, forKey: Key.didGuideFirstRun) else {
                defaults.removeObject(forKey: Key.didGuideFirstRun)
                return false
            }
            return value
        }
        set { defaults.set(newValue, forKey: Key.didGuideFirstRun) }
    }

    /// 界面语言。**不存自己的 key**——真相就是 `AppleLanguages` 本身,
    /// 存两份必然有一天对不上(用户也可能从系统设置里改)。
    @Published var language: AppLanguage = .system {
        didSet {
            guard loaded else { return }
            if let value = language.appleLanguagesValue {
                defaults.set(value, forKey: Key.appleLanguages)
            } else {
                defaults.removeObject(forKey: Key.appleLanguages)
            }
        }
    }

    /// 本次进程启动时生效的语言。挂在单例而不是 View 的 `@State` 上:
    /// 切走标签页再切回来时 View 会重建,重启提示不能跟着消失。
    let launchLanguage: AppLanguage

    // MARK: - 指示条外观(不重建 session,但要抵达已在屏上的指示条)

    /// 是否显示收纳态的 App 图标入口。key 名保留旧的 `ShowTab` 以兼容已有配置。
    @Published var indicatorShowTab: Bool = true {
        didSet { persist(indicatorShowTab, Key.indicatorShowTab); notifyIndicatorAppearance() }
    }

    /// 静息态整体不透明度。悬停/固定时仍然会亮起——这个值调的是"不碍眼",
    /// 不是"看不见";下限留 0.2 是因为看不见的入口等于没有入口。
    @Published var indicatorOpacity: Double = 1 {
        didSet { persist(indicatorOpacity, Key.indicatorOpacity); notifyIndicatorAppearance() }
    }

    /// 贴边触发线宽度。保留旧 key 以兼容已有配置;它不再包住图标,只提供稳定的
    /// 物理边缘入口和最低限度的可见提示。
    @Published var indicatorRailWidth: Double = 3 {
        didSet { persist(indicatorRailWidth, Key.indicatorRailWidth); notifyIndicatorAppearance() }
    }

    /// 收纳态 App 图标的布局边长;外层布局不绘制背景,另由边缘透明触发带负责扩大命中范围。
    @Published var indicatorIconSize: Double = 32 {
        didSet { persist(indicatorIconSize, Key.indicatorIconSize); notifyIndicatorAppearance() }
    }

    /// 用固定颜色,而不是从 App 图标取色。
    ///
    /// **默认关**:同一条边收了多个窗口时,颜色是唯一分得开它们的东西
    /// (`EdgeIndicatorPanel` 头注:统一颜色的条是匿名的)。换成固定色会失去这个区分,
    /// 所以它是一个选项,不是一个更好的默认。
    @Published var indicatorUsesCustomColor: Bool = false {
        didSet { persist(indicatorUsesCustomColor, Key.indicatorUsesCustomColor); notifyIndicatorAppearance() }
    }

    /// 固定颜色,存 `#RRGGBB`
    @Published var indicatorCustomColor: String = "#0A84FF" {
        didSet { persist(indicatorCustomColor, Key.indicatorCustomColor); notifyIndicatorAppearance() }
    }

    /// 固定展开的窗口外再描一圈取色边,隔着半个屏幕也看得出哪个窗口被固定了。
    /// **默认关**:标签本身已经在固定后染色,描边是给想要更强提示的人的,不是每个人都想要窗口外多一圈线。
    /// 展开态的监视循环每拍直接读它,不需要广播
    @Published var pinnedWindowOutline: Bool = false {
        didSet { persist(pinnedWindowOutline, Key.pinnedWindowOutline) }
    }

    // MARK: - 派生值(供运行时直接使用)

    var hoverDelay: Duration { .milliseconds(hoverDelayMS) }
    var collapseDwell: TimeInterval { Double(collapseDwellMS) / 1000 }
    var slideDuration: TimeInterval { Double(slideDurationMS) / 1000 }
    var isSlideAnimationEnabled: Bool { slideDurationMS > 0 }

    /// 指示条的上屏色。返回 `nil` = "跟随 App 图标",由调用方用 `IconTint` 自己算——
    /// 取色要按当前外观定亮度,而 AppConfig 不知道调用方的 `effectiveAppearance`。
    var indicatorFixedColor: NSColor? {
        guard indicatorUsesCustomColor else { return nil }
        return NSColor(hexString: indicatorCustomColor)
    }

    // MARK: - 加载 / 持久化

    private let defaults = UserDefaults.standard
    /// 初始加载期间不落盘、不广播(否则启动就触发一轮无意义的重建)
    private var loaded = false

    private init() {
        launchLanguage = Self.appLanguageFromOwnDomain()
        // One-time migration off the dynamic EUI-owner driver. Runs before normal
        // property loading because `loaded` deliberately suppresses didSet writes;
        // the rule itself (preserve stored values, backfill only when absent) lives in
        // `AnimationDriverMigration` at the bottom of this file.
        AnimationDriverMigration.apply(to: defaults)

        if let ids = defaults.stringArray(forKey: Key.allowedBundleIDs) {
            allowedBundleIDs = Set(ids)
        }
        if let v = ConfigBounds.value(defaults, forKey: Key.hoverDelayMS, in: ConfigBounds.hoverDelayMS) {
            hoverDelayMS = v
        }
        if let v = ConfigBounds.value(defaults, forKey: Key.hoverToleranceX, in: ConfigBounds.hoverTolerance) {
            hoverToleranceX = v
        }
        if let v = ConfigBounds.value(defaults, forKey: Key.hoverToleranceY, in: ConfigBounds.hoverTolerance) {
            hoverToleranceY = v
        }
        if let v = ConfigBounds.value(defaults, forKey: Key.collapseDwellMS, in: ConfigBounds.collapseDwellMS) {
            collapseDwellMS = v
        }
        if let v = ConfigBounds.value(defaults, forKey: Key.slideDurationMS, in: ConfigBounds.slideDurationMS) {
            slideDurationMS = v
        }
        if let raw = defaults.string(forKey: Key.windowAnimationStyle),
           let style = WindowAnimationStyle(rawValue: raw) {
            windowAnimationStyle = style
        }
        windowAnimationBackend = WindowAnimationBackendPersistence.load(from: defaults)
        revealHotkeyEnabled = loadBool(
            forKey: Key.revealHotkeyEnabled,
            fallback: revealHotkeyEnabled
        )
        if let raw = defaults.string(forKey: Key.revealHotkey),
           let choice = GlobalHotkeys.Choice(rawValue: raw) {
            revealHotkey = choice
        }
        stowHotkeyEnabled = loadBool(
            forKey: Key.stowHotkeyEnabled,
            fallback: stowHotkeyEnabled
        )
        if let raw = defaults.string(forKey: Key.stowHotkey),
           let choice = GlobalHotkeys.Choice(rawValue: raw) {
            stowHotkey = choice
        }
        launchAtLogin = loadBool(forKey: Key.launchAtLogin, fallback: launchAtLogin)
        showInMenuBar = loadBool(forKey: Key.showInMenuBar, fallback: showInMenuBar)
        if let raw = defaults.string(forKey: Key.updateCheckFrequency),
           let frequency = UpdateCheckFrequency(rawValue: raw) {
            updateCheckFrequency = frequency
        }
        if let raw = defaults.string(forKey: Key.crashReportConsent),
           let consent = CrashReportConsent(rawValue: raw) {
            crashReportConsent = consent
        }
        ownsEnhancedUserInterface = false
        indicatorShowTab = loadBool(
            forKey: Key.indicatorShowTab,
            fallback: indicatorShowTab
        )
        if let v = ConfigBounds.value(defaults, forKey: Key.indicatorOpacity, in: ConfigBounds.indicatorOpacity) {
            indicatorOpacity = v
        }
        if let v = ConfigBounds.value(defaults, forKey: Key.indicatorRailWidth, in: ConfigBounds.indicatorRailWidth) {
            indicatorRailWidth = v
        }
        if let v = ConfigBounds.value(defaults, forKey: Key.indicatorIconSize, in: ConfigBounds.indicatorIconSize) {
            indicatorIconSize = v
        }
        indicatorUsesCustomColor = loadBool(
            forKey: Key.indicatorUsesCustomColor,
            fallback: indicatorUsesCustomColor
        )
        pinnedWindowOutline = loadBool(
            forKey: Key.pinnedWindowOutline,
            fallback: pinnedWindowOutline
        )
        // 解析不出来的十六进制串不是"用户想要的颜色",退回默认值而不是让条变透明
        if let raw = defaults.string(forKey: Key.indicatorCustomColor), NSColor(hexString: raw) != nil {
            indicatorCustomColor = raw
        }
        language = launchLanguage
        loaded = true
    }

    private func persist(_ value: Any, _ key: String) {
        guard loaded else { return }
        defaults.set(value, forKey: key)
    }

    private func loadBool(forKey key: String, fallback: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else { return fallback }
        guard let value = ConfigBounds.bool(defaults, forKey: key) else {
            defaults.removeObject(forKey: key)
            return fallback
        }
        return value
    }

    /// 只读**本 App 域**的 `AppleLanguages`。
    ///
    /// `defaults.stringArray(forKey:)` 读的是有效值,会穿透到 `NSGlobalDomain`——
    /// 实测在没设过 per-app 语言的机器上它返回系统的 `["en-US", "zh-Hans-US"]`,
    /// 于是「跟随系统」永远选不中,用户看到一个自己从没选过的选项。
    private static func appLanguageFromOwnDomain() -> AppLanguage {
        guard let bundleID = Bundle.main.bundleIdentifier else { return .system }
        let own = UserDefaults.standard.persistentDomain(forName: bundleID)?[Key.appleLanguages]
        return AppLanguage.from(appleLanguages: own as? [String])
    }

    private func notifyWindowControl() {
        guard loaded else { return }
        NotificationCenter.default.post(name: Self.windowControlChanged, object: nil)
    }

    private func notifyIndicatorAppearance() {
        guard loaded else { return }
        NotificationCenter.default.post(name: Self.indicatorAppearanceChanged, object: nil)
    }

    private func notifyMenuBarIconVisibility() {
        guard loaded else { return }
        NotificationCenter.default.post(name: Self.menuBarIconVisibilityChanged, object: nil)
    }

    /// 快捷键单独一条通道:它不该触发 session 重建(windowControlChanged 会)
    private func notifyHotkey() {
        guard loaded else { return }
        NotificationCenter.default.post(name: Self.hotkeyChanged, object: nil)
    }

    // MARK: - 操作

    func toggle(bundleID: String) {
        if allowedBundleIDs.contains(bundleID) {
            allowedBundleIDs.remove(bundleID)
        } else {
            allowedBundleIDs.insert(bundleID)
        }
    }

    /// 「边缘」与「系统 → 快捷键」两页各有自己的「恢复默认值」,只重置本页的字段;
    /// 两段合起来就是原先交互页那一颗按钮的全部范围(2026-10-12 设置三区重构)。
    func resetInteractionDefaults() {
        resetEdgeDefaults()
        resetHotkeyDefaults()
    }

    func resetEdgeDefaults() {
        // 出厂默认就是「均衡」档,两处同源,设置页才不会一恢复默认就显示「自定义」
        hoverDelayMS = EdgeFeel.balanced.hoverDelayMS
        hoverToleranceX = EdgeFeel.balanced.tolerance
        hoverToleranceY = EdgeFeel.balanced.tolerance
        collapseDwellMS = EdgeFeel.balanced.collapseDwellMS
        slideDurationMS = AnimationDriverMigration.baselineDurationMS
        windowAnimationStyle = .classic
        windowAnimationBackend = .default
        ownsEnhancedUserInterface = false
        indicatorShowTab = true
        indicatorOpacity = 1
        indicatorRailWidth = 3
        indicatorIconSize = 32
        indicatorUsesCustomColor = false
        indicatorCustomColor = "#0A84FF"
        pinnedWindowOutline = false
    }

    func resetHotkeyDefaults() {
        revealHotkeyEnabled = true
        revealHotkey = .optionCommandS
        stowHotkeyEnabled = true
        stowHotkey = .optionCommandBackslash
    }
}

// MARK: - 固定动画驱动迁移

/// 一次性迁移涉及的 `UserDefaults` 键。集中在一处,让 `AppConfig.Key` 引用它们而不是
/// 各写一份字符串(键名漂移过一次,代价是设置静默失效),也让这条决策能被
/// `Tests/run-appconfig-migration-tests.py` 原样提取、脱离 AppKit 编译。
enum AnimationDriverMigrationKeys {
    static let version = "LedgeFixedAnimationDriverMigrationVersion"
    static let deprecatedEnhancedUI = "LedgeOwnsEnhancedUserInterface"
    static let slideDurationMS = "LedgeSlideDurationMS"
}

/// 从"动态 EUI 所有权"驱动迁到固定显示刷新驱动(SPEC §5)。
///
/// 旧驱动会临时改目标 App 的 `AXEnhancedUserInterface`,并把滑动时长折算成"命令值"
/// (SPEC §5 那些 220 → 300ms 地板的数据)。那套折算在固定驱动下不再等价——
/// 但**折算不等价不等于可以覆盖用户的选择**:`slideDurationMS == 0` 是"关掉动画",
/// 其余任何已存值也都是用户表达过的意图。
///
/// 幂等:版本号推进之后直接返回,不再覆盖任何东西。
enum AnimationDriverMigration {
    static let baselineDurationMS = 120
    static let currentVersion = 1

    static func apply(to defaults: UserDefaults) {
        guard defaults.integer(forKey: AnimationDriverMigrationKeys.version) < currentVersion else { return }
        defaults.removeObject(forKey: AnimationDriverMigrationKeys.deprecatedEnhancedUI)
        // 只认 `object(forKey:)` 是否为空:0 是合法值,`integer(forKey:)` 分不开
        // "用户存了 0" 与 "从没设过"。已存值一律原样保留——220 也一样,它只是
        // "另一个已存值",不因为曾经是默认值就享有覆盖特权。
        if defaults.object(forKey: AnimationDriverMigrationKeys.slideDurationMS) == nil {
            defaults.set(baselineDurationMS, forKey: AnimationDriverMigrationKeys.slideDurationMS)
        }
        defaults.set(currentVersion, forKey: AnimationDriverMigrationKeys.version)
    }
}
