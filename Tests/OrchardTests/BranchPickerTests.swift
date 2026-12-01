import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Orchard

@MainActor
struct BranchPickerTests {
    let branches = ["main", "develop", "feature/Dark-Mode", "ada/onboarding", "fix/dark-mode-icons", "release/2.0"]

    @Test func emptyQueryKeepsEveryBranch() {
        #expect(BranchFilter.matches("", in: branches) == branches)
        #expect(BranchFilter.matches("   ", in: branches) == branches)
    }

    @Test func matchesSubstringsIgnoringCase() {
        #expect(BranchFilter.matches("DARK", in: branches) == ["feature/Dark-Mode", "fix/dark-mode-icons"])
        #expect(BranchFilter.matches("board", in: branches) == ["ada/onboarding"])
    }

    @Test func everyWordMustMatchInAnyOrder() {
        #expect(BranchFilter.matches("mode fix", in: branches) == ["fix/dark-mode-icons"])
        #expect(BranchFilter.matches("dark nothing", in: branches).isEmpty)
    }

    /// Renders the branch popover's content for PR descriptions:
    /// `ORCHARD_SCREENSHOTS=<dir> swift test --filter screenshots`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ORCHARD_SCREENSHOTS"] != nil))
    func screenshots() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ORCHARD_SCREENSHOTS"]!)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let many = branches + (1...30).map { "feature/task-\($0)" }
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            for (state, query, none) in [("branch-search", "", "The builder's (main)"), ("branch-search-filtered", "dark", nil)] {
                let list = BranchList(branches: many, selection: "feature/Dark-Mode", noneLabel: none, query: query) { _ in }
                    .background(.background)
                let harness = WindowHarness(list, size: NSSize(width: 300, height: 360), appearance: appearance)
                defer { harness.close() }
                try harness.snapshot(to: directory.appendingPathComponent("\(state)-\(name).png"))
            }
        }
    }
}
