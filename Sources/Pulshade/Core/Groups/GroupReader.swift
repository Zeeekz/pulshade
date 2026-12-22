import Foundation
import CryptoKit
import os

// Reading a group: posts as their senders signed them, each sender chain's position, and the pairwise sessions
// between member devices that hand chains over (see docs/groups-design.md, section 21).

/// One chain post of a group exactly as its sender signed it (`GroupSeal`): the signed fields, the sealed post, and the
/// key for that one post (`SenderChain.step`), which opens it and nothing else on the chain. A member keeps one with
/// each post it read or made from build 24 on (`Message.signedPost`), in the vault like the rest, so it can hand the post
/// to a newcomer as it was said (`Payload.groupHistory`): the newcomer checks it against the sender's key in the group's
/// settings, so whoever hands it over can leave posts out, but not change or make one up.
struct SignedGroupPost: Codable, Equatable {
    var epoch: Int
    var sender: Data
    var device: Data
    var index: UInt32
    var signature: Data
    var inner: Data
    var messageKey: Data

    /// The biggest sealed post kept, or taken from someone handing it on: a few lines with a small picture fit, a post
    /// with a big photo inside (only when its upload failed) is not kept, and isn't handed on.
    static let maxInner = 64 * 1024
}

/// What a member keeps to read others in one group: each sender device's chain where it has got to, and keys for
/// messages skipped over (arrived out of order), so each one opens once and the key is then forgotten. A chain is only
/// ever started from what its sender device handed over (`start`), never worked out from the epoch key.
struct GroupReader: Codable, Equatable {
    /// "epoch|sender hex|device hex" → the chain's next position.
    var chains: [String: SenderChain] = [:]
    /// "epoch|sender hex|device hex|index" → that message's key.
    var skipped: [String: Data] = [:]
    /// "epoch|sender hex|device hex" → the first position this device was given: a post from before it was never
    /// readable here (ask for it), one from after it and before the chain's position has been read (or skipped).
    var starts: [String: UInt32]? = [:]
    /// "epoch|sender hex|device hex" → posts from before `starts` whose keys were filled in later from a chain handed over
    /// again: each counts as read once used, so a copy posted again isn't opened twice, while the others from back then
    /// can still be asked for.
    var filled: [String: Set<UInt32>]?
    /// Chains passed on by someone other than the device they belong to (a channel's follower gets staff chains from the
    /// staff member who invited it), until a post that device signed opens with one: only then is it known to be that
    /// device's. One that doesn't open such a post is dropped (`dropUnproven`) and asked for again, so nobody passing
    /// chains on can plant one of their own making that keeps the real one out.
    var unproven: Set<String>?

    static let maxSkip: UInt32 = 2_000
    /// Most keys kept for one sender's skipped messages, and in all.
    static let maxSkippedPerSender = 1_000
    static let maxSkipped = 20_000
    /// Most devices (chains) one member may post from in one epoch.
    static let maxDevicesPerSender = 16
    /// Most posting devices followed in one epoch, all members together.
    static let maxChainsPerEpoch = 2_000

    enum Lookup: Equatable {
        case key(Data)
        /// No key for it here: the sender device's chain isn't followed, or not from that far back. Hold it and ask.
        case missing
        /// Already opened (or skipped and let go): a copy, dropped.
        case used
    }

    static func id(epoch: Int, sender: Data, device: Data) -> String { "\(epoch)|\(sender.hex)|\(device.hex)" }

    /// Whether this sender device's chain is followed already.
    func follows(epoch: Int, sender: Data, device: Data) -> Bool { chains[Self.id(epoch: epoch, sender: sender, device: device)] != nil }

    /// The key for `index` of `sender`'s chain in `epoch`, used up (it can't be had twice).
    mutating func messageKey(epoch: Int, sender: Data, device: Data, index: UInt32) -> Lookup {
        let id = Self.id(epoch: epoch, sender: sender, device: device)
        if let key = skipped.removeValue(forKey: "\(id)|\(index)") { return .key(key) }
        guard var chain = chains[id] else { return .missing }
        if index < chain.index {
            return index < (starts?[id] ?? 0) && filled?[id]?.contains(index) != true ? .missing : .used
        }
        guard index - chain.index <= Self.maxSkip else { return .missing }
        while chain.index < index {
            let (key, next) = chain.step()
            skipped["\(id)|\(chain.index)"] = key
            chain = next
        }
        let (key, next) = chain.step()
        chains[id] = next
        trim(id: id, senderPrefix: "\(epoch)|\(sender.hex)|", index: index)
        return .key(key)
    }

    /// A chain position handed over by its sender device (or, in a channel, passed on by staff). A chain not followed yet
    /// starts there. One followed already gains only keys for `wanted` (posts held here, unread) from before its position;
    /// nothing else is kept, so no key of a post already read is ever made again. True if anything was taken.
    @discardableResult
    mutating func start(epoch: Int, sender: Data, device: Data, chain given: SenderChain, wanted: [UInt32] = [], proven: Bool = true) -> Bool {
        guard given.key.count == 32, given.index < GroupSeal.directIndex else { return false }
        let id = Self.id(epoch: epoch, sender: sender, device: device)
        if starts == nil { starts = [:] }
        // A chain from its own device replaces one passed on that no post has proved yet.
        if proven, unproven?.contains(id) == true { drop(id) }
        if let held = chains[id] {
            // Nothing proved is extended from a source that proves nothing either.
            if !proven, unproven?.contains(id) == true { return false }
            // Far further on than this device could step to: the chain goes on from there (what lies between is lost).
            if given.index > held.index, given.index - held.index > Self.maxSkip {
                chains[id] = given
                return true
            }
            guard given.index < held.index else { return false }
            let floor = starts?[id] ?? 0
            var chain = given
            var took = false
            for index in Set(wanted).sorted() where index >= given.index && index < held.index && index < floor
                && index - given.index <= Self.maxSkip && skipped["\(id)|\(index)"] == nil && filled?[id]?.contains(index) != true {
                while chain.index < index { chain = chain.step().next }
                skipped["\(id)|\(index)"] = chain.step().messageKey
                filled = filled ?? [:]
                filled?[id, default: []].insert(index)
                took = true
            }
            return took
        }
        let senderPrefix = "\(epoch)|\(sender.hex)|"
        if chains.keys.count(where: { $0.hasPrefix(senderPrefix) }) >= Self.maxDevicesPerSender { return false }
        if chains.keys.count(where: { $0.hasPrefix("\(epoch)|") }) >= Self.maxChainsPerEpoch { return false }
        chains[id] = given
        starts?[id] = given.index
        if !proven { unproven = (unproven ?? []).union([id]) }
        return true
    }

    /// A post from this sender device opened: its chain is that device's.
    mutating func proved(epoch: Int, sender: Data, device: Data) {
        guard unproven?.isEmpty == false else { return }
        unproven?.remove(Self.id(epoch: epoch, sender: sender, device: device))
        if unproven?.isEmpty == true { unproven = nil }
    }

    /// A post this sender device signed didn't open with a chain that was passed on and not yet proved: the chain isn't
    /// that device's, and goes (with its skipped keys), so the real one can be taken. True if it went.
    mutating func dropUnproven(epoch: Int, sender: Data, device: Data) -> Bool {
        let id = Self.id(epoch: epoch, sender: sender, device: device)
        guard unproven?.contains(id) == true else { return false }
        drop(id)
        return true
    }

    private mutating func drop(_ id: String) {
        chains[id] = nil
        starts?[id] = nil
        filled?[id] = nil
        skipped = skipped.filter { !$0.key.hasPrefix(id + "|") }
        unproven?.remove(id)
        if unproven?.isEmpty == true { unproven = nil }
    }

    /// A sender who skips a lot only pushes out their own oldest gaps, never anyone else's. Only looked at when this
    /// message skipped some and there could be too many: an ordinary message costs nothing here.
    private mutating func trim(id: String, senderPrefix: String, index: UInt32) {
        guard skipped.count > Self.maxSkippedPerSender, index > 0, skipped["\(id)|\(index - 1)"] != nil else { return }
        let theirs = skipped.keys.filter { $0.hasPrefix(senderPrefix) }
        let cap = skipped.count > Self.maxSkipped ? 0 : Self.maxSkippedPerSender
        if theirs.count > cap {
            let oldest = theirs.sorted { (UInt32($0.split(separator: "|").last ?? "") ?? 0) < (UInt32($1.split(separator: "|").last ?? "") ?? 0) }
            for k in oldest.prefix(theirs.count - cap) { skipped[k] = nil }
        }
    }

    /// Forgets everything about one epoch (its key was replaced by the one the group settled on).
    mutating func forget(epoch: Int) {
        chains = chains.filter { !$0.key.hasPrefix("\(epoch)|") }
        skipped = skipped.filter { !$0.key.hasPrefix("\(epoch)|") }
        starts = starts?.filter { !$0.key.hasPrefix("\(epoch)|") }
        filled = filled?.filter { !$0.key.hasPrefix("\(epoch)|") }
        unproven = unproven?.filter { !$0.hasPrefix("\(epoch)|") }
    }

    /// Forgets everything about epochs before `epoch`. Only for epochs no longer read: while one is, what was opened in
    /// it must be remembered, so an old envelope posted again isn't taken a second time.
    mutating func drop(before epoch: Int) {
        let keep = { (k: String) in (Int(k.split(separator: "|").first ?? "") ?? 0) >= epoch }
        chains = chains.filter { keep($0.key) }
        skipped = skipped.filter { keep($0.key) }
        starts = starts?.filter { keep($0.key) }
        filled = filled?.filter { keep($0.key) }
        unproven = unproven?.filter(keep)
    }
}

// MARK: - Pairwise sessions between member devices

/// One sender device's chain at a position, handed to one reader device. Who it belongs to is said here, but a reader
/// takes it in a group only over its session with that very device (and in a channel only from the staff member who
/// invited it): a wrong key opens nothing, and every post is signed by its sender anyway.
struct GroupChainKey: Codable, Equatable {
    var epoch: Int
    var sender: Data
    var device: Data
    var index: UInt32
    var key: Data

    var chain: SenderChain { SenderChain(key: key, index: index) }
    var isValid: Bool { (0..<Int(Int32.max)).contains(epoch) && sender.count == 32 && device.count == GroupSeal.deviceLength && key.count == 32 && index < GroupSeal.directIndex }
}

/// "Hand me your chain in `epoch` from message `index` on": a reader holding a post it can't open.
struct GroupChainWant: Codable, Equatable, Hashable {
    var epoch: Int
    var sender: Data
    var device: Data
    var index: UInt32

    var chainID: String { GroupReader.id(epoch: epoch, sender: sender, device: device) }
    var isValid: Bool { (0..<Int(Int32.max)).contains(epoch) && sender.count == 32 && device.count == GroupSeal.deviceLength && index < GroupSeal.directIndex }
}

/// What travels over a pairwise session: chain positions, and asks for them.
struct GroupDirectBody: Codable, Equatable {
    var keys: [GroupChainKey]?
    var wants: [GroupChainWant]?

    static let maxEach = 64
}

/// One item of a direct post, for one member device (`to`, `device`): a session being asked for (`hello`, with what is
/// wanted, which is no secret, alongside), the answer to one (`accept` and the first message on it), or a message on a
/// session that is open.
struct GroupDirect: Codable, Equatable {
    var to: Data
    var device: Data
    var hello: SessionInit?
    var wants: [GroupChainWant]?
    var accept: SessionAccept?
    var message: RatchetMessage?

    /// Most items one direct post may carry.
    static let maxItems = 1_200
    /// Most items of one post meant for this device that are looked at (all from the one device that posted it), and of
    /// those, only the first ask for a session.
    static let maxForOneDevice = 64
}

/// This device's pairwise session with one device of one member (another member's, or another of this account's own),
/// in one group. It is the Double Ratchet 1:1 chats use, with its sparse post-quantum ratchet, opened by the same
/// exchange (`GroupHandshake`) between the two members' group keys: fresh X25519 and ML-KEM-768 keys on both sides, thrown
/// away once it opens. So what goes over it can't be opened again from either phone later.
struct GroupPeer: Codable, Equatable {
    var member: Data
    var device: Data
    var session: Ratchet?
    /// This device asked for a session (`hello`) and waits for the answer.
    var pending: PendingHandshake?
    /// Their asks this device has answered (their one-off keys), so one posted again isn't answered twice.
    var answered: [Data] = []
    /// What waits for the session to open: chain positions to hand over.
    var queued: [GroupChainKey]?
    var used = Date()
    /// When this device last had to start over (a message that didn't open), so it isn't done on every post.
    var resetAt: Date?
    /// The lowest position of this device's own chain in each epoch (by number, as text) this device hands that device:
    /// where it was first given it, and, once that device has shown it got it, where this device's chain was then. So
    /// whoever takes that device can't ask for what it has already read.
    var floor: [String: UInt32]?
    /// Epochs whose chain this device handed that device that it hasn't shown it got yet (by sending anything that opens
    /// on the session since).
    var unconfirmed: [String]?
    /// When the session opened (the relay's time on the post that opened it): an ask for a new one from before is not
    /// taken while it works.
    var openedAt: Date?
    /// When a message from that device last didn't open here: its ask for a new session is taken then. Also when an ask of
    /// theirs was let go for one of this device's own that had long gone unanswered: the next is taken.
    var failedAt: Date?
    /// The epoch this device first met that one in, so a member can't make up device after device.
    var metIn: Int?

    static func id(member: Data, device: Data) -> String { "\(member.hex)|\(device.hex)" }

    /// Told apart by who, the state of the ask, and when the session was last used (every message moves that on).
    static func == (a: GroupPeer, b: GroupPeer) -> Bool {
        a.member == b.member && a.device == b.device && a.used == b.used && a.answered == b.answered && a.queued == b.queued
            && a.resetAt == b.resetAt && a.pending?.ephemeral == b.pending?.ephemeral && (a.session == nil) == (b.session == nil)
            && a.floor == b.floor && a.unconfirmed == b.unconfirmed && a.openedAt == b.openedAt && a.failedAt == b.failedAt
    }

    /// Most sessions one group keeps: past it, the ones unused longest go.
    static let maxPerGroup = 3_000
    /// Most devices of one member met for the first time in one epoch.
    static let maxNewPerMember = 16
    /// How long after a message from a device didn't open its ask for a new session is taken, though one is open.
    static let failedWindow: TimeInterval = 86_400
    /// An ask that got no answer is made again after this long.
    static let helloRetry: TimeInterval = 600
}
