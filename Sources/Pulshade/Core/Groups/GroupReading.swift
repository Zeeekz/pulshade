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

// Reading a group's mailbox: posts, held mail, settings that arrive, disputes, and being left out.

extension AppModel {
    // MARK: Reading

    /// One envelope from a group's mailbox. Its number moves the cursor whatever is in it, so nothing is read twice: one
    /// at or below the cursor (the relay handing an old one out again) is dropped, unless it is held mail read again.
    func receiveGroupMail(_ mail: RelayClient.GroupMail, convo id: UUID, epoch number: Int, rereading: Bool = false) {
        guard let i = index(of: id), var shared = data.conversations[i].shared, !shared.gone,
              let epoch = shared.epoch(number) else { return }
        let key = String(number)
        if !rereading, let cursor = shared.cursors[key], mail.seq <= cursor { return }
        if mail.seq > shared.cursors[key] ?? 0 { shared.cursors[key] = mail.seq }
        data.conversations[i].shared = shared
        #if DEBUG
        if ignoresGroupMailForTests { return }
        #endif
        let persona = data.conversations[i].persona
        let gid = data.conversations[i].wireID
        guard let keys = memberKeys(persona, group: gid),
              let outer = try? GroupSeal.outer(mail.blob, group: gid, epoch: epoch) else { return }
        // Our own from this device: nothing to do. From another device of ours, only the group's housekeeping (the
        // messages themselves reach this device as its own through sync).
        let ours = outer.sender == keys.publicKey
        if ours, outer.device == shared.myTag {
            // Read back from the mailbox: the relay has it for everyone, so there's nothing to post again.
            if let j = data.conversations[i].shared?.kept?.firstIndex(where: { $0.epoch == number && $0.index == outer.index }) {
                data.conversations[i].shared?.kept?[j].seen = true
            }
            return
        }
        // From a key whose place this device saw moved: a late copy of another move of that place is what's looked for.
        if !shared.settings.isMember(outer.sender), outer.isDirect, shared.renewals?.contains(where: { $0.old == outer.sender }) == true {
            data.conversations[i].shared = shared
            if outer.inner.count <= GroupSeal.maxPadded, let payload = try? Payload.fromWire(outer.inner) {
                if case let .groupSettings(next) = payload, next.signer == outer.sender { checkMovedPlace(next, at: i) }
                if case let .groupSettingsRef(ref) = payload { queueSettingsFetch(ref, signer: outer.sender, moved: true, at: i) }
            }
            return
        }
        // Keys two devices fought over: nothing they post is read until an admin adds them again.
        if shared.disputed?.contains(outer.sender) == true {
            data.conversations[i].shared = shared
            return
        }
        // Versions of the settings someone handed over check themselves, a step at a time: taken from a member the settings
        // held here don't list yet too (the versions that add them may be among them). Anything else such a sender posts
        // waits below as before.
        if !ours, number != 0, outer.isDirect, !shared.settings.isMember(outer.sender), outer.inner.count <= GroupSeal.maxPadded,
           case let .groupSettingsChain(group, versions)? = try? Payload.fromWire(outer.inner) {
            data.conversations[i].shared = shared
            if group == gid {
                noteSettingsChainSeen(versions, at: i)
                adoptChain(versions, at: i)
            }
            return
        }
        // The staff mailbox carries rosters and nothing else, and rosters are read nowhere else.
        if number == 0 {
            guard shared.settings.isAdmin(outer.sender) || ours else { return }
        } else if !shared.settings.isMember(outer.sender) && !ours && shared.settings.kind == .channel {
            // A channel's followers hold its key but may say nothing in it: whatever is posted by anyone else is dropped,
            // not kept (anyone following could fill a phone with it).
            return
        }
        if !shared.settings.isMember(outer.sender) && !ours {
            // Not listed yet: the settings that add them may still be on the way. Kept for a while, and read again then.
            hold(mail, epoch: number, from: outer.sender, device: outer.device, chain: false, in: &shared)
            data.conversations[i].shared = shared
            return
        }
        // A direct post: items for single devices, each sealed by its pairwise session, or the group's own settings and new
        // keys (see `Payload.goesWithoutChain`). Needs no chain.
        var unchained: Payload?
        if outer.isDirect {
            data.conversations[i].shared = shared
            guard outer.inner.count <= GroupSeal.maxPadded, let payload = try? Payload.fromWire(outer.inner) else { return }
            if case let .groupDirect(items) = payload {
                receiveDirect(items, from: outer.sender, device: outer.device, deposited: mail.deposited, epoch: number, at: i)
                return
            }
            guard payload.goesWithoutChain, number != 0 else { return }
            unchained = payload
        }
        let messageKey: Data
        switch unchained != nil ? GroupReader.Lookup.key(Data()) : shared.reader.messageKey(epoch: number, sender: outer.sender, device: outer.device, index: outer.index) {
        case .used:
            data.conversations[i].shared = shared
            return
        case .missing:
            // Where this sender device's chain is hasn't come yet (or not from this far back): kept, and the device that
            // posted it is asked over the pairwise session with it (a channel's follower asks the staff member who invited it),
            // all the asks from one fetch in one direct post. Only for a device this one could still follow: a member who
            // makes up device tags gets nothing held, and nothing asked.
            guard mayHold(epoch: number, sender: outer.sender, device: outer.device, in: shared) else {
                data.conversations[i].shared = shared
                return
            }
            hold(mail, epoch: number, from: outer.sender, device: outer.device, chain: true, in: &shared)
            data.conversations[i].shared = shared
            chainAsksDue.insert(id)
            return
        case let .key(key):
            messageKey = key
        }
        let inner = unchained == nil ? GroupSeal.inner(outer, messageKey: messageKey) : nil
        if unchained == nil {
            if inner == nil, shared.reader.dropUnproven(epoch: number, sender: outer.sender, device: outer.device) {
                // The chain it was read with was passed on and isn't this device's: dropped, the post held, and the
                // chain asked for again.
                hold(mail, epoch: number, from: outer.sender, device: outer.device, chain: true, in: &shared)
                data.conversations[i].shared = shared
                chainAsksDue.insert(id)
                return
            }
            if inner != nil { shared.reader.proved(epoch: number, sender: outer.sender, device: outer.device) }
        }
        guard let payload = unchained ?? inner.flatMap({ try? Payload.fromWire($0) }) else {
            data.conversations[i].shared = shared
            return
        }
        // Settings and new keys only ever come without a chain: one sealed on a chain isn't taken.
        if unchained == nil, payload.goesWithoutChain { data.conversations[i].shared = shared; return }
        if number == 0 {
            guard case .groupRoster = payload else { return }
        }
        if payload.isChat, number == shared.current?.number {
            shared.chatInEpoch = true
            shared.chatsInEpoch = (shared.chatsInEpoch ?? 0) + 1
        }
        data.conversations[i].shared = shared
        let fp = Identity.fingerprint(of: outer.sender)
        deposited = mail.deposited
        defer { deposited = nil }
        switch payload {
        case let .groupSettings(next):
            guard next.signer == outer.sender else { return }
            #if DEBUG
            if missesSettingsForTests.contains(next.version) { return }
            #endif
            // Behind settings still being fetched, these wait their turn, so versions are taken in the order they came.
            if data.conversations[i].shared?.settingsFetches?.isEmpty == false {
                queueSettingsFetch(nil, inline: next, signer: outer.sender, at: i)
            } else {
                adoptSettings(next, at: i, arrivedIn: number)
            }
        case let .groupSettingsWanted(group, since):
            guard !ours, group == gid else { return }
            answerSettingsWanted(since: since, from: outer.sender, inEpoch: number, at: i)
        case let .groupSettingsChain(group, versions):
            guard group == gid else { return }
            noteSettingsChainSeen(versions, at: i)
            guard !ours else { return }
            adoptChain(versions, at: i)
        case let .groupSettingsRef(ref):
            queueSettingsFetch(ref, signer: outer.sender, at: i)
        case let .groupRekey(rekey):
            // Kept as a candidate; the settings that follow say which key the group moves to.
            guard rekey.group == gid, groupNumberRange.contains(rekey.epoch), (1...7).contains(rekey.days),
                  shared.settings.isMember(outer.sender),
                  rekey.epoch > (shared.current?.number ?? 0) - 1,
                  var opened = rekey.open(with: keys) ?? renewedKeys(at: i).flatMap({ rekey.open(with: $0) }),
                  !shared.candidates.contains(where: { $0.key == opened.key }) else { return }
            opened.from = outer.sender
            // Two at most from each member, sixteen in all: nobody can push out someone else's.
            var candidates = shared.candidates
            let theirs = candidates.filter { $0.from == outer.sender }
            if theirs.count >= 2, let oldest = theirs.first { candidates.removeAll { $0.key == oldest.key } }
            candidates.append(opened)
            if candidates.count > 16 { candidates.removeFirst(candidates.count - 16) }
            data.conversations[i].shared?.candidates = candidates
            // Settings naming it may have come first (a competing change read out of order).
            if let pending = data.conversations[i].shared?.pendingSettings { adoptSettings(pending, at: i) }
        case let .memberCard(card):
            guard !ours, card.signingKey == outer.sender, let avatar = card.avatar else { return }
            noteAvatar(avatar, of: card, at: i)
        case let .groupLinks(links):
            adoptLinks(links, from: outer.sender, at: i)
        case let .groupRoster(roster):
            // Only staff can open it, and only staff may have made it.
            guard number == 0, roster.group == gid, shared.settings.kind == .channel, roster.signer == outer.sender, roster.signatureIsValid,
                  shared.settings.isAdmin(outer.sender), shared.settings.isAdmin(keys.publicKey),
                  let body = roster.open(with: keys) else { return }
            adoptRoster(body, at: i)
        case let .friendAsk(to, sealed):
            guard !ours, to == keys.publicKey, sealed.count <= 64 * 1024,
                  let header = try? EnvelopeCore.open(sealed, agreement: keys.agreement), header.signer == outer.sender,
                  let body = try? JSONDecoder.pulshade.decode(FriendInviteBody.self, from: header.body) else { return }
            noteFriendInvite(body, from: fp, persona: persona, group: id)
        case let .membersAdded(names):
            // Not shown to someone still joining: it's about them, or from before they were in.
            guard !ours, !shared.joining, shared.settings.isAdmin(outer.sender), (1...50).contains(names.count) else { return }
            // Not shown to the one it's about: a newcomer can read its own epoch from the start, this notice included.
            if let myName = shared.settings.card(keys.publicKey)?.name, !myName.isEmpty, names.contains(myName) { return }
            let clean = names.prefix(50).map { String($0.prefix(40)) }.filter { !$0.isEmpty }
            guard !clean.isEmpty else { return }
            let who = contact(fp, in: persona)?.displayName ?? "An admin"
            withAnimation(.snappy) {
                data.conversations[i].messages.append(Message(sender: "system", text: "\(who) added \(Self.list(clean))", date: deposited ?? Date()))
            }
        case let .groupKeyWanted(group, wanted):
            // A member never got the current key: an admin's phone sends it again, sealed to them alone, in the mailbox
            // they asked from. Once per member every ten minutes.
            guard !ours, group == gid, wanted == shared.settings.epoch, shared.settings.isAdmin(keys.publicKey),
                  let card = shared.settings.card(outer.sender), let current = shared.current, current.number == wanted,
                  Date().timeIntervalSince(keyResent[outer.sender.hex] ?? .distantPast) > 600 else { return }
            keyResent[outer.sender.hex] = Date()
            post(.groupRekey(GroupRekey.make(current, group: gid, for: [card])), at: i, inEpoch: number)
            post(.groupSettings(shared.settings), at: i, inEpoch: number)
        case let .groupCatchUp(group, since):
            // A member was away longer than the relay keeps mail: this device posts again what it said since, if it still has it.
            guard !ours, group == gid, shared.settings.kind == .group, shared.settings.isMember(outer.sender) else { return }
            answerCatchUp(since: since, from: outer.sender, at: i)
        case let .left(conversation):
            guard !ours, conversation == gid else { return }
            // The owner's device takes them out for everyone at once, with a new epoch. Another admin's device notes it,
            // and takes them out itself if they are still listed a few minutes on (the owner's phone is away), each admin
            // later than the one listed before it, so two rarely compete (if they do, the settings settle it). Only an
            // ordinary member: an admin's or a mod's place is the owner's to change.
            // A device that hasn't read the group to the end since it came back may be reading this days late, on settings
            // that are behind: it notes it, and acts once it has caught up (`tendGroups`).
            if shared.settings.owner == keys.publicKey {
                if hasReadThrough(at: i) {
                    removeGroupMember(fp, at: i)
                } else if shared.settings.isMember(outer.sender), outer.sender != keys.publicKey {
                    data.conversations[i].shared?.leaving = (shared.leaving ?? [:]).merging([outer.sender.hex: Date()]) { old, _ in old }
                }
            } else if shared.settings.kind == .group, number == shared.settings.epoch, shared.settings.isAdmin(keys.publicKey), !shared.joining,
                      shared.settings.isMember(outer.sender), !shared.settings.isAdmin(outer.sender),
                      !shared.settings.mods.contains(outer.sender), shared.leaving?[outer.sender.hex] == nil,
                      (shared.leaving?.count ?? 0) < GroupSettings.maxMembers {
                data.conversations[i].shared?.leaving = (shared.leaving ?? [:]).merging([outer.sender.hex: Date()]) { old, _ in old }
            }
        case let .chatDeleted(conversation):
            guard conversation == gid, outer.sender == shared.settings.owner else { return }
            removeLocally(id)
        case let .message(wire):
            guard !ours, wire.conversation == gid, let sender = contact(fp, in: persona) else { return }
            let known = data.conversations[i].messages.contains { $0.id == wire.id }
            deliver(wire, from: sender)
            if let signed = GroupSeal.signedPost(outer, epoch: number, messageKey: messageKey) { keepSigned(signed, of: payload, from: fp, at: i) }
            if !known { noteCaughtUp(from: outer.sender, said: RelayClock.local(wire.date), deposited: mail.deposited, at: i) }
        case let .typing(conversation):
            // Group mail stays for days: typing read long after it was posted (coming back to a group) means nothing.
            guard !ours, conversation == gid, Self.isFreshSignal(deposited: mail.deposited) else { return }
            handle(payload, from: fp, persona: persona, device: outer.device)
        case .reaction, .unsend, .clipBlob:
            guard !ours else { return }
            handle(payload, from: fp, persona: persona, device: outer.device)
            if case .clipBlob = payload, let signed = GroupSeal.signedPost(outer, epoch: number, messageKey: messageKey) {
                keepSigned(signed, of: payload, from: fp, at: i)
            }
        case let .pin(message, on, stamp):
            // Only from someone who may pin under the settings held now: the owner or an admin, in a channel staff who
            // can post. Checked here, by the key the post is signed with, and about this group's messages only.
            guard !ours, shared.settings.canPin(outer.sender) else { return }
            takePin(message, on: on, stamp: stamp, by: fp, at: i)
        case let .pollVote(message, choices, card, stamp):
            // Only from someone listed in the group now. A channel has no polls.
            guard !ours, shared.settings.kind == .group, shared.settings.isMember(outer.sender) else { return }
            takeVote(message, choices: choices, card: card, stamp: stamp, by: fp, at: i)
        default:
            // Nothing else is said in a group's mailbox.
            break
        }
    }

    /// Keeps a post to read again later (its sender isn't listed yet, or its chain can't be started yet): for eight days
    /// at most (three waiting for a chain), a hundred posts and a few megabytes. Past that, the oldest of whoever has the
    /// most held goes, so one member can't push out everyone else's.
    private func hold(_ mail: RelayClient.GroupMail, epoch number: Int, from sender: Data, device: Data, chain: Bool,
                      in shared: inout SharedGroup) {
        // What is past its time goes in `expireHeldMail`, which says so.
        var held = (shared.heldMail ?? []).filter { $0.seq != mail.seq || $0.epoch != number }
        held.append(HeldGroupMail(epoch: number, seq: mail.seq, blob: mail.blob, at: mail.deposited ?? Date(), from: sender,
                                  device: device, chain: chain ? true : nil))
        func size() -> Int { held.reduce(0) { $0 + $1.blob.count } }
        while held.count > HeldGroupMail.max || (held.count > 1 && size() > HeldGroupMail.maxBytes) {
            let counts = Dictionary(grouping: held.indices, by: { held[$0].from ?? Data() })
            guard let most = counts.max(by: { ($0.value.count, $1.key.hex) < ($1.value.count, $0.key.hex) }),
                  let oldest = most.value.min(by: { held[$0].at < held[$1].at }) else { break }
            held.remove(at: oldest)
        }
        shared.heldMail = held
    }

    /// Whether a post from this sender device may be held for want of its chain: its chain is followed already, or this
    /// device could still start following it (at most `GroupReader.maxDevicesPerSender` devices of one member in an epoch,
    /// counting those whose posts are held, and `maxChainsPerEpoch` in all).
    private func mayHold(epoch number: Int, sender: Data, device: Data, in shared: SharedGroup) -> Bool {
        if shared.reader.follows(epoch: number, sender: sender, device: device) { return true }
        let prefix = "\(number)|\(sender.hex)|"
        let followed = Set(shared.reader.chains.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) })
        let waiting = Set((shared.heldMail ?? []).filter { $0.epoch == number && $0.from == sender && $0.chain == true }
            .compactMap { $0.device?.hex }).subtracting(followed)
        guard followed.count + waiting.union([device.hex]).count <= GroupReader.maxDevicesPerSender else { return false }
        return shared.reader.chains.keys.count(where: { $0.hasPrefix("\(number)|") }) < GroupReader.maxChainsPerEpoch
    }

    /// Posts held back because their sender wasn't listed yet, read again now that the settings have moved on. Any
    /// whose sender still isn't listed go back to waiting.
    func rereadHeldMail(at i: Int) {
        guard let held = data.conversations[i].shared?.heldMail, !held.isEmpty else { return }
        let id = data.conversations[i].id
        data.conversations[i].shared?.heldMail = []
        for item in held {
            receiveGroupMail(RelayClient.GroupMail(receiveKey: Data(), seq: item.seq, blob: item.blob, deposited: item.at),
                             convo: id, epoch: item.epoch, rereading: true)
        }
    }

    /// Held mail past its time goes (three days for a post waiting for a chain, which its sender can't hand over from
    /// further back; eight for one waiting for settings, or for the chain of a sender whose app may be from before build
    /// 24, which keeps its chain starts about ten days); if any of it was waiting for a chain, the chat says some posts
    /// couldn't be opened (their sender's device never answered), once each time.
    func expireHeldMail(at i: Int) {
        guard let held = data.conversations[i].shared?.heldMail, !held.isEmpty else { return }
        let now = Date()
        let persona = data.conversations[i].persona
        let accounts = data.conversations[i].shared?.knownAs ?? [:]
        var senders: [Data: TimeInterval] = [:]
        func wait(_ m: HeldGroupMail) -> TimeInterval {
            guard m.chain == true else { return HeldGroupMail.settingsWait }
            let sender = m.from ?? Data()
            if let known = senders[sender] { return known }
            let found = HeldGroupMail.chainWait(senderKeepsChainsShort: m.from.flatMap { key in
                // A member is met under their key in the group, which says nothing of their app; who they are is known here
                // only for people this device let in.
                let fp = Identity.fingerprint(of: key)
                return contact(accounts.first { $0.value == fp }?.key ?? fp, in: persona)
            }.map(readsSignedHistory) ?? false)
            senders[sender] = found
            return found
        }
        func gone(_ m: HeldGroupMail) -> Bool { now.timeIntervalSince(m.at) >= wait(m) }
        let expired = held.filter(gone)
        guard !expired.isEmpty else { return }
        data.conversations[i].shared?.heldMail = held.filter { !gone($0) }
        // Not for what was posted in a channel before this account came in: that was never for it to read (usually a staff
        // member's card), and asking for it to be sent again would only puzzle everyone.
        let since = data.conversations[i].kind == .channel ? data.conversations[i].shared?.historyWindow?.opened ?? .distantPast : .distantPast
        if expired.contains(where: { $0.chain == true && $0.at >= since }) {
            withAnimation(.snappy) {
                data.conversations[i].messages.append(Message(sender: "system", text: "Some posts couldn't be shown. Ask whoever sent them to send them again.",
                                                              date: Date()))
            }
        }
    }

    /// A version of a group's settings. Taken if it is the next one and its signer may make it; a later one the owner
    /// signed (to catch up after missing some); or a competing one with the same number that wins the tie-break (two
    /// admins changed the group at once: everyone keeps the same one). An epoch it moves to is used only if its key
    /// matches the check the settings carry.
    ///
    /// `arrivedIn`: the epoch whose mailbox it was read from, where an answer to a member left behind goes.
    func adoptSettings(_ next: GroupSettings, at i: Int, arrivedIn: Int? = nil) {
        guard var shared = data.conversations[i].shared, var keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return }
        // Another of this account's devices may have moved the group to keys made with the current group secret.
        let renewed = renewedKeys(at: i)
        func listed(_ s: GroupSettings) -> Bool { s.isMember(keys.publicKey) || renewed.map { s.isMember($0.publicKey) } == true }
        let held = shared.settings
        // Nothing a key two devices fought over signs is taken (`disputeRenewal`).
        if shared.disputed?.contains(next.signer) == true { return }
        let competing = next.version == held.version && next != held
        if competing {
            guard let previous = shared.previous, previous.accepts(next) || previous.acceptsJump(next) else { return }
            switch next.contest(held, base: previous) {
            case .wins: break
            case .loses: return
            case let .dispute(old, disputed):
                disputeRenewal(old: old, keys: disputed, at: i)
                return
            }
        } else {
            guard next.version > held.version else {
                checkMovedPlace(next, at: i)
                // From a member whose versions went another way than the ones held here (a phone back from days away
                // that changed something before reading what it missed): the versions since go to them.
                if let arrivedIn { offerSettings(after: next, inEpoch: arrivedIn, at: i) }
                return
            }
            guard held.accepts(next) || held.acceptsJump(next) else {
                // Further on than the next, or built on a version this device doesn't hold: it missed some. Asked for.
                if held.isMember(next.signer) || shared.previous?.isMember(next.signer) == true || next.signer == held.owner {
                    // Kept to try again once the ones before it come (`adoptChain`), as if it came then.
                    noteSettingsAhead(next, at: i)
                    askForSettings(since: next.version == held.version + 1 ? held.version - 1 : held.version, at: i)
                }
                return
            }
        }
        let base = competing ? shared.previous : held
        // This device's own move to new keys lost to a change made at the same moment: back to the keys the group still
        // lists, and moved again later (`tendGroupSecret`).
        if let from = shared.renewing, let me = me(data.conversations[i].persona), !next.isMember(keys.publicKey) {
            let before = GroupMemberKeys(seed: me.seed, group: data.conversations[i].wireID, secret: from)
            if next.isMember(before.publicKey) {
                shared.memberSecret = from
                shared.renewing = nil
                shared.peers = nil
                shared.chainAsked = nil
                keys = before
            }
        }
        // This account's own place moved to keys this device can't make (yet): another of its devices may have moved it
        // with a group secret that hasn't reached this one, or a device holding the account's old keys (one taken, or
        // unlinked) did. Held, and settled in `tendGroupSecret`.
        if let (old, new) = base?.renewal(to: next), old == keys.publicKey, new != renewed?.publicKey {
            if shared.foreignMove?.version != next.version {
                shared.foreignMove = next
                shared.foreignMoveAt = Date()
            }
            data.conversations[i].shared = shared
            return
        }
        // The epoch it names: held already, or a candidate whose check matches.
        var lost: [LostGroupPost] = []
        if shared.epoch(next.epoch)?.check != next.epochCheck {
            guard let key = shared.candidates.first(where: { $0.number == next.epoch && $0.check == next.epochCheck }) else {
                // Not being listed means being removed in a group, but a channel's followers are never listed: for them a key
                // that doesn't come is all there is to go on.
                if !listed(next) && next.kind != .channel {
                    leftGroup(at: i, note: "You were removed from this group")
                } else if next.epoch > (shared.current?.number ?? 0) {
                    // Its key may still be on the way (read out of order): wait for it. If it never comes, this device
                    // missed it and needs adding again.
                    shared.pendingSettings = next
                    shared.missedKey = shared.candidates.allSatisfy { $0.number != next.epoch }
                    data.conversations[i].shared = shared
                }
                return
            }
            lost += install(key, in: &shared)
        }
        if !competing { shared.movedOn(from: held) }
        if let base { shared.noteAdded(from: base, to: next) }
        shared.settings = next
        if let renewed, next.isMember(renewed.publicKey) {
            // The sessions were opened under the old keys: new ones are opened under the new.
            shared.memberSecret = nil
            shared.peers = nil
            shared.chainAsked = nil
            keys = renewed
        }
        // A member who moved to new keys is known by them from now on.
        if let (old, new) = base?.renewal(to: next) {
            shared.renewals = Array(((shared.renewals ?? []) + [RenewalMark(old: old, new: new, version: next.version)]).suffix(RenewalMark.kept))
            let oldFP = Identity.fingerprint(of: old), newFP = Identity.fingerprint(of: new)
            for (account, fp) in shared.knownAs where fp == oldFP { shared.knownAs[account] = newFP }
            if let at = shared.wantRemoved[old.hex] {
                shared.wantRemoved[old.hex] = nil
                shared.wantRemoved[new.hex] = at
            }
        }
        // Epochs past the one these settings name (from a change that lost) go back to being candidates.
        let later = shared.epochs.filter { $0.number > next.epoch }
        if !later.isEmpty {
            shared.epochs.removeAll { $0.number > next.epoch }
            shared.candidates += later.filter { e in !shared.candidates.contains { $0.key == e.key } }
            // Nothing made with those keys is used again: a later key under the same number starts afresh.
            for e in later {
                lost += Self.takeLostPosts(from: e, group: data.conversations[i].wireID, in: &shared)
                shared.chains[String(e.number)] = nil
                shared.chainStarts?[String(e.number)] = nil
                shared.chainMarks?[String(e.number)] = nil
                shared.cursors[String(e.number)] = nil
                shared.reader.forget(epoch: e.number)
            }
        }
        shared.pendingSettings = nil
        shared.missedKey = false
        // Someone an admin added anew is no longer held back by a dispute over their keys, nor taken out for leaving before.
        shared.disputed?.removeAll { next.isMember($0) && !held.isMember($0) }
        // Someone this device took out whom a more senior member then added again stays: taking them out again would only
        // undo that member's choice, over and over. (A competing version that won without this device's removal in it
        // added nobody: the removal is made again, as before.)
        if let base, base.seniority(of: next.signer) < base.seniority(of: keys.publicKey) {
            for card in next.members where !base.isMember(card.signingKey) { shared.wantRemoved[card.signingKey.hex] = nil }
        }
        if let leaving = shared.leaving {
            let kept = leaving.filter { key, _ in next.members.contains { $0.signingKey.hex == key } && held.members.contains { $0.signingKey.hex == key } }
            shared.leaving = kept.isEmpty ? nil : kept
        }
        if shared.renewing != nil, next.version > held.version, !competing, next.isMember(keys.publicKey) { shared.renewing = nil }
        data.conversations[i].shared = shared
        if !next.isMember(keys.publicKey) && !shared.joining && next.kind != .channel {
            // This account's own keys moved to keys this device can't make: another device holding them did it.
            if let (old, _) = base?.renewal(to: next), old == keys.publicKey {
                leftGroup(at: i, note: "Another device signed in to your account moved your place in this group to keys this one can't make. "
                           + "If it isn't one of yours, unlink it in Devices.")
            } else {
                leftGroup(at: i, note: "You were removed from this group")
            }
            return
        }
        applyGroupSettings(at: i)
        rereadHeldMail(at: i)
        // What this device posted in an epoch that lost goes again in the one these settings name, if nobody new reads it.
        repostLost(lost, at: i, writtenFor: held)
        // The owner's device signs every change someone else made over again, so a member who missed versions can catch up
        // on the newest (only owner-signed versions may skip): done while tending (`resignIfOwner`), once this device has
        // read the group to the end, so a phone back from days away doesn't sign each old version as it reads it.
    }

    /// A version from a key whose place this device already saw moved (`SharedGroup.renewals`), arriving after the group
    /// moved on: if it gives that place to another key than the one taken, two devices hold that old key.
    func checkMovedPlace(_ next: GroupSettings, at i: Int) {
        guard let shared = data.conversations[i].shared,
              let mark = shared.renewals?.last(where: { $0.old == next.signer && $0.version == next.version }),
              let taker = next.movesPlace(of: mark.old, at: mark.version, otherThan: mark.new, from: shared.settings) else { return }
        disputeRenewal(old: mark.old, keys: [mark.old, mark.new] + (taker.isEmpty ? [] : [taker]), at: i)
    }

    /// Two devices hold one member's old group keys, and each moved the place to keys of its own: one of them is likely
    /// a device their account unlinked, and nobody else can tell which. Neither is taken: nothing either key signs or
    /// posts is read from now on, and the place is cleared. An admin's phone takes whichever key the settings hold out
    /// (with a new epoch), so the account comes back only when an admin adds them again over a 1:1 chat. If the place is
    /// the owner's, nobody can take it out, so the group can't go on safely and is closed on this device. If it is this
    /// account's own place, this device leaves too, and asks to be added again.
    ///
    /// Whatever the claimed keys did before the dispute came to light goes with them: everyone a version they signed
    /// brought in (and whoever those brought in, and any keys any of them moved to since) is held back the same way, and
    /// an admin's phone takes them out in the same new epoch (`SharedGroup.broughtIn`).
    private func disputeRenewal(old: Data, keys disputed: [Data], at i: Int) {
        guard var shared = data.conversations[i].shared, !shared.gone,
              let mine = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return }
        let suspects = shared.broughtIn(under: disputed.filter { $0 != old })
        let named = disputed + suspects.filter { !disputed.contains($0) }.sorted { $0.hex < $1.hex }
        let fresh = named.filter { !$0.isEmpty && !(shared.disputed ?? []).contains($0) }
        guard !fresh.isEmpty else { return }
        shared.disputed = Array(((shared.disputed ?? []) + fresh).suffix(GroupSettings.maxMembers + 3 * RenewalMark.kept))
        data.conversations[i].shared = shared
        let s = shared.settings
        // Whoever holds the claimed place now (the key it was moved to, or one that key moved to since).
        let holder = disputed.map(shared.holder(of:)).first { s.isMember($0) }
        // Members the claimed keys brought in, oldest card first.
        let brought = s.members.map(\.signingKey).filter { suspects.contains($0) && $0 != holder }
        let renewed = renewedKeys(at: i)?.publicKey
        if disputed.contains(mine.publicKey) || renewed.map(disputed.contains) == true {
            leftGroup(at: i, note: "A device you unlinked tried to keep your place in this group, so the members can't tell which is you. "
                       + "Ask an admin to add you again.")
            save()
            return
        }
        if suspects.contains(mine.publicKey) || renewed.map(suspects.contains) == true {
            leftGroup(at: i, note: "You were added to this group under keys two devices fought over, so the members no longer read you. "
                       + "Ask an admin to add you again.")
            save()
            return
        }
        if holder == s.owner || brought.contains(s.owner) {
            leftGroup(at: i, note: "Two devices each claimed the owner's place in this group (one of the owner's devices was likely taken), "
                       + "so it can't go on safely. Ask the owner to start a new one.")
            save()
            return
        }
        let name = holder.flatMap { s.card($0)?.name }.flatMap { $0.isEmpty ? nil : $0 } ?? "A member"
        func mayRemove(_ key: Data) -> Bool { s.isAdmin(mine.publicKey) && (!s.isAdmin(key) || s.owner == mine.publicKey) }
        let canRemove = holder.map(mayRemove) ?? false
        let knows = holder.map { h in shared.knownAs.values.contains(Identity.fingerprint(of: h)) || shared.knownAs.values.contains(Identity.fingerprint(of: old)) } ?? false
        let names = brought.map { s.card($0)?.name ?? "" }.map { $0.isEmpty ? "someone" : $0 }
        let alsoHeld = brought.isEmpty ? "" : ", nor from \(Self.list(names)), added under the claimed keys,"
        withAnimation(.snappy) {
            data.conversations[i].messages.append(Message(
                sender: "system",
                text: "Two devices each claimed \(name)'s place in this group (one of their devices was likely taken). Nothing from either is shown"
                    + alsoHeld + " until an admin adds them again" + (canRemove && knows ? ": add them again from your chat with them." : "."),
                date: Date()))
        }
        // The claimed place and everyone brought in under it go in one new epoch. An admin takes out ordinary members; an
        // admin brought in (made one by the owner since) only the owner can.
        let removing = ((holder.map { [$0] } ?? []) + brought).filter(mayRemove)
        if !removing.isEmpty {
            for key in removing { data.conversations[i].shared?.wantRemoved[key.hex] = Date() }
            startEpoch(at: i, without: Set(removing))
        }
        save()
    }

    /// This device is out of a shared group: it stops reading and posting, and keeps the history.
    func leftGroup(at i: Int, note: String) {
        data.conversations[i].shared?.gone = true
        data.conversations[i].shared?.outbox = []
        data.conversations[i].shared?.kept = nil
        data.conversations[i].shared?.catchUpSince = nil
        data.conversations[i].shared?.refusedAsks = nil
        // Nothing more is read: the group's keys and this device's chains go, so a later look at this device can't open
        // the group's old mail from a copy of the relay's traffic.
        data.conversations[i].shared?.epochs = []
        data.conversations[i].shared?.chains = [:]
        data.conversations[i].shared?.chainStarts = nil
        data.conversations[i].shared?.chainMarks = nil
        data.conversations[i].shared?.peers = nil
        data.conversations[i].shared?.followerWants = nil
        data.conversations[i].shared?.candidates = []
        data.conversations[i].shared?.reader = GroupReader()
        // Nor posts still sealed that nothing opens now, nor what only admins hold: people asking to join, the links' keys,
        // and the key of a channel's staff mailbox.
        data.conversations[i].shared?.heldMail = nil
        data.conversations[i].shared?.held = nil
        data.conversations[i].shared?.linkSecrets = nil
        data.conversations[i].shared?.staffKey = nil
        data.conversations[i].members = []
        withAnimation(.snappy) { data.conversations[i].messages.append(Message(sender: "system", text: note, date: Date())) }
    }
}
