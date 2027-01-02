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

/// Decides when to stop retrying one file. A dropped connection is not the file's fault, so it
/// counts separately and far more patiently; it still has a limit, because a file that breaks the
/// connection every time must not hold up all the others.
public struct DownloadRetry: Equatable, Sendable {
    public static let maxFailures = 5
    public static let maxDrops = 12
    public private(set) var failures = 0
    public private(set) var drops = 0

    public init() {}

    /// Records a failed attempt; true when the file should be tried again.
    public mutating func shouldRetry(connectionDropped: Bool) -> Bool {
        if connectionDropped { drops += 1 } else { failures += 1 }
        return failures < Self.maxFailures && drops < Self.maxDrops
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
