import AppKit
import SayTypeCore

@MainActor
final class StatusItemController: NSObject {
    var onToggle: (() -> Void)?
    var onRequestPermissions: (() -> Void)?
    var onShowWalkthrough: (() -> Void)?

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let statusMenuItem = NSMenuItem(title: "SayType: Ready", action: nil, keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "Toggle Dictation", action: #selector(toggle), keyEquivalent: "")
    private let permissionMenuItem = NSMenuItem(title: "Request Permissions", action: #selector(requestPermissions), keyEquivalent: "")
    private let walkthroughLaunchItem = NSMenuItem(title: "Show Walkthrough on Launch", action: #selector(toggleWalkthroughOnLaunch), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let iconConfiguration = NSImage.SymbolConfiguration(pointSize: 19, weight: .regular)
    private let iconSize = NSSize(width: 19, height: 19)

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        configureMenu()
        render(.idle)
    }

    func render(_ state: SayTypeState) {
        guard let button = statusItem.button else { return }
        button.image = icon(for: state)
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyUpOrDown
        button.contentTintColor = tintColor(for: state)
        button.toolTip = "SayType: \(state.statusText)"
        statusMenuItem.title = "SayType: \(state.statusText)"
    }

    private func configureMenu() {
        statusMenuItem.isEnabled = false
        toggleMenuItem.target = self
        permissionMenuItem.target = self
        walkthroughLaunchItem.target = self
        loginItem.target = self
        menu.delegate = self

        menu.addItem(statusMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(toggleMenuItem)
        menu.addItem(NSMenuItem(title: SayTypeDefaults.hotKey.displayName, action: nil, keyEquivalent: ""))
        menu.addItem(permissionMenuItem)
        menu.addItem(NSMenuItem.separator())
        let guideItem = NSMenuItem(title: "Quick Walkthrough…", action: #selector(showWalkthrough), keyEquivalent: "")
        guideItem.target = self
        menu.addItem(guideItem)
        menu.addItem(walkthroughLaunchItem)
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit SayType", action: #selector(quit), keyEquivalent: "q"))
        menu.items.last?.target = self
        statusItem.menu = menu
    }

    private func icon(for state: SayTypeState) -> NSImage? {
        let symbolName: String
        switch state {
        case .idle:
            symbolName = "waveform.circle.fill"
        case .hotkeyReceived:
            symbolName = "bolt.circle.fill"
        case .preparing:
            symbolName = "arrow.triangle.2.circlepath.circle.fill"
        case .recording:
            symbolName = "mic.circle.fill"
        case .transcribing:
            symbolName = "waveform.circle.fill"
        case .pasting:
            symbolName = "paperplane.circle.fill"
        case .finished:
            symbolName = "checkmark.circle.fill"
        case .failed:
            symbolName = "exclamationmark.triangle.fill"
        }
        let baseImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: state.statusText)
        let image = baseImage?.withSymbolConfiguration(iconConfiguration) ?? baseImage
        if case .recording = state {
            let coloredImage = image?.withSymbolConfiguration(.init(paletteColors: [.systemOrange]))
            coloredImage?.isTemplate = false
            coloredImage?.size = iconSize
            return coloredImage
        }
        image?.isTemplate = true
        image?.size = iconSize
        return image
    }

    private func tintColor(for state: SayTypeState) -> NSColor? {
        switch state {
        case .idle:
            nil
        case .hotkeyReceived, .preparing, .recording:
            .systemOrange
        case .transcribing:
            .systemBlue
        case .pasting:
            .systemPurple
        case .finished:
            .systemGreen
        case .failed:
            .systemRed
        }
    }

    @objc private func toggle() {
        onToggle?()
    }

    @objc private func requestPermissions() {
        onRequestPermissions?()
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    @objc private func showWalkthrough() { onShowWalkthrough?() }

    @objc private func toggleWalkthroughOnLaunch() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: WalkthroughPreferences.showOnLaunchKey), forKey: WalkthroughPreferences.showOnLaunchKey)
    }

    @objc private func toggleLogin() {
        do {
            try LoginItemController.setEnabled(!LoginItemController.isEnabled)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn’t change Start at Login"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "Open Login Items")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { LoginItemController.openSettings() }
        }
    }
}

extension StatusItemController: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        walkthroughLaunchItem.state = UserDefaults.standard.bool(forKey: WalkthroughPreferences.showOnLaunchKey) ? .on : .off
        loginItem.state = LoginItemController.isEnabled ? .on : .off
        loginItem.title = LoginItemController.requiresApproval ? "Start at Login — Allow in Settings…" : "Start at Login"
    }
}
