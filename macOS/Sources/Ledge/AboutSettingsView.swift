import AppKit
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
/// (实测 macOS 27:跨进程写返回成功却什么也不做)。
struct CapabilityRows: View {
    var body: some View {
        LabeledContent {
            capability(PrivateAPI.isAlphaEffective)
        } label: {
            Text("窗口隐身")
            Text("依赖未公开的系统接口,系统大版本升级后可能失效。")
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
            Label("不可用", systemImage: "xmark.circle.fill")
                .foregroundStyle(.red)
        }
    }
}

/// 「系统 → 诊断」里的调用统计行。
struct MetricsDisclosure: View {
    // MARK: - 诊断(SPEC §12 的指标出口)

    /// 指标要看得到才算数,而"另开一个工具"等于看不到。这里是正式构建下指标的出口;
    /// 原始日志目录在同一节的「日志」行。
    ///
    /// 默认折叠:它回答的是"AX 通道现在健不健康",日常用不上,出问题时才值一屏。
    /// 手动刷新而不是定时:§12 明写不要常驻轮询,而这一页开着的时候通常没人在收纳窗口。
    @State private var metrics: [CallMetrics.Row] = []
    @State private var diagnosticsExpanded = false

    /// 不用 `DisclosureGroup`:它在这个居中的圆角容器里拿到键盘焦点时,焦点环只套住
    /// 三角而不是整行,偏到容器左外侧、从「诊断」两个字上切过去(2026-10-12 macOS 27 实拍;
    /// 08-16 那次换容器形态没能修掉)。自绘一行按钮,焦点环跟着整行走。
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { diagnosticsExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(diagnosticsExpanded ? 90 : 0))
                    Text("调用统计")
                    Spacer(minLength: 0)
                }
                // 焦点环画在内容外缘:留一点上下余量,环才不会压着字
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(diagnosticsExpanded ? Text("已展开") : Text("已折叠"))
            if diagnosticsExpanded {
                diagnosticsTable
            }
        }
        .onAppear { metrics = CallMetrics.shared.snapshot() }
    }

    private var diagnosticsTable: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 表头单独写:列名是面向用户的文案,必须以字面量抵达 `Text` 才查得到表;
            // 走 `metricRow` 那条会经 `String` 参数中转,命中 StringProtocol 重载(SPEC §14)。
            // p50/p95 是术语,不翻译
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
            Button("刷新") { metrics = CallMetrics.shared.snapshot() }
                .padding(.top, 4)
        }
        .padding(.top, 8)
    }

    /// 数据行:分类名与数字一律 `verbatim`——它们是标识符和数值,不该产生翻译键(SPEC §14)
    private func metricRow(
        category: String, operations: String, p50: String, p95: String, failures: String
    ) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: category).frame(width: 150, alignment: .leading)
            Text(verbatim: operations).frame(width: 66, alignment: .trailing)
            Text(verbatim: p50).frame(width: 80, alignment: .trailing)
            Text(verbatim: p95).frame(width: 80, alignment: .trailing)
            Text(verbatim: failures).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.system(.caption, design: .monospaced))
    }
}
