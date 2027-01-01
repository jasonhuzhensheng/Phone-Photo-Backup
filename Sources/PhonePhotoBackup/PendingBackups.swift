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
