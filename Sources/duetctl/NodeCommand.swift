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
    let node = Node(config: config)
    let latest = Latest()
    node.onSnapshot = { latest.value = $0 }
    node.start()
    if let address = option("--connect") { node.addAddress(address) }
    let wantPair = CommandLine.arguments.contains("--pair")
    let wantShare = CommandLine.arguments.contains("--share")
    if let muffle = option("--muffle-together") { node.setMuffleTogether(muffle == "on") }
    let end = Date().addingTimeInterval(Double(option("--seconds") ?? "10") ?? 10)
    var paired = false, shared = false
    while Date() < end {
        Thread.sleep(forTimeInterval: 0.5)
        guard let s = latest.value else { continue }
        if wantPair, !paired, let target = s.peers.first(where: { !$0.trusted && $0.online }) {
            node.pair(with: target.id)
            paired = true
        }
        if wantShare, !shared, s.peers.contains(where: { $0.trusted && $0.online }) {
            node.setSharing(true)
            shared = true
        }
        let peers = s.peers.map { "\($0.name)[\($0.trusted ? "T" : "-")\($0.online ? "on" : "off")\($0.sharing ? " S" : "")\($0.dictating ? " D" : "")\($0.listeningToMe ? " L" : "") rtt=\($0.rttMs.map { String(format: "%.2f", $0) } ?? "-")]" }
        let pair = s.pair.map { " pair=\($0.stage) code=\($0.code ?? "-")" } ?? ""
        print(String(format: "[%@] role=%@ delay=%.1fms err=%+.3fms level=%.2f muffle=%.2f%@ peers=%@%@", name, "\(s.role)", s.delayMs, s.syncErrorMs, s.level, s.muffle,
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
