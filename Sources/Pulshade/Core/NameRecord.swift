import CryptoKit
import Foundation

/// The relay's name record, as the app checks it.
///
/// The relay keeps a hash tree of which key each username belongs to, and a numbered, signed chain of the tree's
/// fingerprints ("heads"), each naming the hash of the one before and each made by exactly one change to one name,
/// which is published beside it. A lookup comes with the path from the name to the newest head. The app checks the
/// path, follows the chain from the head it saw last, checking every change on the way and looking for its own names
/// among them, and compares heads with friends: a relay that shows one person a different key for a name has to show
/// them a different chain too, signed, and the two never join again. Nothing here trusts the relay; it only has to
/// keep one story.
struct NameHead: Codable, Equatable {
    var seq: UInt64
    /// The day it was made, in seconds since 1970.
    var time: UInt64
    var root: String
    var prev: String
    /// The record key's signature over `"pulshade.names.signed.v1|" | hash`, base64.
    var sig: String?

    var hash: Data? {
        guard let root = NameRecord.hash32(root), let prev = NameRecord.hash32(prev) else { return nil }
        return NameRecord.sha(Data("pulshade.names.head.v1|".utf8), NameRecord.bytes(seq), NameRecord.bytes(time), root, prev)
    }

    var seen: SeenHead? { hash.map { SeenHead(seq: seq, hash: $0, sig: sig.flatMap { Data(base64Encoded: $0) }) } }
}

/// A head as an app remembers it and tells its friends: its number, its hash and the relay's signature.
struct SeenHead: Codable, Equatable {
    var seq: UInt64
    var hash: Data
    /// When this device got it from the relay. Not sent to anyone.
    var at: Date?
    var sig: Data?

    func same(as other: SeenHead) -> Bool { seq == other.seq && hash == other.hash }
    /// What goes to a friend: the number, the hash and the signature, and nothing of when.
    var told: SeenHead { SeenHead(seq: seq, hash: hash, sig: sig) }

    /// Whether the record key signed it. True when this build has no record key (a development relay); never when it
    /// has one that can't be read.
    var signed: Bool {
        guard !NameRecord.recordKeyUnreadable else { return false }
        guard let key = NameRecord.recordKey else { return true }
        guard let sig, hash.count == 32, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return false }
        return key.isValidSignature(sig, for: Data("pulshade.names.signed.v1|".utf8) + hash)
    }
}

/// What a place in the tree holds.
struct NameLeaf: Codable, Equatable {
    var owner: String
    var version: UInt64
    /// The day the owner last changed, in seconds since 1970.
    var since: UInt64

    func hash(at place: Data) -> Data? {
        guard let owner = NameRecord.hash32(owner) else { return nil }
        return NameRecord.sha(Data([0]), place, owner, NameRecord.bytes(version), NameRecord.bytes(since))
    }
}

struct NameProof: Codable, Equatable {
    var head: NameHead
    var leaf: NameLeaf?
    var mask: String
    var siblings: [String]

    enum Standing: Equatable {
        /// Not in the record.
        case unknown
        /// Listed before, held, and nobody's now.
        case nobody(version: UInt64)
        case owned(owner: Data, version: UInt64, since: UInt64)
    }

    /// What the proof says of `handle`, if its path really leads to its head's fingerprint.
    func check(_ handle: String) -> Standing? {
        guard let root = NameRecord.root(place: NameRecord.place(handle), leaf: leaf, mask: mask, siblings: siblings),
              root == NameRecord.hash32(head.root) else { return nil }
        guard let leaf else { return .unknown }
        guard let owner = NameRecord.hash32(leaf.owner) else { return nil }
        return owner == Data(count: 32) ? .nobody(version: leaf.version) : .owned(owner: owner, version: leaf.version, since: leaf.since)
    }
}

/// The one change that made a head: what a place held before and after, and the path both are checked along.
struct NameChange: Codable, Equatable {
    var place: String
    var before: NameLeaf?
    var after: NameLeaf?
    var mask: String
    var siblings: [String]

    /// Whether this change, and nothing else, takes the tree from fingerprint `from` to fingerprint `to` in a head
    /// made on day `time`, and is a change the record allows: a new leaf starts at 1 with an owner, a leaf that stays
    /// gets another owner (or none) and a count one higher, dated that day, and only a leaf that is nobody's goes.
    func leads(from: String, to: String, time: UInt64) -> Bool {
        guard let place = NameRecord.hash32(place) else { return false }
        let nobody = Data(count: 32)
        func owner(_ leaf: NameLeaf) -> Data? { NameRecord.hash32(leaf.owner) }
        switch (before, after) {
        case let (nil, new?):
            guard let owner = owner(new), new.version == 1, owner != nobody, new.since == time else { return false }
        case let (old?, new?):
            guard let was = owner(old), let now = owner(new), old.version < .max, new.version == old.version + 1, was != now,
                  new.since == time else { return false }
        case let (old?, nil):
            guard owner(old) == nobody else { return false }
        case (nil, nil):
            return false
        }
        guard let fromRoot = NameRecord.hash32(from), let toRoot = NameRecord.hash32(to) else { return false }
        return NameRecord.root(place: place, leaf: before, mask: mask, siblings: siblings) == fromRoot
            && NameRecord.root(place: place, leaf: after, mask: mask, siblings: siblings) == toRoot
    }
}

/// A head with the change that made it.
struct NameEntry: Codable, Equatable {
    var head: NameHead
    var change: NameChange?
}

/// A friend's head that is ahead of this device's: compared once this device's record gets there.
struct WaitingHead: Codable, Equatable {
    var head: SeenHead
    var since: Date
    var fingerprint: String
    var persona: UUID?
}

/// What went wrong with the record, kept until the person has seen it.
struct NameTrouble: Codable, Equatable {
    enum Kind: String, Codable {
        /// The worse of two is the one kept.
        var weight: Int { self == .rewritten ? 3 : self == .differs ? 2 : 1 }
        /// The relay's newest head doesn't follow from the one this device saw before, or a change in the chain
        /// doesn't account for its head.
        case rewritten
        /// A friend's head and this device's are not on one chain. `with` is the friend's name.
        case differs
        /// The relay sent a path that doesn't lead to its head, sent none, sent a head it hadn't signed, or keeps
        /// failing to show how its newest head follows from the last.
        case unproved
        /// The outside witnesses haven't signed the record this device is shown, for days.
        case unwitnessed
    }
    var kind: Kind
    var with: String?
    var date: Date
    /// Two heads with one number and different hashes, both signed by the relay: proof anyone can check that it
    /// kept two records.
    var mine: SeenHead?
    var theirs: SeenHead?
}

enum NameRecord {
    static func sha(_ parts: Data...) -> Data {
        var hasher = SHA256()
        for part in parts { hasher.update(data: part) }
        return Data(hasher.finalize())
    }

    /// A hash as it travels: 32 bytes in base64, spelled the one way base64 spells them. The same bytes spelled another
    /// way (base64 has spare bits at the end) are refused, so that what is compared as text and what is hashed as bytes
    /// can never be two things.
    static func hash32(_ text: String) -> Data? {
        guard let data = Data(base64Encoded: text), data.count == 32, data.base64EncodedString() == text else { return nil }
        return data
    }

    static func bytes(_ value: UInt64) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    /// Where a username sits in the tree.
    static func place(_ handle: String) -> Data { sha(Data("pulshade.names.key.v1|".utf8), Data(handle.lowercased().utf8)) }

    /// What a leaf holds of its owner: a hash of the key and of the place, so that one key's names can't be told to be
    /// one person's from the record.
    static func owner(_ key: Data, at place: Data) -> Data { sha(Data("pulshade.names.owner.v2|".utf8), place, key) }
    static func owner(_ key: Data, of handle: String) -> Data { owner(key, at: place(handle)) }

    static func bit(_ key: Data, _ depth: Int) -> Bool {
        (key[key.startIndex + depth / 8] >> UInt8(7 - depth % 8)) & 1 == 1
    }

    static let depth = 256

    /// The hash of an empty subtree whose top is at each depth: zeros at the bottom, and each level up the hash of
    /// two of the level below.
    static let empty: [Data] = {
        var levels = [Data](repeating: Data(count: 32), count: depth + 1)
        for level in (0..<depth).reversed() { levels[level] = sha(Data([1]), levels[level + 1], levels[level + 1]) }
        return levels
    }()

    /// The fingerprint a path gives when `place` holds `leaf`. `mask` has a bit for each depth whose hash beside the
    /// path is in `siblings` (top first); the rest are those of empty subtrees.
    static func root(place: Data, leaf: NameLeaf?, mask: String, siblings: [String]) -> Data? {
        guard place.count == 32, let mask = hash32(mask), siblings.count <= depth else { return nil }
        var hash = Data(count: 32)
        if let leaf {
            guard let leafHash = leaf.hash(at: place) else { return nil }
            hash = leafHash
        }
        var left = siblings.count
        for level in (0..<depth).reversed() {
            var sibling = empty[level + 1]
            if bit(mask, level) {
                guard left > 0, let given = hash32(siblings[left - 1]) else { return nil }
                sibling = given
                left -= 1
            }
            hash = bit(place, level) ? sha(Data([1]), sibling, hash) : sha(Data([1]), hash, sibling)
        }
        return left == 0 ? hash : nil
    }

    /// The public half of the key the relay signs heads with, built into the app (`PulshadeRecordKey`). Nil in a build
    /// made for a development relay, which checks no signatures.
    nonisolated(unsafe) static var recordKey: Data? = builtKey.flatMap { Data(base64Encoded: $0) }.flatMap { $0.count == 32 ? $0 : nil }
    private static let builtKey = (Bundle.main.object(forInfoDictionaryKey: "PulshadeRecordKey") as? String)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    /// A build that was given a record key that isn't one. Nothing passes as signed then, rather than everything.
    static var recordKeyUnreadable: Bool { builtKey != nil && recordKey == nil }

    /// The relay hands out heads a page at a time: page `k` holds the heads numbered `k * page + 1` to `(k + 1) * page`.
    static let page: UInt64 = 256
    /// The relay keeps every head, so a device that has been away however long follows the chain from where it was.
    /// More pages behind than this (half a million changes) is not a gap a device falls into by being away, and is
    /// told to the person instead of followed.
    static let farPages: UInt64 = 2_000
    /// Most pages fetched while a lookup waits. Further behind than that, the catching up is done in the background
    /// and the lookup goes unchecked meanwhile.
    static let patientPages: UInt64 = 4
    /// The newest heads a device keeps, to compare with what friends say they have.
    static let kept = 1_024
    /// Friends' heads waiting for this device's record to reach them, at most.
    static let waiting = 200
    /// How long after a username changes owner a lookup of it says so.
    static let recent: TimeInterval = 7 * 86_400

    static func page(of seq: UInt64) -> UInt64 { seq == 0 ? 0 : (seq - 1) / page }

    /// Whether `entries` is the unbroken run from `older` to `newer`: numbered one after another, each signed, each
    /// naming the hash of the one before and dated no earlier, each made from the one before by exactly its own change,
    /// starting at the one and ending at the other.
    static func joins(_ entries: [NameEntry], from older: SeenHead, to newer: SeenHead) -> Bool {
        guard older.seq < newer.seq, newer.seq - older.seq < UInt64(Int.max / 2), entries.count == Int(newer.seq - older.seq) + 1,
              entries.first?.head.seq == older.seq, entries.first?.head.hash == older.hash else { return false }
        var last = entries[0].head
        for (offset, entry) in entries.enumerated().dropFirst() {
            guard entry.head.seq == older.seq + UInt64(offset), let lastHash = last.hash, hash32(entry.head.prev) == lastHash,
                  entry.head.time >= last.time, entry.head.seen?.signed == true, let change = entry.change,
                  change.leads(from: last.root, to: entry.head.root, time: entry.head.time) else { return false }
            last = entry.head
        }
        return last.hash == newer.hash
    }

    // MARK: Outside witnesses

    /// A witness: somebody else's server that signs the top hash of the list of heads at some length, and signs a
    /// longer list only when shown that it starts with the one it signed last. So only one list ever gets its
    /// signature, and a relay showing this device a record of its own can't get that one signed too.
    struct Witness: Equatable {
        var name: String
        var key: Data
    }

    /// Which witnesses this build goes by: the record's name among logs, how many of them have to have signed, and
    /// who they are. Built in (`PulshadeWitnesses`: the name, the number, then each witness's published key, with
    /// spaces between); nil in a build with none, which asks for no witnessing.
    struct Witnesses: Equatable {
        var origin: String
        var quorum: Int
        var witnesses: [Witness]

        init?(_ built: String) {
            let parts = built.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 3, let quorum = Int(parts[1]), quorum >= 1 else { return nil }
            let witnesses = parts.dropFirst(2).compactMap(NameRecord.witness)
            guard witnesses.count == parts.count - 2, quorum <= witnesses.count, Set(witnesses.map(\.name)).count == witnesses.count,
                  Set(witnesses.map(\.key)).count == witnesses.count else { return nil }
            (origin, self.quorum, self.witnesses) = (parts[0], quorum, Array(witnesses))
        }
    }

    private static let builtWitnesses = (Bundle.main.object(forInfoDictionaryKey: "PulshadeWitnesses") as? String)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    nonisolated(unsafe) static var witnesses: Witnesses? = builtWitnesses.flatMap(Witnesses.init)
    /// A build that was given witnesses that can't be read: nothing counts as witnessed then.
    static var witnessesUnreadable: Bool { builtWitnesses != nil && witnesses == nil }

    static func keyID(_ name: String, kind: UInt8, key: Data) -> Data { sha(Data(name.utf8), Data([0x0A, kind]), key).prefix(4) }

    /// A witness's published key: `<name>+<key id in hex>+<base64 of the kind byte and the key>`. Only Ed25519
    /// cosigning keys (kind 4) are taken.
    static func witness(_ vkey: String) -> Witness? {
        let parts = vkey.split(separator: "+", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[0].isEmpty, let raw = Data(base64Encoded: parts[2]), raw.count == 33, raw[raw.startIndex] == 4 else { return nil }
        let key = Data(raw.dropFirst())
        guard keyID(parts[0], kind: 4, key: key).map({ String(format: "%02x", $0) }).joined() == parts[1] else { return nil }
        return Witness(name: parts[0], key: key)
    }

    /// What a witness signs: whose list, how long, and its top hash.
    static func checkpoint(origin: String, size: UInt64, root: String) -> String { "\(origin)\n\(size)\n\(root)\n" }

    /// When this witness signed `checkpoint`, if `line` is its signature over it. The line has to be exactly as a
    /// witness writes it, with nothing after.
    static func cosigned(_ line: String, by witness: Witness, checkpoint: String) -> Date? {
        let prefix = "\u{2014} \(witness.name) "
        guard line.hasPrefix(prefix) else { return nil }
        let text = String(line.dropFirst(prefix.count))
        guard let signed = Data(base64Encoded: text), signed.base64EncodedString() == text,
              signed.count == 76, signed.prefix(4) == keyID(witness.name, kind: 4, key: witness.key),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: witness.key) else { return nil }
        let time = signed.dropFirst(4).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard time < UInt64(Int32.max) * 4, key.isValidSignature(signed.dropFirst(12), for: Data("cosignature/v1\ntime \(time)\n\(checkpoint)".utf8)) else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time))
    }

    /// How old a witness's signature may be and still count. A witness signs the same list again whenever it is asked,
    /// with the time, and the relay asks daily: an old signature is a relay showing an old record.
    static let witnessFresh: TimeInterval = 3 * 86_400

    /// The top hash that `path` gives for the head with hash `head` as number `seq` in the list of the first `size`.
    static func listedTop(head: Data, seq: UInt64, size: UInt64, path: [String]) -> Data? {
        guard seq >= 1, seq <= size, head.count == 32, path.count <= 64 else { return nil }
        var (at, last, hash) = (seq - 1, size - 1, sha(Data([0]), head))
        for step in path {
            guard last != 0, let beside = hash32(step) else { return nil }
            if at & 1 == 1 || at == last {
                hash = sha(Data([1]), beside, hash)
                while at & 1 == 0, at != 0 { at >>= 1; last >>= 1 }
            } else {
                hash = sha(Data([1]), hash, beside)
            }
            at >>= 1
            last >>= 1
        }
        return last == 0 ? hash : nil
    }
}

/// The newest length of the record's list of heads that witnesses have signed, as the relay hands it out.
struct NameWitnessed: Codable, Equatable {
    var size: UInt64
    var root: String
    var cosignatures: [String]
    var path: [String]

    /// Whether enough of this build's witnesses signed it, lately: not longer ago than `NameRecord.witnessFresh`, and
    /// not at a time still a day off.
    func signed(by witnesses: NameRecord.Witnesses, now: Date = Date()) -> Bool {
        guard cosignatures.count <= 32, NameRecord.hash32(root) != nil else { return false }
        let checkpoint = NameRecord.checkpoint(origin: witnesses.origin, size: size, root: root)
        return witnesses.witnesses.filter { witness in
            cosignatures.contains { line in
                guard let at = NameRecord.cosigned(line, by: witness, checkpoint: checkpoint) else { return false }
                return now.timeIntervalSince(at) < NameRecord.witnessFresh && at.timeIntervalSince(now) < 86_400
            }
        }.count >= witnesses.quorum
    }

    /// Whether the head with this hash is the one of that number in the list the witnesses signed.
    func holds(_ head: SeenHead) -> Bool {
        head.seq == size && NameRecord.listedTop(head: head.hash, seq: size, size: size, path: path) == NameRecord.hash32(root)
    }
}
