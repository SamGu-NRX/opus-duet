import CryptoKit
import Foundation

/// What Duet remembers between launches: who it is, whom it trusts, and the user's settings.
public struct StoredState: Codable, Sendable {
    public struct Friend: Codable, Sendable {
        public var name: String
        public var key: Data
        public var lastAddress: String?
    }

    public var id = PeerID.random()
    public var friends: [UInt64: Friend] = [:]
    public var listenAlong = true
    public var muffleTogether = true
    public var nudgeMsByDevice: [String: Double] = [:]
    public var manualAddresses: [String] = []
    public var volume: Float = 1.0

    public init() {}

    /// Fields missing from an older file keep their defaults, so adding a setting never wipes
    /// someone's identity and friends.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fresh = StoredState()
        id = try c.decode(PeerID.self, forKey: .id)
        friends = try c.decodeIfPresent([UInt64: Friend].self, forKey: .friends) ?? fresh.friends
        listenAlong = try c.decodeIfPresent(Bool.self, forKey: .listenAlong) ?? fresh.listenAlong
        muffleTogether = try c.decodeIfPresent(Bool.self, forKey: .muffleTogether) ?? fresh.muffleTogether
        nudgeMsByDevice = try c.decodeIfPresent([String: Double].self, forKey: .nudgeMsByDevice) ?? fresh.nudgeMsByDevice
        manualAddresses = try c.decodeIfPresent([String].self, forKey: .manualAddresses) ?? fresh.manualAddresses
        volume = try c.decodeIfPresent(Float.self, forKey: .volume) ?? fresh.volume
    }
}

public final class Store: @unchecked Sendable {
    public let url: URL
    public private(set) var state: StoredState

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url) {
            if let decoded = try? JSONDecoder().decode(StoredState.self, from: data) {
                state = decoded
                return
            }
            // Keep an unreadable file for recovery instead of overwriting the user's friends.
            do {
                try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
            } catch {
                state = StoredState()
                return
            }
        }
        state = StoredState()
        save()
    }

    public static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Opus Duet", isDirectory: true).appendingPathComponent("state.json")
    }

    public func update(_ change: (inout StoredState) -> Void) {
        change(&state)
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    func key(for peer: PeerID) -> SymmetricKey? {
        state.friends[peer.raw].map { SymmetricKey(data: $0.key) }
    }
}
