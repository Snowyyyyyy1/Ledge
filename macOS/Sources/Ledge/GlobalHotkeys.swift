import AppKit
import Carbon.HIToolbox
import Combine

// 全局快捷键(P4)。目前两个绑定:
// - **唤回**:不碰鼠标也能把收纳窗口叫出来;
// - **收纳当前窗口**:不必先把这个 App 加进受管列表——见 `SessionCoordinator.stowFrontmostWindow`。
//
// 用 Carbon `RegisterEventHotKey` 而不是 NSEvent 全局 monitor:后者**不消费事件**,
// 按键会同时送达前台 App,和它自己的绑定打架。系统级热键才是这个语义。
//
// 两个绑定共用**一个** event handler,按 `EventHotKeyID.id` 分派。
// 不能各起一个实例:Carbon 回调是 C 函数指针,只能经全局桥拿实例,而那是单槽的。

@MainActor
final class GlobalHotkeys {
    enum Choice: String, CaseIterable, Identifiable, Sendable {
        case optionCommandS
        case optionCommandA
        case controlOptionSpace
        case optionCommandBackslash

        var id: String { rawValue }

        var display: String {
            switch self {
            case .optionCommandS: return "⌥⌘S"
            case .optionCommandA: return "⌥⌘A"
            case .controlOptionSpace: return "⌃⌥Space"
            case .optionCommandBackslash: return "⌥⌘\\"
            }
        }

        var keyCode: UInt32 {
            switch self {
            case .optionCommandS: return UInt32(kVK_ANSI_S)
            case .optionCommandA: return UInt32(kVK_ANSI_A)
            case .controlOptionSpace: return UInt32(kVK_Space)
            case .optionCommandBackslash: return UInt32(kVK_ANSI_Backslash)
            }
        }

        var modifiers: UInt32 {
            switch self {
            case .optionCommandS, .optionCommandA, .optionCommandBackslash:
                return UInt32(optionKey | cmdKey)
            case .controlOptionSpace:
                return UInt32(controlKey | optionKey)
            }
        }
    }

    /// 分派用的绑定标识,同时就是 `EventHotKeyID.id`
    enum Binding: UInt32, CaseIterable {
        case reveal = 1
        case stow = 2
    }

    enum RegistrationState: Equatable {
        case notRunning
        case disabled
        case registered
        /// 本应用内两个动作选了同一个组合(由页脚统一提示,不在单行误报"被别的应用占用")
        case duplicateBinding
        /// Carbon 返回 eventHotKeyExistsErr(-9878):系统或其他应用已占用这个组合
        case occupiedByOtherApp
        case failed(OSStatus)
    }

    struct Registration: Equatable {
        let choice: Choice?
        let state: RegistrationState
    }

    /// The coordinator owns the registrar; settings observe its latest results.
    /// A settings-only preview starts with no results and cannot claim registration.
    @MainActor
    final class Status: ObservableObject {
        static let shared = Status()
        @Published fileprivate(set) var registrations: [Binding: Registration] = [:]

        func state(for binding: Binding, enabled: Bool, choice: Choice) -> RegistrationState {
            guard enabled else { return .disabled }
            guard let registration = registrations[binding], registration.choice == choice else {
                return .notRunning
            }
            return registration.state
        }
    }

    /// Only the four Carbon effects are injected, so tests exercise reload/cleanup itself.
    @MainActor
    struct Effects {
        var installHandler: () -> (OSStatus, EventHandlerRef?)
        var register: (Binding, Choice) -> (OSStatus, EventHotKeyRef?)
        var unregister: (EventHotKeyRef) -> Void
        var removeHandler: (EventHandlerRef) -> Void

        static let live = Effects(
            installHandler: {
                var eventType = EventTypeSpec(
                    eventClass: OSType(kEventClassKeyboard),
                    eventKind: UInt32(kEventHotKeyPressed)
                )
                var handler: EventHandlerRef?
                let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                    var id = EventHotKeyID()
                    let status = GetEventParameter(
                        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id
                    )
                    guard status == noErr, let binding = Binding(rawValue: id.id) else { return noErr }
                    Task { @MainActor in GlobalHotkeysHolder.shared?.onTrigger?(binding) }
                    return noErr
                }, 1, &eventType, nil, &handler)
                return (status, handler)
            },
            register: { binding, choice in
                let id = EventHotKeyID(signature: OSType(0x4C_44_47_45), id: binding.rawValue) // 'LDGE'
                var ref: EventHotKeyRef?
                let status = RegisterEventHotKey(
                    choice.keyCode, choice.modifiers, id, GetApplicationEventTarget(), 0, &ref
                )
                return (status, ref)
            },
            unregister: { UnregisterEventHotKey($0) },
            removeHandler: { RemoveEventHandler($0) }
        )
    }

    private var refs: [Binding: EventHotKeyRef] = [:]
    private var handlerRef: EventHandlerRef?
    private let effects: Effects
    let status: Status
    /// 按下时执行;由 coordinator 注入
    var onTrigger: ((Binding) -> Void)?

    init(status: Status = .shared, effects: Effects = .live) {
        self.status = status
        self.effects = effects
    }

    func reload() {
        let config = AppConfig.shared
        reload(
            reveal: config.revealHotkeyEnabled ? config.revealHotkey : nil,
            stow: config.stowHotkeyEnabled ? config.stowHotkey : nil
        )
    }

    func reload(reveal: Choice?, stow: Choice?) {
        unregister()
        GlobalHotkeysHolder.shared = self
        let choices: [Binding: Choice] = [.reveal: reveal, .stow: stow].compactMapValues { $0 }
        var results: [Binding: Registration] = [:]
        for binding in Binding.allCases {
            results[binding] = Registration(choice: choices[binding], state: .disabled)
        }

        // Neither action wins by registration order. Ask for two distinct shortcuts.
        if let reveal, reveal == stow {
            for binding in Binding.allCases {
                results[binding] = Registration(choice: reveal, state: .duplicateBinding)
            }
            status.registrations = results
            return
        }
        guard !choices.isEmpty else {
            status.registrations = results
            return
        }

        let (handlerStatus, handler) = effects.installHandler()
        guard handlerStatus == noErr, let handler else {
            if let handler { effects.removeHandler(handler) }
            for (binding, choice) in choices {
                results[binding] = Registration(choice: choice, state: .failed(handlerStatus))
            }
            AppLog.warning("⚠️ [Hotkey] event handler 安装失败(err=\(handlerStatus))")
            status.registrations = results
            return
        }
        handlerRef = handler
        for binding in Binding.allCases {
            guard let choice = choices[binding] else { continue }
            let (code, ref) = effects.register(binding, choice)
            if code == noErr, let ref {
                refs[binding] = ref
                results[binding] = Registration(choice: choice, state: .registered)
                AppLog.info("⌨️ [Hotkey] \(binding) 已注册 \(choice.display)")
            } else {
                if let ref { effects.unregister(ref) }
                let occupiedCode = OSStatus(eventHotKeyExistsErr)
                results[binding] = Registration(
                    choice: choice,
                    state: code == occupiedCode ? .occupiedByOtherApp : .failed(code)
                )
                AppLog.warning("⚠️ [Hotkey] \(binding) \(choice.display) 注册失败(err=\(code))")
            }
        }
        status.registrations = results
    }

    func unregister() {
        for ref in refs.values { effects.unregister(ref) }
        refs.removeAll()
        if let handlerRef { effects.removeHandler(handlerRef) }
        handlerRef = nil
        status.registrations = status.registrations.mapValues {
            Registration(choice: $0.choice, state: $0.choice == nil ? .disabled : .notRunning)
        }
    }

    func stop() {
        unregister()
        if GlobalHotkeysHolder.shared === self { GlobalHotkeysHolder.shared = nil }
    }

}

/// Carbon 回调是 C 函数指针,拿不到实例;经此桥接
@MainActor
enum GlobalHotkeysHolder {
    static var shared: GlobalHotkeys?
}
