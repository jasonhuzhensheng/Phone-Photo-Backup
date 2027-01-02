import BackupCore
import Foundation

/// A backup that was started and has not finished. Remembered across launches so it can go on
/// by itself after the app, the Mac or the drive went away in the middle.
struct PendingBackup: Codable, Equatable, Identifiable {
    var name: String
    var deviceID: String?
    var folder: String?
    var destination: String
    /// Phone paths the user left out of this backup.
    var excluded: [String] = []
    /// Items were chosen to be deleted after the backup. Never done automatically after a restart.
    var hadDeletion = false

    var id: String { deviceID.map { "device:" + $0 } ?? "folder:" + (folder ?? "") }

    private static let key = "unfinishedBackups"

    static func load() -> [PendingBackup] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([PendingBackup].self, from: data)) ?? []
    }

    static func save(_ all: [PendingBackup]) {
        if all.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// An import of backups into Photos that was cut short. It needs the backup drive, not the phone.
struct PendingImport: Codable, Equatable, Identifiable {
    var name: String
    var folders: [String]
    var destination: String

    var id: String { Self.id(of: folders) }
    static func id(of folders: [String]) -> String { folders.joined(separator: "\n") }

    private static let key = "unfinishedImports"

    static func load() -> [PendingImport] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([PendingImport].self, from: data)) ?? []
    }

    static func save(_ all: [PendingImport]) {
        if all.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Measures one lane of work and works out the time left.
struct WorkClock {
    private(set) var timeLeft: TimeLeft?
    private var estimator: TimeEstimator?
    private var rateKey = ""
    private var updated = Date.distantPast

    mutating func start(files: Int, bytes: Int64, rateKey: String, overhead: Int64 = 256 << 10, window: Double = 300) {
        let prior = UserDefaults.standard.object(forKey: rateKey) as? Double
        estimator = TimeEstimator(files: files, bytes: bytes, overhead: overhead, priorRate: prior, window: window)
        self.rateKey = rateKey
        timeLeft = nil
        update(now: .now)
    }

    /// Remembers the measured speed, so the next run has a first guess right away.
    mutating func end(save: Bool) {
        if let rate = estimator?.measuredRate, save { UserDefaults.standard.set(rate, forKey: rateKey) }
        self = WorkClock()
    }

    mutating func add(size: Int64, files: Int = 1, skipped: Bool = false, at now: Date = .now) {
        estimator?.add(size: size, files: files, skipped: skipped, at: now)
        update(now: now)
    }

    /// At most every five seconds, so the numbers can be read.
    private mutating func update(now: Date) {
        guard timeLeft == nil || now.timeIntervalSince(updated) >= 5 else { return }
        guard let estimator, let remaining = estimator.remaining else { return }
        updated = now
        timeLeft = TimeLeft(seconds: TimeEstimator.rounded(remaining), finish: now.addingTimeInterval(remaining),
                            bytesPerSecond: estimator.bytesPerSecond)
    }
}

/// What is shown next to the progress bar.
struct TimeLeft: Equatable {
    var seconds: Double
    var finish: Date
    var bytesPerSecond: Double?

    var finishText: String {
        Calendar.current.isDateInToday(finish)
            ? finish.formatted(date: .omitted, time: .shortened)
            : finish.formatted(.dateTime.month().day().hour().minute())
    }

    var durationText: String {
        Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }
}
