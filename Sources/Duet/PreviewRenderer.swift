import AppKit
import DuetCore
import SwiftUI

/// Renders the popover in each state to PNGs (`Duet --render <dir>`), for review and the README.
@MainActor
enum PreviewRenderer {
    static func renderAll(to dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let aiden = PeerSnapshot(id: PeerID(raw: 2), name: "Aiden’s MacBook Pro", trusted: true, online: true, sharing: false, dictating: false,
                                 listeningToMe: false, rttMs: 3.4, route: "Peer-to-peer Wi-Fi")
        let nearby = PeerSnapshot(id: PeerID(raw: 3), name: "Maya’s MacBook Air", trusted: false, online: true, sharing: false, dictating: false,
                                  listeningToMe: false, rttMs: nil, route: "Local network")
        var base = Snapshot()
        base.name = "Sam’s MacBook Pro"
        base.outputName = "MacBook Pro Speakers"

        var empty = base
        empty.peers = []

        var idle = base
        idle.peers = [aiden, nearby]

        var pairing = base
        pairing.peers = [nearby]
        pairing.pair = PairPrompt(peer: nearby.id, name: nearby.name, code: "4821", incoming: true, stage: .compareCode)

        var hosting = base
        hosting.sharing = true
        hosting.role = .hosting(listeners: 1)
        hosting.delayMs = 96
        hosting.level = 0.55
        var listening = aiden
        listening.listeningToMe = true
        hosting.peers = [listening]

        var listen = base
        var sharer = aiden
        sharer.sharing = true
        listen.peers = [sharer]
        listen.role = .listening(aiden.id)
        listen.delayMs = 96
        listen.level = 0.4

        var muffled = listen
        var dictating = sharer
        dictating.dictating = true
        muffled.peers = [dictating]
        muffled.muffle = 1

        let states: [(String, Snapshot, Bool)] = [
            ("1-empty", empty, false), ("2-idle", idle, false), ("3-pair", pairing, false), ("4-hosting", hosting, false),
            ("5-listening", listen, false), ("6-muffled", muffled, false), ("7-soundsource", idle, true),
        ]
        for (name, snap, soundSource) in states {
            for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
                let view = PopoverView(model: AppModel(preview: snap, soundSource: soundSource))
                    .background(scheme == .dark ? Color(white: 0.16) : Color(white: 0.97))
                    .environment(\.colorScheme, scheme)
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                let size = host.fittingSize
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
                window.appearance = host.appearance
                window.contentView = host
                host.frame = NSRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                guard let png = rep.representation(using: .png, properties: [:]) else { continue }
                try? png.write(to: URL(fileURLWithPath: "\(dir)/\(name)-\(suffix).png"))
            }
        }
    }
}
