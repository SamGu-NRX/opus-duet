import CryptoKit
import Foundation

/// Two Macs agree on a key with X25519, then both show a four-digit code derived from it.
/// Matching codes mean no one in the middle swapped keys; every later message carries an HMAC of it.
public enum Pairing {
    public static func newKeyPair() -> Curve25519.KeyAgreement.PrivateKey { .init() }

    public static func sharedKey(mine: Curve25519.KeyAgreement.PrivateKey, theirs: Data, ids: (PeerID, PeerID)) throws -> SymmetricKey {
        let secret = try mine.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: theirs))
        let (a, b) = ids.0.raw < ids.1.raw ? ids : (ids.1, ids.0)
        var salt = Data()
        withUnsafeBytes(of: a.raw.littleEndian) { salt.append(contentsOf: $0) }
        withUnsafeBytes(of: b.raw.littleEndian) { salt.append(contentsOf: $0) }
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data("opus-duet pair v1".utf8), outputByteCount: 32)
    }

    public static func code(_ key: SymmetricKey) -> String {
        let mac = Array(HMAC<SHA256>.authenticationCode(for: Data("code".utf8), using: key))
        let n = (UInt32(mac[0]) << 24 | UInt32(mac[1]) << 16 | UInt32(mac[2]) << 8 | UInt32(mac[3])) % 10000
        return String(format: "%04u", n)
    }

    public static func commitment(_ publicKey: Data) -> Data {
        Data(SHA256.hash(data: Data("opus-duet commit".utf8) + publicKey))
    }

    public static func proof(_ key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data("confirm".utf8), using: key).prefix(8))
    }
}
