import AppKit
import SayTypeCore

@MainActor
final class StatusItemController: NSObject {
    var onToggle: (() -> Void)?
    var onRequestPermissions: (() -> Void)?
    var onShowWalkthrough: (() -> Void)?
    var onSelectMode: ((DictationMode) -> Void)?
    var onStartBilingualDownload: (() -> Void)?
    var onCancelBilingualDownload: (() -> Void)?
    var onRemoveBilingualModel: (() -> Void)?
    var isBilingualModelInstalledProvider: (() -> Bool)?

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let statusMenuItem = NSMenuItem(title: "SayType: Ready", action: nil, keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "Toggle Dictation", action: #selector(toggle), keyEquivalent: "")
    private let hotKeyMenuItem = NSMenuItem(title: SayTypeDefaults.hotKey.displayName, action: nil, keyEquivalent: "")
    private let appleModeMenuItem = NSMenuItem(title: "Follow Keyboard (Apple)", action: #selector(selectAppleMode), keyEquivalent: "")
    private let bilingualModeMenuItem = NSMenuItem(title: "Bilingual (English + 中文)", action: #selector(selectBilingualMode), keyEquivalent: "")
    private let removeBilingualModelMenuItem = NSMenuItem(title: "Remove Bilingual Model (680 MB)…", action: #selector(removeBilingualModel), keyEquivalent: "")
    private let permissionMenuItem = NSMenuItem(title: "Request Permissions", action: #selector(requestPermissions), keyEquivalent: "")
    private let walkthroughLaunchItem = NSMenuItem(title: "Show Walkthrough on Launch", action: #selector(toggleWalkthroughOnLaunch), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let iconConfiguration = NSImage.SymbolConfiguration(pointSize: 19, weight: .regular)
    private let iconSize = NSSize(width: 19, height: 19)

    private var currentState: SayTypeState = .idle
    private var currentMode: DictationMode = .default
    private var downloadState: Qwen3ModelDownloader.DownloadState = .idle
    private var isBilingualModelInstalled = false

    override init() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        configureMenu()
        render(.idle)
    }

    func render(_ state: SayTypeState) {
        currentState = state
        guard let button = statusItem.button else { return }
        button.image = icon(for: state)
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyUpOrDown
        button.contentTintColor = tintColor(for: state)
        button.toolTip = "SayType: \(state.statusText)"
        statusMenuItem.title = "SayType: \(state.statusText)"
        updateModeMenuItems()
    }

    func setMode(_ mode: DictationMode) {
        currentMode = mode
        updateModeMenuItems()
    }

    func setDownloadState(_ state: Qwen3ModelDownloader.DownloadState) {
        downloadState = state
        updateModeMenuItems()
    }

    func setBilingualModelInstalled(_ installed: Bool) {
        isBilingualModelInstalled = installed
        updateModeMenuItems()
    }

    func showError(title: String, message: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        _ = alert.runModal()
    }

    private func configureMenu() {
        menu.autoenablesItems = false
        menu.delegate = self

        statusMenuItem.isEnabled = false
        hotKeyMenuItem.isEnabled = false

        toggleMenuItem.target = self
        appleModeMenuItem.target = self
        #if SAYTYPE_MLX
        bilingualModeMenuItem.target = self
        removeBilingualModelMenuItem.target = self
        #else
        bilingualModeMenuItem.action = nil
        removeBilingualModelMenuItem.action = nil
        #endif
        permissionMenuItem.target = self
        walkthroughLaunchItem.target = self
        loginItem.target = self

        menu.addItem(statusMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(toggleMenuItem)
        menu.addItem(hotKeyMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(appleModeMenuItem)
        menu.addItem(bilingualModeMenuItem)
        menu.addItem(removeBilingualModelMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(permissionMenuItem)
        let guideItem = NSMenuItem(title: "Quick Walkthrough…", action: #selector(showWalkthrough), keyEquivalent: "")
        guideItem.target = self
        menu.addItem(guideItem)
        menu.addItem(walkthroughLaunchItem)
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: "Quit SayType", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        updateModeMenuItems()
        statusItem.menu = menu
    }

    private func updateModeMenuItems() {
        let isBusy = currentState.isBusy
        appleModeMenuItem.state = currentMode == .appleFollowKeyboard ? .on : .off
        appleModeMenuItem.isEnabled = !isBusy

        #if SAYTYPE_MLX
        if case let .downloading(fraction) = downloadState {
            let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
            bilingualModeMenuItem.title = "Downloading Bilingual… \(percent)%"
            bilingualModeMenuItem.state = .off
            bilingualModeMenuItem.isEnabled = !isBusy
            removeBilingualModelMenuItem.isHidden = true
            removeBilingualModelMenuItem.isEnabled = false
        } else {
            bilingualModeMenuItem.title = "Bilingual (English + 中文)"
            bilingualModeMenuItem.state = currentMode == .bilingual ? .on : .off
            bilingualModeMenuItem.isEnabled = !isBusy
            let canRemove = isBilingualModelInstalled && currentMode == .appleFollowKeyboard
            removeBilingualModelMenuItem.isHidden = !canRemove
            removeBilingualModelMenuItem.isEnabled = canRemove && !isBusy
        }
        #else
        bilingualModeMenuItem.title = "Bilingual (Apple Silicon only)"
        bilingualModeMenuItem.state = .off
        bilingualModeMenuItem.isEnabled = false
        removeBilingualModelMenuItem.isHidden = true
        removeBilingualModelMenuItem.isEnabled = false
        #endif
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

    @objc private func selectAppleMode() {
        guard !currentState.isBusy else { return }
        onSelectMode?(.appleFollowKeyboard)
    }

    @objc private func selectBilingualMode() {
        #if SAYTYPE_MLX
        guard !currentState.isBusy else { return }

        if case .downloading = downloadState {
            NSApp.activate()
            let alert = NSAlert()
            alert.messageText = "Cancel Bilingual model download?"
            alert.informativeText = "Downloaded progress will be discarded."
            alert.addButton(withTitle: "Cancel Download")
            alert.addButton(withTitle: "Keep Downloading")
            if alert.runModal() == .alertFirstButtonReturn {
                onCancelBilingualDownload?()
            }
            return
        }

        if let provider = isBilingualModelInstalledProvider {
            isBilingualModelInstalled = provider()
        }
        if isBilingualModelInstalled {
            onSelectMode?(.bilingual)
            return
        }

        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Download Bilingual speech model?"
        alert.informativeText = "Downloads the ~680 MB on-device English + 中文 model to this Mac. Downloads from Hugging Face and may not work from mainland China."
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            onStartBilingualDownload?()
        }
        #endif
    }

    @objc private func removeBilingualModel() {
        #if SAYTYPE_MLX
        guard !currentState.isBusy, currentMode == .appleFollowKeyboard else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Remove Bilingual speech model?"
        alert.informativeText = "Frees ~680 MB of disk space. You can download it again later."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            onRemoveBilingualModel?()
        }
        #endif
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
            NSApp.activate()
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
        if let provider = isBilingualModelInstalledProvider {
            isBilingualModelInstalled = provider()
        }
        updateModeMenuItems()
        walkthroughLaunchItem.state = UserDefaults.standard.bool(forKey: WalkthroughPreferences.showOnLaunchKey) ? .on : .off
        loginItem.state = LoginItemController.isEnabled ? .on : .off
        loginItem.title = LoginItemController.requiresApproval ? "Start at Login — Allow in Settings…" : "Start at Login"
    }
}
