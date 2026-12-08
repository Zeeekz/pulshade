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

// Friends made from groups, and group and channel invites waiting for a yes.

// MARK: - Friends from groups

/// Becoming friends with someone you only share a group with. They're sent a one-time invite code for your account, sealed
/// so only they can open it, through the group's mailbox to their key in that group. Accepting it is the same as scanning the code. Nothing reaches anyone else in the group but that something was sent.
extension AppModel {
    enum FriendState: Equatable { case me, friend, asked, canAsk, unknown }

    /// Where you stand with someone in a chat, for the profile's button.
    func friendState(of fingerprint: String, in convo: Conversation) -> FriendState {
        if fingerprint == "me" || myFingerprints.contains(fingerprint) { return .me }
        guard let c = contact(fingerprint, in: convo.persona) else { return .unknown }
        if !c.hidden && !c.awaitingAcceptance { return .friend }
        if c.awaitingAcceptance || friendAsked.contains(friendKey(fingerprint, convo.persona)) { return .asked }
        return convo.kind == .group && convo.shared != nil ? .canAsk : .unknown
    }

    private func friendKey(_ fingerprint: String, _ persona: UUID?) -> String { "\(persona?.uuidString ?? "main")|\(fingerprint)" }

    /// Asks someone from a group to be friends, as the persona that's in the group.
    func addFriend(_ fingerprint: String, in id: Conversation.ID, note: String = "") {
        guard let i = index(of: id), let c = contact(fingerprint, in: data.conversations[i].persona) else { return }
        let convo = data.conversations[i]
        guard friendState(of: fingerprint, in: convo) == .canAsk else { return }
        friendAsked.insert(friendKey(fingerprint, convo.persona))
        let words = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = words.isEmpty ? nil : String(words.prefix(200))
        sendFriendInvite(to: fingerprint, at: id, note: trimmed)
    }

    private func sendFriendInvite(to fingerprint: String, at id: Conversation.ID, note: String?) {
        guard let i = index(of: id), let c = contact(fingerprint, in: data.conversations[i].persona) else { return }
        let persona = data.conversations[i].persona
        let code = makeInviteCode(persona: .some(persona))
        guard !code.isEmpty else { return }
        guard data.conversations[i].shared != nil, let keys = memberKeys(persona, group: data.conversations[i].wireID),
              let body = try? JSONEncoder.pulshade.encode(FriendInviteBody(code: code, note: note)),
              let sealed = try? EnvelopeCore.seal(body: body, framed: false, signing: keys.signing, agreement: keys.agreement,
                                                 device: Data(), caps: 0, at: RelayClock.now, to: c.agreementKey) else { return }
        post(.friendAsk(to: c.signingKey, sealed: sealed), at: i)
        save()
    }

    /// An invite to be friends arrived from someone in a group: kept until you answer, and you're told.
    func noteFriendInvite(_ body: FriendInviteBody, from fp: String, persona: UUID?, group: UUID?) {
        guard let invite = Invite(code: body.code), invite.kind == .contact, !myFingerprints.contains(invite.fingerprint),
              !data.blocked.contains(fp), !data.blocked.contains(invite.fingerprint),
              contact(invite.fingerprint, in: persona).map({ $0.hidden || $0.awaitingAcceptance }) ?? true else { return }
        let sender = contact(fp, in: persona)
        let title = group.flatMap { conversation($0)?.title } ?? "a group"
        data.friendInvites.removeAll { $0.from == fp && $0.persona == persona }
        data.friendInvites.insert(GroupFriendInvite(persona: persona, group: group, groupTitle: title, from: fp,
                                                    name: String((sender?.displayName ?? "Someone").prefix(64)), avatar: sender?.avatar,
                                                    code: body.code, note: body.note.map { String($0.prefix(200)) }), at: 0)
        if data.friendInvites.count > GroupFriendInvite.max { data.friendInvites.removeLast(data.friendInvites.count - GroupFriendInvite.max) }
        save()
        if data.security.notifications {
            // Names only when notifications may show them: the system keeps this text outside the vault.
            let words = data.security.notificationContent == .hidden || persona != activePersona ? "New friend request"
                : "\(sender?.displayName ?? "Someone") from \(title) wants to be friends"
            Notifier.shared.post(("PULSHADE", words), conversation: group ?? UUID(), sound: data.security.notificationSound, hidden: data.security.notificationContent == .hidden)
        }
    }

    // MARK: Group and channel invites waiting for a yes

    /// Invites past their time are let go (housekeeping), with the group keys they hold.
    func dropStaleOffers() {
        // Only written when one goes (see `tendJoinLinks`): this runs on every sync.
        let now = Date()
        guard data.groupOffers.contains(where: { now.timeIntervalSince($0.at) >= GroupOffer.life }) else { return }
        data.groupOffers.removeAll { now.timeIntervalSince($0.at) >= GroupOffer.life }
        save()
    }

    var groupOffers: [GroupOffer] {
        data.groupOffers.filter { $0.persona == activePersona && Date().timeIntervalSince($0.at) < GroupOffer.life }
    }

    static func followKey(_ fp: String, _ persona: UUID?) -> String { "\(persona?.uuidString ?? "")|\(fp)" }
    private static let followAskLife: TimeInterval = 14 * 86_400

    /// The hellos for more of someone's channel codes, held until their post-quantum keys were known (`Contact.followLater`).
    func sendFollowsLater(_ fp: String, persona: UUID?) {
        // Only onto the contact as it is (devices and a mailbox to name): otherwise a held code would start them over.
        guard let i = contactIndex(fp, persona), let codes = data.contacts[i].followLater, data.contacts[i].pq != nil,
              !data.contacts[i].devices.isEmpty, data.contacts[i].receiveKey != nil else { return }
        data.contacts[i].followLater = nil
        for code in codes { addContact(code: code, nickname: "", persona: .some(persona)) }
        save()
    }

    /// You followed this person's channel code: the invite for that code's channel is taken without asking again.
    func noteFollowAsked(_ fp: String, persona: UUID?, tag: Data, channel: Data?) {
        pruneFollowsAsked()
        let key = Self.followKey(fp, persona)
        let held = (data.followsAsked[key] ?? []).filter { $0.tag != tag }
        data.followsAsked[key] = Array((held + [FollowedCode(tag: tag, at: Date(), channel: channel)]).suffix(4))
    }

    /// Lets go of codes followed more than two weeks ago, each by its own time.
    private func pruneFollowsAsked() {
        let now = Date()
        data.followsAsked = data.followsAsked
            .mapValues { $0.filter { now.timeIntervalSince($0.at) < Self.followAskLife } }
            .filter { !$0.value.isEmpty }
    }

    enum FollowMatch { case none, matched, untagged }

    /// Whether an invite from this person is for a channel whose code you followed lately. `.matched` when it carries
    /// that code's tag and is for the very channel the code names (`Invite.channelCommit`), which uses that follow up.
    /// `.untagged` when it carries no tag (their app is older, so it can't say which channel), when the code named no
    /// channel (a code from an older app), or when it names another channel than the invite is for: asked about, and
    /// nothing used up, since there's no telling which follow it answers; the follows still wait for their own channels'
    /// invites, and the offer limits (`GroupOffer.perSender`) bound what such invites can do. An invite naming another
    /// code, or a tag that isn't one, uses nothing up and isn't taken.
    func takeFollowAsked(_ fp: String, persona: UUID?, tag: Data?, group: UUID) -> FollowMatch {
        pruneFollowsAsked()
        let key = Self.followKey(fp, persona)
        guard var held = data.followsAsked[key] else { return .none }
        guard let tag else { return .untagged }
        guard tag.count == 16, let n = held.firstIndex(where: { $0.tag == tag }) else { return .none }
        guard held[n].channel == Invite.channelCommit(group) else { return .untagged }
        held.remove(at: n)
        data.followsAsked[key] = held.isEmpty ? nil : held
        return .matched
    }

    /// A channel invite from an app too old to vouch for its sender: said once in the chat with a friend who sent it.
    func noteChannelInviteTooOld(from sender: Contact) {
        guard !sender.hidden, !sender.awaitingAcceptance else { return }
        let convo = startConversation(kind: .direct, title: "", members: [sender.fingerprint], persona: .some(sender.persona))
        guard let c = index(of: convo.id) else { return }
        let text = "\(sender.displayName) invited you to a channel, but their app is too old for it. They need to update PULSHADE."
        guard data.conversations[c].messages.last?.text != text else { return }
        data.conversations[c].messages.append(Message(sender: "system", text: text, date: Date()))
    }

    /// An invite to a group or channel you aren't in: kept, without joining anything, until you answer.
    func noteGroupOffer(_ invite: GroupInvite, from sender: Contact, followed: Bool = false) {
        guard !data.blocked.contains(sender.fingerprint), !sender.hidden || followed else { return }
        let s = invite.settings
        data.groupOffers.removeAll {
            Date().timeIntervalSince($0.at) >= GroupOffer.life
                || ($0.invite.settings.group == s.group && $0.persona == sender.persona && $0.from == sender.fingerprint)
        }
        // A few from any one person at a time: one friend can't push everyone else's out.
        let theirs = data.groupOffers.filter { $0.from == sender.fingerprint && $0.persona == sender.persona }
        if theirs.count >= GroupOffer.perSender, let oldest = theirs.last { data.groupOffers.removeAll { $0.id == oldest.id } }
        let isNew = !data.groupOffers.contains { $0.invite.settings.group == s.group && $0.persona == sender.persona }
        data.groupOffers.insert(GroupOffer(persona: sender.persona, from: sender.fingerprint,
                                               name: String(sender.displayName.prefix(64)), avatar: sender.avatar,
                                               title: String(s.title.prefix(80)), invite: invite), at: 0)
        if data.groupOffers.count > GroupOffer.max { data.groupOffers.removeLast(data.groupOffers.count - GroupOffer.max) }
        save()
        let now = Date()
        offerNotices = offerNotices.filter { now.timeIntervalSince($0) < 3600 }
        if isNew, data.security.notifications, offerNotices.count < Self.offerNoticesPerHour {
            offerNotices.append(now)
            // Names only when notifications may show them, and only for the persona in use: one shown while another is
            // would tell whoever sees the screen who that persona knows.
            let words = data.security.notificationContent == .hidden || sender.persona != activePersona ? "New invite"
                : "\(sender.displayName) invites you to \(s.kind == .channel ? "follow" : "join") \(s.title)"
            Notifier.shared.post(("PULSHADE", String(words.prefix(160))), conversation: s.group, sound: data.security.notificationSound, hidden: data.security.notificationContent == .hidden)
        }
    }

    /// Says yes to one invite: the group is joined, or the channel followed, through the person who sent it and nobody else.
    func acceptGroupOffer(_ id: UUID) {
        guard let offer = data.groupOffers.first(where: { $0.id == id }) else { return }
        data.groupOffers.removeAll { $0.invite.settings.group == offer.invite.settings.group && $0.persona == offer.persona }
        if let sender = contact(offer.from, in: offer.persona) { acceptGroupInvite(offer.invite, from: sender, consented: true) }
        save()
    }

    func declineGroupOffer(_ id: UUID) {
        data.groupOffers.removeAll { $0.id == id }
        save()
    }

    /// Says yes: their invite code is used, as if scanned, under the persona they asked.
    @discardableResult
    func acceptFriendInvite(_ id: UUID) -> Contact? {
        guard let invite = data.friendInvites.first(where: { $0.id == id }) else { return nil }
        data.friendInvites.removeAll { $0.id == id }
        let contact = addContact(code: invite.code, nickname: "", persona: .some(invite.persona))
        save()
        return contact
    }

    func declineFriendInvite(_ id: UUID) {
        data.friendInvites.removeAll { $0.id == id }
        save()
    }
}
