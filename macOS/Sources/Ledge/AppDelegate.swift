import AppKit
import ApplicationServices

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    /// 状态行要随权限状态改写,持有引用而不是每次重建菜单
    private var stateItem: NSMenuItem?
    /// 温和更新提示,平时隐藏(SPEC §15)
    private var updateItem: NSMenuItem?
    /// 收纳窗口清单:分隔线 + 标题常驻(靠 isHidden 控制),窗口条目每次打开菜单时重建
    private var stowedSeparator: NSMenuItem?
    private var stowedHeader: NSMenuItem?
    /// 动态条目的插入位置(标题之后)
    private var stowedSectionEnd = 0
    /// 本次菜单里第几行对应哪个 session(仅窗口条目,不含「全部放回」)
    private var stowedItemIDs: [UUID] = []
    /// 上次插入的动态条目总数。删除靠它而不是靠 `stowedItemIDs.count`——
    /// 「全部放回」也是动态插入的,两个数不相等,用错就会漏删一行、每开一次菜单多一行
    private var stowedInsertedCount = 0
    /// 前台 App 的吸附开关:标题固定,勾选与副标题按打开菜单那一刻的前台 App 填
    private var frontmostToggleItem: NSMenuItem?
    /// 右键菜单。不挂在 statusItem.menu 上:挂上之后左键也只会弹它(StatusPopover.swift 头注)
    private var statusMenu: NSMenu?
    /// 左键面板(2026-10-12 UI 重构方向 C)
    private let statusPopover = StatusPopoverController()
    private(set) var isAccessibilityReady = false
    /// 本次运行**曾经**就绪过。用来分辨"从没给过"与"给了又被撤销"——
    /// 两者对用户是完全不同的两件事,提示文案不能混用(2026-08-16)
    private var hasBeenAccessibilityReady = false
    private let coordinator = SessionCoordinator()
    private let settingsWindow = SettingsWindowController()
    private let instanceLock = InstanceLock()
    /// 未抢到所有权:保持运行(菜单栏可见、可退出),但**绝不接管任何窗口**
    private(set) var isOwner = false
    /// 非 owner 实例等待锁释放时使用的唯一重试任务。所有访问都在 MainActor 上完成。
    private var ownerAcquisitionTask: Task<Void, Never>?
    /// 防止首次启动与后续 takeover 重复启动 owner-only 服务/通知观察者。
    private var ownerServicesStarted = false
    /// applicationShouldTerminate 返回前禁止新的 owner acquisition。
    private var isTerminating = false

    private static let ownerAcquisitionBackoff: [Duration] = [
        .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.info("🚀 Ledge 启动")
        let lockResult = instanceLock.acquire()
        isOwner = lockResult == .acquired
        installMainMenu()   // 所有者与非所有者都装:非所有者实例同样有设置窗口和退出诉求
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMenuBarIconVisibilityChanged),
            name: AppConfig.menuBarIconVisibilityChanged,
            object: nil
        )
        setupStatusBar()
        refreshStateItem()

        if isOwner {
            startOwnerServicesIfNeeded()
            return
        }

        // 两个实例同时接管同一批窗口 = alpha 与几何互相覆盖,窗口大概率丢(PLAN §6)。
        // 先安排重试,再弹同步说明框:即使用户让弹窗停留,owner 释放后也不会丢掉接管机会。
        startOwnerAcquisitionRetry()
        switch lockResult {
        case .alreadyHeld:
            AppLog.info("🔒 已有另一个 Ledge 实例持有窗口所有权,本实例不接管任何窗口")
            presentOwnershipNotice()
        case .unavailable:
            AppLog.warning("🛑 实例锁不可用,本实例安全降级为不接管窗口并继续安全重试")
            presentLockUnavailableNotice()
        case .acquired:
            // isOwner is derived from this result; this branch is unreachable.
            assertionFailure("acquired lock result must make this instance owner")
        }
    }

    /// 以有限且可复用的 owner-only 初始化路径启动服务。
    /// 首次 owner 与锁释放后的 takeover 都必须走这里,避免重复 observer 和后台任务。
    private func startOwnerServicesIfNeeded() {
        guard isOwner, !ownerServicesStarted, !isTerminating else { return }
        ownerServicesStarted = true
        ownerAcquisitionTask?.cancel()
        ownerAcquisitionTask = nil
        refreshStateItem()
        refreshStatusBadge()

        // **更新检查不挂在辅助功能之后。** 它一度写在 markAccessibilityReady() 里,后果是
        // 权限没授上就永远不检查更新——而对 ad-hoc 包这不是假想:签名身份是 cdhash
        // (`designated => cdhash H"…"`,实测),每次自动更新换一个哈希,TCC 当场判定
        // "应用已变更"并吊销辅助功能;于是升完一次之后 App 停在等权限,连下一版都不再去看。
        // 修复往往正在下一版里,把两者绑在一起等于让它自己锁死自己(2026-08-12 真机复现)。
        //
        // 仍然只有所有者实例做:非所有者也检查的话,两个实例会各弹一次提示,
        // 而由不接管窗口的那个去替换 .app 更是没道理。
        UpdaterService.shared.start(frequency: AppConfig.shared.updateCheckFrequency)

        // 与更新检查同一条理由链:不挂在辅助功能之后(崩溃报告恰恰要在"权限丢了/
        // 出问题"的时候工作),也只有 owner 实例做(两个实例会重复上报同一批文件)。
        CrashReportPipeline.start()
        NotificationCenter.default.addObserver(
            self, selector: #selector(pendingUpdateChanged),
            name: UpdaterService.pendingUpdateChanged, object: nil
        )

        // 只有接管窗口的实例才需要这条通道:权限被撤销后 coordinator 会把窗口经
        // WindowServer 通道还给用户并清空 session,审计随之停摆——
        // 恢复的检测就只能落回下面这个等待循环。
        NotificationCenter.default.addObserver(
            self, selector: #selector(axPermissionLost),
            name: AXExecutor.permissionLost, object: nil
        )
        beginAccessibilityWait()
    }

    /// 非 owner 实例持续以 fail-closed 方式尝试获得同一把锁。
    /// 只有 `.acquired` 才会改变所有权并启动任何 owner-only 服务。
    private func startOwnerAcquisitionRetry() {
        guard !isOwner, !isTerminating, ownerAcquisitionTask == nil else { return }
        ownerAcquisitionTask = Task { @MainActor [weak self] in
            var attempt = 0
            while let self, !Task.isCancelled, !self.isOwner, !self.isTerminating {
                let delayIndex = min(attempt, Self.ownerAcquisitionBackoff.count - 1)
                do {
                    try await Task.sleep(for: Self.ownerAcquisitionBackoff[delayIndex])
                } catch {
                    return
                }
                guard !Task.isCancelled, !self.isTerminating, !self.isOwner else { return }

                switch self.instanceLock.acquire() {
                case .acquired:
                    self.isOwner = true
                    self.ownerAcquisitionTask = nil
                    AppLog.info("🔓 原 owner 已退出或崩溃,本实例已自动接管窗口所有权")
                    self.startOwnerServicesIfNeeded()
                    return
                case .alreadyHeld:
                    AppLog.info("🔒 owner acquisition retry:实例锁仍由其他进程持有")
                case .unavailable:
                    AppLog.warning("⚠️ owner acquisition retry:实例锁仍不可用,继续 fail-closed 重试")
                }
                attempt += 1
            }
        }
    }

    /// 退出前必须把窗口交还(SPEC §8)。这件事是异步的,而 `applicationWillTerminate` 里
    /// **没有**等它的办法:在主线程上阻塞去等一个要在主线程上跑的 Task,那个 Task 永远排不上队。
    /// 原先的信号量写法因此只是白卡 3 秒,然后照样带着满屏外的窗口退出——
    /// SPEC §8 那条"正常退出恢复所有窗口"一直是假的(2026-08-09 实测发现)。
    ///
    /// `.terminateLater` 正是 AppKit 给这种情况准备的:runloop 继续转,恢复跑完再回话。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !isTerminating else { return false }
        settingsWindow.show()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        ownerAcquisitionTask?.cancel()
        ownerAcquisitionTask = nil
        guard isOwner else {
            LaunchAtLogin.cancelPendingRelaunch()
            return .terminateNow
        }
        let updateHandoffPrepared = UpdaterService.shared.isInstallingUpdateOnQuit
            && coordinator.prepareUpdateHandoff()
        if UpdaterService.shared.isInstallingUpdateOnQuit {
            guard updateHandoffPrepared else {
                // 更新安装器会在本次退出后替换并重启进程。接力记录写不进去时
                // 若仍允许退出,旧进程的安全交还会把布局唯一线索一起清掉。
                AppLog.warning("❌ Ledge 更新退出已拒绝:布局接力记录未落盘")
                isTerminating = false
                LaunchAtLogin.cancelPendingRelaunch()
                return .terminateCancel
            }
            AppLog.info("🔄 Ledge 更新退出:已写入布局接力记录,先安全交还窗口")
        } else {
            AppLog.info("💡 Ledge 退出,恢复全部受控窗口…")
        }
        Task { @MainActor in
            let stranded = await coordinator.shutdown()
            if stranded > 0, !confirmQuitWithStrandedWindows(count: stranded) {
                // 用户选择留下来处理:重新起协调器,当作没退出过。更新安装被
                // 用户取消时,已写入的接力记录不能在下次普通启动时误触发。
                if updateHandoffPrepared { coordinator.cancelUpdateHandoff() }
                isTerminating = false
                LaunchAtLogin.cancelPendingRelaunch()
                self.coordinator.start()
                NSApp.reply(toApplicationShouldTerminate: false)
                return
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        ownerAcquisitionTask?.cancel()
        ownerAcquisitionTask = nil
        // 非 owner 从未拿到 fd,绝不能在退出路径替别人释放锁。
        if isOwner {
            // 别让 Eave 一类的邻居继续避让一个已经退出的 Ledge(EdgeTerritory.swift)
            EdgeTerritoryPublisher.shared.clear()
            instanceLock.release()
        }
        LaunchAtLogin.relaunchIfRequested()
        AppLog.flush()
    }

    /// LSUIElement 应用没有可见菜单栏,但 `NSApp.mainMenu` 仍是 ⌘Q/⌘W/⌘, 这类键盘
    /// 等价键的**唯一**兑现路径——不装的话,设置窗口成为 key window 后这些按键被静默丢弃
    /// (状态栏菜单里那个「退出 ⌘Q」是 NSStatusItem 的菜单项,只在菜单展开时生效;
    /// 实测设置页按 ⌘Q 无反应,2026-08-13 用户报告)。整个菜单不可见,只为按键服务。
    /// 编辑菜单一并装上:没有它,任何文本框(含 NSOpenPanel 的搜索框)都不认 ⌘C/⌘V/⌘A。
    private func installMainMenu() {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem({ let i = NSMenuItem(title: String(localized: "设置…"), action: #selector(openSettings), keyEquivalent: ","); i.target = self; return i }())
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: String(localized: "退出 Ledge"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        let appItem = NSMenuItem()
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editMenu = NSMenu(title: String(localized: "编辑"))
        editMenu.addItem(NSMenuItem(title: String(localized: "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: String(localized: "拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: String(localized: "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: String(localized: "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        let editItem = NSMenuItem()
        editItem.submenu = editMenu
        main.addItem(editItem)

        let windowMenu = NSMenu(title: String(localized: "窗口"))
        windowMenu.addItem(NSMenuItem(title: String(localized: "关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        let windowItem = NSMenuItem()
        windowItem.submenu = windowMenu
        main.addItem(windowItem)

        NSApp.mainMenu = main
    }

    private func setupStatusBar() {
        guard statusItem == nil else { return }
        guard AppConfig.shared.showInMenuBar else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button, let image = NSImage(named: "menu") {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true
            button.image = image
        }
        let menu = NSMenu()
        let row = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        row.isEnabled = false
        stateItem = row
        refreshStateItem()
        menu.addItem(row)

        // 紧跟状态行、在第一条分隔线之前:有更新时它是菜单里最先看到的一条。
        // 不在这里读 UpdaterService.shared —— 非所有者实例会 return 而不启动更新器,
        // 碰一下 shared 就等于给它也造一个 Sparkle controller。
        let update = NSMenuItem(title: "", action: #selector(installPendingUpdate), keyEquivalent: "")
        update.target = self
        update.isHidden = true
        updateItem = update
        menu.addItem(update)

        // 收纳窗口清单占位:内容在 menuNeedsUpdate 里按打开那一刻的真实状态重建。
        // 分隔线也一起隐藏/显示,否则没有收纳窗口时菜单顶上会留一条孤零零的横线。
        let stowedSeparator = NSMenuItem.separator()
        menu.addItem(stowedSeparator)
        self.stowedSeparator = stowedSeparator
        let stowedHeader = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        stowedHeader.isEnabled = false
        menu.addItem(stowedHeader)
        self.stowedHeader = stowedHeader
        stowedSectionEnd = menu.numberOfItems   // 动态条目插在这个下标之前

        menu.addItem(.separator())

        // 标题固定、状态靠勾选、对象放副标题——这是 macOS 菜单表达开关的惯用形。
        // 原先叫「启用/停用前台 App 吸附」:既不说会对**哪个** App 生效,点完也毫无反馈
        // (唯一的反馈是一行 print,而它在发布版里进黑洞)。具体内容在 menuNeedsUpdate 里填。
        let toggleItem = NSMenuItem(title: String(localized: "边缘吸附"), action: #selector(toggleFrontmost), keyEquivalent: "e")
        toggleItem.target = self
        menu.addItem(toggleItem)
        frontmostToggleItem = toggleItem

        let settingsItem = NSMenuItem(title: String(localized: "设置…"), action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: String(localized: "退出 Ledge"), action: #selector(quit), keyEquivalent: "q"))
        menu.delegate = self
        statusMenu = menu
        // 左键 = 面板,右键 / ⌃ 点击 = 原来的完整菜单
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        if isOwner {
            refreshStatusBadge()
        }
    }

    @objc private func handleMenuBarIconVisibilityChanged() {
        updateStatusBarVisibility()
    }

    private func updateStatusBarVisibility() {
        guard AppConfig.shared.showInMenuBar else {
            if let item = statusItem {
                NSStatusBar.system.removeStatusItem(item)
            }
            statusPopover.close()
            statusItem = nil
            statusMenu = nil
            stateItem = nil
            updateItem = nil
            stowedSeparator = nil
            stowedHeader = nil
            frontmostToggleItem = nil
            stowedSectionEnd = 0
            stowedInsertedCount = 0
            stowedItemIDs = []
            return
        }

        guard statusItem == nil else {
            refreshStateItem()
            refreshStatusBadge()
            return
        }

        setupStatusBar()
    }

    // 等待式权限流程(SPEC:无权限时保持运行,授权后自动就绪,不退出不要求重启)
    ///
    /// `prompt` 只在启动路径为真。权限被运行时撤销时不再弹系统请求:那是用户刚刚
    /// 亲手做的操作,再弹一次既冗余又要抢前台(LSUIElement 弹框必须抢焦点),
    /// 安静地等他改回来就够了。
    private func beginAccessibilityWait(prompt: Bool = true) {
        // kAXTrustedCheckOptionPrompt 的字面值(该全局量在 Swift 6 下非并发安全)
        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            markAccessibilityReady()
            return
        }
        AppLog.info(prompt ? "⏳ 等待辅助功能授权(已弹出系统请求,授权后自动就绪)" : "⏳ 等待辅助功能授权恢复")
        Task { @MainActor [weak self] in
            // 加 isCancelled:眼下没人取消这个 Task,但 `try?` 吞掉 CancellationError
            // 后会空转是本项目踩过的坑(SPEC §5),不留这个形状
            while let self, !self.isAccessibilityReady, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if AXIsProcessTrusted() {
                    self.markAccessibilityReady()
                }
            }
        }
    }

    private func markAccessibilityReady() {
        isAccessibilityReady = true
        hasBeenAccessibilityReady = true
        refreshStateItem()
        refreshStatusBadge()
        AppLog.info("✅ 辅助功能权限就绪")
        // 权限从失效中恢复时,这一句会让 AXExecutor 的缓存翻回 true 并广播 permissionRestored,
        // 由 coordinator 重放救援记录——那正是 evacuate 时刻意留下的、等待权威 AX 提交的那批。
        // 首次启动就有权限时状态无变化,不会重复广播。
        AXExecutor.shared.evaluateTrust(source: "appDelegate.ready")
        // 上一次没能交还的 AXEnhancedUserInterface(崩溃 / 被强杀)。
        // 必须在 `coordinator.start()` 之前:重放救援记录会重新收编窗口,
        // 那时又会取得所有权,残留记录就再也分不清是旧的还是新的。
        EnhancedUIOwnership.restoreLeftoversAtLaunch()
        coordinator.start()
        guideFirstRunIfNeeded()
    }

    /// 首次运行的唯一一次指引:把设置窗口停在「应用」页。
    ///
    /// 在此之前,新用户装好、授完权之后面对的是**一片死寂**——受管列表默认为空,
    /// 于是拖任何窗口都没反应,而没有任何地方告诉他还差一步(2026-08-16 产品复审)。
    /// 一个装完就什么都不做的工具,用户的下一个动作是卸载。
    ///
    /// 时机选在权限就绪那一刻:他刚为这个 App 做完一件事,正等着看见结果,
    /// 此刻打开窗口是回应而不是打扰。**只做一次**,之后再没有任何主动弹窗;
    /// 也不预设"列表空就该指引"——用户有意清空列表是他的自由,不该被反复教育。
    private func guideFirstRunIfNeeded() {
        guard !AppConfig.shared.didGuideFirstRun else { return }
        AppConfig.shared.didGuideFirstRun = true
        settingsWindow.show(tab: .apps)
    }

    @objc private func axPermissionLost() {
        guard isAccessibilityReady else { return }
        isAccessibilityReady = false
        refreshStateItem()
        refreshStatusBadge()
        AppLog.info("🔒 辅助功能权限已被撤销,窗口已交还;恢复授权后自动接续")
        beginAccessibilityWait(prompt: false)
    }

    /// 名称与版本号不翻译,只把**状态**那半句交给本地化——
    /// 整句插值会生成 "Ledge %@ — 等待辅助功能授权" 这样的键,与源码字面量对不上,
    /// 漏翻时只会静默显示中文(SPEC §14)
    private func refreshStateItem() {
        stateItem?.title = stateLine()
    }

    /// 菜单状态行与左键面板的抬头是同一句话
    private func stateLine() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let state: String?
        if !isOwner {
            state = String(localized: "未接管(已有实例运行)")
        } else if !isAccessibilityReady {
            state = String(localized: "等待辅助功能授权")
        } else {
            state = nil
        }
        return state.map { "Ledge \(version) — \($0)" } ?? "Ledge \(version)"
    }

    /// 温和更新提示(SPEC §15)。Sparkle 对没有 Dock 图标的 App 不让排程更新抢焦点,
    /// 呈现权交回给我们,官方建议正是"别抢焦点,用温和提示"。
    ///
    /// **图标旁那个点才是提示的主体。** 菜单收起时里面的条目一个都看不见,只加菜单项
    /// 等于没提示;这个点是有 Dock 图标的 App 打角标的等价物,点开菜单才看到怎么装。
    @objc private func pendingUpdateChanged() {
        let version = UpdaterService.shared.pendingUpdateVersion
        updateItem?.isHidden = version == nil
        // 版本号不翻译,只把动词那半句交给本地化(与 refreshStateItem 同一条纪律,SPEC §14)
        updateItem?.title = version.map { "\(String(localized: "安装新版本")) \($0)" } ?? ""
        refreshStatusBadge()
    }

    /// 状态栏图标旁的那个记号。**这是不打开菜单就能看见的唯一一处**,所以它必须
    /// 承载所有"需要用户知道"的状态,而不只是更新。
    ///
    /// 权限被运行时撤销尤其要在这里露头:那一刻用户看到的是**窗口忽然全都回来了、
    /// 然后这个 App 再也不干活**,而原因只写在菜单里——不点开就永远不知道
    /// (2026-08-16 产品复审)。
    ///
    /// 优先级:权限没了 > 有更新可装。前者是"坏了",后者是"有好事",同时成立时
    /// 先说坏消息。记号本身("!"/"•")是符号不是文案,不进本地化。
    private func refreshStatusBadge() {
        guard let button = statusItem?.button else { return }
        let mark: String?
        let tip: String?
        if isOwner, !isAccessibilityReady {
            mark = "!"
            // **"从没给过"与"给了又没了"是两件事。** 首次启动尚未授权时说"已失效",
            // 是在描述一件没发生过的事;而状态行同时写着"等待辅助功能授权",两处互相打架
            // (2026-08-16 Codex 复审指出)。`hasBeenAccessibilityReady` 记的是本次运行
            // 有没有真的就绪过——没有就是"还没给",有过就是"失效了"。
            tip = hasBeenAccessibilityReady
                ? String(localized: "辅助功能权限已失效,窗口控制暂停")
                : String(localized: "还没有辅助功能权限,窗口控制未启用")
        } else if UpdaterService.shared.pendingUpdateVersion != nil {
            mark = "•"
            tip = String(localized: "有新版本可安装")
        } else {
            mark = nil
            tip = nil
        }
        // imagePosition 显式设:AppKit 给状态栏按钮的默认值实测就是 .imageLeading
        // (2026-08-15 探针读到 rawValue 7),标题本来就画得出来,但那是默认值不是契约。
        // 实测有记号时按钮宽度 21 → 34pt,撤除后回到 21。
        button.title = mark ?? ""
        button.imagePosition = mark == nil ? .imageOnly : .imageLeading
        button.toolTip = tip
    }

    /// 点提示 = 把更新窗口叫到前台。Sparkle 头文件写明:delegate 接手呈现之后,
    /// 正是用 `checkForUpdates` 把那个已经发现(多半也已下载暂存)的更新带回焦点。
    @objc private func installPendingUpdate() {
        UpdaterService.shared.checkNow()
    }

    // MARK: - 收纳窗口清单(SPEC §2)

    /// 在**打开菜单那一刻**重建清单。用轮询或事件推送去同步一份常驻菜单是白费力气:
    /// 菜单收起时没人看得见,而打开时必须准——收纳状态每次拖拽都在变。
    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshFrontmostToggle()
        for _ in 0..<stowedInsertedCount {
            menu.removeItem(at: stowedSectionEnd)
        }
        stowedInsertedCount = 0
        stowedItemIDs = []

        let entries = isOwner ? coordinator.stowedEntries() : []
        stowedSeparator?.isHidden = entries.isEmpty
        stowedHeader?.isHidden = entries.isEmpty
        guard !entries.isEmpty else { return }

        // 数量不进本地化插值(整句插值生成的键与源码字面量对不上,SPEC §14),
        // 用"标题 + 数字"拼,与状态行同一套做法
        stowedHeader?.title = "\(String(localized: "已收纳")) \(entries.count)"

        // 同名出现多次才需要补位置说明——没歧义时多一行灰字是噪音
        var seen: [String: Int] = [:]
        for entry in entries { seen[entry.displayName, default: 0] += 1 }
        let duplicated = Set(seen.filter { $0.value > 1 }.keys)

        var offset = 0
        for entry in entries {
            // 序号跟指示条上画的是同一个数,菜单里的 2 号就是屏幕上那个 2 号。
            // 数字与 App 名都是专有内容,不进本地化插值(SPEC §14)
            let title = entry.ordinal.map { "\(entry.displayName) \($0)" } ?? entry.displayName
            let item = NSMenuItem(
                title: title, action: #selector(stowedItemClicked(_:)), keyEquivalent: ""
            )
            item.target = self
            item.image = AppDisplay.menuIcon(for: entry.bundleID)
            item.indentationLevel = 1
            // 展开中的那个打勾:同一条目点下去是"收起"而不是"唤回",状态得先说清楚
            item.state = entry.isExpanded ? .on : .off
            item.tag = stowedItemIDs.count
            // 同名重复时才补位置说明。序号只覆盖"同屏同边"那一种歧义,跨屏或左右各一个
            // 时它是 nil——那时两行长得一模一样,而用户要选的恰恰是"另一个那个"
            if duplicated.contains(entry.displayName) {
                item.subtitle = locationText(edge: entry.edge, screenName: entry.screenName)
            }
            // 四个动作挂子菜单:与指示条右键**同一份实现**,并且不用鼠标也够得着
            // (NSMenu 子菜单天然可键盘导航、可 VoiceOver 朗读;此前那四个动作只有
            // rightMouseDown 一个入口)。
            //
            // 代价:带子菜单的项点下去是展开子菜单,行本身的 action 不再触发,
            // 于是"从状态栏一键唤回"变成两步。接受这个代价——一键快路径本来就在
            // 指示条和快捷键上,而状态栏这一面换来的是**完整且键盘可达**。
            // 子菜单第一项就是"叫回/收起",多的那一步不用找。
            item.submenu = entry.actions
            menu.insertItem(item, at: stowedSectionEnd + offset)
            stowedItemIDs.append(entry.id)
            offset += 1
        }

        let restoreAll = NSMenuItem(
            title: String(localized: "全部放回"), action: #selector(restoreAllClicked), keyEquivalent: ""
        )
        restoreAll.target = self
        restoreAll.indentationLevel = 1
        menu.insertItem(restoreAll, at: stowedSectionEnd + offset)
        offset += 1
        stowedInsertedCount = offset
    }

    // MARK: - 状态栏左键面板

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showStatusMenu()
        } else if statusPopover.isShown {
            statusPopover.close()
        } else if !statusPopover.closedJustNow {
            showStatusPopover(below: sender)
        }
    }

    /// 临时把菜单挂上再模拟一次点击:这是让 NSStatusItem 在**不常挂菜单**时弹出它的标准做法,
    /// 菜单的位置、高亮、menuNeedsUpdate 都与原先常挂时一致
    private func showStatusMenu() {
        guard let item = statusItem, let menu = statusMenu else { return }
        statusPopover.close()
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    private func showStatusPopover(below button: NSStatusBarButton) {
        // 每次打开都按这一刻重读,不缓存(StatusPopover.swift 头注)
        let entries = isOwner ? coordinator.stowedEntries() : []
        let rows = entries.map { entry in
            StatusPopoverModel.Row(
                id: entry.id,
                // 序号与指示条上画的是同一个数;名字与数字都不进本地化(SPEC §14)
                title: entry.ordinal.map { "\(entry.displayName) \($0)" } ?? entry.displayName,
                subtitle: locationText(edge: entry.edge, screenName: entry.screenName),
                icon: AppDisplay.icon(for: entry.bundleID),
                isExpanded: entry.isExpanded,
                actions: entry.actions,
                edge: entry.edge,
                isPinned: entry.isPinned,
                bundleID: entry.bundleID
            )
        }
        // 前台 App 与菜单里的「边缘吸附」同一套判定:面板不激活 Ledge,读到的就是用户正在用的那个
        var frontmostName: String?
        var frontmostEnabled = false
        var frontmostApp: (bundleID: String, name: String, icon: NSImage?)?
        if isOwner,
           let app = NSWorkspace.shared.frontmostApplication,
           let bundleID = app.bundleIdentifier,
           bundleID != Bundle.main.bundleIdentifier {
            let name = AppDisplay.name(for: bundleID)
            frontmostName = name
            frontmostEnabled = AppConfig.shared.allowedBundleIDs.contains(bundleID)
            frontmostApp = (bundleID: bundleID, name: name, icon: AppDisplay.icon(for: bundleID))
        }
        // 非所有者实例不碰 UpdaterService.shared(setupStatusBar 里那条理由)
        let pendingUpdate = isOwner ? UpdaterService.shared.pendingUpdateVersion : nil
        let stowHotkeyDisplay = AppConfig.shared.stowHotkeyEnabled
            ? AppConfig.shared.stowHotkey.display
            : nil
        let model = StatusPopoverModel(
            stateLine: stateLine(),
            pendingUpdateTitle: pendingUpdate.map { "\(String(localized: "安装新版本")) \($0)" },
            rows: rows,
            frontmostName: frontmostName,
            frontmostEnabled: frontmostEnabled,
            isAccessibilityReady: isAccessibilityReady,
            hasManagedApps: !AppConfig.shared.allowedBundleIDs.isEmpty,
            frontmostApp: frontmostApp,
            stowHotkeyDisplay: stowHotkeyDisplay
        )
        let actions = StatusPopoverActions(
            toggleRow: { [weak self] id in self?.coordinator.toggleFromMenu(sessionID: id) },
            showRowActions: { menu, view in
                guard let view else { return }
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height), in: view)
            },
            restoreAll: { [weak self] in self?.coordinator.restoreAllFromMenu() },
            toggleFrontmost: { [weak self] in self?.toggleFrontmost() },
            installUpdate: { [weak self] in self?.installPendingUpdate() },
            openSettings: { [weak self] in self?.openSettings() },
            // 必须走 terminate:applicationShouldTerminate 负责放回窗口与 stranded 确认
            quit: { NSApplication.shared.terminate(nil) },
            onStowFrontmost: isOwner ? { [weak self] in self?.coordinator.stowFrontmostWindow() } : nil,
            onOpenAppsSettings: { [weak self] in self?.settingsWindow.show(tab: .apps) },
            onOpenAccessibilityGuide: { [weak self] in self?.settingsWindow.show(tab: .system) }
        )
        statusPopover.show(model: model, actions: actions, below: button)
    }

    /// 状态栏菜单**不会**改变前台 App(NSStatusItem 的菜单不激活宿主 App),
    /// 所以打开菜单这一刻读到的就是用户正在用的那个——与点击时 `toggleFrontmostApp`
    /// 读到的是同一个,标题不会说一套做一套。
    private func refreshFrontmostToggle() {
        guard let item = frontmostToggleItem else { return }
        guard isOwner,
              let app = NSWorkspace.shared.frontmostApplication,
              let bundleID = app.bundleIdentifier,
              bundleID != Bundle.main.bundleIdentifier else {
            item.subtitle = nil
            item.state = .off
            item.isEnabled = false
            return
        }
        item.isEnabled = true
        // App 名是专有名词,不进本地化;放副标题而不是插进标题,
        // 免得生成"启用「%@」吸附"这种与源码字面量对不上的键(SPEC §14)
        item.subtitle = AppDisplay.name(for: bundleID)
        item.state = AppConfig.shared.allowedBundleIDs.contains(bundleID) ? .on : .off
    }

    /// "左边缘 · Studio Display" 这样的位置说明。屏幕名取系统里那个(与「显示器」设置一致),
    /// 只有一块屏时不提屏幕——那时说了等于没说。
    private func locationText(edge: SnapEdge, screenName: String?) -> String {
        let side = edge == .left ? String(localized: "左边缘") : String(localized: "右边缘")
        guard NSScreen.screens.count > 1, let screenName else { return side }
        return "\(side) · \(screenName)"   // 屏幕名是专有名词,不进本地化
    }

    @objc private func stowedItemClicked(_ sender: NSMenuItem) {
        guard stowedItemIDs.indices.contains(sender.tag) else { return }
        coordinator.toggleFromMenu(sessionID: stowedItemIDs[sender.tag])
    }

    @objc private func restoreAllClicked() {
        coordinator.restoreAllFromMenu()
    }

    /// 有窗口没能放回屏内时,退出前问一句。
    ///
    /// 这是少数几个值得拦住用户的时刻:**Ledge 一走,就再没有任何东西能把那个窗口弄回来**。
    /// 救援记录还在,但它要等下次启动才重放,而这个人正在退出——他可能今天不会再开它,
    /// 甚至正准备卸载。静默退出等于把一个还在屏外的窗口留给他自己去发现
    /// (2026-08-16 产品复审)。
    ///
    /// 返回 true = 照常退出。数字不进本地化插值(整句插值生成的键与源码字面量对不上,
    /// SPEC §14),拼在标题里。
    private func confirmQuitWithStrandedWindows(count: Int) -> Bool {
        NSApp.activate(ignoringOtherApps: true)   // LSUIElement 不抢一下,弹窗会开在别人后面
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "\(String(localized: "有窗口没能放回屏内")) (\(count))"
        alert.informativeText = String(localized: "这些窗口仍在屏幕外面。留下 Ledge 可以再试一次;直接退出的话,它们要等下次启动 Ledge 才会被找回来。")
        alert.addButton(withTitle: String(localized: "留下并重试"))
        alert.addButton(withTitle: String(localized: "仍然退出"))
        return alert.runModal() != .alertFirstButtonReturn
    }

    /// 静默不接管会让用户以为程序坏了,必须说清楚;
    /// 同时给一个直接退出的出口——留一个不干活的实例在菜单栏只会让人困惑
    private func presentOwnershipNotice() {
        let alert = NSAlert()
        alert.messageText = String(localized: "已有另一个 Ledge 在运行")
        // 必须是单条字面量:`+` 拼接出的是普通 String,整段不再本地化(SPEC §14)
        alert.informativeText = String(localized: "两个实例同时控制同一批窗口会互相覆盖 alpha 与几何,窗口大概率丢失。所以本实例不会接管任何窗口。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "退出本实例"))
        alert.addButton(withTitle: String(localized: "保持运行(不接管)"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSApplication.shared.terminate(nil)
        }
    }

    /// 锁路径不可用时不能把它解释成“另一个实例正在运行”。继续显示菜单/设置
    /// 便于修复权限或目录问题,但必须明确告诉用户本实例没有安全接管窗口。
    private func presentLockUnavailableNotice() {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "无法确认 Ledge 的实例锁")
        alert.informativeText = String(localized: "为避免同时控制同一批窗口,本实例不会接管任何窗口。请检查 Application Support 目录的权限或可用性。")
        alert.addButton(withTitle: String(localized: "退出本实例"))
        alert.addButton(withTitle: String(localized: "保持运行(不接管)"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSApplication.shared.terminate(nil)
        }
    }

    @objc private func toggleFrontmost() {
        guard isOwner else { return AppLog.warning("⚠️ 本实例未持有所有权,不接管窗口") }
        coordinator.toggleFrontmostApp()
    }

    @objc private func openSettings() {
        settingsWindow.show()
    }

    func openInteractionSettings() {
        settingsWindow.show(tab: .edge)
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
