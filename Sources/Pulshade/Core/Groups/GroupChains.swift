import Foundation
import CryptoKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import SwiftUI
import Network
#if canImport(PulshadeShared)
import PulshadeShared
#endif
#if os(iOS)
import UIKit
#endif

// Sender chains handed over pairwise sessions, and passed on to a channel's followers.

// MARK: - Chains handed over pairwise sessions

/// Where each sender device's chain starts reaches every other member device over a pairwise session (`GroupPeer`),
/// never in the posts themselves (see docs/groups-design.md, section 21). A device hands its chain over when it first posts
/// in an epoch (to every device it has a session with), when a session opens (where it is now), and whenever a device asks
/// for a post it holds and can't open. Sessions are opened on demand, by whoever needs one, in the group's own mailbox, and
/// make no friends and show no chat. A channel's followers never post: the staff member who invited each one passes the
/// chains on over their 1:1 chat.
extension AppModel {
    /// How long a device that wouldn't hand its chain from as far back as was asked is left alone before it is asked again
    /// (on top of `keyAskCooldown`).
    static let chainRefusedPause: TimeInterval = 6 * 3600

    /// How far a chain is stepped to answer an ask (an epoch is a few hundred posts at most from one device).
    static let maxChainSteps: UInt32 = 20_000

    /// This device's chain in `epoch` at message `index` (no earlier than where it began, no later than where it is), to
    /// hand to a device. Where it may be handed from is up to the caller (`handOverFrom`, `followerFloor`).
    private func myChain(epoch: Int, from index: UInt32, at i: Int) -> GroupChainKey? {
        guard let shared = data.conversations[i].shared, let tag = shared.myTag,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              let start = shared.chainStarts?[String(epoch)], let now = shared.chains[String(epoch)] else { return nil }
        let target = min(max(index, start.index), now.index)
        guard target - start.index <= Self.maxChainSteps else { return nil }
        var chain = start
        while chain.index < target { chain = chain.step().next }
        return GroupChainKey(epoch: epoch, sender: keys.publicKey, device: tag, index: chain.index, key: chain.key)
    }

    /// The same chain moved on to `index` (never back).
    private static func stepped(_ k: GroupChainKey, to index: UInt32) -> GroupChainKey? {
        guard index > k.index else { return k }
        guard index - k.index <= maxChainSteps else { return nil }
        var chain = k.chain
        while chain.index < index { chain = chain.step().next }
        return GroupChainKey(epoch: k.epoch, sender: k.sender, device: k.device, index: chain.index, key: chain.key)
    }

    /// Whether a member device may be handed chains here and talk pairwise: a member of a group; in a channel, staff.
    private func mayPair(_ member: Data, in shared: SharedGroup) -> Bool {
        shared.settings.kind == .channel ? shared.settings.isAdmin(member) : shared.settings.isMember(member)
    }

    /// Whether this device may open sessions with other members and ask them for their chains. A group's newcomer may
    /// while still joining, so it has the chains of what is said in the meantime once the settings that list it come. That
    /// gives nothing away: whoever is asked hands chains only to members its own settings list.
    private func mayPairAsMe(_ me: Data, in shared: SharedGroup) -> Bool {
        mayPair(me, in: shared) || (shared.joining && shared.settings.kind == .group)
    }

    /// Where this device's chain in `epoch` may be handed to `peer` from, when it asks for `index`: never before the
    /// peer's floor. A device met for the first time starts where the chain is now if another device of the same member
    /// has been handed it already (one made up by whoever took a member's phone reads nothing said before); if none has, no
    /// device of that member could read any of it, and the ask is answered as made. A member's genuinely linked devices
    /// pass what they are handed to each other (`SyncEvent.groupChains`), so floors hold against a phone once it is
    /// unlinked and the group keys renewed, not while it is still linked.
    private func handOverFrom(_ index: UInt32, epoch: Int, to peer: GroupPeer, at i: Int) -> UInt32? {
        guard let shared = data.conversations[i].shared, let now = shared.chains[String(epoch)] else { return nil }
        let n = String(epoch)
        if let floor = peer.floor?[n] { return max(index, floor) }
        let id = GroupPeer.id(member: peer.member, device: peer.device)
        let another = (shared.peers ?? [:]).contains { $0.key != id && $0.value.member == peer.member && $0.value.floor?[n] != nil }
        return another ? max(index, now.index) : index
    }

    /// Chain positions handed to a peer: the lowest is its floor in that epoch (if it has none yet), and each waits for the
    /// peer to show it got it.
    private static func noteHanded(_ keys: [GroupChainKey], to peer: inout GroupPeer) {
        guard !keys.isEmpty else { return }
        var floor = peer.floor ?? [:]
        var waiting = peer.unconfirmed ?? []
        for k in keys {
            let n = String(k.epoch)
            floor[n] = min(floor[n] ?? k.index, k.index)
            if !waiting.contains(n) { waiting.append(n) }
        }
        peer.floor = floor
        peer.unconfirmed = waiting
    }

    /// The peer sent something that opened on the session after this device handed it chains: it holds them, and steps
    /// them on itself, so from now on it is handed nothing from before where this device's chains are now.
    private static func confirmHanded(_ peer: inout GroupPeer, chains: [String: SenderChain]) {
        guard let waiting = peer.unconfirmed, !waiting.isEmpty else { return }
        var floor = peer.floor ?? [:]
        for n in waiting { if let now = chains[n] { floor[n] = max(floor[n] ?? 0, now.index) } }
        peer.floor = floor
        peer.unconfirmed = nil
    }

    /// This device's chains for a peer: as its asks want them (no earlier than `handOverFrom` allows; asks for other
    /// devices' chains are not for this one), and with `current` every other epoch's where it is now. Noted on the peer.
    private func handOver(_ wants: [GroupChainWant], current: Bool, to peer: inout GroupPeer, at i: Int) -> [GroupChainKey] {
        guard let shared = data.conversations[i].shared, let tag = shared.myTag,
              let me = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return [] }
        var lowest: [Int: UInt32] = [:]
        for want in wants.prefix(GroupDirectBody.maxEach) where want.isValid && want.sender == me.publicKey && want.device == tag {
            lowest[want.epoch] = min(lowest[want.epoch] ?? want.index, want.index)
        }
        var out: [GroupChainKey] = []
        for (epoch, index) in lowest.sorted(by: { $0.key < $1.key }) {
            guard let from = handOverFrom(index, epoch: epoch, to: peer, at: i), let k = myChain(epoch: epoch, from: from, at: i) else { continue }
            out.append(k)
        }
        if current {
            // A device just met gets each other epoch's chain (since the epoch they met in) from where it may start: the
            // start of the epoch's chain, as any member in it could read, unless another device of the same member was handed
            // it first (then from where it is now: see `handOverFrom`). Handed only where it is now, it could never open what this device posted in the
            // epoch before they met, and asking later would find the floor already past it.
            for k in currentPositions(except: Set(out.map(\.epoch)), at: i) {
                // Only epochs since the two met: of an older one (from before a newcomer was in) nothing said before.
                guard k.epoch >= (peer.metIn ?? Int.max) else { out.append(k); continue }
                let start = data.conversations[i].shared?.chainStarts?[String(k.epoch)]?.index ?? k.index
                let from = min(k.index, handOverFrom(start, epoch: k.epoch, to: peer, at: i) ?? k.index)
                out.append(from < k.index ? (myChain(epoch: k.epoch, from: from, at: i) ?? k) : k)
            }
        }
        Self.noteHanded(out, to: &peer)
        return out
    }

    /// Hands where this device's chain in `epoch` starts to every member device it has a session with (queued for any
    /// whose session is still being opened). Devices it has none with ask when they see the post. In a channel, staff also
    /// pass it to the followers they invited.
    func handOutChainStart(_ start: SenderChain, epoch: Int, at i: Int) {
        guard let shared = data.conversations[i].shared, let tag = shared.myTag,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return }
        let key = GroupChainKey(epoch: epoch, sender: keys.publicKey, device: tag, index: start.index, key: start.key)
        var items: [GroupDirect] = []
        for peer in (shared.peers ?? [:]).values where mayPair(peer.member, in: shared) && !(peer.member == keys.publicKey && peer.device == tag) {
            let id = GroupPeer.id(member: peer.member, device: peer.device)
            if var p = data.conversations[i].shared?.peers?[id] {
                Self.noteHanded([key], to: &p)
                data.conversations[i].shared?.peers?[id] = p
            }
            if let item = directItem(GroupDirectBody(keys: [key]), to: peer.member, device: peer.device, at: i) { items.append(item) }
        }
        postDirect(items, at: i, chainEpoch: epoch)
        if shared.settings.kind == .channel, epoch != 0 { passToFollowers(key, accounts: nil, at: i) }
    }

    /// One item for a member device carrying `body`: a message on the session if it can write; otherwise an ask for a
    /// session (with what is wanted alongside), the chain positions waiting until it opens. Nil when nothing goes now.
    private func directItem(_ body: GroupDirectBody, to member: Data, device: Data, at i: Int) -> GroupDirect? {
        guard var shared = data.conversations[i].shared, !shared.gone, member.count == 32, device.count == GroupSeal.deviceLength else { return nil }
        let id = GroupPeer.id(member: member, device: device)
        var peers = shared.peers ?? [:]
        var peer = peers[id] ?? GroupPeer(member: member, device: device, metIn: shared.current?.number)
        if shared.myTag == nil { shared.myTag = .random(GroupSeal.deviceLength) }
        var item: GroupDirect?
        if var session = peer.session, session.canSend, let plain = try? JSONEncoder.pulshade.encode(body),
           let message = try? session.encrypt(plain) {
            peer.session = session
            peer.used = Date()
            item = GroupDirect(to: member, device: device, message: message)
        } else {
            if let keys = body.keys, !keys.isEmpty { peer.queued = Array(((peer.queued ?? []) + keys).suffix(GroupDirectBody.maxEach)) }
            if peer.pending.map({ Date().timeIntervalSince($0.startedAt) > GroupPeer.helloRetry }) ?? true,
               let (pending, hello) = try? GroupHandshake.start() {
                peer.pending = pending
                item = GroupDirect(to: member, device: device, hello: hello, wants: body.wants.map { Array($0.prefix(GroupDirectBody.maxEach)) })
            }
        }
        peers[id] = peer
        shared.peers = peers
        data.conversations[i].shared = shared
        return item
    }

    /// Posts direct items: in a channel in the staff mailbox (followers needn't see staff talk among themselves), in a
    /// group in the current epoch's. As many posts as it takes to fit.
    private func postDirect(_ items: [GroupDirect], at i: Int, chainEpoch: Int? = nil, inEpoch asked: Int? = nil) {
        guard !items.isEmpty, var shared = data.conversations[i].shared, !shared.gone,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              shared.settings.isMember(keys.publicKey) || mayPairAsMe(keys.publicKey, in: shared), let tag = shared.myTag else { return }
        let channel = shared.settings.kind == .channel
        // An answer goes where it was asked, if this device still reads that epoch: across a change of epoch the asker may
        // not have the new key yet, and may be asking for the very chains that would give it.
        let answered = channel ? nil : asked.flatMap { shared.epoch($0) }
        guard let epoch = answered ?? (channel ? shared.staffEpoch : nil) ?? shared.current else { return }
        let gid = data.conversations[i].wireID
        let wake = items.contains { $0.hello != nil || $0.wants != nil }
        var batches = stride(from: 0, to: items.count, by: 300).map { Array(items[$0..<min($0 + 300, items.count)]) }
        while let batch = batches.first {
            batches.removeFirst()
            guard let plain = try? Payload.groupDirect(batch).wire(framed: false) else { continue }
            if !GroupSeal.fits(payload: plain.count) {
                if batch.count > 1 { batches.insert(contentsOf: [Array(batch.prefix(batch.count / 2)), Array(batch.dropFirst(batch.count / 2))], at: 0) }
                continue
            }
            guard let blob = try? GroupSeal.sealDirect(plain, group: gid, epoch: epoch, keys: keys, device: tag) else { continue }
            // The sessions these were sealed with have moved on: saved before any of it leaves.
            sealsMade += 1
            shared.outbox.append(GroupOutgoing(sendID: epoch.sendID, days: epoch.days, blob: blob, message: nil, wake: wake,
                                               ephemeral: false, epoch: epoch.number))
        }
        data.conversations[i].shared = shared
        kick()
    }

    /// Asks the devices that posted for their chains from each want's index on, ten minutes apart for each chain, all in
    /// one direct post (one item per device). A channel's follower asks the staff member who invited it, over their 1:1 chat.
    private func askForChains(_ wants: [GroupChainWant], at i: Int) {
        guard !wants.isEmpty, let shared = data.conversations[i].shared, !shared.gone,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              !shared.joining || isFollower(data.conversations[i]) || mayPairAsMe(keys.publicKey, in: shared) else { return }
        let now = Date()
        var asked = (shared.chainAsked ?? [:]).filter { now.timeIntervalSince($0.value) < 86_400 }
        var due: [GroupChainWant] = []
        for want in wants where want.isValid && !(want.sender == keys.publicKey && want.device == shared.myTag) {
            guard now.timeIntervalSince(asked[want.chainID] ?? .distantPast) > Self.keyAskCooldown else { continue }
            asked[want.chainID] = now
            due.append(want)
        }
        guard !due.isEmpty else { return }
        data.conversations[i].shared?.chainAsked = asked
        if isFollower(data.conversations[i]) {
            let staff = due.filter { $0.epoch != 0 && shared.settings.isMember($0.sender) }
            for start in stride(from: 0, to: staff.count, by: 16) {
                noticeToInviter(.groupChainWanted(group: data.conversations[i].wireID, wants: Array(staff[start..<min(start + 16, staff.count)])),
                                of: data.conversations[i])
            }
            return
        }
        guard mayPairAsMe(keys.publicKey, in: shared) else { return }
        let byDevice = Dictionary(grouping: due.filter { mayPair($0.sender, in: shared) }) { GroupPeer.id(member: $0.sender, device: $0.device) }
        var items: [GroupDirect] = []
        for (_, theirs) in byDevice.sorted(by: { $0.key < $1.key }) {
            guard let first = theirs.first else { continue }
            if let item = directItem(GroupDirectBody(wants: Array(theirs.prefix(GroupDirectBody.maxEach))), to: first.sender, device: first.device, at: i) {
                items.append(item)
            }
        }
        postDirect(items, at: i)
    }

    /// For each sender device with posts held here that this device can't open: the earliest such post.
    private func heldWants(at i: Int) -> [String: GroupChainWant] {
        guard let shared = data.conversations[i].shared, let held = shared.heldMail, !held.isEmpty else { return [:] }
        let gid = data.conversations[i].wireID
        var out: [String: GroupChainWant] = [:]
        for item in held {
            guard let epoch = shared.epoch(item.epoch), let outer = try? GroupSeal.outer(item.blob, group: gid, epoch: epoch),
                  !outer.isDirect, shared.settings.isMember(outer.sender) else { continue }
            let want = GroupChainWant(epoch: item.epoch, sender: outer.sender, device: outer.device, index: outer.index)
            if let have = out[want.chainID], have.index <= want.index { continue }
            out[want.chainID] = want
        }
        return out
    }

    /// Held posts whose sender device has handed over its chain only from a later post on: it won't hand it from further
    /// back (see `handOverFrom`), so these never open as they are.
    private func refused(at i: Int) -> [HeldGroupMail] {
        guard let shared = data.conversations[i].shared, let held = shared.heldMail, !held.isEmpty else { return [] }
        let gid = data.conversations[i].wireID
        return held.filter { item in
            guard item.chain == true, let epoch = shared.epoch(item.epoch),
                  let outer = try? GroupSeal.outer(item.blob, group: gid, epoch: epoch), !outer.isDirect else { return false }
            let id = GroupReader.id(epoch: item.epoch, sender: outer.sender, device: outer.device)
            return shared.reader.unproven?.contains(id) != true && (shared.reader.starts?[id]).map { outer.index < $0 } == true
        }
    }

    /// How long after the last ask the next one goes, by how many there have been. After these, no more.
    static let refusedWaits: [TimeInterval] = [3600, 3600, 8 * 3600, 24 * 3600]

    /// When the first of them was posted, if it's time to ask the members to post again, and the asks counted with this one
    /// (`SharedGroup.refusedAsks`) for every sender with posts among them. Counted by sender, so posts of someone who comes
    /// back days later are still asked for.
    func refusedDue(at i: Int, now: Date) -> (first: Date?, asks: [String: Int]?) {
        let refused = refused(at: i)
        guard let shared = data.conversations[i].shared, !refused.isEmpty else { return (nil, nil) }
        let asks = shared.refusedAsks ?? [:]
        let since = now.timeIntervalSince(shared.catchUpAsked ?? .distantPast)
        let senders = Set(refused.compactMap { $0.from?.hex })
        let due = senders.filter { asks[$0, default: 0] < Self.refusedWaits.count && since > Self.refusedWaits[asks[$0, default: 0]] }
        guard !due.isEmpty else { return (nil, shared.refusedAsks) }
        return (refused.filter { $0.from.map { due.contains($0.hex) } == true }.map(\.at).min(),
                Dictionary(uniqueKeysWithValues: senders.map { ($0, asks[$0, default: 0] + 1) }))
    }

    /// `sender` posted something it said earlier (`said`, by this device's clock) again, after this device asked
    /// (`groupCatchUp`), and it's new here: the held post of theirs it stands for, the one from nearest that time, needn't
    /// be held or asked for any more. One at a time: what they can't post again stays, and is said to be missing in the end.
    func noteCaughtUp(from sender: Data, said: Date, deposited: Date?, at i: Int) {
        guard let asked = data.conversations[i].shared?.catchUpAsked, said < asked, let deposited, deposited > asked.addingTimeInterval(-60) else { return }
        func apart(_ m: HeldGroupMail) -> TimeInterval { abs(m.at.timeIntervalSince(said)) }
        guard let here = refused(at: i).filter({ $0.from == sender && apart($0) < 120 }).min(by: { apart($0) < apart($1) }) else { return }
        data.conversations[i].shared?.heldMail?.removeAll { $0.epoch == here.epoch && $0.seq == here.seq }
    }

    /// Held posts whose chain hasn't come: asked for again (each chain ten minutes apart), in one direct post.
    func askForHeldChains(at i: Int) {
        askForChains(heldWants(at: i).values.sorted { $0.chainID < $1.chainID }, at: i)
    }

    /// The groups that held posts for want of a chain while a fetch was read: asked for now, one direct post each.
    func askDueChains() {
        let due = chainAsksDue
        chainAsksDue = []
        for id in due { if let i = index(of: id) { askForHeldChains(at: i) } }
    }

    /// The indexes of held posts for each chain, so a chain handed over from further back fills in just those.
    private func heldIndexes(at i: Int) -> [String: [UInt32]] {
        guard let shared = data.conversations[i].shared, let held = shared.heldMail, !held.isEmpty else { return [:] }
        let gid = data.conversations[i].wireID
        var out: [String: [UInt32]] = [:]
        for item in held {
            guard let epoch = shared.epoch(item.epoch), let outer = try? GroupSeal.outer(item.blob, group: gid, epoch: epoch), !outer.isDirect else { continue }
            out[GroupReader.id(epoch: item.epoch, sender: outer.sender, device: outer.device), default: []].append(outer.index)
        }
        return out
    }

    /// Takes chain positions in: only a sender device's own (`from`), or, with `from` nil, any staff device's (passed on
    /// by the staff member who invited this follower). True if any was new.
    private func takeChainKeys(_ keys: [GroupChainKey], from: (member: Data, device: Data)?, at i: Int) -> Bool {
        guard var shared = data.conversations[i].shared, !shared.gone else { return false }
        let held = heldIndexes(at: i)
        var took = false
        for k in keys.prefix(GroupDirectBody.maxEach) where k.isValid {
            if let from, k.sender != from.member || k.device != from.device { continue }
            guard k.epoch == 0 ? shared.staffEpoch != nil : shared.epoch(k.epoch) != nil else { continue }
            let id = GroupReader.id(epoch: k.epoch, sender: k.sender, device: k.device)
            // Passed on by someone else (a channel's inviter), it stands only once a post its device signed opens with it.
            if shared.reader.start(epoch: k.epoch, sender: k.sender, device: k.device, chain: k.chain, wanted: held[id] ?? [],
                                   proven: from != nil) {
                took = true
                shared.chainAsked?[id] = nil
            } else if shared.chainAsked?[id] != nil, let waiting = held[id], waiting.allSatisfy({ $0 < k.index }) {
                // Everything held here is from before the place the answer starts at: the device won't hand its chain from
                // further back, and asked again it says the same, so the two phones would ask and answer without end. Asked
                // once more some hours on, no sooner.
                shared.chainAsked?[id] = Date().addingTimeInterval(Self.chainRefusedPause)
            }
        }
        data.conversations[i].shared = shared
        return took
    }

    /// Whether this device's own ask for a session (`pending`) can be given up for theirs, posted at `asked`: ours is older
    /// than an ask waits before it is made again, and an ask of theirs was already let go for it (`GroupPeer.failedAt`) about
    /// as long before this one.
    private static func neverAnswered(_ pending: PendingHandshake, lastLetGo: Date?, asked: Date) -> Bool {
        guard let lastLetGo, asked.timeIntervalSince(pending.startedAt) > GroupPeer.helloRetry else { return false }
        return (GroupPeer.helloRetry / 2...GroupPeer.failedWindow).contains(asked.timeIntervalSince(lastLetGo))
    }

    /// Direct items in a post from `member`'s `device`: the ones for this device are taken in, and answered. At most
    /// `GroupDirect.maxForOneDevice` are looked at, and one ask for a session.
    func receiveDirect(_ items: [GroupDirect], from member: Data, device: Data, deposited: Date?, epoch number: Int, at i: Int) {
        guard let shared = data.conversations[i].shared, !shared.gone, let tag = shared.myTag,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              mayPair(member, in: shared), mayPairAsMe(keys.publicKey, in: shared),
              let card = shared.settings.card(member), !(member == keys.publicKey && device == tag) else { return }
        let gid = data.conversations[i].wireID
        let id = GroupPeer.id(member: member, device: device)
        let mine = items.prefix(GroupDirect.maxItems).filter { $0.to == keys.publicKey && $0.device == tag }.prefix(GroupDirect.maxForOneDevice)
        var replies: [GroupDirect] = []
        var took = false
        var helloSeen = false
        for item in mine {
            let known = data.conversations[i].shared?.peers?[id]
            var peer = known ?? GroupPeer(member: member, device: device, metIn: shared.current?.number)
            var body: GroupDirectBody?
            // The session has just opened at this end: the other end hears back, even with nothing to say, so it knows
            // what it handed over arrived.
            var ack = false
            if let hello = item.hello {
                guard !helloSeen else { continue }
                helloSeen = true
                guard hello.ephemeral.count == 32, hello.kem.count == PQPin.kemSize, !peer.answered.contains(hello.ephemeral) else { continue }
                // A device met for the first time: at most a few of one member's in an epoch, so nobody can make up tags
                // to fill this phone with sessions.
                if known == nil {
                    let epochNow = shared.current?.number
                    let fresh = (data.conversations[i].shared?.peers ?? [:]).values.count { $0.member == member && $0.metIn == epochNow }
                    guard fresh < GroupPeer.maxNewPerMember else { continue }
                }
                // With a session open, an ask for a new one replaces it only if it was posted after the session opened, or
                // a message from that device lately didn't open here (its end lost the session). An old ask posted again
                // changes nothing.
                if peer.session != nil {
                    let newer = (deposited ?? Date()) > (peer.openedAt ?? .distantPast)
                    let failed = Date().timeIntervalSince(peer.failedAt ?? .distantPast) < GroupPeer.failedWindow
                    guard newer || failed else { continue }
                }
                // Both asked at once: the one whose key and device sort first is answered, the other let go. What the one let
                // go asked for still goes to them, once the session the other ask opens is there.
                // Unless this device's own ask has gone unanswered a good while and theirs comes a second time: they were
                // there and answered nothing, so ours never reached them, and waiting for that answer would shut them out.
                // (A first one is let go as before: a phone back from away often asks before it has read what waits for it.)
                if let pending = peer.pending, (keys.publicKey + tag).hex < (member + device).hex,
                   !Self.neverAnswered(pending, lastLetGo: peer.failedAt, asked: deposited ?? Date()) {
                    let asked = deposited ?? Date()
                    if asked.timeIntervalSince(pending.startedAt) > GroupPeer.helloRetry,
                       asked.timeIntervalSince(peer.failedAt ?? .distantPast) > GroupPeer.failedWindow { peer.failedAt = asked }
                    let give = handOver(item.wants ?? [], current: false, to: &peer, at: i)
                    if !give.isEmpty { peer.queued = Array(((peer.queued ?? []) + give).suffix(GroupDirectBody.maxEach)) }
                    let peers = (data.conversations[i].shared?.peers ?? [:]).merging([id: peer]) { _, new in new }
                    data.conversations[i].shared?.peers = peers
                    continue
                }
                guard let (session, accept) = try? GroupHandshake.accept(hello, group: gid, me: keys, myDevice: tag, them: card, theirDevice: device)
                else { continue }
                peer.session = session
                peer.pending = nil
                peer.answered = Array((peer.answered + [hello.ephemeral]).suffix(8))
                peer.used = Date()
                peer.openedAt = deposited ?? Date()
                peer.failedAt = nil
                // A device gets this device's chains where they are now (not what was said before), and what it asked
                // for, no earlier than its floor allows.
                var give = handOver(item.wants ?? [], current: true, to: &peer, at: i)
                give += peer.queued ?? []
                peer.queued = nil
                var s = session
                guard let plain = try? JSONEncoder.pulshade.encode(GroupDirectBody(keys: Array(give.prefix(GroupDirectBody.maxEach)))),
                      let message = try? s.encrypt(plain) else { continue }
                peer.session = s
                replies.append(GroupDirect(to: member, device: device, accept: accept, message: message))
            } else if let accept = item.accept, let message = item.message {
                guard let pending = peer.pending, accept.replyTo == pending.publicEphemeral,
                      var session = try? GroupHandshake.complete(pending, accept, group: gid, me: keys, myDevice: tag, them: card, theirDevice: device),
                      let plain = try? session.decrypt(message) else { continue }
                peer.session = session
                peer.pending = nil
                peer.used = Date()
                peer.openedAt = deposited ?? Date()
                peer.failedAt = nil
                body = try? JSONDecoder.pulshade.decode(GroupDirectBody.self, from: plain)
                // The session is open both ways now: the other device gets this one's chains where they are now.
                let give = handOver([], current: true, to: &peer, at: i)
                if !give.isEmpty { peer.queued = Array(((peer.queued ?? []) + give).suffix(GroupDirectBody.maxEach)) }
                ack = true
            } else if let message = item.message {
                if var session = peer.session, let plain = try? session.decrypt(message) {
                    peer.session = session
                    peer.used = Date()
                    // Anything that opens shows that device got what this one handed it before.
                    Self.confirmHanded(&peer, chains: data.conversations[i].shared?.chains ?? [:])
                    body = try? JSONDecoder.pulshade.decode(GroupDirectBody.self, from: plain)
                } else {
                    peer.failedAt = Date()
                    if peer.pending == nil, Date().timeIntervalSince(peer.resetAt ?? .distantPast) > GroupPeer.helloRetry {
                        // A message that doesn't open: their side holds a session this device doesn't. A new one is asked for.
                        peer.resetAt = Date()
                        // Read first, then write: reading `data` inside an optional-chained write to it is an exclusivity conflict,
                        // which stops the app.
                        let peers = (data.conversations[i].shared?.peers ?? [:]).merging([id: peer]) { _, new in new }
                        data.conversations[i].shared?.peers = peers
                        if let hello = directItem(GroupDirectBody(), to: member, device: device, at: i) { replies.append(hello) }
                        continue
                    }
                }
            }
            let peers = (data.conversations[i].shared?.peers ?? [:]).merging([id: peer]) { _, new in new }
            data.conversations[i].shared?.peers = peers
            if let body {
                if let given = body.keys, !given.isEmpty {
                    if takeChainKeys(given, from: (member, device), at: i) {
                        took = true
                    }
                    if data.conversations[i].shared?.settings.kind == .channel { passOn(given, from: member, device: device, at: i) }
                }
                if let wants = body.wants, !wants.isEmpty, var p = data.conversations[i].shared?.peers?[id] {
                    let give = handOver(wants, current: false, to: &p, at: i)
                    data.conversations[i].shared?.peers?[id] = p
                    if !give.isEmpty, let reply = directItem(GroupDirectBody(keys: give), to: member, device: device, at: i) { replies.append(reply) }
                }
            }
            // Positions that waited for the session to open (or, just opened, a word back with nothing in it).
            if data.conversations[i].shared?.peers?[id]?.session?.canSend == true {
                let queued = data.conversations[i].shared?.peers?[id]?.queued ?? []
                if !queued.isEmpty || ack {
                    data.conversations[i].shared?.peers?[id]?.queued = nil
                    let reply = directItem(GroupDirectBody(keys: queued.isEmpty ? nil : queued), to: member, device: device, at: i)
                    if let reply { replies.append(reply) }
                }
            }
        }
        postDirect(replies, at: i, inEpoch: number)
        if took { rereadHeldMail(at: i) }
    }

    /// This device's chains in every epoch still read where they are now (for a device just met: nothing said before).
    private func currentPositions(except epochs: Set<Int>, at i: Int) -> [GroupChainKey] {
        guard let shared = data.conversations[i].shared else { return [] }
        return shared.chains.keys.compactMap(Int.init).filter { n in
            !epochs.contains(n) && (n == 0 ? shared.settings.kind == .channel : shared.epoch(n) != nil)
        }.compactMap { n in myChain(epoch: n, from: shared.chains[String(n)]?.index ?? 0, at: i) }
    }

    // MARK: Passing chains on to a channel's followers

    /// The followers this staff device's account invited, by account, still following.
    private func myFollowers(at i: Int) -> [Contact] {
        guard let shared = data.conversations[i].shared, shared.settings.kind == .channel, let live = shared.roster?.live else { return [] }
        let keys = Set(live.filter { !shared.settings.isMember($0.signingKey) }.map { Identity.fingerprint(of: $0.signingKey) })
        return shared.knownAs.filter { keys.contains($0.value) }.keys.sorted().compactMap { contact($0, in: data.conversations[i].persona) }
    }

    /// Where a staff device's chain (by `GroupReader.id`) is as this device knows it: its own where it is, another's where
    /// this device reads it from.
    private func knownPosition(_ chain: String, at i: Int) -> UInt32? {
        guard let shared = data.conversations[i].shared,
              let me = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return nil }
        let parts = chain.split(separator: "|")
        if parts.count == 3, let tag = shared.myTag, parts[1] == Substring(me.publicKey.hex), parts[2] == Substring(tag.hex) {
            return shared.chains[String(parts[0])]?.index
        }
        return shared.reader.chains[chain]?.index
    }

    /// Notes, as this device lets a follower in, where every staff device's chain it knows is, so the follower is handed
    /// nothing said before they came in.
    func noteAdmitted(_ account: String, at i: Int) {
        guard let shared = data.conversations[i].shared, shared.settings.kind == .channel,
              let me = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return }
        var at: [String: UInt32] = [:]
        if let tag = shared.myTag {
            for (n, chain) in shared.chains where n != "0" {
                if let e = Int(n) { at[GroupReader.id(epoch: e, sender: me.publicKey, device: tag)] = chain.index }
            }
        }
        for (id, chain) in shared.reader.chains where !id.hasPrefix("0|") { at[id] = chain.index }
        data.conversations[i].shared?.admittedAt = (shared.admittedAt ?? [:]).merging([account: at]) { _, new in new }
    }

    /// The earliest position of a staff device's chain a follower this device let in may be given: where it was when they
    /// came in (a chain this device didn't know of then from its start). With no note of when, where it is now.
    private func followerFloor(_ account: String, chain: String, at i: Int) -> UInt32 {
        if let admitted = data.conversations[i].shared?.admittedAt?[account] { return admitted[chain] ?? 0 }
        return knownPosition(chain, at: i) ?? 0
    }

    /// Passes a chain position on to followers this account invited, over their 1:1 chats: those who asked for it (at the
    /// place each asked), or with `accounts` nil, all of them; never from before each came in.
    private func passToFollowers(_ k: GroupChainKey, accounts: [String: UInt32]?, at i: Int) {
        let gid = data.conversations[i].wireID
        let id = GroupReader.id(epoch: k.epoch, sender: k.sender, device: k.device)
        for follower in myFollowers(at: i) {
            var index = k.index
            if let accounts {
                guard let asked = accounts[follower.fingerprint] else { continue }
                index = max(index, asked)
            }
            index = max(index, followerFloor(follower.fingerprint, chain: id, at: i))
            guard let give = Self.stepped(k, to: index) else { continue }
            enqueue(.groupChainKeys(group: gid, keys: [give]), to: follower)
        }
    }

    /// As staff of a channel, chain positions another staff device handed over: passed on to the followers who asked for
    /// them, and a chain's start to every follower this device let in. Each device passes chains to the followers it let in
    /// itself (`knownAs` is kept on that device alone), so a follower let in on any of an account's devices gets them.
    private func passOn(_ keys: [GroupChainKey], from member: Data, device: Data, at i: Int) {
        guard let me = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              data.conversations[i].shared?.settings.isAdmin(me.publicKey) == true else { return }
        for k in keys where k.isValid && k.epoch != 0 && k.sender == member && k.device == device {
            let id = GroupReader.id(epoch: k.epoch, sender: k.sender, device: k.device)
            if let wanted = data.conversations[i].shared?.followerWants?[id] {
                data.conversations[i].shared?.followerWants?[id] = nil
                passToFollowers(k, accounts: wanted, at: i)
            } else if k.index == 0 || data.conversations[i].shared?.reader.starts?[id] == k.index {
                // A chain's start, or the first place this device was given it: every follower this device let in gets it.
                passToFollowers(k, accounts: nil, at: i)
            }
        }
    }

    /// A follower this device let in holds posts it can't open: this device's own chain is handed straight back; for
    /// another staff device's, that device is asked over the pairwise session, and the answer passed on. Never from before
    /// the follower came in.
    func answerFollowerChainWants(_ group: UUID, wants: [GroupChainWant], from sender: Contact) {
        guard let (i, _) = followerEntry(of: sender, group: group), let shared = data.conversations[i].shared,
              let me = memberKeys(sender.persona, group: group) else { return }
        var mine: [GroupChainKey] = []
        var asks: [GroupChainWant] = []
        for want in Set(wants.prefix(16)) where want.isValid && want.epoch != 0 && shared.epoch(want.epoch) != nil
            && shared.settings.isAdmin(want.sender) {
            let limit = group.uuidString + sender.fingerprint + want.chainID
            guard Date().timeIntervalSince(followerChainAnswered[limit] ?? .distantPast) > 60 else { continue }
            followerChainAnswered[limit] = Date()
            let from = max(want.index, followerFloor(sender.fingerprint, chain: want.chainID, at: i))
            if want.sender == me.publicKey && want.device == shared.myTag {
                if let k = myChain(epoch: want.epoch, from: from, at: i) { mine.append(k) }
            } else {
                var wanted = data.conversations[i].shared?.followerWants ?? [:]
                if wanted.count >= 200, wanted[want.chainID] == nil { continue }
                wanted[want.chainID, default: [:]][sender.fingerprint] = min(from, wanted[want.chainID]?[sender.fingerprint] ?? .max)
                data.conversations[i].shared?.followerWants = wanted
                asks.append(GroupChainWant(epoch: want.epoch, sender: want.sender, device: want.device, index: from))
            }
        }
        if !asks.isEmpty {
            let byDevice = Dictionary(grouping: asks) { GroupPeer.id(member: $0.sender, device: $0.device) }
            var items: [GroupDirect] = []
            for (_, theirs) in byDevice.sorted(by: { $0.key < $1.key }) {
                guard let first = theirs.first else { continue }
                if let item = directItem(GroupDirectBody(wants: theirs), to: first.sender, device: first.device, at: i) { items.append(item) }
            }
            postDirect(items, at: i)
        }
        if !mine.isEmpty { enqueue(.groupChainKeys(group: group, keys: mine), to: sender) }
        save()
    }

    /// Staff chains passed on by the staff member who invited this follower (and by nobody else).
    func takeChainKeysFromInviter(_ group: UUID, keys: [GroupChainKey], from sender: Contact) {
        guard let i = groupIndex(group, persona: sender.persona), let shared = data.conversations[i].shared,
              isFollower(data.conversations[i]), shared.ownerAccount == sender.fingerprint else { return }
        // Never a jump far past a chain already followed: that would replace the real chain with one of the inviter's
        // choosing, and the staff member's posts would stop opening here.
        let staff = keys.filter { k in
            guard k.epoch != 0, shared.settings.isAdmin(k.sender) else { return false }
            guard let held = shared.reader.chains[GroupReader.id(epoch: k.epoch, sender: k.sender, device: k.device)] else { return true }
            return !(k.index > held.index && k.index - held.index > GroupReader.maxSkip)
        }
        if takeChainKeys(staff, from: nil, at: i) { rereadHeldMail(at: i) }
        save()
    }

    /// Sessions with devices of people no longer in go; past the cap, the ones unused longest; an ask unanswered for a week
    /// is let go.
    func tendPeers(at i: Int) {
        // What followers asked for of a chain that never came goes with its epoch: left, two hundred such chains would keep
        // every later ask from being passed on.
        if let shared = data.conversations[i].shared, let wants = shared.followerWants {
            let read = Set(shared.readable.map(\.number))
            let kept = wants.filter { read.contains(Int($0.key.split(separator: "|").first ?? "") ?? -1) }
            if kept.count != wants.count { data.conversations[i].shared?.followerWants = kept.isEmpty ? nil : kept }
        }
        guard let shared = data.conversations[i].shared, var peers = shared.peers, !peers.isEmpty else { return }
        let before = peers
        peers = peers.filter { mayPair($0.value.member, in: shared) }
        for (id, peer) in peers where peer.session == nil && peer.pending.map({ Date().timeIntervalSince($0.startedAt) > 7 * 86_400 }) == true {
            peers[id] = nil
        }
        if peers.count > GroupPeer.maxPerGroup {
            for (id, _) in peers.sorted(by: { $0.value.used < $1.value.used }).prefix(peers.count - GroupPeer.maxPerGroup) { peers[id] = nil }
        }
        // Floors go with the epochs no longer read (this device's chains in them are gone).
        let stillRead = Set(shared.readable.map { String($0.number) }).union(["0"])
        for (id, peer) in peers where peer.floor?.keys.contains(where: { !stillRead.contains($0) }) == true
            || peer.unconfirmed?.contains(where: { !stillRead.contains($0) }) == true {
            peers[id]?.floor = peer.floor?.filter { stillRead.contains($0.key) }
            peers[id]?.unconfirmed = peer.unconfirmed?.filter { stillRead.contains($0) }
        }
        if peers != before { data.conversations[i].shared?.peers = peers }
        // Notes of where followers came in go with followers this device no longer has, or is no longer inviting.
        if let admitted = shared.admittedAt, admitted.keys.contains(where: { shared.knownAs[$0] == nil && shared.invited[$0] == nil }) {
            data.conversations[i].shared?.admittedAt = admitted.filter { shared.knownAs[$0.key] != nil || shared.invited[$0.key] != nil }
        }
    }
}
