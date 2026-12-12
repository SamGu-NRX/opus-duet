import CryptoKit
import DuetDSP
import Foundation

/// A Duet install's identity, stable across launches.
public struct PeerID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let raw: UInt64
    public init(raw: UInt64) { self.raw = raw }
    public static func random() -> PeerID { PeerID(raw: UInt64.random(in: 1...UInt64.max)) }
    public var description: String { String(raw, radix: 16) }
}

/// Everything a peer tells the room about itself, sent once a second and on every change.
public struct PeerState: Equatable, Sendable {
    public var sharing = false
    public var shareClaim: UInt32 = 0
    public var streamID: UInt32 = 0
    public var listeningTo: UInt64 = 0
    public var dictating = false
    public var muffleTogether = true
    public var leadNs: UInt32 = 0
    public var lateChunks: UInt32 = 0
    public var outputName = ""
    public init() {}
}

public struct AudioChunk: Sendable {
    public var index: UInt64
    public var hostNs: UInt64
    /// nil means digital silence; otherwise 128 interleaved stereo Int16 frames.
    public var pcm: Data?
}

public struct AudioPacket: Sendable {
    public var streamID: UInt32
    public var delayNs: UInt32
    public var sampleRate: UInt32
    public var chunk: AudioChunk
    public var previous: AudioChunk?
}

public enum Message: Sendable {
    case hello(name: String, reply: Bool)
    /// The initiator commits to its key first, so a man in the middle can't grind keys until the code matches.
    case pairRequest(name: String, commitment: Data)
    case pairChallenge(name: String, publicKey: Data)
    case pairReveal(publicKey: Data)
    case pairConfirm(proof: Data)
    case pairDecline
    case unpair
    case state(PeerState)
    case ping(t1: UInt64)
    case pong(t1: UInt64, t2: UInt64, t3: UInt64)
    case audio(AudioPacket)

    var type: UInt8 {
        switch self {
        case .hello: 1
        case .pairRequest: 2
        case .pairChallenge: 3
        case .pairConfirm: 4
        case .pairDecline: 5
        case .unpair: 6
        case .pairReveal: 7
        case .state: 10
        case .ping: 11
        case .pong: 12
        case .audio: 20
        }
    }

    /// Discovery and the pairing handshake travel before a shared key exists.
    var needsKey: Bool { Wire.keyedTypes.contains(type) }
}

public enum WireError: Error, Equatable {
    case tooShort, badMagic, badVersion, unknownType(UInt8), badTag, malformed
}

/// Datagram layout: "OD", version, type, sender id (8 bytes), body, then for keyed messages an
/// 8-byte truncated HMAC-SHA256 over everything before it.
public enum Wire {
    static let magic: [UInt8] = [0x4F, 0x44]
    static let version: UInt8 = 1
    static let tagLength = 8
    static let chunkBytes = Int(DUET_CHUNK_SAMPLES) * 2
    static let keyedTypes: Set<UInt8> = [6, 10, 11, 12, 20]

    /// Wall-clock microseconds. Keyed messages carry it under the HMAC so a captured datagram
    /// can't be replayed later; Macs keep their clocks within a second through NTP.
    public static func nowMicros() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1e6) }

    public static func encode(_ message: Message, from sender: PeerID, key: SymmetricKey?, sentMicros: UInt64 = Wire.nowMicros()) -> Data {
        var w = Writer()
        w.bytes(magic)
        w.u8(version)
        w.u8(message.type)
        w.u64(sender.raw)
        if message.needsKey { w.u64(sentMicros) }
        switch message {
        case let .hello(name, reply):
            w.string(name)
            w.u8(reply ? 1 : 0)
        case let .pairRequest(name, key), let .pairChallenge(name, key):
            w.string(name)
            w.data(key)
        case let .pairReveal(key):
            w.data(key)
        case let .pairConfirm(proof):
            w.data(proof)
        case .pairDecline, .unpair:
            break
        case let .state(s):
            w.u8((s.sharing ? 1 : 0) | (s.dictating ? 2 : 0) | (s.muffleTogether ? 4 : 0))
            w.u32(s.shareClaim)
            w.u32(s.streamID)
            w.u64(s.listeningTo)
            w.u32(s.leadNs)
            w.u32(s.lateChunks)
            w.string(s.outputName)
        case let .ping(t1):
            w.u64(t1)
        case let .pong(t1, t2, t3):
            w.u64(t1)
            w.u64(t2)
            w.u64(t3)
        case let .audio(p):
            w.u32(p.streamID)
            w.u32(p.delayNs)
            w.u32(p.sampleRate)
            w.u8(p.previous == nil ? 0 : 1)
            chunk(&w, p.chunk)
            if let prev = p.previous { chunk(&w, prev) }
        }
        if message.needsKey, let key {
            let mac = HMAC<SHA256>.authenticationCode(for: w.buf, using: key)
            w.bytes(Array(mac.prefix(tagLength)))
        }
        return Data(w.buf)
    }

    private static func chunk(_ w: inout Writer, _ c: AudioChunk) {
        w.u64(c.index)
        w.u64(c.hostNs)
        if let pcm = c.pcm {
            w.u8(1)
            w.data(pcm)
        } else {
            w.u8(0)
        }
    }

    /// Reads the sender and type without verifying, so the caller can look up the sender's key.
    public static func peek(_ data: Data) throws -> (sender: PeerID, type: UInt8) {
        guard data.count >= 12 else { throw WireError.tooShort }
        guard data[data.startIndex] == magic[0], data[data.startIndex + 1] == magic[1] else { throw WireError.badMagic }
        guard data[data.startIndex + 2] == version else { throw WireError.badVersion }
        var r = Reader(data: data, at: 4)
        return (PeerID(raw: try r.u64()), data[data.startIndex + 3])
    }

    public struct Decoded {
        public var sender: PeerID
        public var message: Message
        /// Sender's wall clock for keyed messages, nil for the unkeyed handshake.
        public var sentMicros: UInt64?
    }

    public static func decode(_ data: Data, key: SymmetricKey?) throws -> Decoded {
        let (sender, type) = try peek(data)
        var body = data
        let keyed = keyedTypes.contains(type)
        if keyed {
            guard let key, data.count >= 20 + tagLength else { throw WireError.badTag }
            body = data.prefix(data.count - tagLength)
            let expected = HMAC<SHA256>.authenticationCode(for: body, using: key)
            guard Data(expected.prefix(tagLength)) == data.suffix(tagLength) else { throw WireError.badTag }
        }
        var r = Reader(data: body, at: 12)
        let sentMicros = keyed ? try r.u64() : nil
        let message: Message
        switch type {
        case 1:
            message = .hello(name: try r.string(), reply: try r.u8() == 1)
        case 2:
            message = .pairRequest(name: try r.string(), commitment: try r.data(32))
        case 3:
            message = .pairChallenge(name: try r.string(), publicKey: try r.data(32))
        case 7:
            message = .pairReveal(publicKey: try r.data(32))
        case 4:
            message = .pairConfirm(proof: try r.data(tagLength))
        case 5:
            message = .pairDecline
        case 6:
            message = .unpair
        case 10:
            var s = PeerState()
            let flags = try r.u8()
            s.sharing = flags & 1 != 0
            s.dictating = flags & 2 != 0
            s.muffleTogether = flags & 4 != 0
            s.shareClaim = try r.u32()
            s.streamID = try r.u32()
            s.listeningTo = try r.u64()
            s.leadNs = try r.u32()
            s.lateChunks = try r.u32()
            s.outputName = try r.string()
            message = .state(s)
        case 11:
            message = .ping(t1: try r.u64())
        case 12:
            message = .pong(t1: try r.u64(), t2: try r.u64(), t3: try r.u64())
        case 20:
            let streamID = try r.u32(), delay = try r.u32(), rate = try r.u32()
            let hasPrev = try r.u8() == 1
            let chunk = try readChunk(&r)
            let prev = hasPrev ? try readChunk(&r) : nil
            message = .audio(AudioPacket(streamID: streamID, delayNs: delay, sampleRate: rate, chunk: chunk, previous: prev))
        default:
            throw WireError.unknownType(type)
        }
        return Decoded(sender: sender, message: message, sentMicros: sentMicros)
    }

    private static func readChunk(_ r: inout Reader) throws -> AudioChunk {
        let index = try r.u64(), host = try r.u64()
        let pcm = try r.u8() == 1 ? try r.data(chunkBytes) : nil
        return AudioChunk(index: index, hostNs: host, pcm: pcm)
    }
}

struct Writer {
    var buf: [UInt8] = []
    init() { buf.reserveCapacity(1200) }
    mutating func bytes(_ b: [UInt8]) { buf.append(contentsOf: b) }
    mutating func data(_ d: Data) { buf.append(contentsOf: d) }
    mutating func u8(_ v: UInt8) { buf.append(v) }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { buf.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { buf.append(contentsOf: $0) } }
    mutating func string(_ s: String) {
        let utf8 = Array(s.utf8.prefix(255))
        u8(UInt8(utf8.count))
        bytes(utf8)
    }
}

struct Reader {
    let data: Data
    var pos: Int
    init(data: Data, at offset: Int) {
        self.data = data
        pos = data.startIndex + offset
    }
    mutating func take(_ n: Int) throws -> Data {
        guard n >= 0, pos + n <= data.endIndex else { throw WireError.malformed }
        defer { pos += n }
        return data[pos..<pos + n]
    }
    mutating func u8() throws -> UInt8 { try take(1).first! }
    mutating func u32() throws -> UInt32 { try take(4).reduce(into: (UInt32(0), UInt32(0))) { acc, b in acc.0 |= UInt32(b) << acc.1; acc.1 += 8 }.0 }
    mutating func u64() throws -> UInt64 { try take(8).reduce(into: (UInt64(0), UInt64(0))) { acc, b in acc.0 |= UInt64(b) << acc.1; acc.1 += 8 }.0 }
    mutating func data(_ n: Int) throws -> Data { Data(try take(n)) }
    mutating func string() throws -> String {
        let n = Int(try u8())
        guard let s = String(data: try take(n), encoding: .utf8) else { throw WireError.malformed }
        return s
    }
}
