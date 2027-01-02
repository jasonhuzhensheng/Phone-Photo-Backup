import Foundation
import Testing
@testable import BackupCore

@Suite struct PhoneRecordTests {
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func finishedPhonesAreHandledAndComplete() {
        var phone = PhoneRecord(id: "a", name: "iPhone")
        #expect(!phone.wasHandled && !phone.isComplete)
        phone.noteBackup(folder: "/b", files: 10, bytes: 100, copied: 10, errors: 0, at: day)
        #expect(phone.wasHandled && !phone.isComplete && !phone.importIsBehind)
        phone.noteImportStarted(at: day)
        phone.noteImportStarted(at: day.addingTimeInterval(60))
        #expect(phone.importStartedAt == day)
        phone.noteImport(new: 3, known: 7, errors: 0, at: day)
        #expect(phone.isComplete && phone.importStartedAt == nil)
        #expect(phone.history.map(\.newFiles) == [10, 3] && phone.history.map(\.kind) == [.backup, .photosImport])
    }

    @Test func newFilesAfterTheImportAndErrorsAreNotComplete() {
        var phone = PhoneRecord(id: "a", name: "iPhone")
        phone.noteBackup(folder: "/b", files: 10, bytes: 100, copied: 10, errors: 0, at: day)
        phone.noteImport(new: 10, known: 0, errors: 0, at: day)
        phone.noteBackup(folder: "/b", files: 10, bytes: 100, copied: 0, errors: 0, at: day)
        #expect(phone.isComplete)
        phone.noteBackup(folder: "/b", files: 12, bytes: 120, copied: 2, errors: 0, at: day)
        phone.noteBackup(folder: "/b", files: 12, bytes: 120, copied: 0, errors: 0, at: day)
        #expect(phone.importIsBehind && !phone.isComplete)
        phone.noteImport(new: 2, known: 10, errors: 1, at: day)
        #expect(!phone.importIsBehind && phone.hasErrors && !phone.isComplete && phone.wasHandled)
    }

    @Test func savedAndMergedByPhone() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var a = PhoneRecord(id: "a", name: "iPhone")
        a.productType = "iPhone16,2"
        a.noteBackup(folder: "/b", files: 1, bytes: 1, copied: 1, errors: 0, at: day)
        try PhoneRecords.save([a], to: folder)
        #expect(PhoneRecords.load(from: folder) == [a])
        #expect(a.modelName == "iPhone 15 Pro Max")
        #expect(AppleModels.name(of: "iPhone99,1") == "iPhone99,1")
        // Same name, different phone: two records. The Mac's own record wins.
        var mine = PhoneRecord(id: "a", name: "New name")
        mine.importedAt = day
        #expect(PhoneRecords.merge([mine], adding: [a, PhoneRecord(id: "b", name: "iPhone")]).map(\.name) == ["New name", "iPhone"])
        #expect(PhoneRecords.load(from: folder.appendingPathComponent("none")).isEmpty)
    }

    @Test func earlierBackupsAreFoundByTheirMarker() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, id) in [("A", "phone-a"), ("B", "phone-b"), ("C", nil)] as [(String, String?)] {
            let backup = folder.appendingPathComponent("\(name)_backup")
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: backup.appendingPathComponent("1.jpg"))
            if let id { try Data((id + "\n").utf8).write(to: backup.appendingPathComponent(BackupEngine.deviceMarkerName)) }
            var manifest = Manifest(schemaVersion: 1, sourceName: name, updatedAt: "2027-01-01T08:00:00.000Z", files: [:])
            manifest.files["1.jpg"] = [.init(sha256: "sha-" + name, sizeBytes: 1, backupPath: "1.jpg", firstSeen: "", lastSeen: "")]
            try JSONEncoder().encode(manifest).write(to: backup.appendingPathComponent(BackupEngine.manifestName))
        }
        var ledger = ImportLedger()
        ledger.files["sha-A"] = .init(assetID: "x", importedAt: "2027-01-01T09:00:00.000Z", how: "imported")
        try ledger.write(to: folder)

        let found = PhoneRecords.discover(in: folder, skipping: [])
        #expect(Set(found.map(\.id)) == ["phone-a", "phone-b"])
        let a = try #require(found.first { $0.id == "phone-a" }), b = try #require(found.first { $0.id == "phone-b" })
        #expect(a.isComplete && a.importedNew == 1 && a.importedAt == BackupIndex.parseDate("2027-01-01T09:00:00.000Z"))
        #expect(b.wasHandled && b.importedAt == nil)
        #expect(PhoneRecords.discover(in: folder, skipping: ["phone-a", "phone-b"]).isEmpty)

        #expect(PhoneRecords.pendingImport(of: folder.appendingPathComponent("A_backup")) == 0)
        #expect(PhoneRecords.pendingImport(of: folder.appendingPathComponent("B_backup")) == 1)

        let counts = PhoneRecords.importCounts(of: folder.appendingPathComponent("A_backup"), ledger: ledger,
                                               since: BackupIndex.parseDate("2027-01-02T00:00:00.000Z"))
        #expect(counts?.new == 0 && counts?.known == 1)
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
