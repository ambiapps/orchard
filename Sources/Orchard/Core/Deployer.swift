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
            log("Skipping relaunch: the built app is Orchard itself.")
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
        running.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }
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
    /// app in place.
    @discardableResult
    static func install(_ product: BuiltProduct, in applications: URL) throws -> URL {
        let fm = FileManager.default
        let destination = destination(for: product, in: applications)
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
            throw DeployError.installFailed(destination.path, error.localizedDescription)
        }
        return destination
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
