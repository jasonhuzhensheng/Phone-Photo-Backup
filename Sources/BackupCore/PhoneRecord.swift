import Foundation

/// What this Mac has done with one phone: when it was backed up and imported into Photos. A phone
/// with a finished record is never started again by plugging it in; the user has to ask for it.
public struct PhoneRecord: Codable, Equatable, Identifiable, Sendable {
    /// The identifier the backup folder is tied to (see `BackupEngine.deviceMarkerName`).
    public let id: String
    public var name: String
    /// Apple's identifier such as "iPhone16,2"; nil until the phone was connected once.
    public var productType: String?
    public var systemVersion: String?

    public var backedUpAt: Date?
    public var backupFolder: String?
    public var backupFiles = 0
    public var backupBytes: Int64 = 0
    /// Files the last backup could not read or store.
    public var backupErrors = 0

    public var importedAt: Date?
    public var importedNew = 0
    public var importedKnown = 0
    public var importErrors = 0
    /// Set while an import is under way, so its counts include what earlier, interrupted runs added.
    public var importStartedAt: Date?
    /// Files backed up since the last finished import.
    public var notImported = 0

    public struct Event: Codable, Equatable, Sendable {
        public enum Kind: String, Codable, Sendable { case backup, photosImport }
        public let kind: Kind
        public let date: Date
        public let newFiles: Int
    }
    /// Every finished backup and import, oldest first.
    public var history: [Event] = []

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// Backed up or imported before: nothing starts by itself any more.
    public var wasHandled: Bool { backedUpAt != nil || importedAt != nil }
    /// A new backup brought files that are not in Photos yet.
    public var importIsBehind: Bool { importedAt != nil && notImported > 0 }
    public var hasErrors: Bool { backupErrors > 0 || importErrors > 0 }
    /// Backed up and imported, with nothing missing.
    public var isComplete: Bool { backedUpAt != nil && importedAt != nil && !importIsBehind && !hasErrors }

    public var modelName: String? { productType.map { AppleModels.name(of: $0) } }

    /// `copied` are this run's new files, `pending` the ones of the whole backup not imported yet.
    public mutating func noteBackup(folder: String, files: Int, bytes: Int64, copied: Int, pending: Int? = nil, errors: Int, at date: Date = .now) {
        backedUpAt = date
        backupFolder = folder
        backupFiles = files
        backupBytes = bytes
        backupErrors = errors
        notImported = pending ?? (notImported + copied)
        history.append(Event(kind: .backup, date: date, newFiles: copied))
    }

    public mutating func noteImportStarted(at date: Date = .now) {
        if importStartedAt == nil { importStartedAt = date }
    }

    /// `new` and `known` describe the whole phone, `added` what this run put into Photos.
    public mutating func noteImport(new: Int, known: Int, added: Int? = nil, errors: Int, at date: Date = .now) {
        importedAt = date
        importedNew = new
        importedKnown = known
        importErrors = errors
        importStartedAt = nil
        notImported = 0
        history.append(Event(kind: .photosImport, date: date, newFiles: added ?? new))
    }
}

/// The records of all phones, newest first. Kept on the Mac, with a copy in the backup location so
/// they survive a new Mac.
public enum PhoneRecords {
    public static let fileName = ".phone-photo-backup-phones.json"

    public static func decode(_ data: Data?) -> [PhoneRecord] {
        guard let data else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([PhoneRecord].self, from: data)) ?? []
    }

    public static func encode(_ records: [PhoneRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(records)
    }

    public static func load(from destination: URL) -> [PhoneRecord] {
        decode(try? Data(contentsOf: destination.appendingPathComponent(fileName)))
    }

    public static func save(_ records: [PhoneRecord], to destination: URL) throws {
        try FS.writeAtomically(encode(records), to: destination.appendingPathComponent(fileName).path)
    }

    /// Adds the phones of `other` that `records` does not know.
    public static func merge(_ records: [PhoneRecord], adding other: [PhoneRecord]) -> [PhoneRecord] {
        let known = Set(records.map(\.id))
        return records + other.filter { !known.contains($0.id) }
    }

    /// The phone a backup folder belongs to.
    public static func owner(ofBackup folder: URL) -> String? {
        let marker = folder.appendingPathComponent(BackupEngine.deviceMarkerName)
        guard let text = try? String(contentsOf: marker, encoding: .utf8) else { return nil }
        let id = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    /// Records for backups made before records were kept. `skipping` holds phones that already
    /// have one or whose backup is unfinished; an import counts only when nothing is left to add.
    public static func discover(in destination: URL, skipping: Set<String>) -> [PhoneRecord] {
        let ledger = try? ImportLedger.load(from: destination)
        let found: [PhoneRecord] = PhotosImport.backupFolders(in: destination).compactMap { folder in
            guard let id = owner(ofBackup: folder), !skipping.contains(id),
                  let manifest = try? Manifest.read(from: folder.appendingPathComponent(BackupEngine.manifestName).path),
                  let date = manifest.updatedAt.flatMap(BackupIndex.parseDate), !manifest.files.isEmpty,
                  // Stopped or interrupted backups are not "backed up".
                  manifest.incomplete != true, ProgressJournal.entries(in: folder.path).isEmpty else { return nil }
            var record = PhoneRecord(id: id, name: manifest.sourceName)
            let versions = manifest.files.values.compactMap(\.last)
            record.noteBackup(folder: folder.path, files: versions.count,
                              bytes: versions.reduce(0) { $0 + $1.sizeBytes }, copied: versions.count, errors: 0, at: date)
            if let ledger, let plan = try? PhotosImport.makePlan(backupFolders: [folder], ledger: ledger),
               plan.items.isEmpty, plan.previouslyImportedFiles > 0,
               let counts = importCounts(of: folder, ledger: ledger, since: nil), let last = counts.last {
                record.noteImport(new: counts.new, known: counts.known, errors: 0, at: last)
            }
            return record
        }
        // A phone that was renamed has several backups: the latest one counts.
        return Dictionary(grouping: found, by: \.id).values.compactMap { records in
            records.max { ($0.backedUpAt ?? .distantPast) < ($1.backedUpAt ?? .distantPast) }
        }.sorted { ($0.backedUpAt ?? .distantPast) < ($1.backedUpAt ?? .distantPast) }
    }

    /// The record with its import numbers counted again from what Photos received; errors go away
    /// once nothing is left to import.
    public static func recounted(_ record: PhoneRecord, ledger: ImportLedger) -> PhoneRecord {
        guard record.importedAt != nil, record.importStartedAt == nil, let path = record.backupFolder else { return record }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        guard let counts = importCounts(of: folder, ledger: ledger, since: nil), counts.last != nil else { return record }
        var record = record
        record.importedNew = counts.new
        record.importedKnown = counts.known
        if record.importErrors > 0, let plan = try? PhotosImport.makePlan(backupFolders: [folder], ledger: ledger), plan.items.isEmpty {
            record.importErrors = 0
        }
        return record
    }

    /// Whether a camera identifier, which spells the start of the serial in ASCII, belongs to the phone with this serial. Nil when the identifier spells no serial.
    public static func camera(_ id: String, hasSerial serial: String) -> Bool? {
        guard let uuid = UUID(uuidString: id) else { return nil }
        let bytes = withUnsafeBytes(of: uuid.uuid) { Array($0) }.prefix { $0 != 0 }
        guard bytes.count >= 8, bytes.allSatisfy({ (0x2D...0x7A).contains($0) }) else { return nil }
        let spelled = [UInt8](bytes), dash = UInt8(ascii: "-")
        // Either the serial as it is, or without its dash and with a dash in place of one character.
        return [Array(serial.utf8), serial.utf8.filter { $0 != dash }].contains { candidate in
            candidate.count >= spelled.count && zip(spelled, candidate).allSatisfy { $0 == $1 || $0 == dash }
        }
    }

    /// How many items of a backup an import would still look at; nil when that cannot be read.
    public static func pendingImport(of folder: URL) -> Int? {
        guard let ledger = try? ImportLedger.load(from: folder.deletingLastPathComponent()) else { return nil }
        return (try? PhotosImport.makePlan(backupFolders: [folder], ledger: ledger))?.items.count
    }

    /// How many files of a backup the import added to Photos (from `since` on) and how many were
    /// there already, and when the last of them was handled.
    public static func importCounts(of folder: URL, ledger: ImportLedger, since: Date?) -> (new: Int, known: Int, last: Date?)? {
        guard let manifest = try? Manifest.read(from: folder.appendingPathComponent(BackupEngine.manifestName).path) else { return nil }
        // Saved records keep whole seconds.
        let start = since?.addingTimeInterval(-1)
        var new = 0, known = 0
        var last: Date?
        for sha in Set(manifest.files.values.flatMap { $0.map(\.sha256) }) {
            guard let entry = ledger.files[sha] else { continue }
            let date = BackupIndex.parseDate(entry.importedAt)
            if let date, last == nil || date > last! { last = date }
            if entry.how == "imported", start == nil || (date ?? .distantPast) >= start! { new += 1 } else { known += 1 }
        }
        return (new, known, last)
    }
}

/// Names of Apple's model identifiers. Unknown ones are shown as they are.
public enum AppleModels {
    public static func name(of identifier: String) -> String { names[identifier] ?? identifier }

    private static let names: [String: String] = [
        "iPhone10,1": "iPhone 8", "iPhone10,4": "iPhone 8", "iPhone10,2": "iPhone 8 Plus", "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max", "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max", "iPhone12,8": "iPhone SE (2)",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,6": "iPhone SE (3)", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus", "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,3": "iPhone 17", "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max", "iPhone18,4": "iPhone Air",
    ]
}
