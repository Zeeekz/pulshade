import Foundation
import CryptoKit
import os

// A group's signed settings: who is in it, who may do what, and which epoch it is in (see docs/groups-design.md).

/// Everything about a group: its look, who is in it, who may do what, and which epoch it is in. One signed document,
/// numbered: every member keeps the newest and accepts a new one only from someone allowed to make that change.
struct GroupSettings: Codable, Equatable {
    var group: UUID
    var kind: ConversationKind
    var version: Int
    var epoch: Int
    var title: String
    var about: String?
    var avatar: Data?
    /// Member keys (signing), not fingerprints of accounts.
    var owner: Data
    var admins: [Data] = []
    var mods: [Data] = []
    var postPolicy: PostPolicy = .everyone
    var disappearAfter: TimeInterval?
    var members: [MemberCard]
    /// The check of the current epoch's key (`GroupEpoch.check`).
    var epochCheck: Data?
    /// "Show earlier messages to new members". Always on now (nil, which leaves the signed bytes of settings made before
    /// the field as they were). False only in settings signed while there was a switch for it: then nobody hands a newcomer
    /// the newest posts from before they joined (`Payload.groupHistory`), and an admin's device signs a version turning it
    /// back on (`tendGroups`). Apps before build 24 can't check a version that says false (they don't know the field).
    var history: Bool?
    /// The hash of the version this one was made from (that version's `tieBreak`), so a version is tied to the one
    /// before it and not only judged by what changed. Nil leaves the signed bytes as they were. An app that doesn't know
    /// the field can't check a version that carries it (as with `history`), so nothing writes it yet, and until
    /// `tieTakenFrom` a version that carries it is refused here as well, exactly as those apps refuse it: taken sooner,
    /// one member with a changed app could send such a version and leave everyone on an older app behind. From that day
    /// it is taken when it names the version held (`accepts`); writing it comes in a build after.
    var previous: Data?
    /// 1 June 2027, by this phone's clock: by then the apps from before build 27 are long out of use.
    static let tieTakenFrom = Date(timeIntervalSince1970: 1_811_808_000)
    /// Who signed this version, and the signature.
    var signer = Data()
    var signature = Data()

    func signable() -> Data {
        var copy = self
        copy.signature = Data()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dataEncodingStrategy = .base64
        return Data("pulshade.group.settings.v1".utf8) + ((try? encoder.encode(copy)) ?? Data())
    }

    mutating func sign(with keys: GroupMemberKeys) {
        signer = keys.publicKey
        signature = (try? keys.signing.signature(for: signable())) ?? Data()
    }

    /// Numbers this the version after `base` and signs it. The tie to `base` isn't written yet (see `previous`), and one
    /// `base` itself carries, to the version before it, must not ride along into this one.
    mutating func sign(after base: GroupSettings, with keys: GroupMemberKeys) {
        version = base.version + 1
        previous = nil
        sign(with: keys)
    }

    var signatureIsValid: Bool {
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: signer) else { return false }
        return key.isValidSignature(signature, for: signable())
    }

    /// Whether newcomers are handed earlier posts (`history`).
    var showsHistory: Bool { history != false }

    func card(_ key: Data) -> MemberCard? { members.first { $0.signingKey == key } }
    func isMember(_ key: Data) -> Bool { card(key) != nil }
    func isAdmin(_ key: Data) -> Bool { key == owner || admins.contains(key) }

    func canPost(_ key: Data) -> Bool {
        guard isMember(key) else { return false }
        switch postPolicy {
        case .everyone: return kind != .channel || isAdmin(key)
        case .admins: return isAdmin(key) || (kind == .group && mods.contains(key))
        case .owner: return key == owner
        }
    }

    /// Whether every card is genuine, the roles name members, and there's no more than one card per key.
    func wellFormed() -> Bool {
        let keys = members.map(\.signingKey)
        guard groupNumberRange.contains(version), groupNumberRange.contains(epoch), (avatar?.count ?? 0) <= 64 * 1024,
              epochCheck?.count == 32, previous.map({ $0.count == 32 }) ?? true, members.allSatisfy({ $0.avatar == nil }) else { return false }
        return Set(keys).count == keys.count && keys.contains(owner) && members.allSatisfy { $0.verified(group: group) }
            && admins.allSatisfy(keys.contains) && mods.allSatisfy(keys.contains) && members.count <= Self.maxMembers
            && title.count <= 100 && (about?.count ?? 0) <= 500 && title.utf8.count <= 400 && (about?.utf8.count ?? 0) <= 2_000
    }

    /// Every card carries an ML-KEM key (about 1.6 KB in the settings), and a new epoch's key is sealed to each member in
    /// one envelope (`GroupRekey`, about 1.5 KB a copy), which is what holds a group to this size. Settings too big for an
    /// envelope go through the blob store (`SettingsRef`); `fitsInMailbox` has the last word.
    static let maxMembers = 1_000

    /// Orders two versions with the same number and the same signer (two of one account's devices changed the group at
    /// once): the lower hash. Only ever between versions one key signed, so nobody gains by trying again for a lower one.
    var tieBreak: Data { Data(SHA256.hash(data: signable())) }

    /// Where a member stands in these settings when two versions made from them compete: the owner first, then the admins
    /// in the order the owner listed them, then the mods, then everyone else in the order of their cards. Signing again
    /// changes nothing here, so nobody can try until they win.
    func seniority(of key: Data) -> Int {
        if key == owner { return 0 }
        if let i = admins.firstIndex(of: key) { return 1 + i }
        if let i = mods.firstIndex(of: key) { return 1 + admins.count + i }
        if let i = members.firstIndex(where: { $0.signingKey == key }) { return 1 + admins.count + mods.count + i }
        return Int.max
    }

    /// How two competing versions with the same number, both made from `base`, are settled.
    enum Contest: Equatable {
        case wins, loses
        /// Both move the same member to new keys, but to different ones: two devices hold that member's old keys and
        /// each claims the place (one is likely a device their account unlinked). Neither is taken.
        case dispute(old: Data, keys: [Data])
    }

    /// Which of this version and `other` (same number, both made from `base`) every member keeps. The signer who stands
    /// higher in `base` wins (`seniority`). Between two versions one key signed: a move to new keys beats any other
    /// change (so a device that still holds the old keys can't hold the account back on them), and two different moves
    /// of the same place are a dispute, whether they name different new keys or the same one. Only the old key signs a
    /// move, and a device left holding it (one its account unlinked) can copy the real move's new card and pick an epoch
    /// key of its own: settled by a hash, it could try epoch keys until its version won, and then read the next epoch.
    /// Since build 22 an account has one device, so two different moves to the same key no longer come from one
    /// account's own devices. The same move seen twice (signed again) changes nothing.
    func contest(_ other: GroupSettings, base: GroupSettings) -> Contest {
        guard signer == other.signer else {
            return base.seniority(of: signer) < base.seniority(of: other.signer) ? .wins : .loses
        }
        switch (base.renewal(to: self), base.renewal(to: other)) {
        case let (mine?, theirs?):
            guard mine.new != theirs.new || tieBreak != other.tieBreak else { return .loses }
            return .dispute(old: mine.old, keys: mine.new == theirs.new ? [mine.old, mine.new] : [mine.old, mine.new, theirs.new])
        case (.some, nil): return .wins
        case (nil, .some): return .loses
        default: return tieBreak.lexicographicallyPrecedes(other.tieBreak) ? .wins : .loses
        }
    }

    /// The key this version gives `old`'s place to, when that isn't `taken`, judged without the version it was made from:
    /// signed by `old`, numbered `version`, with neither `old` nor `taken` in it, and genuine. Used against a move of
    /// `old`'s place to `taken` already seen (`SharedGroup.renewals`): the other key it names, or an empty key when it
    /// names none this device can tell apart. Nil when it isn't such a version (the same move again included).
    func movesPlace(of old: Data, at version: Int, otherThan taken: Data, from held: GroupSettings) -> Data? {
        guard signer == old, self.version == version, group == held.group, !isMember(old), !isMember(taken),
              signatureIsValid, wellFormed() else { return nil }
        let added = members.map(\.signingKey).filter { !held.isMember($0) }
        return added.count == 1 ? added[0] : Data()
    }

    /// Whether these settings can be posted to the mailbox: inline, when they fit one envelope, or else through the blob
    /// store, up to the most a reference may name (`SettingsRef.maxSize`).
    var fitsInMailbox: Bool {
        guard let plain = SettingsRef.encode(self) else { return false }
        return plain.count <= SettingsRef.maxSize
    }

    /// How many versions before the one held a device keeps, and about how many bytes of them at most, to hand to a member
    /// who missed some (`SharedGroup.earlier`, `Payload.groupSettingsChain`). A group of a few hundred keeps only the last
    /// few; one whose settings go through the blob store keeps none.
    static let keptVersions = 32
    static let keptBytes = 512 * 1024

    /// About how big these settings are once encoded (a card with its ML-KEM key is about 1.9 KB), without encoding them.
    var roughSize: Int { 2_048 + members.count * 2_048 + (avatar?.count ?? 0) * 4 / 3 + (about?.utf8.count ?? 0) + title.utf8.count }

    /// Whether `target` follows from this version through `chain`: each step the next version its signer may make (or a
    /// later one the owner signed), ending at `target`. Versions in `chain` not on the way (older, or competing) are
    /// passed over. Checks only the settings, not their epochs' keys: a member back after the relay let go of the mail
    /// in between has none of those, and needs only the newest (`GroupInvite.chain`). Only the owner's own device goes by
    /// this: anyone else could be walked by someone taken out (still an admin in the settings they hold) onto versions of
    /// their making, so takes one step at a time (`AppModel.adoptChain`).
    func reaches(_ target: GroupSettings, through chain: [GroupSettings]) -> Bool {
        var at = self
        for next in chain.sorted(by: { $0.version < $1.version }) where next.version > at.version && next.version < target.version {
            guard at.accepts(next) || at.acceptsJump(next) else { return false }
            at = next
        }
        return at == target || at.accepts(target) || at.acceptsJump(target)
    }

    /// A version further on than the next, signed by the owner: the owner may change anything (but who owns it), so a
    /// member who missed versions in between can catch up on it.
    func acceptsJump(_ next: GroupSettings, now: Date = Date()) -> Bool {
        (next.previous == nil || now >= Self.tieTakenFrom) && groupNumberRange.contains(next.version) && next.group == group && next.kind == kind && next.version > version
            && next.signer == owner && next.owner == owner && next.epoch >= epoch && next.signatureIsValid && next.wellFormed()
    }

    /// Whether `next` may replace this version: signed by its signer, numbered one on, well-formed, for the same group,
    /// and every change in it is one its signer may make.
    func accepts(_ next: GroupSettings, now: Date = Date()) -> Bool {
        // The cheap checks first (numbers, signer's place and role, what changed), the signature and the cards, which
        // cost a signature check each, only for a version that could be accepted at all.
        guard groupNumberRange.contains(next.version), next.group == group, next.kind == kind, next.version == version + 1,
              next.epoch == epoch || next.epoch == epoch + 1, isMember(next.signer), allowsChange(to: next) else { return false }
        // Made from another version than this one (a branch this device isn't on): not the next step from here. And
        // not taken at all before the day every app in use knows the field.
        if let made = next.previous, now < Self.tieTakenFrom || made != tieBreak { return false }
        return next.signatureIsValid && next.wellFormed()
    }

    /// A member moving to new group keys (their account unlinked a device): `next` puts a card under a new key in place
    /// of the signer's own, hands the signer's roles to it, and starts a new epoch, so whoever holds only the old keys
    /// gets nothing from then on. Nothing else may change. The old and the new key, or nil if `next` isn't that.
    func renewal(to next: GroupSettings) -> (old: Data, new: Data)? {
        let who = next.signer
        guard isMember(who), !next.isMember(who), next.epoch == epoch + 1 else { return nil }
        let added = next.members.filter { !isMember($0.signingKey) }
        guard added.count == 1, let card = added.first else { return nil }
        let new = card.signingKey
        func swap(_ key: Data) -> Data { key == who ? new : key }
        var expected = self
        expected.members = members.map { $0.signingKey == who ? card : $0 }
        expected.owner = swap(owner)
        expected.admins = admins.map(swap)
        expected.mods = mods.map(swap)
        expected.version = next.version
        expected.epoch = next.epoch
        expected.epochCheck = next.epochCheck
        expected.previous = next.previous
        expected.signer = next.signer
        expected.signature = next.signature
        return expected == next ? (who, new) : nil
    }

    /// Whether `next`'s signer is allowed the change from this version to it. Says nothing of the signature.
    private func allowsChange(to next: GroupSettings) -> Bool {
        let who = next.signer
        // Any member may move to new keys of their own, roles and all.
        if renewal(to: next) != nil { return true }
        // Judged by the roles in the version it changes, not the one it brings.
        if who == owner { return next.owner == owner }
        let removed = Set(members.map(\.signingKey)).subtracting(next.members.map(\.signingKey))
        let added = Set(next.members.map(\.signingKey)).subtracting(members.map(\.signingKey))
        let rolesSame = next.owner == owner && next.admins == admins && next.mods == mods && next.postPolicy == postPolicy
        if admins.contains(who) {
            // Admins add and remove ordinary members and change the look and the timer; roles stay the owner's, and
            // nobody's card is changed by anyone but its owner.
            let touchesStaff = removed.contains { $0 == owner || admins.contains($0) }
            let cardsKept = next.members.allSatisfy { card in self.card(card.signingKey).map { $0 == card } ?? true }
            return rolesSame && !touchesStaff && cardsKept
        }
        if kind == .group, mods.contains(who) {
            // Mods take ordinary members out, and nothing else.
            var expected = self
            expected.members.removeAll { removed.contains($0.signingKey) }
            expected.version = next.version
            expected.epoch = next.epoch
            expected.epochCheck = next.epochCheck
            expected.previous = next.previous
            expected.signer = next.signer
            expected.signature = next.signature
            return added.isEmpty && !removed.isEmpty && removed.allSatisfy { !isAdmin($0) && !mods.contains($0) } && expected == next
        }
        // A member may only update their own card (a new name or picture).
        var expected = self
        if let i = expected.members.firstIndex(where: { $0.signingKey == who }), let theirs = next.card(who) {
            expected.members[i] = theirs
        }
        expected.version = next.version
        expected.previous = next.previous
        expected.signer = next.signer
        expected.signature = next.signature
        return expected == next
    }
}
