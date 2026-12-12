import CoreAudio
import DuetDSP
import Foundation
import os

/// Owns every real-time object: two rings (one fed by this Mac's tap, one by the network), the
/// capture chunker, the player and the output unit. Callers pick what feeds the player and what the
/// timeline is; the engine keeps the hardware in step with that, including output device changes.
///
/// Hardware calls run on a private serial queue. Everything other threads read about the hardware
/// comes from `Readings`, swapped whole under a lock, so no reader sees a half-updated device.
public final class AudioEngine: @unchecked Sendable {
    public enum Feed: Equatable, Sendable {
        case local
        case network
    }

    /// Test hooks: play to a named device instead of the default, and tap only the given processes.
    public struct Overrides: Sendable {
        public var outputDeviceUID: String?
        public var tapOnlyPIDs: [pid_t]?
        public init(outputDeviceUID: String? = nil, tapOnlyPIDs: [pid_t]? = nil) {
            self.outputDeviceUID = outputDeviceUID
            self.tapOnlyPIDs = tapOnlyPIDs
        }
    }

    public struct Readings: Sendable {
        public var deviceName = ""
        public var deviceUID = ""
        public var deviceDataSource: UInt32?
        public var reportedLatencyNs: Int64 = 0
        public var leadNs: Int64 = 0
        public var outputRunning = false
        public var captureRunning = false
        public var captureRate: Double = 48000
        public var feed = Feed.local
    }

    let localRing: OpaquePointer
    let networkRing: OpaquePointer
    let capture: OpaquePointer
    let player: OpaquePointer
    private let tap: SystemAudioTap
    private let output: OutputPlayer
    private let overrides: Overrides
    private let queue = DispatchQueue(label: "duet.engine")
    private var deviceListener: HAL.Listener?

    // engine-queue state
    private var exclusions: [AudioObjectID] = []
    private var wantCapture = false
    private var wantOutput = false
    private var selfProcess: AudioObjectID?

    private let readings = OSAllocatedUnfairLock(initialState: Readings())
    private let timing = OSAllocatedUnfairLock(initialState: (offset: Int64(0), delay: Int64(0), nudge: Int64(0)))
    private let busySince = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    public var onDeviceChange: (@Sendable () -> Void)?

    public init(overrides: Overrides = Overrides()) {
        self.overrides = overrides
        localRing = duet_ring_create(1024)!
        networkRing = duet_ring_create(1024)!
        capture = duet_capture_create(2048)!
        player = duet_player_create(localRing)!
        tap = SystemAudioTap(capture: capture)
        output = OutputPlayer(player: player)
        duet_capture_set_local_ring(capture, localRing)
        queue.async { [self] in
            refreshDevice()
            deviceListener = HAL.listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, queue: queue) { [weak self] in
                self?.defaultDeviceChanged()
            }
        }
    }

    // MARK: control (any thread)

    /// Taps everything this Mac plays except Duet itself and `processes`, muting it at the speakers.
    /// Only runs while output runs, so a muted tap never leaves the Mac silent.
    public func setCapture(_ on: Bool, excluding processes: [AudioObjectID] = []) {
        queue.async { [self] in
            let changed = exclusions != processes
            exclusions = processes
            if on == wantCapture {
                if on, changed, tap.isRunning, let excluded = fullExclusions() { tap.updateExclusions(excluded) }
                return
            }
            wantCapture = on
            hardware(applyCapture)
        }
    }

    public func setOutput(_ on: Bool) {
        queue.async { [self] in
            guard on != wantOutput else { return }
            wantOutput = on
            hardware(applyOutput)
            hardware(applyCapture)
        }
    }

    public func setOutbox(_ on: Bool) { duet_capture_set_outbox_enabled(capture, on) }

    public func setFeed(_ feed: Feed) {
        let rate = readings.withLock {
            $0.feed = feed
            return $0.captureRate
        }
        duet_player_set_ring(player, feed == .local ? localRing : networkRing)
        if feed == .local { duet_player_set_stream_rate(player, rate) }
    }

    public func setTiming(offsetNs: Int64, delayNs: Int64) {
        timing.withLock {
            $0.offset = offsetNs
            $0.delay = delayNs
        }
        pushTiming()
    }

    public func setNudge(_ ns: Int64) {
        timing.withLock { $0.nudge = ns }
        pushTiming()
    }

    public func setActive(_ on: Bool) { duet_player_set_active(player, on) }
    public func setMuffle(_ amount: Float) { duet_player_set_muffle(player, amount) }
    public func setGain(_ gain: Float) { duet_player_set_gain(player, gain) }

    /// Reads the current output device and reports it through `onDeviceChange`.
    public func announceDevice() {
        queue.async { [self] in
            refreshDevice()
            onDeviceChange?()
        }
    }

    /// Waits (bounded) for queued hardware work, for orderly shutdown.
    public func drain(timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    private func pushTiming() {
        let t = timing.withLock { $0 }
        let latency = readings.withLock { $0.reportedLatencyNs }
        duet_player_set_timing(player, t.offset, t.delay, latency + t.nudge)
    }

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

    public var current: Readings { readings.withLock { $0 } }
    public var deviceName: String { current.deviceName }
    public var deviceUID: String { current.deviceUID }
    public var deviceDataSource: UInt32? { current.deviceDataSource }
    public var captureRate: Double { current.captureRate }
    public var nudgeNs: Int64 { timing.withLock { $0.nudge } }
    public var captureLevel: Float { duet_capture_level(capture) }

    /// Render timestamp to speaker for this device, nudge included.
    public var outputLatencyNs: Int64 { current.reportedLatencyNs + nudgeNs }
    /// How long before its presentation a frame must be in the ring for this Mac to play it on time.
    /// Zero until the output is actually running.
    public var requiredLeadNs: Int64 {
        let r = current
        return r.outputRunning ? max(0, r.leadNs + nudgeNs) : 0
    }

    public var stats: duet_player_stats {
        var s = duet_player_stats()
        duet_player_get_stats(player, &s)
        return s
    }

    /// How long the current Core Audio call has been blocked. A healthy call takes milliseconds;
    /// seconds mean coreaudiod has stopped answering, which only a restart of it fixes.
    public var stalledSeconds: Double {
        let since = busySince.withLock { $0 }
        return since == 0 ? 0 : Double(duet_now_ns() &- since) / 1e9
    }

    // MARK: hardware (engine queue)

    private func hardware(_ body: () -> Void) {
        busySince.withLock { $0 = duet_now_ns() }
        body()
        busySince.withLock { $0 = 0 }
    }

    /// Duet's own process object, which every global tap must exclude or it would replay itself.
    private func fullExclusions() -> [AudioObjectID]? {
        if selfProcess == nil { selfProcess = HAL.processObject(pid: getpid()) }
        guard let me = selfProcess else { return nil }
        return exclusions + [me]
    }

    private func applyCapture() {
        let shouldRun = wantCapture && output.isRunning
        if shouldRun == tap.isRunning { return }
        if !shouldRun {
            tap.stop()
            readings.withLock { $0.captureRunning = false }
            return
        }
        do {
            let started = duet_now_ns()
            if let pids = overrides.tapOnlyPIDs {
                try tap.start(including: pids.compactMap { HAL.processObject(pid: $0) })
            } else {
                guard let excluded = fullExclusions() else {
                    NSLog("Duet: not tapping; this process has no audio object to exclude yet")
                    return
                }
                try tap.start(excluding: excluded)
            }
            NSLog("Duet: tap started in %.1f ms", Double(duet_now_ns() - started) / 1e6)
            let rate = tap.sampleRate
            let feed = readings.withLock {
                $0.captureRunning = true
                $0.captureRate = rate
                return $0.feed
            }
            // A tap that finishes starting after a switch to the network feed must not retune it.
            if feed == .local { duet_player_set_stream_rate(player, rate) }
        } catch {
            NSLog("Duet: tap failed: \(error)")
        }
    }

    private func applyOutput() {
        guard wantOutput else {
            tap.stop()
            output.stop()
            readings.withLock {
                $0.outputRunning = false
                $0.captureRunning = false
            }
            return
        }
        do {
            try output.start(device: try outputDevice())
        } catch {
            NSLog("Duet: output failed: \(error)")
            output.stop()
        }
        let running = output.isRunning, latency = output.reportedLatencyNs, lead = output.leadNs
        readings.withLock {
            $0.outputRunning = running
            $0.reportedLatencyNs = latency
            $0.leadNs = lead
        }
        pushTiming()
    }

    private func outputDevice() throws -> AudioDeviceID {
        if let uid = overrides.outputDeviceUID {
            guard let device = HAL.device(uid: uid) else { throw HALError(status: kAudioHardwareBadDeviceError, what: "find device \(uid)") }
            return device
        }
        return try HAL.defaultOutputDevice()
    }

    private func refreshDevice() {
        guard let device = try? outputDevice() else { return }
        let name = HAL.deviceName(device), uid = (try? HAL.deviceUID(device)) ?? "", source = HAL.outputDataSource(device)
        readings.withLock {
            $0.deviceName = name
            $0.deviceUID = uid
            $0.deviceDataSource = source
        }
    }

    private func defaultDeviceChanged() {
        refreshDevice()
        if wantOutput {
            hardware {
                tap.stop()
                readings.withLock { $0.captureRunning = false }
                applyOutput()
                applyCapture()
            }
        }
        onDeviceChange?()
    }
}
