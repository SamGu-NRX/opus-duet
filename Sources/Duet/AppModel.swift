import AppKit
import DuetCore
import ServiceManagement
import SystemConfiguration
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var snap = Snapshot()
    @Published private(set) var soundSourceNeedsSetup = false
    @Published private(set) var settingUpSoundSource = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    let node: Node
    let bundleID = Bundle.main.bundleIdentifier ?? "com.samgu.opusduet"
    var onIncomingPair: (() -> Void)?
    var onRoleChange: ((Role, Bool) -> Void)?
    private var watch: Timer?

    /// A model frozen on one snapshot, for rendering screenshots of each state.
    init(preview: Snapshot, soundSource: Bool = false) {
        node = Node(config: NodeConfig(name: preview.name, storeURL: URL(fileURLWithPath: NSTemporaryDirectory() + "duet-preview.json")))
        snap = preview
        soundSourceNeedsSetup = soundSource
    }

    init() {
        let name = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
        node = Node(config: NodeConfig(name: name))
        node.onSnapshot = { [weak self] s in
            Task { @MainActor in self?.apply(s) }
        }
        node.start()
        checkSoundSource()
        watch = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkSoundSource() }
        }
    }

    private func apply(_ s: Snapshot) {
        let newIncoming = s.pair?.incoming == true && s.pair?.stage == .compareCode
            && !(snap.pair?.peer == s.pair?.peer && snap.pair?.stage == .compareCode)
        let roleChanged = s.role != snap.role || (s.muffle > 0.05) != (snap.muffle > 0.05)
        snap = s
        if newIncoming { onIncomingPair?() }
        if roleChanged { onRoleChange?(s.role, s.muffle > 0.05) }
    }

    func checkSoundSource() {
        guard !settingUpSoundSource else { return }
        let needs = SoundSourceSetup.needsSetup(bundleID)
        if needs != soundSourceNeedsSetup || snap.captureBlocked == nil && needs {
            soundSourceNeedsSetup = needs
            node.setCaptureBlocked(needs ? "SoundSource needs one setup step before Duet can share or muffle." : nil)
        }
    }

    func setUpSoundSource() {
        settingUpSoundSource = true
        node.setCaptureBlocked("Setting up SoundSource…")
        Task {
            _ = await SoundSourceSetup.addExclusion(bundleID: bundleID, appURL: Bundle.main.bundleURL)
            // SoundSource rebuilds its own taps as it relaunches; tapping during that stalled coreaudiod once.
            try? await Task.sleep(for: .seconds(4))
            settingUpSoundSource = false
            checkSoundSource()
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Duet: login item: \(error)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: derived text

    func name(_ id: PeerID) -> String { snap.peers.first { $0.id == id }?.name ?? "a friend" }

    var friendsOnline: [PeerSnapshot] { snap.peers.filter { $0.trusted && $0.online } }

    var statusLine: String {
        if snap.muffle > 0.05, let who = snap.peers.first(where: { $0.dictating }) { return "Muffled while \(short(who.name)) talks" }
        switch snap.role {
        case .hosting:
            let names = snap.peers.filter(\.listeningToMe).map { short($0.name) }
            return "In sync with " + ListFormatter.localizedString(byJoining: names)
        case .waitingForListeners:
            return friendsOnline.isEmpty ? "Sharing when a friend comes online" : "Sharing. Waiting for a listener"
        case let .listening(host):
            return "Playing \(short(name(host)))’s audio"
        case .muffling:
            return "Muffled"
        case .idle:
            switch friendsOnline.count {
            case 0: return snap.peers.contains(where: \.trusted) ? "Friends are offline" : "Not paired yet"
            case 1: return "\(short(friendsOnline[0].name)) is online"
            default: return "\(friendsOnline.count) friends online"
            }
        }
    }

    func short(_ name: String) -> String {
        for suffix in ["’s MacBook Pro", "'s MacBook Pro", "’s MacBook Air", "'s MacBook Air", "’s Mac mini", "'s Mac mini", "’s iMac", "'s iMac", "’s Mac", "'s Mac"] where name.hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        return name
    }
}
