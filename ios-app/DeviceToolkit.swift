import Foundation
import Compression
import CryptoKit
import SideInstallerFFI

/// Offline inspection of provisioning profiles fetched from the device by
/// misagent. The Rust side decodes the CMS SignedData and its embedded plist.
struct ProfileSummary: Decodable {
    let name: String
    let uuid: String
    let teamId: String
    let appId: String
    let wildcard: Bool
    let creationDate: Int64?
    let expirationDate: Int64?
    let expired: Bool
    let type: String
    let devices: [String]
    let entitlements: [String: Any]
    let certificates: [ProfileCertificate]

    struct ProfileCertificate: Decodable {
        let subject: String
        let issuer: String
        let notBefore: String
        let notAfter: String
        let sha256: String
    }

    enum CodingKeys: String, CodingKey {
        case name, uuid
        case teamId = "team_id"
        case appId = "app_id"
        case wildcard
        case creationDate = "creation_date"
        case expirationDate = "expiration_date"
        case expired, type, devices, entitlements, certificates
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        uuid = try c.decode(String.self, forKey: .uuid)
        teamId = try c.decode(String.self, forKey: .teamId)
        appId = try c.decode(String.self, forKey: .appId)
        wildcard = try c.decode(Bool.self, forKey: .wildcard)
        creationDate = try c.decodeIfPresent(Int64.self, forKey: .creationDate)
        expirationDate = try c.decodeIfPresent(Int64.self, forKey: .expirationDate)
        expired = try c.decode(Bool.self, forKey: .expired)
        type = try c.decode(String.self, forKey: .type)
        devices = try c.decode([String].self, forKey: .devices)
        entitlements = (try? c.decode([String: AnyDecodable].self, forKey: .entitlements))
            .map { $0.mapValues(\.value) } ?? [:]
        certificates = try c.decode([ProfileCertificate].self, forKey: .certificates)
    }

    var expiration: Date? { expirationDate.map { Date(timeIntervalSince1970: TimeInterval($0)) } }
    var isExpiringSoon: Bool {
        guard let expiration else { return false }
        return expiration.timeIntervalSinceNow < 3 * 24 * 60 * 60
    }
    var profileDescription: String {
        let team = teamId.isEmpty ? "—" : teamId
        return "\(type.capitalized) · \(team) · \(devices.isEmpty ? "no device list" : "\(devices.count) device(s)")"
    }
}

private struct AnyDecodable: Decodable {
    let value: Any
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { value = NSNull(); return }
        if let b = try? c.decode(Bool.self) { value = b; return }
        if let i = try? c.decode(Int64.self) { value = i; return }
        if let d = try? c.decode(Double.self) { value = d; return }
        if let s = try? c.decode(String.self) { value = s; return }
        if let a = try? c.decode([AnyDecodable].self) { value = a.map(\.value); return }
        if let o = try? c.decode([String: AnyDecodable].self) { value = o.mapValues(\.value); return }
        value = "?"
    }
}

enum ProfileInspector {
    struct InspectionError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func inspect(_ data: Data) throws -> ProfileSummary {
        var json: UnsafeMutablePointer<CChar>?
        var error: UnsafeMutablePointer<CChar>?
        let rc: Int32 = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 2 }
            return si_profile_inspect(base, UInt(raw.count), &json, &error)
        }
        defer {
            json.map { si_string_free($0) }
            error.map { si_string_free($0) }
        }
        if rc != 0 {
            let text = error.map { String(cString: $0) } ?? "profile inspection failed (rc \(rc))"
            throw InspectionError(message: text)
        }
        guard let json, let text = String(validatingUTF8: json),
              let body = text.data(using: .utf8) else {
            throw InspectionError(message: "profile inspection returned no data")
        }
        return try JSONDecoder().decode(ProfileSummary.self, from: body)
    }

    /// Inspect all profiles and index them by the App ID they entitle. A
    /// wildcard profile matches any bundle ID in its team.
    static func index(_ profiles: [Data]) -> [String: ProfileSummary] {
        var byAppID: [String: ProfileSummary] = [:]
        var wildcards: [String: ProfileSummary] = [:]
        for blob in profiles {
            guard let info = try? inspect(blob) else { continue }
            if info.wildcard {
                let prefix = String(info.appId.dropLast(2))
                wildcards[prefix] = info
            }
            byAppID[info.appId] = info
        }
        for (prefix, profile) in wildcards {
            for (appID, existing) in byAppID where appID.hasPrefix(prefix + ".") {
                if existing.expirationDate ?? 0 < profile.expirationDate ?? 0 {
                    byAppID[appID] = profile
                }
            }
        }
        return byAppID
    }
}

// MARK: - Installed app summary

struct ToolkitApp: Identifiable {
    let bundleID: String
    let name: String
    let version: String
    let build: String
    let minimumOSVersion: String
    let profile: ProfileSummary?
    let plist: [String: Any]
    var id: String { bundleID }

    init?(dict: [String: Any], profiles: [String: ProfileSummary]) {
        guard let bid = dict["CFBundleIdentifier"] as? String, !bid.isEmpty else { return nil }
        bundleID = bid
        name = (dict["CFBundleDisplayName"] as? String)
            ?? (dict["CFBundleName"] as? String) ?? bid
        version = dict["CFBundleShortVersionString"] as? String ?? "—"
        build = dict["CFBundleVersion"] as? String ?? "—"
        minimumOSVersion = dict["MinimumOSVersion"] as? String ?? "—"
        profile = profiles[bid]
        plist = dict
    }

    var expiration: Date? { profile?.expiration }
    var isExpiringSoon: Bool { profile?.isExpiringSoon ?? false }
    var isExpired: Bool { profile?.expired ?? false }
}

// MARK: - Container summary

struct ContainerUsage: Identifiable {
    let bundleID: String
    let totalBytes: Int64
    let fileCount: Int
    let folderCount: Int
    let folders: [FolderUsage]
    var id: String { bundleID }

    struct FolderUsage: Identifiable {
        let name: String
        let bytes: Int64
        let files: Int
        var id: String { name }
    }
}

struct ContainerTransferProgress {
    let filesDone: Int
    let bytesDone: Int64
    let currentPath: String
}

struct ContainerTransferSummary {
    let files: Int
    let bytes: Int64
    let skipped: Int
}

// MARK: - Minimal ZIP archive reader/writer

/// Store/deflate ZIP built without an external dependency. Used to hand an
/// exported app container to the Files app and to import one back. Entries are
/// relative paths with no leading slash; paths are validated on both sides.
enum ContainerArchive {
    static let maxEntries = 20_000
    static let maxUncompressedFile = 256 * 1024 * 1024
    static let maxTotalBytes: Int64 = 2 * 1024 * 1024 * 1024

    struct Entry {
        let path: String
        let isDirectory: Bool
        let data: Data
    }

    /// Reject absolute paths, parent traversal, backslashes and NUL bytes.
    static func safeRelativePath(_ path: String) -> String? {
        guard !path.isEmpty, !path.contains("\0"), !path.contains("\\"),
              !path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return parts.joined(separator: "/")
    }

    // MARK: Writer

    final class Writer {
        private let handle: FileHandle
        private var central: [UInt8] = []
        private var count = 0
        private var totalBytes: Int64 = 0
        private let dosTime: UInt16
        private let dosDate: UInt16

        init(url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            self.handle = try FileHandle(forWritingTo: url)
            let now = Date()
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
            let year = max(1980, (comps.year ?? 2026))
            dosTime = UInt16(((comps.hour ?? 0) << 11) | ((comps.minute ?? 0) << 5) | ((comps.second ?? 0) / 2))
            dosDate = UInt16(((year - 1980) << 9) | ((comps.month ?? 1) << 5) | (comps.day ?? 1))
        }

        deinit { try? handle.close() }

        func addDirectory(_ path: String) throws {
            guard let safe = ContainerArchive.safeRelativePath(path) else { throw ArchiveError.invalidPath(path) }
            guard count < ContainerArchive.maxEntries else { throw ArchiveError.tooManyEntries }
            let name = Array((safe + "/").utf8)
            let offset = try handle.offset()
            try handle.write(contentsOf: localHeader(name: name, method: 0, crc: 0,
                                                    compressed: 0, uncompressed: 0))
            appendCentral(name: name, method: 0, crc: 0, compressed: 0,
                          uncompressed: 0, offset: offset, isDirectory: true)
            count += 1
        }

        func addFile(_ path: String, data: Data) throws {
            guard let safe = ContainerArchive.safeRelativePath(path) else { throw ArchiveError.invalidPath(path) }
            guard data.count <= ContainerArchive.maxUncompressedFile else { throw ArchiveError.tooLarge(path) }
            guard count < ContainerArchive.maxEntries else { throw ArchiveError.tooManyEntries }
            totalBytes += Int64(data.count)
            guard totalBytes <= ContainerArchive.maxTotalBytes else { throw ArchiveError.tooLarge(path) }

            let name = Array(safe.utf8)
            let crc = crc32(data)
            let (method, body) = compress(data)
            guard body.count <= UInt32.max else { throw ArchiveError.tooLarge(path) }
            let offset = try handle.offset()
            try handle.write(contentsOf: localHeader(name: name, method: method, crc: crc,
                                                    compressed: body.count, uncompressed: data.count))
            try handle.write(contentsOf: body)
            appendCentral(name: name, method: method, crc: crc, compressed: body.count,
                          uncompressed: data.count, offset: offset, isDirectory: false)
            count += 1
        }

        func finish() throws {
            let offset = try handle.offset()
            guard central.count <= UInt32.max, offset <= UInt32.max else { throw ArchiveError.tooLarge("archive") }
            var eocd: [UInt8] = []
            eocd.append(contentsOf: ContainerArchive.le32(0x06054b50))
            eocd.append(contentsOf: ContainerArchive.le16(0))
            eocd.append(contentsOf: ContainerArchive.le16(0))
            eocd.append(contentsOf: ContainerArchive.le16(UInt16(count)))
            eocd.append(contentsOf: ContainerArchive.le16(UInt16(count)))
            eocd.append(contentsOf: ContainerArchive.le32(UInt32(central.count)))
            eocd.append(contentsOf: ContainerArchive.le32(UInt32(offset)))
            eocd.append(contentsOf: ContainerArchive.le16(0))
            try handle.write(contentsOf: central)
            try handle.write(contentsOf: eocd)
            try handle.close()
        }

        private func localHeader(name: [UInt8], method: UInt16, crc: UInt32,
                                 compressed: Int, uncompressed: Int) -> [UInt8] {
            var h: [UInt8] = []
            h.append(contentsOf: ContainerArchive.le32(0x04034b50))
            h.append(contentsOf: ContainerArchive.le16(20))
            h.append(contentsOf: ContainerArchive.le16(0x0800))  // UTF-8 names
            h.append(contentsOf: ContainerArchive.le16(method))
            h.append(contentsOf: ContainerArchive.le16(dosTime))
            h.append(contentsOf: ContainerArchive.le16(dosDate))
            h.append(contentsOf: ContainerArchive.le32(crc))
            h.append(contentsOf: ContainerArchive.le32(UInt32(compressed)))
            h.append(contentsOf: ContainerArchive.le32(UInt32(uncompressed)))
            h.append(contentsOf: ContainerArchive.le16(UInt16(name.count)))
            h.append(contentsOf: ContainerArchive.le16(0))
            h.append(contentsOf: name)
            return h
        }

        private func appendCentral(name: [UInt8], method: UInt16, crc: UInt32,
                                   compressed: Int, uncompressed: Int,
                                   offset: UInt64, isDirectory: Bool) {
            central.append(contentsOf: ContainerArchive.le32(0x02014b50))
            central.append(contentsOf: ContainerArchive.le16(20))
            central.append(contentsOf: ContainerArchive.le16(20))
            central.append(contentsOf: ContainerArchive.le16(0x0800))
            central.append(contentsOf: ContainerArchive.le16(method))
            central.append(contentsOf: ContainerArchive.le16(dosTime))
            central.append(contentsOf: ContainerArchive.le16(dosDate))
            central.append(contentsOf: ContainerArchive.le32(crc))
            central.append(contentsOf: ContainerArchive.le32(UInt32(compressed)))
            central.append(contentsOf: ContainerArchive.le32(UInt32(uncompressed)))
            central.append(contentsOf: ContainerArchive.le16(UInt16(name.count)))
            central.append(contentsOf: ContainerArchive.le16(0))
            central.append(contentsOf: ContainerArchive.le16(0))
            central.append(contentsOf: ContainerArchive.le16(0))
            central.append(contentsOf: ContainerArchive.le16(0))
            let attrs: UInt32 = isDirectory ? (0o040755 << 16) | 0x10 : (0o100644 << 16)
            central.append(contentsOf: ContainerArchive.le32(attrs))
            central.append(contentsOf: ContainerArchive.le32(UInt32(offset)))
            central.append(contentsOf: name)
        }

        /// Deflate through libcompression's zlib stream by swapping its 2-byte
        /// header and 4-byte Adler trailer for ZIP's raw deflate payload.
        private func compress(_ data: Data) -> (UInt16, Data) {
            guard data.count >= 4096 else { return (0, data) }
            let bound = data.count + data.count / 1000 + 64
            var dst = [UInt8](repeating: 0, count: bound)
            let written = data.withUnsafeBytes { raw -> Int in
                guard let src = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(&dst, dst.count, src, raw.count, nil, COMPRESSION_ZLIB)
            }
            guard written > 8, written < bound else { return (0, data) }
            let raw = Data(dst[2..<(written - 4)])
            return raw.count < data.count ? (8, raw) : (0, data)
        }
    }

    // MARK: Reader

    struct CentralEntry {
        let path: String
        let method: UInt16
        let crc: UInt32
        let compressed: Int
        let uncompressed: Int
        let externalAttrs: UInt32
        let localOffset: Int
        let isDirectory: Bool
    }

    static func readCentralDirectory(_ url: URL) throws -> [CentralEntry] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size >= 22, size <= UInt64(Int.max) else { throw ArchiveError.corrupt }
        let tailCount = Int(min(size, 65_557))
        try file.seek(toOffset: size - UInt64(tailCount))
        guard let tailData = try file.read(upToCount: tailCount), tailData.count >= 22 else { throw ArchiveError.corrupt }
        let tail = [UInt8](tailData)
        var eocd: Int?
        for i in stride(from: tail.count - 22, through: 0, by: -1) where be32(tail, i) == 0x06054b50 {
            eocd = i
            break
        }
        guard let pos = eocd else { throw ArchiveError.corrupt }
        let count = Int(le16(tail, pos + 10))
        let cdSize = Int(le32(tail, pos + 12))
        let cdOffset = Int(le32(tail, pos + 16))
        guard count <= maxEntries, cdOffset >= 0, cdSize >= 0,
              UInt64(cdOffset) + UInt64(cdSize) <= size else { throw ArchiveError.corrupt }
        try file.seek(toOffset: UInt64(cdOffset))
        guard let cdData = try file.read(upToCount: cdSize) else { throw ArchiveError.corrupt }

        let cd = [UInt8](cdData)
        var entries: [CentralEntry] = []
        entries.reserveCapacity(count)
        var cursor = 0
        for _ in 0..<count {
            guard cursor + 46 <= cd.count, be32(cd, cursor) == 0x02014b50 else { throw ArchiveError.corrupt }
            let method = le16(cd, cursor + 10)
            let crc = le32(cd, cursor + 16)
            let comp = Int(le32(cd, cursor + 20))
            let uncomp = Int(le32(cd, cursor + 24))
            let nameLen = Int(le16(cd, cursor + 28))
            let extraLen = Int(le16(cd, cursor + 30))
            let commentLen = Int(le16(cd, cursor + 32))
            let attrs = le32(cd, cursor + 38)
            let local = Int(le32(cd, cursor + 42))
            guard cursor + 46 + nameLen + extraLen + commentLen <= cd.count else { throw ArchiveError.corrupt }
            let nameBytes = Array(cd[(cursor + 46)..<(cursor + 46 + nameLen)])
            let name = String(decoding: nameBytes, as: UTF8.self)
            guard let safe = safeRelativePath(name) else { throw ArchiveError.invalidPath(name) }
            let isDir = name.hasSuffix("/")
            let relative = isDir ? String(safe.dropLast()) : safe
            guard (attrs >> 16) & 0o170000 != 0o120000 else { throw ArchiveError.invalidPath(relative) }
            guard method == 0 || method == 8, uncomp <= maxUncompressedFile,
                  comp <= maxUncompressedFile else { throw ArchiveError.corrupt }
            entries.append(CentralEntry(path: relative, method: method, crc: crc,
                                        compressed: comp, uncompressed: uncomp,
                                        externalAttrs: attrs, localOffset: local,
                                        isDirectory: isDir))
            cursor += 46 + nameLen + extraLen + commentLen
        }
        return entries
    }

    static func readEntry(_ entry: CentralEntry, from file: FileHandle) throws -> Data {
        try file.seek(toOffset: UInt64(entry.localOffset))
        guard let headerData = try file.read(upToCount: 30), headerData.count == 30 else { throw ArchiveError.corrupt }
        let header = [UInt8](headerData)
        guard be32(header, 0) == 0x04034b50 else { throw ArchiveError.corrupt }
        let nameLen = Int(le16(header, 26))
        let extraLen = Int(le16(header, 28))
        try file.seek(toOffset: UInt64(entry.localOffset) + 30 + UInt64(nameLen + extraLen))
        guard let raw = try file.read(upToCount: entry.compressed),
              raw.count == entry.compressed else { throw ArchiveError.corrupt }
        let out: Data
        if entry.method == 0 {
            out = raw
        } else {
            // ZIP stores raw deflate; libcompression's zlib decoder needs the
            // 2-byte zlib header and a 4-byte Adler checksum trailer.
            var wrapped = Data([0x78, 0x9c])
            wrapped.append(raw)
            wrapped.append(contentsOf: [0, 0, 0, 0])
            var dst = [UInt8](repeating: 0, count: max(1, entry.uncompressed))
            let got = wrapped.withUnsafeBytes { src in
                compression_decode_buffer(&dst, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count,
                                          nil, COMPRESSION_ZLIB)
            }
            guard got == entry.uncompressed else { throw ArchiveError.corrupt }
            out = Data(dst)
        }
        guard crc32(out) == entry.crc else { throw ArchiveError.corrupt }
        return out
    }

    enum ArchiveError: LocalizedError {
        case invalidPath(String)
        case tooManyEntries
        case tooLarge(String)
        case corrupt
        var errorDescription: String? {
            switch self {
            case .invalidPath(let p): return "Unsafe path in archive: \(p)"
            case .tooManyEntries: return "Archive exceeds the 20,000 entry limit."
            case .tooLarge(let p): return "Archive entry exceeds the size limit: \(p)"
            case .corrupt: return "Archive is corrupt or uses an unsupported format."
            }
        }
    }

    // MARK: Little-endian + CRC32

    private static func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
    private static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)]
    }
    private static func le16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8
    }
    private static func le32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) | UInt32(bytes[at + 1]) << 8
            | UInt32(bytes[at + 2]) << 16 | UInt32(bytes[at + 3]) << 24
    }
    private static func be32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16
            | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
    }

    private static let crcTable: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xedb88320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        data.withUnsafeBytes { raw in
            for b in raw.bindMemory(to: UInt8.self) {
                crc = crcTable[Int((crc ^ UInt32(b)) & 0xff)] ^ (crc >> 8)
            }
        }
        return crc ^ 0xffffffff
    }

    // MARK: Backup manifest

    /// A small JSON document stored beside the exported files so a restore can
    /// tell which app and build the archive came from.
    static func manifestJSON(appID: String, name: String, version: String,
                             profileUUID: String?, profileExpiration: Date?) -> Data {
        let dict: [String: Any] = [
            "format": "sideinstaller-container-backup-v1",
            "bundle_id": appID,
            "app_name": name,
            "version": version,
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "profile_uuid": profileUUID ?? "",
            "profile_expiration": profileExpiration.map { ISO8601DateFormatter().string(from: $0) } ?? "",
        ]
        return (try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .prettyPrinted]))
            ?? Data()
    }

    static func readManifest(_ url: URL) -> [String: Any]? {
        let entries = (try? readCentralDirectory(url)) ?? []
        guard let entry = entries.first(where: { $0.path == ".sideinstaller-backup.json" }),
              let file = try? FileHandle(forReadingFrom: url),
              let data = try? readEntry(entry, from: file) else { return nil }
        try? file.close()
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

// MARK: - Encrypted backup wrapper

/// AES-256-GCM over a container ZIP, keyed by PBKDF2-HMAC-SHA256 from a
/// passphrase. Layout: "SIBK" | version(1) | kdf(1) | iterations(4 BE) |
/// salt(16) | nonce(12) | ciphertext | tag(16). The header is GCM AAD.
enum BackupEncryption {
    static let magic: [UInt8] = [0x53, 0x49, 0x42, 0x4B]
    static let iterations: UInt32 = 200_000
    static let maxPlaintext = 512 * 1024 * 1024

    struct EncryptionError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func isEncrypted(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let head = try? handle.read(upToCount: 4) else { return false }
        try? handle.close()
        return Array(head) == magic
    }

    static func encrypt(_ plaintext: URL, to output: URL, passphrase: String) throws {
        guard !passphrase.isEmpty else {
            throw EncryptionError(message: "Enter a passphrase to encrypt the backup.")
        }
        let data = try Data(contentsOf: plaintext)
        guard data.count <= maxPlaintext else {
            throw EncryptionError(message: "Encrypted backups are limited to 512 MiB.")
        }
        var rng = SystemRandomNumberGenerator()
        let salt = (0..<16).map { _ in UInt8.random(in: 0...255, using: &rng) }
        let nonceBytes = (0..<12).map { _ in UInt8.random(in: 0...255, using: &rng) }

        var header: [UInt8] = magic
        header.append(1)                       // version
        header.append(1)                       // PBKDF2-HMAC-SHA256
        header.append(contentsOf: be32(iterations))
        header.append(contentsOf: salt)
        header.append(contentsOf: nonceBytes)

        let key = deriveKey(passphrase: passphrase, salt: salt)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let sealed = try AES.GCM.seal(data, using: key, nonce: nonce, authenticating: Data(header))
        var out = Data(header)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        try out.write(to: output, options: .atomic)
    }

    static func decrypt(_ ciphertext: URL, to output: URL, passphrase: String) throws {
        let data = try Data(contentsOf: ciphertext)
        guard data.count > 38 + 16, Array(data.prefix(4)) == magic,
              data[4] == 1, data[5] == 1 else {
            throw EncryptionError(message: "Not a SideInstaller encrypted backup.")
        }
        let iterations = UInt32(data[6]) << 24 | UInt32(data[7]) << 16
            | UInt32(data[8]) << 8 | UInt32(data[9])
        guard iterations >= 10_000, iterations <= 2_000_000 else {
            throw EncryptionError(message: "Unsupported backup key derivation settings.")
        }
        let salt = Array(data[10..<26])
        let nonceBytes = Array(data[26..<38])
        let header = Array(data[0..<38])
        let tagEnd = data.count - 16
        let box = try AES.GCM.SealedBox(nonce: try AES.GCM.Nonce(data: nonceBytes),
                                        ciphertext: data[38..<tagEnd],
                                        tag: data[tagEnd...])
        let key = deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let plain = try AES.GCM.open(box, using: key, authenticating: Data(header))
        try plain.write(to: output, options: .atomic)
    }

    private static func be32(_ v: UInt32) -> [UInt8] {
        [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    }

    private static func deriveKey(passphrase: String, salt: [UInt8],
                                  iterations: UInt32 = BackupEncryption.iterations) -> SymmetricKey {
        let password = SymmetricKey(data: Array(passphrase.utf8))
        let hLen = SHA256.byteCount
        let blocks = UInt32((hLen + 3) / 4)
        var derived: [UInt8] = []
        derived.reserveCapacity(Int(blocks) * hLen)
        for block in UInt32(1)...blocks {
            var input = salt
            input.append(contentsOf: be32(block))
            var u = [UInt8](HMAC<SHA256>.authenticationCode(for: input, using: password))
            var t = u
            for _ in 1..<iterations {
                u = [UInt8](HMAC<SHA256>.authenticationCode(for: u, using: password))
                for i in 0..<hLen { t[i] ^= u[i] }
            }
            derived.append(contentsOf: t)
        }
        return SymmetricKey(data: Array(derived.prefix(32)))
    }
}
