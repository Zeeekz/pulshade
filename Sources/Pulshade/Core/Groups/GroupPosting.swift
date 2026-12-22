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

// Posting to a group's mailbox, posts that must not get lost, and keeping groups in order.

extension AppModel {
    // MARK: Posting

    /// Says something to a shared group: sealed once, posted once. False when this isn't a shared group (the caller
    /// sends to each member as before).
    @discardableResult
    func postIfGroup(_ payload: Payload, in id: Conversation.ID, message: UUID? = nil) -> Bool {
        guard let i = index(of: id), data.conversations[i].shared != nil else { return false }
        post(payload, at: i, message: message)
        return true
    }

    func post(_ payload: Payload, at i: Int, message: UUID? = nil, inEpoch number: Int? = nil, replay: Bool = false) {
        guard var shared = data.conversations[i].shared, !shared.gone, let epoch = number.flatMap({ shared.epoch($0) }) ?? shared.current,
              let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { return }
        // Until an admin has put this device's card in, nothing it says would be taken: hold back everything but
        // leaving.
        if shared.joining, !payload.isLeaving { return }
        // A channel's followers only read; nothing of theirs goes in its mailbox.
        if shared.settings.kind == .channel, !shared.settings.isMember(keys.publicKey) { return }
        let tag = shared.myTag ?? .random(GroupSeal.deviceLength)
        shared.myTag = tag
        if payload.goesWithoutChain {
            // Settings too big to go inline go up to the blob store, and the post names them; it waits until they're there.
            var payload = payload
            var waits: String?
            var carriesSettings = false
            if case let .groupSettings(settings) = payload {
                carriesSettings = true
                if SettingsRef.needsBlob(settings, limit: settingsInlineLimit) {
                    guard let (ref, done) = settingsBlob(settings, in: &shared) else { return }
                    payload = .groupSettingsRef(ref)
                    waits = done ? nil : ref.id
                }
            }
            guard epoch.number != 0, let plain = try? payload.wire(framed: false), GroupSeal.fits(payload: plain.count),
                  let blob = try? GroupSeal.sealDirect(plain, group: data.conversations[i].wireID, epoch: epoch, keys: keys, device: tag) else { return }
            shared.outbox.append(GroupOutgoing(sendID: epoch.sendID, days: epoch.days, blob: blob, message: nil, wake: payload.wakes,
                                               ephemeral: false, epoch: epoch.number, waits: waits, settings: carriesSettings ? true : nil))
            data.conversations[i].shared = shared
            if waits != nil { tendSettingsUploads() }
            kick()
            return
        }
        // This device's chain in the epoch starts from random bytes of its own, and where it starts goes to every member
        // device this one has a session with, over that session, before the first post on it.
        let n = String(epoch.number)
        let first = shared.chains[n] == nil
        var chain = shared.chains[n] ?? .fresh()
        let before = chain
        guard let plain = try? payload.wire(framed: false),
              let (blob, signed) = try? GroupSeal.sealSigned(plain, group: data.conversations[i].wireID, epoch: epoch, keys: keys,
                                                             device: tag, chain: &chain) else { return }
        shared.chains[n] = chain
        sealsMade += 1
        // Where the chain was now, every hour or so, so the start kept can move on past what is three days old.
        var marks = shared.chainMarks?[n] ?? []
        if marks.last.map({ Date().timeIntervalSince($0.at) >= ChainMark.every || $0.at > Date() }) ?? true {
            marks.append(ChainMark(index: before.index, at: Date()))
            if marks.count > ChainMark.max { marks.removeFirst(marks.count - ChainMark.max) }
            shared.chainMarks = (shared.chainMarks ?? [:]).merging([n: marks]) { _, new in new }
        }
        keepSigned(signed, of: payload, from: "me", at: i)
        if first {
            shared.chainStarts = (shared.chainStarts ?? [:]).merging([n: before]) { _, new in new }
            data.conversations[i].shared = shared
            handOutChainStart(before, epoch: epoch.number, at: i)
            shared = data.conversations[i].shared ?? shared
        }
        if payload.isChat {
            shared.chatInEpoch = true
            if epoch.number == shared.current?.number { shared.chatsInEpoch = (shared.chatsInEpoch ?? 0) + 1 }
        }
        if payload.isEphemeral { shared.outbox.removeAll { $0.ephemeral } }
        var about = message
        if about == nil, case let .clipBlob(id, _) = payload { about = id }
        // Everything goes with the epoch's life, typing too: a shorter life would tell the relay which deposits are typing
        // (as it did for 1:1 signals before build 22). Typing is posted at most every `groupTypingGap` instead, so it
        // takes little of the mailbox's 20,000 envelopes.
        let days = epoch.days
        // A roster holds the whole follower list (a couple of megabytes in a big channel), and the staff mailbox takes only
        // so much a day: a newer one replaces any older one still waiting, so they never pile up.
        var roster = false
        if case .groupRoster = payload {
            roster = true
            shared.outbox.removeAll { $0.roster == true && $0.keeps == nil && $0.sendID == epoch.sendID }
        }
        shared.outbox.append(GroupOutgoing(sendID: epoch.sendID, days: days, blob: blob, message: message,
                                           wake: replay ? false : payload.wakes, ephemeral: payload.isEphemeral, epoch: epoch.number, about: about,
                                           catchUp: replay ? nil : payload.isChat && !payload.isEphemeral, replay: replay ? true : nil,
                                           roster: roster ? true : nil))
        data.conversations[i].shared = shared
        kick()
    }

    /// Takes posts about messages that are gone out of the groups' outboxes, the same bytes going again included, except one
    /// being handed over right now. Each leaves a gap in this device's chain, which readers step over like any post that
    /// never came. Whether anything about them is, or may already be, on its way.
    @discardableResult
    func dropGroupPosts(about gone: Set<UUID>) -> Bool {
        var found = false
        for i in data.conversations.indices {
            guard let shared = data.conversations[i].shared, !shared.outbox.isEmpty else { continue }
            let again = Set((shared.kept ?? []).filter { $0.about.map(gone.contains) == true }.map(\.id))
            let about: (GroupOutgoing) -> Bool = { ($0.message ?? $0.about).map(gone.contains) == true || $0.keeps.map(again.contains) == true }
            guard shared.outbox.contains(where: about) else { continue }
            found = true
            data.conversations[i].shared?.outbox.removeAll { about($0) && !groupPostsGoing.contains($0.id) }
        }
        return found
    }

    /// Posts what's waiting in every shared group's outbox, oldest first, one group at a time each: only what this pass may
    /// send (`ready`, see `stateIsOnDiskBeforeSending`).
    func flushGroups(_ ready: Set<UUID>) async {
        for convo in data.conversations where !(convo.shared?.outbox.isEmpty ?? true) && !groupFlushing.contains(convo.id) {
            // Over Tor each group is posted to on a lane of its own, apart from the persona's one-to-one sending and from
            // its other groups, on a circuit that lasts one burst of posting (`SendLanes`).
            let base = isolatesLanes ? Lanes.groupSendLane(convo.id) : Outgoing.lane(for: convo.persona)
            let lane = sendLanes.current(base)
            if let retired = lane.retired { RelayClient.retire(lane: retired) }
            guard let client = client(nil, lane: lane.name) else { continue }
            let id = convo.id
            groupFlushing.insert(id)
            sendLanes.note(lane.name, busy: 1)
            defer {
                groupFlushing.remove(id)
                sendLanes.note(lane.name, busy: -1)
            }
            // A mailbox that refused a post (full for today, say) holds up only what goes to it: posts to the group's other
            // mailboxes (a channel's staff mailbox and its own) still go, each mailbox's in order.
            var stuck = Set<Data>()
            while let next = index(of: id).flatMap({ nextGroupPost(at: $0, skipping: stuck) }) {
                // Sealed since this pass began, as is everything after it: they get a pass of their own, straight away.
                guard ready.contains(next.id) else { kick(); break }
                // Typing that waited too long means nothing now.
                if next.ephemeral, Date().timeIntervalSince(next.queued) > 10 {
                    if let i = index(of: id) { data.conversations[i].shared?.outbox.removeAll { $0.id == next.id } }
                    continue
                }
                // The first post this device makes to a mailbox may be the one that starts it: that carries a proof of
                // work over Tor, so nobody can start endless mailboxes for free.
                let first = !(convo.shared?.postedTo.contains(next.sendID.hex) ?? false)
                    && !(index(of: id).flatMap { data.conversations[$0].shared?.postedTo.contains(next.sendID.hex) } ?? false)
                groupPostsGoing.insert(next.id)
                defer { groupPostsGoing.remove(next.id) }
                do {
                    do {
                        try await client.depositGroup(next.blob, to: next.sendID, days: next.days, wake: next.wake, prove: first)
                    } catch let refused as RelayRefused where refused.status == 429 && !first {
                        // The mailbox may have run out on the relay (or it lost it): starting it again needs the proof.
                        try await client.depositGroup(next.blob, to: next.sendID, days: next.days, wake: next.wake, prove: true)
                    }
                    if let i = index(of: id) { data.conversations[i].shared?.postedTo.insert(next.sendID.hex) }
                } catch is RelayTooLarge {
                    // Never going to fit: drop it rather than hold up everything behind it. It isn't marked sent: the message it
                    // carries shows as not sent.
                    if let i = index(of: id) {
                        data.conversations[i].shared?.outbox.removeAll { $0.id == next.id }
                        // Nor queued again from the copy kept of it.
                        if let k = next.keeps { data.conversations[i].shared?.kept?.removeAll { $0.id == k } }
                    }
                    save()
                    continue
                } catch is RelayMailboxFull {
                    // That mailbox is full for now; it is tried again later (not at every beat: a roster is megabytes).
                    groupBoxFull[next.sendID] = Date().addingTimeInterval(Self.fullMailboxPause)
                    stuck.insert(next.sendID)
                    continue
                } catch {
                    break
                }
                guard let i = index(of: id) else { break }
                data.conversations[i].shared?.outbox.removeAll { $0.id == next.id }
                notePosted(next, at: i)
                if let m = next.message { setStatus(.sent, for: [m]) }
                save()
            }
        }
    }

    /// Uploads what goes with a message in a shared group (`groupUploads`) and hands it over once it's up, or couldn't be: where
    /// the group and the message are, what was uploaded, and whether it worked. A message unsent, deleted or run out
    /// meanwhile, or a group left, gets nothing posted after it, and what reached the relay is erased.
    private func uploadForGroup(_ bytes: Data, kind: Attachment.Kind, message id: UUID, in convoID: UUID,
                                done: @escaping @MainActor (_ i: Int, _ m: Int, _ a: Attachment, _ uploaded: Bool) -> Void) -> Bool {
        guard let relay = blobClient(), let prepared = try? BlobTransfer.prepare(data: bytes, kind: kind, lifetime: 7 * 86_400) else { return false }
        let owner = identity?.fingerprint
        groupUploads[id] = Task { [weak self] in
            defer { RelayClient.retire(lane: relay.lane) }
            var uploaded = true
            do { try await BlobTransfer.upload(prepared, to: relay) { _ in } } catch { uploaded = false }
            // Locked meanwhile, or another account open: nothing of this one is here to put it in.
            guard let self, self.phase == .unlocked, self.identity?.fingerprint == owner else { return }
            let a = prepared.attachment
            let stopped = Task.isCancelled
            if !stopped { self.groupUploads[id] = nil }
            guard !stopped, let i = self.index(of: convoID), self.data.conversations[i].shared?.gone == false,
                  let m = self.data.conversations[i].messages.lastIndex(where: { $0.id == id && $0.isMine }) else {
                self.data.blobWipes.append(BlobWipe(id: a.id, secret: a.secret, expires: a.expires))
                self.save()
                self.runBlobWipes()
                return
            }
            done(i, m, a, uploaded)
            self.save()
        }
        return true
    }

    /// A chat video in a shared group: the clip goes up once, sealed, and everyone gets one pointer to it. If it can't be
    /// uploaded now it is tried again later (`tendGroupUploads`).
    func sendGroupClip(_ clip: Data, id: UUID, in convoID: UUID) {
        _ = uploadForGroup(clip, kind: .video, message: id, in: convoID) { [weak self] i, m, a, uploaded in
            guard let self, uploaded else { return }
            self.data.conversations[i].messages[m].attachment = a
            self.post(.clipBlob(id: id, clip: a.withoutEraseSecret), at: i)
        }
    }

    /// A big photo or voice note in a shared group: the sealed bytes go up once, then the group gets the message with
    /// a tiny preview and a pointer to them. If the upload can't be done (offline, say) the whole message goes into the
    /// mailbox as it always did, so it is never lost.
    func postLightened(_ light: (wire: WireMessage, bytes: Data, kind: Attachment.Kind), full: WireMessage,
                               in convoID: UUID, message: UUID) {
        let going = uploadForGroup(light.bytes, kind: light.kind, message: message, in: convoID) { [weak self] i, m, a, uploaded in
            guard let self else { return }
            guard uploaded else { self.post(.message(full), at: i, message: message); return }
            self.data.conversations[i].messages[m].attachment = a
            self.post(.message(light.wire), at: i, message: message)
            self.post(.clipBlob(id: message, clip: a.withoutEraseSecret), at: i)
        }
        if !going { postIfGroup(.message(full), in: convoID, message: message) }
    }

    /// How often an upload that never got there is started again, while the app is open.
    static let groupUploadTries = 8

    /// Starts again what a closed app or a lost connection cut short, for as long as the mailbox keeps mail (a week): a
    /// video whose message went out without its clip, and in a channel, where a post has no "Try sending again", one that
    /// never went at all (its photo was still going up). A few at a time, further apart each time.
    func tendGroupUploads(now: Date = Date()) {
        guard phase == .unlocked, link == .online, now.timeIntervalSince(groupUploadsChecked) >= (trafficShaping ? 10 : 0) else { return }
        groupUploadsChecked = now
        let cutoff = now.addingTimeInterval(-7 * 86_400)
        for convo in data.conversations where convo.shared != nil && canPost(in: convo) {
            let waiting = Set((convo.shared?.outbox ?? []).compactMap { $0.message ?? $0.about })
            for message in convo.messages where message.isMine && message.attachment == nil && message.date > cutoff
                && message.expiresAt.map({ $0 > now }) != false && groupUploads[message.id] == nil {
                let unsent = message.status == .queued && !waiting.contains(message.id)
                let missesClip = !unsent && message.isVideo && hasVideo(for: message)
                guard missesClip || (unsent && convo.kind == .channel && !message.isVideo) else { continue }
                guard groupUploads.count < 2 else { return }
                let before = groupUploadRetries[message.id]
                let tries = before?.count ?? 0
                guard tries < Self.groupUploadTries, now.timeIntervalSince(before?.at ?? .distantPast) >= min(3600, 60 * pow(2, Double(tries))) else { continue }
                // Its sealed file can't be read now: another time, and this doesn't count as a try.
                let clip = missesClip ? videoData(for: message) : nil
                guard missesClip ? clip != nil : mediaIsReadable(message) else { continue }
                groupUploadRetries[message.id] = (tries + 1, now)
                if let clip {
                    sendGroupClip(clip, id: message.id, in: convo.id)
                } else if let wire = wireForResend(message, in: convo) {
                    if let light = lightened(wire) {
                        postLightened(light, full: wire, in: convo.id, message: message.id)
                    } else {
                        postIfGroup(.message(wire), in: convo.id, message: message.id)
                    }
                    save()
                }
            }
        }
    }

    /// Group mailboxes a lane reads, with where each was read up to. Every group's current epoch comes first, then the
    /// staff mailboxes, then older epochs: the relay hands mail over in this order until an answer is full, and with
    /// hundreds of mailboxes they go in several requests (`RelayClient.groupsPerFetch`).
    func groupCursors(for lane: Lane) -> [(key: Data, after: UInt64, convo: UUID, epoch: Int)] {
        guard lane.relay == nil else { return [] }
        let count = liveGroups.count
        var current: [(key: Data, after: UInt64, convo: UUID, epoch: Int)] = []
        var staffBoxes: [(key: Data, after: UInt64, convo: UUID, epoch: Int)] = []
        var older: [(key: Data, after: UInt64, convo: UUID, epoch: Int)] = []
        for convo in data.conversations {
            guard let shared = convo.shared, !shared.gone, groupLane(convo, among: count) == lane.name else { continue }
            let readable = shared.readable
            for (n, epoch) in readable.enumerated() {
                let cursor = (epoch.receiveKey, shared.cursors[String(epoch.number)] ?? 0, convo.id, epoch.number)
                if n == readable.count - 1 { current.append(cursor) } else { older.append(cursor) }
            }
            // A channel's staff also read their own mailbox, where the follower roster is.
            if let staff = shared.staffEpoch, let me = memberKeys(convo.persona, group: convo.wireID), shared.settings.isAdmin(me.publicKey) {
                staffBoxes.append((staff.receiveKey, shared.cursors["0"] ?? 0, convo.id, 0))
            }
        }
        return current + staffBoxes + older
    }

    // MARK: Posts that must not get lost

    /// A deposited post is kept, sealed as it went, until it has been read back from the mailbox.
    private func notePosted(_ post: GroupOutgoing, at i: Int) {
        guard var shared = data.conversations[i].shared, !post.ephemeral, post.replay != true else { return }
        var kept = shared.kept ?? []
        if let k = post.keeps {
            guard let j = kept.firstIndex(where: { $0.id == k }) else { return }
            kept[j].tries += 1
            kept[j].lastTry = Date()
        } else {
            guard post.blob.count <= KeptPost.maxBlob, let number = post.epoch, let epoch = shared.epoch(number),
                  let outer = try? GroupSeal.outer(post.blob, group: data.conversations[i].wireID, epoch: epoch), !outer.isDirect else { return }
            kept.append(KeptPost(epoch: number, index: outer.index, sendID: post.sendID, days: post.days, blob: post.blob,
                                 about: post.about, chat: post.catchUp == true))
        }
        // The oldest go first, past a few hundred or a couple of megabytes.
        while kept.count > KeptPost.maxCount || (kept.count > 1 && kept.reduce(0, { $0 + $1.blob.count }) > KeptPost.maxBytes) {
            kept.removeFirst()
        }
        shared.kept = kept
        data.conversations[i].shared = shared
    }

    /// Notes that these mailboxes were just read to the end. A device that was away longer than the relay keeps mail
    /// remembers when it last read, to ask the others for what it missed.
    func noteGroupsFetched(_ cursors: [(key: Data, after: UInt64, convo: UUID, epoch: Int)], at time: Date) {
        for at in cursors where at.epoch != 0 {
            let key = "\(at.convo)|\(at.epoch)"
            let before = groupFetchedAt[key] ?? .distantPast
            groupFetchedAt[key] = time
            // Requests through a link wait until the group has been read (`readRequest`): they are looked at again now, not
            // at the next look a while on.
            if time.timeIntervalSince(before) >= 600, let i = index(of: at.convo), data.conversations[i].shared?.linkSecrets?.isEmpty == false {
                lastJoinPoll = .distantPast
            }
            // Read to the end now: a change this device signs from here on is settled like anyone's, and those it signed
            // before are no longer given up for a branch handed over later (`rejoinBranch`).
            if let i = index(of: at.convo), data.conversations[i].shared?.current?.number == at.epoch { signedUnread[at.convo] = nil }
        }
        for id in Set(cursors.map(\.convo)) {
            // (A channel's follower is never in its settings, so it counts as joining for as long as it follows.)
            guard let i = index(of: id), let shared = data.conversations[i].shared, !shared.gone,
                  !shared.joining || isFollower(data.conversations[i]), let current = shared.current else { continue }
            let life = Double(current.days) * 86_400
            if let last = shared.lastFetch {
                if time.timeIntervalSince(last) > life, shared.catchUpSince == nil {
                    if !shared.joining { data.conversations[i].shared?.catchUpSince = last }
                    askAfterAway(since: last, at: i)
                }
                if time.timeIntervalSince(last) > 600 { data.conversations[i].shared?.lastFetch = time }
            } else {
                // Read here for the first time: just joined, or an account recovered on a new phone. If the epoch it holds
                // began longer ago than the relay keeps mail, a newer one may have come and gone while no phone was reading.
                if time.timeIntervalSince(current.started) > life { askAfterAway(since: current.started, at: i) }
                data.conversations[i].shared?.lastFetch = time
            }
        }
    }

    /// Back after longer than the relay keeps mail: any new key handed out meanwhile has gone with it, and nothing in the
    /// mailbox held here says so. The admin who invited this account is asked over the 1:1 chat (they answer only if there is a
    /// newer one). Once each time this device comes back, not over and over: `lastFetch` moves on right after. With nobody
    /// to ask (in through a link, or that chat is gone), and nothing new here since, the chat says what to do.
    private func askAfterAway(since: Date, at i: Int) {
        let convo = data.conversations[i]
        guard convo.kind == .group || isFollower(convo), !convo.amOwner else { return }
        if canTellInviter(convo) {
            askInviterForKey(at: i)
        } else if !convo.messages.contains(where: { !$0.isSystem && $0.date > since }) {
            let who = convo.kind == .channel ? "someone who runs the channel" : "an admin"
            withAnimation(.snappy) {
                data.conversations[i].messages.append(Message(sender: "system", text: "You were away for a while. If nothing new shows up here, ask \(who) to add you again.",
                                                              date: Date()))
            }
        }
    }

    /// Posts what this device said since `since` again, for a member who was away (once an hour for each, a few requests
    /// an hour for the group, and a few hundred kilobytes a day, so nobody can make everyone post over and over or use up
    /// the relay's room for the mailbox).
    func answerCatchUp(since: Date, from sender: Data, at i: Int) {
        let now = Date()
        let id = data.conversations[i].id
        // A request that sat in the mailbox is not answered later as if it were new, and its time must be sane.
        // A day, so a member whose phone was closed when it was asked still answers.
        guard deposited.map({ now.timeIntervalSince($0) < 86_400 }) ?? true,
              since <= now.addingTimeInterval(300), since > now.addingTimeInterval(-KeptPost.keepFor - 2 * 86_400),
              now.timeIntervalSince(catchUpAnswered[sender.hex] ?? .distantPast) > 3600,
              let shared = data.conversations[i].shared, !shared.gone, !shared.joining, let kept = shared.kept else { return }
        let recent = (catchUpWindow[id] ?? []).filter { now.timeIntervalSince($0) < 3600 }
        guard recent.count < Self.catchUpAnswersPerHour else { return }
        let sentToday = (catchUpSent[id] ?? []).filter { now.timeIntervalSince($0.at) < 86_400 }
        var room = min(Self.catchUpBytesPerAnswer, Self.catchUpBytesPerDay - sentToday.reduce(0) { $0 + $1.bytes })
        // What the sender asked since (coarse, a day or so before they really were away), newest first until the room is
        // used, and nothing whose message has gone.
        let messages = Set(data.conversations[i].messages.map(\.id))
        var wanted: [KeptPost] = []
        for k in kept.reversed() where k.chat && k.at > since && (k.about.map(messages.contains) ?? true) {
            guard wanted.count < Self.catchUpMaxPosts, k.blob.count <= room else { continue }
            wanted.append(k)
            room -= k.blob.count
        }
        // Nothing to say again costs nothing and uses up no one's allowance.
        guard !wanted.isEmpty else { return }
        catchUpWindow[id] = recent + [now]
        catchUpAnswered[sender.hex] = now
        catchUpSent[id] = sentToday + [(now, wanted.reduce(0) { $0 + $1.blob.count })]
        // Each goes again as a new post on this device's chain, not as the same bytes: whoever asked was handed this chain
        // only from where it was when they first showed they held it (so a phone taken from them can't ask for what it
        // already read), and an old post from before that would never open for them. It goes in its own epoch's mailbox,
        // never a later one: a newcomer (who can ask too) holds no key of an epoch from before it was let in, so it reads
        // none of what was said then. Everyone else already has the message and ignores the copy by its id.
        for k in wanted.reversed() {
            guard data.conversations[i].shared?.epoch(k.epoch) != nil, let payload = ownPayload(of: k, at: i) else { continue }
            post(payload, at: i, message: nil, inEpoch: k.epoch, replay: true)
        }
        kick()
    }

    /// Moves where each of this device's own chains is kept from (`chainStarts`) on to the newest position it had at least
    /// `SharedGroup.ownChainKeptFor` ago (`chainMarks`), so what it holds opens nothing it posted before then: not for
    /// whoever takes the phone and has a recording of the relay, nor for a member device that asks (it is handed the
    /// chain from no earlier than this). Once the last mark is that old, the start is where the chain is now.
    func trimChainStarts(at i: Int, now: Date = Date()) {
        guard var shared = data.conversations[i].shared, let starts = shared.chainStarts, !starts.isEmpty else {
            if data.conversations[i].shared?.chainMarks != nil, data.conversations[i].shared?.chainStarts?.isEmpty ?? true {
                data.conversations[i].shared?.chainMarks = nil
            }
            return
        }
        let cutoff = now.addingTimeInterval(-SharedGroup.ownChainKeptFor)
        var marksAll = (shared.chainMarks ?? [:]).filter { starts[$0.key] != nil }
        var changed = marksAll != (shared.chainMarks ?? [:])
        for (n, start) in starts {
            guard let current = shared.chains[n] else { continue }
            guard var marks = marksAll[n] else {
                // Saved before marks were kept: everything up to here was posted before now.
                marksAll[n] = [ChainMark(index: current.index, at: now)]
                changed = true
                continue
            }
            let target: UInt32
            if let last = marks.last, last.at <= cutoff.addingTimeInterval(-ChainMark.every) {
                // Everything was posted more than three days and an hour ago: none of it stays openable.
                target = current.index
                marks = []
            } else if let old = marks.last(where: { $0.at <= cutoff }) {
                // The mark used stays: posts after it (within the hour) go once it is old enough for the case above.
                target = min(old.index, current.index)
                marks.removeAll { $0.at < old.at }
            } else {
                continue
            }
            if marksAll[n] != marks {
                marksAll[n] = marks
                changed = true
            }
            guard target > start.index else { continue }
            var chain = start
            while chain.index < target { chain = chain.step().next }
            shared.chainStarts?[n] = chain
        }
        guard changed || shared.chainStarts != starts else { return }
        shared.chainMarks = marksAll.isEmpty ? nil : marksAll
        data.conversations[i].shared = shared
    }

    /// What one of this device's own kept posts said, opened again with the key its chain gave it. Only from where the chain
    /// is kept from (`trimChainStarts`, three days): older ones stay unsaid, though a signed copy may be there with the
    /// message, since what is posted again also reaches members who wiped their phone meanwhile.
    private func ownPayload(of k: KeptPost, at i: Int) -> Payload? {
        guard let shared = data.conversations[i].shared, let start = shared.chainStarts?[String(k.epoch)], k.index >= start.index,
              k.index - start.index <= GroupReader.maxSkip, let epoch = shared.epoch(k.epoch),
              let outer = try? GroupSeal.outer(k.blob, group: data.conversations[i].wireID, epoch: epoch), outer.index == k.index else { return nil }
        var chain = start
        while chain.index < k.index { chain = chain.step().next }
        guard let plain = GroupSeal.inner(outer, messageKey: chain.step().messageKey) else { return nil }
        return try? Payload.fromWire(plain)
    }

    /// Housekeeping for a group's kept posts: ones that are gone with their message or too old are let go, those the
    /// mailbox never gave back are posted again, and a device that was away asks for what it missed.
    private func tendKept(at i: Int) {
        // A group this device has left or been taken out of keeps nothing to post again.
        if data.conversations[i].shared?.gone == true, data.conversations[i].shared?.kept != nil {
            data.conversations[i].shared?.kept = nil
        }
        guard var shared = data.conversations[i].shared, !shared.gone, !shared.joining else { return }
        let now = Date()
        let id = data.conversations[i].id
        let gid = data.conversations[i].wireID
        let before = (shared.kept?.count, shared.outbox.count, shared.catchUpSince, shared.catchUpAsked, shared.refusedAsks)
        if var kept = shared.kept, !kept.isEmpty {
            let messages = Set(data.conversations[i].messages.map(\.id))
            let readable = Set(shared.readable.map(\.number))
            kept.removeAll { k in
                now.timeIntervalSince(k.at) > (k.chat ? KeptPost.keepFor : KeptPost.housekeepingFor)
                    || (k.seen && !k.chat) || !readable.contains(k.epoch) || (k.about.map { !messages.contains($0) } ?? false)
            }
            for j in kept.indices where !kept[j].seen && kept[j].tries < KeptPost.maxTries {
                let k = kept[j]
                guard now.timeIntervalSince(k.lastTry) > KeptPost.gap(k.tries),
                      let read = groupFetchedAt["\(id)|\(k.epoch)"], read > k.lastTry.addingTimeInterval(5),
                      !shared.outbox.contains(where: { $0.keeps == k.id }) else { continue }
                shared.outbox.append(GroupOutgoing(sendID: k.sendID, days: k.days, blob: k.blob, message: nil, wake: false, ephemeral: false,
                                                   epoch: k.epoch, keeps: k.id))
            }
            shared.kept = kept
        }
        var ask: Date?
        if let since = shared.catchUpSince, shared.settings.kind == .group,
           now.timeIntervalSince(shared.catchUpAsked ?? .distantPast) > 3600 {
            shared.catchUpSince = nil
            shared.catchUpAsked = now
            // Only a day or two before this device was away, not the moment: members shouldn't learn when it last read.
            ask = Calendar(identifier: .gregorian).startOfDay(for: since).addingTimeInterval(-86_400)
        } else if shared.settings.kind == .group {
            // Posts held here that their sender won't hand the chain for any more (this account was recovered on a new
            // phone while they were on their way): the members are asked to post what they said since again. From the start
            // of the hour of the first one: little of what this account had read before it was wiped comes back, and
            // members don't learn the moment it stopped reading. Asked again a
            // few times at most, further and further apart (`refusedWaits`).
            let (first, asks) = refusedDue(at: i, now: now)
            shared.refusedAsks = asks
            if let first {
                shared.catchUpAsked = now
                ask = Date(timeIntervalSince1970: (first.timeIntervalSince1970 / 3600).rounded(.down) * 3600)
            }
        }
        // Only written when something changed: any write to `data`, even one that changes nothing, redraws every screen that
        // shows it, and this runs for every group every couple of seconds.
        if before != (shared.kept?.count, shared.outbox.count, shared.catchUpSince, shared.catchUpAsked, shared.refusedAsks) {
            data.conversations[i].shared = shared
        }
        if let since = ask { post(.groupCatchUp(group: gid, since: since), at: i) }
        if !shared.outbox.isEmpty { kick() }
    }

    // MARK: Keeping groups in order

    /// Whether this device has read the group's current mailbox to the end in the last few minutes (since it came back,
    /// for a phone that was away). Until then it acts on nothing on its own (no new epoch, no removal tried again, no
    /// leaving acted on, no version signed again): the settings it holds may be days behind, and what it did on them
    /// would split the group.
    func hasReadThrough(at i: Int) -> Bool {
        let convo = data.conversations[i]
        guard let n = convo.shared?.current?.number, let at = groupFetchedAt["\(convo.id)|\(n)"] else { return false }
        return Date().timeIntervalSince(at) < 600
    }

    /// As the owner: a version someone else signed is signed again, so a member who missed versions can catch up on the
    /// newest (only the owner's may skip numbers). Once per version.
    private func resignIfOwner(at i: Int, me: Data) {
        guard let s = data.conversations[i].shared?.settings, s.owner == me, s.signer != me,
              resignTried[data.conversations[i].id] != s.version else { return }
        resignTried[data.conversations[i].id] = s.version
        publishSettings(s, at: i)
    }

    /// Housekeeping for shared groups: removals that didn't stick are done again, unanswered invites run out, reading
    /// state for epochs no longer read is let go, and this device's picture is posted where members haven't got it.
    func tendGroups() {
        let now = Date()
        tendGroupSecret()
        for i in data.conversations.indices {
            // Before the copy of the group below is taken: this changes it.
            tendKept(at: i)
            guard var shared = data.conversations[i].shared, !shared.gone,
                  let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID) else { continue }
            if let oldest = shared.readable.first?.number, shared.reader.chains.keys.contains(where: { (Int($0.split(separator: "|").first ?? "") ?? 0) < oldest }) {
                shared.reader.drop(before: oldest)
                data.conversations[i].shared = shared
            }
            // Keys of epochs no longer read are erased, with this device's sending chains in them: kept, they would let
            // whoever later took this device open that group's old mail from a copy of the relay's traffic.
            // (Number 0 is a channel's staff mailbox, which is never among the epochs: its chain stays.)
            let stillRead = Set(shared.readable.map(\.number)).union([0])
            if shared.epochs.contains(where: { !stillRead.contains($0.number) })
                || shared.chains.keys.contains(where: { !stillRead.contains(Int($0) ?? -1) }) {
                shared.epochs.removeAll { !stillRead.contains($0.number) }
                shared.chains = shared.chains.filter { stillRead.contains(Int($0.key) ?? -1) }
                data.conversations[i].shared?.epochs = shared.epochs
                data.conversations[i].shared?.chains = shared.chains
            }
            // Where this device's chains began goes with the epochs no longer read; sessions with devices of people no
            // longer in go too, and posts still waiting for a chain are asked for again.
            if let starts = shared.chainStarts, starts.keys.contains(where: { !stillRead.contains(Int($0) ?? -1) }) {
                data.conversations[i].shared?.chainStarts = starts.filter { stillRead.contains(Int($0.key) ?? -1) }
            }
            trimChainStarts(at: i, now: now)
            tendPeers(at: i)
            expireHeldMail(at: i)
            askForHeldChains(at: i)
            tendSettingsAnswers(at: i)
            let readableBoxes = Set(shared.readable.map { $0.sendID.hex })
            if !shared.postedTo.isSubset(of: readableBoxes) {
                shared.postedTo.formIntersection(readableBoxes)
                data.conversations[i].shared?.postedTo = shared.postedTo
            }
            let staff = shared.settings.isAdmin(keys.publicKey) || shared.settings.mods.contains(keys.publicKey)
            if settingsGivenUp[data.conversations[i].id] != nil {
                rollBackIfGivenUp(at: i)
                continue
            }
            // Nothing below that changes the group is done on settings that may be days behind.
            let caughtUp = hasReadThrough(at: i) && shared.settingsFetches?.isEmpty != false
            if caughtUp, !shared.joining { resignIfOwner(at: i, me: keys.publicKey) }
            // A new epoch's key came, but the settings naming it never did (they were lost, or this device couldn't take
            // them): asked for, while the key is under a day old.
            if caughtUp, !shared.joining, shared.pendingSettings == nil,
               shared.candidates.contains(where: { $0.number > shared.settings.epoch && now.timeIntervalSince($0.started) > 300
                   && now.timeIntervalSince($0.started) < 86_400 }) {
                askForSettings(since: shared.settings.version, at: i)
            }
            // Earlier messages for newcomers are always on now. Settings from when an admin could turn them off may still
            // say off (apps before build 24 couldn't check such a version at all): an admin's device turns them back on,
            // and tries again every ten minutes until a version saying so is held.
            if caughtUp, shared.settings.history == false, shared.settings.isAdmin(keys.publicKey), !shared.joining, !data.conversations[i].isOldFormat,
               now.timeIntervalSince(historyRestoreTried[data.conversations[i].id] ?? .distantPast) > 600 {
                historyRestoreTried[data.conversations[i].id] = now
                var next = shared.settings
                next.history = nil
                publishSettings(next, at: i)
                continue
            }
            // An epoch's key opens everything said in it, and is kept for a week after the next one begins. So an admin's
            // device starts a new epoch, with everyone still in, once the current one is old or long and something was
            // said in it. Quiet groups keep theirs. Two admins doing it together settle like two removals.
            if caughtUp, shared.settings.isAdmin(keys.publicKey), shared.chatInEpoch, !shared.joining, let current = shared.current,
               shared.settings.epoch == current.number, shared.wantRemoved.isEmpty, shared.rekeyAfter == nil,
               now.timeIntervalSince(current.started) >= Self.epochMaxAge || (shared.chatsInEpoch ?? 0) >= Self.epochMaxChats,
               now.timeIntervalSince(shared.rotationTried ?? .distantPast) > Self.rotationRetry {
                data.conversations[i].shared?.rotationTried = now
                startEpoch(at: i, without: [])
                continue
            }
            // Members who said they were leaving and are still listed: an admin's device that isn't the owner's takes them
            // out once its turn comes (`leaveStepIn`), and goes on until it sticks like any removal (`wantRemoved`).
            // The owner's device, back from away, notes leaving read before it had caught up here too, and takes them out
            // (staff included, which only it may) once it has.
            if let leaving = shared.leaving {
                let s = shared.settings
                let owner = s.owner == keys.publicKey
                let still = leaving.filter { key, at in
                    now.timeIntervalSince(at) < 7 * 86_400 && s.members.contains {
                        $0.signingKey.hex == key && $0.signingKey != s.owner && (owner || (!s.isAdmin($0.signingKey) && !s.mods.contains($0.signingKey)))
                    }
                }
                let turn = owner ? 0 : Self.leaveStepIn * Double((s.admins.firstIndex(of: keys.publicKey) ?? s.admins.count) + 1)
                var waiting = still
                if s.isAdmin(keys.publicKey), !shared.joining, caughtUp {
                    for (key, at) in still where now.timeIntervalSince(at) >= turn {
                        if shared.wantRemoved[key] == nil { shared.wantRemoved[key] = now }
                        waiting[key] = nil
                    }
                }
                shared.leaving = waiting.isEmpty ? nil : waiting
                if shared.leaving != leaving { data.conversations[i].shared?.leaving = shared.leaving }
            }
            // Taken out by this device, but a competing change won and they're back in: done again. Watched for a while
            // after it seemed to work, since the competing change can arrive later.
            let settled = shared.wantRemoved.filter { key, at in
                !shared.settings.members.contains { $0.signingKey.hex == key } && now.timeIntervalSince(at) > 600
            }
            for key in settled.keys { shared.wantRemoved[key] = nil }
            // Everyone still to go that this device's role lets it take out goes in one new epoch.
            func mayGo(_ key: Data) -> Bool {
                let s = shared.settings
                return s.isAdmin(key) ? s.owner == keys.publicKey : !s.mods.contains(key) || s.isAdmin(keys.publicKey)
            }
            // Removals this device can no longer make (it lost its role, or they were made staff it may not take out) are
            // let go: left, they would hold up every new epoch, which waits for `wantRemoved` to be empty.
            for (key, _) in shared.wantRemoved {
                guard let card = shared.settings.members.first(where: { $0.signingKey.hex == key }) else { continue }
                if !staff || !mayGo(card.signingKey) { shared.wantRemoved[key] = nil }
            }
            if data.conversations[i].shared?.wantRemoved != shared.wantRemoved { data.conversations[i].shared?.wantRemoved = shared.wantRemoved }
            let id = data.conversations[i].id
            let tries = groupRetries[id] ?? 0
            // Backs off to every ten minutes, and keeps going until the removal sticks.
            let targets = shared.settings.members.map(\.signingKey).filter { shared.wantRemoved[$0.hex] != nil && mayGo($0) }
            if staff, caughtUp, !targets.isEmpty,
               now.timeIntervalSince(lastGroupRetry[id] ?? .distantPast) > min(600, 5 * pow(2, Double(min(tries, 10)))) {
                lastGroupRetry[id] = now
                groupRetries[id] = tries + 1
                startEpoch(at: i, without: Set(targets))
                continue
            }
            if shared.wantRemoved.isEmpty { groupRetries[id] = nil }
            // A follower taken out whose new key didn't get made (settings it couldn't make yet, say): tried again until it is.
            if staff, caughtUp, let after = shared.rekeyAfter {
                if shared.settings.epoch > after {
                    data.conversations[i].shared?.rekeyAfter = nil
                    data.conversations[i].shared?.rekeyDue = nil
                } else if let due = shared.rekeyDue {
                    // Followers who left: one new epoch for all of them once the window is over.
                    if now >= due {
                        data.conversations[i].shared?.rekeyDue = nil
                        data.conversations[i].shared?.rekeyTried = now
                        startEpoch(at: i, without: [])
                    }
                } else if now.timeIntervalSince(shared.rekeyTried ?? .distantPast) > Self.rekeyRetry {
                    data.conversations[i].shared?.rekeyTried = now
                    startEpoch(at: i, without: [])
                }
            }
            // People who followed through the channel's code while its hourly limit was reached are let in as room comes. (Once
            // this phone has read the channel: letting them in can start a new epoch.)
            if staff, caughtUp, shared.settings.kind == .channel, let waiting = shared.joinWaiting, !waiting.isEmpty {
                admitFromCode([], at: i)
            }
            // Asks to join the staff that nobody answered run out, like invites.
            if let asks = shared.staffInvited, asks.contains(where: { now.timeIntervalSince($0.value) > Self.inviteLife }) {
                data.conversations[i].shared?.staffInvited = asks.filter { now.timeIntervalSince($0.value) <= Self.inviteLife }
            }
            // The owner's phone puts the follower roster in the staff mailbox again every few days (the relay keeps mail a
            // week) and whenever the admins change.
            if shared.settings.kind == .channel, shared.settings.owner == keys.publicKey, shared.roster != nil,
               now.timeIntervalSince1970 - Double(shared.rosterEpoch ?? 0) > 3 * 86_400
                || shared.rosterStaff != shared.settings.members.filter({ shared.settings.isAdmin($0.signingKey) }).map(\.signingKey).sorted(by: { $0.hex < $1.hex }) {
                publishRoster(at: i)
            }
            // Settings name a key this device never got: ask for it again, on the key it has, every ten minutes.
            if let pending = shared.pendingSettings, pending.isMember(keys.publicKey), pending.epoch > (shared.current?.number ?? 0),
               now.timeIntervalSince(shared.keyAskedAt ?? .distantPast) > 600, !shared.joining {
                data.conversations[i].shared?.keyAskedAt = now
                post(.groupKeyWanted(group: data.conversations[i].wireID, epoch: pending.epoch), at: i)
            }
            // A new key never came: the admin who invited this account is asked too, over the 1:1 chat with them
            // (post-quantum, and still there after the group's old mailbox has gone).
            if shared.settings.kind == .group, shared.missedKey, !shared.joining {
                askInviterForKey(at: i)
            }
            // Taking an invite back starts a new epoch too, so a phone back from days away reads the group first.
            if caughtUp {
                for (fp, at) in shared.invited where now.timeIntervalSince(at) > Self.inviteLife {
                    cancelInvite(fp, in: data.conversations[i].id)
                }
            }
            // Once in, and in each new epoch while the group is small, this device posts its card with its picture, so
            // members (and newcomers) can show it. In a big group only when the picture changes.
            if !shared.joining, let current = shared.current?.number, shared.cardPostedEpoch != current,
               let card = myCard(data.conversations[i].persona, group: data.conversations[i].wireID), card.avatar != nil,
               shared.cardPostedEpoch == nil || shared.settings.members.count <= 300 {
                data.conversations[i].shared?.cardPostedEpoch = current
                post(.memberCard(card), at: i)
            }
        }
    }
}

extension Payload {
    /// Worth waking a locked phone for.
    var wakes: Bool {
        switch self {
        case .message, .groupSettings, .groupSettingsRef, .groupRekey: true
        default: false
        }
    }

    var isLeaving: Bool {
        if case .left = self { return true }
        return false
    }

    /// An invite to a group: worth waking a locked phone for, so it's taken up at once.
    var isInvite: Bool {
        switch self {
        case .groupInvite, .groupInviteRef: true
        default: false
        }
    }

    /// The group's settings and the hand-out of a new epoch's key: posted under the epoch's outer layer only, signed by the
    /// poster, never on a chain. Everyone in the epoch reads them at once, including a newcomer who has no chains yet (it
    /// learns from them that it's in) and someone just removed (it learns it was). Neither says anything anyone wrote, the
    /// settings are signed by whoever made them, and each copy of a new key is sealed to its reader inside.
    ///
    /// The same goes for leaving and for the owner deleting the group: the device that posts them lets the group go at once,
    /// so nobody could ask it for a chain to read them by.
    ///
    /// And for asking for versions of the settings a member missed, and the answer: the one asking may be on settings that
    /// don't list whoever answers yet, and holds none of their chains.
    ///
    /// The cost (see "Known trade-off" in docs/groups-design.md, section 21): those copies are sealed to keys a member keeps
    /// while it is in the group, so whoever records the relay and later takes a member's keys can work out every epoch key
    /// since, and with them who posted when and the settings. Never what anyone wrote: that stays on the chains.
    var goesWithoutChain: Bool {
        switch self {
        case .groupSettings, .groupSettingsRef, .groupRekey, .left, .chatDeleted, .groupSettingsWanted, .groupSettingsChain: true
        default: false
        }
    }

    /// Something people said (not the group's own housekeeping): a newcomer shouldn't be able to read it. A pin and an
    /// answer to a poll count too: they say something about a message, and are posted again for a member who was away.
    var isChat: Bool {
        switch self {
        case .groupSettings, .groupSettingsRef, .groupRekey, .groupLinks, .groupRoster, .groupKeyWanted, .groupCatchUp, .friendAsk, .membersAdded,
             .typing, .memberCard, .groupDirect, .groupChainWanted, .groupChainKeys, .groupSettingsWanted, .groupSettingsChain: false
        default: true
        }
    }
}
