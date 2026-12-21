import AppKit
import SwiftUI

@main
enum OrchardMain {
    static func main() {
        if AppEnvironment.isRunningTests {
            TestHostApp.main()
        } else {
            OrchardApp.main()
        }
    }
}

enum AppEnvironment {
    /// The tests run inside Orchard.app (their test host). The app shares its bundle id, and so its
    /// UserDefaults, with the installed Orchard, so it must not load or run any pipelines then.
    static let isRunningTests: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
            .contains { environment[$0] != nil }
    }()
}

/// What the test host runs instead of Orchard: no store, no updater, no windows.
private struct TestHostApp: App {
    var body: some Scene {
        Settings { EmptyView() }
    }
}

struct OrchardApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var store: AppStore
    @State private var updater: Updater

    init() {
        let store = AppStore()
        let updater = Updater()
        updater.isBusy = { [store] in store.anyBusy }
        SelfRelauncher.shared = SelfRelauncher(
            isBusy: { [store] in store.anyBusyOrQueued },
            relaunch: { [store] app in
                store.flushLogs()
                try SelfRelauncher.quitAndOpen(app)
            })
        updater.start()
        _store = State(initialValue: store)
        _updater = State(initialValue: updater)
    }

    var body: some Scene {
        Window("Orchard", id: "main") {
            ContentView()
                .environment(store)
                .frame(minWidth: Layout.windowMinWidth, minHeight: Layout.windowMinHeight)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await updater.check(userInitiated: true) } }
                    .disabled(updater.state != .idle)
                AutomaticUpdatesToggle(updater: updater)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Pipeline") { store.addPipeline() }
                    .keyboardShortcut("n")
            }
        }

        Settings {
            SettingsView()
                .environment(store)
        }

        MenuBarExtra {
            MenuBarContent()
                .environment(store)
                .environment(updater)
        } label: {
            Image(systemName: store.anyBusy ? "arrow.triangle.2.circlepath" : "leaf")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Keep polling from the menu bar after the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct MenuBarContent: View {
    @Environment(AppStore.self) private var store
    @Environment(Updater.self) private var updater
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if store.pipelines.isEmpty {
            Text("No pipelines")
        }
        ForEach(store.pipelines) { runner in
            @Bindable var runner = runner
            Toggle(isOn: $runner.config.isEnabled) {
                Text(runner.config.name)
                Text(runner.status.label)
            }
            .disabled(runner.missingSetup != nil)
        }
        Divider()
        if let release = updater.available {
            Button("Update to \(release.version?.description ?? release.tagName)…") {
                updater.promptAvailable()
            }
        } else {
            Button("Check for Updates…") { Task { await updater.check(userInitiated: true) } }
                .disabled(updater.state != .idle)
        }
        AutomaticUpdatesToggle(updater: updater)
        Button("Open Orchard…") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Button("Quit Orchard") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

/// The opt-in for Macs nobody sits at: install new releases without asking.
struct AutomaticUpdatesToggle: View {
    let updater: Updater

    var body: some View {
        Toggle("Install Updates Automatically", isOn: Binding(
            get: { updater.installsAutomatically },
            set: { updater.setInstallsAutomatically($0) }))
    }
}
