import Foundation
import Testing
@testable import BackupCore

@Suite struct ConnectionHealthTests {
    let start = Date(timeIntervalSince1970: 1_000_000)

    @Test func threeDropsInTenMinutesAreUnstableAndOldOnesExpire() {
        var drops = ConnectionDrops()
        drops.record(at: start)
        drops.record(at: start + 60)
        #expect(!drops.isUnstable(at: start + 61))
        drops.record(at: start + 120)
        #expect(drops.isUnstable(at: start + 121))
        #expect(drops.recent(at: start + 601) == 2)
        #expect(!drops.isUnstable(at: start + 601))
    }

    @Test func droppedConnectionsDoNotUseUpTheRetriesOfAFile() {
        var retry = DownloadRetry()
        for _ in 0..<11 {
            let again = retry.shouldRetry(connectionDropped: true)
            #expect(again)
        }
        for _ in 0..<4 {
            let again = retry.shouldRetry(connectionDropped: false)
            #expect(again)
        }
        let again = retry.shouldRetry(connectionDropped: false)
        #expect(!again)
    }

    @Test func aFileThatAlwaysBreaksTheConnectionIsGivenUp() {
        var retry = DownloadRetry()
        var tries = 1
        while retry.shouldRetry(connectionDropped: true) { tries += 1 }
        #expect(tries == DownloadRetry.maxDrops)
    }

    @Test func knownCountSettlesAtOnceOthersWait() {
        #expect(FileListSettling.isSettled(count: 54_534, unchangedFor: 0, lastCount: 54_534))
        #expect(!FileListSettling.isSettled(count: 19_829, unchangedFor: 2, lastCount: 54_534))
        #expect(!FileListSettling.isSettled(count: 54_534, unchangedFor: 7, lastCount: nil))
        #expect(FileListSettling.isSettled(count: 54_540, unchangedFor: 8, lastCount: 54_534))
        #expect(!FileListSettling.isSettled(count: 0, unchangedFor: 60, lastCount: 0))
    }
}
