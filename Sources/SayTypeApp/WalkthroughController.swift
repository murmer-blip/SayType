import AppKit
import Combine
import SayTypeCore
import SwiftUI

@MainActor
final class WalkthroughController {
    private var window: NSWindow?
    private var model: WalkthroughModel?
    var onRequestPermissions: (() async -> String)?

    func show() {
        if let window {
            if !window.isVisible { model?.page = 0 }
            model?.refreshLogin()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        WalkthroughPreferences.didShow()
        let model = WalkthroughModel()
        self.model = model
        model.requestPermissions = onRequestPermissions
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 640),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.title = "Welcome to SayType"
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
            Group {
                switch model.page {
                case 0: dictation
                case 1: vocabulary
                default: startup
                }
            }
            Spacer(minLength: 0)
            Divider()
            Toggle("Don’t show this walkthrough on launch", isOn: Binding(
                get: { !showOnLaunch }, set: { showOnLaunch = !$0 }
            ))
            .toggleStyle(.checkbox).font(.system(size: 12))
            HStack {
                Text("Reopen anytime from the SayType menu.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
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
        .padding(30).frame(width: 640, height: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshLogin()
        }
        .onReceive(NotificationCenter.default.publisher(for: LoginItemController.didChangeNotification)) { _ in
            model.refreshLogin()
        }
    }

    private var dictation: some View {
        VStack(alignment: .leading, spacing: 20) {
            heading("Your voice, right where you type.", subtitle: "One shortcut to start. The same shortcut to paste.")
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
                    Text("Look in the menu bar at the top of your screen. When it turns orange, speak.")
                        .foregroundStyle(.secondary)
                }
            }
            instruction("3", "Press Option + Space again.", detail: "SayType stops listening and pastes your words.")
            Text("Caps Lock on when you start → ALL CAPS. Turn it off before starting for normal text.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
        }
        .font(.system(size: 14))
    }

    private var vocabulary: some View {
        VStack(alignment: .leading, spacing: 14) {
            heading("Make it better for your words.", subtitle: "Add frequently misheard names or words from your work as you go.")
            Text("One word or phrase per line. Save hints; they apply to your next dictation.")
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
            HStack {
                Button("Save hints") { model.saveHints() }.disabled(model.newHints.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text(model.vocabularyMessage).font(.system(size: 12)).foregroundStyle(.secondary)
                    .accessibilityIdentifier("vocabulary-save-result")
            }
            Label("Your hints stay on this Mac. They’re never shared with others.", systemImage: "lock.fill")
                .font(.system(size: 13)).foregroundStyle(accent)
            VStack(alignment: .leading, spacing: 8) {
                Text("Your local hint file").font(.system(size: 12, weight: .semibold))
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
        VStack(alignment: .leading, spacing: 22) {
            heading("Ready whenever you are.", subtitle: "Keep SayType one shortcut away, even after a restart.")
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Start SayType at login", isOn: Binding(get: { model.loginEnabled }, set: model.setLogin))
                    .toggleStyle(.switch).font(.system(size: 15, weight: .semibold))
                Text(model.loginEnabled
                     ? "On — SayType opens in your menu bar after you restart and sign in."
                     : "Turn this on to have SayType open in your menu bar after you sign in.")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                if model.loginApproval {
                    Text("Allow SayType in Login Items to finish turning this on.").font(.system(size: 13))
                    Button("Open Login Items") { LoginItemController.openSettings() }
                }
                if !model.loginError.isEmpty {
                    Text(model.loginError).font(.system(size: 12)).foregroundStyle(.red)
                    Button("Open Login Items") { LoginItemController.openSettings() }
                }
            }
            .padding(18).background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 10) {
                Text("Allow dictation once").font(.system(size: 16, weight: .semibold))
                Text("SayType needs Microphone, Speech Recognition and Accessibility. Use the button, then allow any macOS prompts.")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                Button(model.requestingPermissions ? "Requesting…" : "Enable dictation…") { model.enablePermissions() }
                    .disabled(model.requestingPermissions)
                if !model.permissionMessage.isEmpty {
                    Text(model.permissionMessage).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Text("All set? Close this guide, click a text field, then press Option + Space.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
        }
    }

    private func heading(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 27, weight: .bold)).tracking(-0.5)
            Text(subtitle).font(.system(size: 14)).foregroundStyle(.secondary)
        }
    }

    private func instruction(_ number: String, _ title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number).font(.system(size: 14, weight: .bold)).foregroundStyle(accent)
                .frame(width: 30, height: 30).background(accent.opacity(0.1), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(detail).foregroundStyle(.secondary)
            }
        }
    }
}
