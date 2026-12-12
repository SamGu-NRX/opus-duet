import CoreAudio
import CryptoKit
import DuetDSP
import Foundation
import Network
import os

public struct NodeConfig: Sendable {
    public var name: String
    public var port: UInt16
    public var storeURL: URL
    public var serviceType = "_opusduet._udp"
    public var autoAcceptPairing = false
    public var tailnetDiscovery = true
    public var engine = AudioEngine.Overrides()
    /// Test hook: fraction of outgoing audio datagrams to drop.
    public var dropAudioFraction = 0.0

    public init(name: String, port: UInt16 = 47474, storeURL: URL = Store.defaultURL) {
        self.name = name
        self.port = port
        self.storeURL = storeURL
    }
}

public enum Role: Equatable, Sendable {
    case idle
    case waitingForListeners
    case hosting(listeners: Int)
    case listening(PeerID)
    case muffling

    var listeningTo: PeerID? {
        if case let .listening(host) = self { return host }
        return nil
    }
}

public struct PeerSnapshot: Identifiable, Equatable, Sendable {
    public var id: PeerID
    public var name: String
    public var trusted: Bool
    public var online: Bool
    public var sharing: Bool
    public var dictating: Bool
    public var listeningToMe: Bool
    public var rttMs: Double?
    public var route: String

    public init(id: PeerID, name: String, trusted: Bool, online: Bool, sharing: Bool, dictating: Bool, listeningToMe: Bool, rttMs: Double?, route: String) {
        self.id = id
        self.name = name
        self.trusted = trusted
        self.online = online
        self.sharing = sharing
        self.dictating = dictating
        self.listeningToMe = listeningToMe
        self.rttMs = rttMs
        self.route = route
    }
}

public struct PairPrompt: Equatable, Sendable {
    public enum Stage: Equatable, Sendable { case waitingForReply, compareCode, done, declined }
    public var peer: PeerID
    public var name: String
    public var code: String?
    public var incoming: Bool
    public var stage: Stage

    public init(peer: PeerID, name: String, code: String?, incoming: Bool, stage: Stage) {
        self.peer = peer
        self.name = name
        self.code = code
        self.incoming = incoming
        self.stage = stage
    }
}

public struct Snapshot: Equatable, Sendable {
    public var name = ""
    public var sharing = false
    public var listenAlong = true
    public var muffleTogether = true
    public var selfDictating = false
    public var role = Role.idle
    public var peers: [PeerSnapshot] = []
    public var pair: PairPrompt?
    public var delayMs = 0.0
    public var syncErrorMs = 0.0
    public var level: Float = 0
    public var muffle: Float = 0
    public var outputName = ""
    public var nudgeMs = 0.0
    public var volume: Float = 1
    public var notice: String?
    /// Why this Mac can't tap its own audio right now (sharing and muffle both need it).
    public var captureBlocked: String?
    public init() {}
}

/// One Mac in the room. Every piece of mutable state lives on `queue`; the network, the timers, the
/// dictation monitor and the UI all hop onto it, so nothing here needs a lock except the list the
/// audio sender thread reads.
public final class Node: @unchecked Sendable {
    final class Peer {
        let id: PeerID
        var name: String
        var key: SymmetricKey?
        var conn: NWConnection?
        var lastHeard: UInt64 = 0
        var state = PeerState()
        var clock = ClockSync()
        var lateSeen: UInt32 = 0
        var lastControlMicros: UInt64 = 0
        var route = ""

        init(id: PeerID, name: String) {
            self.id = id
            self.name = name
        }

        func online(_ now: UInt64) -> Bool { lastHeard > 0 && now &- lastHeard < 6_000_000_000 }
    }

    struct SendTarget {
        var conn: NWConnection
        var key: SymmetricKey
    }

    struct StreamHeader {
        var base: UInt32 = 0
        var delayNs: UInt32 = 0
    }

    public let config: NodeConfig
    public let engine: AudioEngine
    let store: Store
    let me: PeerID
    let queue = DispatchQueue(label: "duet.node", qos: .userInteractive)
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connections: [String: NWConnection] = [:]
    private var peers: [PeerID: Peer] = [:]
    private var timer: DispatchSourceTimer?
    private var ticks: UInt64 = 0
    private var dictation: DictationMonitor?

    private var sharing = false
    private var shareClaim: UInt32 = 0
    private var shareBase = UInt32.random(in: 1...UInt32.max)
    private var role = Role.idle
    private var roleSince: UInt64 = 0
    private var delayNs: Int64 = 0
    private var extraMarginNs: Int64 = 0
    private var lastMarginBump: UInt64 = 0
    private var selfDictating = false
    private var dictationReplaying = false
    private var muffleTarget: Float = 0
    private var notice: String?
    private var noticeUntil: UInt64 = 0
    private var captureBlocked: String?

    private var listenStreamID: UInt32 = 0
    private var retiredStreams: [UInt32] = []
    private var listenGeneration: UInt32 = 0
    private var listenDelayNs: Int64 = 0
    private var lateChunks: UInt32 = 0

    struct IncomingPair {
        var peer: PeerID
        var key: Curve25519.KeyAgreement.PrivateKey
        var commitment: Data
        var shared: SymmetricKey?
    }

    struct OutgoingPair {
        var peer: PeerID
        var key: Curve25519.KeyAgreement.PrivateKey
        var shared: SymmetricKey?
        var theyConfirmed = false
        var iApproved = false
    }

    private var outgoingPair: OutgoingPair?
    private var incomingPair: IncomingPair?
    private var pairPrompt: PairPrompt?
    private var pairPromptUntil: UInt64 = 0

    private let sendTargets = OSAllocatedUnfairLock<[SendTarget]>(initialState: [])
    private let streamHeader = OSAllocatedUnfairLock(initialState: StreamHeader())
    private var senderThread: Thread?

    private var lastSnapshot: Snapshot?
    public var onSnapshot: (@Sendable (Snapshot) -> Void)?

    public init(config: NodeConfig) {
        self.config = config
        store = Store(url: config.storeURL)
        me = store.state.id
        engine = AudioEngine(overrides: config.engine)
    }

    // MARK: lifecycle

    public func start() {
        queue.async { [self] in
            engine.setGain(store.state.volume)
            applyNudge()
            engine.onDeviceChange = { [weak self] in
                self?.queue.async { self?.applyNudge(); self?.evaluate() }
            }
            engine.announceDevice()
            startNetwork()
            startSender()
            dictation = DictationMonitor { [weak self] activity in
                self?.queue.async {
                    self?.dictationReplaying = activity.replaying
                    self?.setSelfDictating(activity.dictating)
                    self?.evaluate()
                }
            }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
            evaluate()
        }
    }

    /// Tells friends this Mac stopped sharing and releases the hardware, waiting at most a second.
    public func stop() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            sharing = false
            for peer in peers.values where peer.key != nil { send(.state(currentState()), to: peer) }
            timer?.cancel()
            apply(role: .idle)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
        engine.drain(timeout: 1)
    }

    // MARK: UI commands

    public func setSharing(_ on: Bool) {
        queue.async { [self] in
            guard on != sharing else { return }
            sharing = on
            if on {
                shareClaim = (peers.values.map(\.state.shareClaim).max() ?? 0) &+ 1
                shareBase = UInt32.random(in: 1...UInt32.max)
                extraMarginNs = 0
            }
            broadcastState()
            evaluate()
        }
    }

    public func setListenAlong(_ on: Bool) {
        queue.async { [self] in
            store.update { $0.listenAlong = on }
            broadcastState()
            evaluate()
        }
    }

    public func setMuffleTogether(_ on: Bool) {
        queue.async { [self] in
            store.update { $0.muffleTogether = on }
            broadcastState()
            evaluate()
        }
    }

    public func setCaptureBlocked(_ reason: String?) {
        queue.async { [self] in
            captureBlocked = reason
            evaluate()
        }
    }

    public func setVolume(_ v: Float) {
        queue.async { [self] in
            store.update { $0.volume = v }
            engine.setGain(v)
            publish()
        }
    }

    public func setNudge(ms: Double) {
        queue.async { [self] in
            let uid = engine.deviceUID
            store.update { $0.nudgeMsByDevice[uid] = ms }
            applyNudge()
            broadcastState()
            evaluate()
        }
    }

    public func pair(with id: PeerID) {
        queue.async { [self] in
            guard let peer = peers[id] else { return }
            let key = Pairing.newKeyPair()
            outgoingPair = OutgoingPair(peer: id, key: key)
            pairPrompt = PairPrompt(peer: id, name: peer.name, code: nil, incoming: false, stage: .waitingForReply)
            pairPromptUntil = duet_now_ns() + 90_000_000_000
            send(.pairRequest(name: config.name, commitment: Pairing.commitment(key.publicKey.rawRepresentation)), to: peer)
            publish()
        }
    }

    public func respondToPair(_ id: PeerID, accept: Bool) {
        queue.async { [self] in
            if let out = outgoingPair, out.peer == id {
                // The initiator also confirms the code it sees before trusting.
                guard accept, out.shared != nil else { return dismissPairNow() }
                outgoingPair?.iApproved = true
                pairPrompt?.stage = .waitingForReply
                finishOutgoingPairIfReady()
                return
            }
            guard let incoming = incomingPair, incoming.peer == id, let peer = peers[incoming.peer] else { return }
            incomingPair = nil
            if accept, let shared = incoming.shared {
                trust(peer, key: shared)
                let proof = Pairing.proof(shared)
                for delay in [0, 150, 400] {
                    queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in self?.send(.pairConfirm(proof: proof), to: peer) }
                }
                pairPrompt?.stage = .done
                pairPromptUntil = duet_now_ns() + 2_000_000_000
                broadcastState()
            } else {
                send(.pairDecline, to: peer)
                pairPrompt = nil
            }
            evaluate()
        }
    }

    public func dismissPair() {
        queue.async { [self] in dismissPairNow() }
    }

    private func dismissPairNow() {
        if let out = outgoingPair, let peer = peers[out.peer] { send(.pairDecline, to: peer) }
        if let incoming = incomingPair, let peer = peers[incoming.peer] { send(.pairDecline, to: peer) }
        outgoingPair = nil
        incomingPair = nil
        pairPrompt = nil
        publish()
    }

    private func finishOutgoingPairIfReady() {
        guard let out = outgoingPair, out.theyConfirmed, out.iApproved || config.autoAcceptPairing,
              let shared = out.shared, let peer = peers[out.peer] else {
            publish()
            return
        }
        outgoingPair = nil
        trust(peer, key: shared)
        pairPrompt?.stage = .done
        pairPromptUntil = duet_now_ns() + 2_000_000_000
        broadcastState()
        evaluate()
    }

    public func forget(_ id: PeerID) {
        queue.async { [self] in
            if let peer = peers[id] {
                send(.unpair, to: peer)
                peer.key = nil
                peer.state = PeerState()
                peer.lastControlMicros = 0
            }
            store.update { $0.friends[id.raw] = nil }
            evaluate()
        }
    }

    public func addAddress(_ host: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        queue.async { [self] in
            if !store.state.manualAddresses.contains(trimmed) { store.update { $0.manualAddresses.append(trimmed) } }
            connect(hostPort(trimmed))
        }
    }

    // MARK: network

    private var parameters: NWParameters {
        let p = NWParameters.udp
        p.includePeerToPeer = true
        p.serviceClass = .interactiveVoice
        return p
    }

    private func startNetwork() {
        let params = parameters
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: config.port) ?? .any)
            var txt = NWTXTRecord()
            txt["id"] = String(me.raw, radix: 16)
            l.service = NWListener.Service(name: config.name, type: config.serviceType, domain: nil, txtRecord: txt)
            l.newConnectionHandler = { [weak self] conn in self?.adopt(conn) }
            l.stateUpdateHandler = { [weak self] state in
                if case let .failed(error) = state { self?.flash("Network listener failed: \(error)") }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            flash("Couldn't open port \(config.port): \(error)")
        }

        let b = NWBrowser(for: .bonjourWithTXTRecord(type: config.serviceType, domain: nil), using: parameters)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            for result in results {
                if case let .bonjour(txt) = result.metadata, txt["id"] == String(me.raw, radix: 16) { continue }
                connect(result.endpoint)
            }
        }
        b.start(queue: queue)
        browser = b

        for address in store.state.manualAddresses { connect(hostPort(address)) }
        for friend in store.state.friends.values { if let a = friend.lastAddress { connect(hostPort(a)) } }
    }

    private func hostPort(_ address: String) -> NWEndpoint {
        let parts = address.split(separator: ":")
        if parts.count == 2, let port = UInt16(parts[1]) {
            return .hostPort(host: NWEndpoint.Host(String(parts[0])), port: NWEndpoint.Port(rawValue: port)!)
        }
        return .hostPort(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: config.port)!)
    }

    private func connect(_ endpoint: NWEndpoint) {
        let key = "\(endpoint)"
        if let existing = connections[key] {
            switch existing.state {
            case .failed, .cancelled: break
            default: return
            }
        }
        let conn = NWConnection(to: endpoint, using: parameters)
        connections[key] = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                sendRaw(.hello(name: config.name, reply: false), on: conn, key: nil)
            case .failed, .cancelled:
                if connections[key] === conn { connections[key] = nil }
            default:
                break
            }
        }
        conn.start(queue: queue)
        receive(on: conn)
    }

    private func adopt(_ conn: NWConnection) {
        let key = "in:\(conn.endpoint)"
        connections[key]?.cancel()
        connections[key] = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            if case .failed = state, connections[key] === conn { connections[key] = nil }
        }
        conn.start(queue: queue)
        receive(on: conn)
    }

    private func receive(on conn: NWConnection) {
        conn.receiveMessage { [weak self, weak conn] data, _, _, error in
            guard let self, let conn else { return }
            if let data, !data.isEmpty { handle(data, from: conn) }
            if error == nil { receive(on: conn) }
        }
    }

    private func sendRaw(_ message: Message, on conn: NWConnection, key: SymmetricKey?) {
        conn.send(content: Wire.encode(message, from: me, key: key), completion: .idempotent)
    }

    private func send(_ message: Message, to peer: Peer) {
        guard let conn = peer.conn else { return }
        if message.needsKey && peer.key == nil { return }
        sendRaw(message, on: conn, key: peer.key)
    }

    // MARK: messages

    private func handle(_ data: Data, from conn: NWConnection) {
        guard let (sender, type) = try? Wire.peek(data), sender != me else { return }
        let now = duet_now_ns()
        let known = peers[sender]
        let key = known?.key ?? store.key(for: sender)
        guard let decoded = try? Wire.decode(data, key: key) else { return }
        let message = decoded.message

        let peer: Peer
        if let known {
            peer = known
        } else {
            let strangers = peers.values.filter { $0.key == nil }.count
            if key == nil, strangers >= 24 { return }
            peer = Peer(id: sender, name: store.state.friends[sender.raw]?.name ?? "Mac")
            peer.key = key
            peers[sender] = peer
        }

        // A friend's liveness, address and state come only from messages signed with the pair key,
        // and each signed message must be newer than the last one, so captured datagrams can't be replayed.
        let authenticated = decoded.sentMicros != nil
        if peer.key != nil {
            guard authenticated, let sent = decoded.sentMicros else {
                if case let .hello(_, reply) = message, !reply {
                    sendRaw(.hello(name: config.name, reply: true), on: conn, key: nil)
                    sendRaw(.state(currentState()), on: conn, key: peer.key)
                }
                return
            }
            let wall = Wire.nowMicros()
            guard sent + 120_000_000 > wall, sent < wall + 120_000_000 else { return }
            if case .audio = message {
                guard sent + 3_000_000 > peer.lastControlMicros else { return }
            } else {
                guard sent > peer.lastControlMicros else { return }
                peer.lastControlMicros = sent
            }
        }
        let isAudio: Bool = if case .audio = message { true } else { false }
        if peer.conn !== conn, peer.key == nil || (authenticated && !isAudio) {
            peer.conn = conn
            peer.route = Self.routeName(conn)
            if peer.key != nil, case let .hostPort(host, _) = conn.endpoint,
               let address = "\(host)".split(separator: "%").first.map(String.init),
               store.state.friends[sender.raw]?.lastAddress != address {
                store.update { $0.friends[sender.raw]?.lastAddress = address }
            }
        }
        let wasOnline = peer.online(now)
        peer.lastHeard = now

        switch message {
        case let .audio(packet):
            receiveAudio(packet, from: peer)
        case let .ping(t1):
            send(.pong(t1: t1, t2: now, t3: duet_now_ns()), to: peer)
        case let .pong(t1, t2, t3):
            peer.clock.add(t1: t1, t2: t2, t3: t3, t4: now)
            if case let .listening(host) = role, host == peer.id { applyListenTiming(peer) }
        case let .state(state):
            let changed = state != peer.state
            peer.state = state
            if changed || !wasOnline { evaluate() }
        case let .hello(name, reply):
            peer.name = name
            if !reply { sendRaw(.hello(name: config.name, reply: true), on: conn, key: nil) }
            publish()
        case let .pairRequest(name, commitment):
            peer.name = name
            handlePairRequest(from: peer, commitment: commitment)
        case let .pairChallenge(name, publicKey):
            peer.name = name
            handlePairChallenge(from: peer, publicKey: publicKey)
        case let .pairReveal(publicKey):
            handlePairReveal(from: peer, publicKey: publicKey)
        case let .pairConfirm(proof):
            guard var out = outgoingPair, out.peer == peer.id, let shared = out.shared, proof == Pairing.proof(shared) else { return }
            out.theyConfirmed = true
            outgoingPair = out
            finishOutgoingPairIfReady()
        case .pairDecline:
            if outgoingPair?.peer == peer.id {
                outgoingPair = nil
                pairPrompt?.stage = .declined
                pairPromptUntil = now + 3_000_000_000
            }
            if incomingPair?.peer == peer.id {
                incomingPair = nil
                pairPrompt = nil
            }
            publish()
        case .unpair:
            peer.key = nil
            peer.state = PeerState()
            store.update { $0.friends[peer.id.raw] = nil }
            evaluate()
        }
    }

    private func handlePairRequest(from peer: Peer, commitment: Data) {
        guard peer.key == nil else { return } // a friend must be forgotten before pairing again
        if let out = outgoingPair, out.peer == peer.id {
            // Both pressed Pair at once: the lower id answers, the higher id keeps its request.
            if me.raw > peer.id.raw { return }
            outgoingPair = nil
        }
        if let existing = incomingPair, existing.peer == peer.id, existing.commitment == commitment { return }
        let mine = Pairing.newKeyPair()
        incomingPair = IncomingPair(peer: peer.id, key: mine, commitment: commitment)
        pairPrompt = PairPrompt(peer: peer.id, name: peer.name, code: nil, incoming: true, stage: .waitingForReply)
        pairPromptUntil = duet_now_ns() + 90_000_000_000
        send(.pairChallenge(name: config.name, publicKey: mine.publicKey.rawRepresentation), to: peer)
        publish()
    }

    private func handlePairChallenge(from peer: Peer, publicKey: Data) {
        guard let out = outgoingPair, out.peer == peer.id, out.shared == nil,
              let shared = try? Pairing.sharedKey(mine: out.key, theirs: publicKey, ids: (me, peer.id)) else { return }
        outgoingPair?.shared = shared
        pairPrompt = PairPrompt(peer: peer.id, name: peer.name, code: Pairing.code(shared), incoming: false, stage: .compareCode)
        send(.pairReveal(publicKey: out.key.publicKey.rawRepresentation), to: peer)
        publish()
    }

    private func handlePairReveal(from peer: Peer, publicKey: Data) {
        guard var incoming = incomingPair, incoming.peer == peer.id, incoming.shared == nil,
              Pairing.commitment(publicKey) == incoming.commitment,
              let shared = try? Pairing.sharedKey(mine: incoming.key, theirs: publicKey, ids: (me, peer.id)) else { return }
        incoming.shared = shared
        incomingPair = incoming
        pairPrompt = PairPrompt(peer: peer.id, name: peer.name, code: Pairing.code(shared), incoming: true, stage: .compareCode)
        if config.autoAcceptPairing {
            queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in self?.respondToPair(peer.id, accept: true) }
        }
        publish()
    }

    private func trust(_ peer: Peer, key: SymmetricKey) {
        peer.key = key
        let keyData = key.withUnsafeBytes { Data($0) }
        var address: String?
        if case let .hostPort(host, _) = peer.conn?.endpoint { address = "\(host)".split(separator: "%").first.map(String.init) }
        store.update { $0.friends[peer.id.raw] = StoredState.Friend(name: peer.name, key: keyData, lastAddress: address) }
    }

    static func routeName(_ conn: NWConnection) -> String {
        if case let .hostPort(host, _) = conn.endpoint {
            let text = "\(host)"
            if text.hasPrefix("100.") || text.hasPrefix("fd7a:115c:a1e0") { return "Tailnet" }
            if text.contains("%awdl") { return "Peer-to-peer Wi-Fi" }
        }
        if let iface = conn.currentPath?.availableInterfaces.first {
            if iface.name.hasPrefix("awdl") { return "Peer-to-peer Wi-Fi" }
            if iface.name.hasPrefix("utun") { return "Tailnet" }
            if iface.type == .loopback { return "This Mac" }
        }
        return "Local network"
    }

    // MARK: audio in

    private func receiveAudio(_ packet: AudioPacket, from peer: Peer) {
        guard case let .listening(host) = role, host == peer.id, peer.key != nil else { return }
        if packet.streamID != listenStreamID {
            if retiredStreams.contains(packet.streamID) { return }
            if listenStreamID != 0 { retiredStreams = Array((retiredStreams + [listenStreamID]).suffix(8)) }
            listenStreamID = packet.streamID
            listenGeneration &+= 1
            engine.beginNetworkStream(generation: listenGeneration, rate: Double(packet.sampleRate))
        }
        if Int64(packet.delayNs) != listenDelayNs {
            listenDelayNs = Int64(packet.delayNs)
            applyListenTiming(peer)
        }
        let readFrame = engine.stats.read_frame
        // Over a second behind the read head, a chunk's ring slot may already hold live audio.
        if readFrame > 0, Int64(packet.chunk.index) * Int64(DUET_CHUNK_FRAMES) + Int64(packet.sampleRate) < readFrame { return }
        for chunk in [packet.previous, packet.chunk].compactMap({ $0 }) where !engine.hasNetworkChunk(chunk.index) {
            let wrote: Bool
            if let pcm = chunk.pcm {
                wrote = pcm.withUnsafeBytes { engine.writeNetworkChunk(index: chunk.index, hostNs: chunk.hostNs, pcm: $0.bindMemory(to: Int16.self).baseAddress) }
            } else {
                wrote = engine.writeNetworkChunk(index: chunk.index, hostNs: chunk.hostNs, pcm: nil)
            }
            if wrote, Int64(chunk.index + 1) * Int64(DUET_CHUNK_FRAMES) <= readFrame, readFrame > 0 { lateChunks &+= 1 }
        }
    }

    private func applyListenTiming(_ host: Peer) {
        guard let offset = host.clock.offsetNs else { return }
        engine.setTiming(offsetNs: offset, delayNs: listenDelayNs)
        engine.setActive(true)
    }

    // MARK: audio out

    /// One sender thread for the life of the node: the capture outbox has exactly one consumer.
    private func startSender() {
        guard senderThread == nil else { return }
        let thread = Thread { [weak self] in self?.senderLoop() }
        thread.name = "duet.sender"
        thread.qualityOfService = .userInteractive
        senderThread = thread
        thread.start()
    }


    private func senderLoop() {
        var chunk = duet_chunk()
        var previous: AudioChunk?
        var previousStream: UInt32 = 0
        while true {
            guard engine.nextOutgoing(&chunk, timeoutMs: 500) else { continue }
            let header = streamHeader.withLock { $0 }
            let targets = sendTargets.withLock { $0 }
            let streamID = header.base &+ chunk.epoch
            let silent = duet_chunk_is_silent(&chunk)
            let pcm = silent ? nil : withUnsafeBytes(of: &chunk.pcm) { Data($0) }
            let current = AudioChunk(index: chunk.chunk_index, hostNs: chunk.host_ns, pcm: pcm)
            if streamID != previousStream || previous.map({ $0.index + 1 != current.index }) ?? false { previous = nil }
            previousStream = streamID
            defer { previous = current }
            guard !targets.isEmpty else { continue }
            let packet = AudioPacket(streamID: streamID, delayNs: header.delayNs, sampleRate: chunk.rate, chunk: current, previous: previous)
            for target in targets {
                if config.dropAudioFraction > 0, Double.random(in: 0..<1) < config.dropAudioFraction { continue }
                target.conn.send(content: Wire.encode(.audio(packet), from: me, key: target.key), completion: .idempotent)
            }
        }
    }

    // MARK: room logic

    /// Stands in for the dictation monitor in tests and demos.
    public func simulateDictation(_ on: Bool) {
        queue.async { [self] in setSelfDictating(on) }
    }

    private func setSelfDictating(_ on: Bool) {
        guard on != selfDictating else { return }
        selfDictating = on
        broadcastState(burst: true)
        evaluate()
    }

    private func currentState() -> PeerState {
        var s = PeerState()
        s.sharing = sharing
        s.shareClaim = shareClaim
        s.streamID = shareBase
        if case let .listening(host) = role { s.listeningTo = host.raw }
        s.dictating = selfDictating && store.state.muffleTogether
        s.muffleTogether = store.state.muffleTogether
        s.leadNs = UInt32(clamping: engine.requiredLeadNs)
        s.lateChunks = lateChunks
        s.outputName = engine.deviceName
        return s
    }

    /// A change in who dictates must reach everyone at once, so it goes out three times quickly.
    private func broadcastState(burst: Bool = false) {
        let state = currentState()
        let trusted = peers.values.filter { $0.key != nil }
        for peer in trusted { send(.state(state), to: peer) }
        if burst {
            for delay in [30, 120] {
                queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                    guard let self else { return }
                    let s = currentState()
                    for peer in peers.values where peer.key != nil { send(.state(s), to: peer) }
                }
            }
        }
    }

    private var outputIsSpeaker: Bool {
        if engine.deviceDataSource == 0x6864_706E { return false } // 'hdpn', the headphone jack
        let name = engine.deviceName.lowercased()
        return !["airpods", "headphone", "beats", "buds", "wh-1000", "bose qc", "earphone"].contains { name.contains($0) }
    }

    private func evaluate() {
        let now = duet_now_ns()
        let friends = peers.values.filter { $0.key != nil && $0.online(now) }

        if sharing, let rival = friends.first(where: { $0.state.sharing && ($0.state.shareClaim, $0.id.raw) > (shareClaim, me.raw) }) {
            sharing = false
            flash("\(rival.name) started sharing")
        }

        var next: Role
        if sharing {
            let listeners = friends.filter { $0.state.listeningTo == me.raw }
            next = listeners.isEmpty ? .waitingForListeners : .hosting(listeners: listeners.count)
        } else if store.state.listenAlong, let host = friends.filter({ $0.state.sharing }).max(by: { ($0.state.shareClaim, $0.id.raw) < ($1.state.shareClaim, $1.id.raw) }) {
            next = .listening(host.id)
        } else {
            next = .idle
        }

        let othersDictating = friends.contains { $0.state.dictating }
        muffleTarget = store.state.muffleTogether && othersDictating && outputIsSpeaker ? 1 : 0
        if next == .idle || next == .waitingForListeners {
            let releasing = role == .muffling && engine.stats.muffle > 0.01
            if muffleTarget > 0 || releasing { next = .muffling }
        }
        if captureBlocked != nil {
            if case .hosting = next { next = .waitingForListeners }
            if next == .muffling { next = .idle }
        }

        if next != role {
            let hardwareChanges = Self.hardwareShape(next) != Self.hardwareShape(role)
            if hardwareChanges { apply(role: next) }
            let announce = role.listeningTo != next.listeningTo
            if hardwareChanges { roleSince = now }
            role = next
            if announce { broadcastState() }
        }
        if case .hosting = role { updateHosting(friends) }
        if role == .muffling { engine.setTiming(offsetNs: 0, delayNs: engine.requiredLeadNs + 45_000_000) }
        if role == .muffling || { if case .hosting = role { return true } else { return false } }() {
            engine.setCapture(true, excluding: dictation?.dictationProcesses() ?? [])
        }
        // While this Mac shares and its own SuperWhisper muffles, SuperWhisper already replays the
        // music here live; Duet's delayed copy would play as an echo, so it steps aside locally.
        let hosting: Bool = if case .hosting = role { true } else { false }
        engine.setGain(hosting && selfDictating && dictationReplaying ? 0 : store.state.volume)
        engine.setMuffle(muffleTarget)
        publish()
    }

    /// Roles that need the same hardware setup; moving between them must not restart anything.
    private static func hardwareShape(_ role: Role) -> String {
        switch role {
        case .idle, .waitingForListeners: "off"
        case .hosting: "host"
        case let .listening(host): "listen-\(host)"
        case .muffling: "muffle"
        }
    }

    private func apply(role next: Role) {
        NSLog("Duet: role \(Self.hardwareShape(role)) -> \(Self.hardwareShape(next))")
        let exclusions = dictation?.dictationProcesses() ?? []
        switch next {
        case .idle, .waitingForListeners:
            engine.setActive(false)
            engine.setOutbox(false)
            engine.setCapture(false)
            engine.setOutput(false)
            sendTargets.withLock { $0 = [] }
        case .hosting:
            engine.setFeed(.local)
            engine.setOutput(true)
            engine.setCapture(true, excluding: exclusions)
            engine.setOutbox(true)
            delayNs = 0
            engine.setActive(true)
            startSender()
        case let .listening(host):
            sendTargets.withLock { $0 = [] }
            engine.setOutbox(false)
            engine.setCapture(false)
            engine.setActive(false)
            engine.setFeed(.network)
            engine.setOutput(true)
            listenStreamID = 0
            listenDelayNs = 0
            if let peer = peers[host], peer.clock.offsetNs != nil {
                send(.ping(t1: duet_now_ns()), to: peer)
            }
        case .muffling:
            sendTargets.withLock { $0 = [] }
            engine.setOutbox(false)
            engine.setFeed(.local)
            engine.setOutput(true)
            engine.setCapture(true, excluding: exclusions)
            engine.setActive(true)
        }
    }

    /// Picks the shared playout delay: the slowest participant's output lead, plus capture time,
    /// plus a network margin that grows when a listener reports chunks arriving too late.
    private func updateHosting(_ friends: [Peer]) {
        // The delay depends on this Mac's output lead, which is only known once the output runs.
        guard engine.current.outputRunning else { return }
        let now = duet_now_ns()
        let listeners = friends.filter { $0.state.listeningTo == me.raw }
        for l in listeners where l.state.lateChunks > l.lateSeen {
            if l.state.lateChunks - l.lateSeen > 2, now &- lastMarginBump > 3_000_000_000 {
                extraMarginNs = min(extraMarginNs + 30_000_000, 300_000_000)
                lastMarginBump = now
            }
            l.lateSeen = l.state.lateChunks
        }
        let lead = ([engine.requiredLeadNs] + listeners.map { Int64($0.state.leadNs) }).max() ?? 0
        let rtt = listeners.map { $0.clock.bestRttNs }.max() ?? 0
        let margin = max(40_000_000, rtt * 3 / 2 + 20_000_000) + extraMarginNs
        let wanted = lead + 45_000_000 + margin
        if delayNs == 0 || wanted > delayNs + 4_000_000 || wanted < delayNs - 25_000_000 {
            delayNs = wanted
            engine.setTiming(offsetNs: 0, delayNs: delayNs)
        }
        streamHeader.withLock { $0 = StreamHeader(base: shareBase, delayNs: UInt32(clamping: delayNs)) }
        let targets = listeners.compactMap { p in p.conn.flatMap { c in p.key.map { SendTarget(conn: c, key: $0) } } }
        sendTargets.withLock { $0 = targets }
    }

    private func tick() {
        ticks &+= 1
        let now = duet_now_ns()
        if pairPrompt != nil, now > pairPromptUntil {
            pairPrompt = nil
            outgoingPair = nil
            incomingPair = nil
        }
        if notice != nil, now > noticeUntil { notice = nil }
        for peer in peers.values where !peer.online(now) {
            if peer.state != PeerState() { peer.state = PeerState() }
            if peer.key == nil, now &- peer.lastHeard > 30_000_000_000, incomingPair?.peer != peer.id, outgoingPair?.peer != peer.id {
                peers[peer.id] = nil
            }
        }

        let session: Set<PeerID> = {
            switch role {
            case let .listening(host): return [host]
            case .hosting: return Set(peers.values.filter { $0.state.listeningTo == me.raw }.map(\.id))
            default: return []
            }
        }()
        for peer in peers.values where peer.key != nil && peer.conn != nil {
            let fast = session.contains(peer.id)
            if fast ? ticks % 3 == 0 : ticks % 10 == 0 { send(.ping(t1: duet_now_ns()), to: peer) }
        }
        if ticks % 10 == 0 {
            let state = currentState()
            for peer in peers.values where peer.key != nil { send(.state(state), to: peer) }
            for (_, conn) in connections where ticks % 30 == 0 {
                sendRaw(.hello(name: config.name, reply: false), on: conn, key: nil)
            }
            evaluate()
        } else if role == .muffling || muffleTarget > 0 || (delayNs == 0 && { if case .hosting = role { return true } else { return false } }()) {
            evaluate()
        } else {
            publish()
        }
        if ticks % 200 == 5, config.tailnetDiscovery { discoverTailnet() }
        if ticks % 100 == 50 {
            for address in store.state.manualAddresses { connect(hostPort(address)) }
            for friend in store.state.friends.values { if let a = friend.lastAddress { connect(hostPort(a)) } }
        }
    }

    private func applyNudge() {
        engine.setNudge(Int64((store.state.nudgeMsByDevice[engine.deviceUID] ?? 0) * 1e6))
    }

    private func flash(_ text: String) {
        notice = text
        noticeUntil = duet_now_ns() + 4_000_000_000
        publish()
    }

    // MARK: tailnet

    /// Tailscale doesn't carry Bonjour, so ask the local tailscale CLI for online Macs and say hello.
    private func discoverTailnet() {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = ["status", "--json"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let peerMap = json["Peer"] as? [String: [String: Any]] else { return }
            let ips = peerMap.values.compactMap { p -> String? in
                guard (p["Online"] as? Bool) == true, (p["OS"] as? String) == "macOS" else { return nil }
                return (p["TailscaleIPs"] as? [String])?.first { $0.contains(".") }
            }
            self?.queue.async {
                guard let self else { return }
                for ip in ips { self.connect(self.hostPort(ip)) }
            }
        }
    }

    // MARK: snapshot

    private func publish() {
        let now = duet_now_ns()
        let stats = engine.stats
        var s = Snapshot()
        s.name = config.name
        s.sharing = sharing
        s.listenAlong = store.state.listenAlong
        s.muffleTogether = store.state.muffleTogether
        s.selfDictating = selfDictating
        s.role = role
        s.pair = pairPrompt
        s.outputName = engine.deviceName
        s.nudgeMs = store.state.nudgeMsByDevice[engine.deviceUID] ?? 0
        s.volume = store.state.volume
        s.notice = notice
        let hw = engine.current
        if role == .muffling || { if case .hosting = role { return true } else { return false } }(),
           hw.outputRunning, !hw.captureRunning, now &- roleSince > 2_500_000_000 {
            s.notice = "Duet can’t hear this Mac. Turn Duet on in System Settings › Privacy & Security › Screen & System Audio Recording."
        }
        if engine.stalledSeconds > 3 {
            s.notice = "macOS audio isn’t responding. Restarting the Mac, or running “sudo killall coreaudiod”, fixes it."
        }
        s.captureBlocked = captureBlocked
        s.level = stats.locked ? stats.level : 0
        s.muffle = stats.muffle
        s.syncErrorMs = Double(stats.sync_error_ns) / 1e6
        switch role {
        case .hosting: s.delayMs = Double(delayNs) / 1e6
        case .listening: s.delayMs = Double(listenDelayNs) / 1e6
        default: s.delayMs = 0
        }
        s.peers = peers.values
            .filter { $0.key != nil || $0.online(now) }
            .map { p in
                PeerSnapshot(id: p.id, name: p.name, trusted: p.key != nil, online: p.online(now), sharing: p.state.sharing && p.online(now),
                             dictating: p.state.dictating && p.online(now), listeningToMe: p.state.listeningTo == me.raw && p.online(now),
                             rttMs: p.clock.offsetNs == nil ? nil : Double(p.clock.bestRttNs) / 1e6, route: p.route)
            }
            .sorted { ($0.trusted ? 0 : 1, $0.name) < ($1.trusted ? 0 : 1, $1.name) }
        guard s != lastSnapshot else { return }
        lastSnapshot = s
        onSnapshot?(s)
    }
}
