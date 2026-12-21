import AppKit
import Foundation

enum Deployer {
    /// Installs the app on `device` and (re)launches it.
    static func deploy(_ product: BuiltProduct, to device: Device,
                       log: @escaping @Sendable (String) -> Void) async throws {
        switch device.kind {
        case .thisMac:
            try await deployToThisMac(product, log: log)
        case .physical:
            try await Shell.devicectl(
                ["device", "install", "app", "--device", device.id, product.appURL.path],
                onLine: log)
            try await launching {
                try await Shell.devicectl(
                    ["device", "process", "launch", "--device", device.id,
                     "--terminate-existing", product.bundleIdentifier],
                    onLine: log)
            }
        case .simulator:
            try await Shell.xcrun(["simctl", "install", device.id, product.appURL.path], onLine: log)
            try await launching {
                try await Shell.xcrun(
                    ["simctl", "launch", "--terminate-running-process", device.id, product.bundleIdentifier],
                    onLine: log)
            }
        }
    }

    /// Runs a launch command after a successful install, so its failure means "installed, not launched".
    static func launching(_ launch: () async throws -> Void) async throws {
        do {
            try await launch()
        } catch let error as ShellError {
            throw DeployError.launchFailed(launchFailureReason(error.output))
        }
    }

    /// Why a launch failed, from devicectl or simctl output.
    static func launchFailureReason(_ output: String) -> String {
        if output.contains("BSErrorCodeDescription = Locked") { return "the device was locked" }
        return output.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty } ?? "unknown error"
    }

    private static func deployToThisMac(_ product: BuiltProduct,
                                        log: @escaping @Sendable (String) -> Void) async throws {
        if product.bundleIdentifier == Bundle.main.bundleIdentifier {
            // Orchard itself: quitting now would stop this run (and every other pipeline), so
            // install over the running app and relaunch into it once nothing is busy.
            let installed = try MacInstaller.install(product, in: MacInstaller.applicationsFolder)
            log("Installed \(installed.path)")
            if let relauncher = await SelfRelauncher.shared {
                await relauncher.schedule(installed)
                log("This is Orchard itself: it relaunches into the new build once no pipeline is busy.")
            }
            return
        }
        await terminateRunningInstances(of: product.bundleIdentifier, log: log)
        let installed = try MacInstaller.install(product, in: MacInstaller.applicationsFolder)
        log("Installed \(installed.path)")
        try await launching {
            try await Shell.run("/usr/bin/open", [installed.path], onLine: log)
        }
    }

    @MainActor
    private static func terminateRunningInstances(of bundleID: String,
                                                  log: @Sendable (String) -> Void) async {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !running.isEmpty else { return }
        log("Quitting running \(bundleID)…")
        running.forEach { $0.terminate() }
        for _ in 0..<50 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let stuck = running.filter { !$0.isTerminated }
        guard !stuck.isEmpty else { return }
        stuck.forEach { $0.forceTerminate() }
        // `open` would otherwise bring the old process to the front instead of the new build.
        for _ in 0..<20 where stuck.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}

/// Relaunches Orchard into a build of itself that a pipeline installed in /Applications (like any
/// Mac app, so a copy running from elsewhere, such as ~/Applications, is left as it is): waits
/// until no pipeline is busy or has work queued (so the run that installed it is finished and
/// saved), then starts a helper that opens the new app once this process has exited, and quits.
@MainActor
final class SelfRelauncher {
    /// Set by the app at launch; nil in tests, where nothing relaunches.
    static var shared: SelfRelauncher?

    private let isBusy: @MainActor () -> Bool
    private let relaunch: @MainActor (URL) throws -> Void
    private let interval: Duration
    /// The newest installed build, if a relaunch is waiting for pipelines.
    private(set) var pending: URL?
    private var waiting: Task<Void, Never>?

    init(isBusy: @escaping @MainActor () -> Bool,
         interval: Duration = .seconds(2),
         relaunch: @escaping @MainActor (URL) throws -> Void = SelfRelauncher.quitAndOpen) {
        self.isBusy = isBusy
        self.interval = interval
        self.relaunch = relaunch
    }

    /// Relaunches into `app` once no pipeline is busy. A later install replaces an earlier one
    /// that's still waiting.
    func schedule(_ app: URL) {
        pending = app
        guard waiting == nil else { return }
        waiting = Task { [self] in
            await Updater.waitUntilIdle({ isBusy() }, polling: interval)
            waiting = nil
            guard let app = pending else { return }
            pending = nil
            do {
                try relaunch(app)
            } catch {
                NSLog("Orchard: couldn't relaunch into %@: %@", app.path, error.localizedDescription)
                Notifier.post(title: "Couldn't relaunch Orchard",
                              body: "The new build is in \(app.path). Quit Orchard and open it.")
            }
        }
    }

    /// Waits until `schedule`'s relaunch has happened, for tests.
    func settled() async { await waiting?.value }

    static func quitAndOpen(_ app: URL) throws {
        try startOpener(for: app)
        NSApp.terminate(nil)
    }

    /// Starts a helper that waits for `pid` to exit, then opens `app` (`open` would only bring the
    /// running Orchard to the front). Launched with `Process` rather than `Shell` because it has
    /// to outlive Orchard.
    nonisolated static func startOpener(for app: URL, opener: String = "/usr/bin/open",
                            waitingFor pid: Int32 = ProcessInfo.processInfo.processIdentifier) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", openerScript, "orchard-relaunch", String(pid), app.path, opener]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    /// `$1` pid to wait for, `$2` the app, `$3` the command that opens it (tests pass another).
    nonisolated static let openerScript = #"""
        while kill -0 "$1" 2>/dev/null; do sleep 0.2; done
        "$3" "$2"
        """#
}

/// Puts a Mac build in /Applications, in place of the copy already there, so there's one copy
/// of the app (as on a phone) and Dock items and Login Items keep pointing at it.
enum MacInstaller {
    static let applicationsFolder = URL(fileURLWithPath: "/Applications", isDirectory: true)

    /// Where the app goes: the app in `applications` with the same bundle id, whatever its name
    /// (a renamed or App Store copy), or else one named like the built app.
    static func destination(for product: BuiltProduct, in applications: URL) -> URL {
        let apps = (try? FileManager.default.contentsOfDirectory(
            at: applications, includingPropertiesForKeys: nil)) ?? []
        let existing = apps
            .filter { $0.pathExtension == "app" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .first { bundleIdentifier(of: $0) == product.bundleIdentifier }
        return applications.appendingPathComponent(existing?.lastPathComponent ?? product.appURL.lastPathComponent)
    }

    /// Read from Info.plist rather than with `Bundle`, which caches bundles by path.
    static func bundleIdentifier(of app: URL) -> String? {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return info["CFBundleIdentifier"] as? String
    }

    /// Copies the app into `applications`, replacing the old copy in one step, and returns where
    /// it went. The copy is made next to the destination first, so a failed copy leaves the old
    /// app in place. Never replaces another app that happens to have the same name (a release
    /// build with another bundle id than the Debug one, or someone else's app).
    @discardableResult
    static func install(_ product: BuiltProduct, in applications: URL) throws -> URL {
        let fm = FileManager.default
        let destination = destination(for: product, in: applications)
        if fm.fileExists(atPath: destination.path),
           let other = bundleIdentifier(of: destination), other != product.bundleIdentifier {
            throw DeployError.installFailed(
                destination.path,
                "it's another app (\(other)), not \(product.bundleIdentifier). Rename or remove it.")
        }
        if fm.fileExists(atPath: destination.path), let reason = notReplaceable(destination) {
            throw DeployError.installFailed(destination.path, reason)
        }
        let staged = applications.appendingPathComponent(".\(UUID().uuidString)-\(product.appURL.lastPathComponent)")
        do {
            try fm.copyItem(at: product.appURL, to: staged)
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: destination)
            }
        } catch {
            try? fm.removeItem(at: staged)
            var reason = error.localizedDescription
            if isPermissionError(error) {
                reason += " Allow Orchard in System Settings › Privacy & Security › App Management."
            }
            throw DeployError.installFailed(destination.path, reason)
        }
        return destination
    }

    /// Why the installed copy isn't Orchard's to replace, or nil if it is. An App Store copy, or
    /// one an installer put there, belongs to root: the user can't replace it, and App Management
    /// permission doesn't change that. A copy another user owns but lets the user write is fine.
    static func notReplaceable(_ app: URL) -> String? {
        let fm = FileManager.default
        let fix = "Delete it in Finder and Orchard will install its builds there from then on."
        if fm.fileExists(atPath: app.appendingPathComponent("Contents/_MASReceipt").path) {
            return "it's the App Store copy, which Orchard can't replace. \(fix)"
        }
        let attributes = try? fm.attributesOfItem(atPath: app.path)
        guard let owner = attributes?[.ownerAccountID] as? NSNumber, owner.uint32Value != getuid(),
              !fm.isWritableFile(atPath: app.path)
        else { return nil }
        if owner.uint32Value == 0 {
            return "it was installed by an installer or macOS, so Orchard can't replace it. \(fix)"
        }
        let name = attributes?[.ownerAccountName] as? String
        return "it belongs to \(name.map { "the user \($0)" } ?? "another user"), so Orchard can't replace it. \(fix)"
    }

    /// macOS keeps apps signed by someone else from changing an installed app unless they have
    /// App Management permission, and a root-owned copy can't be replaced by the user at all.
    static func isPermissionError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let error = current {
            if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteNoPermissionError { return true }
            if error.domain == NSPOSIXErrorDomain, [Int(EPERM), Int(EACCES)].contains(error.code) { return true }
            current = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

enum DeployError: LocalizedError, Equatable {
    /// The app was installed, but launching it failed.
    case launchFailed(String)
    /// Copying a Mac app into /Applications failed: its path and why.
    case installFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .launchFailed(let reason): "Installed, but failed to launch: \(reason)"
        case .installFailed(let path, let reason): "Couldn't install \(path): \(reason)"
        }
    }
}
