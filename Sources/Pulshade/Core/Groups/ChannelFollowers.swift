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

// A channel's followers: leaving, asking for a missed key, the staff's roster and staff key. Also the test hooks.

extension AppModel {
    // MARK: A follower leaving, or asking for a key it missed

    /// Whether this account follows the channel (holds its key, is in nobody's list) rather than being staff.
    func isFollower(_ convo: Conversation) -> Bool {
        guard convo.kind == .channel, let shared = convo.shared, !shared.gone,
              let keys = memberKeys(convo.persona, group: convo.wireID) else { return false }
        return !shared.settings.isMember(keys.publicKey)
    }

    /// The staff member who invited this follower, if their chat can still carry a message from here: a known contact (hidden
    /// or not: someone who followed through a channel code is a hidden contact on both sides) with a device to write to.
    private func inviterContact(of convo: Conversation) -> Contact? {
        guard let account = convo.shared?.ownerAccount, let inviter = contact(account, in: convo.persona), !inviter.isSelf,
              inviter.devices.contains(where: { !$0.sendID.isEmpty || $0.session != nil }) else { return nil }
        return inviter
    }

    /// Whether a notice from this follower can be sent to the staff member who invited them (the details sheet says so
    /// plainly when it can't, before they leave).
    func canTellInviter(_ convo: Conversation) -> Bool { inviterContact(of: convo) != nil }

    /// Says something to the staff member who invited this follower, over their chat: the only one who can tell which
    /// account a roster entry is. It waits there until the chat can deliver. False if that chat is gone, so the caller can say so.
    @discardableResult
    func noticeToInviter(_ payload: Payload, of convo: Conversation) -> Bool {
        guard let inviter = inviterContact(of: convo), let c = contactIndex(inviter.fingerprint, inviter.persona) else { return false }
        // Asking twice while the first still waits adds nothing.
        if case let .channelKeyWanted(group, _) = payload {
            for d in data.contacts[c].devices.indices {
                data.contacts[c].devices[d].pending.removeAll {
                    if case let .channelKeyWanted(g, _) = $0.payload { g == group } else { false }
                }
            }
        }
        enqueue(payload, to: inviter)
        return true
    }

    /// This follower missed a new key and can ask for it again: ten minutes apart (the staff phone answers a follower at
    /// most once in ten minutes whatever is sent).
    func canAskForKey(_ convo: Conversation) -> Bool {
        guard isFollower(convo), let shared = convo.shared, shared.missedKey, canTellInviter(convo) else { return false }
        return Date().timeIntervalSince(shared.keyAskedAt ?? .distantPast) > Self.keyAskCooldown
    }

    static let keyAskCooldown: TimeInterval = 600

    /// Asks the staff member who invited this follower for the key of the epoch it missed, over their chat.
    func askForKeyAgain(_ id: Conversation.ID) {
        guard let i = index(of: id), let convo = conversation(id), canAskForKey(convo), let shared = convo.shared else { return }
        let held = shared.epochs.map(\.number).max() ?? 0
        guard noticeToInviter(.channelKeyWanted(group: convo.wireID, epoch: held), of: convo) else { return }
        data.conversations[i].shared?.keyAskedAt = Date()
        save()
    }

    /// The roster entry of the follower this device invited under the account that is writing, in the channel named: only
    /// someone this phone itself admitted, who is still in the roster, and not staff. Whatever the message says plays no part.
    func followerEntry(of sender: Contact, group: UUID) -> (index: Int, card: MemberCard)? {
        guard let i = groupIndex(group, persona: sender.persona), let shared = data.conversations[i].shared,
              shared.settings.kind == .channel, !shared.gone, let keys = memberKeys(sender.persona, group: group),
              shared.settings.isAdmin(keys.publicKey), let known = shared.knownAs[sender.fingerprint],
              let card = shared.roster?.live.first(where: { Identity.fingerprint(of: $0.signingKey) == known }),
              !shared.settings.isMember(card.signingKey) else { return nil }
        return (i, card)
    }

    /// How long after a follower leaves the channel's next epoch is made, so followers who leave close together share one
    /// (every new epoch costs the staff a copy of the key for each follower left, and each follower who was away a question).
    static var leaveRekeyWindow: TimeInterval = 600
    /// How long an admin's device (not the owner's) waits after reading that a member left before taking them out itself,
    /// times one more than its place among the admins: the owner's phone does it at once if it is on.
    static var leaveStepIn: TimeInterval = 180
    /// A new epoch with everyone still in is started once the current one is this old, or this many chat posts long (once
    /// something was said in it, and an admin's device is on), so someone who got hold of a group key is locked out again
    /// within days. Three days, not less: a new epoch's key is posted in the one before, and a member away for longer than
    /// the relay keeps that (7 days) has to be added again. Old keys go a week after the next epoch begins
    /// (`SharedGroup.readable`, erased in `tendSharedGroups`).
    static var epochMaxAge: TimeInterval = 3 * 86_400
    static var epochMaxChats = 300
    /// An admin device whose attempt didn't take waits this long before another.
    static var rotationRetry: TimeInterval = 3_600
    /// How soon a new epoch for someone taken out that couldn't be made is tried again.
    static var rekeyRetry: TimeInterval = 30

    /// A follower says they are leaving: gone from the roster at once (so no later key is sealed to them), and the channel
    /// moves to a new epoch without them together with anyone else who leaves in the next few minutes. A removal always
    /// ends in a new epoch: the maintenance pass keeps trying (`rekeyAfter`) until the settings name one. Said again, or
    /// by someone else, it finds no live entry and does nothing; one older than the entry (a stale copy after they were
    /// added again) is dropped.
    func followerLeft(_ group: UUID, from sender: Contact) {
        guard let (i, card) = followerEntry(of: sender, group: group), var shared = data.conversations[i].shared else { return }
        if let sent = handlingSentAt,
           let added = shared.roster?.entries.first(where: { $0.card.signingKey == card.signingKey })?.added,
           sent < added.addingTimeInterval(-600) { return }
        shared.roster = (shared.roster ?? .init(entries: [], removed: [])).merged(
            with: .init(entries: [], removed: [.init(key: card.signingKey, at: Date())]), group: group)
        // A mark left from an epoch that has since moved on is stale (the maintenance pass clears it lazily): this leave
        // needs a new epoch of its own.
        if shared.rekeyAfter.map({ shared.settings.epoch > $0 }) ?? true {
            shared.rekeyAfter = shared.settings.epoch
            shared.rekeyDue = Date().addingTimeInterval(Self.leaveRekeyWindow)
        }
        data.conversations[i].shared = shared
        publishRoster(at: i)
        applySharedSettings(at: i)
        save()
    }

    /// Asks the admin who invited this account into a group for the current key, over the 1:1 chat (`channelKeyWanted`,
    /// the same ask a channel's follower makes), at most once every ten minutes.
    func askInviterForKey(at i: Int) {
        let convo = data.conversations[i]
        guard let shared = convo.shared, !shared.gone, Date().timeIntervalSince(shared.inviterAskedAt ?? .distantPast) > Self.keyAskCooldown
        else { return }
        let held = shared.epochs.map(\.number).max() ?? 0
        guard noticeToInviter(.channelKeyWanted(group: convo.wireID, epoch: held), of: convo) else { return }
        data.conversations[i].shared?.inviterAskedAt = Date()
    }

    /// The member of a group this device invited under the account that is writing: only someone this phone itself added,
    /// who is still a member. Whatever the message says plays no part.
    func memberEntry(of sender: Contact, group: UUID) -> (index: Int, card: MemberCard)? {
        guard let i = groupIndex(group, persona: sender.persona), let shared = data.conversations[i].shared,
              shared.settings.kind == .group, !shared.gone, let keys = memberKeys(sender.persona, group: group),
              shared.settings.isAdmin(keys.publicKey), let known = shared.knownAs[sender.fingerprint],
              let card = shared.settings.members.first(where: { $0.fingerprint == known }) else { return nil }
        return (i, card)
    }

    /// A follower asks for the current key, because the channel moved on while they were away. Answered with the same
    /// invite that admitted them (settings and the current epoch's key), over their own chat, so no other follower sees
    /// anything. Only if they are still in the roster and the epoch they hold is older than the current one, and once every
    /// ten minutes however many requests come. A group's member asks the same way, and is answered by the admin's
    /// phone that invited them, if they are still a member.
    func answerKeyRequest(_ group: UUID, held: Int, from sender: Contact) {
        guard let (i, card) = followerEntry(of: sender, group: group) ?? memberEntry(of: sender, group: group), let shared = data.conversations[i].shared,
              let current = shared.current, held >= 0, held < current.number, shared.settings.epoch == current.number else { return }
        let limit = group.uuidString + card.signingKey.hex
        guard Date().timeIntervalSince(channelKeyAnswered[limit] ?? .distantPast) > 600 else { return }
        channelKeyAnswered[limit] = Date()
        var invite = GroupInvite(settings: shared.settings, epoch: current)
        // With the versions before, as far as this device kept them: someone away a week has missed some, and takes these
        // settings only if they follow from what they hold (`GroupSettings.reaches`). Not with settings that go through the
        // blob store (none are kept of those).
        if !SettingsRef.needsBlob(shared.settings, limit: settingsInlineLimit) {
            let room = min(Self.settingsAnswerBytes, settingsInlineLimit - shared.settings.roughSize - 64 * 1024)
            let chain = room > 0 ? settingsChain(after: 0, at: i, budget: room + shared.settings.roughSize, newest: true).filter { $0.version < shared.settings.version } : []
            invite.chain = chain.isEmpty ? nil : chain
        }
        enqueue(.groupInvite(vouched(invite, at: i)), to: sender)
    }

#if DEBUG
    /// For tests: the invite this device would send for one of its channels now, with its word as staff, naming `code`.
    func vouchedInviteForTests(_ id: Conversation.ID, code: Data?) -> GroupInvite? {
        guard let i = index(of: id), let shared = data.conversations[i].shared, let epoch = shared.current else { return nil }
        return vouched(GroupInvite(settings: shared.settings, epoch: epoch, code: code), at: i)
    }

    /// For tests: lets people who followed through the channel's code in, as a hello would.
    func admitFromCodeForTests(_ fingerprints: [String], in id: Conversation.ID) {
        if let i = index(of: id) { admitFromCode(fingerprints, at: i) }
    }

    /// For tests: signs and posts a version of a group's settings with `change` made to the ones held, as an admin would.
    @discardableResult
    func publishSettingsForTests(_ id: Conversation.ID, _ change: (inout GroupSettings) -> Void) -> Bool {
        guard let i = index(of: id), var next = data.conversations[i].shared?.settings else { return false }
        change(&next)
        return publishSettings(next, at: i)
    }

    /// For tests: says something over a chat the way this device would.
    func sendForTests(_ payload: Payload, to contact: Contact) { enqueue(payload, to: contact) }

    /// For tests: takes in a payload as if it had arrived over that contact's chat (the sender is the one named, as the
    /// session would have said).
    func receiveForTests(_ payload: Payload, from contact: Contact) {
        handle(payload, from: contact.fingerprint, persona: contact.persona, device: contact.devices.first?.id ?? Data())
    }

    /// For tests: the history a newly linked device would be sent.
#endif

    // MARK: A channel's followers

    /// Puts a follower in the staff's roster and tells the other staff. The channel's own settings never name them.
    func addFollower(_ card: MemberCard, replacing previous: String?, at i: Int) {
        guard var shared = data.conversations[i].shared, shared.settings.kind == .channel else { return }
        let gid = data.conversations[i].wireID
        let body = shared.roster ?? GroupRoster.Body(entries: [], removed: [])
        // The same account again under another key: the older key is taken out, so one account is one follower and
        // taking them out takes out every key they had.
        let older = body.live.filter { Identity.fingerprint(of: $0.signingKey) == previous && $0.signingKey != card.signingKey }
        let cleared = body.merged(with: .init(entries: [], removed: older.map { .init(key: $0.signingKey, at: Date()) }), group: gid)
        let next = cleared.merged(with: .init(entries: [.init(card: card.withoutAvatar, added: Date())], removed: []), group: gid)
        guard next.entries.count <= GroupRoster.Body.maxEntries, next.live.count > cleared.live.count || !older.isEmpty else { save(); return }
        shared.roster = next
        data.conversations[i].shared = shared
        publishRoster(at: i)
        applySharedSettings(at: i)
        save()
    }

    /// Posts the roster, sealed to this channel's staff, in the current epoch's mailbox. Only staff can open it.
    func publishRoster(at i: Int) {
        guard let shared = data.conversations[i].shared, shared.settings.kind == .channel, let body = shared.roster,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              shared.settings.isAdmin(keys.publicKey), let epoch = shared.current, shared.staffEpoch != nil else { return }
        // Sealed to the admins only (a plain member of a channel mustn't be able to open it).
        let admins = shared.settings.members.filter { shared.settings.isAdmin($0.signingKey) }
        guard let roster = GroupRoster.make(body, group: shared.settings.group, epoch: epoch.number, staff: admins, keys: keys),
              roster.isReasonable, GroupSeal.fits(payload: (try? Payload.groupRoster(roster).wire(framed: false).count) ?? Int.max) else { return }
        // In the staff mailbox, not the channel's own: followers would see each change as it happens.
        post(.groupRoster(roster), at: i, inEpoch: 0)
        data.conversations[i].shared?.rosterEpoch = Int(Date().timeIntervalSince1970)
        data.conversations[i].shared?.rosterStaff = admins.map(\.signingKey).sorted { $0.hex < $1.hex }
    }

    /// What another staff member's roster adds to this one. If this device knows more than they did, the fuller one is
    /// posted too, so every staff member ends up with the same list.
    func adoptRoster(_ body: GroupRoster.Body, at i: Int) {
        guard var shared = data.conversations[i].shared, shared.settings.kind == .channel else { return }
        let gid = data.conversations[i].wireID
        let mine = shared.roster ?? GroupRoster.Body(entries: [], removed: [])
        let merged = mine.merged(with: body, group: gid)
        guard merged != mine else { return }
        shared.roster = merged
        data.conversations[i].shared = shared
        if merged != body.merged(with: body, group: gid) { publishRoster(at: i) }
        applySharedSettings(at: i)
    }

    /// Asks a follower to join the staff: they answer with a card with their name, and go in the settings as an admin.
    func promoteFollower(_ fingerprint: String, at i: Int) {
        guard var shared = data.conversations[i].shared, let epoch = shared.current,
              let target = contact(fingerprint, in: data.conversations[i].persona), takesChannels(target) else { return }
        shared.staffInvited = (shared.staffInvited ?? [:]).merging([fingerprint: Date()]) { _, new in new }
        data.conversations[i].shared = shared
        enqueue(.groupInvite(vouched(GroupInvite(settings: shared.settings, epoch: epoch, staff: true, staffKey: shared.staffKey), at: i)), to: target)
        save()
    }

    /// A new staff mailbox key, after an admin was taken out or let go: the old key opens nothing from now on. The owner
    /// gives the new one to each admin who is left, over the chat they were asked in.
    func rotateStaffKey(at i: Int) {
        guard var shared = data.conversations[i].shared, shared.settings.kind == .channel,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              shared.settings.owner == keys.publicKey, let epoch = shared.current else { return }
        shared.staffKey = .random(32)
        shared.chains["0"] = nil
        shared.chainStarts?["0"] = nil
        shared.chainMarks?["0"] = nil
        shared.cursors["0"] = nil
        shared.reader.forget(epoch: 0)
        data.conversations[i].shared = shared
        let adminKeys = Set(shared.settings.admins).subtracting([shared.settings.owner])
        for (account, fingerprint) in shared.knownAs where adminKeys.contains(where: { Identity.fingerprint(of: $0) == fingerprint }) {
            guard let contact = contact(account, in: data.conversations[i].persona) else { continue }
            enqueue(.groupInvite(vouched(GroupInvite(settings: shared.settings, epoch: epoch, staff: true, staffKey: shared.staffKey), at: i)), to: contact)
        }
        publishRoster(at: i)
        save()
    }

    /// Takes a follower out of a channel by their key in the roster (staff who didn't invite them know no more than that).
    func removeFollower(_ key: Data, in id: Conversation.ID) {
        if let i = index(of: id) { removeFollower(key, at: i) }
    }

    /// Takes a follower out of a channel: gone from the roster, then a new epoch they don't get.
    func removeFollower(_ key: Data, at i: Int) {
        guard var shared = data.conversations[i].shared, shared.settings.kind == .channel,
              let me = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              shared.settings.isAdmin(me.publicKey), shared.roster?.live.contains(where: { $0.signingKey == key }) == true else { return }
        shared.roster = (shared.roster ?? .init(entries: [], removed: [])).merged(
            with: .init(entries: [], removed: [.init(key: key, at: Date())]), group: data.conversations[i].wireID)
        shared.rekeyAfter = shared.settings.epoch
        shared.rekeyDue = nil
        data.conversations[i].shared = shared
        startEpoch(at: i, without: [])
        publishRoster(at: i)
    }
}
