import SwiftUI

/// Column widths of the main window's three-column split view: pipelines, settings, activity.
enum Layout {
    static let sidebarMin: CGFloat = 200
    static let sidebarIdeal: CGFloat = 240
    static let sidebarMax: CGFloat = 360
    static let settingsMin: CGFloat = 340
    static let settingsIdeal: CGFloat = 440
    static let activityMin: CGFloat = 360
    static let activityIdeal: CGFloat = 480

    /// Fits every column at its minimum width, plus room for the dividers.
    static let windowMinWidth = sidebarMin + settingsMin + activityMin + 20
    static let windowMinHeight: CGFloat = 600
}

struct ContentView: View {
    @Environment(AppStore.self) private var store
    @State private var selection: UUID?
    @State private var confirmation: Confirmation?

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(store.pipelines) { runner in
                    PipelineRow(runner: runner)
                        .tag(runner.id)
                        .contextMenu {
                            Button("Delete…", role: .destructive) { confirmDelete(runner) }
                        }
                }
            }
            .navigationSplitViewColumnWidth(min: Layout.sidebarMin, ideal: Layout.sidebarIdeal, max: Layout.sidebarMax)
            .toolbar {
                ToolbarItem {
                    Button("New Pipeline", systemImage: "plus") {
                        selection = store.addPipeline().id
                    }
                }
            }
            .overlay {
                if store.pipelines.isEmpty {
                    ContentUnavailableView {
                        Label("No Pipelines", systemImage: "leaf")
                    } description: {
                        Text("Add a pipeline to watch a branch and deploy it to your devices.")
                    } actions: {
                        Button("New Pipeline") { selection = store.addPipeline().id }
                    }
                }
            }
        } content: {
            Group {
                if let runner = selectedRunner {
                    PipelineSettingsView(runner: runner)
                        .id(runner.id)
                } else {
                    ContentUnavailableView("Select a Pipeline", systemImage: "sidebar.left")
                }
            }
            .navigationSplitViewColumnWidth(min: Layout.settingsMin, ideal: Layout.settingsIdeal)
        } detail: {
            Group {
                if let runner = selectedRunner {
                    PipelineDetailView(runner: runner)
                        .id(runner.id)
                } else {
                    // An empty column ignores its width limits; keep a view here so it doesn't.
                    Color.clear
                }
            }
            .navigationSplitViewColumnWidth(min: Layout.activityMin, ideal: Layout.activityIdeal)
        }
        .onAppear {
            if selection == nil { selection = store.pipelines.first?.id }
        }
        .onDeleteCommand {
            if let runner = selectedRunner { confirmDelete(runner) }
        }
        .confirming($confirmation)
    }

    private var selectedRunner: PipelineRunner? {
        store.pipelines.first { $0.id == selection }
    }

    /// Both ways to delete ask first, and delete the pipeline they asked about.
    private func confirmDelete(_ runner: PipelineRunner) {
        confirmation = .deleting(runner, sharesBuilds: store.sharesBuilds) {
            // It may have gone meanwhile, with its builder.
            guard store.pipelines.contains(where: { $0 === runner }) else { return }
            if selection == runner.id { selection = nil }
            store.remove(runner)
        }
    }
}

extension Confirmation {
    /// What `PipelineRunner.cleanUp()` deletes: the pipeline's folder, with its checkout, build
    /// products, downloads and shared builds. Run logs in ~/Library/Logs stay. Clients only ever
    /// saw a pipeline that's set up (`AppStore.listSharedPipelines`).
    @MainActor static func deleting(_ runner: PipelineRunner, sharesBuilds: Bool,
                                    perform: @escaping @MainActor () -> Void) -> Confirmation {
        Confirmation(title: "Delete “\(runner.config.name)”?",
                     message: deletionMessage(isRunning: runner.status.isBusy, isRemote: runner.config.isRemote,
                                              sharesBuilds: sharesBuilds && runner.missingSetup == nil),
                     button: "Delete", perform: perform)
    }

    static func deletionMessage(isRunning: Bool, isRemote: Bool, sharesBuilds: Bool) -> String {
        var lines: [String] = []
        if isRunning { lines.append("It's running now, and the run will be stopped.") }
        if isRemote {
            lines.append("Its settings and the builds it downloaded are deleted.")
        } else {
            lines.append("Its settings, checkout and builds are deleted.")
            if sharesBuilds { lines.append("Other Macs can no longer download its builds.") }
        }
        lines.append("This can't be undone.")
        return lines.joined(separator: " ")
    }
}

struct PipelineRow: View {
    let runner: PipelineRunner

    var body: some View {
        HStack(spacing: 8) {
            StatusDot(runner: runner)
            VStack(alignment: .leading, spacing: 2) {
                Text(runner.config.name)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var subtitle: String {
        if runner.config.isRemote {
            // Which builder comes first: with several, that's what tells two pipelines apart.
            let builder = runner.config.builderLabel ?? "No builder"
            let shown = runner.status.isBusy || runner.config.isEnabled || runner.isWaitingForBuild
            return shown ? "\(builder) · \(runner.statusLabel)" : builder
        }
        if runner.status.isBusy || runner.config.isEnabled { return runner.status.label }
        return runner.config.branch ?? "Not configured"
    }
}

struct StatusDot: View {
    let runner: PipelineRunner

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    private var color: Color {
        if runner.status.isBusy { return .blue }
        if !runner.config.isEnabled { return .secondary.opacity(0.5) }
        if case .failed = runner.lastRun?.outcome { return .red }
        if case .warning = runner.lastRun?.outcome { return .orange }
        if runner.lastError != nil { return .orange }
        return .green
    }
}
