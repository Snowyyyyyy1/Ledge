import AppKit
import SwiftUI

extension WindowAnimationStyle {
    /// 设置页预览用的 SwiftUI 近似曲线。只用于示意,真实窗口走 WindowAnimationPathPolicy。
    func previewAnimation(milliseconds: Int) -> Animation {
        guard milliseconds > 0 else { return .linear(duration: 0) }
        let duration = Double(milliseconds) / 1000
        switch self {
        case .classic:
            return .easeInOut(duration: duration)
        case .linear:
            return .linear(duration: duration)
        case .easeIn:
            return .easeIn(duration: duration)
        case .easeOut:
            return .easeOut(duration: duration)
        case .systemDefault:
            return .timingCurve(0.25, 0.1, 0.25, 1, duration: duration)
        case .smoothSpring:
            return .smooth(duration: duration, extraBounce: 0)
        case .snappy:
            return .snappy(duration: duration, extraBounce: 0.1)
        case .notchDrop:
            return .interactiveSpring(duration: duration, extraBounce: 0.25, blendDuration: 0.125)
        }
    }
}

/// 「边缘」页顶部的舞台(2026-10-12,取代原先的固定行为 / 动画 / 指示条外观三张预览卡)。
///
/// 一块深炭灰"屏幕",右缘是收纳态的圆角 App 图标入口;播放时窗口按当前时长与曲线
/// 从边缘滑出。展开后指示条隐藏、固定标签挂在窗口外沿,收起即解除固定——与 SPEC §2 同一套语义。
/// 只拿 AppConfig 的值作画,不接触真实窗口。
struct EdgeStagePreview: View {
    let showIcon: Bool
    let opacity: Double
    let iconSize: Double
    /// `nil` = 跟随应用图标取色,与真实指示条同一条规则(`IconTint`)
    let fixedColor: Color?
    /// 拿受管应用的真实图标来演(最多三个,与真实指示条一样沿边缘排开);
    /// 没装的跳过,一个都没有时退回 Ledge 自己的图标。展开演的是第一个
    let sampleBundleIDs: [String]
    let pinOutline: Bool
    let milliseconds: Int
    let style: WindowAnimationStyle

    @State private var expanded = false
    @State private var pinned = false
    @Environment(\.colorScheme) private var colorScheme

    private var samples: [String] { Array(sampleBundleIDs.lazy.filter { Self.appIcon(for: $0) != nil }.prefix(3)) }

    private func icon(for bundleID: String?) -> NSImage {
        bundleID.flatMap(Self.appIcon) ?? NSApp.applicationIconImage
    }

    /// 与 `tints` 同理:每帧都问一遍 LaunchServices 太贵,按 bundleID 记住(没装的记 nil)
    @MainActor private static var icons: [String: NSImage?] = [:]

    @MainActor private static func appIcon(for bundleID: String) -> NSImage? {
        if let cached = icons[bundleID] { return cached }
        let icon = AppDisplay.icon(for: bundleID)
        icons[bundleID] = icon
        return icon
    }

    /// 拖滑块时每帧都会重算 body,取色要缩图统计,按 bundleID 记住结果
    @MainActor private static var tints: [String: IconTint?] = [:]

    private var color: Color {
        if let fixedColor { return fixedColor }
        let key = samples.first ?? ""
        let tint: IconTint?
        if let cached = Self.tints[key] {
            tint = cached
        } else {
            tint = IconTint.extract(icon: icon(for: samples.first))
            Self.tints[key] = tint
        }
        guard let tint else { return .accentColor }
        return Color(nsColor: tint.color(dark: colorScheme == .dark))
    }

    /// 舞台底色取 App 图标的深炭灰,前景取图标内竖条的米白:设置页里唯一一块品牌色
    private static let stage = Color(red: 0x2B / 255, green: 0x2C / 255, blue: 0x2F / 255)
    private static let ink = Color(red: 0xE8 / 255, green: 0xE6 / 255, blue: 0xE1 / 255)
    private let stageHeight: CGFloat = 132
    private let windowSize = CGSize(width: 220, height: 100)

    private var animation: Animation { style.previewAnimation(milliseconds: milliseconds) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { proxy in
                let width = proxy.size.width
                let height = proxy.size.height
                let side = min(max(CGFloat(iconSize), 24), 64)
                let stack = samples.isEmpty ? [nil] : samples.map(Optional.some)
                let gap: CGFloat = 8
                let stackTop = (height - CGFloat(stack.count) * side - CGFloat(stack.count - 1) * gap) / 2
                let windowX = expanded ? width - windowSize.width - 18 : width + 6
                let windowY = (height - windowSize.height) / 2

                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(
                            colors: [Self.stage.opacity(0.92), Self.stage],
                            startPoint: .top, endPoint: .bottom
                        ))

                    // 贴边细触发线:收纳态唯一常驻的物理入口(SPEC §5),与真实指示条同色
                    Rectangle()
                        .fill(color.opacity(0.25 + 0.5 * opacity))
                        .frame(width: 3, height: height)
                        .offset(x: width - 3)

                    if expanded, pinned, pinOutline {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(color, lineWidth: 3)
                            .frame(width: windowSize.width + 6, height: windowSize.height + 6)
                            .offset(x: windowX - 3, y: windowY - 3)
                            .transition(.opacity)
                    }

                    // 标签在窗口后面一层:贴窗口那一侧被窗口压住,看起来是从窗口里伸出来的
                    if expanded {
                        pinTab
                            .offset(x: windowX - pinTabWidth, y: windowY + 30)
                            .transition(.opacity)
                    }

                    window
                        .offset(x: windowX, y: windowY)

                    if showIcon {
                        ForEach(Array(stack.enumerated()), id: \.offset) { index, bundleID in
                            // 展开的那个让位给窗口,其余的留在边缘
                            if !(expanded && index == 0) {
                                Image(nsImage: icon(for: bundleID))
                                    .resizable()
                                    .interpolation(.high)
                                    .frame(width: side, height: side)
                                    .opacity(opacity)
                                    .offset(x: width - side - 8, y: stackTop + CGFloat(index) * (side + gap))
                                    .transition(.opacity)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                // 深色外观下舞台与窗口底色几乎一样,没有这圈细边就看不出它在哪
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1))
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: togglePlayback)
                .animation(animation, value: expanded)
                .animation(.easeInOut(duration: 0.14), value: pinned)
                .animation(.easeInOut(duration: 0.14), value: showIcon)
            }
            .frame(height: stageHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("边缘预览"))
            .accessibilityValue(stateText)

            HStack(spacing: 14) {
                Button(action: togglePlayback) {
                    if expanded {
                        Label("收起", systemImage: "arrow.right.to.line")
                    } else {
                        Label("展开", systemImage: "arrow.left.to.line")
                    }
                }
                Button {
                    pinned.toggle()
                } label: {
                    if pinned {
                        Label("取消固定", systemImage: "pin.slash")
                    } else {
                        Label("固定", systemImage: "pin")
                    }
                }
                .disabled(!expanded)
                Spacer()
                Text("预览只用当前设置,不碰真实窗口")
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(PressableIconStyle())
            .font(.callout)
        }
    }

    private func togglePlayback() {
        // 收起即解除固定:下一次展开是新的显式意图(SPEC §2)
        if expanded { pinned = false }
        expanded.toggle()
    }

    private var stateText: Text {
        if pinned { return Text("已固定") }
        return expanded ? Text("展开态") : Text("收起态")
    }

    private var window: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color(nsColor: .windowBackgroundColor))
            .overlay(alignment: .topLeading) {
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle().fill(Color.primary.opacity(0.18)).frame(width: 7, height: 7)
                    }
                }
                .padding(9)
            }
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
            .frame(width: windowSize.width, height: windowSize.height)
    }

    /// 舞台没有悬停可演,固定后的伸出态就是要展示的样子;未固定只露一小截
    private var pinTabWidth: CGFloat { pinned ? 30 : SnapGeometry.pinTabPeek }

    /// 展开态的固定标签,与真实的 PinControlPanel 同形:窗口在右边收纳,标签挂在窗口左外沿,
    /// 外侧圆角、贴窗口一侧是平的;固定后填上指示条同一个颜色
    private var pinTab: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: 7, bottomLeadingRadius: 7,
            bottomTrailingRadius: 0, topTrailingRadius: 0, style: .continuous
        )
        .fill(pinned ? color : Self.ink.opacity(0.55))
        .overlay {
            if pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: pinTabWidth, height: 24)
        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
    }
}
