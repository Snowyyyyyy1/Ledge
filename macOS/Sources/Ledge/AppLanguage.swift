import Foundation

/// 自动检查更新的频率(SPEC §15)
enum UpdateCheckFrequency: String, CaseIterable, Identifiable, Sendable {
    case never
    case everyLaunch
    case weekly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .never: return String(localized: "从不")
        case .everyLaunch: return String(localized: "每次启动")
        case .weekly: return String(localized: "每周")
        }
    }
}

/// 界面语言(SPEC §14)。
///
/// 走 macOS 的 per-app `AppleLanguages` 机制,而不是自己持有 `.lproj` Bundle:
/// 本项目的所有文案都是 SwiftUI `Text("中文字面量")` 自动查找 `Bundle.main`,
/// 要做到即时切换就得给每一处 `Text` 传自定义 bundle——几十个调用点,而且此后每加一段 UI
/// 都要记得带上,漏一个就是一处不跟随的文案。用系统机制的代价只是"重启后生效",
/// 换来的是零维护负担和与系统设置里「语言与地区 → 应用程序」完全一致的行为。
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    var id: String { rawValue }

    /// 语言名用各自的语言书写(简体中文 / English),这是惯例:
    /// 用户在一个自己读不懂的界面里找母语选项时,只有母语写法认得出来。
    var title: String {
        switch self {
        case .system: return String(localized: "跟随系统")
        case .simplifiedChinese: return "简体中文"
        case .english: return "English"
        }
    }

    /// 显式选择的 locale 标识;「跟随系统」为 nil,调用方借此把决定权交还系统。
    /// 供需要向第三方组件声明语言的场合使用(如 PermissionFlow 的引导卡片)。
    var explicitLocaleIdentifier: String? {
        self == .system ? nil : rawValue
    }

    /// 写入 `AppleLanguages` 的值;`nil` = 移除该键,交还给系统决定
    var appleLanguagesValue: [String]? {
        switch self {
        case .system: return nil
        case .simplifiedChinese, .english: return [rawValue]
        }
    }

    /// 从**本 App 域**的 `AppleLanguages` 反推当前设置。
    ///
    /// 传进来的必须是本 App 域的值。不能用 `UserDefaults.standard.stringArray(forKey:)`——
    /// 它读的是"有效值",会穿透到 `NSGlobalDomain`:实测全新安装时返回系统的
    /// `["en-US", "zh-Hans-US"]`,于是这里判成 `.english`,「跟随系统」永远选不中,
    /// 用户看到的是一个自己从没选过的选项。取值口径见 `AppConfig.appLanguageFromOwnDomain`。
    ///
    /// 系统写入的值可能带地区后缀(`zh-Hans-US`),因此用前缀匹配而非相等——
    /// 否则用户选过的语言在下次启动时会显示成"跟随系统"。
    static func from(appleLanguages: [String]?) -> AppLanguage {
        guard let first = appleLanguages?.first else { return .system }
        if first.hasPrefix("zh-Hans") { return .simplifiedChinese }
        if first.hasPrefix("en") { return .english }
        return .system
    }
}
