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

// A group's signed settings: publishing a version, applying it, and catching up on versions a member missed.

extension AppModel {
    // MARK: Settings

    /// Signs and posts a new version of the settings, if it's one the others will take from this account and it fits in
    /// one envelope.
    @discardableResult
    func publishSettings(_ proposed: GroupSettings, at i: Int) -> Bool {
        guard let shared = data.conversations[i].shared, let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return false }
        var next = proposed
        next.version = shared.settings.version + 1
        next.sign(with: keys)
        guard shared.settings.accepts(next), next.fitsInMailbox else { return false }
        if !hasReadThrough(at: i) { signedUnread[data.conversations[i].id, default: []].insert(next.version) }
        data.conversations[i].shared?.movedOn(from: shared.settings)
        data.conversations[i].shared?.noteAdded(from: shared.settings, to: next)
        data.conversations[i].shared?.settings = next
        applyGroupSettings(at: i)
        post(.groupSettings(next), at: i)
        // Posts held because their sender wasn't listed yet (a newcomer asking for chains before its card was in) are
        // read again now that it may be, as they are when someone else's settings arrive.
        rereadHeldMail(at: i)
        save()
        return true
    }

    /// The settings as this conversation shows them: names, roles and who is in it, with this account as "me".
    func applyGroupSettings(at i: Int) {
        guard let shared = data.conversations[i].shared, let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return }
        let s = shared.settings
        let persona = data.conversations[i].persona
        let mine = keys.publicKey
        func fp(_ key: Data) -> String { key == mine ? "me" : Identity.fingerprint(of: key) }
        // Everyone else in it is met as a hidden contact with no devices: shown by name, never written to directly.
        for card in s.members where card.signingKey != mine {
            let f = card.fingerprint
            if let c = contactIndex(f, persona) {
                guard data.contacts[c].hidden, data.contacts[c].devices.allSatisfy({ $0.sendID.isEmpty }) else { continue }
                data.contacts[c].name = ProfileText.name(card.name)
                data.contacts[c].color = card.color
                // A picture stays only while it is the one their card names.
                if card.avatarHash == nil || data.contacts[c].avatar.map({ Data(SHA256.hash(data: $0)) }) != card.avatarHash {
                    data.contacts[c].avatar = nil
                }
            } else {
                var peer = Contact(fingerprint: f, name: ProfileText.name(card.name), signingKey: card.signingKey,
                                   agreementKey: card.agreementKey, sendID: Data(), hidden: true)
                peer.devices = []
                peer.color = card.color
                peer.persona = persona
                upsert(peer)
            }
        }
        data.conversations[i].title = String(s.title.prefix(80))
        data.conversations[i].avatar = s.avatar
        data.conversations[i].about = s.about.map { String($0.prefix(500)) }
        data.conversations[i].members = s.members.map(\.signingKey).filter { $0 != mine }.map(fp)
        // Staff of a channel also see the followers they invited, by the accounts they know them as.
        if s.kind == .channel, s.isAdmin(mine), let live = shared.roster?.live.map(\.signingKey) {
            let liveFingerprints = Set(live.map { Identity.fingerprint(of: $0) })
            let followers = shared.knownAs.filter { liveFingerprints.contains($0.value) }.map(\.key).sorted()
            data.conversations[i].members += followers.filter { !data.conversations[i].members.contains($0) }
        }
        data.conversations[i].owner = fp(s.owner)
        data.conversations[i].admins = s.admins.filter { $0 != s.owner }.map(fp)
        data.conversations[i].mods = s.mods.map(fp)
        data.conversations[i].postPolicy = s.postPolicy
        data.conversations[i].version = s.version
        // Earlier posts turned off: what was kept to hand on, and the keys that open it, go.
        if !s.showsHistory, data.conversations[i].messages.contains(where: { $0.signedPost != nil || $0.signedMedia != nil }) {
            for m in data.conversations[i].messages.indices {
                data.conversations[i].messages[m].signedPost = nil
                data.conversations[i].messages[m].signedMedia = nil
            }
        }
        if data.conversations[i].disappearAfter != s.disappearAfter { applyTimer(s.disappearAfter, at: i) }
        if shared.joining, s.isMember(mine) {
            data.conversations[i].shared?.joining = false
        }
    }

    /// A member's picture, kept if their card in the settings names it.
    func noteAvatar(_ avatar: Data, of card: MemberCard, at i: Int) {
        guard let held = data.conversations[i].shared?.settings.card(card.signingKey), held.sameCard(as: card),
              card.verified(group: data.conversations[i].wireID), let c = contactIndex(card.fingerprint, data.conversations[i].persona),
              data.contacts[c].hidden, data.contacts[c].devices.allSatisfy({ $0.sendID.isEmpty }) else { return }
        data.contacts[c].avatar = avatar
    }

    /// The settings the conversation's fields now describe (an admin changed the name, a role, the timer).
    private func proposedSettings(at i: Int) -> GroupSettings? {
        let convo = data.conversations[i]
        guard let shared = convo.shared, let keys = memberKeys(convo.persona, group: convo.wireID) else { return nil }
        let persona = convo.persona
        func key(_ fp: String) -> Data? { fp == "me" ? keys.publicKey : contact(fp, in: persona)?.signingKey }
        var next = shared.settings
        next.title = convo.title
        next.about = convo.about
        next.avatar = Self.thumbnail(convo.avatar, side: 320)
        next.postPolicy = convo.postPolicy
        next.admins = convo.admins.compactMap(key).filter { $0 != next.owner }
        next.mods = convo.mods.compactMap(key)
        next.disappearAfter = convo.disappearAfter
        return next
    }

    /// An admin's change to a group's details or roles.
    func publishGroupChange(_ i: Int) {
        guard let next = proposedSettings(at: i), !publishSettings(next, at: i) else { return }
        // Not one this account may make: put the conversation back as the settings say.
        applyGroupSettings(at: i)
    }
}

// MARK: - Settings a member missed

/// An answer to an ask for missed settings that waits for this device's turn (`AppModel.settingsAnswerTurn`).
struct SettingsAnswerDue: Equatable {
    var asker: Data
    var since: Int
    /// The epoch whose mailbox it was asked in, where the answer goes.
    var epoch: Int
    var due: Date
}

/// A member whose phone missed versions of a group's settings (it was away longer than the relay keeps mail, an app from
/// before couldn't check one, or it simply never arrived) can only take the next version from an admin, or a later one the
/// owner signed. Every device keeps the last few versions it took (`SharedGroup.earlier`), and a member that sees one it
/// can't take asks for what it missed (`Payload.groupSettingsWanted`); one device answers with the versions it kept
/// (`groupSettingsChain`). A member takes from them only what it could have taken as they came: the next version from the
/// one it holds, or the newest if the owner signed it (section 25 of docs/groups-design.md).
extension AppModel {
    /// Asks the others for the versions of a group's settings after `since`: in the group's mailbox, or over the 1:1 chat
    /// with whoever invited this account, as a channel's follower (who says nothing in the mailbox) or as a member back
    /// after longer than the relay keeps mail (the mailbox it holds may be one the others left, and read by nobody but
    /// someone taken out who kept its key). Once every ten minutes.
    func askForSettings(since: Int, at i: Int) {
        let convo = data.conversations[i]
        guard let shared = convo.shared, !shared.gone, since >= 0,
              Date().timeIntervalSince(shared.settingsAskedAt ?? .distantPast) > Self.keyAskCooldown,
              let keys = memberKeys(convo.persona, group: convo.wireID) else { return }
        let ask = Payload.groupSettingsWanted(group: convo.wireID, since: since)
        if shared.settings.kind == .channel, !shared.settings.isMember(keys.publicKey) {
            guard noticeToInviter(ask, of: convo) else { return }
        } else {
            guard !shared.joining else { return }
            let away = shared.missedKey || shared.catchUpSince != nil
            if !(away && noticeToInviter(ask, of: convo)) { post(ask, at: i) }
        }
        data.conversations[i].shared?.settingsAskedAt = Date()
    }

    /// The versions after `since` this device kept, the one held last, in order: from the oldest on (`newest` false: the one
    /// asking steps forward from where it is) or the newest back (for an invite, which ends at the one held), as many as
    /// fit about `budget` bytes. None too big to go inline.
    func settingsChain(after since: Int, at i: Int, budget: Int, newest: Bool = false) -> [GroupSettings] {
        guard let shared = data.conversations[i].shared else { return [] }
        var byVersion: [Int: GroupSettings] = [:]
        for v in (shared.earlier ?? []) + (shared.previous.map { [$0] } ?? []) where v.version < shared.settings.version { byVersion[v.version] = v }
        byVersion[shared.settings.version] = shared.settings
        var all = byVersion.values.filter { $0.version > since }.sorted { $0.version < $1.version }
        if newest { all.reverse() }
        var out: [GroupSettings] = []
        var size = 0
        for v in all {
            guard !SettingsRef.needsBlob(v, limit: settingsInlineLimit), size + v.roughSize <= budget else { break }
            out.append(v)
            size += v.roughSize
        }
        return out.sorted { $0.version < $1.version }
    }

    /// Where this device stands in line to answer `asker`'s ask for the versions after `since` in a group's mailbox, or nil
    /// if it doesn't answer at all. Admins answer; when the one asking is an admin (an owner left behind, say) or there is
    /// no other admin, the first few other members do too. Only one answers at once: the line is ordered by a hash of the
    /// ask and each one's key, so it differs from ask to ask and every device works out the same one, and the next in line
    /// steps in only if nobody has answered after a while (`settingsAnswerStepIn`). At most three ever answer one ask.
    func settingsAnswerTurn(_ asker: Data, since: Int, in s: GroupSettings, me: Data) -> Int? {
        var line = (s.admins + [s.owner]).filter { $0 != asker }
        if s.isAdmin(asker) || line.isEmpty {
            line += s.members.map(\.signingKey).filter { !s.isAdmin($0) && $0 != asker }.prefix(3)
        }
        var seed = asker
        withUnsafeBytes(of: Int64(since).bigEndian) { seed.append(contentsOf: $0) }
        func rank(_ key: Data) -> Data { Data(SHA256.hash(data: seed + key)) }
        let ordered = Array(Set(line)).sorted { rank($0).lexicographicallyPrecedes(rank($1)) }
        guard let turn = ordered.firstIndex(of: me), turn < 3 else { return nil }
        return turn
    }

    /// Whether an answer may go to `who` in this group now: once every ten minutes and a few times an hour for each member,
    /// so one asking over and over uses up only their own answers, not everyone's.
    private func mayAnswerSettings(_ who: String, group id: UUID) -> Bool {
        let now = Date()
        let key = id.uuidString + who
        let recent = (settingsAnswered[key] ?? []).filter { now.timeIntervalSince($0) < 3600 }
        guard now.timeIntervalSince(recent.last ?? .distantPast) > Self.keyAskCooldown, recent.count < Self.settingsAnswersPerHour else {
            settingsAnswered[key] = recent.isEmpty ? nil : recent
            return false
        }
        settingsAnswered[key] = recent + [now]
        if settingsAnswered.count > 2_000 { settingsAnswered = settingsAnswered.filter { $0.value.contains { now.timeIntervalSince($0) < 3600 } } }
        return true
    }

    /// Whether an answer read in the group's mailbox in the last ten minutes already carries the versions after `since`.
    private func settingsAnswerSeen(since: Int, group id: UUID) -> Bool {
        (settingsChainsSeen[id] ?? []).contains { $0.since <= since && Date().timeIntervalSince($0.at) < Self.keyAskCooldown }
    }

    /// An answer with missed settings read in a group's mailbox (anyone's): asks it covers aren't answered again.
    func noteSettingsChainSeen(_ versions: [GroupSettings], at i: Int) {
        guard let first = versions.map(\.version).min() else { return }
        let id = data.conversations[i].id
        let now = Date()
        settingsChainsSeen[id] = Array(((settingsChainsSeen[id] ?? []).filter { now.timeIntervalSince($0.at) < Self.keyAskCooldown }
            + [(since: first - 1, at: now)]).suffix(32))
    }

    /// The oldest version worth sending `asker`: a member holds settings that list them, so nothing from before the first
    /// version this device kept that does is any use to them (a member asking for everything since 0 gets what they could
    /// have missed, not the group's whole past).
    private func settingsFloor(for asker: Data, at i: Int) -> Int {
        guard let shared = data.conversations[i].shared else { return 0 }
        let kept = ((shared.earlier ?? []) + (shared.previous.map { [$0] } ?? []) + [shared.settings]).sorted { $0.version < $1.version }
        guard let oldest = kept.first, !oldest.isMember(asker), let first = kept.first(where: { $0.isMember(asker) }) else { return 0 }
        return first.version - 1
    }

    /// A member asked in the group's mailbox for the versions after `since`: answered there with what this device kept, by
    /// one device at a time (`settingsAnswerTurn`). Only a member still in the group is answered (someone taken out learns
    /// nothing of the group after), and not for a request that sat in the mailbox over a day.
    func answerSettingsWanted(since: Int, from asker: Data, inEpoch number: Int, at i: Int) {
        guard deposited.map({ Date().timeIntervalSince($0) < 86_400 }) ?? true,
              let shared = data.conversations[i].shared, !shared.gone, !shared.joining, since >= 0, since < shared.settings.version,
              shared.settings.isMember(asker), let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              asker != keys.publicKey else { return }
        queueSettingsAnswer(to: asker, since: max(since, settingsFloor(for: asker, at: i)), inEpoch: number, at: i, me: keys.publicKey)
    }

    /// Answers now if it is this device's turn, or notes the answer to give once the devices before it had their chance.
    private func queueSettingsAnswer(to asker: Data, since: Int, inEpoch number: Int, at i: Int, me: Data) {
        guard let shared = data.conversations[i].shared, since < shared.settings.version,
              let turn = settingsAnswerTurn(asker, since: since, in: shared.settings, me: me) else { return }
        let id = data.conversations[i].id
        if turn == 0 {
            giveSettingsAnswer(to: asker, since: since, inEpoch: number, at: i)
            return
        }
        var due = (settingsAnswersDue[id] ?? []).filter { $0.asker != asker }
        due.append(SettingsAnswerDue(asker: asker, since: since, epoch: number, due: Date().addingTimeInterval(settingsAnswerStepIn * Double(turn))))
        settingsAnswersDue[id] = Array(due.suffix(64))
    }

    /// Answers whose turn has come, unless someone answered meanwhile. Run while tending.
    func tendSettingsAnswers(at i: Int) {
        let id = data.conversations[i].id
        guard let due = settingsAnswersDue[id], !due.isEmpty else { return }
        let now = Date()
        settingsAnswersDue[id] = due.filter { $0.due > now }
        for d in due where d.due <= now { giveSettingsAnswer(to: d.asker, since: d.since, inEpoch: d.epoch, at: i) }
    }

    private func giveSettingsAnswer(to asker: Data, since: Int, inEpoch number: Int, at i: Int) {
        guard let shared = data.conversations[i].shared, !shared.gone, shared.settings.isMember(asker), shared.epoch(number) != nil,
              !settingsAnswerSeen(since: since, group: data.conversations[i].id) else { return }
        let chain = settingsChain(after: since, at: i, budget: Self.settingsAnswerBytes)
        guard !chain.isEmpty, mayAnswerSettings(asker.hex, group: data.conversations[i].id) else { return }
        post(.groupSettingsChain(group: data.conversations[i].wireID, versions: chain), at: i, inEpoch: number)
        noteSettingsChainSeen(chain, at: i)
    }

    /// The same asked over a 1:1 chat, by someone this device let into the group or channel (a channel's follower can't ask
    /// in its mailbox, and a member back after longer than the relay keeps mail asks here). Answered over that chat.
    func answerSettingsWanted(_ group: UUID, since: Int, from sender: Contact) {
        guard let (i, card) = followerEntry(of: sender, group: group) ?? memberEntry(of: sender, group: group),
              let shared = data.conversations[i].shared, since >= 0, since < shared.settings.version else { return }
        let floor = shared.settings.isMember(card.signingKey) ? settingsFloor(for: card.signingKey, at: i) : 0
        let chain = settingsChain(after: max(since, floor), at: i, budget: Self.settingsAnswerBytes)
        guard !chain.isEmpty, mayAnswerSettings(sender.fingerprint, group: data.conversations[i].id) else { return }
        enqueue(.groupSettingsChain(group: group, versions: chain), to: sender)
    }

    /// A member posted a version other than the one this device took under that number (a phone back from days away
    /// that changed something before reading what it missed, or that missed versions and went on): the versions since go
    /// to the mailbox it posted in, so its phone can catch up (`adoptChain`). As an ask from that member would be.
    func offerSettings(after stale: GroupSettings, inEpoch number: Int, at i: Int) {
        guard let shared = data.conversations[i].shared, !shared.gone, !shared.joining, number != 0,
              let mine = shared.kept(stale.version), mine != stale, shared.settings.isMember(stale.signer),
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              stale.signer != keys.publicKey, stale.signatureIsValid else { return }
        queueSettingsAnswer(to: stale.signer, since: stale.version - 1, inEpoch: number, at: i, me: keys.publicKey)
    }

    /// Versions someone handed over (`Payload.groupSettingsChain`, or the ones before an invite's), oldest first. Anyone
    /// can hand over versions, and the one handing them over may have been taken out but kept an old epoch's key: a member
    /// behind on settings that still list them as an admin would take whatever they signed, step after step, onto an
    /// epoch of their own. So a member takes from them only what it could have taken as they came:
    ///
    /// - the newest, if the owner signed it (an owner-signed version may skip versions, `acceptsJump`): it is where the
    ///   group is, whatever came between;
    /// - otherwise one step, the next version from the one held (a competing version of the number held is settled by
    ///   `GroupSettings.contest`, as when it comes in the mailbox), and then the versions read in the mailbox that
    ///   couldn't be taken for want of it (`settingsAhead`). The owner's device then signs the newest again, so the rest
    ///   catch up on that;
    /// - on the owner's own device, every step in order, each the next version from the one before and signed by someone
    ///   that version allows (only the owner changes who the admins are, so the admins in the settings it holds are still
    ///   admins); it then signs the newest again (`resignIfOwner`). Not a version reached by giving up one of its own
    ///   (`rejoinBranch`).
    func adoptChain(_ versions: [GroupSettings], at i: Int) {
        guard let shared = data.conversations[i].shared, !shared.gone,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return }
        let id = data.conversations[i].id
        let gid = data.conversations[i].wireID
        var byVersion: [Int: GroupSettings] = [:]
        for v in versions.prefix(GroupSettings.keptVersions + 1) where v.group == gid { byVersion[v.version] = byVersion[v.version] ?? v }
        let chain = byVersion.values.sorted { $0.version < $1.version }
        guard let top = chain.last, top.version >= shared.settings.version else { return }
        let rejoined = rejoinBranch(chain, at: i)
        guard let start = data.conversations[i].shared?.settings else { return }
        if top.version > start.version + 1, top.signer == start.owner, start.acceptsJump(top) {
            adoptSettings(top, at: i)
        } else {
            let walk = start.owner == keys.publicKey && !rejoined
            for v in chain {
                guard let held = data.conversations[i].shared?.settings, data.conversations[i].shared?.gone == false else { break }
                if v.version < held.version || v == held { continue }
                if !walk, v.version > start.version + 1 { break }
                adoptSettings(v, at: i)
                if v.version > held.version, data.conversations[i].shared?.settings.version != v.version { break }
            }
        }
        adoptSettingsAhead(at: i)
        // A version reached by giving up this device's own isn't signed again as the owner: the group's own answer to it
        // stands, not this device's word for it.
        if rejoined, let now = data.conversations[i].shared?.settings { resignTried[id] = now.version }
        save()
    }

    /// Versions read in the mailbox that couldn't be taken for want of ones before them (`settingsAhead`), tried again
    /// in order now that some came, each as the next step from the one held.
    private func adoptSettingsAhead(at i: Int) {
        let id = data.conversations[i].id
        guard var ahead = settingsAhead[id], !ahead.isEmpty else { return }
        ahead.sort { $0.version < $1.version }
        for v in ahead {
            guard let held = data.conversations[i].shared?.settings, data.conversations[i].shared?.gone == false else { break }
            if v.version <= held.version { continue }
            guard v.version == held.version + 1 else { break }
            adoptSettings(v, at: i)
            if data.conversations[i].shared?.settings.version != v.version { break }
        }
        let held = data.conversations[i].shared?.settings.version ?? .max
        ahead.removeAll { $0.version <= held }
        settingsAhead[id] = ahead.isEmpty ? nil : ahead
    }

    /// Notes a version read in the mailbox that this device couldn't take because it missed versions before it.
    func noteSettingsAhead(_ next: GroupSettings, at i: Int) {
        let id = data.conversations[i].id
        var ahead = (settingsAhead[id] ?? []).filter { $0.version != next.version }
        ahead.append(next)
        ahead.sort { $0.version < $1.version }
        // As many as a device keeps of its own (`GroupSettings.keptVersions`, `keptBytes`): the furthest on go first, since
        // they are taken only after the ones before them.
        if ahead.count > GroupSettings.keptVersions { ahead.removeLast(ahead.count - GroupSettings.keptVersions) }
        while ahead.count > 1, ahead.reduce(0, { $0 + $1.roughSize }) > GroupSettings.keptBytes { ahead.removeLast() }
        settingsAhead[id] = ahead
    }

    /// The versions handed over part from the ones held here at a change this device signed before it had read the group
    /// to the end (it was away), and the others built further on theirs: if their version wins over this device's by
    /// the usual rule (`GroupSettings.contest`: the more senior signer), this device goes back to the version before its
    /// own, to take theirs from there (`adoptChain`), rather than staying apart on a branch nobody else follows. One that
    /// would lose doesn't undo it: anyone allowed a change at that version could otherwise sign one later and have this
    /// device drop its own (an owner's removal of an admin, say). A change it made once it had read everything is settled
    /// like any other. True if it went back.
    private func rejoinBranch(_ chain: [GroupSettings], at i: Int) -> Bool {
        let id = data.conversations[i].id
        guard var shared = data.conversations[i].shared, let top = chain.last, top.version > shared.settings.version,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              let fork = chain.first(where: { v in shared.kept(v.version).map { $0 != v } ?? false }),
              let mine = shared.kept(fork.version), mine.signer == keys.publicKey, signedUnread[id]?.contains(mine.version) == true,
              let base = shared.kept(fork.version - 1), base.accepts(fork) || base.acceptsJump(fork),
              fork.contest(mine, base: base) == .wins else { return false }
        let before = shared.kept(base.version - 1)
        shared.settings = base
        shared.previous = before
        let earlier = (shared.earlier ?? []).filter { $0.version < base.version }
        shared.earlier = earlier.isEmpty ? nil : earlier
        data.conversations[i].shared = shared
        signedUnread[id]?.remove(mine.version)
        return true
    }
}
