import AppKit

// Ledge 公布"它占了屏幕边上哪几段",给同一条边上的其他 App(目前是 Eave)避让。
// 后半段是反方向:读 Eave 公布的段,交给 `SnapGeometry.deriveSegments` 让开(SPEC §10)。
//
// 为什么要公布,而不让对方看 Ledge 的窗口:窗口展开时 Ledge 会把边上的指示条收起来,
// 那一段边上就没有 Ledge 的窗口了,只有别的 App 的窗口贴着边。对方按窗口去猜,
// 会把展开中、固定中的那一段当成空的,在上面画线、滑出自己的面板。
//
// 契约(对方只依赖这一节):
// - 数据:本 App 偏好域(`Bundle.main.bundleIdentifier`,正式版是 com.snowyy.ledge)里的
//   `LedgeEdgeTerritory`,一个字典:
//     pid: Int            写入它的 Ledge 进程;对方要核对这个进程还活着,崩溃会留下旧数据
//     railWidth: Double   本进程指示条细线的宽度(设置里的"细线宽度")。没有任何段时也写,
//                         对方画自己的细边时照它对齐;Debug 与正式版各写各的,读哪个域就跟哪个
//     rails: [[String: Any]]  每段一项:edge("left"/"right")、state("stowed"/"expanded")、
//                             x、y、width、height(Double);id(Int,窗口号)在窗口还认得时写。
//                             同一个窗口收着、展开、换段,id 都不变:对方靠它认出"这个窗口刚展开",
//                             只比位置会把让边重排误认成新的展开
// - 坐标:全局显示坐标,原点在主屏左上角、y 向下,与 CGWindowList 的 kCGWindowBounds 相同。
//   x/width 是贴着物理屏幕边的那一列(宽度等于指示条细线宽度),y/height 是这段在边上的范围。
// - 变化:每次内容变了,发分布式通知 `com.snowyy.ledge.edgeTerritoryChanged`,
//   object 是偏好域名(Debug 版是 com.snowyy.ledge.debug),不带 userInfo。
//   收到后先 CFPreferencesAppSynchronize 再读。
// - Ledge 正常退出时删掉这个键并通知一次;没有这个键 = Ledge 不占任何一段。

/// 一段被 Ledge 占用的屏幕边。纯值,便于测试编码。
struct EdgeTerritoryRail: Equatable, Sendable {
    let edge: SnapEdge
    /// 展开中(包括固定)为 true;收着为 false
    let expanded: Bool
    /// 全局显示坐标(左上角原点),与 AX、CGWindowList 同一坐标系
    let frame: CGRect
    /// 窗口号。AX 失联等认不出窗口时为 nil,这时不写 id
    let windowID: CGWindowID?
}

enum EdgeTerritory {
    static let defaultsKey = "LedgeEdgeTerritory"
    static let notificationName = Notification.Name("com.snowyy.ledge.edgeTerritoryChanged")

    /// 排序后编码:同一组段无论 sessions 字典怎么枚举,写出来都一样,内容不变就不重复通知
    static func payload(rails: [EdgeTerritoryRail], pid: Int32, railWidth: Double) -> [String: Any] {
        let sorted = rails.sorted {
            ($0.frame.minX, $0.frame.minY, $0.frame.height) < ($1.frame.minX, $1.frame.minY, $1.frame.height)
        }
        return [
            "pid": Int(pid),
            "railWidth": railWidth,
            "rails": sorted.map { rail -> [String: Any] in
                var entry: [String: Any] = [
                    "edge": rail.edge.rawValue,
                    "state": rail.expanded ? "expanded" : "stowed",
                    "x": Double(rail.frame.minX),
                    "y": Double(rail.frame.minY),
                    "width": Double(rail.frame.width),
                    "height": Double(rail.frame.height),
                ]
                if let windowID = rail.windowID { entry["id"] = Int(windowID) }
                return entry
            },
        ]
    }
}

/// 把 `EdgeTerritory` 写出去。多处状态变化只登记一次"需要发布",下一轮主循环统一取一次快照,
/// 一次拖动、一次重排里的多次赋值只写一次偏好、发一次通知。
@MainActor
final class EdgeTerritoryPublisher {
    static let shared = EdgeTerritoryPublisher()

    /// 由 SessionCoordinator 在启动时接上;返回当前所有占用段
    var source: () -> [EdgeTerritoryRail] = { [] }
    /// 由 SessionCoordinator 接上:当前细线宽度。变化经 `indicatorAppearanceChanged` 触发重发
    var railWidth: () -> Double = { 0 }

    private var scheduled = false
    /// 退出时置位:交还窗口是异步的,`sessions` 在 `clear()` 之后还会变,不能再写回去
    private var stopped = false
    private var lastPayload: NSDictionary?
    private var observers: [NSObjectProtocol] = []
    private let defaults: UserDefaults
    private let domain: String
    private let pid: Int32

    init(
        defaults: UserDefaults = .standard,
        domain: String = Bundle.main.bundleIdentifier ?? "com.snowyy.ledge",
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) {
        self.defaults = defaults
        self.domain = domain
        self.pid = pid
    }

    /// 屏幕排列和细线宽度会改变已公布的坐标,但不经过任何 session 状态
    func startObserving(_ names: [Notification.Name]) {
        guard observers.isEmpty else { return }
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setNeedsPublish() }
            }
        }
    }

    func setNeedsPublish() {
        guard !scheduled, !stopped else { return }
        scheduled = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.scheduled = false
                self.publish()
            }
        }
    }

    func publish() {
        guard !stopped else { return }
        let payload = EdgeTerritory.payload(rails: source(), pid: pid, railWidth: railWidth()) as NSDictionary
        guard payload != lastPayload else { return }
        lastPayload = payload
        defaults.set(payload, forKey: EdgeTerritory.defaultsKey)
        post()
    }

    /// 退出时调用:不留下指向一个已退出进程的占用
    func clear() {
        stopped = true
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        lastPayload = nil
        defaults.removeObject(forKey: EdgeTerritory.defaultsKey)
        post()
    }

    private func post() {
        DistributedNotificationCenter.default().postNotificationName(
            EdgeTerritory.notificationName, object: domain, userInfo: nil, deliverImmediately: true
        )
    }
}

// ─── 反方向:读 Eave 要的边缘段 ────────────────────────────────────────────
//
// Eave 公布"鼠标停在这段边上会滑出它的面板"的几段,Ledge 分段时让开(SPEC §10 让边)。
// 契约由 Eave 定义(它那边的 EaveEdgeTerritory 头注),这里只依赖:
// - 偏好域 `de.snowyy.eave`(Release 与 Debug 共用),键 `EaveEdgeTerritory`:
//   字典 {pid: Int, spans: [{edge "left"/"right", x, y, width, height (Double)}],
//         open: [{id: String, edge, x, y, width, height}]}
//   open 是此刻开着的贴边面板(peek 或打开),id 是网站的 UUID,x…height 是面板落定的位置。
//   没有 open 键(旧版 Eave)= 没有面板开着
// - 坐标与 `LedgeEdgeTerritory` 相同(全局显示坐标,左上原点)
// - 分布式通知 `de.snowyy.eave.edgeTerritoryChanged`,object 是域名;收到先同步再读
// - 没有这个键 = Eave 不占任何一段
//
// 为什么不会来回打架:Eave 公布的段**不扣 Ledge**,Ledge 让开或平分以后它的数据不变;
// Eave 再避开 Ledge 公布的段。Ledge 只看 Eave 要什么,Eave 只看 Ledge 占了什么,没有环。
//
// 一边展开、另一边收起(SPEC §10):open 里出现一个新 id,Ledge 收起同屏同边上展开、没固定的窗口;
// 反过来 Eave 看 Ledge 的 rails 里某个 id 刚变成 expanded,收起同屏同边上没固定的面板。
// 两边都只在对方"从关到开"的那一刻动手,收起自己只会让自己的数据变成"关",对方不会再动,没有环。

/// 邻居要的一段屏幕边
struct EdgeClaim: Equatable, Sendable {
    let edge: SnapEdge
    /// 全局显示坐标(左上角原点)
    let frame: CGRect
}

/// 邻居此刻开着的一个贴边面板
struct NeighborPanel: Equatable, Sendable {
    /// Eave 网站的 UUID:面板开着时拖动、换宽都不变,用来认出"新开的"
    let id: String
    let edge: SnapEdge
    /// 全局显示坐标(左上角原点)
    let frame: CGRect
}

enum EaveTerritory {
    static let domain = "de.snowyy.eave"
    static let defaultsKey = "EaveEdgeTerritory"
    static let notificationName = Notification.Name("de.snowyy.eave.edgeTerritoryChanged")

    /// 字段缺失或类型不对的段跳过,整体不认就返回 nil
    static func parse(_ value: Any?) -> (pid: pid_t, claims: [EdgeClaim], panels: [NeighborPanel])? {
        guard let dict = value as? [String: Any],
              let pid = (dict["pid"] as? NSNumber)?.int32Value,
              let spans = dict["spans"] as? [[String: Any]] else { return nil }
        let claims = spans.compactMap { span -> EdgeClaim? in
            edgeFrame(span).map { EdgeClaim(edge: $0.edge, frame: $0.frame) }
        }
        let open = dict["open"] as? [[String: Any]] ?? []
        let panels = open.compactMap { entry -> NeighborPanel? in
            guard let id = entry["id"] as? String, let placed = edgeFrame(entry) else { return nil }
            return NeighborPanel(id: id, edge: placed.edge, frame: placed.frame)
        }
        return (pid, claims, panels)
    }

    private static func edgeFrame(_ entry: [String: Any]) -> (edge: SnapEdge, frame: CGRect)? {
        guard let edge = (entry["edge"] as? String).flatMap(SnapEdge.init(rawValue:)),
              let x = (entry["x"] as? NSNumber)?.doubleValue,
              let y = (entry["y"] as? NSNumber)?.doubleValue,
              let width = (entry["width"] as? NSNumber)?.doubleValue,
              let height = (entry["height"] as? NSNumber)?.doubleValue,
              height > 0 else { return nil }
        return (edge, CGRect(x: x, y: y, width: width, height: height))
    }

    /// 落在这块屏这条边上的纵向范围。按段中心归屏:贴边细条的中心一定在屏内。
    static func blockedRanges(_ claims: [EdgeClaim], edge: SnapEdge, screen: CGRect) -> [Range<CGFloat>] {
        claims
            .filter { $0.edge == edge && screen.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
            .map { $0.frame.minY..<$0.frame.maxY }
    }
}

/// 读 `EaveTerritory`,段变了回调 `onChange`(由 SessionCoordinator 接成重排分段),
/// 有面板新开回调 `onPanelOpened`(接成收起同边展开的窗口)
@MainActor
final class EaveTerritoryReader {
    static let shared = EaveTerritoryReader()

    var onChange: () -> Void = {}
    var onPanelOpened: (NeighborPanel) -> Void = { _ in }
    private(set) var claims: [EdgeClaim] = []
    /// 上次读到的开着的面板;只拿来和下一次比,找出新开的
    private var openPanels: [NeighborPanel] = []
    /// 当前数据的写入者;它退出(包括崩溃)时重读,收回让出去的边
    private var ownerPID: pid_t?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    func start() {
        guard observers.isEmpty else { return }
        let distributed = DistributedNotificationCenter.default()
        let changed = distributed.addObserver(
            forName: EaveTerritory.notificationName, object: EaveTerritory.domain, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let terminated = workspace.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .processIdentifier
            MainActor.assumeIsolated {
                guard let self, pid != nil, pid == self.ownerPID else { return }
                self.reload()
            }
        }
        observers = [(distributed, changed), (workspace, terminated)]
        reload()
    }

    func reload() {
        let domain = EaveTerritory.domain as CFString
        CFPreferencesAppSynchronize(domain)
        let parsed = EaveTerritory.parse(
            CFPreferencesCopyAppValue(EaveTerritory.defaultsKey as CFString, domain)
        )
        // pid 不在了 = 崩溃留下的旧数据,当作没有
        let live = parsed.flatMap { Self.isEave($0.pid) ? $0 : nil }
        ownerPID = live?.pid
        let nextPanels = live?.panels ?? []
        let opened = Self.newlyOpened(nextPanels, since: openPanels)
        openPanels = nextPanels
        let next = live?.claims ?? []
        if next != claims {
            claims = next
            AppLog.info("🧱 [Territory] Eave 占用 \(next.count) 段边缘")
            onChange()
        }
        opened.forEach(onPanelOpened)
    }

    /// 只看 id:开着的面板被拖动、换宽不算新开
    static func newlyOpened(_ panels: [NeighborPanel], since previous: [NeighborPanel]) -> [NeighborPanel] {
        let known = Set(previous.map(\.id))
        return panels.filter { !known.contains($0.id) }
    }

    private static func isEave(_ pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
        return app.bundleIdentifier?.hasPrefix(EaveTerritory.domain) ?? false
    }
}
