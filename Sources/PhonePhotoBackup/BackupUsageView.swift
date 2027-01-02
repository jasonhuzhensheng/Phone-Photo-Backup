import AppKit
import BackupCore
import Observation
import SwiftUI

/// Size and file types of the backups in the backup location. Read-only.
@MainActor @Observable
final class BackupUsageBrowser {
    static let shared = BackupUsageBrowser()

    private(set) var root: URL?
    /// Every backup, after one entry ("") for all of them together when there are several.
    private(set) var rows: [BackupUsage] = []
    private(set) var loading = false
    private(set) var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// All backups together; nil when there are none or they could not be read.
    var total: BackupUsage? { rows.first }

    func scan(_ root: URL?) {
        task?.cancel()
        if root != self.root { rows = [] }
        self.root = root
        error = nil
        loading = root != nil
        guard let root else { return }
        task = Task {
            let work = Task.detached(priority: .utility) { try BackupUsage.scan(root, isCancelled: { Task.isCancelled }) }
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            guard !Task.isCancelled else { return }
            loading = false
            switch result {
            case .success(let list): rows = list.count > 1 ? [BackupUsage.total(list, at: root)] + list : list
            case .failure(let failure):
                rows = []
                error = failure.localizedDescription
            }
        }
    }

    func rescan() { scan(root) }
}

extension BackupUsage {
    var title: String { name.isEmpty ? String(localized: "All backups") : name }
    var summary: String { String(localized: "\(PhoneRecord.size(bytes)), \(count.formatted()) files") }
}

extension BackupUsage.Kind {
    var title: String {
        switch self {
        case .photo: String(localized: "Photos")
        case .video: String(localized: "Videos")
        case .edit: String(localized: "Edit records")
        case .other: String(localized: "Other")
        }
    }
}

struct BackupUsageView: View {
    static let windowID = "backup-usage"
    @Environment(BackupModel.self) private var model
    private var browser = BackupUsageBrowser.shared
    @State private var selection: BackupUsage.ID?

    private var selected: BackupUsage? { browser.rows.first { $0.id == selection } ?? browser.rows.first }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if let total = browser.total {
                    Text(verbatim: total.summary).font(.headline)
                }
                if browser.loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("Show in Finder") { if let selected { show(selected) } }.disabled(selected == nil)
                Button("Refresh") { browser.scan(model.destinationURL) }
                    .keyboardShortcut("r")
                    .disabled(browser.loading)
            }
            .padding(14)
            AITable(id: "backup-usage", rows: browser.rows, selection: .single($selection), columns: [
                .text(String(localized: "Name"), id: "name") { $0.title },
                .number(String(localized: "Size"), id: "size", width: .fixed(100), sortBy: { $0.bytes }) { PhoneRecord.size($0.bytes) },
                .number(String(localized: "Files"), id: "files", width: .fixed(90), sortBy: { $0.count }) { $0.count.formatted() },
                .number(String(localized: "Photos"), id: "photos", width: .fixed(90), sortBy: { $0.count(of: .photo) }) { $0.count(of: .photo).formatted() },
                .number(String(localized: "Videos"), id: "videos", width: .fixed(90), sortBy: { $0.count(of: .video) }) { $0.count(of: .video).formatted() },
            ])
            .rowMenu { rows in
                if let row = rows.first { Button("Show in Finder") { show(row) } }
            }
            .onOpen { if let row = $0.first { show(row) } }
            .empty(String(localized: "No backups here yet"), systemImage: "externaldrive")
            .loading(browser.loading && browser.rows.isEmpty)
            .failed(browser.error) { browser.scan(model.destinationURL) }
            .frame(height: 210)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text("File types in \(selected?.title ?? "–")").font(.headline)
                if let selected, selected.storedElsewhere > 0 {
                    Text("\(selected.storedElsewhere.formatted()) more files of this phone were already in another backup, so they are kept there only and not counted here.")
                        .aiSecondary()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            AITable(id: "backup-usage-types", rows: selected?.types ?? [], columns: [
                .text(String(localized: "File type"), id: "type") { $0.name.isEmpty ? String(localized: "No extension") : $0.name },
                .text(String(localized: "Kind"), id: "kind", width: .fixed(120), secondary: true) { $0.kind.title },
                .number(String(localized: "Files"), id: "files", width: .fixed(90), sortBy: { $0.count }) { $0.count.formatted() },
                .number(String(localized: "Size"), id: "size", width: .fixed(100), sortBy: { $0.bytes }) { PhoneRecord.size($0.bytes) },
                .number(String(localized: "Share of size"), id: "share", width: .fixed(90), sortBy: { $0.bytes }) { share($0) },
            ])
            .empty(String(localized: "No files"), systemImage: "doc")
        }
        .frame(minWidth: 680, minHeight: 560)
        .onAppear { if !browser.loading { browser.scan(model.destinationURL) } }
    }

    private func share(_ type: BackupUsage.FileType) -> String {
        guard let bytes = selected?.bytes, bytes > 0 else { return "–" }
        return (Double(type.bytes) / Double(bytes)).formatted(.percent.precision(.fractionLength(1)))
    }

    private func show(_ usage: BackupUsage) { NSWorkspace.shared.activateFileViewerSelecting([usage.url]) }
}

/// Size and number of files under the backup location in the main window; opens the details.
struct BackupUsageLine: View {
    @Environment(BackupModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    private var browser = BackupUsageBrowser.shared

    private struct Trigger: Equatable { let url: URL?, busy: Bool }

    var body: some View {
        Group {
            if let total = browser.total {
                Button { openWindow(id: BackupUsageView.windowID) } label: {
                    Text(verbatim: total.summary).font(.callout)
                }
                .buttonStyle(.link)
                .help("Size and file types of each backup")
            } else if browser.loading {
                Text("Counting files…").font(.callout).foregroundStyle(.tertiary)
            } else {
                Color.clear.frame(width: 0, height: 0)
            }
        }
        // Counted at launch, when another place is chosen and when a backup ends.
        .task(id: Trigger(url: model.destinationURL, busy: model.isBusy)) {
            if !model.isBusy { browser.scan(model.destinationURL) }
        }
    }
}

struct OpenBackupUsageButton: View {
    @Environment(BackupModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    var title: LocalizedStringKey = "Backup Size"

    var body: some View {
        Button(title) { openWindow(id: BackupUsageView.windowID) }
            .disabled(model.destinationURL == nil)
            .help("Size and file types of each backup")
    }
}
