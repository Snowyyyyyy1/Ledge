import SwiftUI

// 设置界面的根:标签页枚举与分发。三个分区(2026-10-12 UI 重构,方向 B):
// - 应用(AppsSettingsView):接管哪些 App
// - 边缘(EdgeSettingsView,InteractionSettingsView.swift):触发、动画、边缘入口,顶部是边缘预览
// - 系统(SystemSettingsView,GeneralSettingsView.swift):关于、权限、快捷键、启动、语言、更新、诊断
// Windows 设置用同一组分区与顺序(parity D-8)。
//
// **本地化纪律**(SPEC §14,实测教训,适用于所有设置文件):面向用户的文案必须以
// **字面量**直接抵达 `Text` / `Label` / `Section`。一旦经过 `String` 类型的参数中转,
// 或者用 `+` 拼接,命中的就是 `StringProtocol` 重载而非 `LocalizedStringKey`,
// **完全不查表**——结果是英文界面里混着中文,而 `.strings` 文件补得再全也没用。
// 所以传递文案的辅助函数一律收 `LocalizedStringKey`。
// 数字、版本号一类不需要翻译的内容用 `Text(verbatim:)`,避免凭空产生插值键。

enum SettingsTab: String, CaseIterable, Identifiable {
    case apps
    case edge
    case system

    var id: String { rawValue }

    /// 必须是 `LocalizedStringKey`:返回 `String` 的话调用方拿到的是普通字符串,
    /// 标签页名会永远停在中文(实测过)
    var title: LocalizedStringKey {
        switch self {
        case .apps: return "应用"
        case .edge: return "边缘"
        case .system: return "系统"
        }
    }

    var icon: String {
        switch self {
        case .apps: return "macwindow.badge.plus"
        case .edge: return "sidebar.right"
        case .system: return "gearshape.fill"
        }
    }
}

/// 设置窗口停在哪一页。
///
/// 拿出来放在 `@State` 之外,是为了让**窗口之外**的代码也指得动它:首次运行要把用户
/// 停在「应用」页,将来"权限没给"之类的提示也该能直接跳到对应页,而不是让人自己找。
@MainActor
final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()
    @Published var tab: SettingsTab = .apps
}

struct SettingsView: View {
    @ObservedObject private var config = AppConfig.shared
    @ObservedObject private var nav = SettingsNavigation.shared

    var body: some View {
        TabView(selection: $nav.tab) {
            ForEach(SettingsTab.allCases) { item in
                content(for: item)
                    .tabItem { Label(item.title, systemImage: item.icon) }
                    .tag(item)
            }
        }
        .frame(minWidth: 580, minHeight: 520)
    }

    @ViewBuilder
    private func content(for tab: SettingsTab) -> some View {
        switch tab {
        case .apps: AppsSettingsView(config: config)
        case .edge: EdgeSettingsView(config: config)
        case .system: SystemSettingsView(config: config)
        }
    }
}
