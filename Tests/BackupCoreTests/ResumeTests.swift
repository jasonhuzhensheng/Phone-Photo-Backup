import Foundation
import Testing
@testable import BackupCore

/// A run that stops without finishing leaves no final manifest. Tests copy the backup folder in
/// the middle of a run, which is what is on disk when the app is killed at that moment.
@Suite struct ResumeTests {
    private func contents(_ count: Int) -> [String: Data] {
        Dictionary(uniqueKeysWithValues: (1...count).map {
            (String(format: "DCIM/100APPLE/IMG_%04d.HEIC", $0), Data("photo number \($0)".utf8))
        })
    }

    /// Backs up and returns to the state on disk right after `count` files.
    private func kill(_ f: DeviceFixture, after count: Int) async throws -> URL {
        let folder = f.plan().backupDirectory
        let copy = f.root.appendingPathComponent("killed")
        _ = try await f.backup(progress: { index, _, _, _ in
            if index == count { try? FileManager.default.copyItem(at: folder, to: copy) }
        })
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: copy, to: folder)
        return folder
    }

    private func journal(_ folder: URL) -> URL { folder.appendingPathComponent(ProgressJournal.fileName) }

    @Test func continuesAfterBeingKilledWithoutReadingStoredFilesAgain() async throws {
        let f = try DeviceFixture(contents(10))
        let folder = try await kill(f, after: 6)
        #expect(FileManager.default.fileExists(atPath: journal(folder).path))
        #expect(BackupEngine.filesToRead(f.plan()).count == 4)

        let report = try await f.backup()
        #expect(report.unchanged == 6)
        #expect(report.copied == 4)
        #expect(report.errors.isEmpty)
        #expect(f.device.fetches("DCIM/100APPLE/IMG_0006.HEIC") == 1)
        #expect(f.device.fetches("DCIM/100APPLE/IMG_0007.HEIC") == 2)
        #expect(!FileManager.default.fileExists(atPath: journal(folder).path))
        let manifest = try Manifest.read(from: folder.appendingPathComponent(BackupEngine.manifestName).path)
        #expect(manifest.files.count == 10)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path + "/DCIM/100APPLE").count == 10)
    }

    @Test func aCutOffLastLineIsIgnoredAndTheFileIsStoredOnce() async throws {
        let f = try DeviceFixture(contents(8))
        let folder = try await kill(f, after: 5)
        let data = try Data(contentsOf: journal(folder))
        try data.dropLast(20).write(to: journal(folder))

        let report = try await f.backup(isCancelled: { false })
        #expect(report.errors.isEmpty)
        #expect(f.device.fetches("DCIM/100APPLE/IMG_0004.HEIC") == 1)
        #expect(f.device.fetches("DCIM/100APPLE/IMG_0005.HEIC") == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path + "/DCIM/100APPLE").count == 8)
    }

    @Test func entriesAddedAfterACutOffLineAreKept() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ppb-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"path":"cut"#.utf8).write(to: journal(folder))
        let writer = ProgressJournal(backupDir: folder.path)
        writer.add(.init(path: "a", sha256: "1", size: 1, stored: "a", time: "t"))
        #expect(ProgressJournal.entries(in: folder.path).map(\.path) == ["a"])
    }

    @Test func aMissingCopyIsReadAgain() async throws {
        let f = try DeviceFixture(contents(6))
        let folder = try await kill(f, after: 4)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("DCIM/100APPLE/IMG_0002.HEIC"))
        let report = try await f.backup()
        #expect(report.copied == 3)
        #expect(FileManager.default.fileExists(atPath: folder.path + "/DCIM/100APPLE/IMG_0002.HEIC"))
    }

    @Test func anotherPhoneFindsFilesOfAnInterruptedBackup() async throws {
        let f = try DeviceFixture(contents(6))
        _ = try await kill(f, after: 4)
        f.deviceID = "device-B"
        let report = try await f.backup()
        #expect(report.duplicates == 4)
        #expect(report.copied == 2)
    }

    @Test func halfWrittenCopiesAreRemovedButNothingElse() async throws {
        let f = try DeviceFixture(contents(6))
        let folder = try await kill(f, after: 3).appendingPathComponent("DCIM/100APPLE")
        let partial = folder.appendingPathComponent(".IMG_0004.HEIC.\(UUID().uuidString.lowercased()).part")
        let foreign = folder.appendingPathComponent(".something.part")
        try Data("half".utf8).write(to: partial)
        try Data("keep".utf8).write(to: foreign)
        _ = try await f.backup()
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(FileManager.default.fileExists(atPath: foreign.path))
    }

    @Test func stoppingWritesTheManifestAndRemovesTheJournal() async throws {
        let f = try DeviceFixture(contents(6))
        let counter = ResumeCounter()
        let report = try await f.backup(isCancelled: { counter.value >= 3 }, progress: { index, _, _, _ in counter.value = index })
        #expect(report.cancelled)
        #expect(!FileManager.default.fileExists(atPath: journal(report.backupDirectory).path))
        #expect(BackupEngine.filesToRead(f.plan()).count == 3)
    }

    @Test func aDisconnectedDriveStopsTheRun() async throws {
        let f = try DeviceFixture(contents(6))
        let folder = f.plan().backupDirectory, device = f.device
        await #expect(throws: BackupError(.destinationGone)) {
            _ = try await BackupEngine.runStaged(f.plan(), fetch: device.fetch, progress: { index, _, _, _ in
                if index == 2 {
                    try? FileManager.default.removeItem(at: folder)
                    device.failing = ["DCIM/100APPLE/IMG_0003.HEIC"]
                }
            })
        }
    }

    @Test func folderBackupContinuesAndNoticesChangedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ppb-resume-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Phone"), destination = root.appendingPathComponent("Drive")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        for i in 1...6 { try Data("file \(i)".utf8).write(to: source.appendingPathComponent("\(i).jpg")) }
        let plan = try BackupEngine.makePlan(source: source, destination: destination)
        let copy = root.appendingPathComponent("killed")
        _ = try BackupEngine.run(plan, progress: { index, _, _, _ in
            if index == 4 { try? FileManager.default.copyItem(at: plan.backupDirectory, to: copy) }
        })
        try FileManager.default.removeItem(at: plan.backupDirectory)
        try FileManager.default.moveItem(at: copy, to: plan.backupDirectory)
        // Same size, other bytes: must not be taken for the stored file.
        try Data("FILE 2".utf8).write(to: source.appendingPathComponent("2.jpg"))

        let outcomes = Outcomes()
        let report = try BackupEngine.run(plan, progress: { _, _, file, outcome in outcomes.set(file.relativePath, outcome) })
        #expect(outcomes["1.jpg"] == .skipped)
        #expect(outcomes["2.jpg"] == .copied)
        #expect(outcomes["4.jpg"] == .skipped)
        #expect(report.copied == 3)
        #expect(report.unchanged == 3)
    }
}

private final class ResumeCounter: @unchecked Sendable {
    private let lock = NSLock(); private var stored = 0
    var value: Int { get { lock.withLock { stored } } set { lock.withLock { stored = newValue } } }
}

private final class Outcomes: @unchecked Sendable {
    private let lock = NSLock(); private var all: [String: FileOutcome] = [:]
    func set(_ path: String, _ outcome: FileOutcome) { lock.withLock { all[path] = outcome } }
    subscript(_ path: String) -> FileOutcome? { lock.withLock { all[path] } }
}

@Suite struct TimeEstimateTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let mb: Int64 = 1_000_000

    @Test func steadySpeedGivesTheRemainingTime() throws {
        var e = TimeEstimator(files: 1000, bytes: 1000 * 10 * mb, overhead: 0, start: start)
        #expect(e.remaining == nil)
        for i in 1...100 { e.add(size: 10 * mb, skipped: false, at: start + Double(i)) }
        #expect(abs(try #require(e.remaining) - 900) < 1)
        #expect(abs(try #require(e.bytesPerSecond) - 1e7) < 1e4)
    }

    @Test func aPauseDoesNotChangeTheEstimate() throws {
        var e = TimeEstimator(files: 1000, bytes: 1000 * 10 * mb, overhead: 0, start: start)
        for i in 1...100 { e.add(size: 10 * mb, skipped: false, at: start + Double(i)) }
        e.add(size: 10 * mb, skipped: false, at: start + 7300) // two hours locked
        #expect(abs(try #require(e.remaining) - 899) < 2)
    }

    @Test func skippedFilesDoNotCountAsSpeed() throws {
        var e = TimeEstimator(files: 200, bytes: 200 * 10 * mb, overhead: 0, start: start)
        for i in 1...5000 { e.add(size: 10 * mb, skipped: true, at: start + Double(i) / 1000) }
        #expect(e.remaining == nil)
        for i in 1...50 { e.add(size: 10 * mb, skipped: false, at: start + 5 + Double(i)) }
        #expect(abs(try #require(e.remaining) - 150) < 1)
    }

    @Test func speedFollowsTheLastMinutesAndEarlierRunsGiveAFirstGuess() throws {
        var e = TimeEstimator(files: 2000, bytes: 2000 * mb, overhead: 0, priorRate: 1e-6, start: start)
        #expect(abs(try #require(e.remaining) - 2000) < 1)
        for i in 1...600 { e.add(size: mb, skipped: false, at: start + Double(i)) }
        for i in 1...200 { e.add(size: mb, skipped: false, at: start + 600 + Double(i) * 2) }
        #expect(abs(try #require(e.remaining) - 2400) < 30)
    }

    @Test func rounding() {
        #expect(TimeEstimator.rounded(5) == 60)
        #expect(TimeEstimator.rounded(130) == 180)
        #expect(TimeEstimator.rounded(7300) == 7500)
    }
}
