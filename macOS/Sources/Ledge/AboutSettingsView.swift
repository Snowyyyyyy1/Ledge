import AppKit
import ApplicationServices
import SwiftUI

// 设置 → 系统 的关于头与调用统计(2026-10-12 三区重构前是独立的「关于」页)。
// 文案纪律见 SettingsView.swift 头注(SPEC §14)。

/// 「系统」页最下面的关于行:图标、名字、版本、一句话。
struct AboutSummary: View {
    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "Ledge")
                        .font(.headline)
                    Text(verbatim: version)
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text("把窗口收到屏幕边缘,需要时再叫回来。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 系统能力自检:回答"我这台机器升级后还能用吗"。
/// 报的是**实测**结果,不是"符号解析到了"——后者恒为真,等于什么都没说
/// (实测 macOS 27:跨进程写返回成功却什么也不做,几何移出才是主链路)。
struct CapabilityRows: View {
    var body: some View {
        LabeledContent {
            capability(PrivateAPI.isAlphaEffective)
        } label: {
            Text("窗口隐藏方式")
            if PrivateAPI.isAlphaEffective == false {
                Text("跨进程透明度接口在当前系统未生效,Ledge 已自动使用几何移出方式收纳窗口。")
            } else {
                Text("依赖未公开的系统接口,系统大版本升级后可能失效。")
            }
        }
    }

    /// `nil` = 本次启动还没收纳过窗口,无从实测
    @ViewBuilder
    private func capability(_ value: Bool?) -> some View {
        // 三元表达式会把字面量推导成 String,命中 StringProtocol 重载而不查表——
        // 必须拆成独立的 Text 字面量(SPEC §14)
        if value == nil {
            Label("收纳一次后检测", systemImage: "questionmark.circle")
                .foregroundStyle(.secondary)
        } else if value! {
            Label("可用", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else {
            // 几何移出本身是 SPEC §3 的完整方案,不该用红色错误图标误导用户以为应用坏了
            Label("几何隐藏模式", systemImage: "info.circle")
                .foregroundStyle(.secondary)
        }
    }
}

/// 「系统 → 诊断」里的调用统计行。
struct MetricsDisclosure: View {
    // MARK: - 诊断(SPEC §12 的指标出口)

    @State private var metrics: [CallMetrics.Row] = []
    @State private var diagnosticsExpanded = false
    @State private var lastRefreshedAt: Date?
    @State private var copiedFeedback = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        SettingsDisclosureRow(title: "调用统计", isExpanded: $diagnosticsExpanded) {
            diagnosticsTable
        }
        .onAppear { refreshMetrics() }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
            copiedFeedback = false
        }
    }

    private func refreshMetrics() {
        metrics = CallMetrics.shared.snapshot()
        lastRefreshedAt = Date()
    }

    private func copyDiagnosticsSummary() {
        let summary = buildRedactedDiagnosticsSummary()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        copiedFeedback = true
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1500))
            } catch {
                return
            }
            copiedFeedback = false
        }
    }

    /// 严格脱敏的诊断摘要(SPEC §12):不含任何窗口标题、bundleID 列表、路径或剪贴板内容。
    private func buildRedactedDiagnosticsSummary() -> String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let config = AppConfig.shared
        let alphaState: String
        if let effective = PrivateAPI.isAlphaEffective {
            alphaState = effective ? "effective" : "geometry-only"
        } else {
            alphaState = "unprobed"
        }
        var lines: [String] = [
            "Ledge Diagnostics Summary",
            "Version: \(short) (\(build))",
            "macOS: \(os)",
            "Displays: \(NSScreen.screens.count)",
            "Accessibility: \(AXIsProcessTrusted() ? "granted" : "missing")",
            "ScreenRecording: \(MirrorPreviewPanel.isScreenCaptureAuthorized ? "granted" : "missing")",
            "Hiding: \(alphaState)",
            "ManagedAppsCount: \(config.allowedBundleIDs.count)",
            "Feel: hoverDelay=\(config.hoverDelayMS)ms dwell=\(config.collapseDwellMS)ms tol=\(Int(config.hoverToleranceX))x\(Int(config.hoverToleranceY))pt",
            "Animation: backend=\(config.windowAnimationBackend.rawValue) style=\(config.windowAnimationStyle.rawValue) duration=\(config.slideDurationMS)ms",
            "ReduceMotion: \(MotionPolicy.reduceMotion)",
            "",
            "CallMetrics:",
        ]
        if metrics.isEmpty {
            lines.append("  (none)")
        } else {
            for row in metrics {
                let fail = row.failureRate.map { String(format: "%d (%.0f%%)", row.failures, $0 * 100) } ?? "—"
                lines.append("  \(row.label): ops=\(row.operations) p50=\(CallMetrics.millis(row.p50)) p95=\(CallMetrics.millis(row.p95)) fail=\(fail)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private var diagnosticsTable: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 表头单独写:列名是面向用户的文案,必须以字面量抵达 `Text` 才查得到表(SPEC §14)
            HStack(spacing: 0) {
                Text("分类").frame(width: 150, alignment: .leading)
                Text("调用").frame(width: 66, alignment: .trailing)
                Text(verbatim: "p50").frame(width: 80, alignment: .trailing)
                Text(verbatim: "p95").frame(width: 80, alignment: .trailing)
                Text("失败").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .font(.system(.caption, design: .monospaced))
            .foregroundStyle(.secondary)
            Divider()
            if metrics.isEmpty {
                Text("本次运行还没有记录到调用").font(.caption).foregroundStyle(.secondary)
            }
            // 分类数由代码里的 label 决定(约十几个),而这一行嵌在「系统」页的长表单里——
            // 不封高度的话展开就把版本号和能力自检顶出窗口
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(metrics, id: \.label) { row in
                        metricRow(
                            category: row.label,
                            operations: "\(row.operations)",
                            p50: CallMetrics.millis(row.p50),
                            p95: CallMetrics.millis(row.p95),
                            failures: row.failureRate.map {
                                String(format: "%d (%.0f%%)", row.failures, $0 * 100)
                            } ?? "—"
                        )
                    }
                }
            }
            .frame(maxHeight: 160)

            HStack(spacing: 10) {
                Button("刷新") { refreshMetrics() }
                Button {
                    copyDiagnosticsSummary()
                } label: {
                    // 隐藏占位保留按钮宽度,切到「已拷贝」时不引起同行元素位移
                    ZStack {
                        Text("拷贝诊断摘要").hidden()
                        if copiedFeedback {
                            Label("已拷贝", systemImage: "checkmark")
                        } else {
                            Text("拷贝诊断摘要")
                        }
                    }
                }
                .animation(MotionPolicy.reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.12), value: copiedFeedback)
                Spacer()
                if let lastRefreshedAt {
                    HStack(spacing: 4) {
                        Text("上次刷新")
                        Text(verbatim: Self.timeFormatter.string(from: lastRefreshedAt))
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        }
        .padding(.top, 8)
    }

    /// 数据行:分类名与数字一律 `verbatim`——它们是标识符和数值,不该产生翻译键(SPEC §14)
    private func metricRow(
        category: String, operations: String, p50: String, p95: String, failures: String
    ) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: category)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(Text(verbatim: category))
                .frame(width: 150, alignment: .leading)
            Text(verbatim: operations).frame(width: 66, alignment: .trailing)
            Text(verbatim: p50).frame(width: 80, alignment: .trailing)
            Text(verbatim: p95).frame(width: 80, alignment: .trailing)
            Text(verbatim: failures).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(.caption, design: .monospaced))
    }
}
