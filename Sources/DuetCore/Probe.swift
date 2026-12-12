import CoreAudio
import DuetDSP
import Foundation

/// Command-line checks against the real audio stack, used by duetctl.
public enum Probe {
    public static func tapTest(seconds: Double, alsoExclude: [pid_t] = []) throws {
        let capture = duet_capture_create(4096)!
        duet_capture_set_outbox_enabled(capture, true)
        let tap = SystemAudioTap(capture: capture)
        let me = HAL.processObject(pid: getpid())
        try tap.start(excluding: (me.map { [$0] } ?? []) + alsoExclude.compactMap { HAL.processObject(pid: $0) })
        print("tap running at \(tap.sampleRate) Hz, self process object \(me.map(String.init) ?? "none"), aggregate buffer \(tap.bufferFrames) frames")
        let end = Date().addingTimeInterval(seconds)
        var chunk = duet_chunk()
        var count = 0, lastIndex: UInt64 = 0, firstHost: UInt64 = 0, lastHost: UInt64 = 0, maxLag: Int64 = 0, peak: Int16 = 0
        while Date() < end {
            guard duet_capture_pop(capture, &chunk, 200) else { continue }
            let lag = Int64(duet_now_ns()) - Int64(chunk.host_ns)
            maxLag = max(maxLag, lag)
            if count == 0 { firstHost = chunk.host_ns }
            lastHost = chunk.host_ns
            lastIndex = chunk.chunk_index
            peak = max(peak, chunkPeak(chunk))
            count += 1
        }
        tap.stop()
        let span = Double(lastHost - firstHost) / 1e9
        let frames = Double(lastIndex) * Double(DUET_CHUNK_FRAMES)
        print(String(format: "chunks=%d lastIndex=%llu span=%.3fs rate(host)=%.1f Hz maxLag=%.1fms peak=%d",
                     count, lastIndex, span, span > 0 ? frames / span : 0, Double(maxLag) / 1e6, peak))
    }

    public static func listDevices() {
        let devices = (try? HAL.getArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices, of: AudioDeviceID.self, zero: 0)) ?? []
        let def = try? HAL.defaultOutputDevice()
        for d in devices {
            let streams = (try? HAL.getArray(d, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, of: AudioStreamID.self, zero: 0)) ?? []
            guard !streams.isEmpty else { continue }
            let t = HAL.transport(d)
            print(String(format: "%@ %-28@ transport=%@ rate=%.0f latency=%u uid=%@", d == def ? "*" : " ", HAL.deviceName(d), fourCC(OSStatus(bitPattern: t)),
                         (try? HAL.nominalRate(d)) ?? 0, HAL.presentationLatencyFrames(d), (try? HAL.deviceUID(d)) ?? "?"))
        }
    }

    public static func listProcesses() {
        for p in HAL.processObjects() {
            let out = HAL.processIsRunningOutput(p), inp = HAL.processIsRunningInput(p)
            guard out || inp else { continue }
            print("pid=\(HAL.processPID(p)) \(HAL.processBundleID(p)) output=\(out) input=\(inp)")
        }
    }

    static func chunkPeak(_ chunk: duet_chunk) -> Int16 {
        withUnsafeBytes(of: chunk.pcm) { raw in
            raw.bindMemory(to: Int16.self).reduce(0) { max($0, $1 == .min ? .max : abs($1)) }
        }
    }

    /// Replays this Mac's own audio through the player with a fixed delay, as solo muffle does.
    public static func loopTest(seconds: Double, delayMs: Double, muffle: Float, overrides: AudioEngine.Overrides) {
        let engine = AudioEngine(overrides: overrides)
        let me = HAL.processObject(pid: getpid())
        engine.setFeed(.local)
        engine.setOutput(true)
        engine.setCapture(true, excluding: me.map { [$0] } ?? [])
        let delay = Int64(delayMs * 1e6)
        engine.setTiming(offsetNs: 0, delayNs: delay)
        engine.setMuffle(muffle)
        engine.setActive(true)
        print(String(format: "loop: device=%@ outputLatency=%.1fms requiredLead=%.1fms delay=%.1fms",
                     engine.deviceName, Double(engine.outputLatencyNs) / 1e6, Double(engine.requiredLeadNs) / 1e6, delayMs))
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            Thread.sleep(forTimeInterval: 1)
            let s = engine.stats
            print(String(format: "err=%+.3fms adj=%+.5f seeks=%llu missing=%llu level=%.3f muffle=%.2f locked=%d",
                         Double(s.sync_error_ns) / 1e6, s.rate_adjust, s.seeks, s.missing_chunks, s.level, s.muffle, s.locked ? 1 : 0))
        }
        engine.setActive(false)
        engine.setCapture(false, excluding: [])
        engine.setOutput(false)
    }

    /// Records what the given processes play (silencing them), and prints when each loud onset
    /// happened on the host clock. Comparing onsets across processes measures playback sync.
    public static func record(pids: [pid_t], seconds: Double, threshold: Float) throws {
        var taps: [(pid: pid_t, tap: SystemAudioTap, capture: OpaquePointer)] = []
        for pid in pids {
            guard let object = HAL.processObject(pid: pid) else {
                print("pid \(pid) has no audio process object yet")
                continue
            }
            let capture = duet_capture_create(8192)!
            duet_capture_set_outbox_enabled(capture, true)
            let tap = SystemAudioTap(capture: capture)
            try tap.start(including: [object])
            taps.append((pid, tap, capture))
        }
        var onsets: [pid_t: [Double]] = [:]
        var lastOnset: [pid_t: Double] = [:]
        let end = Date().addingTimeInterval(seconds)
        var chunk = duet_chunk()
        while Date() < end {
            var any = false
            for t in taps {
                while duet_capture_pop(t.capture, &chunk, 0) {
                    any = true
                    let rate = t.tap.sampleRate
                    withUnsafeBytes(of: chunk.pcm) { raw in
                        let pcm = raw.bindMemory(to: Int16.self)
                        for frame in 0..<Int(DUET_CHUNK_FRAMES) {
                            let v = Float(abs(Int(pcm[frame * 2]))) / 32768
                            let host = Double(chunk.host_ns) + Double(frame) / rate * 1e9
                            if v > threshold && host - (lastOnset[t.pid] ?? 0) > 150e6 {
                                onsets[t.pid, default: []].append(host)
                                lastOnset[t.pid] = host
                            }
                        }
                    }
                }
            }
            if !any { Thread.sleep(forTimeInterval: 0.005) }
        }
        for t in taps { t.tap.stop() }
        for pid in pids {
            let list = onsets[pid] ?? []
            print("pid \(pid): \(list.count) onsets")
        }
        if pids.count == 2, let a = onsets[pids[0]], let b = onsets[pids[1]] {
            var diffs: [Double] = []
            for x in a {
                if let y = b.min(by: { abs($0 - x) < abs($1 - x) }), abs(y - x) < 200e6 { diffs.append((y - x) / 1e6) }
            }
            let sorted = diffs.sorted()
            if !sorted.isEmpty {
                print(String(format: "offset b-a over %d onsets: median %+.3fms min %+.3fms max %+.3fms",
                             sorted.count, sorted[sorted.count / 2], sorted.first!, sorted.last!))
            }
        }
        if let first = pids.first, let list = onsets[first] {
            print("onsets(\(first)) ms: " + list.prefix(12).map { String(format: "%.3f", $0 / 1e6) }.joined(separator: " "))
        }
    }
}

import AVFoundation

extension Probe {
    /// Plays a file on a named output device (a silent virtual one in tests), looping until killed.
    public static func play(file: String, deviceUID: String, seconds: Double) throws {
        let engine = AVAudioEngine()
        guard let device = HAL.device(uid: deviceUID), let unit = engine.outputNode.audioUnit else {
            throw HALError(status: -1, what: "find device \(deviceUID)")
        }
        var dev = device
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "select device")
        let audioFile = try AVAudioFile(forReading: URL(fileURLWithPath: file))
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: audioFile.processingFormat)
        let buffer = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: AVAudioFrameCount(audioFile.length))!
        try audioFile.read(into: buffer)
        node.scheduleBuffer(buffer, at: nil, options: .loops)
        try engine.start()
        node.play()
        print("playing \(file) on \(HAL.deviceName(device)) pid \(getpid())")
        Thread.sleep(forTimeInterval: seconds)
        engine.stop()
    }
}
