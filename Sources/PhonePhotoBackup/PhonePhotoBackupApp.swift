import AppKit
import SwiftUI

@main
enum Entry {
    static func main() {
        // MCP (--mcp) or command line (--tool/--tools): no window, no Dock icon; exits when done.
        PhotoBackupMCP.handleCommandLine()
        PhonePhotoBackupApp.main()
    }
}

struct PhonePhotoBackupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = BackupModel()
    @State private var updater = Updater()

    var body: some Scene {
        Window("AI照片备份", id: "main") {
            ContentView()
                .environment(model)
                .environment(updater)
                .onAppear {
                    LocalAPI.shared.start(model)
                    // ⌘Q or closing the window during a scan / backup / import / delete: hide and finish first, then quit (T-174)
                    QuitKeepsWork.activeCount = { [model] in model.isWorking ? 1 : 0 }
                }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.check(userInitiated: true) }
                Toggle("Check for Updates Automatically", isOn: $updater.checksAutomatically)
                Divider()
                LanguageMenu(model: model)
                Button("Connect to Claude (MCP)…") { PhotoBackupMCP.connectToClaude() }
            }
            CommandGroup(replacing: .newItem) {
                Button("Choose Source Folder…") { model.chooseSource() }
                    .keyboardShortcut("o")
                    .disabled(model.isBusy)
                Button("Choose Backup Location…") { model.chooseDestination() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(model.isBusy)
            }
            CommandMenu("Backup") {
                Button("Scan Source") { model.scan() }
                    .keyboardShortcut("r")
                    .disabled(!model.canScan)
                Button("Start Backup") { model.requestStart() }
                    .keyboardShortcut("b")
                    .disabled(!model.canStart)
                Button("Import This Phone into Photos (No Backup)…") { model.importPhoneDirectly() }
                    .disabled(!model.canImportPhone)
                Button("Import All Backups into Photos…") { model.importAllBackups() }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                    .disabled(!model.canImport)
                OpenBackupVideosButton(title: "Browse Backup Videos…")
                    .environment(model)
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                OpenBackupUsageButton(title: "Backup Size and File Types…")
                    .environment(model)
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                OpenPhonesButton(title: "Phones Backed Up…")
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                OpenLibraryVideosButton(title: "Videos in Photos…")
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                OpenDuplicatesButton(title: "Remove Duplicates from Photos…")
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Button("Stop") { if model.isBusy { model.cancel() } else { model.stopImport() } }
                    .keyboardShortcut(".")
                    .disabled(!model.isWorking)
                Divider()
                Button("Show Backup Folder in Finder") { model.revealBackupFolder() }
                    .disabled(model.plan == nil && model.report == nil)
            }
        }

        Window("Backup Videos", id: BackupVideosView.windowID) {
            BackupVideosView()
                .environment(model)
        }
        .defaultSize(width: 1100, height: 720)

        Window("Backup Size and File Types", id: BackupUsageView.windowID) {
            BackupUsageView()
                .environment(model)
        }
        .defaultSize(width: 760, height: 680)

        Window("Videos in Photos", id: LibraryVideosView.windowID) {
            LibraryVideosView()
                .environment(model)
        }
        .defaultSize(width: 900, height: 720)

        Window("Duplicates in Photos", id: DuplicatesView.windowID) {
            DuplicatesView()
                .environment(model)
        }
        .defaultSize(width: 960, height: 760)

        Window("Phones Backed Up", id: PhonesView.windowID) {
            PhonesView()
                .environment(model)
        }
        .defaultSize(width: 1180, height: 560)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched via `swift run` (no .app bundle).
        NSApp.setActivationPolicy(.regular)
        ReopenHere.install()
        // Opened in the background by the MCP (Claude): don't jump in front of the user.
        if CommandLine.arguments.contains(PhotoBackupMCP.launchedFlag) { return }
        NSApp.activate()
        // Show the window on the screen the mouse is on at launch too.
        DispatchQueue.main.async { self.bringAtLaunch() }
    }

    /// On a slow launch the window may not exist yet; retry until it does (up to ~10 s).
    private func bringAtLaunch(triesLeft: Int = 40) {
        if ReopenHere.bring() || triesLeft <= 0 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.bringAtLaunch(triesLeft: triesLeft - 1) }
    }

    /// Clicking the Dock icon reuses the existing window and brings it to the mouse's screen and current Space.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        ReopenHere.handleReopen()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !ReopenHere.isMoving }

    /// Work still running (backup, scan, Photos import, delete): close the windows and hide, quit once it's done.
    /// ⌥⌘Q, logout and scripted quits (AppleEvent, e.g. the installer) still quit right away. Shared code: QuitKeepsWork.swift.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { QuitKeepsWork.reply(sender) }
}
