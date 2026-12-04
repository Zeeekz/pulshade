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

// Big group settings on the blob store: uploading, fetching, rolling back.

// MARK: - Big group settings on the blob store

/// Settings too big to travel inline (`SettingsRef.inlineLimit`) go up to the relay's blob store once, sealed, and the
/// mailbox post, invite or admission names that copy. A post or invite waits until the copy is there; the reader fetches
/// it, checks its size and hash, and then takes the settings exactly as if they had come inline, in the order the posts
/// came. See docs/groups-design.md, section 24.
extension AppModel {
    /// The copy of these settings to name: one already up (or going up) with enough life left, or a new one, which starts
    /// uploading. Whether it is up yet, too. Nil if the settings are too big even for this.
    func settingsBlob(_ settings: GroupSettings, in shared: inout SharedGroup) -> (SettingsRef, Bool)? {
        guard let plain = SettingsRef.encode(settings), plain.count <= SettingsRef.maxSize else { return nil }
        let hash = Data(SHA256.hash(data: plain))
        var uploads = shared.settingsUploads ?? []
        if let u = uploads.last(where: { $0.ref.sha256 == hash && $0.ref.expires.timeIntervalSince(RelayClock.now) > SettingsRef.reuseLeft }) {
            return (u.ref, u.done)
        }
        guard let u = SettingsRef.prepare(plain, settings: settings) else { return nil }
        uploads.append(u)
        shared.settingsUploads = Self.trimmedUploads(uploads)
        return (u.ref, false)
    }

    /// Uploads still going, and the newest few done that haven't run out.
    fileprivate static func trimmedUploads(_ uploads: [SettingsUpload]) -> [SettingsUpload] {
        let now = RelayClock.now
        var list = uploads.filter { !$0.done || $0.ref.expires > now }
        let done = list.filter(\.done)
        if done.count > SettingsUpload.kept {
            let old = Set(done.prefix(done.count - SettingsUpload.kept).map(\.ref.id))
            list.removeAll { old.contains($0.ref.id) }
        }
        return list
    }

    func settingsUpload(_ id: String, convo: UUID) -> SettingsUpload? {
        index(of: convo).flatMap { data.conversations[$0].shared?.settingsUploads?.first { $0.ref.id == id } }
    }

    func settingsUpload(_ id: String, group: UUID, persona: UUID?) -> SettingsUpload? {
        groupIndex(group, persona: persona).flatMap { data.conversations[$0].shared?.settingsUploads?.first { $0.ref.id == id } }
    }

    /// The next post of a group's outbox that may go: one waiting for its settings upload doesn't, and nor do settings
    /// after it, so versions reach the mailbox in the order they were made. Everything else goes as before.
    /// The next post in a group's outbox that may go now. Posts to a mailbox in `stuck` (it refused one this time), or one
    /// that said it was full a short while ago (`groupBoxFull`), wait, and so does everything after them to the same
    /// mailbox; settings never go before earlier settings that wait.
    func nextGroupPost(at i: Int, skipping stuck: Set<Data> = []) -> GroupOutgoing? {
        guard let shared = data.conversations[i].shared else { return nil }
        let uploads = shared.settingsUploads ?? []
        // A post naming an upload no longer listed (given up) never goes.
        let orphans = Set(shared.outbox.filter { post in post.waits.map { w in !uploads.contains { $0.ref.id == w } } ?? false }.map(\.id))
        if !orphans.isEmpty { data.conversations[i].shared?.outbox.removeAll { orphans.contains($0.id) } }
        let now = Date()
        groupBoxFull = groupBoxFull.filter { $0.value > now }
        var held = false
        for post in shared.outbox where !orphans.contains(post.id) {
            if let w = post.waits, uploads.first(where: { $0.ref.id == w })?.done != true {
                held = true
                continue
            }
            if stuck.contains(post.sendID) || groupBoxFull[post.sendID] != nil {
                if post.settings == true { held = true }
                continue
            }
            if held, post.settings == true { continue }
            return post
        }
        return nil
    }

    /// Uploads, mailbox fetches and invite fetches of big settings that are due.
    func tendSettingsTransfers() {
        tendSettingsUploads()
        for id in data.conversations.filter({ $0.shared?.settingsFetches?.isEmpty == false }).map(\.id) { drainSettingsFetches(id) }
        tendInviteFetches()
    }

    /// Starts the settings uploads that are due, two at a time.
    func tendSettingsUploads() {
        let now = Date()
        for convo in data.conversations {
            for u in convo.shared?.settingsUploads ?? [] where !u.done && !settingsUploading.contains(u.ref.id) && (u.next ?? .distantPast) <= now {
                guard settingsUploading.count < 2 else { return }
                #if DEBUG
                if failsSettingsUploadsForTests, let i = index(of: convo.id), let k = data.conversations[i].shared?.settingsUploads?.firstIndex(where: { $0.ref.id == u.ref.id }) {
                    data.conversations[i].shared?.settingsUploads?[k].plain = nil
                    settingsUploadEnded(u.ref.id, convo: convo.id, ok: false)
                    continue
                }
                #endif
                guard let prepared = u.prepared else {
                    settingsUploadEnded(u.ref.id, convo: convo.id, ok: false)
                    continue
                }
                guard let relay = blobClient() else { return }
                let id = u.ref.id, convoID = convo.id
                settingsUploading.insert(id)
                Task { [weak self] in
                    defer { RelayClient.retire(lane: relay.lane) }
                    let ok = (try? await BlobTransfer.upload(prepared, to: relay) { _ in }) != nil
                    self?.settingsUploadEnded(id, convo: convoID, ok: ok)
                }
            }
        }
    }

    private func settingsUploadEnded(_ id: String, convo: UUID, ok: Bool) {
        settingsUploading.remove(id)
        guard let i = index(of: convo), var uploads = data.conversations[i].shared?.settingsUploads,
              let k = uploads.firstIndex(where: { $0.ref.id == id }) else { return }
        if ok {
            uploads[k].done = true
            uploads[k].plain = nil
            uploads[k].next = nil
            data.conversations[i].shared?.settingsUploads = Self.trimmedUploads(uploads)
            // Posts naming it go now, and so do invites.
            if let outbox = data.conversations[i].shared?.outbox {
                data.conversations[i].shared?.outbox = outbox.map { post in
                    var post = post
                    if post.waits == id { post.waits = nil }
                    return post
                }
            }
            for c in data.contacts.indices where data.contacts[c].devices.contains(where: { $0.pending.contains { Self.names(id, $0.payload) } }) {
                sendPending(contact: c)
            }
            kick()
        } else {
            uploads[k].tries += 1
            if uploads[k].tries >= SettingsUpload.maxTries || uploads[k].plain == nil
                || uploads[k].ref.expires.timeIntervalSince(RelayClock.now) < SettingsRef.reuseLeft {
                let failed = uploads.remove(at: k)
                data.conversations[i].shared?.settingsUploads = uploads
                gaveUpSettingsUpload(failed, at: i)
            } else {
                uploads[k].next = Date().addingTimeInterval(SettingsUpload.gap(uploads[k].tries))
                data.conversations[i].shared?.settingsUploads = uploads
            }
        }
        save()
    }

    private static func names(_ id: String, _ payload: Payload) -> Bool {
        if case let .groupInviteRef(ref) = payload { return ref.settings.id == id }
        return false
    }

    /// An upload that couldn't be done: posts naming it go inline instead when the settings fit one envelope, and are
    /// dropped otherwise (the next change, or the owner's device signing one again, brings members up to date); invites
    /// naming it are dropped, and can be sent again.
    private func gaveUpSettingsUpload(_ failed: SettingsUpload, at i: Int) {
        let id = failed.ref.id
        for c in data.contacts.indices {
            for d in data.contacts[c].devices.indices { data.contacts[c].devices[d].pending.removeAll { Self.names(id, $0.payload) } }
        }
        guard let shared = data.conversations[i].shared else { return }
        let inline = failed.plain.flatMap { try? JSONDecoder.pulshade.decode(GroupSettings.self, from: $0) }
            .flatMap { try? Payload.groupSettings($0).wire(framed: false) }
            .flatMap { GroupSeal.fits(payload: $0.count) ? $0 : nil }
        let keys = memberKeys(data.conversations[i].persona, group: data.conversations[i].wireID)
        var outbox: [GroupOutgoing] = []
        var dropped = false
        for var post in shared.outbox {
            guard post.waits == id else { outbox.append(post); continue }
            if let inline, let keys, let tag = shared.myTag, let epoch = post.epoch.flatMap({ shared.epoch($0) }),
               let blob = try? GroupSeal.sealDirect(inline, group: data.conversations[i].wireID, epoch: epoch, keys: keys, device: tag) {
                post.blob = blob
                post.waits = nil
                outbox.append(post)
            } else {
                dropped = true
            }
        }
        data.conversations[i].shared?.outbox = outbox
        // Nobody will read the settings this device moved to: if they are still the ones held, it goes back to the version
        // before (and its epoch), rather than read and post where nobody else is. A removal in them is tried again from
        // there (`wantRemoved`).
        // (Checked while tending, not here: this can run while the change that made them is still being put in place.)
        if dropped { settingsGivenUp[data.conversations[i].id] = failed.ref }
        kick()
    }

    /// A settings post given up (`gaveUpSettingsUpload`) whose settings are still the ones held: back to the version before.
    func rollBackIfGivenUp(at i: Int) {
        let id = data.conversations[i].id
        guard let ref = settingsGivenUp.removeValue(forKey: id), let held = data.conversations[i].shared?.settings,
              held.version == ref.version, SettingsRef.encode(held).map({ Data(SHA256.hash(data: $0)) }) == ref.sha256 else { return }
        rollBackSettings(at: i)
    }

    /// Goes back to the version before the one held (which never reached anyone), and to its epoch: the later epoch's key,
    /// this device's chain in it and what it read there go, and what people said in it here is posted again in the epoch
    /// before, if nobody new reads it there (`repostLost`).
    private func rollBackSettings(at i: Int) {
        guard var shared = data.conversations[i].shared, !shared.gone, let before = shared.previous,
              before.version == shared.settings.version - 1 else { return }
        let dropped = shared.settings
        let gid = data.conversations[i].wireID
        let older = shared.kept(before.version - 1)
        var lost: [LostGroupPost] = []
        for e in shared.epochs where e.number > before.epoch {
            lost += Self.takeLostPosts(from: e, group: gid, in: &shared)
            let n = String(e.number)
            shared.chains[n] = nil
            shared.chainStarts?[n] = nil
            shared.chainMarks?[n] = nil
            shared.cursors[n] = nil
            shared.reader.forget(epoch: e.number)
        }
        shared.outbox.removeAll { ($0.epoch ?? 0) > before.epoch }
        shared.epochs.removeAll { $0.number > before.epoch }
        shared.settings = before
        shared.previous = older
        let earlier = (shared.earlier ?? []).filter { $0.version < before.version }
        shared.earlier = earlier.isEmpty ? nil : earlier
        data.conversations[i].shared = shared
        applySharedSettings(at: i)
        repostLost(lost, at: i, writtenFor: dropped)
        save()
    }

    /// A settings reference (or, behind one, settings that came inline) read from a group's mailbox, queued to be taken in
    /// order. Only one that could be taken is fetched: for this group, valid, not older than the settings held (unless it
    /// may be a second move of a place this device saw moved), not the settings already held, and within what one group
    /// and one poster may have waiting.
    func queueSettingsFetch(_ ref: SettingsRef?, inline: GroupSettings? = nil, signer: Data, moved: Bool = false, at i: Int) {
        guard let shared = data.conversations[i].shared, !shared.gone else { return }
        let id = data.conversations[i].id
        let held = shared.settings
        var queue = shared.settingsFetches ?? []
        if let ref {
            guard ref.isValid, ref.group == data.conversations[i].wireID, !queue.contains(where: { $0.ref?.id == ref.id }),
                  shared.disputed?.contains(signer) != true else { return }
            if moved || ref.version < held.version {
                guard shared.renewals?.contains(where: { $0.old == signer && $0.version == ref.version }) == true else { return }
            } else {
                // Only a version that could follow: the next one from a member, a later one from the owner (who may skip),
                // or one competing with the version held.
                guard held.isMember(signer) || shared.previous?.isMember(signer) == true else { return }
                guard ref.version == held.version + 1 || signer == held.owner || ref.version == held.version else { return }
                if ref.version == held.version {
                    guard shared.previous != nil, SettingsRef.encode(held).map({ Data(SHA256.hash(data: $0)) }) != ref.sha256 else { return }
                }
            }
            // One fetch per copy, and per poster and version: posting the same thing (or another copy of it) again costs
            // members nothing more.
            var seen = settingsFetchSeen[id] ?? []
            let mark = signer.hex + "|" + String(ref.version)
            guard !seen.contains(ref.id), !seen.contains(mark) else { return }
            if seen.count > 512 { seen.removeAll() }
            seen.formUnion([ref.id, mark])
            settingsFetchSeen[id] = seen
        } else if let next = inline {
            // Settings that can be taken now are taken now; only one that has to wait for what is being fetched waits,
            // and only if it is genuinely signed.
            if queue.isEmpty || held.accepts(next) || held.acceptsJump(next) || next.version <= held.version {
                adoptSettings(next, at: i)
                return
            }
            guard next.signatureIsValid else { return }
        } else {
            return
        }
        // Within what one poster may have waiting, and what a group may. The owner's and admins' never make way: when the
        // queue is full, the newest waiting from whoever has most waiting does (never the one being fetched).
        guard queue.filter({ $0.signer == signer }).count < SettingsFetch.maxPerSigner else { return }
        if queue.count >= SettingsFetch.maxQueued {
            guard held.isAdmin(signer) else { return }
            let counts = Dictionary(grouping: queue.dropFirst().filter { !held.isAdmin($0.signer) }, by: \.signer).mapValues(\.count)
            guard let most = counts.max(by: { $0.value < $1.value })?.key,
                  let drop = queue.indices.dropFirst().last(where: { queue[$0].signer == most }) else { return }
            queue.remove(at: drop)
        }
        queue.append(SettingsFetch(ref: ref, inline: inline, signer: signer, moved: moved))
        data.conversations[i].shared?.settingsFetches = queue
        drainSettingsFetches(id)
    }

    /// Takes a group's queued settings in order: inline ones at once, references once fetched (one at a time).
    private func drainSettingsFetches(_ id: UUID) {
        while !settingsFetching.contains(id), let i = index(of: id), let shared = data.conversations[i].shared,
              let head = shared.settingsFetches?.first {
            guard !shared.gone else {
                data.conversations[i].shared?.settingsFetches = nil
                return
            }
            guard let ref = head.ref else {
                data.conversations[i].shared?.settingsFetches?.removeFirst()
                if let s = head.inline { adoptSettings(s, at: i) }
                continue
            }
            if ref.expires < RelayClock.now {
                data.conversations[i].shared?.settingsFetches?.removeFirst()
                continue
            }
            if let next = head.next, next > Date() { return }
            guard let relay = blobClient() else { return }
            settingsFetching.insert(id)
            Task { [weak self] in
                defer { RelayClient.retire(lane: relay.lane) }
                let (plain, gone) = await Self.fetchSettings(ref, from: relay)
                self?.settingsFetchEnded(id, ref: ref, plain: plain, gone: gone)
            }
            return
        }
    }

    /// Fetches a settings copy; `gone` when the relay no longer has it or it isn't what was named (never worth trying again).
    nonisolated static func fetchSettings(_ ref: SettingsRef, from relay: RelayClient) async -> (Data?, Bool) {
        guard ref.isValid else { return (nil, true) }
        do { return (try await BlobTransfer.download(ref.attachment, from: relay) { _ in }, false) }
        catch BlobError.gone { return (nil, true) }
        catch BlobError.damaged { return (nil, true) }
        catch { return (nil, false) }
    }

    private func settingsFetchEnded(_ id: UUID, ref: SettingsRef, plain: Data?, gone: Bool) {
        settingsFetching.remove(id)
        guard let i = index(of: id), var queue = data.conversations[i].shared?.settingsFetches, let head = queue.first,
              head.ref?.id == ref.id else { drainSettingsFetches(id); return }
        if let plain {
            queue.removeFirst()
            data.conversations[i].shared?.settingsFetches = queue
            // Checked from here on exactly as settings that came inline: signed by whoever posted them, and a change their
            // signer may make.
            if let s = ref.settings(from: plain), s.signer == head.signer {
                if head.moved { checkMovedPlace(s, at: i) } else { adoptSettings(s, at: i) }
            }
        } else if gone || head.tries + 1 >= SettingsFetch.maxTries {
            // Gone for good: the group carries on. A newer version this device will now never read may have moved the
            // group to a new epoch, so the key is asked for as when one never came (`missedKey`: the admin who invited
            // this account answers with the settings and key over their chat), and the versions from the others.
            queue.removeFirst()
            data.conversations[i].shared?.settingsFetches = queue
            if !head.moved, let held = data.conversations[i].shared?.settings, ref.version > held.version {
                data.conversations[i].shared?.missedKey = true
                askForSettings(since: held.version, at: i)
            }
        } else {
            queue[0].tries += 1
            queue[0].next = Date().addingTimeInterval(SettingsFetch.gap(queue[0].tries))
            data.conversations[i].shared?.settingsFetches = queue
        }
        save()
        drainSettingsFetches(id)
    }

    /// An invite over a one-to-one chat whose settings are on the blob store: kept, fetched, and then taken as any invite.
    func queueInviteFetch(_ ref: GroupInviteRef, from sender: Contact) {
        let fp = sender.fingerprint
        guard ref.settings.isValid, !data.blocked.contains(fp), !data.inviteFetches.contains(where: { $0.invite.settings.id == ref.settings.id }),
              data.inviteFetches.count < InviteFetch.maxQueued,
              data.inviteFetches.filter({ $0.from == fp && $0.persona == sender.persona }).count < InviteFetch.maxPerSender else { return }
        data.inviteFetches.append(InviteFetch(invite: ref, from: fp, persona: sender.persona))
        save()
        tendInviteFetches()
    }

    /// Fetches the invites' settings that are due, two at a time. One older than an invite counts (three days), or whose
    /// copy has run out, is let go.
    func tendInviteFetches() {
        let now = Date()
        // Written only when something is let go: any write to `data`, even one that changes nothing, redraws every screen.
        let stale: (InviteFetch) -> Bool = { $0.invite.settings.expires < RelayClock.now || now.timeIntervalSince($0.at) > 3 * 86_400 }
        if data.inviteFetches.contains(where: stale) {
            data.inviteFetches.removeAll(where: stale)
            save()
        }
        for f in data.inviteFetches where !inviteFetching.contains(f.invite.settings.id) && (f.next ?? .distantPast) <= now {
            guard inviteFetching.count < 2, let relay = blobClient() else { return }
            let ref = f.invite.settings
            inviteFetching.insert(ref.id)
            Task { [weak self] in
                defer { RelayClient.retire(lane: relay.lane) }
                let (plain, gone) = await Self.fetchSettings(ref, from: relay)
                self?.inviteFetchEnded(ref.id, plain: plain, gone: gone)
            }
        }
    }

    private func inviteFetchEnded(_ id: String, plain: Data?, gone: Bool) {
        inviteFetching.remove(id)
        guard let k = data.inviteFetches.firstIndex(where: { $0.invite.settings.id == id }) else { return }
        let f = data.inviteFetches[k]
        if let plain {
            data.inviteFetches.remove(at: k)
            if let s = f.invite.settings.settings(from: plain), !data.blocked.contains(f.from), let sender = contact(f.from, in: f.persona) {
                acceptGroupInvite(f.invite.invite(s), from: sender)
            }
        } else if gone || f.tries + 1 >= SettingsFetch.maxTries {
            data.inviteFetches.remove(at: k)
        } else {
            data.inviteFetches[k].tries += 1
            data.inviteFetches[k].next = Date().addingTimeInterval(SettingsFetch.gap(data.inviteFetches[k].tries))
        }
        save()
        tendInviteFetches()
    }
}
