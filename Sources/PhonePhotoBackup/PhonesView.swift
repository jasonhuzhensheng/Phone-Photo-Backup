import BackupCore
import SwiftUI

extension PhoneRecord {
    /// "iPhone 15 Pro Max · iOS 27.2.1"
    var modelText: String {
        [modelName, systemVersion.map { "iOS \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    var statusText: String {
        if hasErrors { return String(localized: "\(backupErrors + importErrors) files missing") }
        if importIsBehind { return String(localized: "New files not imported") }
        if isComplete { return String(localized: "Completed") }
        return importedAt == nil ? String(localized: "Backed up, not imported") : String(localized: "Imported, not backed up")
    }

    var statusColor: Color { isComplete ? .green : .orange }

    var backupText: String {
        guard let backedUpAt else { return String(localized: "Not backed up") }
        return String(localized: "Backed up \(Self.stamp(backedUpAt)): \(backupFiles.formatted()) files, \(Self.size(backupBytes))")
    }

    var importText: String {
        guard let importedAt else { return String(localized: "Not imported into Photos") }
        return String(localized: "Imported \(Self.stamp(importedAt)): \(importedNew.formatted()) added, \(importedKnown.formatted()) already in Photos")
    }

    static func stamp(_ date: Date) -> String { date.formatted(.dateTime.year().month().day().hour().minute()) }
    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

/// A phone that was dealt with before: what was done and when, and the only ways to do it again.
struct PhoneCard: View {
    @Environment(BackupModel.self) private var model
    let phone: PhoneRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: phone.isComplete ? "checkmark.seal.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(phone.statusColor)
                Text(verbatim: phone.name).font(.headline)
                Text(verbatim: phone.modelText).foregroundStyle(.secondary)
                AIListTag(phone.statusText, color: phone.statusColor)
            }
            VStack(alignment: .leading, spacing: 4) {
                Label(phone.backupText, systemImage: phone.backedUpAt == nil ? "circle" : "checkmark.circle")
                Label(phone.importText, systemImage: phone.importedAt == nil ? "circle" : "checkmark.circle")
                if phone.importIsBehind {
                    Label("The latest backup has \(phone.notImported.formatted()) new files that are not in Photos yet. Click Import Again to add them.",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            HStack {
                PhoneActions(phone: phone)
                Spacer()
                Text("Nothing starts by itself for this phone.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct PhoneActions: View {
    @Environment(BackupModel.self) private var model
    let phone: PhoneRecord

    var body: some View {
        Button(phone.backedUpAt == nil ? LocalizedStringKey("Back Up…") : LocalizedStringKey("Back Up Again…")) { model.backUpAgain(phone.id) }
            .disabled(!model.canBackUpAgain(phone.id))
            .help("The phone has to be connected")
        Button(phone.importedAt == nil ? LocalizedStringKey("Import…") : LocalizedStringKey("Import Again…")) { model.importAgain(phone) }
            .disabled(!model.canImportAgain(phone))
            .help("Adds what is missing from Photos; items already there are skipped")
    }
}

/// Every phone this Mac has backed up or imported.
struct PhonesView: View {
    static let windowID = "phones"
    @Environment(BackupModel.self) private var model
    @State private var selection: PhoneRecord.ID?

    private var rows: [PhoneRecord] { model.phones.filter(\.wasHandled) }

    var body: some View {
        VStack(spacing: 0) {
            AITable(id: "phones", rows: rows, selection: .single($selection), columns: [
                .text(String(localized: "Name"), id: "name") { $0.name },
                .text(String(localized: "Model"), id: "model", width: .fixed(195)) { $0.modelText },
                AIListColumn(String(localized: "Status"), id: "status", width: .fixed(135)) { AIListTag($0.statusText, color: $0.statusColor) },
                .number(String(localized: "Backup time"), id: "backup", width: .fixed(135), sortBy: { $0.backedUpAt ?? .distantPast }) {
                    $0.backedUpAt.map(PhoneRecord.stamp) ?? "–"
                },
                .number(String(localized: "Files"), id: "files", width: .fixed(70), sortBy: { $0.backupFiles }) { $0.backupFiles.formatted() },
                .number(String(localized: "Size"), id: "size", width: .fixed(80), sortBy: { $0.backupBytes }) { PhoneRecord.size($0.backupBytes) },
                .number(String(localized: "Import time"), id: "import", width: .fixed(135), sortBy: { $0.importedAt ?? .distantPast }) {
                    $0.importedAt.map(PhoneRecord.stamp) ?? "–"
                },
                .number(String(localized: "Added"), id: "added", width: .fixed(70), sortBy: { $0.importedNew }) { $0.importedNew.formatted() },
            ])
            .search { $0.name + " " + $0.modelText }
            .rowMenu { rows in if let phone = rows.first, rows.count == 1 { PhoneActions(phone: phone) } }
            .empty(String(localized: "No phone backed up yet"), systemImage: "iphone")
            if let phone = rows.first(where: { $0.id == selection }) {
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    PhoneCard(phone: phone)
                    if phone.history.count > 1 {
                        Text("History").font(.headline)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(Array(phone.history.enumerated().reversed()), id: \.offset) { _, event in
                                    Text(verbatim: text(event)).aiSecondary()
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 90)
                    }
                }
                .padding(14)
            }
        }
        .frame(minWidth: 1060, minHeight: 420)
        .onAppear { if selection == nil { selection = rows.first?.id } }
    }

    private func text(_ event: PhoneRecord.Event) -> String {
        let date = PhoneRecord.stamp(event.date), count = event.newFiles.formatted()
        return event.kind == .backup
            ? String(localized: "\(date)  Backup: \(count) new files") : String(localized: "\(date)  Import: \(count) added to Photos")
    }
}

struct OpenPhonesButton: View {
    @Environment(\.openWindow) private var openWindow
    var title: LocalizedStringKey = "Phones"

    var body: some View {
        Button(title) { openWindow(id: PhonesView.windowID) }
            .help("Every phone backed up or imported, with model and times")
    }
}
