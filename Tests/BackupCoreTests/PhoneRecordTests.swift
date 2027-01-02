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

    @Test func stoppedBackupsDoNotCountAndRenamedPhonesHaveOneRecord() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        func backup(_ name: String, id: String, at date: String, incomplete: Bool? = nil) throws {
            let url = folder.appendingPathComponent("\(name)_backup")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(id.utf8).write(to: url.appendingPathComponent(BackupEngine.deviceMarkerName))
            var manifest = Manifest(schemaVersion: 1, sourceName: name, updatedAt: date, files: [:])
            manifest.incomplete = incomplete
            manifest.files["1.jpg"] = [.init(sha256: name, sizeBytes: 1, backupPath: "1.jpg", firstSeen: "", lastSeen: "")]
            try JSONEncoder().encode(manifest).write(to: url.appendingPathComponent(BackupEngine.manifestName))
        }
        try backup("New", id: "a", at: "2027-01-02T08:00:00.000Z")
        try backup("Old", id: "a", at: "2027-01-01T08:00:00.000Z")
        try backup("Stopped", id: "b", at: "2027-01-01T08:00:00.000Z", incomplete: true)
        #expect(PhoneRecords.discover(in: folder, skipping: []).map(\.name) == ["New"])
    }

    @Test func stoppingMarksTheManifestUntilTheNextFullRun() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("phone"), destination = folder.appendingPathComponent("out")
        for url in [source, destination] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try Data("x".utf8).write(to: source.appendingPathComponent("1.jpg"))
        let plan = try BackupEngine.makePlan(source: source, destination: destination)
        func incomplete() throws -> Bool? {
            try Manifest.read(from: plan.backupDirectory.appendingPathComponent(BackupEngine.manifestName).path).incomplete
        }
        _ = try BackupEngine.run(plan, isCancelled: { true })
        #expect(try incomplete() == true)
        _ = try BackupEngine.run(plan)
        #expect(try incomplete() == nil)
    }

    @Test func importAgainKeepsTheTotalAndWebPagesAreNotMissingPhotos() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("A_backup")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var manifest = Manifest(schemaVersion: 1, sourceName: "A", updatedAt: "2027-01-01T08:00:00.000Z", files: [:])
        for (name, text) in [("1.jpg", "photo"), ("2.jpg", "other"), ("3.png", "\r\n<!DOCTYPE html><html>")] {
            try Data(text.utf8).write(to: url.appendingPathComponent(name))
            manifest.files[name] = [.init(sha256: name, sizeBytes: Int64(text.utf8.count), backupPath: name, firstSeen: "", lastSeen: "")]
        }
        try JSONEncoder().encode(manifest).write(to: url.appendingPathComponent(BackupEngine.manifestName))
        var ledger = ImportLedger()
        ledger.files["1.jpg"] = .init(assetID: nil, importedAt: "2027-01-01T09:00:00.000Z", how: "imported")
        var record = PhoneRecord(id: "a", name: "A")
        record.noteBackup(folder: url.path, files: 3, bytes: 1, copied: 3, errors: 0, at: day)
        record.noteImport(new: 0, known: 1, errors: 1, at: day)
        // A real photo is still missing.
        #expect(PhoneRecords.recounted(record, ledger: ledger).importErrors == 1)
        ledger.files["2.jpg"] = .init(assetID: nil, importedAt: "2027-01-01T09:00:00.000Z", how: "existing")
        let fixed = PhoneRecords.recounted(record, ledger: ledger)
        #expect(fixed.isComplete && fixed.importedNew == 1 && fixed.importedKnown == 1)
        record.noteImport(new: 1, known: 1, added: 0, errors: 0, at: day)
        #expect(record.importedNew == 1 && record.history.last?.newFiles == 0)
    }

    @Test func camerasAreMatchedToSerialsWithOrWithoutDash() {
        // "00008130001A2B3C"
        let id = "30303030-3831-3330-3030-314132423343"
        #expect(PhoneRecords.camera(id, hasSerial: "00008130-001A2B3C4D5E6F70") == true)
        #expect(PhoneRecords.camera(id, hasSerial: "00008130-001A2B3D4D5E6F70") == false)
        for spelled in ["30303030-3831-3330-2D30-303141324233", "30303030-3831-3330-2D30-314132423343"] {
            #expect(PhoneRecords.camera(spelled, hasSerial: "00008130-001A2B3C4D5E6F70") == true)
            #expect(PhoneRecords.camera(spelled, hasSerial: "00008130-001A9B3C4D5E6F70") == false)
        }
        #expect(PhoneRecords.camera("00000000-0000-0000-0000-000000000001", hasSerial: "x") == nil)
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
