import AppKit
import SayTypeCore

@MainActor
final class StatusItemController: NSObject {
    var onToggle: (() -> Void)?
    var onRequestPermissions: (() -> Void)?
    var onShowWalkthrough: (() -> Void)?
    var onSelectDeliveryMode: ((DictationDeliveryMode) -> Void)?
    #if SAYTYPE_MLX
    var onSelectMode: ((DictationMode) -> Void)?
    var onStartBilingualDownload: (() -> Void)?
    var onCancelBilingualDownload: (() -> Void)?
    var onRemoveBilingualModel: (() -> Void)?
    var onBilingualModelMissing: (() -> Void)?
    var isBilingualModelInstalledProvider: (() -> Bool)?
    #endif

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let statusMenuItem = NSMenuItem(title: "SayType: Ready", action: nil, keyEquivalent: "")
    private let toggleMenuItem = NSMenuItem(title: "Toggle Dictation", action: #selector(toggle), keyEquivalent: "")
    private let hotKeyMenuItem = NSMenuItem(title: SayTypeDefaults.hotKey.displayName, action: nil, keyEquivalent: "")
    #if SAYTYPE_MLX
    private let appleModeMenuItem = NSMenuItem(title: "Follow Keyboard (Apple)", action: #selector(selectAppleMode), keyEquivalent: "")
    private let bilingualModeMenuItem = NSMenuItem(title: "Bilingual (English + 中文)", action: #selector(selectBilingualMode), keyEquivalent: "")
    private let removeBilingualModelMenuItem = NSMenuItem(title: "Remove Bilingual Model (680 MB)…", action: #selector(removeBilingualModel), keyEquivalent: "")
    #endif
    private let liveTypingMenuItem = NSMenuItem(title: "Live Typing", action: #selector(toggleLiveTyping), keyEquivalent: "")
    private let microphoneMenuItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
    private let microphoneMenu = NSMenu(title: "Microphone")
    private let permissionMenuItem = NSMenuItem(title: "Request Permissions", action: #selector(requestPermissions), keyEquivalent: "")
    private let walkthroughLaunchItem = NSMenuItem(title: "Show Walkthrough on Launch", action: #selector(toggleWalkthroughOnLaunch), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let iconConfiguration = NSImage.SymbolConfiguration(pointSize: 19, weight: .regular)
    private let iconSize = NSSize(width: 19, height: 19)

    private var currentState: SayTypeState = .idle
    private var deliveryMode = DictationDeliveryMode.default
    private var statusNotice: String?
    #if SAYTYPE_MLX
    private var currentMode: DictationMode = .default
    private var downloadState: Qwen3ModelDownloader.DownloadState = .idle
    private var isBilingualModelInstalled = false
    private var isRemovingBilingualModel = false
    #endif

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
        let statusText = statusNotice ?? state.statusText
        button.toolTip = "SayType: \(statusText)"
        statusMenuItem.title = "SayType: \(statusText)"
        updateLiveTypingMenuItem()
        microphoneMenuItem.isEnabled = !state.isBusy
        #if SAYTYPE_MLX
        updateModeMenuItems()
        #endif
    }

    func setDeliveryMode(_ mode: DictationDeliveryMode) {
        deliveryMode = mode
        updateLiveTypingMenuItem()
    }

    /// Takes effect with the next `render`, which the coordinator always sends right after.
    func setStatusNotice(_ notice: String?) {
        statusNotice = notice
    }

    private func updateLiveTypingMenuItem() {
        liveTypingMenuItem.state = deliveryMode == .continual ? .on : .off
        liveTypingMenuItem.isEnabled = !currentState.isBusy
    }

    #if SAYTYPE_MLX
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

    func setRemovingBilingualModel(_ removing: Bool) {
        isRemovingBilingualModel = removing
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
    #endif

    private func configureMenu() {
        menu.autoenablesItems = false
        menu.delegate = self

        statusMenuItem.isEnabled = false
        hotKeyMenuItem.isEnabled = false

        toggleMenuItem.target = self
        permissionMenuItem.target = self
        walkthroughLaunchItem.target = self
        loginItem.target = self

        menu.addItem(statusMenuItem)
        menu.addItem(NSMenuItem.separator())
        menu.addItem(toggleMenuItem)
        menu.addItem(hotKeyMenuItem)
        menu.addItem(NSMenuItem.separator())
        #if SAYTYPE_MLX
        appleModeMenuItem.target = self
        bilingualModeMenuItem.target = self
        removeBilingualModelMenuItem.target = self
        menu.addItem(appleModeMenuItem)
        menu.addItem(bilingualModeMenuItem)
        menu.addItem(removeBilingualModelMenuItem)
        menu.addItem(NSMenuItem.separator())
        #endif
        liveTypingMenuItem.target = self
        menu.addItem(liveTypingMenuItem)
        menu.addItem(NSMenuItem.separator())
        microphoneMenu.autoenablesItems = false
        microphoneMenu.delegate = self
        microphoneMenuItem.submenu = microphoneMenu
        menu.addItem(microphoneMenuItem)
        // Populated lazily when the submenu opens; the placeholder keeps the submenu openable.
        let loadingItem = NSMenuItem(title: "Loading…", action: nil, keyEquivalent: "")
        loadingItem.isEnabled = false
        microphoneMenu.addItem(loadingItem)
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

        #if SAYTYPE_MLX
        updateModeMenuItems()
        #endif
        statusItem.menu = menu
    }

    #if SAYTYPE_MLX
    private func updateModeMenuItems() {
        let canSwitch = !currentState.isBusy && !isRemovingBilingualModel
        appleModeMenuItem.state = currentMode == .appleFollowKeyboard ? .on : .off
        appleModeMenuItem.isEnabled = canSwitch

        if case let .downloading(fraction) = downloadState {
            let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
            bilingualModeMenuItem.title = "Cancel Bilingual Download (\(percent)%)"
            bilingualModeMenuItem.state = .off
            bilingualModeMenuItem.isEnabled = canSwitch
            removeBilingualModelMenuItem.isHidden = true
            removeBilingualModelMenuItem.isEnabled = false
        } else {
            bilingualModeMenuItem.title = "Bilingual (English + 中文)"
            bilingualModeMenuItem.state = currentMode == .bilingual ? .on : .off
            bilingualModeMenuItem.isEnabled = canSwitch
            removeBilingualModelMenuItem.isHidden = !isBilingualModelInstalled
            removeBilingualModelMenuItem.isEnabled = isBilingualModelInstalled && canSwitch
        }
    }
    #endif

    private func icon(for state: SayTypeState) -> NSImage? {
        let symbolName: String
        switch state {
        case .idle:
            symbolName = "waveform.circle.fill"
        case .hotkeyReceived:
            symbolName = "bolt.circle.fill"
        case .preparing, .loadingModel:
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
        case .loadingModel, .transcribing:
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

    @objc private func toggleLiveTyping() {
        guard !currentState.isBusy else { return }
        onSelectDeliveryMode?(deliveryMode == .continual ? .pasteAtEnd : .continual)
    }

    #if SAYTYPE_MLX
    @objc private func selectAppleMode() {
        guard !currentState.isBusy, !isRemovingBilingualModel else { return }
        onSelectMode?(.appleFollowKeyboard)
    }

    @objc private func selectBilingualMode() {
        guard !currentState.isBusy, !isRemovingBilingualModel else { return }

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
        alert.informativeText = "Downloads the ~680 MB on-device English + 中文 model from Hugging Face (may not work from mainland China)."
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            onStartBilingualDownload?()
        }
    }

    @objc private func removeBilingualModel() {
        guard !currentState.isBusy, !isRemovingBilingualModel else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Remove Bilingual speech model?"
        alert.informativeText = currentMode == .bilingual
            ? "Switches back to Follow Keyboard and frees ~680 MB."
            : "Frees ~680 MB of disk space. You can download it again later."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            onRemoveBilingualModel?()
        }
    }
    #endif

    /// Rebuilt from live CoreAudio state every time the Microphone submenu opens, so hot-plugged
    /// Bluetooth/USB/virtual inputs appear without relaunching.
    private func rebuildMicrophoneMenu() {
        microphoneMenu.removeAllItems()
        let devices = CoreAudioInputDevice.inputDevices()
        let inputs = AudioInputSelector.selectableInputs(from: devices)
        let titles = AudioInputSelector.menuTitles(for: inputs)
        let canSelect = !currentState.isBusy
        let selectedUID = AudioInputPreferences.selectedDeviceUID()
        let selectedIsConnected = selectedUID.map { uid in inputs.contains { $0.uid == uid } } ?? false
        let defaultName = inputs.first(where: \.isDefault)?.name

        let systemItem = NSMenuItem(
            title: defaultName.map { "System Default (\($0))" } ?? "System Default",
            action: #selector(selectSystemDefaultMicrophone),
            keyEquivalent: ""
        )
        systemItem.target = self
        systemItem.isEnabled = canSelect
        systemItem.state = selectedUID == nil ? .on : .off
        microphoneMenu.addItem(systemItem)

        if selectedUID != nil, !selectedIsConnected {
            let missingItem = NSMenuItem(
                title: "Selected microphone disconnected — using System Default",
                action: nil,
                keyEquivalent: ""
            )
            missingItem.state = .mixed
            missingItem.isEnabled = false
            microphoneMenu.addItem(missingItem)
        }

        microphoneMenu.addItem(NSMenuItem.separator())
        if inputs.isEmpty {
            let emptyItem = NSMenuItem(title: "No microphones found", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            microphoneMenu.addItem(emptyItem)
        }
        for (input, title) in zip(inputs, titles) {
            let item = NSMenuItem(title: title, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = canSelect
            item.representedObject = input.uid
            item.state = input.uid == selectedUID ? .on : .off
            microphoneMenu.addItem(item)
        }
    }

    @objc private func selectSystemDefaultMicrophone() {
        guard !currentState.isBusy else { return }
        AudioInputPreferences.setSelectedDeviceUID(nil)
        AppLog.write("microphone preference set to system default")
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        guard !currentState.isBusy,
              let uid = sender.representedObject as? String, !uid.isEmpty else { return }
        AudioInputPreferences.setSelectedDeviceUID(uid)
        AppLog.write("microphone preference set to \(sender.title)")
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
        if menu === microphoneMenu {
            rebuildMicrophoneMenu()
            return
        }
        #if SAYTYPE_MLX
        if let provider = isBilingualModelInstalledProvider {
            isBilingualModelInstalled = provider()
            if !isBilingualModelInstalled {
                onBilingualModelMissing?()
            }
        }
        updateModeMenuItems()
        #endif
        walkthroughLaunchItem.state = UserDefaults.standard.bool(forKey: WalkthroughPreferences.showOnLaunchKey) ? .on : .off
        loginItem.state = LoginItemController.isEnabled ? .on : .off
        loginItem.title = LoginItemController.requiresApproval ? "Start at Login — Allow in Settings…" : "Start at Login"
    }
}
