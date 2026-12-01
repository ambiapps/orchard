import Foundation
import Testing
@testable import Orchard

struct BranchBuildTests {
    private let sha = String(repeating: "a", count: 40)

    /// The branches clients asked for mustn't push the pipeline's own runs out of the history.
    @Test func ownRunsAndRequestedBranchesAreKeptApart() {
        var runs: [RunRecord] = []
        for index in 0..<6 {
            var run = RunRecord(commit: sha)
            run.branch = index.isMultiple(of: 3) ? nil : "branch-\(index)"
            runs.append(run)
        }
        // Own runs at 0 and 3; requested branches at 1, 2, 4, 5.
        #expect(runs.keepingRuns(2).map(\.branch) == [nil, "branch-1", "branch-2", nil])
    }

    @Test func theLogKeepsTheOwnRunsWhateverClientsAskedFor() {
        let lines = [
            LogLine(level: .step, text: "own 1", startsRun: true),
            LogLine(level: .step, text: "a", startsRun: true, branch: "a"),
            LogLine(level: .step, text: "own 2", startsRun: true),
            LogLine(level: .step, text: "b", startsRun: true, branch: "b"),
            LogLine(level: .step, text: "c", startsRun: true, branch: "c"),
        ]
        #expect(lines.keepingRuns(1).map(\.text) == ["own 2", "b", "c"])
        #expect(lines.keepingRuns(2).count == 5)
    }

    @Test func queueLabels() {
        #expect(PipelineRunner.queueLabel(0) == "Building now")
        #expect(PipelineRunner.queueLabel(1) == "1 build ahead")
        #expect(PipelineRunner.queueLabel(3) == "3 builds ahead")
    }

    @Test func dataSavedBeforeBranchesDecodes() throws {
        let config = try JSONDecoder().decode(PipelineConfig.self, from: Data(
            #"{"id":"8D4D0A0E-6B1E-4C3A-9B57-1A2B3C4D5E6F","name":"App","configuration":"Debug","pollInterval":60,"isEnabled":true,"devices":[]}"#.utf8))
        #expect(config.sharesBranches == nil)
        #expect(config.remoteBranch == nil)
        let catalog = try JSONDecoder().decode(BuildCatalog.self, from: Data(
            #"{"builder":"Office Mac","hasDeviceSupport":true,"pipelines":[{"id":"8D4D0A0E-6B1E-4C3A-9B57-1A2B3C4D5E6F","name":"App","builds":[]}]}"#.utf8))
        #expect(catalog.pipelines.first?.branches == nil)
        let result = try JSONDecoder().decode(BranchRequestResult.self, from: Data(#"{"status":"somethingNew"}"#.utf8))
        #expect(result.status == .failed)
    }

    @Test func readsEveryBranchHead() async throws {
        let origin = try TemporaryDirectory()
        try await git(["init", "--bare", "--initial-branch=main"], in: origin.url)
        let clone = try TemporaryDirectory()
        try await git(["clone", origin.url.path, "."], in: clone.url)
        try await git(["commit", "--allow-empty", "-m", "Main"], in: clone.url)
        let main = try await git(["rev-parse", "HEAD"], in: clone.url)
        try await git(["push", "origin", "HEAD:main"], in: clone.url)
        try await git(["commit", "--allow-empty", "-m", "Feature"], in: clone.url)
        let feature = try await git(["rev-parse", "HEAD"], in: clone.url)
        try await git(["push", "origin", "HEAD:refs/heads/ada/feature"], in: clone.url)
        #expect(try await Git.branchHeads(in: clone.url) == ["main": main, "ada/feature": feature])

        let local = try TemporaryDirectory()
        try await git(["init", "--initial-branch=main"], in: local.url)
        try await git(["commit", "--allow-empty", "-m", "Only"], in: local.url)
        let only = try await git(["rev-parse", "HEAD"], in: local.url)
        #expect(try await Git.branchHeads(in: local.url) == ["main": only])
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) async throws -> String {
        let identity = ["-c", "user.name=Orchard Tests", "-c", "user.email=tests@example.com",
                        "-c", "commit.gpgsign=false"]
        return try await Shell.git(identity + arguments, in: directory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
