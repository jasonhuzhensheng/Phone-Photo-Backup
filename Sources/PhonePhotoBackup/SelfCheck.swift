import AppKit
import SwiftUI

/// Developer aid: when `PPB_SNAPSHOT_DIR` is set (or passed as `-PPB_SNAPSHOT_DIR <folder>`), the app drives scan → backup on its saved
/// folders, writes PNG snapshots of its own window into that directory, then quits.
/// Needs no Screen Recording permission because it renders its own views.
@MainActor
enum SelfCheck {
    nonisolated static let directory: String? = {
        if let value = ProcessInfo.processInfo.environment["PPB_SNAPSHOT_DIR"] { return value }
        let arguments = CommandLine.arguments
        guard let i = arguments.firstIndex(of: "-PPB_SNAPSHOT_DIR"), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }()

    static func runIfRequested(model: BackupModel, openVideos: @escaping @MainActor () -> Void,
                               openLibrary: @escaping @MainActor () -> Void,
                               openDuplicates: @escaping @MainActor () -> Void,
                               openPhones: @escaping @MainActor () -> Void,
                               openUsage: @escaping @MainActor () -> Void) {
        guard let directory else { return }
        let output = URL(fileURLWithPath: directory)
        if let count = UserDefaults.standard.string(forKey: "PPB_LOAD").flatMap(Int.init) {
            return checkLoad(count, output: output.appendingPathComponent("load.txt"), openDuplicates: openDuplicates)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            snapshot(output.appendingPathComponent("1-initial.png"))
            let checks = await model.checkPhoneEvents() + DuplicateBrowser.shared.selfChecks()
            try? checks.joined(separator: "\n").write(to: output.appendingPathComponent("0-phone-events.txt"), atomically: true, encoding: .utf8)
            model.scan()
            await waitUntil { model.phase != .scanning }
            snapshot(output.appendingPathComponent("2-scanned.png"))
            model.startBackup()
            await waitUntil { model.phase != .backingUp }
            snapshot(output.appendingPathComponent("3-finished.png"))
            model.showSampleProgress(true)
            try? await Task.sleep(for: .milliseconds(400))
            snapshot(output.appendingPathComponent("3b-progress.png"))
            model.showSampleProgress(true, importing: true)
            try? await Task.sleep(for: .milliseconds(400))
            snapshot(output.appendingPathComponent("3c-backup-and-import.png"))
            model.showSampleProgress(false, importing: true)
            try? await Task.sleep(for: .milliseconds(400))
            snapshot(output.appendingPathComponent("3d-import-only.png"))
            model.showSampleProgress(false)
            openVideos()
            try? await Task.sleep(for: .seconds(4))
            snapshot(output.appendingPathComponent("4-videos.png"), windowID: BackupVideosView.windowID)
            openUsage()
            try? await Task.sleep(for: .seconds(2))
            snapshot(output.appendingPathComponent("4g-usage.png"), windowID: BackupUsageView.windowID)
            openLibrary()
            try? await Task.sleep(for: .seconds(2))
            snapshot(output.appendingPathComponent("4b-library-videos.png"), windowID: LibraryVideosView.windowID)
            openDuplicates()
            try? await Task.sleep(for: .seconds(2))
            snapshot(output.appendingPathComponent("4e-duplicates.png"), windowID: DuplicatesView.windowID)
            model.showSampleUnstablePhone()
            try? await Task.sleep(for: .milliseconds(400))
            snapshot(output.appendingPathComponent("3e-unstable-cable.png"), windowID: "main")
            model.showSampleUnstablePhone(file: "DCIM/100APPLE/IMG_0042.DNG")
            try? await Task.sleep(for: .milliseconds(400))
            snapshot(output.appendingPathComponent("3f-file-breaks-connection.png"), windowID: "main")
            model.showSampleProgress(false)
            model.showSamplePhones()
            openPhones()
            try? await Task.sleep(for: .seconds(2))
            snapshot(output.appendingPathComponent("4c-phones.png"), windowID: PhonesView.windowID)
            model.showSampleMissingFile()
            try? await Task.sleep(for: .milliseconds(400))
            snapshot(output.appendingPathComponent("4f-missing-file.png"), windowID: "main")
            model.showSamplePhones()
            try? await Task.sleep(for: .milliseconds(400))
            snapshot(output.appendingPathComponent("4d-phone-done.png"), windowID: "main")
            if let main = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("main") == true }) {
                let frame = main.frame
                main.setFrame(NSRect(origin: frame.origin, size: NSSize(width: 620, height: frame.height)), display: true)
                try? await Task.sleep(for: .seconds(1))
                snapshot(output.appendingPathComponent("4f-narrow.png"), windowID: "main")
                main.setFrame(frame, display: true)
            }
            let review = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 1100), styleMask: [.titled],
                                  backing: .buffered, defer: false)
            review.isReleasedWhenClosed = false
            review.identifier = NSUserInterfaceItemIdentifier("review-sample")
            review.contentView = NSHostingView(rootView: ReviewSheet(review: .sample()).environment(model))
            review.orderFront(nil)
            try? await Task.sleep(for: .seconds(2))
            snapshot(output.appendingPathComponent("5-review.png"), windowID: "review-sample")
            NSApp.terminate(nil)
        }
    }

    /// How long the main thread is busy after each action in the duplicates window with a very long list
    /// (`-PPB_LOAD <groups>`). While it is busy the mouse does nothing in the app.
    private static func checkLoad(_ count: Int, output: URL, openDuplicates: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            var lines: [String] = []
            @MainActor func measure(_ name: String, limit: Int, _ action: @MainActor () -> Void) async {
                let clock = ContinuousClock()
                let start = clock.now
                action()
                var busy = clock.now - start
                for _ in 0..<40 {
                    let before = clock.now
                    try? await Task.sleep(for: .milliseconds(10))
                    busy += max(.zero, clock.now - before - .milliseconds(15))
                }
                let ms = Int(busy / .milliseconds(1))
                var info = task_vm_info_data_t()
                var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                _ = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
                    }
                }
                lines.append("\(ms <= limit ? "ok" : "FAIL") \(name): \(ms) ms, \(info.phys_footprint / 1_048_576) MB")
                try? lines.joined(separator: "\n").write(to: output, atomically: true, encoding: .utf8)
            }
            let browser = DuplicateBrowser.shared
            try? await Task.sleep(for: .seconds(1))
            await measure("open window", limit: 1500, openDuplicates)
            await measure("show \(count) groups", limit: 1500) { browser.showManySamples(count) }
            for kind in [DuplicateBrowser.Kind.videos, .photos, .all] {
                await measure("show \(kind.rawValue)", limit: 400) { browser.kind = kind }
            }
            for order in [BackupVideoBrowser.Order.date, .name, .size] {
                await measure("sort by \(order.rawValue)", limit: 400) { browser.order = order }
            }
            await measure("unmark one", limit: 150) { browser.mark([browser.listed[0].items[1]], false) }
            await measure("mark one", limit: 150) { browser.mark([browser.listed[0].items[1]], true) }
            await measure("search", limit: 400) { browser.search = "IMG_10" }
            await measure("clear search", limit: 400) { browser.search = "" }
            await measure("clear all marks", limit: 300) { browser.clearMarks() }
            await measure("mark identical", limit: 300) { browser.markCertain() }
            // Scrolled far down: 20 more pages.
            for page in 1...20 {
                if page % 5 == 0 {
                    await measure("load page \(page)", limit: 400) { browser.showMore() }
                } else {
                    browser.showMore()
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
            await measure("unmark one after 20 pages", limit: 150) { browser.mark([browser.listed[0].items[1]], false) }
            await measure("clear marks after 20 pages", limit: 300) { browser.clearMarks() }
            await measure("show videos after 20 pages", limit: 400) { browser.kind = .videos }
            lines.append("done")
            try? lines.joined(separator: "\n").write(to: output, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
    }

    private static func waitUntil(_ condition: () -> Bool) async {
        while !condition() { try? await Task.sleep(for: .milliseconds(100)) }
        try? await Task.sleep(for: .milliseconds(400))
    }

    private static func snapshot(_ url: URL, windowID: String? = nil) {
        let visible = NSApp.windows.filter(\.isVisible)
        let match = windowID.flatMap { id in visible.first { $0.identifier?.rawValue.contains(id) == true } }
        guard let window = match ?? visible.first,
              let view = window.contentView?.superview ?? window.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let scale = window.backingScaleFactor
        let size = view.bounds.size
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                         pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        let cg = context.cgContext
        cg.scaleBy(x: scale, y: scale)
        NSColor.windowBackgroundColor.setFill()
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSRect(origin: .zero, size: size).fill()
        NSGraphicsContext.restoreGraphicsState()
        if let layer = view.layer {
            layer.render(in: cg)
        }
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
