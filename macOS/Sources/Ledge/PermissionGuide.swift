import AppKit
import PermissionFlow
import SwiftUI

/// Codex 式授权浮窗的唯一入口(设计:docs/superpowers/specs/2026-08-12-permissionflow-integration-design.md)。
/// 只借它的流程 UI;权限状态源仍是 Ledge 自己的(AXExecutor 缓存 / 设置页 onAppear)。
/// 服务的场景是"系统弹窗被拒之后"——那之后系统不会再弹,用户只能手动去设置里翻,
/// 这个流程把"翻"变成"跟着卡片拖"。启动路径的等待式流程(SPEC §9)与此无关,保持不动。
@MainActor
enum PermissionGuide {
    private static let controller = PermissionFlowController(
        configuration: PermissionFlowConfiguration(
            requiredAppURLs: [Bundle.main.bundleURL],
            // SPEC §9:系统权限请求只允许出现在启动路径。这里是被拒之后的补救入口,
            // 用户刚在系统弹窗上亲手做过决定,再弹一次既冗余又要抢前台。
            promptForAccessibilityTrust: false,
            localeIdentifier: AppConfig.shared.language.explicitLocaleIdentifier
        )
    )

    /// 打开对应设置面板并放出引导卡片。`sourceRect`(屏幕坐标)是"从按钮飞出"的起点,
    /// 传 nil 卡片仍会出现,只是略过起点动画——所以它是 Optional 而不是硬要求。
    static func begin(_ pane: PermissionFlowPane, from sourceRect: CGRect?) {
        controller.authorize(
            pane: pane,
            suggestedAppURLs: [Bundle.main.bundleURL],
            sourceFrameInScreen: sourceRect
        )
    }

    /// 宿主视图的屏幕矩形。走 AppKit 的 convert 链,窗口/屏幕两套原点的翻转交给系统,
    /// 不手写坐标换算(本项目在双坐标系上吃过亏,SPEC §1)。
    static func screenRect(of view: NSView?) -> CGRect? {
        guard let view, let window = view.window else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }
}

/// 把宿主 NSView 交给 SwiftUI 状态,点击时用它算"卡片从哪飞出"。
/// 存视图、点击时现算,而不是在 layout 回调里持续发布矩形——后者会在视图更新期改状态。
struct SourceViewReader: NSViewRepresentable {
    @Binding var view: NSView?

    func makeNSView(context: Context) -> NSView {
        let host = NSView(frame: .zero)
        DispatchQueue.main.async { view = host }
        return host
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
