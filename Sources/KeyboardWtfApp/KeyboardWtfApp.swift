import AppKit
import KeyboardWtfCore
import SwiftUI

@main
enum KeyboardWtfMain {
    static func main() {
        if BrowserNativeMessagingHost.isNativeHostInvocation(CommandLine.arguments) {
            exit(BrowserNativeMessagingHost.run())
        }
        KeyboardWtfApp.main()
    }
}

struct KeyboardWtfApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    var body: some Scene { Settings { SettingsView(environment: appDelegate.environment) } }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let initialSettingsShownKey = "keyboard.wtf.initial-settings-shown"
    private(set) var environment: AppEnvironment?
    private var overlay: OverlayPanelController?
    private var menuBar: MenuBarController?
    private var settingsWindow: NSWindow?
    private var browserProgress: BrowserAutomationProgressPanelController?
    private var timerPanel: TimerProgressPanelController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("keyboard.wtf menu bar assistant")
        do {
            let environment = try AppEnvironment(); self.environment = environment
            environment.presentSettings = { [weak self] in self?.showSettings() }
            overlay = OverlayPanelController(store: environment.state, coordinator: environment.coordinator)
            menuBar = MenuBarController(coordinator: environment.coordinator, openSettings: { [weak self] in self?.showSettings() })
            browserProgress = BrowserAutomationProgressPanelController(coordinator: environment.browserCoordinator)
            timerPanel = TimerProgressPanelController(timers: environment.timers)
            do { try environment.hotkeys.register(environment.settings.settings) }
            catch { environment.state.transition(to: AssistantSnapshot(phase: .error, title: "Hotkeys unavailable", detail: error.localizedDescription)) }
            // Ad-hoc rebuilds often leave a stale Accessibility row that no longer
            // matches this binary. Prompt so macOS attaches trust to THIS copy.
            environment.permissionCenter.promptForMissingLaunchPermissions()
            showInitialSettingsIfNeeded()
        } catch {
            environment = nil
        }
    }

    private func showSettings() {
        guard let environment else { return }
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "ORISIS Settings"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SettingsView(environment: environment))
        window.center()
        window.setFrameAutosaveName("keyboard.wtf.settings")
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func showInitialSettingsIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: initialSettingsShownKey) else { return }
        UserDefaults.standard.set(true, forKey: initialSettingsShownKey)
        showSettings()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
