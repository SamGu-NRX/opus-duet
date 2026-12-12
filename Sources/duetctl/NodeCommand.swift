import DuetCore
import DuetDSP
import Foundation

/// Runs one headless Duet node, printing its view of the room once a second.
func runNode() {
    if let skew = option("--skew-ms").flatMap(Double.init) { duet_set_clock_skew_ns(Int64(skew * 1e6)) }
    let name = option("--name") ?? "node"
    var config = NodeConfig(name: name, port: UInt16(option("--port") ?? "47474") ?? 47474,
                            storeURL: URL(fileURLWithPath: option("--store") ?? "/tmp/duet-\(name).json"))
    config.serviceType = option("--service") ?? "_opusduet-test._udp"
    config.autoAcceptPairing = CommandLine.arguments.contains("--auto-accept")
    config.tailnetDiscovery = false
    config.engine = overrides()
    config.dropAudioFraction = Double(option("--drop") ?? "0") ?? 0
    let node = Node(config: config)
    let latest = Latest()
    node.onSnapshot = { latest.value = $0 }
    node.start()
    if let address = option("--connect") { node.addAddress(address) }
    let wantPair = CommandLine.arguments.contains("--pair")
    let wantShare = CommandLine.arguments.contains("--share")
    if let muffle = option("--muffle-together") { node.setMuffleTogether(muffle == "on") }
    if let gain = option("--gain").flatMap(Float.init) { node.setVolume(gain) }
    let end = Date().addingTimeInterval(Double(option("--seconds") ?? "10") ?? 10)
    var paired = false, shared = false
    let start = Date()
    let dictateAt = option("--dictate-at").flatMap(Double.init)
    let dictateFor = Double(option("--dictate-for") ?? "2") ?? 2
    var dictating = false
    while Date() < end {
        Thread.sleep(forTimeInterval: 0.25)
        if let at = dictateAt {
            let t = Date().timeIntervalSince(start)
            let want = t >= at && t < at + dictateFor
            if want != dictating { dictating = want; node.simulateDictation(want) }
        }
        if let at = option("--reshare-at").flatMap(Double.init), shared {
            let t = Date().timeIntervalSince(start)
            if t >= at && t < at + 0.3 { node.setSharing(false) }
            if t >= at + 1 && t < at + 1.3 { node.setSharing(true) }
        }
        guard let s = latest.value else { continue }
        if wantPair, !paired, let target = s.peers.first(where: { !$0.trusted && $0.online }) {
            node.pair(with: target.id)
            paired = true
        }
        if wantPair, let prompt = s.pair, !prompt.incoming, prompt.stage == .compareCode {
            node.respondToPair(prompt.peer, accept: true)
        }
        if wantShare, !shared, s.peers.contains(where: { $0.trusted && $0.online }) {
            node.setSharing(true)
            shared = true
        }
        let peers = s.peers.map { "\($0.name)[\($0.trusted ? "T" : "-")\($0.online ? "on" : "off")\($0.sharing ? " S" : "")\($0.dictating ? " D" : "")\($0.listeningToMe ? " L" : "") rtt=\($0.rttMs.map { String(format: "%.2f", $0) } ?? "-")]" }
        let pair = s.pair.map { " pair=\($0.stage) code=\($0.code ?? "-")" } ?? ""
        let st = node.engine.stats
        print(String(format: "[%@] t=%.2f role=%@ delay=%.1fms err=%+.3fms level=%.2f muffle=%.2f missing=%llu seeks=%llu%@ peers=%@%@", name, Date().timeIntervalSince(start), "\(s.role)", s.delayMs, s.syncErrorMs, s.level, st.muffle, st.missing_chunks, st.seeks,
                     pair, peers.joined(separator: ","), s.notice.map { " notice=\($0)" } ?? ""))
        fflush(stdout)
    }
    node.stop()
}

final class Latest: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Snapshot?
    var value: Snapshot? {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
