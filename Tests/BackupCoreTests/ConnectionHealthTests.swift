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

    @Test func aFileThatBreaksTheConnectionWaitsUntilLastAndIsGivenUp() {
        var queue = PatientQueue(["a", "bad", "c"])
        var order: [String] = []
        while let item = queue.next() {
            order.append(item)
            if item == "bad" { _ = queue.postpone() }
        }
        #expect(order == ["a", "bad", "c", "bad", "bad"])
    }

    @Test func onlyAFileThatKeepsBreakingTheConnectionIsNotWaitedForForever() {
        #expect(!ReconnectPatience.isOver(waited: 86_400, breaks: 0))
        #expect(!ReconnectPatience.isOver(waited: 599, breaks: 1))
        #expect(ReconnectPatience.isOver(waited: 600, breaks: 1))
        #expect(!ReconnectPatience.isOver(waited: 59, breaks: 2))
        #expect(ReconnectPatience.isOver(waited: 60, breaks: 2))
    }

    @Test func hundredPercentOnlyWhenDone() {
        #expect(wholePercent(158.68 / 158.71) == 99)
        #expect(wholePercent(1) == 100)
        #expect(wholePercent(0) == 0)
    }

    @Test func knownCountSettlesAtOnceOthersWait() {
        #expect(FileListSettling.isSettled(count: 54_534, unchangedFor: 0, lastCount: 54_534))
        #expect(!FileListSettling.isSettled(count: 19_829, unchangedFor: 2, lastCount: 54_534))
        #expect(!FileListSettling.isSettled(count: 54_534, unchangedFor: 7, lastCount: nil))
        #expect(FileListSettling.isSettled(count: 54_540, unchangedFor: 8, lastCount: 54_534))
        #expect(!FileListSettling.isSettled(count: 0, unchangedFor: 60, lastCount: 0))
    }
}
