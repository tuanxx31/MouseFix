import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let remapper = MouseSideButtonRemapper()

    private var statusItem: NSStatusItem?
    private var statusLabelItem: NSMenuItem?

    private var permissionPollTimer: Timer?
    private var permissionPollInterval: TimeInterval?
    private var isAccessibilityTrusted = false
    private var hasShownPermissionHelp = false
    private let fastPermissionPollInterval: TimeInterval = 2.0
    private let slowPermissionPollInterval: TimeInterval = 20.0

    private let defaultDoubleBackDelay: TimeInterval = 0.35
    private let doubleBackDelayDefaultsKey = "double_back_delay_seconds"
    private var doubleBackDelayMenuItems: [NSMenuItem: TimeInterval] = [:]

    private struct DoubleBackDelayOption {
        let title: String
        let seconds: TimeInterval
    }

    private let doubleBackDelayOptions: [DoubleBackDelayOption] = [
        .init(title: "200 ms", seconds: 0.20),
        .init(title: "300 ms", seconds: 0.30),
        .init(title: "350 ms", seconds: 0.35),
        .init(title: "450 ms", seconds: 0.45),
        .init(title: "600 ms", seconds: 0.60),
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        setupStatusBar()
        applyConfiguredDoubleBackDelay(persist: false)

        // Avoid presenting prompts during initial AppKit layout pass.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.startRemapperFlow(promptForAccessibility: true)
            self.startPermissionPolling()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        permissionPollInterval = nil
        remapper.stop()
    }

    // MARK: - Permission + Startup

    @discardableResult
    private func startRemapperFlow(promptForAccessibility: Bool) -> Bool {
        let trusted = AccessibilityPermission.isTrusted(prompt: promptForAccessibility)
        isAccessibilityTrusted = trusted

        guard trusted else {
            remapper.stop()
            updateStatusLabel()
            showPermissionHelpIfNeeded()
            return false
        }

        hasShownPermissionHelp = false

        if !remapper.isRunning {
            _ = remapper.start()
        }

        updateStatusLabel()
        return true
    }

    private func startPermissionPolling() {
        restartPermissionPolling(interval: isAccessibilityTrusted ? slowPermissionPollInterval : fastPermissionPollInterval)
    }

    private func restartPermissionPolling(interval: TimeInterval) {
        guard permissionPollTimer == nil || permissionPollInterval != interval else { return }

        permissionPollTimer?.invalidate()
        permissionPollInterval = interval

        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }

            let trusted = self.startRemapperFlow(promptForAccessibility: false)
            self.restartPermissionPolling(interval: trusted ? self.slowPermissionPollInterval : self.fastPermissionPollInterval)
        }

        permissionPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func showPermissionHelpIfNeeded() {
        guard !hasShownPermissionHelp else { return }
        hasShownPermissionHelp = true

        // Defer modal UI to reduce risk of layout recursion warnings at startup.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }

            let alert = NSAlert()
            alert.messageText = "MouseFix cần quyền Accessibility"
            alert.informativeText = "Mở System Settings > Privacy & Security > Accessibility, bật MouseFix, sau đó nhấn Retry Permission Check trong menu bar icon."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Open Settings")
            alert.addButton(withTitle: "Not Now")

            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                self.openAccessibilitySettings()
            }
        }
    }

    // MARK: - Menu Bar

    private func setupStatusBar() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.statusItem = statusItem

        if let button = statusItem.button {
            if let image = NSImage(named: "MenuBarIcon") {
                image.isTemplate = true
                button.image = image
            } else {
                let fallbackImage = NSImage(systemSymbolName: "computermouse.fill", accessibilityDescription: "MouseFix")
                if let fallbackImage {
                    fallbackImage.isTemplate = true
                    button.image = fallbackImage
                } else {
                    button.title = "MF"
                }
            }
            button.toolTip = "MouseFix"
        }

        let menu = NSMenu()

        let statusLabelItem = NSMenuItem(title: "Status: Starting...", action: nil, keyEquivalent: "")
        statusLabelItem.isEnabled = false
        self.statusLabelItem = statusLabelItem
        menu.addItem(statusLabelItem)

        menu.addItem(.separator())
        let doubleClickDelayItem = NSMenuItem(title: "Back Double-click Delay", action: nil, keyEquivalent: "")
        let delaySubmenu = NSMenu(title: "Back Double-click Delay")
        doubleBackDelayMenuItems.removeAll()
        for option in doubleBackDelayOptions {
            let item = NSMenuItem(title: option.title, action: #selector(selectDoubleBackDelayAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: option.seconds)
            delaySubmenu.addItem(item)
            doubleBackDelayMenuItems[item] = option.seconds
        }
        menu.setSubmenu(delaySubmenu, for: doubleClickDelayItem)
        menu.addItem(doubleClickDelayItem)

        menu.addItem(.separator())

        let openSettingsItem = NSMenuItem(title: "Open Accessibility Settings", action: #selector(openAccessibilitySettingsAction), keyEquivalent: ",")
        openSettingsItem.target = self
        menu.addItem(openSettingsItem)

        let retryItem = NSMenuItem(title: "Retry Permission Check", action: #selector(retryPermissionCheckAction), keyEquivalent: "r")
        retryItem.target = self
        menu.addItem(retryItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit MouseFix", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu

        updateStatusLabel()
    }
    
    private func updateStatusLabel() {
        guard let statusLabelItem else { return }

        if !isAccessibilityTrusted {
            statusLabelItem.title = "Status: Waiting for Accessibility permission"
        } else if remapper.isRunning {
            statusLabelItem.title = "Status: Active (Btn 4 = Back, Btn 5 = Forward, Back x2 = Mission Control)"
        } else {
            statusLabelItem.title = "Status: Event tap not running"
        }
    }

    @objc private func openAccessibilitySettingsAction() {
        openAccessibilitySettings()
    }

    @objc private func retryPermissionCheckAction() {
        let trusted = startRemapperFlow(promptForAccessibility: true)
        restartPermissionPolling(interval: trusted ? slowPermissionPollInterval : fastPermissionPollInterval)
    }

    @objc private func selectDoubleBackDelayAction(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NSNumber else { return }
        applyDoubleBackDelay(number.doubleValue, persist: true)
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }

    private func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return
        }

        NSWorkspace.shared.open(url)
    }

    private func applyConfiguredDoubleBackDelay(persist: Bool) {
        let configured = UserDefaults.standard.object(forKey: doubleBackDelayDefaultsKey) as? NSNumber
        let seconds = configured?.doubleValue ?? defaultDoubleBackDelay
        applyDoubleBackDelay(seconds, persist: persist)
    }

    private func applyDoubleBackDelay(_ seconds: TimeInterval, persist: Bool) {
        remapper.updateDoubleBackWindow(seconds)

        if persist {
            UserDefaults.standard.set(seconds, forKey: doubleBackDelayDefaultsKey)
        }

        for (item, value) in doubleBackDelayMenuItems {
            item.state = abs(value - seconds) < 0.001 ? .on : .off
        }
    }
}

private enum AccessibilityPermission {
    static func isTrusted(prompt: Bool) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }

        return AXIsProcessTrusted()
    }
}
