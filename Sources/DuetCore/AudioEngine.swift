import CoreAudio
import DuetDSP
import Foundation
import os

/// Owns every real-time object: two rings (one fed by this Mac's tap, one by the network), the
/// capture chunker, the player and the output unit. Callers pick what feeds the player and what the
/// timeline is; the engine keeps the hardware in step with that, including output device changes.
public final class AudioEngine: @unchecked Sendable {
    public enum Feed: Equatable, Sendable {
        case local
        case network
    }

    let localRing: OpaquePointer
    let networkRing: OpaquePointer
    let capture: OpaquePointer
    let player: OpaquePointer
    private let tap: SystemAudioTap
    private let output: OutputPlayer
    private let queue = DispatchQueue(label: "duet.engine")
    private var deviceListener: HAL.Listener?
    private var exclusions: [AudioObjectID] = []
    private var wantCapture = false
    private var wantOutput = false

    /// User fine-tune for the current output device, added to its reported latency.
    public private(set) var nudgeNs: Int64 = 0
    public private(set) var deviceName = ""
    public private(set) var deviceUID = ""
    public private(set) var deviceTransport: UInt32 = 0
    public private(set) var deviceDataSource: UInt32?
    public var onDeviceChange: (@Sendable () -> Void)?

    /// Test hooks: play to a named device instead of the default, and tap only the given processes.
    public struct Overrides: Sendable {
        public var outputDeviceUID: String?
        public var tapOnlyPIDs: [pid_t]?
        public init(outputDeviceUID: String? = nil, tapOnlyPIDs: [pid_t]? = nil) {
            self.outputDeviceUID = outputDeviceUID
            self.tapOnlyPIDs = tapOnlyPIDs
        }
    }
    private let overrides: Overrides

    public init(overrides: Overrides = Overrides()) {
        self.overrides = overrides
        localRing = duet_ring_create(1024)!
        networkRing = duet_ring_create(1024)!
        capture = duet_capture_create(2048)!
        player = duet_player_create(localRing)!
        tap = SystemAudioTap(capture: capture)
        output = OutputPlayer(player: player)
        duet_capture_set_local_ring(capture, localRing)
        refreshDeviceInfo()
        deviceListener = HAL.listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, queue: queue) { [weak self] in
            self?.defaultDeviceChanged()
        }
    }

    // MARK: control (any thread; hardware work is serialized on the engine queue)

    /// Taps everything this Mac plays except Duet itself and `processes`. Asynchronous: the HAL
    /// can take tens of milliseconds, and callers on the network queue must never wait on it.
    public func setCapture(_ on: Bool, excluding processes: [AudioObjectID] = []) {
        queue.async { [self] in
            exclusions = processes
            if on == wantCapture {
                if on { tap.updateExclusions(fullExclusions()) }
                return
            }
            wantCapture = on
            applyCapture()
        }
    }

    public func setOutput(_ on: Bool) {
        queue.async { [self] in
            guard on != wantOutput else { return }
            wantOutput = on
            applyOutput()
        }
    }

    /// Runs `body` after every control call issued so far has reached the hardware.
    public func sync<T>(_ body: () -> T) -> T { queue.sync(execute: body) }

    private func fullExclusions() -> [AudioObjectID] {
        var all = exclusions
        if let me = HAL.processObject(pid: getpid()) { all.append(me) }
        return all
    }

    public func setOutbox(_ on: Bool) { duet_capture_set_outbox_enabled(capture, on) }

    public func setFeed(_ feed: Feed) {
        duet_player_set_ring(player, feed == .local ? localRing : networkRing)
        if feed == .local { duet_player_set_stream_rate(player, tap.sampleRate) }
    }

    public func setTiming(offsetNs: Int64, delayNs: Int64) {
        duet_player_set_timing(player, offsetNs, delayNs, outputLatencyNs)
        lastTiming = (offsetNs, delayNs)
    }
    private var lastTiming: (Int64, Int64) = (0, 0)

    public func setNudge(_ ns: Int64) {
        nudgeNs = ns
        setTiming(offsetNs: lastTiming.0, delayNs: lastTiming.1)
    }

    public func setActive(_ on: Bool) { duet_player_set_active(player, on) }
    public func setMuffle(_ amount: Float) { duet_player_set_muffle(player, amount) }
    public func setGain(_ gain: Float) { duet_player_set_gain(player, gain) }

    // MARK: network feed (call from one serial queue)

    public func beginNetworkStream(generation: UInt32, rate: Double) {
        duet_ring_begin_stream(networkRing, generation)
        duet_player_set_stream_rate(player, rate)
    }

    @discardableResult
    public func writeNetworkChunk(index: UInt64, hostNs: UInt64, pcm: UnsafePointer<Int16>?) -> Bool {
        if let pcm { return duet_ring_write_i16(networkRing, index, hostNs, pcm) }
        return duet_ring_write_silence(networkRing, index, hostNs)
    }

    public func hasNetworkChunk(_ index: UInt64) -> Bool { duet_ring_has(networkRing, index) }

    /// Blocks up to `timeoutMs` for the next captured chunk bound for the network.
    public func nextOutgoing(_ chunk: inout duet_chunk, timeoutMs: UInt32) -> Bool {
        duet_capture_pop(capture, &chunk, timeoutMs)
    }

    // MARK: readings

    public var captureRate: Double { tap.sampleRate }
    /// Changes every time the tap restarts, which restarts chunk numbering.
    public private(set) var captureEpoch: UInt32 = 0
    public var isCapturing: Bool { queue.sync { tap.isRunning } }
    public var captureLevel: Float { duet_capture_level(capture) }

    /// Render timestamp to speaker for this device, nudge included.
    public var outputLatencyNs: Int64 { output.reportedLatencyNs + nudgeNs }
    /// How long before its presentation a frame must be in the ring for this Mac to play it on time.
    public var requiredLeadNs: Int64 { max(0, output.leadNs + nudgeNs) }

    public var stats: duet_player_stats {
        var s = duet_player_stats()
        duet_player_get_stats(player, &s)
        return s
    }

    // MARK: hardware

    private let busySince = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    /// How long the current Core Audio call has been blocked. A healthy call takes milliseconds;
    /// seconds mean coreaudiod has stopped answering, which only a restart of it fixes.
    public var stalledSeconds: Double {
        let since = busySince.withLock { $0 }
        return since == 0 ? 0 : Double(duet_now_ns() &- since) / 1e9
    }

    private func hardware(_ body: () -> Void) {
        busySince.withLock { $0 = duet_now_ns() }
        body()
        busySince.withLock { $0 = 0 }
    }

    private func applyCapture() { hardware(applyCaptureNow) }
    private func applyOutput() { hardware(applyOutputNow) }

    private func applyCaptureNow() {
        if wantCapture {
            do {
                guard HAL.processObject(pid: getpid()) != nil else {
                    // Without our own process object the tap would hear Duet's playback and loop it.
                    NSLog("Duet: refusing to tap before this process has an audio object")
                    return
                }
                let started = duet_now_ns()
                defer { NSLog("Duet: tap start took %.1f ms", Double(duet_now_ns() - started) / 1e6) }
                if let pids = overrides.tapOnlyPIDs {
                    try tap.start(including: pids.compactMap { HAL.processObject(pid: $0) })
                } else {
                    try tap.start(excluding: fullExclusions())
                }
                captureEpoch &+= 1
                duet_player_set_stream_rate(player, tap.sampleRate)
            } catch {
                NSLog("Duet: tap failed: \(error)")
            }
        } else {
            tap.stop()
        }
    }

    private func applyOutputNow() {
        if wantOutput {
            do {
                try output.start(device: try outputDevice())
                duet_player_set_timing(player, lastTiming.0, lastTiming.1, outputLatencyNs)
            } catch {
                NSLog("Duet: output failed: \(error)")
            }
        } else {
            output.stop()
        }
    }

    private func outputDevice() throws -> AudioDeviceID {
        if let uid = overrides.outputDeviceUID {
            guard let device = HAL.device(uid: uid) else { throw HALError(status: kAudioHardwareBadDeviceError, what: "find device \(uid)") }
            return device
        }
        return try HAL.defaultOutputDevice()
    }

    private func refreshDeviceInfo() {
        guard let device = try? outputDevice() else { return }
        deviceName = HAL.deviceName(device)
        deviceUID = (try? HAL.deviceUID(device)) ?? ""
        deviceTransport = HAL.transport(device)
        deviceDataSource = HAL.outputDataSource(device)
    }

    private func defaultDeviceChanged() {
        refreshDeviceInfo()
        if wantOutput { applyOutput() }
        if wantCapture { applyCapture() }
        onDeviceChange?()
    }
}
