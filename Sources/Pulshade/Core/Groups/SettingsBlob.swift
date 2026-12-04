import Foundation
import CryptoKit

/// A group's signed settings kept sealed on the relay's blob store (docs/blob-store.md), for settings too big to travel
/// inside an envelope: a group of hundreds with long names and a long description. The envelope carries only this
/// reference; whoever reads it fetches the sealed copy, checks its size and hash, and then checks the settings exactly as
/// it checks ones that came inline. The relay holds the copy sealed under `key`, which travels only inside the group's or
/// the chat's encryption, so it can't open it (and seals it again with a key of its own). See docs/groups-design.md, section 24.
struct SettingsRef: Codable, Equatable {
    /// Which group and version the settings say they are: checked against what comes back, and used to skip a fetch for a
    /// version that couldn't be taken anyway.
    var group: UUID
    var version: Int
    /// The blob's id on the relay: 32 lowercase hex characters, chosen by the uploader.
    var id: String
    /// The 32-byte key the settings were sealed with.
    var key: Data
    /// The encoded settings' size in bytes, before sealing.
    var size: Int
    /// SHA-256 of the encoded settings.
    var sha256: Data
    /// When the relay forgets it on its own.
    var expires: Date
    /// What the relay holds, padded (`BlobPadding`), so its size says only roughly how big the group is.
    var padded: Int?

    /// Settings whose payload is bigger than this, or that wouldn't fit one group envelope once sealed, go through the blob
    /// store; everything that fits keeps travelling inline, the way apps from before read it, so a removal in a group of
    /// any size that fits never waits on an upload, and apps from before keep following it.
    static let inlineLimit = GroupSeal.maxPadded
    /// The most a reference may name. Settings for 5,000 members with the longest names are about 11 MB; anything past
    /// this is refused before a byte is fetched.
    static let maxSize = 16 * 1024 * 1024
    /// How long a copy stays on the relay, and how much of that must be left for it to be named again: more than a group
    /// envelope lives (7 days at most) and than an invite counts (3 days), with a day to spare, so whoever is handed a
    /// reference finds the copy still there.
    static let lifetime: TimeInterval = 14 * 86_400
    static let reuseLeft: TimeInterval = 8 * 86_400

    var isValid: Bool {
        let sealed = BlobCrypto.sealedSize(of: size)
        // Padded exactly as every uploader pads it, so a reference can't make readers fetch more than the copy needs.
        return id.count == 32 && id.allSatisfy { $0.isHexDigit && !$0.isUppercase } && key.count == 32 && sha256.count == 32
            && (1...Self.maxSize).contains(size) && groupNumberRange.contains(version) && padded == BlobPadding.padded(sealed)
    }

    /// The blob as the transfer code knows it. The erase secret stays with the uploader: nobody handed a reference can
    /// erase the copy.
    var attachment: Attachment {
        Attachment(id: id, key: key, size: size, kind: .file, name: nil, type: nil, sha256: sha256, secret: Data(count: 32),
                   expires: expires, padded: padded)
    }

    /// The settings in what was fetched, if it is exactly what this names: its size and hash, then a group and version that
    /// match. Their signatures and what they change are for the caller to check, as for settings that came inline.
    func settings(from plain: Data) -> GroupSettings? {
        guard isValid, plain.count == size, Data(SHA256.hash(data: plain)) == sha256,
              let s = try? JSONDecoder.pulshade.decode(GroupSettings.self, from: plain), s.group == group, s.version == version
        else { return nil }
        return s
    }

    /// Settings as they go into the blob: keys sorted, so the same settings are always the same bytes (and the same hash),
    /// whichever device encodes them.
    static func encode(_ settings: GroupSettings) -> Data? { try? encoder.encode(settings) }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    /// Whether these settings are too big to go inline (or wouldn't fit one envelope at all).
    static func needsBlob(_ settings: GroupSettings, limit: Int = inlineLimit) -> Bool {
        guard let inline = try? Payload.groupSettings(settings).wire(framed: false) else { return true }
        return inline.count > limit || !GroupSeal.fits(payload: inline.count)
    }

    /// A fresh reference and erase secret for these encoded settings, ready to upload.
    static func prepare(_ plain: Data, settings: GroupSettings) -> SettingsUpload? {
        guard !plain.isEmpty, plain.count <= maxSize,
              let prepared = try? BlobTransfer.prepare(data: plain, kind: .file, lifetime: lifetime) else { return nil }
        let a = prepared.attachment
        let ref = SettingsRef(group: settings.group, version: settings.version, id: a.id, key: a.key, size: a.size, sha256: a.sha256,
                              expires: Date(timeIntervalSince1970: a.expires.timeIntervalSince1970.rounded(.down)), padded: a.padded)
        return SettingsUpload(ref: ref, secret: a.secret, plain: plain)
    }
}

/// An invite whose settings are on the blob store (`SettingsRef`): everything else of `GroupInvite`, as it is. Apps from
/// before can't read it and drop it.
struct GroupInviteRef: Codable, Equatable {
    var settings: SettingsRef
    var epoch: GroupEpoch
    var staff: Bool?
    var staffKey: Data?
    var code: Data?
    var vouch: StaffVouch?

    init(_ invite: GroupInvite, settings: SettingsRef) {
        self.settings = settings
        epoch = invite.epoch
        staff = invite.staff
        staffKey = invite.staffKey
        code = invite.code
        vouch = invite.vouch
    }

    /// The invite, once its settings have been fetched and matched against the reference.
    func invite(_ s: GroupSettings) -> GroupInvite {
        GroupInvite(settings: s, epoch: epoch, staff: staff, staffKey: staffKey, code: code, vouch: vouch)
    }
}

/// This device's copy of a group's settings on the blob store: the reference it hands out, the erase secret, and the
/// encoded settings until the upload is done (kept only in the device's encrypted data, and dropped once uploaded).
struct SettingsUpload: Codable, Equatable {
    var ref: SettingsRef
    var secret: Data
    var plain: Data?
    var done = false
    var tries = 0
    var next: Date?

    /// Copies kept per group: the newest few, so posts and invites still waiting for one find it.
    static let kept = 4
    /// Uploading is given up after this many tries (with growing pauses, about a day), and what waits for it is dropped.
    static let maxTries = 10
    static func gap(_ tries: Int) -> TimeInterval { [10, 30, 120, 600, 1_800, 3_600, 7_200, 14_400, 21_600, 28_800][min(max(tries, 0), 9)] }

    /// Ready for `BlobTransfer.upload`, from the encoded settings still held. The same bytes under the same key and id
    /// every time, so an upload that was cut off resumes with exactly the pieces it had.
    var prepared: BlobTransfer.Prepared? {
        guard let plain, plain.count == ref.size, Data(SHA256.hash(data: plain)) == ref.sha256 else { return nil }
        var a = ref.attachment
        a.secret = secret
        let hashes = (0..<a.pieceCount).map { index -> Data in
            let start = index * BlobCrypto.plainPiece
            return Data(SHA256.hash(data: plain.subdata(in: start..<min(start + BlobCrypto.plainPiece, plain.count))))
        }
        return BlobTransfer.Prepared(attachment: a, url: nil, memory: plain, pieceHashes: hashes)
    }
}

/// A settings reference read from a group's mailbox, waiting its turn to be fetched; or settings that came inline while one
/// was waiting, which wait behind it so versions are taken in the order they were posted.
struct SettingsFetch: Codable, Equatable {
    var ref: SettingsRef?
    var inline: GroupSettings?
    /// Who posted it (the mailbox post's signer): the settings must be signed by the same key.
    var signer: Data
    /// From a key whose place this device saw moved: only checked for a second move (`checkMovedPlace`).
    var moved = false
    var tries = 0
    var next: Date?

    /// At most this many wait per group, and per poster, so nobody can make a phone fetch without end.
    static let maxQueued = 8
    static let maxPerSigner = 3
    /// A fetch is tried again after these pauses (the relay busy, the network gone), then given up.
    static let maxTries = 8
    static func gap(_ tries: Int) -> TimeInterval { [5, 20, 60, 300, 900, 3_600, 3_600, 7_200][min(max(tries, 0), 7)] }
}

/// An invite over a one-to-one chat whose settings are on the blob store, waiting to be fetched, kept until it is (or
/// given up), so an invite isn't lost when the app is closed half way.
struct InviteFetch: Codable, Equatable {
    var invite: GroupInviteRef
    var from: String
    var persona: UUID?
    var at = Date()
    var tries = 0
    var next: Date?

    /// At most this many wait, and per sender.
    static let maxQueued = 16
    static let maxPerSender = 3
}
