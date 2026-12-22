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

// Groups that share one mailbox: who can take part, making a group, inviting people, and being invited.

// MARK: - Groups that share one mailbox

/// A group whose members each post once into one mailbox on the relay, and read everyone else's from there (see
/// docs/groups-design.md and `GroupKeys.swift`). Members are known inside it by a key made for that group alone; each
/// is kept as a hidden contact with no devices, so everything that shows names, roles and messages works as it does
/// for other groups. Nothing said in the group is sent to them one by one: only where each device's chain starts, over a
/// pairwise session in the group's own mailbox (`GroupPeer`), which makes no friends and shows no chat.
extension AppModel {
    /// Which of these people can't be put in a group or channel because their app is too old to take part: every device of
    /// theirs has to say it can. Nobody is ever put in a group in an older format instead, so the person making the group
    /// is told to ask them to update Pulshade first.
    func membersNeedingUpdate(_ fingerprints: [String], persona: UUID?, kind: ConversationKind) -> [String] {
        fingerprints.filter { fp in contact(fp, in: persona).map { !takes($0, kind) } ?? true }
    }

    /// Friends with a device whose app is from before the sparse post-quantum ratchet: nothing is exchanged with them until
    /// they update Pulshade. Names, for the chat to say so.
    func friendsNeedingUpdate(persona: UUID?) -> [String] {
        data.contacts.filter { $0.persona == persona && !$0.isSelf && !$0.hidden && $0.devices.contains { $0.needsUpdate == true } }
            .map(\.fingerprint)
    }

    /// What to tell someone who tried to add people whose app is too old.
    func needsUpdateMessage(_ fingerprints: [String]) -> String {
        let names = fingerprints.map { displayName($0) }
        return "\(Self.list(names)) \(names.count == 1 ? "needs" : "need") to update Pulshade first."
    }

    /// Whether a contact's app can be in a group (or, for `.channel`, a channel, as a follower or as staff) that shares
    /// one mailbox: every device of theirs says so.
    func takes(_ contact: Contact, _ kind: ConversationKind) -> Bool {
        !contact.devices.isEmpty
            && contact.devices.allSatisfy { kind == .channel ? $0.readsChannels == true : $0.readsSharedGroups == true }
    }

    /// Your contacts invited to a shared group whose app hasn't answered yet, oldest first.
    func contactsInvited(to convo: Conversation) -> [String] {
        guard let shared = convo.shared, !shared.gone else { return [] }
        return shared.invited.sorted { $0.value < $1.value }.map(\.key).filter { contact($0, in: convo.persona) != nil }
    }

    /// The contacts already in a group, or invited to it, as this device knows them: the member list (contact
    /// fingerprints), anyone whose group key (`knownAs`, by contact) is a member or in a channel's staff-only roster of
    /// followers, and anyone invited.
    func contactsIn(_ convo: Conversation) -> Set<String> {
        guard let shared = convo.shared else { return Set(convo.members) }
        let following = Set(shared.roster?.live.map { Identity.fingerprint(of: $0.signingKey) } ?? [])
        let keyed = shared.knownAs.filter { convo.members.contains($0.value) || following.contains($0.value) }.map(\.key)
        return Set(convo.members).union(keyed).union(shared.invited.keys)
    }

    /// This account's keys in a group: made with the group secret the group is on (`SharedGroup.memberSecret`), or the
    /// current one. A group still marked as on an older secret whose settings already list the keys made with the current
    /// one (another of your devices moved it on) gets those.
    func memberKeys(_ persona: UUID?, group: UUID) -> GroupMemberKeys? {
        guard let me = me(persona) else { return nil }
        if let i = groupIndex(group, persona: persona), let shared = data.conversations[i].shared, let held = shared.memberSecret {
            let old = GroupMemberKeys(seed: me.seed, group: group, secret: held)
            if !shared.settings.isMember(old.publicKey) {
                let new = GroupMemberKeys(seed: me.seed, group: group, secret: data.groupSecret)
                if shared.settings.isMember(new.publicKey) { return new }
            }
            return old
        }
        return GroupMemberKeys(seed: me.seed, group: group, secret: data.groupSecret)
    }

    /// The keys made with the current group secret, for a group still on an older one. Nil when it isn't.
    func renewedKeys(at i: Int) -> GroupMemberKeys? {
        guard data.conversations[i].shared?.memberSecret != nil, let me = me(data.conversations[i].persona) else { return nil }
        return GroupMemberKeys(seed: me.seed, group: data.conversations[i].wireID, secret: data.groupSecret)
    }

    /// This account's card in a group: the persona's name, picture and colour.
    func myCard(_ persona: UUID?, group: UUID) -> MemberCard? {
        guard let keys = memberKeys(persona, group: group) else { return nil }
        let p = profile(for: persona)
        return MemberCard.make(keys, group: group, name: p.name, avatar: Self.thumbnail(p.avatar, side: 96), color: p.color)
    }

    /// What a follower of a channel gives the staff: their group key for it and nothing else, no name or picture, so the
    /// roster tells even the staff only what rekeying needs (they know the account from the chat the invite came over).
    func followerCard(_ persona: UUID?, group: UUID) -> MemberCard? {
        guard let keys = memberKeys(persona, group: group) else { return nil }
        return MemberCard.make(keys, group: group, name: "", avatar: nil, color: nil)
    }

    /// How you appear in a conversation's messages to others: your group key there, or your account.
    func myFingerprint(in convo: Conversation) -> String? {
        if convo.shared != nil { return memberKeys(convo.persona, group: convo.wireID)?.fingerprint }
        return me(convo.persona)?.fingerprint
    }

    // MARK: Making one

    /// Makes a group that shares one mailbox, and invites `members` over your chats with them. Each joins once their
    /// app answers with its card.
    func startGroup(title: String, members: [String], avatar: Data?, persona: UUID?, kind: ConversationKind = .group) -> Conversation? {
        var convo = Conversation(kind: kind, title: title, avatar: avatar, members: [])
        convo.persona = persona
        guard let shared = freshGroup(id: convo.id, persona: persona, title: title, about: nil, avatar: avatar,
                                            postPolicy: kind == .channel ? .admins : .everyone, disappearAfter: nil, kind: kind) else { return nil }
        convo.shared = shared
        convo.owner = "me"
        convo.version = 1
        withAnimation(.snappy) { data.conversations.insert(convo, at: 0) }
        if let i = index(of: convo.id) { invite(members, at: i) }
        save()
        return index(of: convo.id).map { data.conversations[$0] }
    }

    /// Version 1 of a group with only this account in it, as owner, in a fresh first epoch.
    private func freshGroup(id: UUID, persona: UUID?, title: String, about: String?, avatar: Data?,
                                  postPolicy: PostPolicy, disappearAfter: TimeInterval?, kind: ConversationKind = .group) -> SharedGroup? {
        guard let keys = memberKeys(persona, group: id), let card = myCard(persona, group: id) else { return nil }
        let epoch = GroupEpoch.fresh(number: 1)
        var settings = GroupSettings(group: id, kind: kind, version: 1, epoch: 1, title: String(title.prefix(80)), about: about,
                                     avatar: Self.thumbnail(avatar, side: 320), owner: keys.publicKey, postPolicy: postPolicy,
                                     disappearAfter: disappearAfter, members: [card.withoutAvatar], epochCheck: epoch.check)
        settings.sign(with: keys)
        var group = SharedGroup(settings: settings, epochs: [epoch])
        if kind == .channel { group.staffKey = .random(32) }
        return group
    }

    /// Sends each of `fingerprints` (contacts of the group's persona whose apps take part) what they need to join.
    /// Whoever adds someone to a group starts a new epoch first, so a newcomer can't read the group's mailbox from before
    /// they joined (a channel, only when something was said in this one); the admin who added them hands over recent
    /// messages instead, once they're in (`sendGroupHistory`). Gives back the ones whose app is too old to take part: they are not invited, and
    /// nothing is kept to invite them later.
    @discardableResult
    func invite(_ fingerprints: [String], at i: Int, announced: Set<String> = []) -> [String] {
        guard var shared = data.conversations[i].shared, !shared.gone, let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              shared.settings.isAdmin(keys.publicKey) else { return [] }
        let persona = data.conversations[i].persona
        let everyone = fingerprints.compactMap { contact($0, in: persona) }
        let kind = shared.settings.kind
        let people = everyone.filter { takes($0, kind) }
        let tooOld = everyone.filter { !takes($0, kind) && shared.invited[$0.fingerprint] == nil }.map(\.fingerprint)
        guard !people.isEmpty else { return tooOld }
        // In a channel the followers are in the roster, not the settings.
        let held = kind == .channel ? (shared.roster?.live.count ?? 0) : shared.settings.members.count
        let room = (kind == .channel ? GroupRoster.Body.maxEntries : GroupSettings.maxMembers) - held - shared.invited.count
        guard room > 0 else { return tooOld }
        // Someone joining a group always starts in a new epoch: whether anything was said in this one is only what this
        // device has read, and other members' devices may have posted that it hasn't. If no new epoch could be made,
        // nobody is invited. A channel's follower is handed staff chains only from where they are when they come in
        // (`admittedAt`), so a channel moves on only once something was said.
        if kind == .group || shared.chatInEpoch {
            let before = shared.settings.epoch
            startEpoch(at: i, without: [])
            guard let updated = data.conversations[i].shared else { return tooOld }
            shared = updated
            if kind == .group, shared.settings.epoch == before { return tooOld }
        }
        guard let epoch = shared.current else { return tooOld }
        let added = Array(people.prefix(room))
        // A channel says which code it's for, so whoever followed that code takes it without asking.
        let id = data.conversations[i].id
        let code = kind == .channel
            ? data.invites.first { $0.channel == id }.map { Invite.codeTag(sendID: Mailbox.sendID(for: $0.receiveKey)) } : nil
        for person in added {
            shared.invited[person.fingerprint] = Date()
            shared.invitedEpoch[person.fingerprint] = epoch.number
            enqueue(.groupInvite(vouched(GroupInvite(settings: shared.settings, epoch: epoch, code: code), at: i)), to: person)
        }
        data.conversations[i].shared = shared
        if kind == .channel { for person in added { noteAdmitted(person.fingerprint, at: i) } }
        // Everyone sees who was added straight away, as in other apps, not only when each one's app answers. Not in a
        // channel: its followers are hidden from each other.
        let names = added.filter { !announced.contains($0.fingerprint) }.map { String($0.displayName.prefix(40)) }
        // Not when the group is being made: only people added to one that already has others in it.
        if kind == .group, shared.settings.members.count > 1, !names.isEmpty {
            post(.membersAdded(names: names), at: i)
            withAnimation(.snappy) {
                data.conversations[i].messages.append(Message(sender: "system", text: "You added \(Self.list(names))", date: Date()))
            }
        }
        save()
        return tooOld
    }

    /// How long an invite waits for an answer. Past it the invite is dropped and, if its key is still the group's, a new
    /// epoch is started, so someone who never joined doesn't go on reading.
    static let inviteLife: TimeInterval = 3 * 86_400

    /// Takes back an invite nobody has answered: a new epoch, if the one they were given is still in use.
    func cancelInvite(_ fingerprint: String, in id: Conversation.ID) {
        guard let i = index(of: id), var shared = data.conversations[i].shared, shared.invited[fingerprint] != nil else { return }
        let given = shared.invitedEpoch[fingerprint]
        shared.invited[fingerprint] = nil
        shared.invitedEpoch[fingerprint] = nil
        data.conversations[i].shared = shared
        if given == shared.current?.number { startEpoch(at: i, without: []) }
        save()
    }

    /// A channel's invite with this staff member's word that the account sending it is theirs (`StaffVouch`).
    func vouched(_ invite: GroupInvite, at i: Int) -> GroupInvite {
        guard invite.settings.kind == .channel || invite.settings.kind == .group,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID),
              invite.settings.isAdmin(keys.publicKey), let me = me(data.conversations[i].persona) else { return invite }
        var out = invite
        out.vouch = StaffVouch.make(keys, group: invite.settings.group, account: me.card.signing)
        return out
    }

    // MARK: Being invited

    /// An invite over a chat with someone you know. A friend adding you to a group or channel puts you straight in, with
    /// nothing to accept; so does the channel of someone whose channel code you followed. Only an invite from someone known
    /// just through a channel's code that can't say it's for the channel you followed waits for a yes (`groupOffers`). Once
    /// you're in, the card goes back to whoever invited.
    func acceptGroupInvite(_ invite: GroupInvite, from sender: Contact, consented: Bool = false) {
        let s = invite.settings
        guard s.kind == .group || s.kind == .channel, s.signatureIsValid, s.wellFormed(),
              s.isAdmin(s.signer), s.epoch == invite.epoch.number, invite.epoch.isValid, s.epochCheck == invite.epoch.check, !sender.isSelf,
              let keys = memberKeys(sender.persona, group: s.group),
              let card = s.kind == .channel && invite.staff != true && !s.isMember(memberKeys(sender.persona, group: s.group)?.publicKey ?? Data())
                ? followerCard(sender.persona, group: s.group) : myCard(sender.persona, group: s.group) else { return }
        var quiet = false
        var lostPosts: [LostGroupPost] = []
        var writtenFor: GroupSettings?
        if let i = groupIndex(s.group, persona: sender.persona) {
            if var shared = data.conversations[i].shared {
                // Invited again (an answer that went astray, or added back after missing a key): taken only if it is the
                // settings held, the next version and one its signer may make, or a later one the owner signed.
                // Anything else could be someone rewriting the group.
                // Someone back after the relay let go of the versions they missed has the ones before the newest in the
                // invite (`GroupInvite.chain`). Anyone can send an invite, someone taken out who kept an old epoch's key
                // included, so they are taken only as far as handed-over versions ever are (`adoptChain`): the owner's own
                // device takes the newest through them (`GroupSettings.reaches`); anyone else takes one step, the next
                // version from the one held, with the invite's key if that version names it, and the rest as they come.
                let stepped = !(s == shared.settings || shared.settings.accepts(s) || shared.settings.acceptsJump(s))
                guard shared.disputed?.contains(s.signer) != true else { return }
                if stepped, !(shared.settings.owner == keys.publicKey && shared.settings.reaches(s, through: invite.chain ?? [])) {
                    guard !shared.gone else { return }
                    // The invite's key waits as a new epoch's would, taken only by settings whose check it matches; two at
                    // most from each signer, as in the mailbox.
                    if invite.epoch.number > (shared.current?.number ?? 0),
                       !shared.epochs.contains(where: { $0.key == invite.epoch.key }), !shared.candidates.contains(where: { $0.key == invite.epoch.key }) {
                        var candidate = invite.epoch
                        candidate.from = s.signer
                        let theirs = shared.candidates.filter { $0.from == s.signer }
                        if theirs.count >= 2, let oldest = theirs.first { shared.candidates.removeAll { $0.key == oldest.key } }
                        shared.candidates.append(candidate)
                        if shared.candidates.count > 16 { shared.candidates.removeFirst(shared.candidates.count - 16) }
                        data.conversations[i].shared = shared
                    }
                    adoptChain((invite.chain ?? []) + [s], at: i)
                    return
                }
                // A group this account left (or was taken out of) comes back only when it has been added again: newer
                // settings that list it as a member, which only an admin can make. The settings from before, sent again
                // by anyone who still holds them, bring nothing back. A channel's follower comes back only through the
                // staff member who invited them.
                if shared.gone {
                    let addedBack = s.version > shared.settings.version && s.isMember(keys.publicKey)
                    let sameStaff = s.kind == .channel && shared.ownerAccount == sender.fingerprint
                    guard addedBack || sameStaff else { return }
                }
                // A channel this account follows takes (and answers) an invite only from the staff member who invited them:
                // anyone else holding the settings and key (another follower, say) must not get this follower's card, nor
                // be able to change anything here.
                // Someone else's copy still refreshes the keys (settings and epoch are checked above), but changes nothing else.
                if s.kind == .channel, !s.isMember(keys.publicKey), shared.ownerAccount != sender.fingerprint { quiet = true }
                if s != shared.settings { shared.movedOn(from: shared.settings) }
                if stepped {
                    for v in (invite.chain ?? []).sorted(by: { $0.version < $1.version })
                    where v.version > shared.settings.version && v.version < s.version && shared.previous.map({ $0.accepts(v) || $0.acceptsJump(v) }) == true {
                        shared.movedOn(from: v)
                    }
                }
                writtenFor = shared.settings
                lostPosts = install(invite.epoch, in: &shared)
                shared.settings = s
                shared.gone = false
                shared.missedKey = false
                shared.keyAskedAt = nil
                if let pending = shared.pendingSettings, pending.version <= s.version { shared.pendingSettings = nil }
                shared.joining = !s.isMember(keys.publicKey)
                // Brought back into a group this account had been taken out of: said in the chat, since nobody was asked.
                if data.conversations[i].shared?.gone == true, s.kind == .group, !consented {
                    data.conversations[i].messages.append(Message(sender: "system", text: "\(String(sender.displayName.prefix(40))) added you back", date: Date()))
                }
                data.conversations[i].shared = shared
            } else {
                // The same group id as one saved in the older format here: that copy stays as it is, read-only. Nothing moves
                // it over any more, so the owner starts the group again.
                return
            }
            applyGroupSettings(at: i)
            if let writtenFor { repostLost(lostPosts, at: i, writtenFor: writtenFor) }
        } else {
            // A new group comes from a friend. Someone known only through another group or a channel can't put this
            // account in one (and so get its name and picture card back); a channel's own invite is how it is followed.
            if s.kind == .group, sender.hidden { return }
            // A channel comes only from its staff, by their word (`StaffVouch`): someone who forwards an invite they were
            // sent can't become the account this one follows it through. Staff on an app from before can't give it.
            if s.kind == .channel, invite.vouch?.checks(s, account: sender.signingKey) != true {
                if invite.vouch == nil { noteChannelInviteTooOld(from: sender) }
                return
            }
            let match = s.kind == .channel && !consented ? takeFollowAsked(sender.fingerprint, persona: sender.persona, tag: invite.code, group: s.group) : .none
            let followed = match == .matched
            // Nor a channel, unless it's the one whose code you followed: anyone who said hello on a channel's code, or
            // the staff of a channel you follow, would otherwise have a way to send you invites (and notifications) of
            // their own making. An invite that doesn't say which code it's for (their app is older) comes from someone
            // whose code you followed, so it is asked about, by the channel's name, rather than dropped or taken.
            if s.kind == .channel, sender.hidden, match == .none, !consented { return }
            // A friend adding you puts you straight in. Someone known only through a code waits for a yes.
            if !consented, data.blocked.contains(sender.fingerprint) { return }
            if !consented, !acceptsInvitesForTests, !followed, sender.hidden || sender.awaitingAcceptance {
                noteGroupOffer(invite, from: sender, followed: match == .untagged)
                return
            }
            // A friend puts you in a few a day at most without asking; past that, the rest wait for a yes.
            let joinKey = "\(sender.persona?.uuidString ?? "main")|\(sender.fingerprint)"
            let recentJoins = (data.autoJoins[joinKey] ?? []).filter { Date().timeIntervalSince($0) < 86_400 }
            data.autoJoins = data.autoJoins.filter { $0.value.contains { Date().timeIntervalSince($0) < 86_400 } }
            if !consented, !followed, recentJoins.count >= Self.autoJoinsPerDay {
                data.autoJoins[joinKey] = recentJoins
                noteGroupOffer(invite, from: sender)
                return
            }
            if !consented, !followed { data.autoJoins[joinKey] = recentJoins + [Date()] }
            data.groupOffers.removeAll { $0.invite.settings.group == s.group && $0.persona == sender.persona }
            let place = newGroupPlace(s.group, persona: sender.persona)
            var convo = Conversation(id: place.id, kind: s.kind, title: String(s.title.prefix(80)), avatar: s.avatar, members: [])
            convo.groupID = place.groupID
            convo.persona = sender.persona
            convo.shared = SharedGroup(settings: s, epochs: [invite.epoch], joining: !s.isMember(keys.publicKey))
            convo.shared?.ownerAccount = sender.fingerprint
            // Said in the chat, since nobody was asked: who put you here.
            if !consented, !followed {
                convo.messages.append(Message(sender: "system", text: "\(String(sender.displayName.prefix(40))) added you", date: Date()))
            }
            if s.kind == .channel, !s.isMember(keys.publicKey), let key = invite.vouch?.key {
                convo.shared?.historyWindow = ChannelHistoryWindow(opened: Date(), inviter: key)
            }
            // A group's earlier messages come the same way, from the admin who added this account, by their word that the
            // admin key is theirs (checked here: a group invite isn't checked for it above).
            if s.kind == .group, !s.isMember(keys.publicKey), let vouch = invite.vouch, vouch.checks(s, account: sender.signingKey) {
                convo.shared?.historyWindow = ChannelHistoryWindow(opened: Date(), inviter: vouch.key)
            }
            withAnimation(.snappy) { data.conversations.insert(convo, at: 0) }
            if let i = groupIndex(s.group, persona: sender.persona) { applyGroupSettings(at: i) }
        }
        // The staff mailbox's key, from the account the channel first came from and nobody else: a follower can't hand
        // someone a key of their own and cut them off from the roster.
        if invite.staff == true, s.kind == .channel, s.signer == s.owner, let key = invite.staffKey, key.count == 32,
           let i = groupIndex(s.group, persona: sender.persona), data.conversations[i].shared?.ownerAccount == sender.fingerprint,
           data.conversations[i].shared?.staffKey != key {
            data.conversations[i].shared?.staffKey = key
            data.conversations[i].shared?.chains["0"] = nil
            data.conversations[i].shared?.chainStarts?["0"] = nil
            data.conversations[i].shared?.chainMarks?["0"] = nil
            data.conversations[i].shared?.cursors["0"] = nil
            data.conversations[i].shared?.reader.forget(epoch: 0)
        }
        if !s.isMember(keys.publicKey), !quiet { enqueue(.groupJoin(group: s.group, card: card), to: sender) }
        save()
    }

    /// Puts an epoch the settings name in place. One already held under the same number but a different key (from a
    /// competing change that lost) is replaced, with this device's chain, cursor and reading state for it.
    /// What this device posted in the epoch that lost (kept, or still waiting to go) comes back, to be posted again once
    /// the winner is in place (`repostLost`).
    @discardableResult
    func install(_ epoch: GroupEpoch, in shared: inout SharedGroup) -> [LostGroupPost] {
        var lost: [LostGroupPost] = []
        if let held = shared.epoch(epoch.number) {
            guard held.key != epoch.key else { return [] }
            lost = Self.takeLostPosts(from: held, group: shared.settings.group, in: &shared)
            shared.epochs.removeAll { $0.number == epoch.number }
            let n = String(epoch.number)
            shared.chains[n] = nil
            shared.chainStarts?[n] = nil
            shared.chainMarks?[n] = nil
            shared.cursors[n] = nil
            shared.reader.forget(epoch: epoch.number)
        }
        var epoch = epoch
        epoch.from = nil
        if epoch.number > (shared.epochs.last?.number ?? 0) { shared.chatsInEpoch = nil }
        shared.epochs.append(epoch)
        shared.epochs.sort { $0.number < $1.number }
        // Earlier hand-outs are done with; another key for this same epoch is kept, in case its settings win.
        shared.candidates.removeAll { $0.number < epoch.number || $0.key == epoch.key }
        return lost
    }

    /// This device's own posts in `lost`, an epoch whose key lost to a competing key change, taken out of what it keeps and
    /// what is still waiting to go, and opened again with the chain it began there. Members on the winning epoch never read
    /// that epoch's mailbox, so these would otherwise not be read. Only what people said comes back (messages, reactions
    /// and the like), never the group's own housekeeping, which belonged to the change that lost. Whoever did read one
    /// already ignores the copy by its id.
    static func takeLostPosts(from lost: GroupEpoch, group: UUID, in shared: inout SharedGroup) -> [LostGroupPost] {
        guard lost.number != 0, let start = shared.chainStarts?[String(lost.number)] else { return [] }
        func open(_ blob: Data) -> Payload? {
            guard let outer = try? GroupSeal.outer(blob, group: group, epoch: lost), !outer.isDirect, outer.index >= start.index,
                  outer.index - start.index <= maxChainSteps else { return nil }
            var chain = start
            while chain.index < outer.index { chain = chain.step().next }
            guard let plain = GroupSeal.inner(outer, messageKey: chain.step().messageKey),
                  let payload = try? Payload.fromWire(plain), payload.isChat, !payload.isEphemeral, !payload.goesWithoutChain else { return nil }
            return payload
        }
        func message(_ payload: Payload, _ id: UUID?) -> UUID? {
            if case .message = payload { return id }
            return nil
        }
        var out: [LostGroupPost] = []
        var rescued: Set<UUID> = []
        let mine = { (sendID: Data, epoch: Int?) in sendID == lost.sendID && epoch == lost.number }
        for k in (shared.kept ?? []).sorted(by: { $0.at < $1.at }) where mine(k.sendID, k.epoch) && k.chat {
            guard let payload = open(k.blob) else { continue }
            rescued.insert(k.id)
            out.append(LostGroupPost(payload: payload, message: message(payload, k.about)))
        }
        shared.kept?.removeAll { rescued.contains($0.id) }
        var taken: Set<UUID> = []
        for post in shared.outbox where mine(post.sendID, post.epoch) {
            if let k = post.keeps, rescued.contains(k) {
                taken.insert(post.id)
            } else if post.keeps == nil, post.replay != true, let payload = open(post.blob) {
                taken.insert(post.id)
                out.append(LostGroupPost(payload: payload, message: message(payload, post.message)))
            }
        }
        shared.outbox.removeAll { taken.contains($0.id) }
        if shared.cardPostedEpoch == lost.number { shared.cardPostedEpoch = nil }
        return Array(out.prefix(KeptPost.maxCount))
    }

    /// Posts again, in the epoch that won, what this device had posted in one that lost: only in a group, only if everyone
    /// the winning settings list was listed in those it was written under (`writtenFor`), so nobody new (a newcomer, or
    /// someone this device's losing change took out) reads it, and never a message with a timer, one marked not to be
    /// passed on, or one since deleted here. Messages held back are said in the chat, to send again by hand.
    func repostLost(_ lost: [LostGroupPost], at i: Int, writtenFor: GroupSettings) {
        guard !lost.isEmpty, let shared = data.conversations[i].shared, !shared.gone else { return }
        let before = Set(writtenFor.members.map(\.signingKey))
        let sameReaders = shared.settings.kind == .group && Set(shared.settings.members.map(\.signingKey)).isSubset(of: before)
        var held = 0
        for item in lost {
            if case let .message(wire) = item.payload {
                let stillHere = data.conversations[i].messages.contains { $0.id == wire.id }
                guard sameReaders, stillHere, wire.expiresIn == nil, wire.noForward != true else {
                    if stillHere { held += 1 }
                    continue
                }
            } else if !sameReaders {
                continue
            }
            post(item.payload, at: i, message: item.message)
        }
        if held > 0 {
            withAnimation(.snappy) {
                data.conversations[i].messages.append(Message(sender: "system", text: held == 1
                    ? "A message you sent as the group changed may not have reached everyone. Send it again if needed."
                    : "\(held) messages you sent as the group changed may not have reached everyone. Send them again if needed.", date: Date()))
            }
        }
    }

    /// A newcomer's card, back from someone this device invited: in it goes, for everyone. From a follower this device let
    /// in, with no invite waiting, a card under a new key is their account moving to new group keys (it unlinked a
    /// device): the new card takes the old one's place, and the channel moves to a new epoch the old key doesn't get.
    func acceptGroupJoin(_ group: UUID, card: MemberCard, from sender: Contact) {
        if let i = groupIndex(group, persona: sender.persona), let shared = data.conversations[i].shared,
           shared.invited[sender.fingerprint] == nil, shared.staffInvited?[sender.fingerprint] == nil,
           let (_, old) = followerEntry(of: sender, group: group), old.signingKey != card.signingKey,
           card.name.isEmpty, card.avatarHash == nil, card.verified(group: group), !shared.settings.isMember(card.signingKey),
           shared.links?.bans.contains(card.signingKey) != true {
            let previous = shared.knownAs[sender.fingerprint]
            data.conversations[i].shared?.knownAs[sender.fingerprint] = card.fingerprint
            addFollower(card, replacing: previous, at: i)
            if data.conversations[i].shared?.rekeyAfter.map({ shared.settings.epoch > $0 }) ?? true {
                data.conversations[i].shared?.rekeyAfter = shared.settings.epoch
            }
            data.conversations[i].shared?.rekeyDue = Date()
            save()
            return
        }
        guard let i = groupIndex(group, persona: sender.persona), var shared = data.conversations[i].shared, !shared.gone,
              let asked = shared.invited[sender.fingerprint] ?? shared.staffInvited?[sender.fingerprint],
              // By when they answered, not when it is read here: this phone may have been off for days since.
              (handlingSentAt.map { min(RelayClock.local($0), Date()) } ?? Date()).timeIntervalSince(asked) < Self.inviteLife, card.verified(group: group),
              let keys = memberKeys(sender.persona, group: group), shared.settings.isAdmin(keys.publicKey) else { return }
        // A key an admin banned doesn't come in through an old invitation: the ask is dropped and nothing is added.
        if shared.links?.bans.contains(card.signingKey) == true {
            shared.invited[sender.fingerprint] = nil
            shared.invitedEpoch[sender.fingerprint] = nil
            shared.staffInvited?[sender.fingerprint] = nil
            data.conversations[i].shared = shared
            save()
            return
        }
        let wasStaffInvite = shared.invited[sender.fingerprint] == nil
        let previousKnown = shared.knownAs[sender.fingerprint]
        shared.invited[sender.fingerprint] = nil
        shared.invitedEpoch[sender.fingerprint] = nil
        shared.knownAs[sender.fingerprint] = card.fingerprint
        data.conversations[i].shared = shared
        // A follower the owner asked to join the staff: their named card goes in the settings, as an admin, and they
        // leave the roster (they are staff now). Only for an answer to that ask, with a name.
        if shared.settings.kind == .channel, wasStaffInvite, shared.staffInvited?[sender.fingerprint] != nil, !card.name.isEmpty,
           shared.settings.owner == keys.publicKey {
            shared.staffInvited?[sender.fingerprint] = nil
            data.conversations[i].shared = shared
            guard !shared.settings.isMember(card.signingKey), shared.settings.members.count < GroupSettings.maxMembers else { save(); return }
            var next = shared.settings
            next.members.append(card.withoutAvatar)
            next.admins.append(card.signingKey)
            if publishSettings(next, at: i) {
                if let avatar = card.avatar { noteAvatar(avatar, of: card, at: i) }
                if var roster = data.conversations[i].shared?.roster {
                    roster = roster.merged(with: .init(entries: [], removed: [.init(key: card.signingKey, at: Date())]), group: group)
                    data.conversations[i].shared?.roster = roster
                }
                publishRoster(at: i)
            }
            return
        }
        // A follower of a channel goes in the staff's roster, never in the settings every follower holds.
        if shared.settings.kind == .channel {
            guard !shared.settings.isMember(card.signingKey), card.name.isEmpty, card.avatarHash == nil else {
                data.conversations[i].shared?.knownAs[sender.fingerprint] = previousKnown
                save()
                return
            }
            addFollower(card, replacing: previousKnown, at: i)
            // Newly in (not the same account coming back under another key): what was said before, so they aren't
            // looking at an empty channel.
            if previousKnown == nil { sendGroupHistory(to: sender, at: i) }
            return
        }
        guard !shared.settings.isMember(card.signingKey), shared.settings.members.count < GroupSettings.maxMembers else { save(); return }
        var next = shared.settings
        next.members.append(card.withoutAvatar)
        if publishSettings(next, at: i) {
            if let avatar = card.avatar { noteAvatar(avatar, of: card, at: i) }
            // Newly in, not coming back: what was said before, so they aren't looking at an empty group. Someone who was
            // in it before (their key has posted here, or was taken out from this phone) gets nothing, so being added back
            // never hands them what was said while they were out.
            let returning = data.conversations[i].messages.contains { $0.sender == card.fingerprint }
                || shared.wantRemoved[card.signingKey.hex] != nil
            if previousKnown == nil, !returning { sendGroupHistory(to: sender, at: i) }
        }
    }
}

/// A post this device made in an epoch that lost to a competing key change, to go again in the one that won.
struct LostGroupPost {
    var payload: Payload
    var message: UUID?
}
