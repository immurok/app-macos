/*
 * SSHKeyCache.swift - SSH public key cache for SSH Agent
 *
 * Caches SSH public keys from device in ~/.immurok/ssh_keys.json
 * Private keys never leave the device; only public keys are cached.
 *
 * Legacy P-256 entries store name[16]+pubkey[64]+privkey[32]; extended entries
 * store the algorithm-specific key material. Sync uses KEY_INFO + KEY_READ.
 */

import Foundation
import CryptoKit
import AuthInjectionKit

enum SSHKeyAlgorithm: UInt8, Codable, CaseIterable {
    case p256 = 0
    case p384 = 1
    case ed25519 = 2

    var sshKeyType: String {
        switch self {
        case .p256: return "ecdsa-sha2-nistp256"
        case .p384: return "ecdsa-sha2-nistp384"
        case .ed25519: return "ssh-ed25519"
        }
    }

    var publicKeySize: Int {
        switch self {
        case .p256: return 64
        case .p384: return 96
        case .ed25519: return 32
        }
    }
}

// MARK: - Cache Entry

struct SSHKeyCacheEntry: Codable {
    let index: Int           // Device-side keystore idx
    let name: String         // 16B name from device
    let publicKeyBlob: Data  // SSH wire-format public key blob
    let fingerprint: String  // SHA256:base64 fingerprint (of SSH blob)
    let algorithm: SSHKeyAlgorithm

    init(index: Int, name: String, publicKeyBlob: Data, fingerprint: String,
         algorithm: SSHKeyAlgorithm = .p256) {
        self.index = index
        self.name = name
        self.publicKeyBlob = publicKeyBlob
        self.fingerprint = fingerprint
        self.algorithm = algorithm
    }

    private enum CodingKeys: String, CodingKey {
        case index, name, publicKeyBlob, fingerprint, algorithm
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        name = try container.decode(String.self, forKey: .name)
        publicKeyBlob = try container.decode(Data.self, forKey: .publicKeyBlob)
        fingerprint = try container.decode(String.self, forKey: .fingerprint)
        algorithm = try container.decodeIfPresent(SSHKeyAlgorithm.self, forKey: .algorithm) ?? .p256
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(index, forKey: .index)
        try container.encode(name, forKey: .name)
        try container.encode(publicKeyBlob, forKey: .publicKeyBlob)
        try container.encode(fingerprint, forKey: .fingerprint)
        try container.encode(algorithm, forKey: .algorithm)
    }
}

/// On-disk cache wrapper that pairs entries with the firmware digest used to
/// validate them. Older caches without checksum decode with checksum=0.
private struct SSHCacheFile: Codable {
    var entries: [SSHKeyCacheEntry]
    var count: Int
    var checksum: UInt32
}

// MARK: - SSH Key Cache

class SSHKeyCache {

    static let shared = SSHKeyCache()

    private var _entries: [SSHKeyCacheEntry] = []
    private var _checksum: UInt32 = 0
    private var _count: Int = 0
    private let lock = NSLock()
    private let cacheURL: URL

    var entries: [SSHKeyCacheEntry] {
        lock.lock()
        defer { lock.unlock() }
        return _entries
    }

    /// Last firmware-reported checksum (0 = invalid / never synced).
    /// Used by AppViewModel to mirror SSH digest into KeyNameCache without
    /// re-doing the BLE fetch.
    var checksum: UInt32 {
        lock.lock()
        defer { lock.unlock() }
        return _checksum
    }

    private init() {
        let immurokDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".immurok")
        try? FileManager.default.createDirectory(at: immurokDir, withIntermediateDirectories: true)
        cacheURL = immurokDir.appendingPathComponent("ssh_keys.json")
        loadFromDisk()
    }

    // MARK: - Public API

    /// Sync cache with device. First fetches (count, checksum) — short BLE
    /// round-trip — and only does the full per-entry KEY_READ chain if the
    /// digest doesn't match what we already have on disk.
    func sync(force: Bool = false, completion: @escaping () -> Void) {
        let ble = BLEManager.shared
        guard ble.deviceState.isConnected else {
            completion()
            return
        }

        // Mid-maintenance the digest is guaranteed stale and a full refetch
        // would interleave with the mutation batch — serve current cache.
        // (Same guard as KeyNameCache.syncCategory.)
        if !force && DeviceActivityCoordinator.shared.currentActivity == .keystoreMaintenance {
            NSLog("SSHKeyCache: maintenance in flight, skip sync")
            completion()
            return
        }

        ble.getKeyCountAndChecksum(cat: .ssh) { [weak self] count, checksum in
            guard let self = self else { completion(); return }

            self.lock.lock()
            let cachedCount = self._count
            let cachedChecksum = self._checksum
            self.lock.unlock()

            // Cache hit: same count and (non-zero, matching) checksum → reuse.
            // count=0 short-circuit too — nothing to compare against.
            let bothEmpty = (count == 0 && cachedCount == 0)
            let bothNonEmpty = (count > 0 && checksum != 0
                                && cachedChecksum == checksum
                                && cachedCount == count)
            if bothEmpty || bothNonEmpty {
                NSLog("SSHKeyCache: cache hit (count=%d cs=0x%08x), skip read",
                      count, checksum)
                completion()
                return
            }

            // Cache miss → full chain
            NSLog("SSHKeyCache: cache miss (count=%d cs=0x%08x), fetching",
                  count, checksum)
            if count == 0 {
                self.setEntries([], count: 0, checksum: checksum)
                self.saveToDisk()
                completion()
                return
            }
            self.chainSync(ble: ble, count: count, index: 0, result: []) { newEntries in
                self.setEntries(newEntries, count: count, checksum: checksum)
                self.saveToDisk()
                NSLog("SSHKeyCache: synced %d keys", newEntries.count)
                completion()
            }
        }
    }

    /// Invalidate the digest after a firmware mutation whose index movement is
    /// algorithm-specific. A subsequent sync must fetch the complete list.
    func invalidate() {
        lock.lock()
        _checksum = 0
        lock.unlock()
        saveToDisk()
    }

    /// Mirror the firmware's swap-delete locally: remove entry at deletedIdx,
    /// remap the entry that held the previous max index (count-1) to occupy
    /// the freed slot. Caller must call setChecksum after with the new
    /// firmware digest to mark the cache valid.
    func applySwapDelete(deletedIdx: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard !_entries.isEmpty else { return }
        let oldMaxIdx = _count - 1
        _entries.removeAll { $0.index == deletedIdx }
        if deletedIdx != oldMaxIdx {
            if let i = _entries.firstIndex(where: { $0.index == oldMaxIdx }) {
                let e = _entries[i]
                _entries[i] = SSHKeyCacheEntry(
                    index: deletedIdx, name: e.name,
                    publicKeyBlob: e.publicKeyBlob, fingerprint: e.fingerprint,
                    algorithm: e.algorithm
                )
            }
        }
        _count = _entries.count
        _checksum = 0  // pending: caller must set new checksum
        // Defer saveToDisk to setChecksum to avoid double-write
    }

    /// Persist firmware-reported (count, checksum) after a local mutation.
    /// If count diverges, cache is marked stale (checksum=0) — next sync refetches.
    func setChecksum(count: Int, checksum: UInt32) {
        lock.lock()
        if _count == count {
            _checksum = checksum
        } else {
            NSLog("SSHKeyCache: count drift after mutation (cached=%d device=%d), invalidating",
                  _count, count)
            _checksum = 0
        }
        lock.unlock()
        saveToDisk()
    }

    /// Append a new SSH entry to the cache and bump count. Caller MUST follow
    /// up with setChecksum() carrying the firmware's new digest. Mirrors the
    /// applyAdd pattern used in KeyNameCache.
    func applyAdd(_ entry: SSHKeyCacheEntry) {
        lock.lock()
        _entries.removeAll(where: { $0.index == entry.index })
        _entries.append(entry)
        _count = _entries.count
        _checksum = 0  // pending: caller must call setChecksum
        lock.unlock()
        saveToDisk()
    }

    /// Add a single entry and save (used after KEY_GENERATE to avoid full sync)
    /// Replaces any existing entry with the same index.
    func addEntry(_ entry: SSHKeyCacheEntry) {
        lock.lock()
        _entries.removeAll(where: { $0.index == entry.index })
        _entries.append(entry)
        lock.unlock()
        saveToDisk()
    }

    /// Find device index for a given SSH public key blob
    func findIndex(forKeyBlob blob: Data) -> Int? {
        entries.first(where: { $0.publicKeyBlob == blob })?.index
    }

    /// Return all cached identities
    func allIdentities() -> [SSHKeyCacheEntry] {
        entries
    }

    /// Build a canonical SSH identity blob from raw public-key bytes.
    static func buildSSHPublicKeyBlob(publicKey: Data,
                                      algorithm: SSHKeyAlgorithm = .p256) -> Data {
        guard publicKey.count == algorithm.publicKeySize else { return Data() }
        var blob = Data()
        blob.appendSSHString(algorithm.sshKeyType)
        switch algorithm {
        case .p256, .p384:
            blob.appendSSHString(algorithm == .p256 ? "nistp256" : "nistp384")
            var point = Data([0x04])
            point.append(publicKey)
            blob.appendSSHString(point)
        case .ed25519:
            blob.appendSSHString(publicKey)
        }

        return blob
    }

    /// Compute SSH fingerprint (SHA256:base64) from public key blob
    static func computeFingerprint(blob: Data) -> String {
        let hash = SHA256.hash(data: blob)
        let b64 = Data(hash).base64EncodedString()
        // Remove trailing '=' padding to match ssh-keygen output
        let trimmed = b64.replacingOccurrences(of: "=", with: "")
        return "SHA256:\(trimmed)"
    }

    /// Format public key as OpenSSH authorized_keys line
    static func formatOpenSSHPublicKey(blob: Data, comment: String) -> String {
        let b64 = blob.base64EncodedString()
        let type = blob.readSSHString(at: 0).flatMap { String(data: $0.0, encoding: .utf8) }
            ?? "ecdsa-sha2-nistp256"
        return "\(type) \(b64) \(comment)"
    }

    // MARK: - Internal

    private func setEntries(_ newEntries: [SSHKeyCacheEntry]) {
        lock.lock()
        _entries = newEntries
        _count = newEntries.count
        _checksum = 0  // local mutation invalidates digest; next sync refetches
        lock.unlock()
    }

    private func setEntries(_ newEntries: [SSHKeyCacheEntry], count: Int, checksum: UInt32) {
        lock.lock()
        _entries = newEntries
        _count = count
        _checksum = checksum
        lock.unlock()
    }

    // MARK: - Private

    private func chainSync(ble: BLEManager, count: Int, index: Int,
                           result: [SSHKeyCacheEntry],
                           completion: @escaping ([SSHKeyCacheEntry]) -> Void) {
        guard index < count else {
            completion(result)
            return
        }

        ble.sshGetKeyAlgorithm(idx: UInt8(index)) { [weak self] algorithm in
            guard let self = self else {
                completion(result)
                return
            }
            guard let algorithm = algorithm else {
                self.chainSync(ble: ble, count: count, index: index + 1,
                               result: result, completion: completion)
                return
            }
            ble.readKeyEntry(cat: .ssh, idx: UInt8(index)) { entryData in
                var updated = result
                let expected = 16 + algorithm.publicKeySize
                if let data = entryData, data.count >= expected {
                    let nameData = data[0..<16].prefix(while: { $0 != 0 })
                    let name = String(data: nameData, encoding: .utf8) ?? ""
                    let storedPublicKey = data[16..<expected]
                    let publicKey: Data
                    switch algorithm {
                    case .p256: publicKey = ble.convertEndianness64(storedPublicKey)
                    case .p384: publicKey = storedPublicKey
                    case .ed25519: publicKey = storedPublicKey
                    }
                    let blob = SSHKeyCache.buildSSHPublicKeyBlob(publicKey: publicKey,
                                                                 algorithm: algorithm)
                    updated.append(SSHKeyCacheEntry(
                        index: index, name: name, publicKeyBlob: blob,
                        fingerprint: SSHKeyCache.computeFingerprint(blob: blob),
                        algorithm: algorithm
                    ))
                }
                self.chainSync(ble: ble, count: count, index: index + 1,
                               result: updated, completion: completion)
            }
        }
    }

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: cacheURL.path) else { return }
        do {
            let data = try Data(contentsOf: cacheURL)
            // New format: SSHCacheFile { entries, count, checksum }
            // Old format: bare [SSHKeyCacheEntry] — fall back, leave checksum=0
            // so the next sync forces a refetch.
            if let file = try? JSONDecoder().decode(SSHCacheFile.self, from: data) {
                lock.lock()
                _entries = file.entries
                _count = file.count
                _checksum = file.checksum
                lock.unlock()
                NSLog("SSHKeyCache: loaded %d entries (cs=0x%08x) from disk",
                      file.entries.count, file.checksum)
            } else {
                let loaded = try JSONDecoder().decode([SSHKeyCacheEntry].self, from: data)
                lock.lock()
                _entries = loaded
                _count = loaded.count
                _checksum = 0  // legacy format → force refetch on next sync
                lock.unlock()
                NSLog("SSHKeyCache: loaded %d entries from legacy disk format", loaded.count)
            }
        } catch {
            NSLog("SSHKeyCache: failed to load: %@", error.localizedDescription)
        }
    }

    private func saveToDisk() {
        lock.lock()
        let file = SSHCacheFile(entries: _entries, count: _count, checksum: _checksum)
        lock.unlock()
        do {
            let data = try JSONEncoder().encode(file)
            try data.write(to: cacheURL, options: .atomic)
        } catch {
            NSLog("SSHKeyCache: failed to save: %@", error.localizedDescription)
        }
    }
}

// MARK: - Data SSH Helpers

extension Data {
    /// Append an SSH string (uint32 length prefix + bytes)
    mutating func appendSSHString(_ string: String) {
        let bytes = Array(string.utf8)
        appendSSHUInt32(UInt32(bytes.count))
        append(contentsOf: bytes)
    }

    /// Append SSH string from raw data
    mutating func appendSSHString(_ data: Data) {
        appendSSHUInt32(UInt32(data.count))
        append(data)
    }

    /// Append a big-endian uint32
    mutating func appendSSHUInt32(_ value: UInt32) {
        var be = value.bigEndian
        append(Data(bytes: &be, count: 4))
    }

    /// Append an SSH mpint (big-endian integer with sign bit handling)
    mutating func appendSSHMpint(_ data: Data) {
        if data.isEmpty {
            appendSSHUInt32(0)
            return
        }
        // If high bit is set, prepend 0x00 to indicate positive
        if data[data.startIndex] & 0x80 != 0 {
            appendSSHUInt32(UInt32(data.count + 1))
            append(0x00)
            append(data)
        } else {
            appendSSHUInt32(UInt32(data.count))
            append(data)
        }
    }

    /// Read a big-endian uint32 at offset
    func readSSHUInt32(at offset: Int) -> UInt32? {
        guard offset + 4 <= count else { return nil }
        return UInt32(self[offset]) << 24
             | UInt32(self[offset + 1]) << 16
             | UInt32(self[offset + 2]) << 8
             | UInt32(self[offset + 3])
    }

    /// Read an SSH string at offset, returns (data, bytesConsumed)
    func readSSHString(at offset: Int) -> (Data, Int)? {
        guard let len = readSSHUInt32(at: offset) else { return nil }
        let start = offset + 4
        let end = start + Int(len)
        guard end <= count else { return nil }
        return (subdata(in: start..<end), 4 + Int(len))
    }
}
