import AppKit
import SwiftUI

// 设置 → 应用:受管应用列表。文案纪律见 SettingsView.swift 头注(SPEC §14)。
// 「已管理」在上,「正在运行」在下,一点就加入;要加没在运行的应用,走文件面板或直接把 .app 拖进来。

struct AppsSettingsView: View {
    @ObservedObject var config: AppConfig
    @StateObject private var running = RunningApps()
    @State private var recentBundleID = FrontmostBeforeSettings.bundleID
    @State private var searchText = ""
    @State private var isDropTargeted = false
    @State private var lastRemoved: (bundleID: String, name: String)?
    @State private var hoveringUndoToast = false
    @State private var undoTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var envReduceMotion
    @Environment(\.accessibilityReduceTransparency) private var envReduceTransparency

    private var reduceMotion: Bool { envReduceMotion || MotionPolicy.reduceMotion }
    private var reduceTransparency: Bool { envReduceTransparency || MotionPolicy.reduceTransparency }

    /// 名字先各取一次再排:走 AppDisplay 有界缓存
    private var managed: [String] {
        config.allowedBundleIDs
            .map { (id: $0, name: AppDisplay.name(for: $0)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map(\.id)
    }

    /// 刚才在用的那个排第一:它是"我想管哪个"最可能的答案(`FrontmostBeforeSettings`)
    private var candidates: [RunningApps.Entry] {
        let recent = recentBundleID
        return running.entries
            .filter { !config.allowedBundleIDs.contains($0.bundleID) }
            .sorted { lhs, rhs in
                if (lhs.bundleID == recent) != (rhs.bundleID == recent) { return lhs.bundleID == recent }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// O(1) 判断是否显示搜索栏,避免在 body 顶部重复排序 `managed` 与 `candidates`
    private var showSearchBar: Bool {
        config.allowedBundleIDs.count + running.entries.count > 6 || !searchText.isEmpty
    }

    private var filteredManaged: [String] {
        guard !trimmedQuery.isEmpty else { return managed }
        return managed.filter { id in
            AppDisplay.name(for: id).localizedCaseInsensitiveContains(trimmedQuery)
                || id.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private var filteredCandidates: [RunningApps.Entry] {
        guard !trimmedQuery.isEmpty else { return candidates }
        return candidates.filter { entry in
            entry.name.localizedCaseInsensitiveContains(trimmedQuery)
                || entry.bundleID.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Form {
                if showSearchBar {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            TextField("搜索应用", text: $searchText)
                                .textFieldStyle(.plain)
                            if !searchText.isEmpty {
                                Button {
                                    searchText = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(PressableIconStyle())
                                .accessibilityLabel(Text("清除搜索"))
                            }
                        }
                    }
                }

                Section {
                    if managed.isEmpty {
                        emptyState
                    } else if filteredManaged.isEmpty {
                        HStack {
                            Text("没有匹配的已管理应用")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("清除搜索") { searchText = "" }
                                .buttonStyle(.link)
                        }
                    } else {
                        ForEach(filteredManaged, id: \.self) { bundleID in
                            ManagedAppRow(bundleID: bundleID) {
                                removeApp(bundleID)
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
                    if !trimmedQuery.isEmpty && filteredCandidates.isEmpty {
                        HStack {
                            Text("没有匹配的运行中应用")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("清除搜索") { searchText = "" }
                                .buttonStyle(.link)
                        }
                    } else {
                        ForEach(filteredCandidates) { entry in
                            CandidateRow(entry: entry, isRecent: entry.bundleID == recentBundleID) {
                                addApp(entry.bundleID)
                            }
                        }
                    }
                    Button("从“应用程序”文件夹选择…") { addViaOpenPanel() }
                        .buttonStyle(.link)
                } header: {
                    Text("正在运行")
                }
            }
            .formStyle(.grouped)
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.08))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    Color.accentColor,
                                    style: StrokeStyle(lineWidth: 2, dash: [6, 4])
                                )
                        }
                        .padding(10)
                        .allowsHitTesting(false)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                add(urls: urls) > 0
            } isTargeted: { targeted in
                isDropTargeted = targeted
            }

            if let removed = lastRemoved {
                undoToast(for: removed)
                    .padding(.bottom, 14)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.16), value: lastRemoved?.bundleID)
        .onAppear {
            running.start()
            recentBundleID = FrontmostBeforeSettings.bundleID
        }
        .onReceive(NotificationCenter.default.publisher(for: .ledgeSettingsDidShow)) { _ in
            recentBundleID = FrontmostBeforeSettings.bundleID
            running.refreshNow()
        }
        .onDisappear {
            undoTask?.cancel()
            undoTask = nil
            lastRemoved = nil
            hoveringUndoToast = false
            running.stop()
        }
    }

    private func addApp(_ bundleID: String) {
        if lastRemoved?.bundleID == bundleID {
            undoTask?.cancel()
            undoTask = nil
            lastRemoved = nil
            hoveringUndoToast = false
        }
        config.allowedBundleIDs.insert(bundleID)
    }

    private func removeApp(_ bundleID: String) {
        let name = AppDisplay.name(for: bundleID)
        config.allowedBundleIDs.remove(bundleID)
        lastRemoved = (bundleID: bundleID, name: name)
        scheduleUndoDismiss(for: bundleID)
    }

    private func scheduleUndoDismiss(for bundleID: String) {
        undoTask?.cancel()
        guard !hoveringUndoToast else {
            undoTask = nil
            return
        }
        undoTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
            if lastRemoved?.bundleID == bundleID, !hoveringUndoToast {
                lastRemoved = nil
            }
        }
    }

    private func undoToast(for removed: (bundleID: String, name: String)) -> some View {
        HStack(spacing: 10) {
            Text("已停止管理")
                .foregroundStyle(.secondary)
            Text(verbatim: removed.name)
                .fontWeight(.medium)
                .lineLimit(1)
            Button("撤销") {
                addApp(removed.bundleID)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background {
            if reduceTransparency {
                Capsule().fill(Color(nsColor: .windowBackgroundColor))
            } else {
                Capsule().fill(.regularMaterial)
            }
        }
        .overlay {
            Capsule().strokeBorder(Color.primary.opacity(reduceTransparency ? 0.24 : 0.14), lineWidth: 0.75)
        }
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .onHover { isOver in
            hoveringUndoToast = isOver
            if isOver {
                undoTask?.cancel()
                undoTask = nil
            } else if let current = lastRemoved {
                scheduleUndoDismiss(for: current.bundleID)
            }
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
        _ = add(urls: panel.urls)
    }

    @discardableResult
    private func add(urls: [URL]) -> Int {
        var added = 0
        for url in urls {
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier else { continue }
            if config.allowedBundleIDs.insert(id).inserted {
                added += 1
            }
        }
        return added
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
    // 只在主线程 start/stop 与 deinit 里访问
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    init() {
        start()
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach(center.removeObserver)
    }

    func start() {
        refreshNow()
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshNow() }
            })
        }
    }

    func stop() {
        guard !observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.forEach(center.removeObserver)
        observers.removeAll()
    }

    func refreshNow() {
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
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(RowActionIconStyle())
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
                    .font(.system(size: 16))
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(RowActionIconStyle())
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

/// 列表行上的 28×28pt 图标动作按钮:带圆形悬停底色与轻压回弹(单一 0.96 缩放通道)
private struct RowActionIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration)
    }

    private struct BodyView: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var envReduceMotion

        private var reduceMotion: Bool { envReduceMotion || MotionPolicy.reduceMotion }

        var body: some View {
            configuration.label
                .frame(width: 28, height: 28)
                .background {
                    Circle().fill(Color.primary.opacity(hovering ? 0.08 : 0))
                }
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.13), value: configuration.isPressed)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.12), value: hovering)
                .contentShape(Circle())
                .onHover { hovering = $0 }
        }
    }
}

/// 无边框图标按钮:按下时轻缩至 0.96 给出触觉回执
struct PressableIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration)
    }

    private struct BodyView: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.accessibilityReduceMotion) private var envReduceMotion

        private var reduceMotion: Bool { envReduceMotion || MotionPolicy.reduceMotion }

        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
                .animation(reduceMotion ? nil : MotionPolicy.swiftUIEaseOut(duration: 0.13), value: configuration.isPressed)
                .contentShape(Rectangle())
        }
    }
}
