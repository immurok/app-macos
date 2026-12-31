import XCTest
import CryptoKit
@testable import immurokApp

final class SSHKeySupportTests: XCTestCase {

    func testPublicKeyBlobsUseAlgorithmSpecificSSHEncoding() throws {
        let p384 = Data(repeating: 0x11, count: 96)
        let p384Blob = SSHKeyCache.buildSSHPublicKeyBlob(publicKey: p384, algorithm: .p384)
        XCTAssertEqual(try XCTUnwrap(p384Blob.readSSHString(at: 0)?.0), Data("ecdsa-sha2-nistp384".utf8))
        XCTAssertEqual(try XCTUnwrap(p384Blob.readSSHString(at: 23)?.0), Data("nistp384".utf8))

        let ed = Data(repeating: 0x22, count: 32)
        let edBlob = SSHKeyCache.buildSSHPublicKeyBlob(publicKey: ed, algorithm: .ed25519)
        XCTAssertEqual(try XCTUnwrap(edBlob.readSSHString(at: 0)?.0), Data("ssh-ed25519".utf8))
        XCTAssertEqual(SSHKeyCache.formatOpenSSHPublicKey(blob: edBlob, comment: "test"),
                       "ssh-ed25519 \(edBlob.base64EncodedString()) test")
    }

    func testLegacyCacheEntryWithoutAlgorithmDecodesAsP256() throws {
        struct LegacyEntry: Encodable {
            let index = 2
            let name = "legacy"
            let publicKeyBlob = Data([1, 2, 3])
            let fingerprint = "SHA256:test"
        }
        let encoded = try JSONEncoder().encode(LegacyEntry())
        let decoded = try JSONDecoder().decode(SSHKeyCacheEntry.self, from: encoded)
        XCTAssertEqual(decoded.algorithm, .p256)
        XCTAssertEqual(decoded.index, 2)
    }

    func testImportsOpenSSHEd25519() throws {
        let seed = Data(repeating: 0x31, count: 32)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let publicKey = key.publicKey.rawRepresentation
        let privateFields = sshString("ssh-ed25519") + sshString(publicKey)
            + sshString(seed + publicKey) + sshString("test") + Data([1, 2, 3, 4])
        let text = makeOpenSSH(type: "ssh-ed25519", publicFields: sshString(publicKey),
                               privateFields: privateFields)

        let imported = try SSHKeyImporter.parse(text: text)
        XCTAssertEqual(imported.algorithm, .ed25519)
        XCTAssertEqual(imported.privateKeyRaw, seed)
        XCTAssertEqual(imported.publicKeyRaw, publicKey)
    }

    func testImportsOpenSSHP384AndPEM() throws {
        let key = P384.Signing.PrivateKey()
        var scalar = key.rawRepresentation
        if scalar.first! & 0x80 != 0 { scalar = Data([0]) + scalar }
        var point = Data([0x04])
        point.append(key.publicKey.rawRepresentation)
        let publicFields = sshString("ecdsa-sha2-nistp384") + sshString("nistp384")
            + sshString(point)
        let privateFields = sshString("ecdsa-sha2-nistp384") + sshString("nistp384")
            + sshString(point) + sshString(scalar) + sshString("test") + Data([1, 2, 3, 4])
        let text = makeOpenSSH(type: "ecdsa-sha2-nistp384", publicFields: publicFields,
                               privateFields: privateFields)
        let imported = try SSHKeyImporter.parse(text: text)
        XCTAssertEqual(imported.algorithm, .p384)
        XCTAssertEqual(imported.privateKeyRaw, key.rawRepresentation)
        XCTAssertEqual(imported.publicKeyRaw, key.publicKey.rawRepresentation)

        let pemImported = try SSHKeyImporter.parse(text: key.pemRepresentation)
        XCTAssertEqual(pemImported.algorithm, .p384)
        XCTAssertEqual(pemImported.privateKeyRaw, key.rawRepresentation)
    }

    func testImportsExistingOpenSSHP256Format() throws {
        let key = P256.Signing.PrivateKey()
        var scalar = key.rawRepresentation
        if scalar.first! & 0x80 != 0 { scalar = Data([0]) + scalar }
        var point = Data([0x04])
        point.append(key.publicKey.rawRepresentation)
        let fields = sshString("ecdsa-sha2-nistp256") + sshString("nistp256")
            + sshString(point) + sshString(scalar) + sshString("test") + Data([1, 2, 3, 4])
        let text = makeOpenSSH(type: "ecdsa-sha2-nistp256",
                               publicFields: sshString("nistp256") + sshString(point),
                               privateFields: fields)

        let imported = try SSHKeyImporter.parse(text: text)
        XCTAssertEqual(imported.algorithm, .p256)
        XCTAssertEqual(imported.privateKeyRaw, key.rawRepresentation)
        XCTAssertEqual(imported.publicKeyRaw, key.publicKey.rawRepresentation)
    }

    private func sshString(_ data: Data) -> Data {
        var result = Data()
        result.appendSSHString(data)
        return result
    }

    private func sshString(_ string: String) -> Data {
        sshString(Data(string.utf8))
    }

    private func makeOpenSSH(type: String, publicFields: Data, privateFields: Data) -> String {
        var publicBlob = sshString(type)
        publicBlob.append(publicFields)
        var privateBlock = Data()
        privateBlock.appendSSHUInt32(0x12345678)
        privateBlock.appendSSHUInt32(0x12345678)
        privateBlock.append(privateFields)

        var file = Data("openssh-key-v1\0".utf8)
        file.append(sshString("none"))
        file.append(sshString("none"))
        file.append(sshString(Data()))
        file.appendSSHUInt32(1)
        file.append(sshString(publicBlob))
        file.append(sshString(privateBlock))
        return "-----BEGIN OPENSSH PRIVATE KEY-----\n"
            + file.base64EncodedString()
            + "\n-----END OPENSSH PRIVATE KEY-----"
    }
}
