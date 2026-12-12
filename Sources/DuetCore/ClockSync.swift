import Foundation

/// Estimates how far a peer's host clock sits from ours with NTP-style ping exchanges.
/// The exchange with the smallest round trip has the least room for asymmetric queueing,
/// so the estimate follows the fastest recent exchange rather than the average.
public struct ClockSync: Sendable {
    struct Sample {
        var offset: Double
        var rtt: Double
    }

    private var samples: [Sample] = []
    private let window: Int
    /// local = remote + offsetNs
    public private(set) var offsetNs: Int64?
    public private(set) var rttNs: Int64 = 0

    public init(window: Int = 24) {
        self.window = window
    }

    /// t1 local send, t2 remote receive, t3 remote send, t4 local receive.
    public mutating func add(t1: UInt64, t2: UInt64, t3: UInt64, t4: UInt64) {
        let rtt = Double(Int64(bitPattern: t4 &- t1)) - Double(Int64(bitPattern: t3 &- t2))
        guard rtt >= 0 else { return }
        let offset = (Double(Int64(bitPattern: t1 &- t2)) + Double(Int64(bitPattern: t4 &- t3))) / 2
        samples.append(Sample(offset: offset, rtt: rtt))
        if samples.count > window { samples.removeFirst(samples.count - window) }
        let best = samples.min { $0.rtt < $1.rtt }!
        rttNs = Int64(samples.last!.rtt)
        if let current = offsetNs, abs(best.offset - Double(current)) < 2e6 {
            offsetNs = current + Int64((best.offset - Double(current)) * 0.25)
        } else {
            offsetNs = Int64(best.offset)
        }
    }

    public var bestRttNs: Int64 { Int64(samples.map(\.rtt).min() ?? 0) }
}
