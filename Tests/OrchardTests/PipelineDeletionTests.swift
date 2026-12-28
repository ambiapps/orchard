import AppKit
import SwiftUI
import Testing
@testable import Orchard

/// Deleting a pipeline asks first, in the real window: the Delete key sends `delete:` up the
/// sidebar's responder chain, and the confirmation is the alert sheet SwiftUI attaches to the window.
@MainActor
struct PipelineDeletionTests {
    @MainActor private struct Window {
        let harness: WindowHarness
        let list: NSTableView

        init(store: AppStore, appearance: NSAppearance.Name? = nil) throws {
            let view = ContentView().environment(store)
                .frame(minWidth: Layout.windowMinWidth, minHeight: Layout.windowMinHeight)
            harness = WindowHarness(view, size: NSSize(width: 1000, height: 700), appearance: appearance)
            // The sidebar's, not the device list in the settings column.
            list = try #require(Self.views(in: harness.window.contentView!).compactMap { $0 as? NSTableView }
                .min { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX })
            harness.window.makeFirstResponder(list)
        }

        static func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }

        /// The name in the settings column, which shows the selected pipeline.
        var selectedName: String? {
            Self.views(in: harness.window.contentView!).compactMap { $0 as? NSTextField }
                .first { $0.isEditable }?.stringValue
        }

        /// The Delete key, or Edit > Delete, with the sidebar focused.
        func pressDelete() {
            harness.window.firstResponder?.tryToPerform(#selector(NSText.delete(_:)), with: nil)
            harness.settle()
        }

        /// The down arrow in the sidebar.
        func selectNext() {
            list.keyDown(with: key(String(UnicodeScalar(NSDownArrowFunctionKey)!), code: 125))
            harness.settle()
        }

        /// A key pressed while the confirmation is open.
        func press(_ characters: String, code: UInt16) throws {
            try #require(sheet).sendEvent(key(characters, code: code))
            harness.settle()
        }

        private func key(_ characters: String, code: UInt16) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                             windowNumber: (sheet ?? harness.window).windowNumber, context: nil,
                             characters: characters, charactersIgnoringModifiers: characters,
                             isARepeat: false, keyCode: code)!
        }

        var sheet: NSWindow? { harness.window.attachedSheet }

        var sheetText: String {
            guard let sheet else { return "" }
            return Self.views(in: sheet.contentView!).compactMap { ($0 as? NSTextField)?.stringValue }
                .joined(separator: "\n")
        }

        func button(_ title: String) throws -> NSButton {
            let buttons = Self.views(in: try #require(sheet).contentView!).compactMap { $0 as? NSButton }
            return try #require(buttons.first { $0.title == title })
        }

        /// The window with its sheet drawn on top, where AppKit shows it.
        func snapshot(to url: URL) throws {
            func image(of window: NSWindow) -> NSBitmapImageRep {
                let view = window.contentView!.superview!
                let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
                view.cacheDisplay(in: view.bounds, to: rep)
                return rep
            }
            let base = image(of: harness.window)
            let sheet = try #require(sheet)
            let scale = CGFloat(base.pixelsWide) / harness.window.frame.width
            let output = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: output)
            base.draw(in: NSRect(x: 0, y: 0, width: base.pixelsWide, height: base.pixelsHigh))
            let offset = NSPoint(x: sheet.frame.minX - harness.window.frame.minX, y: sheet.frame.minY - harness.window.frame.minY)
            let rect = NSRect(x: offset.x * scale, y: offset.y * scale,
                              width: sheet.frame.width * scale, height: sheet.frame.height * scale)
            // The panel's corners are transparent on screen but come out opaque here.
            NSBezierPath(roundedRect: rect, xRadius: 24 * scale, yRadius: 24 * scale).addClip()
            image(of: sheet).draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
            try output.representation(using: .png, properties: [:])!.write(to: url)
        }

        func click(_ title: String) throws {
            try button(title).performClick(nil)
            harness.settle()
        }
    }

    private func makeStore(_ names: [String]) -> AppStore {
        let store = makeTestStore(pipelines: names.count)
        for (runner, name) in zip(store.pipelines, names) { runner.config.name = name }
        return store
    }

    @Test func deleteKeyAsksBeforeDeleting() throws {
        let store = makeStore(["Ambre", "Orchard"])
        let window = try Window(store: store)
        defer { window.harness.close() }

        window.pressDelete()

        #expect(store.pipelines.map(\.config.name) == ["Ambre", "Orchard"])
        #expect(window.sheetText.contains("Delete “Ambre”?"))
        #expect(window.sheetText.contains("Its settings, checkout and builds are deleted."))
    }

    /// Delete and then Return by accident deletes nothing.
    @Test func returnDoesntDelete() throws {
        let store = makeStore(["Ambre", "Orchard"])
        let window = try Window(store: store)
        defer { window.harness.close() }
        window.pressDelete()

        #expect(try window.button("Delete").keyEquivalent != "\r")
        try window.press("\r", code: 36)

        #expect(store.pipelines.map(\.config.name) == ["Ambre", "Orchard"])
    }

    @Test func escapeCancels() throws {
        let store = makeStore(["Ambre", "Orchard"])
        let window = try Window(store: store)
        defer { window.harness.close() }
        window.pressDelete()

        try window.press("\u{1b}", code: 53)

        #expect(window.sheet == nil)
        #expect(store.pipelines.map(\.config.name) == ["Ambre", "Orchard"])
    }

    @Test func cancelKeepsThePipeline() throws {
        let store = makeStore(["Ambre", "Orchard"])
        store.pipelines[0].config.isEnabled = true
        let window = try Window(store: store)
        defer { window.harness.close() }
        window.pressDelete()

        try window.click("Cancel")

        #expect(window.sheet == nil)
        #expect(store.pipelines.map(\.config.name) == ["Ambre", "Orchard"])
        #expect(store.pipelines[0].config.isEnabled)
        #expect(window.selectedName == "Ambre")
    }

    @Test func confirmingDeletesOnlyThatPipeline() throws {
        let store = makeStore(["Ambre", "Orchard", "Stilla"])
        let window = try Window(store: store)
        defer { window.harness.close() }
        window.selectNext()
        #expect(window.selectedName == "Orchard")
        window.pressDelete()
        #expect(window.sheetText.contains("Delete “Orchard”?"))

        try window.click("Delete")

        #expect(store.pipelines.map(\.config.name) == ["Ambre", "Stilla"])
    }

    /// It deletes the pipeline it was opened for, even if the selection and the list change meanwhile.
    @Test func changedSelectionDoesntChangeWhichIsDeleted() throws {
        let store = makeStore(["Ambre", "Orchard"])
        let window = try Window(store: store)
        defer { window.harness.close() }
        window.pressDelete()

        window.selectNext()
        #expect(window.selectedName == "Orchard")
        store.addPipeline().config.name = "Stilla"
        window.harness.settle()
        try window.click("Delete")

        #expect(store.pipelines.map(\.config.name) == ["Orchard", "Stilla"])
    }

    @Test func messageSaysWhatIsLost() {
        let store = makeStore(["Ambre"])
        let runner = store.pipelines[0]
        let local = Confirmation.deleting(runner, sharesBuilds: false) {}
        #expect(local.title == "Delete “Ambre”?")
        #expect(local.message == "Its settings, checkout and builds are deleted. This can't be undone.")
        // Clients never saw a pipeline that isn't set up.
        #expect(Confirmation.deleting(runner, sharesBuilds: true) {}.message == local.message)
        #expect(Confirmation.deletionMessage(isRunning: false, isRemote: false, sharesBuilds: true)
            == "Its settings, checkout and builds are deleted. Other Macs can no longer download its builds. This can't be undone.")
        #expect(Confirmation.deletionMessage(isRunning: true, isRemote: false, sharesBuilds: false)
            == "It's running now, and the run will be stopped. Its settings, checkout and builds are deleted. This can't be undone.")
        runner.config.remoteID = UUID()
        #expect(Confirmation.deleting(runner, sharesBuilds: true) {}.message
            == "Its settings and the builds it downloaded are deleted. This can't be undone.")
    }

    /// Writes `delete-pipeline-light.png`/`-dark.png` for PR descriptions:
    /// `TEST_RUNNER_ORCHARD_SCREENSHOTS=<dir> xcodebuild -project Orchard.xcodeproj -scheme Orchard test`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ORCHARD_SCREENSHOTS"] != nil))
    func screenshots() throws {
        let directory = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ORCHARD_SCREENSHOTS"]!)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let store = makeStore(["Ambre", "Orchard"])
            let window = try Window(store: store, appearance: appearance)
            defer { window.harness.close() }
            window.harness.window.title = "Ambre"
            window.pressDelete()
            try window.snapshot(to: directory.appendingPathComponent("delete-pipeline-\(name).png"))
        }
    }
}
