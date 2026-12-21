// The encryption between the Mac and the phone. The phone's half is ClipCrypto.kt in
// github.com/Tcord360/PhotoSync; README.md describes the protocol both follow.
//
// Pairing: a P-256 key exchange that people check on both screens, by comparing a 6-digit code.
// Every connection after that: AES-256-GCM with fresh keys derived from the paired key.

import CryptoKit
import Foundation

enum ClipCryptoError: Error { case badPeerKey, badCommitment, badFrame }

enum ClipCrypto {
    static func randomBytes(_ count: Int) -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    static func sha256(_ parts: Data...) -> Data {
        var hash = SHA256()
        for p in parts { hash.update(data: p) }
        return Data(hash.finalize())
    }

    static func hkdf(_ key: Data, salt: Data, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: key), salt: salt,
                               info: Data(info.utf8), outputByteCount: 32)
    }

    /// The phone sends this before it sees the Mac's key, so nobody in between can pick
    /// a key that makes the two codes match.
    static func commitment(phoneKey: Data, phoneNonce: Data) -> Data {
        sha256(Data("macclip-commit".utf8), phoneKey, phoneNonce)
    }

    /// The code both screens show. If they're equal, nobody sits in between.
    static func code(phoneKey: Data, macKey: Data, phoneNonce: Data, macNonce: Data) -> String {
        let h = sha256(Data("macclip-sas".utf8), phoneKey, macKey, phoneNonce, macNonce)
        let n = h.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return String(format: "%06llu", n % 1_000_000)
    }

    static func pairKey(mine: P256.KeyAgreement.PrivateKey, phoneKey: Data, macKey: Data,
                        phoneNonce: Data, macNonce: Data) throws -> Data {
        guard let peer = try? P256.KeyAgreement.PublicKey(x963Representation: phoneKey) else {
            throw ClipCryptoError.badPeerKey
        }
        let shared = try mine.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
        let salt = sha256(phoneKey, macKey, phoneNonce, macNonce)
        return hkdf(shared, salt: salt, info: "macclip-pair").withUnsafeBytes { Data($0) }
    }
}

/// One connection's encryption. Each direction has its own key and counts its messages,
/// so a recorded or reordered message doesn't decrypt.
struct ClipChannel {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    /// The Mac's end of the channel.
    init(pairKey: Data, phoneNonce: Data, macNonce: Data) {
        let salt = phoneNonce + macNonce
        sendKey = ClipCrypto.hkdf(pairKey, salt: salt, info: "macclip m2p")
        receiveKey = ClipCrypto.hkdf(pairKey, salt: salt, info: "macclip p2m")
    }

    private static func nonce(_ counter: UInt64) throws -> AES.GCM.Nonce {
        var data = Data(count: 4)
        withUnsafeBytes(of: counter.bigEndian) { data.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: data)
    }

    mutating func seal(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: sendKey, nonce: Self.nonce(sent))
        sent += 1
        return box.ciphertext + box.tag
    }

    mutating func open(_ frame: Data) throws -> Data {
        guard frame.count >= 16 else { throw ClipCryptoError.badFrame }
        let box = try AES.GCM.SealedBox(nonce: Self.nonce(received),
                                        ciphertext: frame.dropLast(16), tag: frame.suffix(16))
        let plain = try AES.GCM.open(box, using: receiveKey)
        received += 1
        return plain
    }
}

/// A message inside the encryption: a small JSON header, then the raw text or picture.
struct ClipMessage {
    var header: [String: Any]
    var payload = Data()

    var type: String { header["t"] as? String ?? "" }

    func encoded() -> Data {
        let json = (try? JSONSerialization.data(withJSONObject: header)) ?? Data("{}".utf8)
        var out = Data()
        withUnsafeBytes(of: UInt32(json.count).bigEndian) { out.append(contentsOf: $0) }
        return out + json + payload
    }

    init(_ header: [String: Any], payload: Data = Data()) {
        self.header = header
        self.payload = payload
    }

    init(decoding input: Data) throws {
        let data = Data(input)  // indices from 0
        guard data.count >= 4 else { throw ClipCryptoError.badFrame }
        let length = data.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard length <= data.count - 4,
              let json = try? JSONSerialization.jsonObject(with: data[4..<(4 + length)]) as? [String: Any]
        else { throw ClipCryptoError.badFrame }
        header = json
        payload = Data(data[(4 + length)...])
    }
}
