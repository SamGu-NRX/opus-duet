import DuetDSP
import Foundation
import Testing

/// Drives the real-time player the way the output unit does, against a stream whose every sample
/// encodes its own frame number, so the test can read back exactly which instant was played.
struct PlayerHarness {
    let ring = duet_ring_create(1024)!
    let player: OpaquePointer
    let streamRate: Double
    let deviceRate: Double
    let streamStartNs: Double
    let ppm: Double
    var nextChunk: UInt64 = 0

    init(streamRate: Double, deviceRate: Double, ppm: Double = 0) {
        self.streamRate = streamRate
        self.deviceRate = deviceRate
        self.ppm = ppm
        streamStartNs = 1_000_000_000_000
        player = duet_player_create(ring)
        duet_ring_begin_stream(ring, 1)
        duet_player_set_stream_rate(player, streamRate)
        duet_player_set_device_rate(player, deviceRate)
        duet_player_set_active(player, true)
    }

    /// A slow sawtooth with a one-second period: value tells the frame within the second.
    static func value(_ frame: Double, rate: Double) -> Double {
        let phase = frame.truncatingRemainder(dividingBy: rate) / rate
        return phase - 0.5
    }

    /// Sender clock runs `ppm` fast relative to its nominal rate, like a real crystal.
    func streamTimeNs(ofFrame frame: Double) -> Double {
        streamStartNs + frame / (streamRate * (1 + ppm / 1e6)) * 1e9
    }

    mutating func feed(upToStreamTimeNs t: Double) {
        let frames = Int(DUET_CHUNK_FRAMES)
        while streamTimeNs(ofFrame: Double(nextChunk) * Double(frames)) < t {
            var pcm = [Float](repeating: 0, count: Int(DUET_CHUNK_SAMPLES))
            for i in 0..<frames {
                let v = Float(Self.value(Double(Int(nextChunk) * frames + i), rate: streamRate))
                pcm[2 * i] = v
                pcm[2 * i + 1] = v
            }
            duet_ring_write_f32(ring, nextChunk, UInt64(streamTimeNs(ofFrame: Double(nextChunk) * Double(frames))), pcm)
            nextChunk += 1
        }
    }

    /// Renders `seconds` of output starting at local time `localStartNs`; returns the timing error
    /// (ns) of the last second, read back from the decoded samples.
    mutating func run(seconds: Double, localStartNs: Double, offsetNs: Double, delayNs: Double, latencyNs: Double = 0) -> [Double] {
        duet_player_set_timing(player, Int64(offsetNs), Int64(delayNs), Int64(latencyNs))
        let block = 512
        var left = [Float](repeating: 0, count: block), right = left
        var errors: [Double] = []
        let blocks = Int(seconds * deviceRate / Double(block))
        for b in 0..<blocks {
            let renderNs = localStartNs + Double(b * block) / deviceRate * 1e9
            // The network delivers everything that should be audible up to ~40 ms after this render.
            feed(upToStreamTimeNs: renderNs - offsetNs - delayNs + latencyNs + 40e6)
            duet_player_render(player, &left, &right, UInt32(block), UInt64(renderNs))
            guard b > blocks - Int(deviceRate / Double(block)) else { continue }
            for i in stride(from: 0, to: block, by: 64) {
                let presentNs = renderNs + Double(i) / deviceRate * 1e9 + latencyNs
                let wantStreamNs = presentNs - offsetNs - delayNs
                let wantFrame = (wantStreamNs - streamStartNs) / 1e9 * streamRate * (1 + ppm / 1e6)
                let want = Self.value(wantFrame, rate: streamRate)
                let got = Double(left[i])
                guard abs(want) < 0.45, abs(got) < 0.45 else { continue } // skip the sawtooth's wrap
                errors.append((got - want) * 1e9) // one unit of value is one second
            }
        }
        return errors
    }
}

@Suite struct PlayerSyncTests {
    // Fails if a listener plays a frame at any instant other than stream time + offset + delay.
    @Test func playsEachFrameAtItsSharedInstant() {
        var h = PlayerHarness(streamRate: 48000, deviceRate: 48000)
        let errors = h.run(seconds: 4, localStartNs: h.streamStartNs + 123e9, offsetNs: 123e9 + 7e6, delayNs: 95e6, latencyNs: 18e6)
        #expect(!errors.isEmpty)
        #expect(errors.map(abs).max()! < 0.2e6, "worst error \(errors.map(abs).max()! / 1e6) ms")
    }

    // Fails if a 44.1 kHz listener, or a sender clock drifting 150 ppm, slowly falls out of sync.
    @Test func staysLockedAcrossRatesAndDrift() {
        var h = PlayerHarness(streamRate: 48000, deviceRate: 44100, ppm: 150)
        let errors = h.run(seconds: 30, localStartNs: h.streamStartNs - 5e9, offsetNs: -5e9, delayNs: 120e6)
        #expect(!errors.isEmpty)
        #expect(errors.map(abs).max()! < 0.5e6, "worst error \(errors.map(abs).max()! / 1e6) ms")
    }
}

@Suite struct MuffleTests {
    static func toneLevel(muffle: Float, hz: Double) -> Float {
        let ring = duet_ring_create(1024)!
        let player = duet_player_create(ring)!
        defer {
            duet_player_destroy(player)
            duet_ring_destroy(ring)
        }
        duet_ring_begin_stream(ring, 1)
        duet_player_set_active(player, true)
        duet_player_set_timing(player, 0, 50_000_000, 0)
        duet_player_set_muffle(player, muffle)
        let rate = 48000.0, start = 1e12
        let frames = Int(DUET_CHUNK_FRAMES)
        var left = [Float](repeating: 0, count: 512), right = left
        var peak: Float = 0
        for chunk in 0..<1000 {
            var pcm = [Float](repeating: 0, count: Int(DUET_CHUNK_SAMPLES))
            for i in 0..<frames {
                let v = Float(0.5 * sin(2 * Double.pi * hz * Double(chunk * frames + i) / rate))
                pcm[2 * i] = v
                pcm[2 * i + 1] = v
            }
            duet_ring_write_f32(ring, UInt64(chunk), UInt64(start + Double(chunk * frames) / rate * 1e9), pcm)
        }
        for b in 0..<180 {
            let t = start + 50e6 + Double(b * 512) / rate * 1e9
            duet_player_render(player, &left, &right, 512, UInt64(t))
            if b > 120 { peak = max(peak, left.map(abs).max()!) }
        }
        return peak
    }

    // Fails if muffle stops softening the bright part of the music.
    @Test func muffleCutsHighs() {
        let open = Self.toneLevel(muffle: 0, hz: 5000)
        let muffled = Self.toneLevel(muffle: 1, hz: 5000)
        #expect(20 * log10(muffled / open) < -30, "only \(20 * log10(muffled / open)) dB")
    }

    // Fails if an unmuffled stream is colored or attenuated by the filter path.
    @Test func noMuffleIsTransparent() {
        let level = Self.toneLevel(muffle: 0, hz: 10000)
        #expect(abs(level - 0.5) < 0.01, "level \(level)")
    }
}
