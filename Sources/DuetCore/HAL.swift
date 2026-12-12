import AudioToolbox
import CoreAudio
import Foundation

public struct HALError: Error, CustomStringConvertible {
    public let status: OSStatus
    public let what: String
    public var description: String { "\(what) failed (\(fourCC(status)))" }
}

func fourCC(_ status: OSStatus) -> String {
    let n = UInt32(bitPattern: status)
    let bytes = [24, 16, 8, 0].map { UInt8((n >> UInt32($0)) & 0xFF) }
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) { return "'" + String(bytes: bytes, encoding: .ascii)! + "'" }
    return String(status)
}

@inline(__always) func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws {
    if status != noErr { throw HALError(status: status, what: what()) }
}

/// Thin typed access to Core Audio objects. Every read names the property it wants, so a wrong
/// selector or scope fails loudly at the call site instead of returning a guessed default.
public enum HAL {
    static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, initial: T) throws -> T {
        var addr = address(selector, scope)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value), "read \(fourCC(OSStatus(bitPattern: selector)))")
        return value
    }

    static func getArray<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, of: T.Type, zero: T) throws -> [T] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size), "size of \(fourCC(OSStatus(bitPattern: selector)))")
        var values = [T](repeating: zero, count: Int(size) / MemoryLayout<T>.stride)
        if values.isEmpty { return [] }
        try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &values), "read \(fourCC(OSStatus(bitPattern: selector)))")
        return Array(values.prefix(Int(size) / MemoryLayout<T>.stride))
    }

    static func getString(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> String {
        var addr = address(selector, scope)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value), "read \(fourCC(OSStatus(bitPattern: selector)))")
        guard let value else { throw HALError(status: kAudioHardwareUnknownPropertyError, what: "empty string property") }
        return value.takeRetainedValue() as String
    }

    static func has(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        var addr = address(selector, scope)
        return AudioObjectHasProperty(object, &addr)
    }

    // MARK: devices

    public static func defaultOutputDevice() throws -> AudioDeviceID {
        try get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(kAudioObjectUnknown))
    }

    public static func device(uid: String) -> AudioDeviceID? {
        var addr = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var cfUID = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    public static func deviceUID(_ device: AudioDeviceID) throws -> String {
        try getString(device, kAudioDevicePropertyDeviceUID)
    }

    public static func deviceName(_ device: AudioDeviceID) -> String {
        (try? getString(device, kAudioObjectPropertyName)) ?? "Output"
    }

    public static func nominalRate(_ device: AudioDeviceID) throws -> Double {
        try get(device, kAudioDevicePropertyNominalSampleRate, initial: Float64(0))
    }

    public static func transport(_ device: AudioDeviceID) -> UInt32 {
        (try? get(device, kAudioDevicePropertyTransportType, initial: UInt32(0))) ?? 0
    }

    /// Frames between the output timestamp the HAL hands a render callback and sound at the speaker.
    public static func presentationLatencyFrames(_ device: AudioDeviceID) -> UInt32 {
        let scope = kAudioObjectPropertyScopeOutput
        let deviceLatency = (try? get(device, kAudioDevicePropertyLatency, scope, initial: UInt32(0))) ?? 0
        let streams = (try? getArray(device, kAudioDevicePropertyStreams, scope, of: AudioStreamID.self, zero: 0)) ?? []
        let streamLatency = streams.first.flatMap { try? get($0, kAudioStreamPropertyLatency, initial: UInt32(0)) } ?? 0
        return deviceLatency + streamLatency
    }

    public static func bufferFrames(_ device: AudioDeviceID) -> UInt32 {
        (try? get(device, kAudioDevicePropertyBufferFrameSize, initial: UInt32(512))) ?? 512
    }

    public static func safetyOffsetFrames(_ device: AudioDeviceID) -> UInt32 {
        (try? get(device, kAudioDevicePropertySafetyOffset, kAudioObjectPropertyScopeOutput, initial: UInt32(0))) ?? 0
    }

    /// Built-in outputs report 'ispk' for speakers and 'hdpn' for the headphone jack.
    public static func outputDataSource(_ device: AudioDeviceID) -> UInt32? {
        guard has(device, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput) else { return nil }
        return try? get(device, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, initial: UInt32(0))
    }

    // MARK: processes

    public static func processObjects() -> [AudioObjectID] {
        (try? getArray(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self, zero: 0)) ?? []
    }

    public static func processObject(pid: pid_t) -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var qualifier = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, UInt32(MemoryLayout<pid_t>.size), &qualifier, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    public static func processPID(_ process: AudioObjectID) -> pid_t {
        (try? get(process, kAudioProcessPropertyPID, initial: pid_t(-1))) ?? -1
    }

    public static func processBundleID(_ process: AudioObjectID) -> String {
        (try? getString(process, kAudioProcessPropertyBundleID)) ?? ""
    }

    public static func processIsRunningInput(_ process: AudioObjectID) -> Bool {
        ((try? get(process, kAudioProcessPropertyIsRunningInput, initial: UInt32(0))) ?? 0) != 0
    }

    public static func processIsRunningOutput(_ process: AudioObjectID) -> Bool {
        ((try? get(process, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) ?? 0) != 0
    }

    // MARK: listeners

    public final class Listener {
        let object: AudioObjectID
        var addr: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
        let queue: DispatchQueue

        init(object: AudioObjectID, addr: AudioObjectPropertyAddress, queue: DispatchQueue, block: @escaping AudioObjectPropertyListenerBlock) {
            self.object = object
            self.addr = addr
            self.queue = queue
            self.block = block
        }

        deinit { AudioObjectRemovePropertyListenerBlock(object, &addr, queue, block) }
    }

    public static func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, queue: DispatchQueue, _ handler: @escaping () -> Void) -> Listener? {
        var addr = address(selector, scope)
        let block: AudioObjectPropertyListenerBlock = { _, _ in handler() }
        guard AudioObjectAddPropertyListenerBlock(object, &addr, queue, block) == noErr else { return nil }
        return Listener(object: object, addr: addr, queue: queue, block: block)
    }
}
