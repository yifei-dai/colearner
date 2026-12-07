import SwiftUI
import AppKit

@main
struct CoLearnerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("Co-learner", id: "main") {
            MainView()
                .environmentObject(model)
                .onAppear {
                    delegate.model = model
                    #if DEBUG
                    DebugScript.start(model)
                    #endif
                }
        }
        .defaultSize(width: 1440, height: 860)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Co-learner") { BuildStamp.showAboutPanel() }
            }
            CommandGroup(after: .appSettings) {
                // When a login expires: the tool's own sign-in, in Terminal and the browser.
                Button("Sign In to Claude…") { model.chat.startSignIn(.claude) }
                Button("Sign In to ChatGPT…") { model.chat.startSignIn(.codex) }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { model.openNewTab() }.keyboardShortcut("t")
                Button("Open PDF…") { model.openPDFPanel() }.keyboardShortcut("o")
                Button("Open Web Page…") { model.openWebPagePanel() }.keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .saveItem) {
                Button("Close Tab") { model.closeCurrentTab() }.keyboardShortcut("w")
            }
            CommandGroup(before: .toolbar) {
                Picker("Appearance", selection: $model.appearance) {
                    ForEach(AppModel.appearances, id: \.id) { a in Text(a.label).tag(a.id) }
                }
                Divider()
                Button(model.thumbnailsHidden ? "Show Thumbnails" : "Hide Thumbnails") { model.toggleThumbnails() }
                    .keyboardShortcut("t", modifiers: [.command, .option])
                    .disabled(model.document == nil)
                // Which of the buttons above the question box show (also a right-click on that row).
                Button("Customize Chat Buttons…") {
                    model.showPanel(.chat)
                    DispatchQueue.main.async { model.chat.customizeButtons() }
                }
                Divider()
                // Web tabs: the page's text size, kept per book.
                Button("Zoom In") { model.zoomWeb(1) }.keyboardShortcut("=", modifiers: .command).disabled(model.web == nil)
                Button("Zoom Out") { model.zoomWeb(-1) }.keyboardShortcut("-", modifiers: .command).disabled(model.web == nil)
                Button("Actual Size") { model.zoomWeb(0) }.keyboardShortcut("0", modifiers: .command).disabled(model.web == nil)
                Divider()
            }
            CommandMenu("Slides") {
                // In a web tab: Back and Forward, as in a browser.
                Button(model.web == nil ? "Next Slide" : "Forward") { model.turn(1) }.keyboardShortcut("]", modifiers: .command)
                Button(model.web == nil ? "Previous Slide" : "Back") { model.turn(-1) }.keyboardShortcut("[", modifiers: .command)
                Divider()
                Button(model.web == nil ? "Ask About This Slide" : "Ask About This Page") {
                    model.showPanel(.chat)
                    // The chat view is only back in the window after this update; focus it then.
                    DispatchQueue.main.async { model.chat.focusInput() }
                }.keyboardShortcut("l", modifiers: .command)
                // Voice input: the microphone button in the question box. Speech becomes text on this Mac.
                if VoiceInput.isSupported {
                    Button(model.voicePhase == .off ? "Start Voice Input" : "Stop Voice Input") {
                        model.showPanel(.chat)
                        DispatchQueue.main.async { model.chat.toggleVoice() }
                    }
                    .keyboardShortcut("d", modifiers: .command)
                    .disabled(model.deck == nil)
                }
                Button("Search Chats…") {
                    model.showPanel(.chat)
                    DispatchQueue.main.async { model.chat.openSearch() }
                }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button(model.web == nil ? "Select Area of Slide…" : "Select Area of Page…") { model.beginAreaSelection() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                Button("Ask About Walkthrough") { model.askAboutWalkthrough() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .disabled(model.currentStudyPages.isEmpty)
                Button("Select Area of Walkthrough…") { model.beginWalkthroughAreaSelection() }
                    .keyboardShortcut("a", modifiers: [.command, .option, .shift])
                    .disabled(model.currentStudyPages.isEmpty)
                Button("Show Walkthrough") { model.showPanel(.walkthrough) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("Show Chat") { model.showPanel(.chat) }
                    .keyboardShortcut("1", modifiers: .command)
                Divider()
                Button(model.poppedOut.contains(.chat) ? "Put Chat Back" : "Pop Out Chat") { model.togglePopOut(.chat) }
                    .keyboardShortcut("1", modifiers: [.command, .option])
                Button(model.poppedOut.contains(.walkthrough) ? "Put Walkthrough Back" : "Pop Out Walkthrough") {
                    model.togglePopOut(.walkthrough)
                }
                .keyboardShortcut("2", modifiers: [.command, .option])
                Divider()
                Button("Reload Library") { model.reloadLibrary() }.keyboardShortcut("r", modifiers: [.command, .shift])
            }
            // Plan usage, in the menu bar instead of the chat: each assistant's windows and when they reset. The numbers
            // are fetched again when the menu bar opens (at most every 2 minutes) and after every answer.
            CommandMenu("Usage") {
                ForEach(UsageMenu.sections(model.planUsage, signIn: model.signInPhase), id: \.provider) { s in
                    Section(s.title) {
                        ForEach(Array(s.lines.enumerated()), id: \.offset) { Text($0.element) }
                        if let title = s.signIn { Button(title) { model.chat.startSignIn(s.provider) } }
                    }
                }
                Section {
                    if let updated = UsageMenu.footer(model.planUsage) { Text(updated) }
                    Button(UsageMenu.loading(model.planUsage) ? "Checking…" : "Refresh") { model.chat.refreshUsage(force: true) }
                        .disabled(UsageMenu.loading(model.planUsage))
                }
            }
        }
        Settings {
            SettingsView().environmentObject(model)
        }
    }
}

/// Which code a build came from: the commit and date scripts/build_app.sh writes into Info.plist (from git, or from the
/// stamp a GitHub download carries). Small changes keep the version number, so this tells an older copy from a newer one.
enum BuildStamp {
    /// "6dbe045, 2026-11-07" ("6dbe045+" when built with changes not yet committed); nil without a stamp (a bare
    /// `swift build`, or a copy that didn't know its commit).
    static func text(_ info: [String: Any]) -> String? {
        guard let commit = info["CoLearnerSourceCommit"] as? String, !commit.isEmpty, commit != "unknown" else { return nil }
        let date = info["CoLearnerSourceDate"] as? String ?? ""
        return date.isEmpty ? commit : commit + ", " + date
    }

    /// The standard About panel with the stamp after the version: "Version 0.2.1 (6dbe045, 2026-11-07)".
    @MainActor static func showAboutPanel() {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [:]
        if let s = text(Bundle.main.infoDictionary ?? [:]) { options[.version] = s }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Writing to a CLI that already exited must not kill the app.
        signal(SIGPIPE, SIG_IGN)
        // Also needed when started as a bare executable (swift run) instead of an .app.
        NSApp.setActivationPolicy(.regular)
        // Pop-outs and visuals are separate windows on purpose (no "Merge All Windows" / tab bar).
        NSWindow.allowsAutomaticWindowTabbing = false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        // Opening the menu bar fetches the plan usage again (skipped when it is under 2 minutes old), so the Usage menu
        // shows fresh numbers.
        NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] n in
            MainActor.assumeIsolated {
                guard let menu = n.object as? NSMenu, menu === NSApp.mainMenu else { return }
                self?.model?.chat.refreshUsage(force: false)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Paste (⌘V, Edit › Paste) that nothing in focus takes (the slides, the thumbnails, a notes PDF): a picture on the
    /// clipboard goes to the chat. Text boxes, the chat page and study pages handle their own paste first.
    @objc func paste(_ sender: Any?) {
        MainActor.assumeIsolated {
            guard let model, let w = NSApp.keyWindow, w === model.mainWindow || model.popOuts.contains(w),
                  model.chat.pasteImages() else { NSSound.beep(); return }
            model.showPanel(.chat)
            DispatchQueue.main.async { model.chat.focusInput() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            model?.saveWebTabs()
            model?.chat.stopAll()
            // Pop-outs AppKit closes at quit stay "popped out" for the next launch (even with the main window closed).
            model?.popOuts.closeAllForQuit()
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Section("Claude") {
                Picker("Model", selection: $model.claudeModel) {
                    ForEach(ModelCatalog.list(.claude).filter { !ModelCatalog.shared.isHidden(.claude, $0.id) || $0.id == model.claudeModel }, id: \.id) { Text($0.label).tag($0.id) }
                }
                Picker("Effort", selection: $model.claudeEffort) {
                    ForEach(ModelCatalog.model(.claude, model.claudeModel)?.efforts ?? [], id: \.self) { Text($0).tag($0) }
                }
                LabeledContent("Claude Code", value: model.chat.claude.versionString)
                LabeledContent("Sign-in expired?") {
                    Button("Sign In to Claude…") { model.chat.startSignIn(.claude) }
                }
            }
            Section("ChatGPT (Codex)") {
                Picker("Model", selection: $model.codexModel) {
                    ForEach(ModelCatalog.list(.codex).filter { !ModelCatalog.shared.isHidden(.codex, $0.id) || $0.id == model.codexModel }, id: \.id) { Text($0.label).tag($0.id) }
                }
                Picker("Reasoning effort", selection: $model.codexEffort) {
                    ForEach(ModelCatalog.model(.codex, model.codexModel)?.efforts ?? [], id: \.self) { Text($0).tag($0) }
                }
                Toggle("Fast mode", isOn: $model.codexFastMode)
                LabeledContent("Codex", value: model.chat.codex.versionString)
                LabeledContent("Sign-in expired?") {
                    Button("Sign In to ChatGPT…") { model.chat.startSignIn(.codex) }
                }
            }
            Section("Appearance") {
                Picker("Appearance", selection: $model.appearance) {
                    ForEach(AppModel.appearances, id: \.id) { a in Text(a.label).tag(a.id) }
                }
                .pickerStyle(.segmented)
            }
            if VoiceInput.isSupported {
                Section {
                    Picker("Language", selection: $model.voiceLanguage) {
                        ForEach(model.voiceLanguageChoices) { Text($0.name).tag($0.id) }
                    }
                } header: {
                    Text("Voice input")
                } footer: {
                    Text("Click the microphone in the question box (or press ⌘D) and ask out loud. Your speech is turned into text on this Mac; a language’s speech model is downloaded the first time you use it.")
                        .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Section("Files") {
                LabeledContent("Chats are saved in", value: AppPaths.chats.path)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([AppPaths.chats]) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .padding(.vertical, 8)
        .task { await model.loadVoiceLanguages() }
    }
}
