import AppKit
import Combine
import SayTypeCore
import SwiftUI

@MainActor
final class WalkthroughController {
    #if SAYTYPE_MLX
    struct BilingualState: Equatable {
        var mode: DictationMode = .appleFollowKeyboard
        var isInstalled: Bool = false
        var downloadState: Qwen3ModelDownloader.DownloadState = .idle
        var isBusy: Bool = false
        var isRemoving: Bool = false
    }
    #endif

    private var window: NSWindow?
    private let model = WalkthroughModel()

    var isWindowVisible: Bool {
        window?.isVisible == true
    }

    var onRequestPermissions: (() async -> String)? {
        get { model.requestPermissions }
        set { model.requestPermissions = newValue }
    }

    #if SAYTYPE_MLX
    var isShowingBilingualSetup: Bool {
        window?.isVisible == true && window?.occlusionState.contains(.visible) == true && model.page == 2
    }
    var onSelectMode: ((DictationMode) -> Void)? {
        get { model.selectMode }
        set { model.selectMode = newValue }
    }
    var onStartBilingualDownload: (() -> Void)? {
        get { model.startBilingualDownload }
        set { model.startBilingualDownload = newValue }
    }
    var onCancelBilingualDownload: (() -> Void)? {
        get { model.cancelBilingualDownload }
        set { model.cancelBilingualDownload = newValue }
    }
    var onRefreshBilingualState: (() -> Void)? {
        get { model.refreshBilingualState }
        set { model.refreshBilingualState = newValue }
    }

    func updateBilingualState(_ newState: BilingualState) {
        guard model.bilingual != newState else { return }
        model.bilingual = newState
    }
    #endif

    func show() {
        if let window {
            if !window.isVisible { model.page = 0 }
            model.refreshLogin()
            #if SAYTYPE_MLX
            model.refreshBilingualState?()
            #endif
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        WalkthroughPreferences.didShow()
        model.refreshLogin()
        #if SAYTYPE_MLX
        model.refreshBilingualState?()
        #endif
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "SayType walkthrough"
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: WalkthroughView(model: model) { [weak window] in
            window?.close()
        })
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class WalkthroughModel: ObservableObject {
    @Published var page = 0
    @Published var newHints = ""
    @Published var vocabularyMessage = ""
    @Published var loginEnabled = LoginItemController.isEnabled
    @Published var loginApproval = LoginItemController.requiresApproval
    @Published var loginError = ""
    @Published var permissionMessage = ""
    @Published var requestingPermissions = false
    var requestPermissions: (() async -> String)?
    #if SAYTYPE_MLX
    @Published var bilingual = WalkthroughController.BilingualState()
    var selectMode: ((DictationMode) -> Void)?
    var startBilingualDownload: (() -> Void)?
    var cancelBilingualDownload: (() -> Void)?
    var refreshBilingualState: (() -> Void)?
    #endif

    func refreshLogin() {
        loginEnabled = LoginItemController.isEnabled
        loginApproval = LoginItemController.requiresApproval
    }

    func setLogin(_ enabled: Bool) {
        loginError = ""
        do {
            try LoginItemController.setEnabled(enabled)
        } catch {
            loginError = "Couldn’t change startup: \(error.localizedDescription)"
        }
        refreshLogin()
    }

    func saveHints() {
        do {
            let count = try VocabularyStore.addHints(newHints)
            newHints = ""
            vocabularyMessage = count == 0 ? "Those hints are already saved." : "Saved. Your hints apply to your next dictation."
        } catch {
            vocabularyMessage = "Couldn’t save hints: \(error.localizedDescription)"
        }
    }

    func openHintFile() {
        do {
            let url = try VocabularyStore.ensureFile()
            let configuration = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open(
                [url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                configuration: configuration
            ) { _, error in
                if let error {
                    Task { @MainActor in self.vocabularyMessage = "Couldn’t open file: \(error.localizedDescription)" }
                }
            }
        } catch {
            vocabularyMessage = "Couldn’t open file: \(error.localizedDescription)"
        }
    }

    func enablePermissions() {
        requestingPermissions = true
        Task {
            permissionMessage = await requestPermissions?() ?? "Open SayType’s menu to request permissions."
            requestingPermissions = false
        }
    }
}

private struct WalkthroughView: View {
    @ObservedObject var model: WalkthroughModel
    @AppStorage(WalkthroughPreferences.showOnLaunchKey) private var showOnLaunch = false
    @Environment(\.colorScheme) private var colorScheme
    let close: () -> Void
    private var accent: Color {
        colorScheme == .dark
            ? Color(red: 0.44, green: 0.80, blue: 0.75)
            : Color(red: 0.12, green: 0.39, blue: 0.38)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Label("SayType", systemImage: "waveform.circle.fill")
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(accent)
                Spacer()
                Text("\(model.page + 1) of 3").font(.subheadline).foregroundStyle(.secondary)
            }
            ScrollView(.vertical) {
                Group {
                    switch model.page {
                    case 0: dictation
                    case 1: vocabulary
                    default: startup
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                Toggle("Open walkthrough on launch", isOn: $showOnLaunch)
                    .toggleStyle(.checkbox).font(.system(size: 12))
                Spacer()
                if model.page > 0 {
                    Button("Back") { model.page -= 1 }
                }
                Button(model.page == 2 ? "Done" : "Next") {
                    if model.page == 2 { close() } else { model.page += 1 }
                }
                .buttonStyle(.borderedProminent).tint(accent)
                .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(30).frame(width: 640, height: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLogin()
            #if SAYTYPE_MLX
            model.refreshBilingualState?()
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: LoginItemController.didChangeNotification)) { _ in
            model.refreshLogin()
        }
    }

    private var dictation: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("Dictate")
            HStack(spacing: 10) {
                Text("⌥ Space").font(.system(size: 26, weight: .semibold, design: .rounded))
                Text("Option + Space").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            instruction("1", "Click where you want the text.", detail: "Then press Option + Space once.")
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "mic.circle.fill").font(.system(size: 28)).foregroundStyle(.orange)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Wait for the orange microphone.").fontWeight(.semibold)
                    Text("At the top of your screen. Speak once it turns orange.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            instruction("3", "Press Option + Space again.", detail: "Stop and paste your words.")
            Text("Caps Lock on when you start → ALL CAPS. Off → normal text.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #if SAYTYPE_MLX
            Text("Mixing English & 中文? Enable Bilingual mode on page 3 or in the menu bar.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #endif
        }
        .font(.system(size: 14))
    }

    private var vocabulary: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Vocabulary hints", subtitle: "Add frequently misheard names or domain-specific words as you go.")
            Text("One phrase per line. Save hints to use them next time.")
                .font(.system(size: 14))
            TextEditor(text: $model.newHints)
                .font(.system(size: 14)).padding(6).frame(height: 82)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
                .overlay(alignment: .topLeading) {
                    if model.newHints.isEmpty {
                        Text("Add a word or phrase…").font(.system(size: 14))
                            .foregroundStyle(.tertiary).padding(14).allowsHitTesting(false)
                    }
                }
                .accessibilityLabel("New vocabulary hints, one phrase per line")
            HStack(alignment: .top) {
                Button("Save hints") { model.saveHints() }.disabled(model.newHints.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text(model.vocabularyMessage).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("vocabulary-save-result")
            }
            Label("Only on this Mac. Never shared with others.", systemImage: "lock.fill")
                .font(.system(size: 13)).foregroundStyle(accent)
            VStack(alignment: .leading, spacing: 8) {
                Text("Local hint file").font(.system(size: 12, weight: .semibold))
                Text("~/Library/Application Support/SayType/dictionary.json")
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                HStack(spacing: 12) {
                    Button("Open hint file") { model.openHintFile() }
                    Text("Or edit its “text” entries and save.").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var startup: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Setup & permissions")
            #if SAYTYPE_MLX
            bilingualCard
            #endif
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Start SayType at login", isOn: Binding(get: { model.loginEnabled }, set: model.setLogin))
                    .toggleStyle(.switch).font(.system(size: 15, weight: .semibold))
                Text(model.loginEnabled
                     ? "Opens automatically after restart and sign-in."
                     : "Turn on to open automatically after restart and sign-in.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if model.loginApproval {
                    Text("Allow SayType in Login Items to finish turning this on.")
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !model.loginError.isEmpty {
                    Text(model.loginError)
                        .font(.system(size: 12)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.loginApproval || !model.loginError.isEmpty {
                    Button("Open Login Items") { LoginItemController.openSettings() }
                }
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 8) {
                Text("Permissions").font(.system(size: 15, weight: .semibold))
                Text("Allow Microphone, Speech Recognition and Accessibility when prompted.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 12) {
                    Button(model.requestingPermissions ? "Requesting…" : "Enable dictation…") { model.enablePermissions() }
                        .disabled(model.requestingPermissions)
                    if !model.permissionMessage.isEmpty {
                        Text(model.permissionMessage).font(.system(size: 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    #if SAYTYPE_MLX
    private var bilingualCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.bilingual.isRemoving {
                Toggle("Bilingual (English + 中文)", isOn: .constant(false))
                    .toggleStyle(.switch).font(.system(size: 15, weight: .semibold))
                    .disabled(true)
                Text("Removing Bilingual model…")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.bilingual.isInstalled {
                Toggle(
                    "Bilingual (English + 中文)",
                    isOn: Binding(
                        get: { model.bilingual.mode == .bilingual },
                        set: { model.selectMode?($0 ? .bilingual : .appleFollowKeyboard) }
                    )
                )
                .toggleStyle(.switch).font(.system(size: 15, weight: .semibold))
                .disabled(model.bilingual.isBusy)
                Text(model.bilingual.mode == .bilingual
                     ? "Ready — speak English, Mandarin, or mix both in one recording."
                     : "Model installed on this Mac. Turn on to mix English and Mandarin.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if case let .downloading(fraction) = model.bilingual.downloadState {
                let percent = Int((max(0, min(1, fraction)) * 100).rounded())
                Text("Bilingual (English + 中文)").font(.system(size: 15, weight: .semibold))
                HStack(spacing: 10) {
                    ProgressView(value: max(0, min(1, fraction))).frame(maxWidth: 260)
                    Text("\(percent)%").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel") { model.cancelBilingualDownload?() }
                }
                Text("Ready to use as soon as download finishes.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Text("Bilingual (English + 中文)").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button(bilingualDownloadFailed ? "Retry Download" : "Download & Enable") {
                        model.startBilingualDownload?()
                    }
                    .disabled(model.bilingual.isBusy)
                }
                Text("Mix English and Mandarin in one recording (~680 MB from Hugging Face; may not work from mainland China).")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if case let .failed(message) = model.bilingual.downloadState {
                    Text(message).font(.system(size: 12)).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }

    private var bilingualDownloadFailed: Bool {
        if case .failed = model.bilingual.downloadState { return true }
        return false
    }
    #endif

    private func heading(_ title: String, subtitle: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 27, weight: .bold)).tracking(-0.5)
            if let subtitle {
                Text(subtitle).font(.system(size: 14)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func instruction(_ number: String, _ title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number).font(.system(size: 14, weight: .bold)).foregroundStyle(accent)
                .frame(width: 30, height: 30).background(accent.opacity(0.1), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(detail).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
