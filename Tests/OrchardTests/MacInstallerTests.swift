import Foundation
import Testing
@testable import Orchard

struct MacInstallerTests {
    /// A minimal app bundle: an Info.plist with `bundleID` and a file whose contents mark the build.
    private func makeApp(_ name: String, in folder: URL, bundleID: String, build: String) throws -> URL {
        let app = folder.appendingPathComponent(name)
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": bundleID], format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        try build.write(to: contents.appendingPathComponent("build"), atomically: true, encoding: .utf8)
        return app
    }

    private func build(of app: URL) throws -> String {
        try String(contentsOf: app.appendingPathComponent("Contents/build"), encoding: .utf8)
    }

    private func apps(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    @Test func installsANewAppUnderItsOwnName() throws {
        let temp = try TemporaryDirectory()
        try temp.makeDirectories("Build", "Applications")
        let built = try makeApp("Overseer.app", in: temp.url.appendingPathComponent("Build"),
                                bundleID: "se.ambi.overseer", build: "1")
        let applications = temp.url.appendingPathComponent("Applications")

        let installed = try MacInstaller.install(
            BuiltProduct(appURL: built, bundleIdentifier: "se.ambi.overseer"), in: applications)

        #expect(installed.path == applications.appendingPathComponent("Overseer.app").path)
        #expect(try build(of: installed) == "1")
        #expect(try apps(in: applications) == ["Overseer.app"])
        // The build itself stays, so the run can deploy it again.
        #expect(FileManager.default.fileExists(atPath: built.path))
    }

    @Test func replacesTheCopyWithTheSameBundleIDEvenIfRenamed() throws {
        let temp = try TemporaryDirectory()
        try temp.makeDirectories("Build", "Applications")
        let applications = temp.url.appendingPathComponent("Applications")
        try makeApp("Overseer Beta.app", in: applications, bundleID: "se.ambi.overseer", build: "old")
        try makeApp("Other.app", in: applications, bundleID: "com.example.other", build: "other")
        let built = try makeApp("Overseer.app", in: temp.url.appendingPathComponent("Build"),
                                bundleID: "se.ambi.overseer", build: "new")

        let installed = try MacInstaller.install(
            BuiltProduct(appURL: built, bundleIdentifier: "se.ambi.overseer"), in: applications)

        // Same path as before, so a Dock item pointing at it still works.
        #expect(installed.path == applications.appendingPathComponent("Overseer Beta.app").path)
        #expect(try build(of: installed) == "new")
        #expect(try build(of: applications.appendingPathComponent("Other.app")) == "other")
        #expect(try apps(in: applications) == ["Other.app", "Overseer Beta.app"])
    }

    @Test func aFailedInstallLeavesTheOldAppAndNoLeftovers() throws {
        let temp = try TemporaryDirectory()
        try temp.makeDirectories("Applications")
        let applications = temp.url.appendingPathComponent("Applications")
        try makeApp("Overseer.app", in: applications, bundleID: "se.ambi.overseer", build: "old")
        let missing = temp.url.appendingPathComponent("Build/Overseer.app")

        #expect(throws: DeployError.self) {
            try MacInstaller.install(BuiltProduct(appURL: missing, bundleIdentifier: "se.ambi.overseer"),
                                     in: applications)
        }
        #expect(try build(of: applications.appendingPathComponent("Overseer.app")) == "old")
        #expect(try apps(in: applications) == ["Overseer.app"])
    }

    @Test func neverReplacesAnotherAppWithTheSameName() throws {
        let temp = try TemporaryDirectory()
        try temp.makeDirectories("Build", "Applications")
        let applications = temp.url.appendingPathComponent("Applications")
        // The release app, while the pipeline builds Debug with another bundle id.
        try makeApp("Overseer.app", in: applications, bundleID: "se.ambi.overseer", build: "release")
        let built = try makeApp("Overseer.app", in: temp.url.appendingPathComponent("Build"),
                                bundleID: "se.ambi.overseer.debug", build: "debug")

        #expect(throws: DeployError.self) {
            try MacInstaller.install(BuiltProduct(appURL: built, bundleIdentifier: "se.ambi.overseer.debug"),
                                     in: applications)
        }
        #expect(try build(of: applications.appendingPathComponent("Overseer.app")) == "release")
        #expect(try apps(in: applications) == ["Overseer.app"])
    }

    @Test func leavesAnAppStoreCopyAlone() throws {
        let temp = try TemporaryDirectory()
        try temp.makeDirectories("Build", "Applications")
        let applications = temp.url.appendingPathComponent("Applications")
        let store = try makeApp("Overseer.app", in: applications, bundleID: "se.ambi.overseer", build: "store")
        try FileManager.default.createDirectory(
            at: store.appendingPathComponent("Contents/_MASReceipt"), withIntermediateDirectories: true)
        let built = try makeApp("Overseer.app", in: temp.url.appendingPathComponent("Build"),
                                bundleID: "se.ambi.overseer", build: "new")

        #expect {
            try MacInstaller.install(BuiltProduct(appURL: built, bundleIdentifier: "se.ambi.overseer"),
                                     in: applications)
        } throws: { error in
            guard case DeployError.installFailed(_, let reason) = error else { return false }
            return reason.contains("App Store copy") && !reason.contains("App Management")
        }
        #expect(try build(of: store) == "store")
        #expect(try apps(in: applications) == ["Overseer.app"])
    }

    // As root, every copy is replaceable, so there's nothing to check.
    @Test(.enabled(if: getuid() != 0)) func recognizesCopiesOwnedByRoot() throws {
        // Every Mac has this one, owned by root like an App Store or installer copy.
        let rootOwned = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        let reason = try #require(MacInstaller.notReplaceable(rootOwned))
        #expect(reason.contains("installed by an installer or macOS"))

        let temp = try TemporaryDirectory()
        let own = try makeApp("Overseer.app", in: temp.url, bundleID: "se.ambi.overseer", build: "1")
        #expect(MacInstaller.notReplaceable(own) == nil)
    }

    @Test func recognizesPermissionErrors() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))
        #expect(MacInstaller.isPermissionError(
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                    userInfo: [NSUnderlyingErrorKey: posix])))
        #expect(MacInstaller.isPermissionError(
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
        #expect(!MacInstaller.isPermissionError(
            NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)))
    }

    // MARK: Orchard deploying itself

    @MainActor
    @Test func relaunchesIntoTheNewestBuildOnceNothingIsBusy() async throws {
        var busy = true
        var relaunched: [URL] = []
        let relauncher = SelfRelauncher(isBusy: { busy }, interval: .milliseconds(20),
                                        relaunch: { relaunched.append($0) })

        relauncher.schedule(URL(fileURLWithPath: "/Applications/Orchard.app/first"))
        relauncher.schedule(URL(fileURLWithPath: "/Applications/Orchard.app"))
        try await Task.sleep(for: .milliseconds(100))
        // The run that installed it (or another pipeline) is still going.
        #expect(relaunched.isEmpty)
        #expect(relauncher.pending?.path == "/Applications/Orchard.app")

        busy = false
        await relauncher.settled()
        #expect(relaunched.map(\.path) == ["/Applications/Orchard.app"])
        #expect(relauncher.pending == nil)
    }

    @Test func opensTheAppOnlyAfterOrchardHasQuit() async throws {
        let temp = try TemporaryDirectory()
        let opened = temp.url.appendingPathComponent("opened")
        let orchard = Process()  // Stands in for the running Orchard.
        orchard.executableURL = URL(fileURLWithPath: "/bin/sleep")
        orchard.arguments = ["60"]
        try orchard.run()

        // `touch` stands in for `open`: the "app" it's given is a marker file.
        try SelfRelauncher.startOpener(for: opened, opener: "/usr/bin/touch", waitingFor: orchard.processIdentifier)
        try await Task.sleep(for: .milliseconds(400))
        #expect(!FileManager.default.fileExists(atPath: opened.path))

        orchard.terminate()
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: opened.path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(FileManager.default.fileExists(atPath: opened.path))
    }
}
