import AppKit
import SwiftUI

// 设置 → 应用:受管应用列表。文案纪律见 SettingsView.swift 头注(SPEC §14)。
//
// 2026-10-16 重做:原先是一张大列表加底部齿槽(+ / − / 添加刚才用的应用)。
// 新用户进来看到的是一大块空白,唯一的添加入口是 + 号背后的文件面板。
// 现在分两节:「已管理」在上,「正在运行」在下,一点就加入;要加没在运行的应用,
// 再走文件面板或直接把 .app 拖进来。

struct AppsSettingsView: View {
    @ObservedObject var config: AppConfig
    @StateObject private var running = RunningApps()

    /// 名字先各取一次再排:比较器里取名字,每次比较都是两次 LaunchServices 查询
    private var managed: [String] {
        config.allowedBundleIDs
            .map { (id: $0, name: AppDisplay.name(for: $0)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map(\.id)
    }

    /// 刚才在用的那个排第一:它是"我想管哪个"最可能的答案(`FrontmostBeforeSettings`)
    private var candidates: [RunningApps.Entry] {
        let recent = FrontmostBeforeSettings.bundleID
        return running.entries
            .filter { !config.allowedBundleIDs.contains($0.bundleID) }
            .sorted { lhs, rhs in
                if (lhs.bundleID == recent) != (rhs.bundleID == recent) { return lhs.bundleID == recent }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    var body: some View {
        Form {
            Section {
                if managed.isEmpty {
                    emptyState
                } else {
                    ForEach(managed, id: \.self) { bundleID in
                        ManagedAppRow(bundleID: bundleID) {
                            config.allowedBundleIDs.remove(bundleID)
                        }
                    }
                }
            } header: {
                Text("已管理")
            } footer: {
                if !managed.isEmpty {
                    Text("把这些应用的窗口拖到屏幕左边或右边,松手就收起;指针移到边缘的图标上会展开。")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                ForEach(candidates) { entry in
                    CandidateRow(entry: entry, isRecent: entry.bundleID == FrontmostBeforeSettings.bundleID) {
                        config.allowedBundleIDs.insert(entry.bundleID)
                    }
                }
                Button("从“应用程序”文件夹选择…") { addViaOpenPanel() }
                    .buttonStyle(.link)
            } header: {
                Text("正在运行")
            }
        }
        .formStyle(.grouped)
        .dropDestination(for: URL.self) { urls, _ in
            add(urls: urls)
            return true
        }
    }

    /// 新用户看到的第一屏:要把整条路径讲完,否则加完仍不知道下一步
    private var emptyState: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "sidebar.right")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 3) {
                Text("还没有应用")
                    .font(.headline)
                Text("在下面选一个正在运行的应用。之后把它的窗口拖到屏幕左边或右边,松手就收起。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
    }

    private func addViaOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return }
        add(urls: panel.urls)
    }

    private func add(urls: [URL]) {
        for url in urls {
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier else { continue }
            config.allowedBundleIDs.insert(id)
        }
    }
}

/// 正在运行、带 Dock 图标的应用(`.regular`)。菜单栏小工具和后台进程没有可收纳的窗口,
/// 列出来只是噪音。随启动 / 退出通知刷新,不轮询。
@MainActor
final class RunningApps: ObservableObject {
    struct Entry: Identifiable, Equatable {
        let bundleID: String
        let name: String
        var id: String { bundleID }
    }

    @Published private(set) var entries: [Entry] = []
    // 只在 init 里写、deinit 里读,不会并发访问
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() {
        refresh()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach(center.removeObserver)
    }

    private func refresh() {
        let own = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        let next = NSWorkspace.shared.runningApplications.compactMap { app -> Entry? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier,
                  id != own, seen.insert(id).inserted else { return nil }
            // 与「已管理」同一个名字来源,否则同一个应用加进去前后换了名字(Notes → 备忘录)
            return Entry(bundleID: id, name: AppDisplay.name(for: id))
        }
        if next != entries { entries = next }
    }
}

private struct ManagedAppRow: View {
    let bundleID: String
    let remove: () -> Void

    var body: some View {
        let installed = AppDisplay.url(for: bundleID) != nil
        HStack(spacing: 10) {
            AppIcon(bundleID: bundleID)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: AppDisplay.name(for: bundleID))
                // 找不到的应用只剩 bundleID 可显示;原先标题和副标题是同一个 ID,
                // 看着像重复而不是"这个应用不在了"
                if !installed {
                    Text("未安装")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button(action: remove) {
                Image(systemName: "minus.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(PressableIconStyle())
            .help(Text("不再管理"))
            .accessibilityLabel(Text("不再管理"))
        }
    }
}

private struct CandidateRow: View {
    let entry: RunningApps.Entry
    let isRecent: Bool
    let add: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            AppIcon(bundleID: entry.bundleID)
            Text(verbatim: entry.name)
            if isRecent {
                Text("刚才在用")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Spacer()
            Button(action: add) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(PressableIconStyle())
            .help(Text("管理这个应用"))
            .accessibilityLabel(Text("管理这个应用"))
        }
    }
}

private struct AppIcon: View {
    let bundleID: String

    var body: some View {
        Group {
            if let icon = AppDisplay.icon(for: bundleID) {
                Image(nsImage: icon).resizable()
            } else {
                Image(systemName: "questionmark.app.dashed")
                    .resizable()
                    .foregroundStyle(.secondary)
                    .padding(3)
            }
        }
        .frame(width: 24, height: 24)
    }
}

/// 图标按钮按下时缩一点:没有边框的按钮,不动就看不出点到了
struct PressableIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
            .contentShape(Rectangle())
    }
}
