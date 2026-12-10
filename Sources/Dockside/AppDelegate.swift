import AppKit
import ApplicationServices
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let engine = Engine()
    private var trustTimer: Timer?
    private var started = false

    private var enabledItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var permissionItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `open Dockside.app --args --enable-login` turns on Open at Login (used by the install script).
        if CommandLine.arguments.contains("--enable-login"), SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        UserDockSetting.capture()
        quitOnSignals()
        buildMenu()
        // Accessibility is required to read and resize windows and to see clicks.
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            startEngine()
        } else {
            Trace.log("waiting for Accessibility permission")
            permissionItem.isHidden = false
            trustTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                if AXIsProcessTrusted() { self?.startEngine() }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Leave the Dock as the user had it before Dockside.
        UserDockSetting.restore(forget: true)
    }

    /// `kill`, logout scripts and the like send signals rather than a quit
    /// event; route them through a normal quit so the Dock setting is restored.
    private var signalSources: [DispatchSourceSignal] = []

    private func quitOnSignals() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    private func startEngine() {
        guard !started else { return }
        started = true
        trustTimer?.invalidate()
        permissionItem.isHidden = true
        engine.enabled = UserDefaults.standard.object(forKey: "enabled") as? Bool ?? true
        engine.start()
        refreshMenu()
    }

    // MARK: - Menu

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let iconURL = Bundle.main.url(forResource: "DocksideMark", withExtension: "png"),
           let icon = NSImage(contentsOf: iconURL) {
            // The PNG is rendered at 2x for crispness; its logical menu bar size is 18 pt.
            icon.size = NSSize(width: 18, height: 18)
            icon.isTemplate = true
            statusItem.button?.image = icon
        } else {
            statusItem.button?.image = NSImage(systemSymbolName: "dock.rectangle",
                                               accessibilityDescription: "Dockside")
        }
        statusItem.button?.image?.accessibilityDescription = "Dockside"
        let menu = NSMenu()

        permissionItem = NSMenuItem(title: "Grant Accessibility Access…",
                                    action: #selector(openAccessibility), keyEquivalent: "")
        permissionItem.target = self
        permissionItem.isHidden = true
        menu.addItem(permissionItem)

        enabledItem = NSMenuItem(title: "Auto-hide Dock When Needed", action: #selector(toggleEnabled),
                                 keyEquivalent: "")
        enabledItem.target = self
        menu.addItem(enabledItem)

        loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(loginItem)

        let forget = NSMenuItem(title: "Forget Learned Apps", action: #selector(forgetApps), keyEquivalent: "")
        forget.target = self
        menu.addItem(forget)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Dockside", action: #selector(NSApplication.terminate(_:)),
                                keyEquivalent: "q"))
        statusItem.menu = menu
        refreshMenu()
    }

    private func refreshMenu() {
        enabledItem.state = engine.enabled ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func toggleEnabled() {
        engine.enabled.toggle()
        UserDefaults.standard.set(engine.enabled, forKey: "enabled")
        refreshMenu()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
        refreshMenu()
    }

    @objc private func forgetApps() { engine.forgetLearnedApps() }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}
