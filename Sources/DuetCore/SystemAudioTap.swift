import AudioToolbox
import CoreAudio
import DuetDSP
import Foundation

/// Captures everything this Mac plays, except the processes it is told to skip, through a Core Audio
/// process tap. While running, the tapped audio is muted at the speakers, so the only copy anyone
/// hears is the one Duet plays back on the shared timeline.
final class SystemAudioTap {
    private let capture: OpaquePointer
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var description: CATapDescription?
    private let scratch = UnsafeMutablePointer<Float>.allocate(capacity: 16384)
    private(set) var sampleRate: Double = 48000
    private(set) var isRunning = false
    var bufferFrames: UInt32 { HAL.bufferFrames(aggregateID) }

    init(capture: OpaquePointer) {
        self.capture = capture
    }

    deinit {
        stop()
        scratch.deallocate()
    }

    func start(excluding processes: [AudioObjectID]) throws {
        try start(CATapDescription(stereoGlobalTapButExcludeProcesses: processes))
    }

    func start(including processes: [AudioObjectID]) throws {
        try start(CATapDescription(stereoMixdownOfProcesses: processes))
    }

    private func start(_ desc: CATapDescription) throws {
        stop()
        desc.uuid = UUID()
        desc.name = "Opus Duet"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(desc, &tapID), "create process tap")
        description = desc

        do {
            let format = try HAL.get(tapID, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
            sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48000

            // The aggregate holds only the tap. Adding the output device as a clock source wedged
            // coreaudiod when that device was Bluetooth (AirPods) and Duet was also playing to it.
            let config: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Opus Duet Tap",
                kAudioAggregateDeviceUIDKey: "opus-duet-tap-" + UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: false, kAudioSubTapUIDKey: desc.uuid.uuidString]],
            ]
            try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregateID), "create tap aggregate device")

            duet_capture_begin_stream(capture, sampleRate)
            let capture = self.capture
            let scratch = self.scratch
            try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { _, input, inputTime, _, _ in
                let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
                guard let last = buffers.last, let data = last.mData, inputTime.pointee.mFlags.contains(.hostTimeValid) else { return }
                let host = duet_host_ticks_to_ns(inputTime.pointee.mHostTime)
                let channels = last.mNumberChannels
                if channels >= 2 || buffers.count < 2 {
                    let frames = last.mDataByteSize / UInt32(MemoryLayout<Float>.size) / max(channels, 1)
                    duet_capture_push(capture, data.assumingMemoryBound(to: Float.self), channels, frames, host)
                } else {
                    // Non-interleaved stereo: the tap's two mono buffers are the last two.
                    let left = buffers[buffers.count - 2]
                    guard let l = left.mData?.assumingMemoryBound(to: Float.self) else { return }
                    let r = data.assumingMemoryBound(to: Float.self)
                    let frames = min(last.mDataByteSize / 4, 8192)
                    for i in 0..<Int(frames) {
                        scratch[2 * i] = l[i]
                        scratch[2 * i + 1] = r[i]
                    }
                    duet_capture_push(capture, scratch, 2, frames, host)
                }
            }, "create tap IO proc")
            try check(AudioDeviceStart(aggregateID, procID), "start tap")
            isRunning = true
        } catch {
            stop()
            throw error
        }
    }

    /// Changes which processes the running tap skips, without tearing it down.
    func updateExclusions(_ processes: [AudioObjectID]) {
        guard isRunning, let desc = description else { return }
        desc.processes = processes
        var addr = HAL.address(kAudioTapPropertyDescription)
        var ref = Unmanaged.passUnretained(desc)
        AudioObjectSetPropertyData(tapID, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), &ref)
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        description = nil
        isRunning = false
    }
}
