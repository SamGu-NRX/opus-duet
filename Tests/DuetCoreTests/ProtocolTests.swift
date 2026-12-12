import CryptoKit
@testable import DuetCore
import Foundation
import Testing

@Suite struct WireTests {
    let me = PeerID(raw: 0xABCD_1234_5678_9F00)
    let key = SymmetricKey(size: .bits256)

    // Fails if an audio packet changes in transit through encode/decode (format drift between versions).
    @Test func audioRoundTrips() throws {
        let pcm = Data((0..<512).map { UInt8($0 & 0xFF) })
        let packet = AudioPacket(streamID: 77, delayNs: 95_000_000, sampleRate: 48000,
                                 chunk: AudioChunk(index: 1001, hostNs: 123_456_789_000, pcm: pcm),
                                 previous: AudioChunk(index: 1000, hostNs: 123_454_122_000, pcm: nil))
        let decoded = try Wire.decode(Wire.encode(.audio(packet), from: me, key: key, sentMicros: 42), key: key)
        #expect(decoded.sender == me && decoded.sentMicros == 42)
        guard case let .audio(p) = decoded.message else { Issue.record("wrong type"); return }
        #expect(p.streamID == 77 && p.delayNs == 95_000_000 && p.sampleRate == 48000)
        #expect(p.chunk.index == 1001 && p.chunk.hostNs == 123_456_789_000 && p.chunk.pcm == pcm)
        #expect(p.previous?.index == 1000 && p.previous?.pcm == nil)
    }

    // Fails if a state message loses the dictation or sharing flags that drive muffle and listening.
    @Test func stateRoundTrips() throws {
        var s = PeerState()
        s.sharing = true
        s.dictating = true
        s.muffleTogether = false
        s.shareClaim = 9
        s.listeningTo = 0x1122_3344_5566_7788
        s.leadNs = 31_000_000
        s.outputName = "Echo Dot"
        let decoded = try Wire.decode(Wire.encode(.state(s), from: me, key: key), key: key)
        guard case let .state(back) = decoded.message else { Issue.record("wrong type"); return }
        #expect(back == s)
    }

    // Fails if a device without the pair key can make a Mac play audio or change room state.
    @Test func rejectsForgedAndTamperedMessages() {
        var s = PeerState()
        s.dictating = true
        let genuine = Wire.encode(.state(s), from: me, key: key)
        let forged = Wire.encode(.state(s), from: me, key: SymmetricKey(size: .bits256))
        let unkeyed = Wire.encode(.state(s), from: me, key: nil)
        var tampered = genuine
        tampered[13] ^= 0x01
        var restamped = genuine
        restamped[15] ^= 0x01 // the signed send time
        #expect(throws: WireError.badTag) { try Wire.decode(forged, key: key) }
        #expect(throws: WireError.badTag) { try Wire.decode(unkeyed, key: key) }
        #expect(throws: WireError.badTag) { try Wire.decode(tampered, key: key) }
        #expect(throws: WireError.badTag) { try Wire.decode(genuine, key: nil) }
        #expect(throws: WireError.badTag) { try Wire.decode(restamped, key: key) }
    }
}

@Suite struct PairingTests {
    // Fails if two Macs running the handshake end up with different keys or codes.
    @Test func bothSidesAgree() throws {
        let a = PeerID(raw: 1), b = PeerID(raw: 2)
        let ka = Pairing.newKeyPair(), kb = Pairing.newKeyPair()
        let sa = try Pairing.sharedKey(mine: ka, theirs: kb.publicKey.rawRepresentation, ids: (a, b))
        let sb = try Pairing.sharedKey(mine: kb, theirs: ka.publicKey.rawRepresentation, ids: (b, a))
        #expect(Pairing.code(sa) == Pairing.code(sb))
        #expect(Pairing.proof(sa) == Pairing.proof(sb))
        let mitm = try Pairing.sharedKey(mine: Pairing.newKeyPair(), theirs: kb.publicKey.rawRepresentation, ids: (a, b))
        #expect(Pairing.proof(mitm) != Pairing.proof(sb))
    }
}

@Suite struct ClockSyncTests {
    // Fails if queueing delay on one direction biases the offset (it would shift every listener).
    @Test func fastestExchangeWins() {
        var clock = ClockSync()
        let offset: Int64 = 5_000_000_000_123 // local = remote + offset
        var local: UInt64 = 10_000_000_000_000
        for i in 0..<40 {
            let forward: UInt64 = 200_000 + UInt64((i * 7919) % 9) * 1_000_000 // 0.2 ms, sometimes +8 ms queueing
            let back: UInt64 = 200_000
            let t1 = local
            let t2 = UInt64(Int64(t1 + forward) - offset)
            let t3 = t2 + 50_000
            let t4 = UInt64(Int64(t3) + offset) + back
            clock.add(t1: t1, t2: t2, t3: t3, t4: t4)
            local += 250_000_000
        }
        #expect(abs(clock.offsetNs! - offset) < 50_000, "error \(clock.offsetNs! - offset) ns")
    }
}
