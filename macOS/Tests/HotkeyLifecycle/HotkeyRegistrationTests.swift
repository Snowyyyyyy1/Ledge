import AppKit
import Carbon.HIToolbox
import XCTest

@MainActor
final class AppConfig {
    static let shared = AppConfig()
    var revealHotkeyEnabled = true
    var revealHotkey = GlobalHotkeys.Choice.optionCommandS
    var stowHotkeyEnabled = true
    var stowHotkey = GlobalHotkeys.Choice.optionCommandBackslash
}

@MainActor
private final class RegistrationEffects {
    let handler = EventHandlerRef(bitPattern: 1)!
    let hotkey = EventHotKeyRef(bitPattern: 2)!
    var handlerCode: OSStatus = noErr
    var registrationCode: OSStatus = noErr
    var failedBinding: GlobalHotkeys.Binding?
    var suppliesHandler = true
    var suppliesHotkey = true
    var installs = 0
    var registered: [GlobalHotkeys.Binding] = []
    var unregistered = 0
    var removed = 0

    var effects: GlobalHotkeys.Effects {
        GlobalHotkeys.Effects(
            installHandler: {
                self.installs += 1
                return (self.handlerCode, self.suppliesHandler ? self.handler : nil)
            },
            register: { binding, _ in
                self.registered.append(binding)
                let code = self.failedBinding == nil || self.failedBinding == binding ? self.registrationCode : noErr
                return (code, self.suppliesHotkey ? self.hotkey : nil)
            },
            unregister: { _ in self.unregistered += 1 },
            removeHandler: { _ in self.removed += 1 }
        )
    }
}

@MainActor
final class HotkeyRegistrationTests: XCTestCase {
    func testSettingsOnlyStatusDoesNotClaimRegistration() async {
        let status = GlobalHotkeys.Status()
        XCTAssertEqual(status.state(for: .reveal, enabled: true, choice: .optionCommandS), .notRunning)
        XCTAssertEqual(status.state(for: .reveal, enabled: false, choice: .optionCommandS), .disabled)
    }

    func testDuplicateChoicesDisableBothAndReleasePreviousRegistrations() async {
        let effects = RegistrationEffects()
        let status = GlobalHotkeys.Status()
        let hotkeys = GlobalHotkeys(status: status, effects: effects.effects)
        hotkeys.reload(reveal: .optionCommandS, stow: .optionCommandBackslash)
        XCTAssertEqual(effects.registered, [.reveal, .stow])
        hotkeys.reload(reveal: .optionCommandS, stow: .optionCommandS)
        XCTAssertEqual(status.registrations[.reveal]?.state, .duplicateBinding)
        XCTAssertEqual(status.registrations[.stow]?.state, .duplicateBinding)
        XCTAssertEqual(effects.installs, 1)
        XCTAssertEqual(effects.unregistered, 2)
        XCTAssertEqual(effects.removed, 1)
        hotkeys.stop()
    }

    func testRegistrationFailureIsPublishedAndFailedReferenceIsCleaned() async {
        let effects = RegistrationEffects()
        effects.registrationCode = -9876
        let status = GlobalHotkeys.Status()
        let hotkeys = GlobalHotkeys(status: status, effects: effects.effects)
        hotkeys.reload(reveal: .optionCommandS, stow: nil)
        XCTAssertEqual(status.registrations[.reveal]?.state, .failed(-9876))
        XCTAssertEqual(status.registrations[.stow]?.state, .disabled)
        XCTAssertEqual(effects.unregistered, 1)
        hotkeys.stop()
        XCTAssertEqual(effects.unregistered, 1)
        XCTAssertEqual(effects.removed, 1)
    }

    func testOccupiedByOtherAppPublishesDedicatedState() async {
        let effects = RegistrationEffects()
        effects.registrationCode = OSStatus(eventHotKeyExistsErr)
        let status = GlobalHotkeys.Status()
        let hotkeys = GlobalHotkeys(status: status, effects: effects.effects)
        hotkeys.reload(reveal: .optionCommandS, stow: nil)
        XCTAssertEqual(status.registrations[.reveal]?.state, .occupiedByOtherApp)
        XCTAssertEqual(effects.unregistered, 1)
        hotkeys.stop()
    }

    func testOneRegistrationFailureDoesNotHideTheOtherSuccess() async {
        let effects = RegistrationEffects()
        effects.failedBinding = .stow
        effects.registrationCode = -99
        let status = GlobalHotkeys.Status()
        let hotkeys = GlobalHotkeys(status: status, effects: effects.effects)
        hotkeys.reload(reveal: .optionCommandS, stow: .optionCommandA)
        XCTAssertEqual(status.registrations[.reveal]?.state, .registered)
        XCTAssertEqual(status.registrations[.stow]?.state, .failed(-99))
        hotkeys.stop()
        XCTAssertEqual(effects.unregistered, 2)
    }

    func testHandlerFailureDoesNotAttemptRegistration() async {
        let effects = RegistrationEffects()
        effects.handlerCode = -42
        let status = GlobalHotkeys.Status()
        let hotkeys = GlobalHotkeys(status: status, effects: effects.effects)
        hotkeys.reload(reveal: .optionCommandS, stow: .optionCommandA)
        XCTAssertEqual(status.registrations[.reveal]?.state, .failed(-42))
        XCTAssertEqual(status.registrations[.stow]?.state, .failed(-42))
        XCTAssertTrue(effects.registered.isEmpty)
        XCTAssertEqual(effects.removed, 1)
        hotkeys.stop()
    }

    func testSuccessWithoutReferenceDoesNotClaimRegistration() async {
        let effects = RegistrationEffects()
        effects.suppliesHandler = false
        let status = GlobalHotkeys.Status()
        let hotkeys = GlobalHotkeys(status: status, effects: effects.effects)
        hotkeys.reload(reveal: .optionCommandS, stow: nil)
        XCTAssertEqual(status.registrations[.reveal]?.state, .failed(noErr))
        XCTAssertTrue(effects.registered.isEmpty)
        effects.suppliesHandler = true
        effects.suppliesHotkey = false
        hotkeys.reload(reveal: .optionCommandS, stow: nil)
        XCTAssertEqual(status.registrations[.reveal]?.state, .failed(noErr))
        hotkeys.stop()
    }

    func testStopAndReloadPublishCurrentChoiceAndDisabledState() async {
        let effects = RegistrationEffects()
        let status = GlobalHotkeys.Status()
        let hotkeys = GlobalHotkeys(status: status, effects: effects.effects)
        hotkeys.reload(reveal: .optionCommandS, stow: nil)
        XCTAssertEqual(status.state(for: .reveal, enabled: true, choice: .optionCommandS), .registered)
        XCTAssertEqual(status.state(for: .reveal, enabled: true, choice: .optionCommandA), .notRunning)
        hotkeys.stop()
        XCTAssertEqual(status.registrations[.reveal]?.state, .notRunning)
        XCTAssertNil(GlobalHotkeysHolder.shared)
        hotkeys.stop()
        XCTAssertEqual(effects.removed, 1)
        hotkeys.reload(reveal: nil, stow: .optionCommandA)
        XCTAssertEqual(status.registrations[.reveal]?.state, .disabled)
        XCTAssertEqual(status.state(for: .stow, enabled: true, choice: .optionCommandA), .registered)
        hotkeys.stop()
        hotkeys.reload(reveal: nil, stow: nil)
        XCTAssertEqual(status.registrations[.stow]?.state, .disabled)
        XCTAssertEqual(effects.installs, 2)
        hotkeys.stop()
    }
}
