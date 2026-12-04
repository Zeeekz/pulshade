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

// Epochs: starting a new one, removing someone, and new group keys after a device is unlinked.

extension AppModel {
    // MARK: Epochs

    /// Starts a new epoch: its key is sealed to everyone still in (all but `without`) and posted in the current
    /// mailbox, then the settings move to it. Whoever is left out can still read the old mailbox, never the new.
    func startEpoch(at i: Int, without removed: Set<Data>) {
        guard var shared = data.conversations[i].shared, let current = shared.current,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return }
        guard groupNumberRange.contains(current.number + 1) else { return }
        // Every new epoch gets the shorter relay life, even in a group that began with the old week.
        let next = GroupEpoch.fresh(number: current.number + 1, days: GroupEpoch.defaultDays)
        var settings = shared.settings
        settings.members.removeAll { removed.contains($0.signingKey) }
        settings.admins.removeAll { removed.contains($0) }
        settings.mods.removeAll { removed.contains($0) }
        settings.epoch = next.number
        settings.epochCheck = next.check
        settings.version = shared.settings.version + 1
        settings.sign(with: keys)
        guard shared.settings.accepts(settings), settings.fitsInMailbox else { return }
        if !hasReadThrough(at: i) { signedUnread[data.conversations[i].id, default: []].insert(settings.version) }
        // The key goes out in the old mailbox first, then the settings that move to it, in that order.
        let channel = settings.kind == .channel
        let readers = settings.members.filter { $0.signingKey != keys.publicKey } + (channel ? (shared.roster?.live ?? []) : [])
        // Each copy carries an ML-KEM ciphertext (about 1.5 KB once posted); a hand-out that wouldn't fit one envelope
        // isn't made.
        let rekey = GroupRekey.make(next, group: shared.settings.group, for: readers, tagged: channel)
        guard rekey.isReasonable, GroupSeal.fits(payload: (try? Payload.groupRekey(rekey).wire(framed: false).count) ?? Int.max) else { return }
        post(.groupRekey(rekey), at: i)
        post(.groupSettings(settings), at: i)
        shared = data.conversations[i].shared ?? shared
        shared.movedOn(from: shared.settings)
        install(next, in: &shared)
        shared.noteAdded(from: shared.settings, to: settings)
        shared.settings = settings
        shared.chatInEpoch = false
        shared.chatsInEpoch = nil
        data.conversations[i].shared = shared
        applySharedSettings(at: i)
        rereadHeldMail(at: i)
        save()
    }

    /// Names as a sentence: "Mariah", "Mariah and Sam", "Mariah, Sam and Lee".
    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return "nobody"
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
    }

    /// Starts a new epoch with everyone still in. For tests, and for an admin who wants fresh keys.
    func startNewEpoch(_ id: Conversation.ID) {
        guard let i = index(of: id), data.conversations[i].shared != nil else { return }
        startEpoch(at: i, without: [])
    }

    /// Takes someone out of a shared group: a new epoch they don't get. Remembered until it has stuck, so a competing
    /// change that wins doesn't quietly undo it.
    func removeSharedMember(_ fingerprint: String, at i: Int) {
        // A channel's follower is known to staff only by the account that was invited, and held in the roster.
        if let shared = data.conversations[i].shared, shared.settings.kind == .channel,
           let key = shared.roster?.live.first(where: { Identity.fingerprint(of: $0.signingKey) == shared.knownAs[fingerprint] })?.signingKey {
            data.conversations[i].shared?.staffInvited?[fingerprint] = nil
            removeFollower(key, at: i)
            return
        }
        guard let shared = data.conversations[i].shared, let target = contact(fingerprint, in: data.conversations[i].persona),
              shared.settings.isMember(target.signingKey) else { return }
        let wasAdmin = shared.settings.isAdmin(target.signingKey)
        data.conversations[i].shared?.wantRemoved[target.signingKey.hex] = Date()
        startEpoch(at: i, without: [target.signingKey])
        if wasAdmin, shared.settings.kind == .channel { rotateStaffKey(at: i) }
    }

    // MARK: New group keys after a device is unlinked

    /// Makes a new group secret, tells the account's other devices, and moves every group to keys made with it
    /// (`renewMemberKeys`). The device that was unlinked holds only the secret before, so it can't work out the new
    /// keys: it is left out of every new epoch, and no member device hands it a chain again.
    func renewGroupSecret() {
        stampGroups(with: data.groupSecret ?? Data())
        let secret = Data.random(32)
        data.groupSecret = secret
        data.groupRenewAfter = Date()
        for i in data.conversations.indices { renewMemberKeys(at: i) }
        save()
    }

    /// How long a device that didn't make a new group secret waits before moving groups to it itself.
    static let groupRenewWait: TimeInterval = 600

    /// Marks every group not already marked as still on `secret`, before the current secret changes.
    private func stampGroups(with secret: Data) {
        for i in data.conversations.indices where data.conversations[i].shared != nil && data.conversations[i].shared?.memberSecret == nil {
            data.conversations[i].shared?.memberSecret = secret
        }
    }

    /// Moves this account in one group from keys made with an older group secret to keys made with the current one: a
    /// new card under the new key in place of the old, with its roles, and a new epoch sealed to everyone but the old
    /// key (`GroupSettings.renewal`). A channel's follower sends the new card to the staff member who invited them, who
    /// does the same in the roster. False if it couldn't be done now (tried again later).
    @discardableResult
    private func renewMemberKeys(at i: Int) -> Bool {
        let convo = data.conversations[i]
        guard var shared = convo.shared, let held = shared.memberSecret, let me = me(convo.persona) else { return true }
        let gid = convo.wireID
        let old = GroupMemberKeys(seed: me.seed, group: gid, secret: held)
        let new = GroupMemberKeys(seed: me.seed, group: gid, secret: data.groupSecret)
        let s = shared.settings
        if shared.gone || old.publicKey == new.publicKey || s.isMember(new.publicKey) {
            data.conversations[i].shared?.memberSecret = nil
            if !shared.gone, old.publicKey != new.publicKey { data.conversations[i].shared?.peers = nil }
            return true
        }
        guard s.isMember(old.publicKey) else {
            // A follower: the staff member who invited them puts the new card in the roster in place of the old.
            guard s.kind == .channel else { return false }
            let card = MemberCard.make(new, group: gid, name: "", avatar: nil, color: nil)
            guard noticeToInviter(.groupJoin(group: gid, card: card), of: convo) else { return false }
            data.conversations[i].shared?.memberSecret = nil
            return true
        }
        guard let current = shared.current, groupNumberRange.contains(current.number + 1) else { return false }
        let p = profile(for: convo.persona)
        let card = MemberCard.make(new, group: gid, name: p.name, avatar: Self.thumbnail(p.avatar, side: 96), color: p.color)
        let epoch = GroupEpoch.fresh(number: current.number + 1)
        func swap(_ key: Data) -> Data { key == old.publicKey ? new.publicKey : key }
        var next = s
        next.members = s.members.map { $0.signingKey == old.publicKey ? card.withoutAvatar : $0 }
        next.owner = swap(s.owner)
        next.admins = s.admins.map(swap)
        next.mods = s.mods.map(swap)
        next.epoch = epoch.number
        next.epochCheck = epoch.check
        next.version = s.version + 1
        next.sign(with: old)
        guard s.accepts(next), next.fitsInMailbox else { return false }
        // Sealed to the new card too, so this account's other devices can open it before their settings move.
        let channel = s.kind == .channel
        let readers = next.members + (channel ? (shared.roster?.live ?? []) : [])
        let rekey = GroupRekey.make(epoch, group: s.group, for: readers, tagged: channel)
        guard rekey.isReasonable, GroupSeal.fits(payload: (try? Payload.groupRekey(rekey).wire(framed: false).count) ?? Int.max) else { return false }
        // Posted under the old key, which the settings held now list.
        post(.groupRekey(rekey), at: i)
        post(.groupSettings(next), at: i)
        shared = data.conversations[i].shared ?? shared
        shared.movedOn(from: shared.settings)
        install(epoch, in: &shared)
        shared.noteAdded(from: s, to: next)
        shared.settings = next
        shared.chatInEpoch = false
        shared.chatsInEpoch = nil
        shared.memberSecret = nil
        shared.renewing = held
        shared.renewals = Array(((shared.renewals ?? []) + [RenewalMark(old: old.publicKey, new: new.publicKey, version: next.version)]).suffix(RenewalMark.kept))
        // Sessions were opened under the old keys; new ones are opened under the new as they're needed.
        shared.peers = nil
        shared.chainAsked = nil
        shared.cardPostedEpoch = nil
        data.conversations[i].shared = shared
        applySharedSettings(at: i)
        if channel {
            // The staff mailbox's key and the roster: the old key opens neither from now on.
            if next.owner == new.publicKey { rotateStaffKey(at: i) } else { publishRoster(at: i) }
        }
        save()
        return true
    }

    /// Groups still on an older group secret are moved on, once this device may (`groupRenewAfter`), at most every ten
    /// minutes each. An account that has no group secret yet gets one from its lead device.
    func tendGroupSecret() {
        settleForeignMoves()
        if data.groupSecret == nil, identity != nil {
            renewGroupSecret()
            return
        }
        guard Date() >= data.groupRenewAfter ?? .distantPast else { return }
        let now = Date()
        for i in data.conversations.indices where data.conversations[i].shared?.memberSecret != nil {
            let id = data.conversations[i].id
            guard now.timeIntervalSince(groupRenewTried[id] ?? .distantPast) > 600 else { continue }
            groupRenewTried[id] = now
            if renewMemberKeys(at: i) { groupRenewTried[id] = nil }
        }
    }

    /// Groups where this account's place was moved to keys this device couldn't make (`SharedGroup.foreignMove`). Once
    /// the group secret that makes them arrives (another of this account's devices moved it), the move is taken. If it
    /// hasn't after `groupRenewWait`, a device holding the account's old keys made it: this device moves the same place to
    /// a key of its own from the same version, so every member sees two moves of one place and holds both back
    /// (`disputeRenewal`), and leaves, asking to be added again.
    private func settleForeignMoves() {
        for i in data.conversations.indices {
            guard let shared = data.conversations[i].shared, !shared.gone, let move = shared.foreignMove,
                  let me = me(data.conversations[i].persona) else { continue }
            let gid = data.conversations[i].wireID
            let makeable = [data.groupSecret, shared.memberSecret].compactMap { $0 }.map { GroupMemberKeys(seed: me.seed, group: gid, secret: $0).publicKey }
            let taker = move.members.map(\.signingKey).first { !shared.settings.isMember($0) }
            if let taker, makeable.contains(taker) {
                data.conversations[i].shared?.foreignMove = nil
                data.conversations[i].shared?.foreignMoveAt = nil
                adoptSettings(move, at: i)
                continue
            }
            guard Date().timeIntervalSince(shared.foreignMoveAt ?? .distantPast) > Self.groupRenewWait else { continue }
            counterMove(move, at: i)
        }
    }

    /// Moves this account's place in group `i` to a throwaway key, from the same version as `move` (another device's move
    /// of the same place): members then hold two moves of one place, so they take neither (`disputeRenewal`). Then this
    /// device leaves the group.
    private func counterMove(_ move: GroupSettings, at i: Int) {
        guard let shared = data.conversations[i].shared, let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              let current = shared.current, groupNumberRange.contains(current.number + 1) else { return }
        let s = shared.settings
        let gid = data.conversations[i].wireID
        let decoy = GroupMemberKeys(seed: .random(32), group: gid)
        let card = MemberCard.make(decoy, group: gid, name: "", avatar: nil, color: nil)
        let epoch = GroupEpoch.fresh(number: current.number + 1)
        func swap(_ key: Data) -> Data { key == keys.publicKey ? decoy.publicKey : key }
        var counter = s
        counter.members = s.members.map { $0.signingKey == keys.publicKey ? card : $0 }
        counter.owner = swap(s.owner)
        counter.admins = s.admins.map(swap)
        counter.mods = s.mods.map(swap)
        counter.epoch = epoch.number
        counter.epochCheck = epoch.check
        counter.version = move.version
        counter.sign(with: keys)
        if s.renewal(to: counter) != nil, counter.fitsInMailbox {
            let channel = s.kind == .channel
            let readers = counter.members.filter { $0.signingKey != decoy.publicKey } + (channel ? (shared.roster?.live ?? []) : [])
            post(.groupRekey(GroupRekey.make(epoch, group: gid, for: readers, tagged: channel)), at: i)
            post(.groupSettings(counter), at: i)
            // The group goes from this device, outbox and all: these still go out, with retries (`partingPosts`).
            if let after = data.conversations[i].shared {
                let parting = after.outbox.filter { !$0.ephemeral }.map {
                    PartingPost(post: $0, persona: data.conversations[i].persona, known: after.postedTo.contains($0.sendID.hex))
                }
                data.partingPosts = Array((data.partingPosts + parting).suffix(Self.partingPostsKept))
            }
        }
        data.conversations[i].shared?.foreignMove = nil
        data.conversations[i].shared?.foreignMoveAt = nil
        defer { if !data.partingPosts.isEmpty { kick() } }
        leftShared(at: i, note: "A device holding your account's old keys moved your place in this group, so the members can't tell which is you. "
                   + "If it isn't one of yours, unlink it in Devices, and ask an admin to add you again.")
        save()
    }
}
