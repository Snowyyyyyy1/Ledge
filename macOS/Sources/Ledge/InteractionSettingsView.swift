import AppKit
import SwiftUI

// 设置 → 边缘:预览、手感、动画、外观,其余收在「高级」。快捷键在「系统」页
// (HotkeySettingsSection,GeneralSettingsView.swift)。文案纪律见 SettingsView.swift 头注(SPEC §14)。
//
// 2026-10-16 重做:原先七个以 ms / pt 为单位的滑块与八种曲线平铺在一页上,
// 用户要先懂"悬停判定缓冲"是什么才能调。现在先给三档手感与四档动画速度,
// 原始滑块、曲线、动画实现与镜像固定收进默认折叠的「高级」。档位不另存配置:
// 它只是几个已有数值的组合,数值对不上任何一档时就显示为「自定义」。

struct EdgeSettingsView: View {
    @ObservedObject var config: AppConfig
    @State private var advancedExpanded = false
    @State private var screenCaptureAuthorized = MirrorPreviewPanel.isScreenCaptureAuthorized

    var body: some View {
        Form {
            Section {
                EdgeStagePreview(
                    showIcon: config.indicatorShowTab,
                    opacity: config.indicatorOpacity,
                    iconSize: config.indicatorIconSize,
                    fixedColor: config.indicatorUsesCustomColor ? indicatorColor : nil,
                    sampleBundleIDs: config.allowedBundleIDs.sorted(),
                    pinOutline: config.pinnedWindowOutline,
                    milliseconds: config.slideDurationMS,
                    style: config.windowAnimationStyle,
                    railWidth: config.indicatorRailWidth,
                    hoverDelayMS: config.hoverDelayMS,
                    collapseDwellMS: config.collapseDwellMS
                )
            }

            Section {
                LabeledContent {
                    Picker(selection: feelBinding) {
                        Text("灵敏").tag(EdgeFeel?.some(.quick))
                        Text("均衡").tag(EdgeFeel?.some(.balanced))
                        Text("稳当").tag(EdgeFeel?.some(.steady))
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                } label: {
                    Text("手感")
                    feelSummary
                }
                LabeledContent {
                    Picker(selection: motionBinding) {
                        Text("关闭").tag(EdgeMotion?.some(.off))
                        Text("快").tag(EdgeMotion?.some(.fast))
                        Text("中").tag(EdgeMotion?.some(.medium))
                        Text("慢").tag(EdgeMotion?.some(.slow))
                    } label: {
                        EmptyView()
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                } label: {
                    Text("动画")
                    // 始终保留一行说明,避免在档位与自定义之间切换时行高跳动
                    if EdgeMotion.matching(config.slideDurationMS) == nil {
                        (Text("自定义时长") + Text(verbatim: " \(config.slideDurationMS) ms"))
                            .monospacedDigit()
                    } else {
                        Text("窗口滑出、滑回的速度。")
                    }
                }
            }

            Section("外观") {
                Toggle("在边缘显示应用图标", isOn: $config.indicatorShowTab)
                slider("图标大小", value: $config.indicatorIconSize, range: 24...64, unit: "pt")
                    .disabled(!config.indicatorShowTab)
                slider("平时的不透明度", value: percentBinding(\.indicatorOpacity), range: 20...100, unit: "%")
                LabeledContent("颜色") {
                    HStack(spacing: 8) {
                        if config.indicatorUsesCustomColor {
                            ColorPicker("颜色", selection: indicatorColorBinding, supportsOpacity: false)
                                .labelsHidden()
                        }
                        Picker("颜色", selection: $config.indicatorUsesCustomColor) {
                            Text("取自应用图标").tag(false)
                            Text("固定颜色").tag(true)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                Toggle("固定时给窗口描边", isOn: $config.pinnedWindowOutline)
            }

            // 屏幕录制没授权时,镜像固定这一节留在外面:从指示条按 ⌥ 点过来的人
            // (AppDelegate.openInteractionSettings)要一眼看到授权入口,不能先去展开「高级」
            if !screenCaptureAuthorized {
                mirrorSection
            }

            Section {
                SettingsDisclosureRow(
                    title: "高级",
                    summary: "延迟、容差、曲线、动画实现",
                    isExpanded: $advancedExpanded
                ) {
                    slider("悬停展开延迟", value: intBinding(\.hoverDelayMS), range: 0...800, unit: "ms")
                    slider("移出后收起延迟", value: intBinding(\.collapseDwellMS), range: 0...1000, unit: "ms")
                    slider("水平容差", value: $config.hoverToleranceX, range: 0...100, unit: "pt")
                    slider("垂直容差", value: $config.hoverToleranceY, range: 0...100, unit: "pt")
                    HoverTolerancePreview(horizontal: config.hoverToleranceX, vertical: config.hoverToleranceY)
                    slider("滑动时长", value: intBinding(\.slideDurationMS), range: 0...500, unit: "ms")
                    Picker("动画曲线", selection: $config.windowAnimationStyle) {
                        Text("经典").tag(WindowAnimationStyle.classic)
                        Text("线性").tag(WindowAnimationStyle.linear)
                        Text("缓入").tag(WindowAnimationStyle.easeIn)
                        Text("缓出").tag(WindowAnimationStyle.easeOut)
                        Text("系统默认").tag(WindowAnimationStyle.systemDefault)
                        Text("平滑弹簧").tag(WindowAnimationStyle.smoothSpring)
                        Text("快速弹簧").tag(WindowAnimationStyle.snappy)
                        Text("弹性").tag(WindowAnimationStyle.notchDrop)
                    }
                    Picker(selection: $config.windowAnimationBackend) {
                        Text("经典 AX").tag(WindowAnimationBackend.classicAX)
                        Text("实时代理窗口").tag(WindowAnimationBackend.screenCaptureOverlay)
                    } label: {
                        Text("动画实现")
                        if config.windowAnimationBackend == .screenCaptureOverlay, !screenCaptureAuthorized {
                            Text("尚未获得屏幕录制权限,实时代理窗口会自动回退为经典 AX;请先在上方授予屏幕录制权限。")
                                .foregroundStyle(.orange)
                        } else {
                            Text("实时代理窗口需要屏幕录制权限,画面只用于显示,不写入磁盘。")
                        }
                    }
                    HStack {
                        Spacer()
                        Button("恢复默认值") { config.resetEdgeDefaults() }
                    }
                }
            }

            if advancedExpanded, screenCaptureAuthorized {
                mirrorSection
            }
        }
        .formStyle(.grouped)
        .onAppear { refreshScreenCaptureStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshScreenCaptureStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .ledgeSettingsDidShow)) { _ in
            refreshScreenCaptureStatus()
        }
    }

    private func refreshScreenCaptureStatus() {
        screenCaptureAuthorized = MirrorPreviewPanel.isScreenCaptureAuthorized
    }

    private var mirrorSection: some View {
        Section {
            ScreenCapturePermissionRow(onStatusChanged: { screenCaptureAuthorized = $0 })
        } header: {
            Text("镜像固定")
        } footer: {
            Text("按住 ⌥ 点击边缘图标,窗口画面会常驻在屏上,真窗口保持收纳;再按一次取消。")
                .foregroundStyle(.secondary)
        }
    }

    private var currentFeel: EdgeFeel? {
        EdgeFeel.matching(
            hoverDelayMS: config.hoverDelayMS, collapseDwellMS: config.collapseDwellMS,
            toleranceX: config.hoverToleranceX, toleranceY: config.hoverToleranceY
        )
    }

    @ViewBuilder
    private var feelSummary: some View {
        switch currentFeel {
        case .quick: Text("指针一到边缘就展开,离开后很快收起。")
        case .balanced: Text("稍停一下再展开,不容易误触。")
        case .steady: Text("停稳了才展开,离开窗口一会儿也不会收起。")
        case nil: Text("自定义:在「高级」里调过数值。")
        }
    }

    private var feelBinding: Binding<EdgeFeel?> {
        Binding(
            get: { currentFeel },
            set: { feel in
                guard let feel else { return }
                config.hoverDelayMS = feel.hoverDelayMS
                config.collapseDwellMS = feel.collapseDwellMS
                config.hoverToleranceX = feel.tolerance
                config.hoverToleranceY = feel.tolerance
            }
        )
    }

    private var motionBinding: Binding<EdgeMotion?> {
        Binding(
            get: { EdgeMotion.matching(config.slideDurationMS) },
            set: { if let motion = $0 { config.slideDurationMS = motion.milliseconds } }
        )
    }

    /// 0.2–1 的比例配置项接到 20–100 的滑块。滑块的数值显示是 `Int`,
    /// 直接拿 0.2–1 上去只会显示 0 或 1
    private func percentBinding(_ path: ReferenceWritableKeyPath<AppConfig, Double>) -> Binding<Double> {
        Binding(
            get: { config[keyPath: path] * 100 },
            set: { config[keyPath: path] = $0 / 100 }
        )
    }

    /// 十六进制串接到 `ColorPicker`。转不到 sRGB 就**保留原值**——
    /// 写进一个错的颜色比不写更糟,那是用户没法从界面上看出来的错
    private var indicatorColorBinding: Binding<Color> {
        Binding(
            get: { indicatorColor },
            set: { if let hex = NSColor($0).hexString { config.indicatorCustomColor = hex } }
        )
    }

    private var indicatorColor: Color {
        Color(nsColor: NSColor(hexString: config.indicatorCustomColor) ?? .controlAccentColor)
    }

    /// Int 配置项接到 Double 滑块
    private func intBinding(_ path: ReferenceWritableKeyPath<AppConfig, Int>) -> Binding<Double> {
        Binding(
            get: { Double(config[keyPath: path]) },
            set: { config[keyPath: path] = Int($0.rounded()) }
        )
    }

    /// 数值与单位不翻译;定宽右对齐,拖动时数字不会把滑块推来推去
    private func slider(
        _ title: LocalizedStringKey, value: Binding<Double>, range: ClosedRange<Double>, unit: String
    ) -> some View {
        LabeledContent {
            HStack(spacing: 10) {
                Slider(value: value, in: range)
                    .frame(minWidth: 140, maxWidth: 220)
                Text(verbatim: "\(Int(value.wrappedValue.rounded())) \(unit)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 54, alignment: .trailing)
            }
        } label: {
            Text(title)
        }
    }
}

/// 悬停容差的设置内示意图。浅色外框就是运行时判定的缓冲区域;
/// 固定画布高度并按比例缩放,拖动垂直容差滑块时不会把整个表单推来推去。
struct HoverTolerancePreview: View {
    let horizontal: Double
    let vertical: Double

    private let windowWidth: CGFloat = 180
    private let windowHeight: CGFloat = 68
    private let canvasHeight: CGFloat = 180

    var body: some View {
        let safeHorizontal = CGFloat(min(max(horizontal, 0), 100))
        let safeVertical = CGFloat(min(max(vertical, 0), 100))
        let totalWidth = windowWidth + safeHorizontal * 2
        let totalHeight = windowHeight + safeVertical * 2

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("判定区预览")
                Spacer()
                Text(
                    verbatim: "H " + displayValue(horizontal)
                        + " pt · V " + displayValue(vertical) + " pt"
                )
                .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            GeometryReader { proxy in
                let maxW = max(1, proxy.size.width - 24)
                let maxH = max(1, canvasHeight - 20)
                let scale = min(1, min(maxW / totalWidth, maxH / totalHeight))

                ZStack {
                    RoundedRectangle(cornerRadius: 11 * scale, style: .continuous)
                        .fill(Color.accentColor.opacity(0.12))
                        .overlay {
                            RoundedRectangle(cornerRadius: 11 * scale, style: .continuous)
                                .strokeBorder(
                                    Color.accentColor.opacity(0.48),
                                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                                )
                        }
                        .frame(width: totalWidth * scale, height: totalHeight * scale)

                    RoundedRectangle(cornerRadius: 8 * scale, style: .continuous)
                        .fill(Color.accentColor.opacity(0.82))
                        .frame(width: windowWidth * scale, height: windowHeight * scale)
                        .overlay {
                            Text("窗口")
                                .font(.caption)
                                .foregroundStyle(.white)
                        }
                }
                .frame(width: proxy.size.width, height: canvasHeight)
            }
            .frame(height: canvasHeight)

            HStack(spacing: 14) {
                legend(color: Color.accentColor.opacity(0.82), title: "窗口")
                legend(color: Color.accentColor.opacity(0.16), title: "悬停缓冲区")
                Spacer()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            Text("鼠标在浅色区域内时,仍视为停留在窗口上。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("悬停判定区预览"))
        .accessibilityValue(
            Text(
                verbatim: "H " + displayValue(horizontal)
                    + " pt, V " + displayValue(vertical) + " pt"
            )
        )
    }

    private func legend(color: Color, title: LocalizedStringKey) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 12, height: 8)
            Text(title)
        }
    }

    private func displayValue(_ value: Double) -> String {
        String(Int(value.rounded()))
    }
}

/// 权限总表里"没授权"那一格的标记。
struct PermissionMissingMark: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .help(Text("尚未授权"))
            .accessibilityLabel(Text("尚未授权"))
    }
}

struct ScreenCapturePermissionRow: View {
    /// 给了 label = 权限总表里的一行(与「辅助功能」同形);不给 = 功能小节里的即时提示。
    /// 两种长相共用同一份权限判定与授权动作——分两份实现,迟早会变成两个不一致的答案。
    var label: Text?
    var help: Text?
    var requestID = 0
    var onStatusChanged: ((Bool) -> Void)?

    @State private var authorized = MirrorPreviewPanel.isScreenCaptureAuthorized
    /// 本次已经请求过一次。重启提示只在请求之后才有意义——没问过就先说"要重启"是噪音
    @State private var askedOnce = MirrorPreviewPanel.didRequestScreenCaptureAccess
    /// 授权按钮的宿主视图:引导卡片要知道"从哪飞出"
    @State private var grantHost: NSView?

    var body: some View {
        if let label {
            LabeledContent {
                if authorized {
                    Label("已授权", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    HStack(spacing: 6) {
                        PermissionMissingMark()
                        grantButton
                    }
                }
            } label: {
                label
                if let help { help }
                if !authorized, askedOnce { restartHint }
            }
            .onAppear {
                askedOnce = requestID > 0 || MirrorPreviewPanel.didRequestScreenCaptureAccess
                refreshAuthorization()
            }
            .onChange(of: requestID) { _, _ in
                askedOnce = true
                refreshAuthorization()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshAuthorization()
            }
            .onReceive(NotificationCenter.default.publisher(for: .ledgeSettingsDidShow)) { _ in
                refreshAuthorization()
            }
        } else {
            inlineNotice
        }
    }

    private var inlineNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                // 文案不能走三元(会退化成 String 而不查表);SF Symbol 名不是文案,可以
                if authorized {
                    Label("屏幕录制权限已授予", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Label("尚未获得屏幕录制权限,镜像画面不会显示", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
                Spacer()
                if !authorized { grantButton }
            }
            if !authorized, askedOnce { restartHint }
        }
        .onAppear {
            askedOnce = requestID > 0 || MirrorPreviewPanel.didRequestScreenCaptureAccess
            refreshAuthorization()
        }
        .onChange(of: requestID) { _, _ in
            askedOnce = true
            refreshAuthorization()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAuthorization()
        }
        .onReceive(NotificationCenter.default.publisher(for: .ledgeSettingsDidShow)) { _ in
            refreshAuthorization()
        }
    }

    /// 屏幕录制**授权后必须重开 App 才生效**:运行中的进程调 `CGPreflightScreenCaptureAccess()`
    /// 会一直返回 false,系统自己弹的框里也写着 "may not be able to record … until it is quit"。
    private var restartHint: some View {
        Text("已经在系统设置里勾选了?屏幕录制权限要完全退出并重新打开 Ledge 才生效。")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private var grantButton: some View {
        Button("前往系统设置授权") {
            // 起点在点击当刻取:await 之后按钮可能已经因状态变化重排,那时的位置不是用户点的位置
            let origin = PermissionGuide.screenRect(of: grantHost)
            Task {
                askedOnce = true
                if await MirrorPreviewPanel.requestScreenCaptureAccess() {
                    authorized = true
                    onStatusChanged?(true)
                    return
                }
                PermissionGuide.begin(.screenRecording, from: origin)
            }
        }
        .background(SourceViewReader(view: $grantHost))
    }

    private func refreshAuthorization() {
        let next = MirrorPreviewPanel.isScreenCaptureAuthorized
        authorized = next
        onStatusChanged?(next)
    }
}
