import AppKit
import MaclovingAbout
import MaclovingKit
import MaclovingOnboarding
import SwiftUI

extension Notification.Name {
    static let megadbOpenFile = Notification.Name("com.macloving.megadb.openFile")
    static let megadbOpenSample = Notification.Name("com.macloving.megadb.openSample")
    static let megadbFocusSearch = Notification.Name("com.macloving.megadb.focusSearch")
    static let megadbGoToRow = Notification.Name("com.macloving.megadb.goToRow")
    static let megadbExport = Notification.Name("com.macloving.megadb.export")
    static let megadbToggleInspector = Notification.Name("com.macloving.megadb.toggleInspector")
    static let megadbToggleSQL = Notification.Name("com.macloving.megadb.toggleSQL")
    static let megadbSaveEdits = Notification.Name("com.macloving.megadb.saveEdits")
}

@main
struct MegaDBApp: App {
    @StateObject private var macloving = Macloving(appSlug: "megadb")
    @NSApplicationDelegateAdaptor(MegaDBAppDelegate.self) private var appDelegate

    private var shouldShowOnboardingAutomatically: Bool {
        let env = ProcessInfo.processInfo.environment
        let args = ProcessInfo.processInfo.arguments
        return env["XCTestConfigurationFilePath"] == nil
            && !args.contains("--write-onboarding-snapshots")
            && !args.contains("--no-onboarding")
    }

    var body: some Scene {
        WindowGroup {
            MegaDBWindowRoot()
                .environmentObject(macloving)
                .modifier(ConditionalOnboardingModifier(enabled: shouldShowOnboardingAutomatically))
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        // As the host of the unit tests the app shows no window.
        .defaultLaunchBehavior(ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? .automatic : .suppressed)
        .commands {
            MaclovingCommands(macloving: macloving)
            MaclovingOnboardingCommand(pages: MegaDBOnboarding.pages)
            // Fixed always-visible Macloving sidebar: remove Hide Sidebar menu item
            CommandGroup(replacing: .sidebar) {}

            CommandGroup(replacing: .newItem) {
                Button("Open File…") {
                    NotificationCenter.default.post(name: .megadbOpenFile, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Open Sample Database") {
                    NotificationCenter.default.post(name: .megadbOpenSample, object: nil)
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Divider()

                Button("Save Edits") {
                    NotificationCenter.default.post(name: .megadbSaveEdits, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command])

                Button("Export Data…") {
                    NotificationCenter.default.post(name: .megadbExport, object: nil)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            }

            CommandGroup(after: .textEditing) {
                Divider()
                Button("Find in Table…") {
                    NotificationCenter.default.post(name: .megadbFocusSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: [.command])

                Button("Go to Row…") {
                    NotificationCenter.default.post(name: .megadbGoToRow, object: nil)
                }
                .keyboardShortcut("g", modifiers: [.command])
            }

            CommandGroup(after: .toolbar) {
                Button("Toggle SQL Console") {
                    NotificationCenter.default.post(name: .megadbToggleSQL, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .option])

                Button("Toggle Inspector") {
                    NotificationCenter.default.post(name: .megadbToggleInspector, object: nil)
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
            }
        }

        Settings {
            SettingsWindowView(macloving: macloving)
        }
    }
}

private struct ConditionalOnboardingModifier: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.maclovingOnboarding(pages: MegaDBOnboarding.pages)
        } else {
            content
        }
    }
}

private struct MegaDBWindowRoot: View {
    @State private var store = WorkspaceStore()

    var body: some View {
        MainWindowView(store: store)
            .dismissalConfirmationDialog("Save your changes before closing the window?", shouldPresent: !store.sourcesWithUnsavedEdits.isEmpty) {
                Button("Save") { Task { _ = await store.saveAllEdits() } }
                Button("Don’t Save", role: .destructive) {}
            } message: {
                Text("Your edits are lost if you don’t save them.")
            }
            .onOpenURL { url in
                Task { await store.openFile(url: url) }
            }
            .task {
                let args = ProcessInfo.processInfo.arguments
                if args.contains("--open-sample") {
                    await store.openSampleDataset()
                }
                if let idx = args.firstIndex(of: "--open-file"), idx + 1 < args.count {
                    let url = URL(fileURLWithPath: args[idx + 1])
                    await store.openFile(url: url)
                }
            }
    }
}

@MainActor
final class MegaDBAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // As a unit-test host the app never activates or shows a Dock icon, so test runs don't take focus.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            NSApp.setActivationPolicy(.prohibited)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let stores = WorkspaceStore.all.filter { !$0.sourcesWithUnsavedEdits.isEmpty }
        guard !stores.isEmpty else { return .terminateNow }
        switch UnsavedEditsAlert.run(files: stores.flatMap { $0.sourcesWithUnsavedEdits.map(\.displayName) }) {
        case .cancel: return .terminateCancel
        case .discard:
            // Asked and answered: the windows don't ask again.
            for store in stores { for source in store.sourcesWithUnsavedEdits { source.unsavedEdits = 0 } }
            return .terminateNow
        case .save:
            Task {
                var saved = true
                for store in stores { saved = await store.saveAllEdits() && saved }
                sender.reply(toApplicationShouldTerminate: saved)
            }
            return .terminateLater
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: icnsURL) {
            NSApp.applicationIconImage = icon
        }
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--write-onboarding-snapshots"), idx + 1 < args.count {
            let outputDir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                do {
                    let files = try MaclovingOnboarding.writeSnapshots(to: outputDir, pages: MegaDBOnboarding.pages)
                    print("Wrote \(files.count) onboarding snapshots to \(outputDir.path)")
                } catch {
                    fputs("Failed to write onboarding snapshots: \(error)\n", stderr)
                }
                NSApp.terminate(nil)
            }
        }
        #endif
    }
}
