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
        applySharedSettings(at: i)
        post(.groupSettings(next), at: i)
        // Posts held because their sender wasn't listed yet (a newcomer asking for chains before its card was in) are
        // read again now that it may be, as they are when someone else's settings arrive.
        rereadHeldMail(at: i)
        save()
        return true
    }

    /// The settings as this conversation shows them: names, roles and who is in it, with this account as "me".
    func applySharedSettings(at i: Int) {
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
    func publishSharedChange(_ i: Int) {
        guard let next = proposedSettings(at: i), !publishSettings(next, at: i) else { return }
        // Not one this account may make: put the conversation back as the settings say.
        applySharedSettings(at: i)
    }
}

// MARK: - Settings a member missed

/// A member whose phone missed versions of a group's settings (it was away longer than the relay keeps mail, an app from
/// before couldn't check one, or it simply never arrived) can only take the next version from an admin, or a later one the
/// owner signed. Every device keeps the last few versions it took (`SharedGroup.earlier`), and a member that sees one it
/// can't take asks for what it missed (`Payload.groupSettingsWanted`); others answer with the versions they kept
/// (`groupSettingsChain`), each checked as the next step, exactly as if it had come then.
extension AppModel {
    /// Asks the others for the versions of a group's settings after `since`: in the group's mailbox, or, as a channel's
    /// follower (who says nothing there), over the 1:1 chat with the staff member who invited them. Once every ten minutes.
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
            post(ask, at: i)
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

    /// Whether this device answers `asker` in a group's mailbox: an admin does; when the one asking is an admin (an owner
    /// left behind, say) or there is no other admin, the first few other members do too, so a big group doesn't all post.
    private func answers(_ asker: Data, in s: GroupSettings, me: Data) -> Bool {
        if s.isAdmin(me) { return true }
        guard s.isAdmin(asker) || (s.admins + [s.owner]).allSatisfy({ $0 == asker }) else { return false }
        return s.members.map(\.signingKey).filter { !s.isAdmin($0) && $0 != asker }.prefix(3).contains(me)
    }

    /// Whether an answer may go to `who` in this group now: once every ten minutes for each, a few an hour in all.
    private func mayAnswerSettings(_ who: String, group id: UUID) -> Bool {
        let now = Date()
        let recent = (settingsAnswers[id] ?? []).filter { now.timeIntervalSince($0) < 3600 }
        guard now.timeIntervalSince(settingsAnswered[id.uuidString + who] ?? .distantPast) > Self.keyAskCooldown,
              recent.count < Self.settingsAnswersPerHour else { return false }
        settingsAnswered[id.uuidString + who] = now
        settingsAnswers[id] = recent + [now]
        return true
    }

    /// A member asked in the group's mailbox for the versions after `since`: answered there with what this device kept.
    /// Only a member still in the group is answered (someone taken out learns nothing of the group after), and not for a
    /// request that sat in the mailbox over a day.
    func answerSettingsWanted(since: Int, from asker: Data, inEpoch number: Int, at i: Int) {
        guard deposited.map({ Date().timeIntervalSince($0) < 86_400 }) ?? true,
              let shared = data.conversations[i].shared, !shared.gone, !shared.joining, since >= 0, since < shared.settings.version,
              shared.settings.isMember(asker), let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              asker != keys.publicKey, answers(asker, in: shared.settings, me: keys.publicKey) else { return }
        let chain = settingsChain(after: since, at: i, budget: Self.settingsAnswerBytes)
        guard !chain.isEmpty, mayAnswerSettings(asker.hex, group: data.conversations[i].id) else { return }
        post(.groupSettingsChain(group: data.conversations[i].wireID, versions: chain), at: i, inEpoch: number)
    }

    /// The same asked over a 1:1 chat, by someone this device let into the group or channel (a channel's follower can't ask
    /// in its mailbox). Answered over that chat.
    func answerSettingsWanted(_ group: UUID, since: Int, from sender: Contact) {
        guard let (i, _) = followerEntry(of: sender, group: group) ?? memberEntry(of: sender, group: group),
              let shared = data.conversations[i].shared, since >= 0, since < shared.settings.version else { return }
        let chain = settingsChain(after: since, at: i, budget: Self.settingsAnswerBytes)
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
              stale.signer != keys.publicKey, answers(stale.signer, in: shared.settings, me: keys.publicKey),
              stale.signatureIsValid else { return }
        let chain = settingsChain(after: stale.version - 1, at: i, budget: Self.settingsAnswerBytes)
        guard !chain.isEmpty, mayAnswerSettings(stale.signer.hex, group: data.conversations[i].id) else { return }
        post(.groupSettingsChain(group: data.conversations[i].wireID, versions: chain), at: i, inEpoch: number)
    }

    /// Versions someone handed over (`Payload.groupSettingsChain`), oldest first: each taken as if it had come then, as the
    /// next step from the one held, until one can't be (its epoch's key hasn't come, say: it waits as any version would).
    func adoptChain(_ versions: [GroupSettings], at i: Int) {
        guard let shared = data.conversations[i].shared, !shared.gone else { return }
        let gid = data.conversations[i].wireID
        var byVersion: [Int: GroupSettings] = [:]
        for v in versions.prefix(GroupSettings.keptVersions + 1) where v.group == gid { byVersion[v.version] = byVersion[v.version] ?? v }
        let chain = byVersion.values.sorted { $0.version < $1.version }
        guard let top = chain.last, top.version >= shared.settings.version else { return }
        rejoinBranch(chain, at: i)
        for v in chain {
            guard let held = data.conversations[i].shared?.settings, data.conversations[i].shared?.gone == false else { break }
            if v.version < held.version || v == held { continue }
            adoptSettings(v, at: i)
            if v.version > held.version, data.conversations[i].shared?.settings.version != v.version { break }
        }
        save()
    }

    /// The versions handed over part from the ones held here at a change this device signed before it had read the group
    /// to the end (it was away), and the others built further on theirs: this device goes back to the version before its
    /// own, to take theirs from there (`adoptChain`), rather than staying apart on a branch nobody else follows. A change
    /// it made once it had read everything is settled like any other (`GroupSettings.contest`).
    private func rejoinBranch(_ chain: [GroupSettings], at i: Int) {
        let id = data.conversations[i].id
        guard var shared = data.conversations[i].shared, let top = chain.last, top.version > shared.settings.version,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              let fork = chain.first(where: { v in shared.kept(v.version).map { $0 != v } ?? false }),
              let mine = shared.kept(fork.version), mine.signer == keys.publicKey, signedUnread[id]?.contains(mine.version) == true,
              let base = shared.kept(fork.version - 1), base.accepts(fork) || base.acceptsJump(fork) else { return }
        let before = shared.kept(base.version - 1)
        shared.settings = base
        shared.previous = before
        let earlier = (shared.earlier ?? []).filter { $0.version < base.version }
        shared.earlier = earlier.isEmpty ? nil : earlier
        data.conversations[i].shared = shared
        signedUnread[id]?.remove(mine.version)
    }
}
