import ApplicationServices
import SwiftUI

// 设置 → 系统:权限、快捷键、通用、更新、诊断、关于(2026-10-12 三区重构:
// 原「通用」「关于」两页与交互页的快捷键节合并到这里)。文案纪律见 SettingsView.swift 头注(SPEC §14)。

struct SystemSettingsView: View {
    @ObservedObject var config: AppConfig
    /// 授权按钮的宿主视图:引导卡片要知道"从哪飞出"
    @State private var axButtonHost: NSView?
    @State private var accessibilityGranted = AXIsProcessTrusted()
    @State private var launchAtLoginState = LaunchAtLogin.state

    var body: some View {
        Form {
            permissionSection
            HotkeySettingsSection(config: config)
            Section("通用") {
                Toggle(isOn: Binding(
                    get: { launchAtLoginState.isOn },
                    set: { requested in
                        _ = LaunchAtLogin.apply(requested)
                        refreshLaunchAtLoginStatus()
                    }
                )) {
                    Text("登录时启动")
                    // 只有系统没照做时才说话;正常状态下开关本身就是答案
                    switch launchAtLoginState {
                    case .requiresApproval: Text("等待系统批准:在“系统设置 › 通用 › 登录项”里打开 Ledge。")
                    case .notFound: Text("系统找不到 Ledge 的登录项,请把 Ledge 移到“应用程序”文件夹后再试。")
                    case .enabled, .notRegistered, .unknown: EmptyView()
                    }
                }
                Toggle(isOn: $config.showInMenuBar) {
                    Text("在菜单栏显示图标")
                    if !config.showInMenuBar {
                        Text("关闭后,要从访达重新打开 Ledge 才能回到设置。")
                    }
                }
                Picker("语言", selection: $config.language) {
                    // 语言名用各自的语言书写,不进本地化
                    ForEach(AppLanguage.allCases) { Text(verbatim: $0.title).tag($0) }
                }
                if config.language != config.launchLanguage {
                    LabeledContent {
                        Button("立即重启") { LaunchAtLogin.relaunch() }
                    } label: {
                        Text("重新启动后生效。")
                            .foregroundStyle(.orange)
                    }
                }
            }
            Section("更新") {
                Picker("自动检查更新", selection: $config.updateCheckFrequency) {
                    ForEach(UpdateCheckFrequency.allCases) { Text(verbatim: $0.title).tag($0) }
                }
                // 改完立即生效,不必重启:Sparkle 的排程是活的
                .onChange(of: config.updateCheckFrequency) { _, frequency in
                    UpdaterService.shared.apply(frequency: frequency)
                }
                LabeledContent {
                    Button("立即检查") { UpdaterService.shared.checkNow() }
                        .disabled(UpdaterService.shared.availability != .available)
                } label: {
                    Text("检查新版本")
                    // 按钮变灰而不说明原因,只会让人以为坏了
                    if let reason = UpdaterService.shared.availability.reason {
                        Text(verbatim: reason)
                    }
                }
            }
            Section("诊断") {
                // 首崩弹窗里选"不上传"后,改主意的路只有这里——没有这行,
                // "从不"就成了要 defaults write 才能撤销的单行道(SPEC §16)
                Picker(selection: $config.crashReportConsent) {
                    ForEach(CrashReportConsent.allCases) { Text(verbatim: $0.title).tag($0) }
                } label: {
                    Text("崩溃报告")
                    Text("只上传结构化崩溃摘要(版本、系统版本、指纹与次数),不上传原始 .ips 文件、日志、窗口标题或剪贴板。")
                }
                // 同意变更的管线反应在 AppConfig.didSet(结构性单一漏斗)——
                // 这里不再挂 onChange:它只在本页存在时活着,弹窗里的程序化赋值走不到
                LabeledContent("日志") {
                    // 用户报问题时能拿出来的东西:发布版此前 print 进黑洞,日志门面落地后才有这份文件
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([AppLog.logDirectory])
                    }
                }
                CapabilityRows()
                MetricsDisclosure()
            }
            Section {
                AboutSummary()
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshAccessibilityStatus()
            refreshLaunchAtLoginStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAccessibilityStatus()
            refreshLaunchAtLoginStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: .ledgeSettingsDidShow)) { _ in
            refreshAccessibilityStatus()
            refreshLaunchAtLoginStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: AXExecutor.permissionLost)) { _ in
            refreshAccessibilityStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: AXExecutor.permissionRestored)) { _ in
            refreshAccessibilityStatus()
        }
    }

    private var permissionSection: some View {
        Section("权限") {
            LabeledContent {
                if accessibilityGranted {
                    Label("已授权", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    HStack(spacing: 6) {
                        PermissionMissingMark()
                        Button("前往系统设置授权") {
                            PermissionGuide.begin(.accessibility, from: PermissionGuide.screenRect(of: axButtonHost))
                        }
                        .background(SourceViewReader(view: $axButtonHost))
                    }
                }
            } label: {
                Text("辅助功能")
                if !accessibilityGranted {
                    Text("收纳和展开其他应用的窗口都需要这项权限。")
                }
            }
            ScreenCapturePermissionRow(
                label: Text("屏幕录制"),
                help: Text("镜像固定和实时代理动画要用;画面只用于显示,不写入磁盘。")
            )
        }
    }

    private func refreshAccessibilityStatus() {
        accessibilityGranted = AXIsProcessTrusted()
    }

    private func refreshLaunchAtLoginStatus() {
        launchAtLoginState = LaunchAtLogin.state
        let actual = launchAtLoginState.isOn
        if config.launchAtLogin != actual {
            config.launchAtLogin = actual
        }
    }
}

// MARK: - 快捷键(原交互页的一节,2026-10-12 搬到「系统」)

struct HotkeySettingsSection: View {
    @ObservedObject var config: AppConfig
    @ObservedObject private var hotkeyStatus = GlobalHotkeys.Status.shared

    private var isDefaultHotkeys: Bool {
        config.revealHotkeyEnabled && config.revealHotkey == .optionCommandS
            && config.stowHotkeyEnabled && config.stowHotkey == .optionCommandBackslash
    }

    var body: some View {
        Section {
            hotkeyRow(
                choice: choiceBinding(enabled: \.revealHotkeyEnabled, hotkey: \.revealHotkey),
                state: hotkeyStatus.state(for: .reveal, enabled: config.revealHotkeyEnabled, choice: config.revealHotkey)
            ) {
                Text("唤回收纳的窗口")
                Text("收了多个时,连按会在它们之间轮转。")
            }
            hotkeyRow(
                choice: choiceBinding(enabled: \.stowHotkeyEnabled, hotkey: \.stowHotkey),
                state: hotkeyStatus.state(for: .stow, enabled: config.stowHotkeyEnabled, choice: config.stowHotkey)
            ) {
                Text("收纳当前窗口")
                Text("不用先把应用加进列表;再按一次放回原处。")
            }
            if !isDefaultHotkeys {
                HStack {
                    Spacer()
                    Button("恢复默认快捷键") { config.resetHotkeyDefaults() }
                }
            }
        } header: {
            Text("快捷键")
        } footer: {
            if config.revealHotkeyEnabled, config.stowHotkeyEnabled,
               config.revealHotkey == config.stowHotkey {
                Text("两个动作需要不同的快捷键。请选择另一个组合。")
                    .foregroundStyle(.orange)
            }
        }
    }

    /// 开关并进选择器:「关闭」就是第一个选项。原先每个快捷键是开关 + 选择器 + 一张状态卡,
    /// 而状态卡在正常情况下只是在重复"已生效"
    private func hotkeyRow<Label: View>(
        choice: Binding<GlobalHotkeys.Choice?>, state: GlobalHotkeys.RegistrationState,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Picker(selection: choice) {
            Text("关闭").tag(GlobalHotkeys.Choice?.none)
            Divider()
            ForEach(GlobalHotkeys.Choice.allCases) { option in
                // 组合键符号(⌥⌘S)是符号不是文案,不进本地化
                Text(verbatim: option.display).tag(GlobalHotkeys.Choice?.some(option))
            }
        } label: {
            label()
            // 只在真正出问题时说话;组内重复由页脚统一提示,不在单行误报"被别的应用占用"
            switch state {
            case .occupiedByOtherApp:
                Text("这个组合被别的应用占用了,换一个试试。").foregroundStyle(.orange)
            case .failed:
                Text("没能注册这个快捷键,换一个组合,或先关闭再重新选择。").foregroundStyle(.orange)
            case .duplicateBinding, .registered, .disabled, .notRunning:
                EmptyView()
            }
        }
    }

    private func choiceBinding(
        enabled: ReferenceWritableKeyPath<AppConfig, Bool>,
        hotkey: ReferenceWritableKeyPath<AppConfig, GlobalHotkeys.Choice>
    ) -> Binding<GlobalHotkeys.Choice?> {
        Binding(
            get: { config[keyPath: enabled] ? config[keyPath: hotkey] : nil },
            set: { choice in
                if let choice {
                    config[keyPath: hotkey] = choice
                    config[keyPath: enabled] = true
                } else {
                    config[keyPath: enabled] = false
                }
            }
        )
    }
}
