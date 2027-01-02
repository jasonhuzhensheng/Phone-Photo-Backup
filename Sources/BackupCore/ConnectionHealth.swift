import Foundation

/// How often a phone's USB connection dropped lately, to tell a loose cable or a bad port from
/// a single unplug.
public struct ConnectionDrops: Equatable, Sendable {
    public static let window: TimeInterval = 10 * 60
    public static let unstableCount = 3
    private var times: [Date] = []

    public init() {}

    public mutating func record(at time: Date = .now) {
        times.removeAll { time.timeIntervalSince($0) >= Self.window }
        times.append(time)
    }

    public func recent(at now: Date = .now) -> Int {
        times.count { now.timeIntervalSince($0) < Self.window }
    }

    public func isUnstable(at now: Date = .now) -> Bool { recent(at: now) >= Self.unstableCount }
}

/// The phone went away while a file was being read. Some files do that every time, whatever the
/// cable: the phone breaks the connection itself. So the file is put off, not tried again at once.
public struct ConnectionLost: LocalizedError, Equatable {
    public init() {}
    public var errorDescription: String? {
        String(localized: "The phone breaks the connection each time this file is read. Send it to the Mac with AirDrop instead.")
    }
}

/// How long to wait for a phone that is locked or gone. Normally until the user is back; but a file
/// that broke the connection is read last, and is not worth holding up the end of a backup. One
/// break may have been a pulled cable, so that gets longer.
public enum ReconnectPatience {
    public static func isOver(waited: TimeInterval, breaks: Int) -> Bool {
        switch breaks {
        case ...0: false
        case 1: waited >= 600
        default: waited >= 60
        }
    }
}

/// A share of work as a whole percentage: 100 % only when everything is done.
public func wholePercent(_ fraction: Double) -> Int {
    fraction >= 1 ? 100 : min(99, max(0, Int((fraction * 100).rounded(.down))))
}

/// Hands out items in order. An item whose reading broke the connection waits until all the
/// others are done, so it cannot hold them up, and is given up after a few tries.
public struct PatientQueue<Item> {
    public static var maxTries: Int { 3 }
    private let items: [Item]
    private var index = 0
    private var postponed: [(item: Item, tries: Int)] = []
    private var current: (item: Item, tries: Int)?

    public init(_ items: [Item]) { self.items = items }

    public mutating func next() -> Item? {
        if index < items.count {
            current = (items[index], 0)
            index += 1
        } else {
            current = postponed.isEmpty ? nil : postponed.removeFirst()
        }
        return current?.item
    }

    /// Puts the item handed out last at the very end; false once it has been tried often enough.
    public mutating func postpone() -> Bool {
        guard let current, current.tries + 1 < Self.maxTries else { return false }
        postponed.append((current.item, current.tries + 1))
        self.current = nil
        return true
    }
}

/// Decides when a phone's growing file list is complete. The system says "complete" long before
/// a large library is listed, so normally the count has to stand still for a while. After a
/// reconnect the count from before is known: once it is reached again there is nothing to wait for.
public enum FileListSettling {
    public static let quietTime: TimeInterval = 8

    public static func isSettled(count: Int, unchangedFor: TimeInterval, lastCount: Int?) -> Bool {
        guard count > 0 else { return false }
        return count == lastCount || unchangedFor >= quietTime
    }
}
