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
}

public final class Store: @unchecked Sendable {
    public let url: URL
    public private(set) var state: StoredState

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(StoredState.self, from: data) {
            state = decoded
        } else {
            state = StoredState()
            save()
        }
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
