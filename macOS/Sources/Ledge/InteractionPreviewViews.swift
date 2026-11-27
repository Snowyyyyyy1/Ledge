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

/// 预览专用图标降采样缓存:按 64pt Retina 渲染,不缓存 nil,避免新装应用一直落空。
@MainActor
private enum PreviewIconCache {
    private static let icons: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 48
        return c
    }()

    static func icon(for bundleID: String) -> NSImage? {
        let key = bundleID as NSString
        if let hit = icons.object(forKey: key) { return hit }
        guard let raw = AppDisplay.icon(for: bundleID) else { return nil }
        let downsampled = downsample(raw, targetPoints: 64)
        icons.setObject(downsampled, forKey: key)
        return downsampled
    }

    private static func downsample(_ source: NSImage, targetPoints: CGFloat) -> NSImage {
        let size = NSSize(width: targetPoints, height: targetPoints)
        return NSImage(size: size, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            source.draw(in: rect, from: .zero, operation: .copy, fraction: 1)
            return true
        }
    }
}

/// 「边缘」页顶部的交互式预览舞台。
///
/// 一块深炭灰"屏幕",右缘是收纳态的贴边细触发线与圆角 App 图标入口:
/// - 鼠标悬停到右缘按真实 `hoverDelayMS` 展开,离开窗口按 `collapseDwellMS` 收起;
/// - 展开后点击窗口左缘的图钉标签可直接固定 / 取消固定;
/// - 切换预设或曲线时自动轻播一次演示(尊重「减弱动态效果」)。
/// 只拿 AppConfig 的值作画,不接触真实窗口。
struct EdgeStagePreview: View {
    let showIcon: Bool
    let opacity: Double
    let iconSize: Double
    /// `nil` = 跟随应用图标取色,与真实指示条同一条规则(`IconTint`)
    let fixedColor: Color?
    /// 拿受管应用的真实图标来演(按高度自适应最多三个,64pt 下绝不裁切);
    /// 没装的跳过,一个都没有时退回 Ledge 自己的图标。展开演的是第一个
    let sampleBundleIDs: [String]
    let pinOutline: Bool
    let milliseconds: Int
    let style: WindowAnimationStyle
    var railWidth: Double = 3
    var hoverDelayMS: Int = EdgeFeel.balanced.hoverDelayMS
    var collapseDwellMS: Int = EdgeFeel.balanced.collapseDwellMS

    @State private var expanded = false
    @State private var pinned = false
    @State private var hoveringEdge = false
    @State private var hoveringWindow = false
    @State private var hoveringPin = false
    @State private var dwellProgress: CGFloat = 0
    @State private var hoverTask: Task<Void, Never>?
    @State private var dwellTask: Task<Void, Never>?
    @State private var autoPlayTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var envReduceMotion

    private var reduceMotion: Bool {
        envReduceMotion || MotionPolicy.reduceMotion
    }

    private var samples: [String] {
        Array(sampleBundleIDs.lazy.filter { PreviewIconCache.icon(for: $0) != nil }.prefix(3))
    }

    private func icon(for bundleID: String?) -> NSImage {
        bundleID.flatMap(PreviewIconCache.icon) ?? NSApp.applicationIconImage
    }

    /// 舞台底色恒为深炭灰(#2B2C2F),因此图标取色恒按深色表面(`dark: true`)解析,
    /// 避免浅色系统外观下把深色墨迹画到深炭灰舞台上导致对比度崩塌。
    private var resolvedNSAccent: NSColor {
        if let fixedColor { return NSColor(fixedColor) }
        let key = samples.first ?? "com.snowyy.ledge.preview"
        guard let tint = IconTint.cached(key: key, icon: icon(for: samples.first)) else {
            return .controlAccentColor
        }
        return tint.color(dark: true)
    }

    private var color: Color {
        Color(nsColor: resolvedNSAccent)
    }

    /// 舞台底色与前景复用 IconTint 的品牌炭灰与米白常量
    private static var stage: Color {
        let rgb = IconTint.brandCharcoalRGB
        return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
    }
    private static var ink: Color {
        let rgb = IconTint.brandInkRGB
        return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
    }
    private let stageHeight: CGFloat = 136
    private let windowSize = CGSize(width: 220, height: 100)
    private let pinHitSize = CGSize(width: 34, height: 32)

    private var stageAnimation: Animation? {
        reduceMotion ? nil : style.previewAnimation(milliseconds: milliseconds)
    }

    private var clampedRailWidth: CGFloat {
        min(max(CGFloat(railWidth), 2), 8)
    }

    var body: some View {
        let nsAccent = resolvedNSAccent
        let accent = Color(nsColor: nsAccent)
        let pinnedGlyphColor: Color = nsAccent.prefersDarkForeground
            ? Color.black.opacity(0.78)
            : .white

        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { proxy in
                let width = proxy.size.width
                let height = proxy.size.height
                let side = min(max(CGFloat(iconSize), 24), 64)
                let gap: CGFloat = 6
                let allStack = samples.isEmpty ? [nil] : samples.map(Optional.some)
                // 按当前图标边长计算能完整放下的最大个数,64pt 下绝不裁切
                let maxFit = max(1, min(allStack.count, Int((height - 16 + gap) / (side + gap))))
                let stack = Array(allStack.prefix(maxFit))
                let stackTop = (height - CGFloat(stack.count) * side - CGFloat(stack.count - 1) * gap) / 2
                let expandedX = width - windowSize.width - 18
                let windowX = (expanded || reduceMotion) ? expandedX : width + 6
                let windowY = (height - windowSize.height) / 2
                let edgeZoneWidth = max(showIcon ? side + 16 : 24, 34)

                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(LinearGradient(
                            colors: [Self.stage.opacity(0.92), Self.stage],
                            startPoint: .top, endPoint: .bottom
                        ))

                    // 贴边细触发线:与真实 EdgeIndicatorPanel 一致,即使隐藏图标也常驻可触发
                    Rectangle()
                        .fill(accent.opacity(hoveringEdge ? 0.92 : (0.5 * opacity)))
                        .frame(width: clampedRailWidth, height: height)
                        .offset(x: width - clampedRailWidth)

                    if expanded, pinned, pinOutline {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(accent, lineWidth: 2.5)
                            .frame(width: windowSize.width + 5, height: windowSize.height + 5)
                            .offset(x: windowX - 2.5, y: windowY - 2.5)
                            .transition(.opacity)
                    }

                    // 展开态窗口与外沿图钉:始终挂载以便 Reduce Motion 下稳定显隐,非展开态禁用命中
                    ZStack(alignment: .topLeading) {
                        // 固定尺寸 34×32pt 透明命中容器锚定在窗口左缘,避免 7pt→30pt 伸展时自移导致悬停抖动
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            pinTab(accent: accent, pinnedGlyphColor: pinnedGlyphColor)
                        }
                        .frame(width: pinHitSize.width, height: pinHitSize.height, alignment: .trailing)
                        .contentShape(Rectangle())
                        .offset(x: windowX - pinHitSize.width, y: windowY + 26)
                        .opacity(expanded ? 1 : 0)
                        .allowsHitTesting(expanded)
                        .onHover { isOver in
                            hoveringPin = isOver
                            updateExpandedPointerState()
                        }
                        .onTapGesture {
                            pinned.toggle()
                            dwellTask?.cancel()
                        }

                        window
                            .offset(x: windowX, y: windowY)
                            .onHover { isOver in
                                hoveringWindow = isOver
                                updateExpandedPointerState()
                            }
                    }
                    .opacity(reduceMotion ? (expanded ? 1 : 0) : 1)
                    .allowsHitTesting(expanded)

                    // 边缘图标层(含品牌描边与悬停等待进度环)
                    if showIcon {
                        ForEach(Array(stack.enumerated()), id: \.offset) { index, bundleID in
                            if !(expanded && index == 0) {
                                stageIcon(
                                    image: icon(for: bundleID),
                                    side: side,
                                    accent: accent,
                                    isPrimary: index == 0
                                )
                                .offset(x: width - side - 8, y: stackTop + CGFloat(index) * (side + gap))
                                .transition(.opacity)
                            }
                        }
                    }

                    // 透明右侧悬停触发带:未展开时响应真实 hoverDelayMS
                    if !expanded {
                        Color.clear
                            .frame(width: edgeZoneWidth, height: height)
                            .contentShape(Rectangle())
                            .offset(x: width - edgeZoneWidth)
                            .onHover { handleEdgeHover($0) }
                            .onTapGesture { togglePlayback() }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                // 深色外观下舞台与窗口底色几乎一样,没有这圈细边就看不出它在哪
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12))
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: togglePlayback)
                .animation(stageAnimation, value: expanded)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.14), value: pinned)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.14), value: hoveringPin)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.14), value: showIcon)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.14), value: hoveringEdge)
            }
            .frame(height: stageHeight)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("边缘预览"))
            .accessibilityValue(stateText)
            .onChange(of: expanded) { _, isNowExpanded in
                if isNowExpanded {
                    hoveringEdge = false
                    dwellProgress = 0
                } else {
                    hoveringPin = false
                    hoveringWindow = false
                }
            }
            .onChange(of: style) { _, _ in scheduleAutoPreview() }
            .onChange(of: milliseconds) { _, _ in scheduleAutoPreview() }
            .onDisappear { cancelAllTasks() }

            HStack(spacing: 8) {
                Button(action: togglePlayback) {
                    if expanded {
                        Label("收起", systemImage: "arrow.right.to.line")
                    } else {
                        Label("展开", systemImage: "arrow.left.to.line")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    pinned.toggle()
                    dwellTask?.cancel()
                } label: {
                    if pinned {
                        Label("取消固定", systemImage: "pin.slash")
                    } else {
                        Label("固定", systemImage: "pin")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!expanded)

                Spacer()
                Text("悬停右缘或点击试用,不碰真实窗口")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func stageIcon(image: NSImage, side: CGFloat, accent: Color, isPrimary: Bool) -> some View {
        let active = hoveringEdge && isPrimary
        let inset = side * 0.098
        let shapeSide = max(1, side - inset * 2)
        let corner = shapeSide * 0.225

        return ZStack {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: side, height: side)

            // 品牌墨色细描边(与 EdgeIndicatorPanel.swift 同款比例与配色)
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Self.ink.opacity(active ? 0.78 : 0.32), lineWidth: active ? 1.5 : 1)
                .frame(width: shapeSide, height: shapeSide)

            // 悬停等待进度环(hoverDelayMS >= 80 且未开启减弱动态效果时显示)
            if isPrimary && dwellProgress > 0 && !reduceMotion {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .trim(from: 0, to: dwellProgress)
                    .stroke(accent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: shapeSide + 2, height: shapeSide + 2)
            }
        }
        .scaleEffect(active && !reduceMotion ? 1.02 : 1)
        .opacity(active ? 1 : opacity)
    }

    private func handleEdgeHover(_ isOver: Bool) {
        hoveringEdge = isOver
        hoverTask?.cancel()
        hoverTask = nil
        if !isOver {
            dwellProgress = 0
            return
        }
        guard !expanded else { return }
        let delay = max(0, hoverDelayMS)
        if delay == 0 {
            expanded = true
            updateExpandedPointerState()
            return
        }
        if delay >= 80 && !reduceMotion {
            dwellProgress = 0
            withAnimation(.linear(duration: Double(delay) / 1000)) {
                dwellProgress = 1
            }
        }
        hoverTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(delay))
            } catch {
                return
            }
            guard hoveringEdge, !expanded else { return }
            dwellProgress = 0
            hoveringEdge = false
            expanded = true
            // 鼠标可能仍停在窗口右侧 18pt 缝隙里:立即启动移出看守,避免永不收起
            updateExpandedPointerState()
        }
    }

    private func updateExpandedPointerState() {
        dwellTask?.cancel()
        dwellTask = nil
        guard expanded, !pinned else { return }
        guard !hoveringWindow, !hoveringPin else { return }
        let dwell = max(80, collapseDwellMS)
        dwellTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(dwell))
            } catch {
                return
            }
            guard expanded, !pinned, !hoveringWindow, !hoveringPin else { return }
            expanded = false
        }
    }

    private func scheduleAutoPreview() {
        guard !reduceMotion else { return }
        autoPlayTask?.cancel()
        autoPlayTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(240))
            } catch {
                return
            }
            guard !pinned else { return }
            if expanded {
                expanded = false
                try? await Task.sleep(for: .milliseconds(max(180, milliseconds + 80)))
                guard !Task.isCancelled else { return }
                expanded = true
            } else {
                expanded = true
                try? await Task.sleep(for: .milliseconds(max(650, milliseconds + 500)))
                guard !Task.isCancelled, !pinned, !hoveringWindow, !hoveringPin else { return }
                expanded = false
            }
        }
    }

    private func cancelAllTasks() {
        hoverTask?.cancel()
        hoverTask = nil
        dwellTask?.cancel()
        dwellTask = nil
        autoPlayTask?.cancel()
        autoPlayTask = nil
    }

    private func togglePlayback() {
        cancelAllTasks()
        dwellProgress = 0
        // 收起即解除固定:下一次展开是新的显式意图(SPEC §2)
        if expanded {
            pinned = false
            hoveringPin = false
            hoveringWindow = false
        } else {
            hoveringEdge = false
        }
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

    /// 悬停在图钉上或已固定时伸出;未固定且未悬停只露一小截
    private var pinTabWidth: CGFloat { (pinned || hoveringPin) ? 30 : SnapGeometry.pinTabPeek }

    /// 展开态的固定标签,与真实的 PinControlPanel 同形:窗口在右边收纳,标签挂在窗口左外沿,
    /// 外侧圆角、贴窗口一侧是平的;固定后填上指示条同一个颜色并按亮度选前景墨色
    private func pinTab(accent: Color, pinnedGlyphColor: Color) -> some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 7, bottomLeadingRadius: 7,
            bottomTrailingRadius: 0, topTrailingRadius: 0, style: .continuous
        )
        return shape
            .fill(pinned ? accent : Self.ink.opacity(hoveringPin ? 0.88 : 0.55))
            .overlay(alignment: .leading) {
                if !pinned {
                    Rectangle()
                        .fill(accent.opacity(hoveringPin ? 0.92 : 0.85))
                        .frame(width: 2)
                }
            }
            .overlay {
                if pinned || hoveringPin {
                    Image(systemName: pinned ? "pin.fill" : "pin")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(pinned ? pinnedGlyphColor : Self.stage)
                }
            }
            .clipShape(shape)
            .frame(width: pinTabWidth, height: 24)
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
    }
}
