import Foundation

/// Estimates how long the rest of a backup or import takes from its recent speed.
///
/// Each file costs its bytes plus a fixed overhead, so thousands of small photos and a few large
/// videos are both judged fairly. Only files that were really read count: files skipped because an
/// earlier run stored them neither raise the speed nor use up the estimate. A long silence (phone
/// locked or unplugged, Mac asleep) is not counted as working time.
public struct TimeEstimator: Sendable {
    /// Seconds of work the current speed is measured over.
    private let window: Double

    private struct Bucket { var seconds = 0.0, cost = 0.0, bytes = 0.0 }

    private let overhead: Double
    private let priorRate: Double?
    private var remainingCost: Double
    private var last: Date
    private var buckets: [Bucket] = []
    private var sum = Bucket()
    private var samples = 0

    /// `files`/`bytes`: the work still to do. `priorRate`: seconds per cost unit measured in an
    /// earlier run, used until this run has its own speed.
    public init(files: Int, bytes: Int64, overhead: Int64 = 256 << 10, priorRate: Double? = nil, window: Double = 300, start: Date = .now) {
        self.window = window
        self.overhead = Double(overhead)
        self.priorRate = priorRate.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        remainingCost = Double(bytes) + Double(files) * Double(overhead)
        last = start
    }

    /// Records processed work: one file, or `files` handled together (`size` is their total).
    /// `skipped`: nothing was read for it.
    public mutating func add(size: Int64, files: Int = 1, skipped: Bool, at now: Date = .now) {
        let elapsed = max(0, now.timeIntervalSince(last))
        last = max(last, now)
        guard !skipped else { return }
        let cost = Double(size) + overhead * Double(files)
        remainingCost = max(0, remainingCost - cost)
        // Anything far slower than expected was a pause, not work.
        let expected = rate.map { $0 * cost }
        let seconds = if let expected { elapsed > max(60, expected * 10) ? expected : elapsed }
                      else { min(elapsed, max(120, Double(size) / 2_000_000)) }
        samples += files
        if let current = buckets.last, current.seconds + seconds < 1 {
            buckets[buckets.count - 1].seconds += seconds
            buckets[buckets.count - 1].cost += cost
            buckets[buckets.count - 1].bytes += Double(size)
        } else {
            buckets.append(Bucket(seconds: seconds, cost: cost, bytes: Double(size)))
        }
        sum.seconds += seconds; sum.cost += cost; sum.bytes += Double(size)
        while let first = buckets.first, buckets.count > 1, sum.seconds - first.seconds > window {
            sum.seconds -= first.seconds; sum.cost -= first.cost; sum.bytes -= first.bytes
            buckets.removeFirst()
        }
    }

    /// Takes work that turned out not to be needed out of the estimate.
    public mutating func drop(size: Int64, at now: Date = .now) {
        remainingCost = max(0, remainingCost - Double(size) - overhead)
        last = max(last, now)
    }

    private var hasOwnSpeed: Bool { samples >= 5 && sum.seconds >= 10 && sum.cost > 0 }

    /// Seconds per cost unit measured in this run; nil until there is enough to go on.
    public var measuredRate: Double? { hasOwnSpeed ? sum.seconds / sum.cost : nil }
    private var rate: Double? { measuredRate ?? priorRate }

    /// Seconds of work left, or nil while there is no speed to go by yet.
    public var remaining: Double? {
        if remainingCost <= 0 { return 0 }
        return rate.map { $0 * remainingCost }
    }

    public var bytesPerSecond: Double? { hasOwnSpeed ? sum.bytes / sum.seconds : nil }

    /// Rounded to what an estimate can promise: 5 minutes above an hour, otherwise whole minutes.
    public static func rounded(_ seconds: Double) -> Double {
        let step = seconds >= 3600 ? 300.0 : 60.0
        return max(60, (seconds / step).rounded(.up) * step)
    }
}
