import AppKit
import Carbon.HIToolbox
import IOKit.hid

final class MouseSideButtonRemapper {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var hidManager: IOHIDManager?
    private var keyboardEventSource: CGEventSource?

    private var lastDispatchTimeByButton: [Int64: CFAbsoluteTime] = [:]
    private var lastKeyboardMarkerByDevice: [UInt: (code: Int64, timestamp: CFAbsoluteTime)] = [:]
    private var lastKeyboardMarkerPruneTime: CFAbsoluteTime = 0
    private var pendingBackAction: PendingBackAction?
    private var pendingBackToken: UInt64 = 0
    private var missionControlCooldownUntil: CFAbsoluteTime = 0

    private let dedupeInterval: CFTimeInterval = 0.08
    private let keyboardMarkerTimeout: CFTimeInterval = 0.25
    private let keyboardMarkerPruneInterval: CFTimeInterval = 2.0
    private var doubleBackWindow: CFTimeInterval = 0.35
    private let missionControlCooldown: CFTimeInterval = 0.4

    private(set) var isRunning = false

    private struct PendingBackAction {
        let source: EventSourceKind
        let timestamp: CFAbsoluteTime
        let token: UInt64
    }

    private enum EventSourceKind {
        case cgEventTap
        case hidButton
        case hidConsumerBack
        case hidConsumerForward
        case hidKeyboardLeftArrow
        case hidKeyboardRightArrow

        var debugLabel: String {
            switch self {
            case .cgEventTap:
                return "CGEventTap"
            case .hidButton:
                return "IOHID-Button"
            case .hidConsumerBack:
                return "IOHID-ConsumerBack"
            case .hidConsumerForward:
                return "IOHID-ConsumerForward"
            case .hidKeyboardLeftArrow:
                return "IOHID-KeyboardLeftArrow"
            case .hidKeyboardRightArrow:
                return "IOHID-KeyboardRightArrow"
            }
        }
    }

    // Lifecycle: create event tap, attach to main run loop, and keep references alive.
    func start() -> Bool {
        guard eventTap == nil else {
            return true
        }

        let mask = CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.otherMouseUp.rawValue)

        let userInfo = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())

        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.eventTapCallback,
            userInfo: userInfo
        ) else {
            MouseFixLogger.error("Failed to create CGEvent tap. Check Accessibility permission.")
            isRunning = false
            return false
        }

        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)

        self.eventTap = eventTap
        self.runLoopSource = runLoopSource

        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        startHIDFallback()

        isRunning = true
        MouseFixLogger.debug("Event tap started.")
        return true
    }

    // Runtime setting: update Back double-press window in seconds.
    func updateDoubleBackWindow(_ seconds: TimeInterval) {
        let clamped = min(max(seconds, 0.12), 1.0)
        doubleBackWindow = clamped
        cancelPendingBackAction()
        MouseFixLogger.debug("Updated Back double-press delay to \(clamped)s")
    }

    // Lifecycle cleanup: disable tap and detach from run loop.
    func stop() {
        guard let eventTap else { return }

        CGEvent.tapEnable(tap: eventTap, enable: false)

        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }

        stopHIDFallback()

        self.eventTap = nil
        self.runLoopSource = nil
        self.keyboardEventSource = nil
        self.lastDispatchTimeByButton.removeAll()
        self.lastKeyboardMarkerByDevice.removeAll()
        self.lastKeyboardMarkerPruneTime = 0
        self.pendingBackAction = nil
        self.pendingBackToken = 0
        self.missionControlCooldownUntil = 0
        self.isRunning = false

        MouseFixLogger.debug("Event tap stopped.")
    }

    deinit {
        stop()
    }

    // CGEvent callback bridge: forward to instance method via unmanaged pointer.
    private static let eventTapCallback: CGEventTapCallBack = { proxy, type, event, userInfo in
        guard let userInfo else {
            return Unmanaged.passUnretained(event)
        }

        let manager = Unmanaged<MouseSideButtonRemapper>.fromOpaque(userInfo).takeUnretainedValue()
        return manager.handleEvent(proxy: proxy, type: type, event: event)
    }

    private static let hidInputValueCallback: IOHIDValueCallback = { context, _, _, value in
        guard let context else { return }
        let manager = Unmanaged<MouseSideButtonRemapper>.fromOpaque(context).takeUnretainedValue()
        manager.handleHIDValue(value)
    }

    private func handleEvent(proxy _: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // Tap may be auto-disabled by the system; immediately re-enable.
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
                MouseFixLogger.debug("Event tap disabled by \(type). Re-enabled.")
            }
            return Unmanaged.passUnretained(event)

        case .otherMouseDown, .otherMouseUp:
            let buttonNumber = event.getIntegerValueField(.mouseEventButtonNumber)

            if buttonNumber == 4 || buttonNumber == 5 {
                if type == .otherMouseDown {
                    handleSideButtonPress(buttonNumber: buttonNumber, source: .cgEventTap, now: CFAbsoluteTimeGetCurrent())
                }
                // Returning nil blocks original side-button event from reaching apps.
                return nil
            }

            MouseFixLogger.debug("otherMouse event buttonNumber=\(buttonNumber), type=\(type)")
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleHIDValue(_ value: IOHIDValue) {
        let rawValue = IOHIDValueGetIntegerValue(value)
        guard rawValue != 0 else { return } // only handle button press

        let element = IOHIDValueGetElement(value)
        let usagePage = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let now = CFAbsoluteTimeGetCurrent()

        switch usagePage {
        case UInt32(kHIDPage_Button):
            guard usage >= 4 else { return }
            handleSideButtonPress(buttonNumber: Int64(usage), source: .hidButton, now: now)

        case 0x0C:
            switch usage {
            case 0x0224:
                handleSideButtonPress(buttonNumber: 4, source: .hidConsumerBack, now: now)
            case 0x0225:
                handleSideButtonPress(buttonNumber: 5, source: .hidConsumerForward, now: now)
            default:
                MouseFixLogger.debug("Consumer HID usage=0x\(String(usage, radix: 16)), value=\(rawValue)")
            }

        case 0x07:
            handleKeyboardUsage(usage: usage, rawValue: rawValue, element: element, now: now)

        default:
            return
        }
    }

    private func handleKeyboardUsage(usage: UInt32, rawValue: CFIndex, element: IOHIDElement, now: CFAbsoluteTime) {
        let device = IOHIDElementGetDevice(element)
        let deviceID = hidDeviceID(device)

        // UGREEN receiver pattern observed:
        // usage=0xffffffff, value=79/80 immediately before usage=0x4f/0x50.
        if usage == UInt32.max {
            lastKeyboardMarkerByDevice[deviceID] = (code: Int64(rawValue), timestamp: now)
            pruneStaleKeyboardMarkers(now: now)
            MouseFixLogger.debug("HID marker from \(hidDeviceName(device)): code=\(rawValue)")
            return
        }

        guard usage == 0x4F || usage == 0x50 else {
            MouseFixLogger.debug("Keyboard HID usage from \(hidDeviceName(device)): usage=0x\(String(usage, radix: 16)), value=\(rawValue)")
            return
        }

        pruneStaleKeyboardMarkers(now: now)

        if isUGREENKeyboardSideButtonEvent(deviceID: deviceID, usage: usage, now: now) {
            if usage == 0x50 {
                handleSideButtonPress(buttonNumber: 4, source: .hidKeyboardLeftArrow, now: now)
            } else {
                handleSideButtonPress(buttonNumber: 5, source: .hidKeyboardRightArrow, now: now)
            }
            return
        }

        MouseFixLogger.debug("Keyboard HID usage from \(hidDeviceName(device)): usage=0x\(String(usage, radix: 16)), value=\(rawValue)")
    }

    private func handleSideButtonPress(buttonNumber: Int64, source: EventSourceKind, now: CFAbsoluteTime) {
        guard buttonNumber == 4 || buttonNumber == 5 else {
            MouseFixLogger.debug("Ignoring non-side button=\(buttonNumber) from \(source.debugLabel)")
            return
        }

        if missionControlCooldownUntil > now {
            MouseFixLogger.debug("Ignoring side button during Mission Control cooldown.")
            return
        }

        // Forward stays immediate.
        if buttonNumber == 5 {
            flushPendingBackActionIfNeeded(force: true, now: now)
            dispatchMappedShortcut(buttonNumber: 5, source: source)
            return
        }

        // Back double-press inside window => Mission Control.
        if let pending = pendingBackAction {
            // Ignore duplicate callbacks from one physical click.
            if (now - pending.timestamp) <= dedupeInterval {
                MouseFixLogger.debug("Ignoring duplicate Back callback while waiting for double-press.")
                return
            }

            if (now - pending.timestamp) <= doubleBackWindow {
                cancelPendingBackAction()
                missionControlCooldownUntil = now + missionControlCooldown
                openMissionControl()
                MouseFixLogger.debug("Detected double-press Back -> Mission Control.")
                return
            }

            // Pending back timed out before this press, flush it then start a new one.
            flushPendingBackActionIfNeeded(force: true, now: now)
        }

        pendingBackToken &+= 1
        pendingBackAction = PendingBackAction(
            source: source,
            timestamp: now,
            token: pendingBackToken
        )
        schedulePendingBackAction(token: pendingBackToken)
    }

    private func schedulePendingBackAction(token: UInt64) {
        let delay = doubleBackWindow
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.flushPendingBackActionIfNeeded(token: token, now: CFAbsoluteTimeGetCurrent())
        }
    }

    private func flushPendingBackActionIfNeeded(token: UInt64? = nil, force: Bool = false, now: CFAbsoluteTime) {
        guard let pending = pendingBackAction else { return }

        if let token, pending.token != token {
            return
        }

        if !force, (now - pending.timestamp) < doubleBackWindow {
            return
        }

        pendingBackAction = nil
        dispatchMappedShortcut(buttonNumber: 4, source: pending.source)
    }

    private func cancelPendingBackAction() {
        pendingBackAction = nil
    }

    private func openMissionControl() {
        let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true

        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, error in
            if let error {
                MouseFixLogger.error("Failed to open Mission Control.app: \(error.localizedDescription)")
                self?.sendMissionControlShortcutFallback()
                return
            }

            MouseFixLogger.debug("Mission Control opened.")
        }
    }

    private func sendMissionControlShortcutFallback() {
        guard let source = resolveKeyboardEventSource() else {
            MouseFixLogger.error("Fallback failed: cannot create keyboard event source for Ctrl+Up.")
            return
        }

        let upArrow = CGKeyCode(kVK_UpArrow)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: upArrow, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: upArrow, keyDown: false)
        else {
            MouseFixLogger.error("Fallback failed: cannot create Ctrl+Up events.")
            return
        }

        keyDown.flags = .maskControl
        keyUp.flags = .maskControl
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private func dispatchMappedShortcut(buttonNumber: Int64, source: EventSourceKind) {
        // Some mice can emit both CGEvent and IOHID callbacks for one physical press.
        // A tiny debounce avoids double-triggering back/forward.
        let now = CFAbsoluteTimeGetCurrent()
        if let last = lastDispatchTimeByButton[buttonNumber], (now - last) < dedupeInterval {
            return
        }
        lastDispatchTimeByButton[buttonNumber] = now

        switch buttonNumber {
        case 4:
            sendCommandShortcut(keyCode: CGKeyCode(kVK_ANSI_LeftBracket))
            MouseFixLogger.debug("Button 4 (\(source.debugLabel)) -> Cmd + [ (Back)")

        case 5:
            sendCommandShortcut(keyCode: CGKeyCode(kVK_ANSI_RightBracket))
            MouseFixLogger.debug("Button 5 (\(source.debugLabel)) -> Cmd + ] (Forward)")

        default:
            MouseFixLogger.debug("Unmapped buttonNumber=\(buttonNumber) from \(source.debugLabel)")
        }
    }

    private func isUGREENKeyboardSideButtonEvent(deviceID: UInt, usage: UInt32, now: CFAbsoluteTime) -> Bool {
        guard let marker = lastKeyboardMarkerByDevice[deviceID] else { return false }
        guard (now - marker.timestamp) <= keyboardMarkerTimeout else { return false }

        // Expected pair observed in logs:
        // code 79 -> usage 0x4f (RightArrow), code 80 -> usage 0x50 (LeftArrow)
        if marker.code == 79 && usage == 0x4F { return true }
        if marker.code == 80 && usage == 0x50 { return true }

        return false
    }

    private func pruneStaleKeyboardMarkers(now: CFAbsoluteTime) {
        guard (now - lastKeyboardMarkerPruneTime) >= keyboardMarkerPruneInterval else { return }

        lastKeyboardMarkerPruneTime = now
        lastKeyboardMarkerByDevice = lastKeyboardMarkerByDevice.filter { _, marker in
            (now - marker.timestamp) <= keyboardMarkerTimeout
        }
    }

    private func hidDeviceID(_ device: IOHIDDevice) -> UInt {
        UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
    }

    private func hidDeviceName(_ device: IOHIDDevice) -> String {
        if let cfName = IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) {
            if let name = cfName as? String, !name.isEmpty {
                return name
            }
        }
        return "UnknownHIDDevice"
    }

    private func startHIDFallback() {
        guard hidManager == nil else { return }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))

        // Match all HID devices; some wireless receivers expose side buttons as
        // Consumer Control on a non-mouse interface.
        IOHIDManagerSetDeviceMatching(manager, nil)

        // Keep callback traffic small by matching only input elements we care about.
        let inputMatches: [CFDictionary] = [
            [kIOHIDElementUsagePageKey as String: kHIDPage_Button] as CFDictionary,
            [kIOHIDElementUsagePageKey as String: 0x0C, kIOHIDElementUsageKey as String: 0x0224] as CFDictionary,
            [kIOHIDElementUsagePageKey as String: 0x0C, kIOHIDElementUsageKey as String: 0x0225] as CFDictionary,
            [kIOHIDElementUsagePageKey as String: 0x07, kIOHIDElementUsageKey as String: 0x4F] as CFDictionary,
            [kIOHIDElementUsagePageKey as String: 0x07, kIOHIDElementUsageKey as String: 0x50] as CFDictionary,
            [kIOHIDElementUsagePageKey as String: 0x07, kIOHIDElementUsageKey as String: Int64(UInt32.max)] as CFDictionary,
        ]
        IOHIDManagerSetInputValueMatchingMultiple(manager, inputMatches as CFArray)

        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerRegisterInputValueCallback(manager, Self.hidInputValueCallback, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)

        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if openResult != kIOReturnSuccess {
            MouseFixLogger.error("IOHID fallback open failed: \(openResult)")
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            return
        }

        hidManager = manager
        MouseFixLogger.debug("IOHID fallback started.")
    }

    private func stopHIDFallback() {
        guard let hidManager else { return }

        IOHIDManagerUnscheduleFromRunLoop(hidManager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.hidManager = nil

        MouseFixLogger.debug("IOHID fallback stopped.")
    }

    // Send synthetic keyboard shortcut by posting keyDown/keyUp with Cmd modifier.
    private func sendCommandShortcut(keyCode: CGKeyCode) {
        guard let source = resolveKeyboardEventSource() else {
            MouseFixLogger.error("Failed to create CGEventSource for keyboard remap.")
            return
        }

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        else {
            MouseFixLogger.error("Failed to create synthetic keyboard events.")
            return
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private func resolveKeyboardEventSource() -> CGEventSource? {
        if let keyboardEventSource {
            return keyboardEventSource
        }

        guard let source = CGEventSource(stateID: .combinedSessionState) else {
            return nil
        }

        keyboardEventSource = source
        return source
    }
}
