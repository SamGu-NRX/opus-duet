import AppKit
import Foundation

/// SoundSource reroutes every app's audio through its own process. If it reroutes Duet's playback
/// too, Duet's tap hears its own output and loops it. SoundSource's "Excluded Applications" list
/// fixes that; this adds Duet to it the way SuperWhisper does for its Muffle.
public enum SoundSourceSetup {
    static var domain: CFString { "com.rogueamoeba.soundsource" as CFString }
    static var key: CFString { "SSAudioExclusions" as CFString }
    static let bundleID = "com.rogueamoeba.soundsource"

    public static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    public static func isExcluded(_ ourBundleID: String) -> Bool {
        CFPreferencesAppSynchronize(domain)
        let list = CFPreferencesCopyAppValue(key, domain) as? [[String: Any]] ?? []
        return list.contains { ($0["bundleid"] as? String) == ourBundleID }
    }

    /// Needs setup only when SoundSource is running and doesn't yet skip Duet.
    public static func needsSetup(_ ourBundleID: String) -> Bool {
        isRunning && !isExcluded(ourBundleID)
    }

    /// Quits SoundSource, adds Duet to its exclusions, and reopens it.
    public static func addExclusion(bundleID ours: String, appURL: URL) async -> Bool {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        let soundSourceURL = running.first?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        for app in running { app.terminate() }
        for _ in 0..<50 where running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        CFPreferencesAppSynchronize(domain)
        var list = CFPreferencesCopyAppValue(key, domain) as? [[String: Any]] ?? []
        list.removeAll { ($0["bundleid"] as? String) == ours }
        list.append(["bundleid": ours, "fileref": ["path": appURL.path, "pathType": "root"]])
        CFPreferencesSetAppValue(key, list as CFArray, domain)
        CFPreferencesAppSynchronize(domain)
        if let soundSourceURL {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: soundSourceURL, configuration: config)
        }
        return isExcluded(ours)
    }
}
