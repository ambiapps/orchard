import Foundation
import Testing
@testable import Orchard

struct SigningTests {
    private static let orchard = "se.ambi.Orchard"
    /// This repository's root, whose Orchard.xcodeproj the detection must keep recognizing.
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func listsOneTeamPerAppleDevelopmentCertificateTeam() {
        let teams = SigningTeam.teams(fromSubjects: [
            ["CN": "Apple Development: Ada Lovelace (VM2W9TU64U)", "OU": "ABCDE12345", "O": "Ada Lovelace"],
            ["CN": "Apple Development: Ada Lovelace (TLKAG539VX)", "OU": "ABCDE12345", "O": "Ada Lovelace"],
            ["CN": "Apple Development: Ada Lovelace (TLKAG539VX)", "OU": "ZYXWV98765", "O": "Analytical Engines AB"],
            ["CN": "Developer ID Application: Ada Lovelace (ABCDE12345)", "OU": "QQQQQ11111", "O": "Ada Lovelace"],
            ["CN": "Apple Development: No Team", "O": "No Team"],
        ])
        #expect(teams == [SigningTeam(id: "ABCDE12345", name: "Ada Lovelace"),
                          SigningTeam(id: "ZYXWV98765", name: "Analytical Engines AB")])
    }

    @Test func recognizesThisRepositoryAsOrchard() {
        #expect(Xcode.builds(bundleIdentifier: Self.orchard, container: "Orchard.xcodeproj", in: Self.repoRoot))
        #expect(!Xcode.builds(bundleIdentifier: "com.example.app", container: "Orchard.xcodeproj", in: Self.repoRoot))
        #expect(!Xcode.builds(bundleIdentifier: Self.orchard, container: nil, in: Self.repoRoot))
        #expect(!Xcode.builds(bundleIdentifier: Self.orchard, container: "Missing.xcodeproj", in: Self.repoRoot))
    }

    @Test func doesNotTakeAnotherBundleIDForOrchard() throws {
        let repo = try TemporaryDirectory()
        try repo.makeDirectories("App.xcodeproj")
        try repo.write("App.xcodeproj/project.pbxproj", "PRODUCT_BUNDLE_IDENTIFIER = se.ambi.OrchardTests;\n")
        #expect(!Xcode.builds(bundleIdentifier: Self.orchard, container: "App.xcodeproj", in: repo.url))
    }

    @Test func signsOnlyMacBuildsOfOrchardWithATeam() {
        var config = PipelineConfig()
        config.containerPath = "Orchard.xcodeproj"
        func settings(_ platform: BuildPlatform = .macOS, bundleID: String = Self.orchard) -> [String] {
            PipelineRunner.signingSettings(for: platform, config: config, checkout: Self.repoRoot, orchard: bundleID)
        }
        #expect(settings().isEmpty)  // No team chosen: the project's ad-hoc signing.

        config.signingTeam = "ABCDE12345"
        #expect(settings() == ["DEVELOPMENT_TEAM=ABCDE12345", "CODE_SIGN_STYLE=Automatic",
                               "CODE_SIGN_IDENTITY=Apple Development"])
        #expect(settings(.iOS).isEmpty)
        #expect(settings(bundleID: "com.example.app").isEmpty)  // The project isn't Orchard.
    }

    @Test func decodesConfigsSavedWithoutASigningTeam() throws {
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(PipelineConfig())) as? [String: Any])
        object["signingTeam"] = nil
        let config = try JSONDecoder().decode(PipelineConfig.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(config.signingTeam == nil)
    }
}
