import CoreAudio
import Foundation
import os

/// Reports when a dictation app on this Mac has its microphone open. Core Audio notifies on every
/// change to a process's input state, so this costs nothing while idle and reacts within a few ms.
public final class DictationMonitor: @unchecked Sendable {
    public static let dictationApps: Set<String> = [
        "com.superduper.superwhisper",
        "com.goodsnooze.MacWhisper",
    ]

    private let queue = DispatchQueue(label: "duet.dictation")
    private var listListener: HAL.Listener?
    private var inputListeners: [AudioObjectID: HAL.Listener] = [:]
    public struct Activity: Equatable, Sendable {
        /// A dictation app has the microphone open.
        public var dictating = false
        /// A dictation app is also playing audio, which during dictation means SuperWhisper's own
        /// Muffle is replaying this Mac's audio.
        public var replaying = false
    }

    private var active = Activity()
    private var outputListeners: [AudioObjectID: HAL.Listener] = [:]
    private let onChange: @Sendable (Activity) -> Void

    public init(onChange: @escaping @Sendable (Activity) -> Void) {
        self.onChange = onChange
        queue.async { [self] in
            listListener = HAL.listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList, queue: queue) { [weak self] in
                self?.rescan()
            }
            rescan()
        }
    }

    /// Process objects of running dictation apps, for keeping their sounds out of a tap.
    public func dictationProcesses() -> [AudioObjectID] { known.withLock { $0 } }
    private let known = OSAllocatedUnfairLock<[AudioObjectID]>(initialState: [])

    private func rescan() {
        let processes = HAL.processObjects().filter { Self.dictationApps.contains(HAL.processBundleID($0)) }
        let current = Set(processes)
        for gone in inputListeners.keys where !current.contains(gone) {
            inputListeners[gone] = nil
            outputListeners[gone] = nil
        }
        known.withLock { $0 = processes }
        for p in processes where inputListeners[p] == nil {
            inputListeners[p] = HAL.listen(p, kAudioProcessPropertyIsRunningInput, queue: queue) { [weak self] in self?.evaluate() }
            outputListeners[p] = HAL.listen(p, kAudioProcessPropertyIsRunningOutput, queue: queue) { [weak self] in self?.evaluate() }
        }
        evaluate()
    }

    private func evaluate() {
        let now = Activity(dictating: inputListeners.keys.contains { HAL.processIsRunningInput($0) },
                           replaying: inputListeners.keys.contains { HAL.processIsRunningOutput($0) })
        guard now != active else { return }
        active = now
        onChange(now)
    }
}
