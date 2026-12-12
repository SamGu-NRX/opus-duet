import DuetCore
import SwiftUI

enum Palette {
    static let accent = Color(red: 0.98, green: 0.42, blue: 0.29)
    static let listen = Color(red: 0.23, green: 0.62, blue: 0.98)
    static let card = Color.primary.opacity(0.05)
    static let hairline = Color.primary.opacity(0.08)
}

struct PressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct PopoverView: View {
    @ObservedObject var model: AppModel
    @State private var showAddress = false
    @State private var address = ""
    @State private var showTuning = false

    private var snap: Snapshot { model.snap }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)

            VStack(spacing: 10) {
                if model.soundSourceNeedsSetup { soundSourceBanner }
                if let notice = snap.notice { NoticeRow(text: notice) }
                if let pair = snap.pair { PairCard(pair: pair, model: model) }
                ShareCard(model: model)
            }
            .padding(.horizontal, 12)

            people
                .padding(.top, 14)

            Divider().overlay(Palette.hairline).padding(.top, 6)
            settings
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .frame(width: 320)
        .animation(.spring(duration: 0.28, bounce: 0.1), value: snap.pair)
        .animation(.spring(duration: 0.28, bounce: 0.1), value: snap.notice)
        .animation(.spring(duration: 0.28, bounce: 0.1), value: model.soundSourceNeedsSetup)
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 10) {
            DuetMark(level: snap.level, sharing: snap.sharing, listening: snap.role.isListening, muffle: snap.muffle)
                .frame(width: 34, height: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text("Duet").font(.system(size: 15, weight: .semibold))
                Text(model.statusLine)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.2), value: model.statusLine)
            }
            Spacer()
            Menu {
                Button("Connect by Address…") { showAddress.toggle() }
                Toggle("Open at Login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Divider()
                Button("Quit Duet") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private var soundSourceBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "slider.horizontal.3").foregroundStyle(Palette.accent).font(.system(size: 13, weight: .semibold))
            VStack(alignment: .leading, spacing: 6) {
                Text("Set up SoundSource").font(.system(size: 12, weight: .semibold))
                Text("SoundSource reroutes app audio, so Duet needs to be on its excluded list. SoundSource restarts once.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(model.settingUpSoundSource ? "Setting up…" : "Set Up") { model.setUpSoundSource() }
                    .controlSize(.small)
                    .disabled(model.settingUpSoundSource)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.accent.opacity(0.1)))
        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
    }

    // MARK: people

    private var people: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("People")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.bottom, 4)
            if snap.peers.isEmpty {
                EmptyPeople()
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
            } else {
                ForEach(snap.peers) { peer in
                    PeerRow(peer: peer, model: model)
                }
                .padding(.horizontal, 6)
            }
            if showAddress {
                HStack(spacing: 6) {
                    TextField("Name or address, like aidens-macbook-pro", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onSubmit(connect)
                    Button("Connect", action: connect).controlSize(.small).disabled(address.isEmpty)
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .transition(.opacity)
            }
        }
        .animation(.spring(duration: 0.3, bounce: 0.1), value: snap.peers.map(\.id))
    }

    private func connect() {
        model.node.addAddress(address)
        address = ""
        showAddress = false
    }

    // MARK: settings

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingRow(title: "Listen along", detail: "Play what a friend shares",
                       isOn: Binding(get: { snap.listenAlong }, set: { model.node.setListenAlong($0) }))
            SettingRow(title: "Muffle together", detail: "Soften speakers while anyone dictates",
                       isOn: Binding(get: { snap.muffleTogether }, set: { model.node.setMuffleTogether($0) }))
            Button {
                withAnimation(.spring(duration: 0.25, bounce: 0)) { showTuning.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(showTuning ? 90 : 0))
                    Text("Sound on \(snap.outputName.isEmpty ? "this Mac" : snap.outputName)")
                        .font(.system(size: 12))
                        .lineLimit(1)
                    Spacer()
                    if snap.delayMs > 0 {
                        Text(String(format: "%.0f ms behind live", snap.delayMs))
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showTuning { TuningPanel(model: model).transition(.opacity) }
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
    }
}

extension Role {
    var isListening: Bool { if case .listening = self { true } else { false } }
}

struct SettingRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Toggle(title, isOn: $isOn).labelsHidden()
        }
    }
}

struct NoticeRow: View {
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.card))
        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
    }
}

// MARK: share card

struct ShareCard: View {
    @ObservedObject var model: AppModel
    private var snap: Snapshot { model.snap }

    var body: some View {
        VStack(spacing: 8) {
            shareButton
            if case let .listening(host) = snap.role {
                ListeningStrip(name: model.short(model.name(host)), level: snap.level, muffle: snap.muffle) {
                    model.node.setListenAlong(false)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }
        }
        .animation(.spring(duration: 0.3, bounce: 0.1), value: snap.role)
    }

    private var shareButton: some View {
        Button {
            model.node.setSharing(!snap.sharing)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(snap.sharing ? Color.white.opacity(0.22) : Palette.accent.opacity(0.14))
                    Image(systemName: snap.sharing ? "stop.fill" : "dot.radiowaves.left.and.right")
                        .font(.system(size: snap.sharing ? 11 : 14, weight: .semibold))
                        .foregroundStyle(snap.sharing ? .white : Palette.accent)
                        .contentTransition(.symbolEffect(.replace))
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(snap.sharing ? "Sharing this Mac" : "Share this Mac’s audio")
                        .font(.system(size: 13, weight: .semibold))
                    Text(detail)
                        .font(.system(size: 11))
                        .opacity(0.75)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if snap.sharing, case .hosting = snap.role {
                    LevelBars(level: snap.level, tint: .white)
                }
            }
            .foregroundStyle(snap.sharing ? Color.white : Color.primary)
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(snap.sharing ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(Palette.card))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PressableStyle())
        .animation(.spring(duration: 0.3, bounce: 0.12), value: snap.sharing)
    }

    private var detail: String {
        switch snap.role {
        case .hosting: return "Everyone hears it in sync, \(Int(snap.delayMs.rounded())) ms behind live"
        case .waitingForListeners:
            if snap.captureBlocked != nil { return "Finish SoundSource setup to start" }
            return "Starts when a friend listens along"
        default:
            return "Your friends’ Macs play it in sync with yours"
        }
    }
}

struct ListeningStrip: View {
    let name: String
    let level: Float
    let muffle: Float
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            LevelBars(level: level, tint: Palette.listen)
            VStack(alignment: .leading, spacing: 1) {
                Text("Listening to \(name)").font(.system(size: 12, weight: .semibold))
                Text(muffle > 0.05 ? "Muffled while someone dictates" : "In sync")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 0)
            Button("Stop", action: stop).controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.listen.opacity(0.1)))
    }
}

// MARK: pairing

struct PairCard: View {
    let pair: PairPrompt
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 12, weight: .semibold))
            if let code = pair.code, pair.stage == .compareCode {
                HStack(spacing: 6) {
                    ForEach(Array(code.enumerated()), id: \.offset) { _, digit in
                        Text(String(digit))
                            .font(.system(size: 22, weight: .semibold, design: .rounded).monospacedDigit())
                            .frame(width: 34, height: 40)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                    }
                }
                Text("Pair only if \(model.short(pair.name))’s Mac shows the same code.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                switch pair.stage {
                case .compareCode where pair.incoming:
                    Button("Not Now") { model.node.respondToPair(pair.peer, accept: false) }.controlSize(.small)
                    Button("Pair") { model.node.respondToPair(pair.peer, accept: true) }
                        .controlSize(.small).keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent).tint(Palette.accent)
                case .compareCode:
                    Button("Cancel") { model.node.dismissPair() }.controlSize(.small)
                    Button("Codes Match") { model.node.respondToPair(pair.peer, accept: true) }
                        .controlSize(.small).keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent).tint(Palette.accent)
                case .waitingForReply:
                    Button("Cancel") { model.node.dismissPair() }.controlSize(.small)
                case .done, .declined:
                    EmptyView()
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Palette.card))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.accent.opacity(pair.stage == .compareCode ? 0.5 : 0), lineWidth: 1))
        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
    }

    private var title: String {
        let who = model.short(pair.name)
        switch pair.stage {
        case .waitingForReply: return pair.incoming ? "\(who) wants to pair" : "Asking \(who)…"
        case .compareCode: return pair.incoming ? "\(who) wants to pair" : "Check the code on \(who)’s Mac"
        case .done: return "Paired with \(who)"
        case .declined: return "\(who) didn’t pair"
        }
    }
}

// MARK: people rows

struct PeerRow: View {
    let peer: PeerSnapshot
    @ObservedObject var model: AppModel
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Avatar(name: model.short(peer.name), online: peer.online, tint: peer.sharing ? Palette.accent : Palette.listen)
            VStack(alignment: .leading, spacing: 1) {
                Text(peer.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(status).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if !peer.trusted {
                Button("Pair") { model.node.pair(with: peer.id) }
                    .controlSize(.small)
                    .disabled(model.snap.pair != nil)
            } else if peer.dictating {
                Image(systemName: "mic.fill").foregroundStyle(Palette.accent).symbolEffect(.pulse)
            } else if peer.sharing {
                Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(Palette.accent)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(hovering ? 0.05 : 0)))
        .onHover { hovering = $0 }
        .contextMenu {
            if peer.trusted { Button("Forget \(model.short(peer.name))", role: .destructive) { model.node.forget(peer.id) } }
        }
        .transition(.opacity)
    }

    private var status: String {
        guard peer.online else { return "Offline" }
        if !peer.trusted { return "Nearby · not paired" }
        if peer.dictating { return "Dictating" }
        if peer.sharing { return "Sharing" }
        if peer.listeningToMe { return "Listening to you" }
        if let rtt = peer.rttMs { return "Online · \(peer.route) · \(String(format: rtt < 10 ? "%.1f" : "%.0f", rtt)) ms" }
        return "Online · \(peer.route)"
    }
}

struct Avatar: View {
    let name: String
    let online: Bool
    let tint: Color
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Circle()
                .fill(tint.opacity(online ? 0.18 : 0.07))
                .overlay(Text(String(name.prefix(1)).uppercased()).font(.system(size: 12, weight: .semibold)).foregroundStyle(online ? tint : .secondary))
                .frame(width: 28, height: 28)
            Circle()
                .fill(online ? Color.green : Color.secondary.opacity(0.4))
                .frame(width: 8, height: 8)
                .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
        }
    }
}

struct EmptyPeople: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Looking for Macs running Duet").font(.system(size: 12, weight: .medium))
                Text("Nearby Macs show up on their own, even without shared Wi-Fi. Over Tailscale, they appear by name.")
                    .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: tuning

struct TuningPanel: View {
    @ObservedObject var model: AppModel
    @State private var nudge: Double = 0
    @State private var volume: Double = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Timing").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                Slider(value: $nudge, in: -250...400, step: 5) { editing in
                    if !editing { model.node.setNudge(ms: nudge) }
                }
                Text(nudge == 0 ? "0 ms" : String(format: "%+.0f ms", nudge))
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
            }
            Text("If this Mac sounds early, slide right. Bluetooth speakers like an Echo usually need +100 to +250 ms.")
                .font(.system(size: 10)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Volume").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                Slider(value: $volume, in: 0...1) { editing in
                    if !editing { model.node.setVolume(Float(volume)) }
                }
                Text("\(Int(volume * 100))%").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
            }
        }
        .controlSize(.small)
        .onAppear {
            nudge = model.snap.nudgeMs
            volume = Double(model.snap.volume)
        }
    }
}

// MARK: marks

/// Two overlapping circles: this Mac and a friend. They breathe with the audio actually playing.
struct DuetMark: View {
    let level: Float
    let sharing: Bool
    let listening: Bool
    let muffle: Float
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pulse = reduceMotion ? 0 : CGFloat(min(level, 1)) * 0.14
        ZStack {
            Circle()
                .fill(Palette.accent.opacity(sharing ? 1 : 0.85))
                .frame(width: 22, height: 22)
                .scaleEffect(1 + (sharing ? pulse : 0))
                .offset(x: -6)
            Circle()
                .fill(Palette.listen.opacity(0.78))
                .frame(width: 22, height: 22)
                .scaleEffect(1 + (listening ? pulse : 0))
                .offset(x: 6)
        }
        .blur(radius: CGFloat(muffle) * 2.5)
        .animation(.spring(duration: 0.18, bounce: 0), value: level)
        .animation(.easeOut(duration: 0.25), value: muffle)
        .accessibilityHidden(true)
    }
}

struct LevelBars: View {
    let level: Float
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<4) { i in
                Capsule()
                    .fill(tint)
                    .frame(width: 3, height: height(i))
            }
        }
        .frame(height: 16)
        .animation(.spring(duration: 0.2, bounce: 0), value: level)
        .accessibilityHidden(true)
    }

    private func height(_ i: Int) -> CGFloat {
        let shape: [CGFloat] = [0.55, 1, 0.75, 0.45]
        let l = reduceMotion ? (level > 0.01 ? 0.6 : 0) : CGFloat(min(level * 1.6, 1))
        return 4 + 12 * l * shape[i]
    }
}
