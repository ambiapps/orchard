import Foundation
import Observation
import UserNotifications

/// Owns one pipeline: polls its branch while enabled, and builds + deploys new commits.
@MainActor
@Observable
final class PipelineRunner: Identifiable {
    enum Status: Equatable {
        case disabled
        case idle
        case checking
        case preparing
        case building(BuildPlatform)
        /// A client fetching the build from its builder.
        case downloading(BuildPlatform)
        /// Names of the devices still being deployed to; they're deployed to at the same time.
        case deploying([String])

        var isBusy: Bool {
            switch self {
            case .disabled, .idle: false
            default: true
            }
        }

        var label: String {
            switch self {
            case .disabled: "Disabled"
            case .idle: "Watching"
            case .checking: "Checking for changes…"
            case .preparing: "Checking out…"
            case .building(let platform): "Building for \(platform.displayName)…"
            case .downloading(let platform): "Downloading the \(platform.displayName) build…"
            case .deploying(let devices):
                devices.count == 1 ? "Deploying to \(devices[0])…" : "Deploying to \(devices.count) devices…"
            }
        }
    }

    var config: PipelineConfig {
        didSet {
            guard config != oldValue else { return }
            onChange?()
            checkProvisioning()
            if config.isEnabled != oldValue.isEnabled { config.isEnabled ? start() : stop() }
            if config.sharesBranches != oldValue.sharesBranches {
                if !sharesBranches {
                    stopSharingBranches()
                } else if config.isEnabled {
                    Task { await checkBranches() }
                }
            }
            // A new signing team for a build of Orchard: build the deployed commit again with it,
            // after the run that's going if there is one.
            if config.signingTeam != oldValue.signingTeam, config.isEnabled, !config.isRemote {
                rebuildQueued = true
                if runTask == nil { Task { await rebuildIfQueued() } }
            }
            if config.remoteBranch != oldValue.remoteBranch {
                saidWaiting = false
                lastError = nil
                if config.isEnabled { Task { await check(force: false) } }
            }
            if config.keptRuns < oldValue.keptRuns {
                runs = runs.keepingRuns(config.keptRuns)
                log = log.keepingRuns(config.keptRuns)
                history?.replaceLog(with: log)
            }
        }
    }
    private(set) var status: Status = .disabled
    private(set) var log: [LogLine] = []
    var runs: [RunRecord] = [] {
        didSet {
            history?.saveRuns(runs)
            checkProvisioning()
        }
    }
    /// Chosen devices the newest build of their platform isn't provisioned for, by id, so the
    /// device list can warn before a deploy fails.
    private(set) var unprovisionedDevices: Set<String> = []
    /// The newest app of each platform and the run that made it. Kept while a new run builds or
    /// downloads (which forgets older runs' products), and when that fails, so the warning
    /// doesn't go away until a new app is there.
    @ObservationIgnored private var checkedApps: [BuildPlatform: (run: RunRecord.ID, app: URL)] = [:]
    /// What `unprovisionedDevices` was worked out from, so profiles are read again only when a
    /// build or the chosen devices change, not on every update of a run.
    @ObservationIgnored private var provisioningInputs: [String]?
    /// Client: chosen devices this Mac asked the builder to register, by id, until the warning
    /// goes away.
    private(set) var registrationRequests: [String: RegistrationState] = [:]
    enum RegistrationState: Equatable { case requesting, requested }
    /// Builder: a client's device was registered while a run was going; build again after it.
    @ObservationIgnored private var rebuildQueued = false
    /// A rebuild or a run for new devices is waiting; both live only in memory.
    var hasQueuedWork: Bool { rebuildQueued || !newDevices.isEmpty }
    private(set) var lastCheck: Date?
    private(set) var nextCheck: Date?
    private(set) var lastError: String?
    private(set) var remoteHead: String?
    /// What the builder shares of a remote pipeline, as of its last answer; nil when it hasn't
    /// answered or doesn't have the pipeline. Also set by `AppStore`, which asks for all pipelines.
    var remote: SharedPipeline?
    /// How much of the build being downloaded has arrived, 0 to 1.
    private(set) var downloadProgress: Double?

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private let history: PipelineHistory?
    /// Devices that automatic setup just added and that still need their first deploy.
    @ObservationIgnored private var newDevices: [Device] = []
    @ObservationIgnored private let deployer: DeployAction
    /// Whether this Mac is a builder: each build is then also zipped for its clients. Set by `AppStore`.
    var sharesBuilds = false {
        didSet { if oldValue, !sharesBuilds { stopSharingBranches() } }
    }
    /// Builder: the remote's other branches, which clients may choose, as of the last check.
    /// These are set by `checkBranches`; tests and screenshots set them directly.
    var availableBranches: [String] = []
    /// Builder: the branches clients asked for and when they last did. A branch nobody asked
    /// for in `branchRequestLifetime` stops being built and its builds are deleted.
    var branchRequests: [String: Date] = [:]
    static let branchRequestLifetime: TimeInterval = 24 * 3600
    /// Builder: the branches it will build, in order, its own among them; the first one is being
    /// built. Clients show their place in it.
    var branchQueue: [String] = [] {
        didSet { if branchQueue != oldValue { saveBranchList() } }
    }
    /// Builder: the head commit last built of each requested branch, by name.
    var builtBranches: [String: String] = [:]
    /// Builder: the head commit last tried of each requested branch, so one that fails to
    /// build isn't built again until it gets a new commit.
    var attemptedBranches: [String: String] = [:]
    /// Builder: the head of each requested branch that failed to build (not one that was
    /// cancelled), for clients.
    var failedBranches: [String: String] = [:]
    /// Builder: the requested branch being built now.
    var buildingBranch: String?
    /// The commit the pipeline's checkout was last brought to, set once that's done, so the
    /// settings column reads the new files then (and not while the checkout is being rewritten).
    var checkoutCommit: String?
    /// Builder: why the branches couldn't be listed.
    private(set) var branchError: String?
    @ObservationIgnored private var checkingBranches = false
    /// Whether `branchRequests` has the branches built before a relaunch, so their builds
    /// aren't deleted before clients ask again.
    @ObservationIgnored private var restoredBranchRequests = false
    /// A device was registered: build the requested branches again too, for the new profile.
    @ObservationIgnored private var rebuildsBranches = false
    /// The builder a remote pipeline (`config.remoteID`) gets its builds from. Set by `AppStore`.
    @ObservationIgnored var builder: BuilderClient?
    @ObservationIgnored private let sharedRoot: URL
    /// Whether the log already says this pipeline is waiting for its builder's first build.
    @ObservationIgnored private var saidWaiting = false

    /// Installs and launches an app on a device, logging the tools' output line by line.
    typealias DeployAction = @Sendable (BuiltProduct, Device, @escaping @Sendable (String) -> Void) async throws -> Void

    nonisolated var id: UUID { _id }
    @ObservationIgnored private nonisolated let _id: UUID

    static let maxLogLines = 2000

    /// `history` keeps deploys and the log across launches; without it they live only in memory.
    /// Tests replace `deployer`, which otherwise needs real devices.
    /// `sharedRoot` is where a builder keeps the builds it shares, and a client its downloads.
    init(config: PipelineConfig, history: PipelineHistory? = nil, sharedRoot: URL = Paths.pipelines,
         deployer: @escaping DeployAction = { try await Deployer.deploy($0, to: $1, log: $2) }) {
        self._id = config.id
        self.deployer = deployer
        self.sharedRoot = sharedRoot
        self.config = config
        // Before `history` is set, so loading doesn't trigger a save (which would wipe a file
        // that failed to decode).
        runs = history?.loadRuns() ?? []
        log = history?.loadLog() ?? []
        self.history = history
        checkProvisioning()
        if config.isEnabled { start() }
    }

    /// The newest run of the pipeline's own branch: a build of a branch a client asked for
    /// doesn't make the pipeline red.
    var lastRun: RunRecord? { runs.first { $0.branch == nil } }

    private func checkProvisioning() {
        // Runs are newest first; going oldest to newest leaves each platform its newest app.
        let before = checkedApps.mapValues(\.run)
        for run in runs.reversed() {
            for (key, product) in run.products ?? [:] {
                guard let platform = BuildPlatform(rawValue: key) else { continue }
                checkedApps[platform] = (run.id, product.appURL)
            }
        }
        let inputs = config.devices.map { "\($0.id) \($0.udid ?? "")" }
            + checkedApps.map { "\($0.key.rawValue) \($0.value.run) \($0.value.app.path)" }.sorted()
        guard inputs != provisioningInputs else { return }
        provisioningInputs = inputs
        let ids = Provisioning.unprovisioned(config.devices, apps: checkedApps.mapValues(\.app))
        if ids != unprovisionedDevices { unprovisionedDevices = ids }
        // A request is done when its device is in the profile, or when a new build of its
        // platform still leaves it out (the registration didn't take): then it can be asked again.
        let rebuilt = Set(checkedApps.filter { before[$0.key] != $0.value.run }.keys)
        let requests = registrationRequests.filter { id, state in
            guard state == .requested else { return true }
            let platform = config.devices.first { $0.id == id }?.platform
            return ids.contains(id) && !(platform.map(rebuilt.contains) ?? false)
        }
        if requests != registrationRequests { registrationRequests = requests }
    }

    /// Client: the builds of the branch this pipeline installs: the builder's own, or those of
    /// `config.remoteBranch`.
    func chosenBuilds(of shared: SharedPipeline) -> [SharedBuild] {
        // The builder may have switched to the branch this Mac chose.
        guard let branch = config.remoteBranch, branch != shared.branch else { return shared.builds }
        return shared.branchBuilds?.first { $0.name == branch }?.builds ?? []
    }

    /// Client: how many builds the builder does before the next one of the chosen branch: 0
    /// while it's being built, nil when it isn't in line.
    var buildsAhead: Int? {
        guard let remote, let branch = config.remoteBranch ?? remote.branch else { return nil }
        return remote.queue?.firstIndex(of: branch)
    }

    /// Client: the head of the chosen branch that the builder failed to build, unless it's
    /// in line to be built again.
    var failedBranchCommit: String? {
        guard let remote, let branch = config.remoteBranch, branch != remote.branch,
              buildsAhead == nil else { return nil }
        if let commit = remote.failedBranches?[branch] { return commit }
        // Its head built for other platforms, but not for these devices'.
        if let built = remote.branchBuilds?.first(where: { $0.name == branch }),
           !remoteBuilds.contains(where: { $0.commit == built.commit }) {
            return built.commit
        }
        return nil
    }

    /// Client: what the builder is doing about the chosen branch, for the Source section: its
    /// place in the queue, a failed build, or nothing yet. Nil for the builder's own branch.
    var branchStatus: String? {
        guard let remote, let branch = config.remoteBranch, branch != remote.branch else { return nil }
        if let ahead = buildsAhead { return Self.queueLabel(ahead) }
        if let commit = failedBranchCommit { return "Build of \(commit.shortSHA) failed on the builder" }
        if remoteBuilds.isEmpty { return remote.queue == nil ? "Not offered by the builder" : "Asked the builder" }
        return nil
    }

    /// The builder's builds for this pipeline's devices, newest first; of any platform while
    /// no device is chosen.
    var remoteBuilds: [SharedBuild] {
        let platforms = Set(config.devices.map(\.platform))
        return (remote.map(chosenBuilds) ?? [])
            .filter { platforms.isEmpty || platforms.contains($0.platform) }
            .sorted { $0.builtAt > $1.builtAt }
    }

    /// Whether the builder has this pipeline but hasn't built it for these devices yet.
    var isWaitingForBuild: Bool {
        config.isRemote && remote != nil && remoteBuilds.isEmpty && lastError == nil
    }

    /// The status as the window shows it.
    var statusLabel: String {
        if case .downloading = status, let downloadProgress {
            return "\(status.label) \(Int(downloadProgress * 100))%"
        }
        if isWaitingForBuild, !status.isBusy, config.isEnabled, let ahead = buildsAhead {
            return Self.queueLabel(ahead)
        }
        if isWaitingForBuild, !status.isBusy, failedBranchCommit != nil { return "Build failed" }
        if isWaitingForBuild, !status.isBusy { return config.isEnabled ? "Waiting for a build" : "No build yet" }
        if let buildingBranch, status.isBusy { return "\(buildingBranch): \(status.label)" }
        return status.label
    }

    /// "Building now", or how many builds are in line before this one.
    nonisolated static func queueLabel(_ ahead: Int) -> String {
        switch ahead {
        case 0: "Building now"
        case 1: "1 build ahead"
        default: "\(ahead) builds ahead"
        }
    }

    // MARK: Control

    private func start() {
        guard loopTask == nil else { return }
        status = .idle
        append(.info, config.isRemote
               ? "Enabled — asking the builder for new builds every \(Int(config.pollInterval))s"
               : "Enabled — polling \(config.branch ?? "?") every \(Int(config.pollInterval))s")
        Notifier.requestAuthorization()
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.check(force: false)
                await self.deployToNewDevices()
                await self.checkBranches()
                let interval = max(10, self.config.pollInterval)
                self.nextCheck = Date().addingTimeInterval(interval)
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func stop() {
        loopTask?.cancel()
        loopTask = nil
        newDevices = []
        nextCheck = nil
        if !status.isBusy { status = .disabled }
        append(.info, "Disabled")
    }

    /// Build and deploy the branch head right now, even if it was already deployed.
    func buildNow() {
        guard runTask == nil else { return }
        Task { await check(force: true) }
    }

    /// Builder: builds the branch head again, after the run that's going if there is one, so a
    /// device that was just registered gets into the profile.
    func rebuild() {
        rebuildQueued = true
        rebuildsBranches = true
        guard runTask == nil else { return }
        Task { await rebuildIfQueued() }
    }

    private func resumeQueuedRebuild() {
        guard rebuildQueued else { return }
        Task { await rebuildIfQueued() }
    }

    private func rebuildIfQueued() async {
        while rebuildQueued, runTask == nil, !status.isBusy {
            rebuildQueued = false
            await check(force: true)
        }
    }

    /// Client: asks the builder to register `device` with its team and build again. The new
    /// build comes like any other.
    func requestRegistration(of device: Device) async -> DeviceRegistrationResult {
        guard let builder, let remoteID = config.remoteID else {
            return DeviceRegistrationResult(status: .failed, message: BuilderError.notConnected.errorDescription)
        }
        guard let udid = device.udid else {
            return DeviceRegistrationResult(
                status: .failed, message: "Orchard doesn't know this device's UDID yet. Connect it to this Mac and try again.")
        }
        guard registrationRequests[device.id] == nil else {
            return DeviceRegistrationResult(status: .failed, message: "This device was already requested.")
        }
        registrationRequests[device.id] = .requesting
        let result: DeviceRegistrationResult
        do {
            result = try await builder.registerDevice(DeviceRegistrationRequest(
                pipeline: remoteID, name: device.name, udid: udid, platform: device.platform))
        } catch {
            result = DeviceRegistrationResult(status: .failed, message: error.localizedDescription)
        }
        let builderName = config.builderLabel ?? "The builder"
        switch result.status {
        case .registered, .alreadyRegistered:
            registrationRequests[device.id] = .requested
            append(.info, "\(builderName) registered \(device.name) with its team"
                   + (result.rebuilding == true ? " and is building again" : ""))
        case .unavailable, .failed:
            registrationRequests[device.id] = nil
            append(.warning, "\(builderName) couldn't register \(device.name): "
                   + (result.message ?? "it has no App Store Connect key"))
        }
        return result
    }

    /// Deploys the branch head to a device that automatic setup just added, without waiting for
    /// the next commit. An enabled pipeline only; a disabled one deploys nothing by itself.
    func deploy(toNew device: Device) {
        guard config.isEnabled else { return }
        newDevices.append(device)
        Task { await deployToNewDevices() }
    }

    /// Waits while the pipeline is busy; the poll loop comes back to it. A device stays queued
    /// until a run for it starts, so a check that fails (no network) is tried again.
    private func deployToNewDevices() async {
        while config.isEnabled, !status.isBusy, runTask == nil {
            // The user may have unticked it since.
            newDevices.removeAll { device in !config.devices.contains { $0.id == device.id } }
            guard let device = newDevices.first else { return }
            await check(force: true, newDevice: device)
            if newDevices.first?.id == device.id { return }
        }
    }

    /// What's left to set up before the pipeline can run; nil when it can.
    var missingSetup: String? { config.missingSetup(sharesBuilds: sharesBuilds) }

    func cancelRun() {
        runTask?.cancel()
    }

    func clearLog() {
        log.removeAll()
        history?.replaceLog(with: [])
    }

    // MARK: Polling

    func check(force: Bool, newDevice: Device? = nil) async {
        guard runTask == nil else { return }
        // A rebuild asked for while this check was going runs once it's done, whatever it found.
        defer { resumeQueuedRebuild() }
        if let missing = missingSetup {
            lastError = missing
            return
        }
        if let remoteID = config.remoteID {
            await checkRemote(remoteID, force: force, newDevice: newDevice)
            return
        }
        guard let repo = config.repoURL, let branch = config.branch else { return }

        status = .checking
        defer { status = config.isEnabled ? .idle : .disabled }
        do {
            let head = try await Git.headCommit(of: branch, in: repo)
            lastCheck = Date()
            remoteHead = head
            lastError = nil
            let isNew = head != config.lastDeployedCommit && head != config.lastAttemptedCommit
            // Another check may have started a run while this one was asking for the head.
            guard force || isNew, runTask == nil else { return }
            log = log.keepingRuns(config.keptRuns - 1)
            history?.replaceLog(with: log)
            var snapshot = config
            if let newDevice {
                newDevices.removeAll { $0.id == newDevice.id }
                // The others already run this commit. A commit they don't have yet goes to everyone.
                if head == config.lastDeployedCommit { snapshot.devices = [newDevice] }
                append(.step, "Deploying \(branch) @ \(head.shortSHA) to new device \(newDevice.name)", startsRun: true)
            } else {
                append(.step, force ? "Deploying \(branch) @ \(head.shortSHA) on request"
                                    : "New commit on \(branch): \(head.shortSHA)", startsRun: true)
            }

            // Clients waiting for their branch see this one go first.
            if sharesBranches { branchQueue = [branch] + branchQueue.filter { $0 != branch } }
            defer { branchQueue.removeAll { $0 == branch } }
            let task = Task { await self.run(commit: head, config: snapshot, newDevice: newDevice) }
            runTask = task
            await task.value
            runTask = nil
        } catch is CancellationError {
        } catch {
            lastCheck = Date()
            lastError = error.localizedDescription
            append(.error, "Couldn't check \(branch): \(error.localizedDescription)")
        }
    }

    // MARK: Build & deploy

    /// `newDevice` is the destination of its platform's build, so xcodebuild registers it with the team.
    private func run(commit: String, config: PipelineConfig, newDevice: Device? = nil) async {
        guard let repo = config.repoURL, let branch = config.branch, let scheme = config.scheme else { return }
        self.config.lastAttemptedCommit = commit

        let logFile = LogFile(pipeline: config, commit: commit)
        var record = RunRecord(commit: commit, baseCommit: config.lastDeployedCommit, logFile: logFile.url)
        for device in config.devices { record.deviceOutcomes[device.id] = .pending }
        runs.insert(record, at: 0)
        runs = runs.keepingRuns(config.keptRuns)

        func update(_ change: (inout RunRecord) -> Void) {
            guard let index = runs.firstIndex(where: { $0.id == record.id }) else { return }
            change(&runs[index])
        }

        let raw = logger(file: logFile, condensed: false)
        let build = logger(file: logFile, condensed: true)
        let dirs = Paths.pipeline(config.id)
        let runStart = Date()
        var timings = RunTimings()
        var buildFailed = false

        do {
            status = .preparing
            append(.step, "Checking out \(branch) @ \(commit.shortSHA)")
            try await Git.prepareWorktree(at: dirs.checkout, repo: repo, branch: branch, commit: commit, log: raw)
            checkoutCommit = commit
            let subject = await Git.subject(of: commit, in: dirs.checkout)
            update { $0.subject = subject }
            if let subject { append(.info, "“\(subject)”") }
            if let base = config.lastDeployedCommit {
                let changes = await Git.changes(from: base, to: commit, in: dirs.checkout)
                update { $0.changes = changes }
            }
            timings.checkout = Date().timeIntervalSince(runStart)
            update { $0.timings = timings }

            let groups = Dictionary(grouping: config.devices, by: \.platform)
            // A builder also builds for its clients: the platform chosen in "Also build for", or
            // else every platform the scheme supports, since it can't know which devices they have.
            var platforms = sharesBuilds ? config.buildPlatforms : Set(groups.keys)
            // A run that only brings a new device the commit the others already run builds just its platform.
            let onlyNewDevice = newDevice != nil && commit == self.config.lastDeployedCommit
            var knowsPlatforms = true
            if sharesBuilds, config.alsoBuilds == nil, !onlyNewDevice {
                append(.step, "Looking up the platforms \(scheme) supports")
                do {
                    platforms.formUnion(try await Xcode.supportedPlatforms(
                        container: config.containerPath, scheme: scheme, in: dirs.checkout))
                } catch is CancellationError {
                    throw CancellationError()
                } catch where !platforms.isEmpty {
                    // This Mac's own devices still get their build.
                    knowsPlatforms = false
                    append(.warning, "Couldn't look up the platforms \(scheme) supports: \(error.localizedDescription)")
                }
                append(.info, "Building for "
                    + BuildPlatform.allCases.filter(platforms.contains).map(\.displayName).joined(separator: ", "))
            }
            // Platforms a run no longer builds stop being shared, but not because of a run for
            // just a new device, or because the lookup failed.
            // Platforms only the lookup added: one of them failing to build (its SDK isn't
            // installed, say) is a warning, as long as something else was built.
            let lookedUp = platforms.subtracting(config.buildPlatforms)
            var lookedUpFailures: [BuildPlatform] = []
            if sharesBuilds, !onlyNewDevice, knowsPlatforms {
                SharedBuilds.remove(pipeline: config.id, keeping: platforms, root: sharedRoot)
            }
            for platform in BuildPlatform.allCases where platforms.contains(platform) {
                var devices = groups[platform] ?? []
                try Task.checkCancellation()

                /// Builds the platform; nil when the build failed, which fails its devices unless
                /// `failingDevices` is false.
                func buildProduct(failingDevices: Bool = true) async throws -> BuiltProduct? {
                    let buildStart = Date()
                    defer {
                        timings.build += Date().timeIntervalSince(buildStart)
                        update { $0.timings = timings }
                    }
                    do {
                        let settings = signingSettings(for: platform, config: config, checkout: dirs.checkout)
                        if !settings.isEmpty, let team = config.signingTeam {
                            append(.info, "Signing Orchard with team \(team)")
                        }
                        let product = try await Xcode.build(
                            container: config.containerPath, scheme: scheme,
                            configuration: config.configuration, platform: platform,
                            registering: newDevice?.platform == platform ? newDevice?.udid : nil,
                            settings: settings,
                            in: dirs.checkout, derivedData: dirs.derivedData, log: build)
                        append(.success, "Built \(product.appURL.lastPathComponent) in \(Date().timeIntervalSince(buildStart).formattedDuration)")
                        return product
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        let elapsed = Date().timeIntervalSince(buildStart).formattedDuration
                        append(.error, "Build for \(platform.displayName) failed after \(elapsed)")
                        if failingDevices, lookedUp.contains(platform) {
                            lookedUpFailures.append(platform)
                        } else if failingDevices {
                            buildFailed = true
                            for device in devices {
                                update { $0.deviceOutcomes[device.id] = .failed("Build failed") }
                            }
                        }
                        raw("BUILD FAILED: \(error.localizedDescription)")
                        return nil
                    }
                }

                status = .building(platform)
                runs.forgetProducts(keeping: record.id)
                append(.step, "Building \(scheme) (\(config.configuration)) for \(platform.displayName)")
                guard var product = try await buildProduct() else { continue }

                // The generic destination gives xcodebuild no reason to refresh a cached profile
                // that predates a device, so check it here and refresh it once ourselves.
                if platform.needsDeviceProvisioning {
                    devices = await rememberingUDIDs(of: devices)
                    let missing = Provisioning.devicesMissing(fromProfilesIn: product.appURL, devices: devices)
                    // Building again only helps when the profile is one Xcode will download anew.
                    if !missing.isEmpty, Provisioning.canRefreshProfiles(in: product.appURL, missing: missing) {
                        let removed = Provisioning.removeXcodeManagedProfiles()
                        if removed > 0 {
                            let names = missing.map(\.name).joined(separator: ", ")
                            append(.warning, "The provisioning profile doesn't include \(names). Removed \(removed) cached Xcode-managed profile(s); building again")
                            try Task.checkCancellation()
                            if let rebuilt = try await buildProduct(failingDevices: false) {
                                product = rebuilt
                            } else if !FileManager.default.fileExists(atPath: product.appURL.path) {
                                buildFailed = true
                                for device in devices {
                                    update { $0.deviceOutcomes[device.id] = .failed("Build failed") }
                                }
                                continue
                            }
                            // Otherwise the first build is still there for the devices it covers.
                        }
                    }
                }
                update { $0.products = ($0.products ?? [:]).merging([platform.rawValue: product]) { $1 } }

                if sharesBuilds, !platform.isSimulator {
                    do {
                        let shared = try await SharedBuilds.publish(
                            product, platform: platform, commit: commit, subject: subject,
                            pipeline: self.config, root: sharedRoot)
                        append(.info, "Sharing the \(platform.displayName) build with clients (\(shared.size.formattedSize))")
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        append(.warning, "Couldn't share the \(platform.displayName) build: \(error.localizedDescription)")
                        // With no device of its own, sharing was all this build was for.
                        if lookedUp.contains(platform) {
                            lookedUpFailures.append(platform)
                        } else if devices.isEmpty {
                            buildFailed = true
                        }
                    }
                }
                guard !devices.isEmpty else { continue }

                try Task.checkCancellation()
                let deployStart = Date()
                defer {
                    timings.deploy += Date().timeIntervalSince(deployStart)
                    update { $0.timings = timings }
                }
                try await deployAll(product, to: devices, run: record.id, log: raw)
            }

            if !lookedUpFailures.isEmpty, Set(lookedUpFailures) == platforms { buildFailed = true }
            let skipped = BuildPlatform.allCases.filter(lookedUpFailures.contains).map(\.displayName)
            conclude(record.id, commit: commit, config: config, buildFailed: buildFailed,
                     warning: skipped.isEmpty ? nil : "Couldn't build for \(skipped.joined(separator: ", "))",
                     took: timings.summary(total: Date().timeIntervalSince(runStart)))
        } catch is CancellationError {
            update {
                $0.outcome = .failed("Cancelled")
                $0.markUnfinishedDevices(.failed("Cancelled"))
            }
            append(.warning, "Cancelled after \(Date().timeIntervalSince(runStart).formattedDuration)")
        } catch {
            update { $0.outcome = .failed(error.localizedDescription) }
            append(.error, "\(error.localizedDescription) (after \(Date().timeIntervalSince(runStart).formattedDuration))")
            Notifier.post(title: "\(config.name) failed", body: error.localizedDescription)
        }
        update { $0.finishedAt = Date() }
        logFile.close()
    }

    /// Sets a finished run's outcome from its devices', logs it and notifies.
    private func conclude(_ id: RunRecord.ID, commit: String, config: PipelineConfig,
                          buildFailed: Bool = false, warning: String? = nil, took: String) {
        var outcome = runs.first(where: { $0.id == id })?.finalOutcome(devices: config.devices) ?? .succeeded
        // With no device of its own (a builder that only shares), a failed build fails nothing else.
        if buildFailed, outcome == .succeeded { outcome = .failed("Build failed") }
        // A platform only clients might use didn't build, but everything else did.
        if let warning, outcome == .succeeded { outcome = .warning(warning) }
        if let index = runs.firstIndex(where: { $0.id == id }) { runs[index].outcome = outcome }
        switch outcome {
        case .failed(let summary):
            append(.error, "\(summary) after \(took)")
            Notifier.post(title: "\(config.name) failed", body: "\(commit.shortSHA): \(summary)")
        case .warning(let summary):
            // The build is on every device, so it counts as deployed.
            self.config.lastDeployedCommit = commit
            self.config.lastDeployedAt = Date()
            append(.warning, "\(summary) after \(took)")
            Notifier.post(title: config.devices.isEmpty ? "Built \(config.name)" : "Installed \(config.name)",
                          body: "\(commit.shortSHA): \(summary)")
        default:
            self.config.lastDeployedCommit = commit
            self.config.lastDeployedAt = Date()
            if config.devices.isEmpty {
                append(.success, "Built \(commit.shortSHA) for clients in \(took)")
            } else {
                append(.success, "Deployed \(commit.shortSHA) to \(config.devices.count) device(s) in \(took)")
                Notifier.post(title: "Deployed \(config.name)",
                              body: "\(commit.shortSHA) is running on \(config.devices.count) device(s).")
            }
        }
    }

    // MARK: Builds from a builder

    /// A client's check: asks the builder for its newest builds and installs the ones this
    /// pipeline's devices don't have yet.
    private func checkRemote(_ remoteID: UUID, force: Bool, newDevice: Device?) async {
        status = .checking
        defer { status = config.isEnabled ? .idle : .disabled }
        do {
            guard let builder else { throw BuilderError.notConnected }
            // Asked on every check, which keeps the builder building the branch. Before the
            // catalog, so a branch just chosen is already in its queue.
            if let branch = config.remoteBranch {
                let result = try await builder.requestBranch(BranchRequest(pipeline: remoteID, branch: branch))
                switch result.status {
                case .accepted: break
                case .unknownBranch: throw BuilderError.unknownBranch(branch)
                case .unavailable, .failed: throw BuilderError.branchUnavailable(result.message)
                }
            }
            let catalog = try await builder.catalog()
            lastCheck = Date()
            remote = catalog.pipelines.first { $0.id == remoteID }
            guard let shared = remote else { throw BuilderError.notShared }
            let chosen = chosenBuilds(of: shared)
            func builds(for devices: [Device]) -> [SharedBuild] {
                let platforms = Set(devices.map(\.platform))
                return chosen.filter { platforms.contains($0.platform) }.sorted { $0.builtAt > $1.builtAt }
            }
            let wanted = builds(for: config.devices)
            lastError = nil
            guard let newest = wanted.first else {
                // Not an error: the builder has the pipeline and hasn't built it yet. Said once.
                remoteHead = nil
                if !saidWaiting {
                    append(.info, "Waiting for \(catalog.builder) to build "
                           + (config.remoteBranch.map { "“\($0)”" } ?? "this pipeline"))
                }
                saidWaiting = true
                return
            }
            saidWaiting = false
            remoteHead = newest.commit
            // Build ids, not commits: the builder may build a commit again with a new profile.
            // Each platform is followed by itself, because the builder publishes them minutes apart.
            let tried = Set((config.lastRemoteBuild ?? "").split(separator: ",").map(String.init))
            let fresh = wanted.filter { !tried.contains($0.id.uuidString) }
            let isNew = !fresh.isEmpty
            guard force || isNew, runTask == nil else { return }
            log = log.keepingRuns(config.keptRuns - 1)
            history?.replaceLog(with: log)
            var snapshot = config
            if let newDevice {
                newDevices.removeAll { $0.id == newDevice.id }
                // The others already run these builds. Builds they don't have yet go to everyone.
                if !isNew, newest.commit == config.lastDeployedCommit { snapshot.devices = [newDevice] }
                append(.step, "Installing \(newest.commit.shortSHA) on new device \(newDevice.name)", startsRun: true)
            } else if force {
                append(.step, "Installing \(newest.commit.shortSHA) on request", startsRun: true)
            } else {
                // Only the platforms with a new build; the others already run theirs.
                let platforms = Set(fresh.map(\.platform))
                snapshot.devices = config.devices.filter { platforms.contains($0.platform) }
                append(.step, "New build on \(catalog.builder): \((fresh.first ?? newest).commit.shortSHA)", startsRun: true)
            }
            config.lastRemoteBuild = wanted.map(\.id.uuidString).sorted().joined(separator: ",")

            let task = Task {
                await self.runRemote(builds(for: snapshot.devices), from: builder, pipeline: remoteID, config: snapshot)
            }
            runTask = task
            await task.value
            runTask = nil
        } catch is CancellationError {
        } catch {
            lastCheck = Date()
            // The same answer on every poll (no build yet, builder asleep) is logged once.
            if lastError != error.localizedDescription {
                append(.error, "Couldn't get builds: \(error.localizedDescription)")
            }
            lastError = error.localizedDescription
            saidWaiting = false
        }
    }

    /// Downloads each platform's build and deploys it to that platform's devices. `builds` are
    /// newest first, one per platform.
    private func runRemote(_ builds: [SharedBuild], from builder: BuilderClient, pipeline remoteID: UUID,
                           config: PipelineConfig) async {
        guard let newest = builds.first else { return }
        self.config.lastAttemptedCommit = newest.commit
        let logFile = LogFile(pipeline: config, commit: newest.commit)
        var record = RunRecord(commit: newest.commit, subject: newest.subject,
                               baseCommit: config.lastDeployedCommit, logFile: logFile.url)
        for device in config.devices { record.deviceOutcomes[device.id] = .pending }
        runs.insert(record, at: 0)
        runs = runs.keepingRuns(config.keptRuns)

        func update(_ change: (inout RunRecord) -> Void) {
            guard let index = runs.firstIndex(where: { $0.id == record.id }) else { return }
            change(&runs[index])
        }
        let raw = logger(file: logFile, condensed: false)
        let downloads = Paths.PipelineDirs(root: sharedRoot.appendingPathComponent(config.id.uuidString)).downloads
        let runStart = Date()
        var timings = RunTimings()
        if let subject = newest.subject { append(.info, "“\(subject)”") }

        do {
            for build in builds {
                try Task.checkCancellation()
                let platform = build.platform
                var devices = config.devices.filter { $0.platform == platform }
                status = .downloading(platform)
                // The download replaces the app an older run could still be deployed from.
                runs.forgetProducts(keeping: record.id)
                append(.step, "Downloading \(build.commit.shortSHA) for \(platform.displayName) (\(build.size.formattedSize))")
                let downloadStart = Date()
                let archive = downloads.appendingPathComponent("\(platform.rawValue).zip")
                downloadProgress = 0
                defer { downloadProgress = nil }
                try await builder.download(build, pipeline: remoteID, to: archive) { [weak self] fraction in
                    Task { @MainActor in
                        // These arrive out of order, and the last ones after the download is over.
                        guard let self, let shown = self.downloadProgress else { return }
                        self.downloadProgress = max(shown, fraction)
                    }
                }
                downloadProgress = nil
                let product = try await SharedBuilds.unpack(
                    archive, into: downloads.appendingPathComponent(platform.rawValue, isDirectory: true))
                try? FileManager.default.removeItem(at: archive)
                timings.download = (timings.download ?? 0) + Date().timeIntervalSince(downloadStart)
                update {
                    $0.timings = timings
                    $0.products = ($0.products ?? [:]).merging([platform.rawValue: product]) { $1 }
                }

                if platform.needsDeviceProvisioning { devices = await rememberingUDIDs(of: devices) }
                try Task.checkCancellation()
                let deployStart = Date()
                defer {
                    timings.deploy += Date().timeIntervalSince(deployStart)
                    update { $0.timings = timings }
                }
                try await deployAll(product, to: devices, run: record.id, log: raw)
            }
            // A platform the builder has no build for.
            update { $0.markUnfinishedDevices(.failed("The builder has no build for this device")) }
            conclude(record.id, commit: newest.commit, config: config,
                     took: timings.summary(total: Date().timeIntervalSince(runStart)))
        } catch is CancellationError {
            update {
                $0.outcome = .failed("Cancelled")
                $0.markUnfinishedDevices(.failed("Cancelled"))
            }
            append(.warning, "Cancelled after \(Date().timeIntervalSince(runStart).formattedDuration)")
        } catch {
            update {
                $0.outcome = .failed(error.localizedDescription)
                $0.markUnfinishedDevices(.failed("Download failed"))
            }
            append(.error, "\(error.localizedDescription) (after \(Date().timeIntervalSince(runStart).formattedDuration))")
            Notifier.post(title: "\(config.name) failed", body: error.localizedDescription)
        }
        update { $0.finishedAt = Date() }
        logFile.close()
    }

    // MARK: Branches clients ask for

    /// Builder: whether clients may choose another branch of this pipeline to be built for them.
    var sharesBranches: Bool {
        sharesBuilds && !config.isRemote && config.sharesBranches == true
    }

    /// Builder: a client asks for `branch`. It's built on the next check, and on each one after
    /// while clients keep asking for it.
    func requestBranch(_ branch: String) async -> BranchRequestResult {
        guard sharesBranches else { return .unavailable }
        guard config.isEnabled else {
            return BranchRequestResult(status: .unavailable, message: "The pipeline is turned off on the builder.")
        }
        // Its own branch is built anyway; a client can choose it as such.
        if branch == config.branch { return .accepted }
        if !availableBranches.contains(branch) {
            // A branch pushed since the last check.
            _ = try? await listBranches()
            guard availableBranches.contains(branch) else { return BranchRequestResult(status: .unknownBranch) }
        }
        let isNew = branchRequests[branch] == nil
        branchRequests[branch] = Date()
        if isNew {
            append(.info, "A client asked for “\(branch)”")
            if !branchQueue.contains(branch) { branchQueue.append(branch) }
            if config.isEnabled { Task { await checkBranches() } }
        }
        return .accepted
    }

    /// Lists the remote's branches for clients and returns their heads.
    private func listBranches() async throws -> [String: String] {
        guard let repo = config.repoURL, let own = config.branch else { return [:] }
        let heads = try await Git.branchHeads(in: repo)
        // Turned off while git was asked.
        guard sharesBranches else { return heads }
        let available = heads.keys.filter { $0 != own }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if available != availableBranches { availableBranches = available }
        saveBranchList()
        return heads
    }

    /// Tells clients which branches they may choose and what's in line to be built.
    private func saveBranchList() {
        guard sharesBranches, let own = config.branch else { return }
        // Not while it's in line to be tried again.
        let failed = failedBranches.filter { !branchQueue.contains($0.key) }
        SharedBuilds.listBranches(.init(branch: own, available: availableBranches, queue: branchQueue,
                                        failed: failed),
                                  pipeline: config.id, root: sharedRoot)
    }

    /// Builder: lists the branches and builds each requested one whose head hasn't been built,
    /// one at a time. The pipeline's own branch goes first: it's checked again before each one.
    func checkBranches() async {
        guard sharesBranches, missingSetup == nil, runTask == nil, !status.isBusy, !checkingBranches else { return }
        // Turning sharing on starts a check while the poll loop may be in one.
        checkingBranches = true
        defer { checkingBranches = false }
        let heads: [String: String]
        do {
            heads = try await listBranches()
        } catch is CancellationError {
            return
        } catch {
            // The same answer on every poll is logged once.
            if branchError != error.localizedDescription {
                append(.error, "Couldn't list the branches: \(error.localizedDescription)")
            }
            branchError = error.localizedDescription
            return
        }
        guard sharesBranches else { return }
        branchError = nil
        // After a relaunch, the branches built before are kept until they expire like the others.
        if !restoredBranchRequests {
            restoredBranchRequests = true
            for branch in SharedBuilds.builtBranches(pipeline: config.id, root: sharedRoot).keys
            where branchRequests[branch] == nil {
                branchRequests[branch] = Date()
            }
        }
        // Deleted, or nobody asked for them in a day.
        let cutoff = Date().addingTimeInterval(-Self.branchRequestLifetime)
        branchRequests = branchRequests.filter { heads[$0.key] != nil && $0.value > cutoff }
        SharedBuilds.removeBranchBuilds(pipeline: config.id, keeping: Set(branchRequests.keys), root: sharedRoot)
        builtBranches = SharedBuilds.builtBranches(pipeline: config.id, root: sharedRoot)
        attemptedBranches = attemptedBranches.filter { branchRequests[$0.key] != nil }
        failedBranches = failedBranches.filter { branchRequests[$0.key] != nil }

        let rebuildsAll = rebuildsBranches
        rebuildsBranches = false
        // First come, first built: branches already in line keep their place.
        let pending = branchRequests.keys.filter { branch in
            rebuildsAll || (heads[branch] != builtBranches[branch] && heads[branch] != attemptedBranches[branch])
        }.sorted { first, second in
            let a = branchQueue.firstIndex(of: first) ?? .max
            let b = branchQueue.firstIndex(of: second) ?? .max
            return a != b ? a < b : first < second
        }
        branchQueue = pending
        for branch in pending {
            // The pipeline's own branch, a rebuild for a client's registered device and new
            // devices go first.
            await check(force: false)
            await rebuildIfQueued()
            await deployToNewDevices()
            guard sharesBranches, config.isEnabled, runTask == nil, !status.isBusy,
                  branchRequests[branch] != nil, let commit = heads[branch] else { return }
            // Not trimmed here: the log keeps a number of the pipeline's own runs, and its line cap.
            append(.step, "Building “\(branch)” @ \(commit.shortSHA) for clients", startsRun: true, branch: branch)
            let snapshot = config
            branchQueue = [branch] + branchQueue.filter { $0 != branch }
            let task = Task { await self.runBranch(branch, commit: commit, config: snapshot) }
            runTask = task
            await task.value
            runTask = nil
            branchQueue.removeAll { $0 == branch }
            resumeQueuedRebuild()
        }
    }

    /// Builds `commit` of a branch a client asked for, for every device platform the pipeline
    /// shares, and publishes the builds. Nothing is deployed, and the pipeline's own state
    /// isn't touched.
    private func runBranch(_ branch: String, commit: String, config: PipelineConfig) async {
        guard let repo = config.repoURL, let scheme = config.scheme else { return }
        attemptedBranches[branch] = commit
        buildingBranch = branch
        defer {
            buildingBranch = nil
            status = self.config.isEnabled ? .idle : .disabled
        }

        let logFile = LogFile(pipeline: config, commit: commit)
        var record = RunRecord(commit: commit, logFile: logFile.url)
        record.branch = branch
        runs.insert(record, at: 0)
        runs = runs.keepingRuns(config.keptRuns)

        func update(_ change: (inout RunRecord) -> Void) {
            guard let index = runs.firstIndex(where: { $0.id == record.id }) else { return }
            change(&runs[index])
        }

        let raw = logger(file: logFile, condensed: false)
        let build = logger(file: logFile, condensed: true)
        let dirs = Paths.pipeline(config.id).branchBuild
        let runStart = Date()
        var timings = RunTimings()

        do {
            status = .preparing
            append(.step, "Checking out \(branch) @ \(commit.shortSHA)")
            try await Git.prepareWorktree(at: dirs.checkout, repo: repo, branch: branch, commit: commit, log: raw)
            let subject = await Git.subject(of: commit, in: dirs.checkout)
            update { $0.subject = subject }
            timings.checkout = Date().timeIntervalSince(runStart)
            update { $0.timings = timings }

            // Only what clients can install: this build isn't deployed here.
            var platforms = config.buildPlatforms.filter { !$0.isSimulator }
            if config.alsoBuilds == nil {
                append(.step, "Looking up the platforms \(scheme) supports")
                do {
                    platforms.formUnion(try await Xcode.supportedPlatforms(
                        container: config.containerPath, scheme: scheme, in: dirs.checkout))
                } catch is CancellationError {
                    throw CancellationError()
                } catch where !platforms.isEmpty {
                    append(.warning, "Couldn't look up the platforms \(scheme) supports: \(error.localizedDescription)")
                }
            }
            guard !platforms.isEmpty else { throw BranchBuildError.noPlatforms }

            var failed: [BuildPlatform] = []
            var built = false
            for platform in BuildPlatform.allCases where platforms.contains(platform) {
                try Task.checkCancellation()
                status = .building(platform)
                append(.step, "Building \(scheme) (\(config.configuration)) for \(platform.displayName)")
                let buildStart = Date()
                defer {
                    timings.build += Date().timeIntervalSince(buildStart)
                    update { $0.timings = timings }
                }
                do {
                    let product = try await Xcode.build(
                        container: config.containerPath, scheme: scheme, configuration: config.configuration,
                        platform: platform, in: dirs.checkout, derivedData: dirs.derivedData, log: build)
                    append(.success, "Built \(product.appURL.lastPathComponent) in \(Date().timeIntervalSince(buildStart).formattedDuration)")
                    let shared = try await SharedBuilds.publish(
                        product, platform: platform, commit: commit, subject: subject, branch: branch,
                        pipeline: self.config, root: sharedRoot)
                    append(.info, "Sharing the \(platform.displayName) build with clients (\(shared.size.formattedSize))")
                    built = true
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    append(.error, "Build for \(platform.displayName) failed after \(Date().timeIntervalSince(buildStart).formattedDuration)")
                    raw("BUILD FAILED: \(error.localizedDescription)")
                    failed.append(platform)
                }
            }

            let took = timings.summary(total: Date().timeIntervalSince(runStart))
            guard built else { throw BranchBuildError.buildFailed }
            try SharedBuilds.finishBranch(branch, commit: commit, pipeline: config.id, root: sharedRoot)
            builtBranches[branch] = commit
            failedBranches[branch] = nil
            if failed.isEmpty {
                update { $0.outcome = .succeeded }
                append(.success, "Built “\(branch)” @ \(commit.shortSHA) for clients in \(took)")
            } else {
                let names = BuildPlatform.allCases.filter(failed.contains).map(\.displayName).joined(separator: ", ")
                update { $0.outcome = .warning("Couldn't build for \(names)") }
                append(.warning, "Built “\(branch)” @ \(commit.shortSHA), but not for \(names), in \(took)")
            }
        } catch is CancellationError {
            update { $0.outcome = .failed("Cancelled") }
            append(.warning, "Cancelled after \(Date().timeIntervalSince(runStart).formattedDuration)")
        } catch {
            update { $0.outcome = .failed(error.localizedDescription) }
            failedBranches[branch] = commit
            append(.error, "“\(branch)”: \(error.localizedDescription) (after \(Date().timeIntervalSince(runStart).formattedDuration))")
            Notifier.post(title: "\(config.name) “\(branch)” failed", body: error.localizedDescription)
        }
        update { $0.finishedAt = Date() }
        logFile.close()
    }

    /// Stops offering branches to clients and deletes their builds and checkout, when the
    /// pipeline or the builder stops sharing them.
    private func stopSharingBranches() {
        if buildingBranch != nil { runTask?.cancel() }
        availableBranches = []
        branchQueue = []
        branchRequests = [:]
        builtBranches = [:]
        attemptedBranches = [:]
        failedBranches = [:]
        branchError = nil
        SharedBuilds.removeBranches(pipeline: config.id, root: sharedRoot)
        let dirs = Paths.pipeline(config.id).branchBuild
        let repo = config.repoURL
        Task {
            // A cancelled build may still be stopping xcodebuild.
            while runTask != nil { try? await Task.sleep(for: .milliseconds(200)) }
            guard !sharesBranches else { return }
            // A cancelled build may have published after the builds were deleted.
            SharedBuilds.removeBranches(pipeline: config.id, root: sharedRoot)
            if let repo { await Git.removeWorktree(at: dirs.checkout, repo: repo) }
            try? FileManager.default.removeItem(at: dirs.root)
        }
    }

    /// Deploys a device again from a run's build, if that build is still in DerivedData.
    func canRedeploy(_ device: Device, from run: RunRecord) -> Bool {
        guard !status.isBusy, run.deviceOutcomes[device.id]?.canRetry == true,
              let product = run.product(for: device.platform) else { return false }
        return FileManager.default.fileExists(atPath: product.appURL.path)
    }

    /// Installs and launches `run`'s build on `device` again, e.g. after it failed because the
    /// device was locked or disconnected. Doesn't build anything.
    func redeploy(_ device: Device, from runID: RunRecord.ID) {
        guard runTask == nil, let run = runs.first(where: { $0.id == runID }),
              canRedeploy(device, from: run), let product = run.product(for: device.platform) else { return }
        runTask = Task {
            await redeploy(product, to: device, run: run)
            runTask = nil
            resumeQueuedRebuild()
        }
    }

    private func redeploy(_ product: BuiltProduct, to device: Device, run: RunRecord) async {
        defer { status = config.isEnabled ? .idle : .disabled }
        func update(_ change: (inout RunRecord) -> Void) {
            guard let index = runs.firstIndex(where: { $0.id == run.id }) else { return }
            change(&runs[index])
        }
        let device = await rememberingUDIDs(of: [device]).first ?? device
        let logFile = run.logFile.flatMap(LogFile.init(appendingTo:))
        defer { logFile?.close() }
        let raw: @Sendable (String) -> Void
        if let logFile { raw = logger(file: logFile, condensed: false) } else { raw = { _ in } }
        append(.step, "Deploying \(run.commit.shortSHA) to \(device.name) again")
        do {
            try await deployAll(product, to: [device], run: run.id, log: raw, announce: false)
        } catch {
            // Nothing changed on the device that matters; keep what the run recorded.
            update { $0.deviceOutcomes[device.id] = run.deviceOutcomes[device.id] }
            append(.warning, "Cancelled")
            return
        }
        guard let updated = runs.first(where: { $0.id == run.id }), updated.finishedAt != nil else { return }
        let devices = config.devices.filter { updated.deviceOutcomes[$0.id] != nil }
        let outcome = updated.finalOutcome(devices: devices)
        update { $0.outcome = outcome }
        // The newest attempt is now installed on every device, so it counts as deployed.
        let failed = if case .failed = outcome { true } else { false }
        if !failed, lastRun?.id == run.id, run.commit == config.lastAttemptedCommit {
            config.lastDeployedCommit = run.commit
            config.lastDeployedAt = Date()
        }
    }

    /// `devices` with their hardware UDIDs, saving the ones found for devices chosen before
    /// Orchard stored them, so devicectl is asked only once.
    private func rememberingUDIDs(of devices: [Device]) async -> [Device] {
        let filled = await DeviceDiscovery.fillingUDIDs(devices)
        for device in filled where device.udid != nil {
            guard let index = config.devices.firstIndex(where: { $0.id == device.id && $0.udid == nil }) else { continue }
            config.devices[index].udid = device.udid
        }
        return filled
    }

    /// Installs and launches `product` on all of `devices` at the same time, recording each
    /// device's outcome on the run. Throws only `CancellationError`, which stops every deploy;
    /// a failed deploy is an outcome and doesn't affect the other devices.
    func deployAll(_ product: BuiltProduct, to devices: [Device], run: RunRecord.ID,
                   log: @escaping @Sendable (String) -> Void, announce: Bool = true) async throws {
        var remaining = devices.map(\.name)
        status = .deploying(remaining)
        try await withThrowingTaskGroup(of: String.self) { group in
            for device in devices {
                // Several devices write to the log at once, so say whose line each one is.
                let deviceLog = devices.count > 1 ? Self.prefixing(log, with: device.name) : log
                group.addTask {
                    try await self.deploy(product, to: device, run: run, log: deviceLog, announce: announce)
                    return device.name
                }
            }
            for try await finished in group {
                if let index = remaining.firstIndex(of: finished) { remaining.remove(at: index) }
                if !remaining.isEmpty { status = .deploying(remaining) }
            }
        }
    }

    /// Installs and launches `product` on `device`, recording its outcome on the run as it goes.
    /// A device the app's provisioning profile doesn't list fails without an install attempt.
    /// Throws only `CancellationError`; a failed deploy is an outcome.
    private func deploy(_ product: BuiltProduct, to device: Device, run: RunRecord.ID,
                        log: @escaping @Sendable (String) -> Void, announce: Bool) async throws {
        func report(_ outcome: DeployOutcome) {
            guard let index = runs.firstIndex(where: { $0.id == run }) else { return }
            runs[index].deviceOutcomes[device.id] = outcome
        }
        report(.running)
        if announce { append(.step, "Deploying to \(device.name)") }
        // Installing would fail with an opaque ApplicationVerificationFailed; say why instead.
        if !Provisioning.devicesMissing(fromProfilesIn: product.appURL, devices: [device]).isEmpty {
            let message = Provisioning.unregisteredMessage(for: device)
            report(.failed(message))
            append(.error, message)
            return
        }
        let start = Date()
        do {
            try await deployer(product, device, log)
            report(.succeeded)
            append(.success, "Launched on \(device.name) in \(Date().timeIntervalSince(start).formattedDuration)")
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DeployError {
            report(.warning(error.localizedDescription))
            append(.warning, "\(device.name): \(error.localizedDescription) (\(Date().timeIntervalSince(start).formattedDuration))")
        } catch {
            let message = (error as? ShellError).map { lastMeaningfulLine($0.output) }
                ?? error.localizedDescription
            report(.failed(message))
            append(.error, "\(device.name): \(message) (\(Date().timeIntervalSince(start).formattedDuration))")
        }
    }

    /// `log`, with each line marked as coming from the device called `name`.
    nonisolated static func prefixing(_ log: @escaping @Sendable (String) -> Void,
                                      with name: String) -> @Sendable (String) -> Void {
        { line in log(line.allSatisfy(\.isWhitespace) ? line : "[\(name)] \(line)") }
    }

    /// Where the settings column reads projects, schemes and the project file from: the
    /// pipeline's own checkout of the branch once a run made one, since that's what gets built.
    /// The user's clone is only fetched, never updated, so its files can be far behind.
    var settingsSource: URL? {
        config.repoURL.map { Self.settingsSource(repo: $0, checkout: Paths.pipeline(config.id).checkout) }
    }

    nonisolated static func settingsSource(repo: URL, checkout: URL) -> URL {
        checkoutBelongs(checkout, to: repo) ? checkout : repo
    }

    /// Whether `checkout` is a worktree of `repo`: its `.git` file points into `repo`'s `.git`.
    /// Not when the pipeline was switched to another repository since its last run, or when a
    /// run hasn't finished making it.
    nonisolated static func checkoutBelongs(_ checkout: URL, to repo: URL) -> Bool {
        guard let link = try? String(contentsOf: checkout.appendingPathComponent(".git"), encoding: .utf8),
              link.hasPrefix("gitdir:") else { return false }
        let gitDir = URL(fileURLWithPath: link.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines))
            .resolvingSymlinksInPath().path
        return gitDir.hasPrefix(repo.resolvingSymlinksInPath().appendingPathComponent(".git").path + "/")
    }

    /// The project to build when the saved one is gone from `containers`: a pipeline saved while
    /// the repository had only a Package.swift ("") keeps working through xcodebuild's own
    /// lookup once that's replaced by one project, but should name that project. Nil otherwise.
    nonisolated static func replacementContainer(for saved: String?, in containers: [String]) -> String? {
        guard saved == "", !containers.contains(""), containers.count == 1 else { return nil }
        return containers[0]
    }

    /// The settings that sign a Mac build of Orchard itself with the pipeline's `signingTeam`;
    /// none for any other app, platform or pipeline. Orchard's project signs ad hoc, so CI needs
    /// no certificate; the team is the user's own, chosen in the pipeline's settings.
    func signingSettings(for platform: BuildPlatform, config: PipelineConfig, checkout: URL) -> [String] {
        Self.signingSettings(for: platform, config: config, checkout: checkout,
                             orchard: Bundle.main.bundleIdentifier ?? "se.ambi.Orchard")
    }

    nonisolated static func signingSettings(for platform: BuildPlatform, config: PipelineConfig, checkout: URL,
                                            orchard: String) -> [String] {
        guard platform == .macOS, let team = config.signingTeam, !team.isEmpty,
              Xcode.builds(bundleIdentifier: orchard, container: config.containerPath, in: checkout)
        else { return [] }
        return Xcode.signingOverrides(team: team)
    }

    /// Removes Orchard's checkout and build products for this pipeline.
    func cleanUp() async {
        history?.close()
        loopTask?.cancel()
        runTask?.cancel()
        let dirs = Paths.pipeline(config.id)
        if let repo = config.repoURL {
            await Git.removeWorktree(at: dirs.checkout, repo: repo)
            await Git.removeWorktree(at: dirs.branchBuild.checkout, repo: repo)
        }
        try? FileManager.default.removeItem(at: dirs.root)
    }

    // MARK: Logging

    private func append(_ level: LogLine.Level, _ text: String, startsRun: Bool = false, branch: String? = nil) {
        let line = LogLine(level: level, text: text, startsRun: startsRun ? true : nil, branch: branch)
        log.append(line)
        if log.count > Self.maxLogLines { log = log.keepingLines(Self.maxLogLines) }
        history?.appendLog(line)
    }

    /// Writes every line to the run's log file; the UI only gets lines worth reading.
    /// `condensed` keeps just errors and results from xcodebuild's very chatty output.
    private nonisolated func logger(file: LogFile, condensed: Bool) -> @Sendable (String) -> Void {
        { [weak self] line in
            file.write(line)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return }
            let level: LogLine.Level
            if trimmed.contains("error:") || trimmed.hasPrefix("** BUILD FAILED") {
                level = .error
            } else if trimmed.hasPrefix("** BUILD SUCCEEDED") {
                level = .success
            } else if condensed {
                return
            } else {
                level = .info
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.append(level, trimmed) }
            }
        }
    }

    private func lastMeaningfulLine(_ output: String) -> String {
        output.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty } ?? "Failed"
    }
}

// MARK: - Support

enum BranchBuildError: LocalizedError {
    case noPlatforms
    case buildFailed

    var errorDescription: String? {
        switch self {
        case .noPlatforms: "There's no device platform to build for."
        case .buildFailed: "Build failed"
        }
    }
}

enum Paths {
    static let appSupport: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Orchard", isDirectory: true)
    }()

    static let pipelines = appSupport.appendingPathComponent("Pipelines", isDirectory: true)

    static let logs: URL = {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Logs/Orchard", isDirectory: true)
    }()

    struct PipelineDirs {
        var root: URL
        var checkout: URL { root.appendingPathComponent("checkout", isDirectory: true) }
        var derivedData: URL { root.appendingPathComponent("DerivedData", isDirectory: true) }
        /// Builds a client downloaded from its builder, one folder per platform.
        var downloads: URL { root.appendingPathComponent("Downloads", isDirectory: true) }
        /// A builder's checkout and DerivedData for branches clients ask for, apart from the
        /// pipeline's own, so that its builds stay incremental.
        var branchBuild: PipelineDirs { PipelineDirs(root: root.appendingPathComponent("BranchBuild", isDirectory: true)) }
    }

    static func pipeline(_ id: UUID) -> PipelineDirs {
        PipelineDirs(root: pipelines.appendingPathComponent(id.uuidString, isDirectory: true))
    }
}

final class LogFile: @unchecked Sendable {
    let url: URL
    private let handle: FileHandle?
    private let lock = NSLock()

    init(pipeline: PipelineConfig, commit: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let dir = Paths.logs.appendingPathComponent(pipeline.id.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("\(formatter.string(from: Date()))_\(commit.shortSHA).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try? FileHandle(forWritingTo: url)
    }

    /// Appends to an existing run log, for deploying that run again.
    init?(appendingTo url: URL) {
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        self.url = url
        self.handle = handle
    }

    func write(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        try? handle?.write(contentsOf: Data((line + "\n").utf8))
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        try? handle?.close()
    }
}

/// A pipeline's deploys and window log, kept on disk so they survive relaunches.
/// The log is JSON lines, appended as lines come in; once the file holds twice `logLimit` lines
/// it's cut back to at most `logLimit`, by whole runs. Deploys are one JSON file, rewritten on
/// every change. Encoding happens on the main actor, file I/O on one background queue shared by
/// every pipeline, so a new instance reads only after an old one's writes have landed.
@MainActor
final class PipelineHistory {
    let directory: URL
    let logLimit: Int
    private static let io = DispatchQueue(label: "se.ambi.Orchard.PipelineHistory")
    private let files: HistoryFiles
    private var lineCount = 0

    init(directory: URL, logLimit: Int = PipelineRunner.maxLogLines) {
        self.directory = directory
        self.logLimit = logLimit
        self.files = HistoryFiles(directory: directory)
    }

    convenience init(pipeline id: UUID) {
        self.init(directory: Paths.logs.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    /// Saved deploys; ones that were still going when Orchard quit are marked interrupted.
    /// A file that doesn't decode (say, from a newer Orchard) is moved aside, not overwritten.
    func loadRuns() -> [RunRecord] {
        guard let data = Self.io.sync(execute: { files.readRuns() }) else { return [] }
        guard let runs = try? JSONDecoder().decode([RunRecord].self, from: data) else {
            Self.io.sync { files.setAsideRuns() }
            return []
        }
        return runs.map { $0.interruptedIfUnfinished() }
    }

    func saveRuns(_ runs: [RunRecord]) {
        guard let data = try? JSONEncoder().encode(runs) else { return }
        let files = files
        Self.io.async { files.writeRuns(data) }
    }

    /// The newest lines, at most `logLimit` and starting at a run; rewrites the file without the
    /// older ones.
    func loadLog() -> [LogLine] {
        guard let data = Self.io.sync(execute: { files.readLog() }) else { return [] }
        let lines = Self.decode(data)
        let kept = lines.keepingLines(logLimit)
        if kept.count < lines.count { replaceLog(with: kept) } else { lineCount = kept.count }
        return kept
    }

    func appendLog(_ line: LogLine) {
        guard let data = try? JSONEncoder().encode(line) else { return }
        let files = files
        Self.io.async { files.appendLog(data + Data("\n".utf8)) }
        lineCount += 1
        if lineCount >= 2 * logLimit {
            let limit = logLimit
            Self.io.async {
                guard let data = files.readLog() else { return }
                files.writeLog(Self.encode(Self.decode(data).keepingLines(limit)))
            }
            lineCount = logLimit
        }
    }

    func replaceLog(with lines: [LogLine]) {
        let data = Self.encode(lines)
        let files = files
        Self.io.async { files.writeLog(data) }
        lineCount = lines.count
    }

    /// Closes the log file, for a pipeline that's being removed.
    func close() {
        let files = files
        Self.io.async { files.closeLog() }
    }

    /// Waits for pending writes, so tests can read the files.
    func flush() { Self.io.sync {} }

    /// Waits for every pipeline's pending writes, before Orchard quits.
    static func flushAll() { io.sync {} }

    private nonisolated static func decode(_ data: Data) -> [LogLine] {
        let decoder = JSONDecoder()
        return data.split(separator: UInt8(ascii: "\n")).compactMap {
            try? decoder.decode(LogLine.self, from: Data($0))
        }
    }

    private nonisolated static func encode(_ lines: [LogLine]) -> Data {
        let encoder = JSONEncoder()
        var data = Data()
        for line in lines {
            guard let encoded = try? encoder.encode(line) else { continue }
            data.append(encoded + Data("\n".utf8))
        }
        return data
    }
}

/// `PipelineHistory`'s files. Only touched on `PipelineHistory.io`, which serializes access.
private final class HistoryFiles: @unchecked Sendable {
    let directory: URL
    private var logURL: URL { directory.appendingPathComponent("activity.jsonl") }
    private var runsURL: URL { directory.appendingPathComponent("runs.json") }
    private var handle: FileHandle?

    init(directory: URL) { self.directory = directory }

    func readRuns() -> Data? { try? Data(contentsOf: runsURL) }

    func writeRuns(_ data: Data) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: runsURL, options: .atomic)
    }

    /// Keeps an unreadable `runs.json` as `runs-unreadable.json`, replacing an older one.
    func setAsideRuns() {
        let aside = directory.appendingPathComponent("runs-unreadable.json")
        try? FileManager.default.removeItem(at: aside)
        try? FileManager.default.moveItem(at: runsURL, to: aside)
    }

    func readLog() -> Data? {
        try? handle?.synchronize()
        return try? Data(contentsOf: logURL)
    }

    func appendLog(_ data: Data) {
        if handle == nil {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: logURL)
            _ = try? handle?.seekToEnd()
        }
        try? handle?.write(contentsOf: data)
    }

    func writeLog(_ data: Data) {
        closeLog()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: logURL, options: .atomic)
    }

    func closeLog() {
        try? handle?.close()
        handle = nil
    }
}

enum Notifier {
    /// Tests run inside Orchard.app, but mustn't ask for permission or post notifications.
    private static var available: Bool { !AppEnvironment.isRunningTests }

    static func requestAuthorization() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(title: String, body: String) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
