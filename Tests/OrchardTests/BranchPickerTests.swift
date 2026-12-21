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

    /// The search field takes focus, and the arrow keys and Return reach the list through it
    /// (a text field's field editor could keep them for itself).
    @Test func keyboardPicksABranch() throws {
        final class Chosen { var value: String?? }
        let chosen = Chosen()
        let list = BranchList(branches: branches, selection: "develop", noneLabel: "The builder's") { chosen.value = .some($0) }
        let harness = WindowHarness(list, size: NSSize(width: 300, height: 360))
        defer { harness.close() }
        harness.window.makeKey()
        harness.settle()
        #expect(harness.window.firstResponder is NSTextView)  // The field editor of the search field.

        func press(_ characters: String, keyCode: UInt16) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                harness.window.sendEvent(try #require(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: harness.window.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)))
            }
            harness.settle(0.2)
        }
        let down = String(UnicodeScalar(UInt16(NSDownArrowFunctionKey))!)
        let up = String(UnicodeScalar(UInt16(NSUpArrowFunctionKey))!)
        // The highlight starts on the chosen branch, "develop" (after "The builder's" and "main").
        try press(down, keyCode: 125)
        try press(down, keyCode: 125)
        try press(up, keyCode: 126)
        try press("\r", keyCode: 36)
        #expect(chosen.value == .some("feature/Dark-Mode"))

        // Typing filters, and Return picks the first match.
        chosen.value = nil
        for character in "onb" { try press(String(character), keyCode: 0) }
        try press("\r", keyCode: 36)
        #expect(chosen.value == .some("ada/onboarding"))
    }

    /// Renders the branch popover's content for PR descriptions:
    /// `TEST_RUNNER_ORCHARD_SCREENSHOTS=<dir> xcodebuild -project Orchard.xcodeproj -scheme Orchard test`.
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
