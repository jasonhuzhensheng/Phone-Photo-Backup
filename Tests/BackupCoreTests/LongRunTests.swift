import Foundation
import Testing
@testable import BackupCore

/// A phone that keeps going away during a long backup: the cable drops while a file is read, or the
/// screen locks between files. Like `DeviceBrowser.download`, a read that loses the phone throws
/// `ConnectionLost`, and every read waits until the phone is back.
private final class UnsteadyPhone: @unchecked Sendable {
    private let lock = NSLock()
    private let phone: FakeDevice
    private var reads = 0
    private var awayUntil = ContinuousClock.now
    private(set) var drops = 0
    private(set) var locks = 0
    private(set) var waits = 0
    /// Every how many reads the cable drops and the screen locks.
    let dropEvery: Int, lockEvery: Int

    init(_ phone: FakeDevice, dropEvery: Int, lockEvery: Int) {
        self.phone = phone
        self.dropEvery = dropEvery
        self.lockEvery = lockEvery
    }

    private func goAway(_ time: Duration) { awayUntil = ContinuousClock.now + time }

    var fetch: BackupEngine.Fetch {
        { [self] file, directory in
            var waited = false
            while lock.withLock({ ContinuousClock.now < awayUntil }) {
                waited = true
                try await Task.sleep(for: .milliseconds(2))
            }
            let dropped = lock.withLock { () -> Bool in
                if waited { waits += 1 }
                reads += 1
                if reads % dropEvery == 0 { drops += 1; goAway(.milliseconds(15)); return true }
                if reads % lockEvery == 0 { locks += 1; goAway(.milliseconds(15)) }
                return false
            }
            if dropped { throw ConnectionLost() }
            return try await phone.fetch(file, directory)
        }
    }
}

@Suite struct LongRunTests {
    private func contents(_ count: Int) -> [String: Data] {
        var files: [String: Data] = [:]
        for i in 0..<count {
            files["DCIM/\(100 + i / 500)APPLE/IMG_\(10_000 + i).HEIC"] = Data("simulated photo \(i)".utf8)
        }
        return files
    }

    @Test func aLongBackupGoesOnByItselfAfterEveryDropAndLock() async throws {
        let all = contents(3000)
        let f = try DeviceFixture(all)
        let phone = UnsteadyPhone(f.device, dropEvery: 41, lockEvery: 97)
        let report = try await BackupEngine.runStaged(f.plan(), fetch: phone.fetch)
        #expect(phone.drops > 50 && phone.locks > 20 && phone.waits > 70)
        #expect(!report.cancelled)
        #expect(report.errors.isEmpty)
        #expect(report.copied == all.count)
        for (path, data) in all {
            let stored = try? Data(contentsOf: report.backupDirectory.appendingPathComponent(path))
            if stored != data { Issue.record("wrong or missing copy: \(path)") }
        }
        // Nothing is left to do, and nothing was stored twice.
        let again = try await f.backup()
        #expect(again.copied == 0 && again.errors.isEmpty && !again.cancelled)
    }

    @Test func oneBadFileOnAnUnsteadyPhoneIsTheOnlyOneMissing() async throws {
        let all = contents(600)
        let bad = "DCIM/100APPLE/IMG_10123.HEIC"
        let f = try DeviceFixture(all)
        f.device.breaking[bad] = .max
        let phone = UnsteadyPhone(f.device, dropEvery: 41, lockEvery: 97)
        let report = try await BackupEngine.runStaged(f.plan(), fetch: phone.fetch)
        #expect(!report.cancelled)
        #expect(report.copied == all.count - 1)
        #expect(report.errors.count == 1 && report.errors.first?.hasPrefix(bad) == true)
    }
}
