import Darwin
import Foundation

/// Append-only record of the files a running backup has stored, kept next to the manifest.
///
/// The manifest of a large backup is many megabytes, so it is only rewritten when a run ends. Each
/// stored file is added here right away instead (one JSON object per line). If the app is quit, the
/// Mac restarts or the drive is unplugged, readers of the manifest merge these lines, and the next
/// run continues after the last stored file. A half-written last line is ignored.
final class ProgressJournal {
    static let fileName = ".phone-photo-backup.progress.jsonl"

    struct Entry: Codable {
        var path: String
        var sha256: String
        var size: Int64
        var stored: String
        var time: String
        /// Modification time of the source file in nanoseconds; only for folder backups.
        var modified: Int64?
    }

    private let path: String
    private var handle: FileHandle?
    private var lastSync = Date.now

    static func path(in backupDir: String) -> String {
        (backupDir as NSString).appendingPathComponent(fileName)
    }

    static func entries(in backupDir: String) -> [Entry] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path(in: backupDir))) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(Entry.self, from: $0) }
    }

    init(backupDir: String) {
        path = Self.path(in: backupDir)
        let fd = open(path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        // End a line that was cut off, so the next entry starts on its own line.
        let length = lseek(fd, 0, SEEK_END)
        var byte: UInt8 = 0
        if length > 0, pread(fd, &byte, 1, length - 1) == 1, byte != 0x0A {
            _ = Darwin.write(fd, "\n", 1)
        }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Best effort: if it cannot be written the backup itself goes on.
    func add(_ entry: Entry) {
        guard let handle, var line = try? JSONEncoder().encode(entry) else { return }
        line.append(0x0A)
        do {
            try handle.write(contentsOf: line)
            if Date.now.timeIntervalSince(lastSync) > 5 {
                try handle.synchronize()
                lastSync = .now
            }
        } catch {
            try? handle.close()
            self.handle = nil
        }
    }

    /// The manifest now holds everything.
    func finish() {
        try? handle?.close()
        handle = nil
        unlink(path)
    }
}

extension Manifest {
    /// Adds the files stored by a run that did not finish.
    mutating func merge(_ entries: [ProgressJournal.Entry]) {
        for entry in entries {
            record(entry.path, sha256: entry.sha256, size: entry.size, backupPath: entry.stored, at: entry.time)
        }
    }
}

extension BackupEngine {
    /// The files of `plan` that still have to be read. Files of a phone already recorded with the
    /// same size are left out; folder backups read every file again to compare it.
    public static func filesToRead(_ plan: BackupPlan) -> [PlannedFile] {
        let backupDir = plan.backupDirectory.path
        guard plan.sourceDirectory == nil else {
            let sizes = Dictionary(ProgressJournal.entries(in: backupDir).map { ($0.path, $0.size) }) { $1 }
            return sizes.isEmpty ? plan.files : plan.files.filter { sizes[$0.relativePath] != $0.size }
        }
        let path = (backupDir as NSString).appendingPathComponent(manifestName)
        guard let manifest = try? Manifest.read(from: path) else { return plan.files }
        return plan.files.filter { file in
            !(manifest.files[file.relativePath]?.contains { $0.sizeBytes == file.size } ?? false)
        }
    }

    /// Removes our own half-written copies (`.<name>.<uuid>.part`) from the folder of `target`,
    /// left there when the app was stopped in the middle of a file.
    static func removeUnfinishedCopies(besides target: String) {
        let directory = (target as NSString).deletingLastPathComponent
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []
        where name.hasPrefix(".") && name.hasSuffix(".part") {
            let id = name.dropLast(5).suffix(36)
            if UUID(uuidString: String(id)) != nil {
                unlink((directory as NSString).appendingPathComponent(name))
            }
        }
    }
}
