import AudioToolbox
import CoreAudio
import DuetDSP
import Foundation

/// Drives one output device with a HAL output unit whose render callback is `duet_player_render`.
/// The unit runs at the device's own rate, so the only resampling is the player's clock-locked one.
final class OutputPlayer {
    let player: OpaquePointer
    private var unit: AudioUnit?
    private(set) var deviceID = AudioDeviceID(kAudioObjectUnknown)
    private(set) var deviceRate: Double = 48000
    /// Render timestamp to speaker, from the device's own report. Excludes the user's nudge.
    private(set) var reportedLatencyNs: Int64 = 0
    /// How far ahead of its presentation time a frame must already be in the ring.
    private(set) var leadNs: Int64 = 0

    var isRunning: Bool { unit != nil }

    init(player: OpaquePointer) {
        self.player = player
    }

    deinit { stop() }

    func start(device: AudioDeviceID) throws {
        stop()
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { throw HALError(status: -1, what: "find HAL output unit") }
        var newUnit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &newUnit), "create output unit")
        guard let unit = newUnit else { throw HALError(status: -1, what: "create output unit") }

        do {
            var dev = device
            try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size)), "select output device")
            let rate = try HAL.nominalRate(device)
            var format = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "set output format")

            var callback = AURenderCallbackStruct(inputProc: { refCon, _, timestamp, _, frames, ioData in
                guard let ioData else { return noErr }
                let buffers = UnsafeMutableAudioBufferListPointer(ioData)
                guard buffers.count >= 2, let l = buffers[0].mData, let r = buffers[1].mData else { return noErr }
                duet_player_render(OpaquePointer(refCon), l.assumingMemoryBound(to: Float.self), r.assumingMemoryBound(to: Float.self),
                                   frames, duet_host_ticks_to_ns(timestamp.pointee.mHostTime))
                return noErr
            }, inputProcRefCon: UnsafeMutableRawPointer(player))
            try check(AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set render callback")
            try check(AudioUnitInitialize(unit), "initialize output unit")

            deviceID = device
            deviceRate = rate
            let latencyFrames = HAL.presentationLatencyFrames(device)
            let bufferFrames = HAL.bufferFrames(device) + HAL.safetyOffsetFrames(device)
            reportedLatencyNs = Int64(Double(latencyFrames) / rate * 1e9)
            leadNs = reportedLatencyNs + Int64(Double(bufferFrames) / rate * 1e9)
            duet_player_set_device_rate(player, rate)
            try check(AudioOutputUnitStart(unit), "start output")
            self.unit = unit
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
    }
}
