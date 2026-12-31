import Foundation
import CryptoKit

/// Parses supported private-key files for import to the device.
/// Supports two file formats:
///   1) PEM SEC1 / PKCS#8 — `-----BEGIN EC PRIVATE KEY-----` or
///      `-----BEGIN PRIVATE KEY-----` for P-256 and P-384 via CryptoKit.
///   2) OpenSSH unencrypted — `-----BEGIN OPENSSH PRIVATE KEY-----`.
///      Supports Ed25519, P-256 and P-384 using the OpenSSH binary layout.
/// Encrypted OpenSSH (passphrase-protected) is rejected with a clear error —
/// user must run `ssh-keygen -p -N '' -f keyfile` to strip the passphrase first.
enum SSHKeyImporter {

    enum ImportError: Error, LocalizedError {
        case fileReadFailed
        case unrecognizedFormat
        case unsupportedKeyType(String)  // e.g. "ssh-ed25519", "ssh-rsa"
        case encryptedKey                 // passphrase required, not supported
        case parseFailed(String)
        case invalidScalar

        /// Surfaced verbatim in an NSAlert (SettingsTabViews.importSSHKey),
        /// so every branch must be localized. The `parseFailed` payload is
        /// deliberately left as English technical detail — it names file
        /// format internals, not UI copy.
        var errorDescription: String? {
            switch self {
            case .fileReadFailed:
                return "ssh.import.error.fileread".localized
            case .unrecognizedFormat:
                return "ssh.import.error.format".localized
            case .unsupportedKeyType(let t):
                return String(format: "ssh.import.error.keytype".localized, t)
            case .encryptedKey:
                return "ssh.import.error.encrypted".localized
            case .parseFailed(let detail):
                return String(format: "ssh.import.error.parse".localized, detail)
            case .invalidScalar:
                return "ssh.import.error.scalar".localized
            }
        }
    }

    struct ImportedKey {
        let algorithm: SSHKeyAlgorithm
        let privateKeyRaw: Data
        let publicKeyRaw: Data
        var openSSHFingerprint: String {
            let blob = SSHKeyCache.buildSSHPublicKeyBlob(publicKey: publicKeyRaw,
                                                         algorithm: algorithm)
            return SSHKeyCache.computeFingerprint(blob: blob)
        }
    }

    static func parse(fileURL: URL) throws -> ImportedKey {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            throw ImportError.fileReadFailed
        }
        return try parse(text: text)
    }

    static func parse(text: String) throws -> ImportedKey {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.contains("-----BEGIN OPENSSH PRIVATE KEY-----") {
            return try parseOpenSSH(text: trimmed)
        }
        if trimmed.contains("-----BEGIN EC PRIVATE KEY-----")
            || trimmed.contains("-----BEGIN PRIVATE KEY-----") {
            return try parsePEM(text: trimmed)
        }
        throw ImportError.unrecognizedFormat
    }

    // MARK: - PEM (SEC1 / PKCS#8) via CryptoKit

    private static func parsePEM(text: String) throws -> ImportedKey {
        if let key = try? P256.Signing.PrivateKey(pemRepresentation: text) {
            return ImportedKey(algorithm: .p256,
                               privateKeyRaw: key.rawRepresentation,
                               publicKeyRaw: key.publicKey.rawRepresentation)
        }
        if let key = try? P384.Signing.PrivateKey(pemRepresentation: text) {
            return ImportedKey(algorithm: .p384,
                               privateKeyRaw: key.rawRepresentation,
                               publicKeyRaw: key.publicKey.rawRepresentation)
        }
        do {
            let key = try P256.Signing.PrivateKey(pemRepresentation: text)
            return ImportedKey(
                algorithm: .p256,
                privateKeyRaw: key.rawRepresentation,
                publicKeyRaw: key.publicKey.rawRepresentation
            )
        } catch {
            throw ImportError.parseFailed("PEM: \(error.localizedDescription)")
        }
    }

    // MARK: - OpenSSH binary parser

    /// OpenSSH unencrypted private key file layout (PROTOCOL.key):
    ///   "openssh-key-v1\0"           (15 bytes)
    ///   string ciphername            ("none" for unencrypted)
    ///   string kdfname               ("none")
    ///   string kdfoptions            (empty)
    ///   uint32 num_keys              (always 1 for ssh-keygen output)
    ///   string public_key_blob
    ///   string encrypted_section
    /// For ciphername="none" the encrypted_section is plaintext:
    ///   uint32 check1, uint32 check2 (must match)
    ///   keytype-specific public and private fields
    ///   string comment
    ///   padding (1, 2, 3, ...)
    private static func parseOpenSSH(text: String) throws -> ImportedKey {
        // Strip PEM headers + whitespace, base64-decode
        let lines = text.components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("-----") }
            .joined()
            .filter { !$0.isWhitespace }
        guard let blob = Data(base64Encoded: lines) else {
            throw ImportError.parseFailed("base64 decode failed")
        }

        var p = ByteReader(blob)
        let magic = p.read(15)
        guard magic == Data("openssh-key-v1\0".utf8) else {
            throw ImportError.parseFailed("magic is not openssh-key-v1")
        }
        let cipher = try p.readSSHString()
        let kdf = try p.readSSHString()
        _ = try p.readSSHString()  // kdfoptions

        guard cipher == Data("none".utf8) else {
            throw ImportError.encryptedKey
        }
        guard kdf == Data("none".utf8) else {
            throw ImportError.encryptedKey
        }

        let numKeys = try p.readUInt32()
        guard numKeys == 1 else {
            throw ImportError.parseFailed("num_keys=\(numKeys) (expected 1)")
        }

        // Public key blob — peek the type for early type-mismatch detection
        let pubBlob = try p.readSSHString()
        var pp = ByteReader(pubBlob)
        let keyType = try pp.readSSHString()
        let keyTypeStr = String(data: keyType, encoding: .utf8) ?? "?"
        guard ["ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ssh-ed25519"]
            .contains(keyTypeStr) else {
            throw ImportError.unsupportedKeyType(keyTypeStr)
        }

        // Encrypted section (plaintext when cipher="none")
        let priv = try p.readSSHString()
        var pr = ByteReader(priv)
        let check1 = try pr.readUInt32()
        let check2 = try pr.readUInt32()
        guard check1 == check2 else {
            throw ImportError.parseFailed("check int mismatch")
        }
        let keyType2 = try pr.readSSHString()
        guard String(data: keyType2, encoding: .utf8) == keyTypeStr else {
            throw ImportError.parseFailed("inner key type mismatch")
        }
        switch keyTypeStr {
        case "ssh-ed25519":
            let publicKey = try pr.readSSHString()
            let privateKey = try pr.readSSHString()
            guard publicKey.count == 32, privateKey.count == 64,
                  privateKey.suffix(32) == publicKey else {
                throw ImportError.parseFailed("invalid Ed25519 public/private key lengths")
            }
            let seed = privateKey.prefix(32)
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
                  key.publicKey.rawRepresentation == publicKey else {
                throw ImportError.invalidScalar
            }
            return ImportedKey(algorithm: .ed25519,
                               privateKeyRaw: Data(seed), publicKeyRaw: publicKey)
        case "ecdsa-sha2-nistp256":
            return try parseECDSA(pr, curveName: "nistp256", algorithm: .p256)
        default:
            return try parseECDSA(pr, curveName: "nistp384", algorithm: .p384)
        }
    }

    private static func parseECDSA(_ reader: ByteReader, curveName: String,
                                   algorithm: SSHKeyAlgorithm) throws -> ImportedKey {
        var pr = reader
        let curve = try pr.readSSHString()
        guard String(data: curve, encoding: .utf8) == curveName else {
            throw ImportError.parseFailed("curve != \(curveName)")
        }
        let coordinateSize = algorithm == .p256 ? 32 : 48
        let q = try pr.readSSHString()
        guard q.count == 1 + coordinateSize * 2, q.first == 0x04 else {
            throw ImportError.parseFailed("Q is not in uncompressed form")
        }
        let publicKey = q.subdata(in: 1..<q.count)
        let scalar = try pr.readSSHString()
        let privateKey: Data
        if scalar.count == coordinateSize + 1 && scalar.first == 0 {
            privateKey = scalar.dropFirst()
        } else if scalar.count <= coordinateSize {
            privateKey = Data(repeating: 0, count: coordinateSize - scalar.count) + scalar
        } else {
            throw ImportError.parseFailed("unexpected private scalar length (\(scalar.count)B)")
        }
        let matches: Bool
        switch algorithm {
        case .p256:
            matches = (try? P256.Signing.PrivateKey(rawRepresentation: privateKey))?
                .publicKey.rawRepresentation == publicKey
        case .p384:
            matches = (try? P384.Signing.PrivateKey(rawRepresentation: privateKey))?
                .publicKey.rawRepresentation == publicKey
        case .ed25519:
            matches = false
        }
        guard matches else {
            throw ImportError.parseFailed("private key does not match its public key")
        }
        return ImportedKey(algorithm: algorithm, privateKeyRaw: privateKey,
                           publicKeyRaw: publicKey)
    }
}

// MARK: - Tiny binary reader

private struct ByteReader {
    let data: Data
    var offset: Int

    init(_ data: Data) {
        self.data = data
        self.offset = data.startIndex
    }

    mutating func read(_ n: Int) -> Data {
        let end = offset + n
        let slice = data.subdata(in: offset..<min(end, data.endIndex))
        offset = end
        return slice
    }

    mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= data.endIndex else {
            throw SSHKeyImporter.ImportError.parseFailed("ran out of bytes")
        }
        let b = data[offset..<(offset + 4)]
        offset += 4
        return UInt32(b[b.startIndex]) << 24
             | UInt32(b[b.startIndex + 1]) << 16
             | UInt32(b[b.startIndex + 2]) << 8
             | UInt32(b[b.startIndex + 3])
    }

    mutating func readSSHString() throws -> Data {
        let len = Int(try readUInt32())
        guard offset + len <= data.endIndex else {
            throw SSHKeyImporter.ImportError.parseFailed("string length out of range")
        }
        let s = data.subdata(in: offset..<(offset + len))
        offset += len
        return s
    }
}
