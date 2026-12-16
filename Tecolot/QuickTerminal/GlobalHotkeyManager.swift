//
//  GlobalHotkeyManager.swift
//  Tecolot
//
//  Registers a single system-wide hotkey via Carbon RegisterEventHotKey so the
//  Quick Terminal can be summoned over any app without Accessibility permission.
//

import Carbon.HIToolbox
import Foundation
import Observation

@MainActor
protocol GlobalHotkeyManaging: AnyObject {
    var onHotKeyPressed: (() -> Void)? { get set }
    var lastRegistrationError: String? { get }
    @discardableResult
    func register(_ hotkey: QuickTerminalHotkey?) -> OSStatus
    func unregister()
    func setSuspended(_ suspended: Bool, reason: String)
}

extension GlobalHotkeyManaging {
    func setSuspended(_ suspended: Bool) {
        setSuspended(suspended, reason: "default")
    }
}

@Observable
@MainActor
final class GlobalHotkeyManager: GlobalHotkeyManaging {
    static let shared = GlobalHotkeyManager()

    private static let signature: OSType = 0x5443_4C54 // 'TCLT'
    private static let hotKeyID: UInt32 = 1

    @ObservationIgnored var onHotKeyPressed: (() -> Void)?
    private(set) var lastRegistrationError: String?

    @ObservationIgnored private var eventHandlerRef: EventHandlerRef?
    @ObservationIgnored private var hotKeyRef: EventHotKeyRef?
    @ObservationIgnored private var registeredHotkey: QuickTerminalHotkey?
    @ObservationIgnored private var suspensionReasons: Set<String> = []

    var isSuspended: Bool {
        !suspensionReasons.isEmpty
    }

    init() {}

    deinit {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    @discardableResult
    func register(_ hotkey: QuickTerminalHotkey?) -> OSStatus {
        registeredHotkey = hotkey
        unregisterCarbonHotKey()
        lastRegistrationError = nil

        guard let hotkey else {
            return noErr
        }
        guard !isSuspended else {
            return noErr
        }
        return installAndRegisterCarbonHotKey(hotkey)
    }

    func unregister() {
        registeredHotkey = nil
        unregisterCarbonHotKey()
        lastRegistrationError = nil
    }

    func setSuspended(_ suspended: Bool, reason: String = "default") {
        let wasSuspended = isSuspended
        if suspended {
            suspensionReasons.insert(reason)
        } else {
            suspensionReasons.remove(reason)
        }
        guard wasSuspended != isSuspended else {
            return
        }
        if isSuspended {
            unregisterCarbonHotKey()
        } else if let registeredHotkey {
            _ = installAndRegisterCarbonHotKey(registeredHotkey)
        }
    }

    private func installEventHandlerIfNeeded() -> OSStatus {
        guard eventHandlerRef == nil else {
            return noErr
        }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef, let userData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr,
                      hotKeyID.signature == GlobalHotkeyManager.signature,
                      hotKeyID.id == GlobalHotkeyManager.hotKeyID
                else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    manager.handleHotKeyEvent()
                }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )
        return status
    }

    private func installAndRegisterCarbonHotKey(_ hotkey: QuickTerminalHotkey) -> OSStatus {
        let handlerStatus = installEventHandlerIfNeeded()
        guard handlerStatus == noErr else {
            lastRegistrationError = "Could not install macOS hotkey handler (error \(handlerStatus))."
            return handlerStatus
        }

        let id = EventHotKeyID(signature: Self.signature, id: Self.hotKeyID)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(hotkey.keyCode),
            hotkey.carbonModifiers,
            id,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRef = ref
            lastRegistrationError = nil
        } else {
            hotKeyRef = nil
            lastRegistrationError = "macOS could not register \(hotkey.displayString) (it may already be in use by another app)."
        }
        return status
    }

    private func unregisterCarbonHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
    }

    private func handleHotKeyEvent() {
        guard !isSuspended else {
            return
        }
        onHotKeyPressed?()
    }
}
