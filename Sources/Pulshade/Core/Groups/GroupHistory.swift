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

// A channel's or group's earlier posts, signed by their authors, handed to a newcomer.

extension AppModel {
    // MARK: A channel's or group's earlier posts, for a newcomer

    /// Keeps a group post as its author signed it with the message it became (`Message.signedPost`), or the author's signed
    /// pointer to its photo, voice note or video with the message it is for (`signedMedia`), so it can be handed to a
    /// newcomer as it was said. Only posts that may be handed on (not disappearing, not marked not to be forwarded), small
    /// enough, by the message's own sender, and only on the newest posts (`ChannelHistory.maxPosts`): older ones let theirs go.
    func keepSigned(_ signed: SignedGroupPost, of payload: Payload, from author: String, at i: Int) {
        guard data.conversations.indices.contains(i), data.conversations[i].shared != nil,
              signed.inner.count <= SignedGroupPost.maxInner else { return }
        let id: UUID
        let isMedia: Bool
        switch payload {
        case let .message(wire):
            guard wire.expiresIn == nil, wire.noForward != true else { return }
            (id, isMedia) = (wire.id, false)
        case let .clipBlob(clipID, _):
            (id, isMedia) = (clipID, true)
        default:
            return
        }
        // Nothing kept while the group doesn't hand earlier posts on: turning it on again hands on only what was said after.
        guard data.conversations[i].shared?.settings.showsHistory == true,
              let m = data.conversations[i].messages.lastIndex(where: { $0.id == id }) else { return }
        let message = data.conversations[i].messages[m]
        guard message.sender == author, !message.isSystem, message.expiresAt == nil, message.noForward != true else { return }
        // Only the first copy: the one the message here was made from. A later post under the same id (a copy posted
        // again, or other words its author slipped in under it) doesn't replace what newcomers would be shown.
        if isMedia {
            // Only with the post it is for, and only from the same key.
            guard message.signedMedia == nil, let post = message.signedPost, post.sender == signed.sender else { return }
            data.conversations[i].messages[m].signedMedia = signed
        } else {
            guard message.signedPost == nil else { return }
            data.conversations[i].messages[m].signedPost = signed
        }
        let messages = data.conversations[i].messages
        let holding = messages.indices.filter { messages[$0].signedPost != nil || messages[$0].signedMedia != nil }
        for j in holding.dropLast(ChannelHistory.maxPosts) {
            data.conversations[i].messages[j].signedPost = nil
            data.conversations[i].messages[j].signedMedia = nil
        }
    }

    /// Whether every device of a contact takes earlier posts as their authors signed them.
    func readsSignedHistory(_ contact: Contact) -> Bool {
        !contact.devices.isEmpty && contact.devices.allSatisfy { $0.readsSignedHistory == true }
    }

    /// Hands someone this device just let in the newest posts (`ChannelHistory.maxPosts`) of a channel (the staff's) or a
    /// group (any member's who is still in it), over their 1:1 chat, each as its author signed it in the mailbox
    /// (`SignedHistoryPost`). Only posts kept that way go (none from before build 24), only to an app that checks them, and
    /// only while the settings allow it. Big photos and voice notes, and videos, follow from the relay, named by their
    /// author's signed pointer. Done a post at a time, letting the screen draw in between.
    func sendChannelHistory(to follower: Contact, at i: Int) {
        let id = data.conversations[i].id
        Task { @MainActor [weak self] in await self?.sendChannelHistory(to: follower, id: id) }
    }

    func sendChannelHistory(to follower: Contact, id: Conversation.ID) async {
        guard let i = index(of: id) else { return }
        let convo = data.conversations[i]
        let kind = convo.shared?.settings.kind
        guard let shared = convo.shared, kind == .channel || kind == .group, !shared.gone, !follower.isSelf,
              shared.settings.showsHistory, readsSignedHistory(follower),
              let keys = memberKeys(convo.persona, group: convo.wireID), shared.settings.isAdmin(keys.publicKey) else { return }
        let gid = convo.wireID
        let now = Date()
        // Only posts kept as their authors signed them, by someone still in it under that key (in a channel, the staff).
        // Never a disappearing message (it was said for the people there at the time) or one its author marked not to be
        // passed on.
        let earlier = convo.messages.filter { m in
            guard !m.isSystem, m.mediaDropped != true, m.expiresAt == nil, m.noForward != true, let signed = m.signedPost else { return false }
            let author = m.isMine ? keys.publicKey : shared.settings.members.first { $0.fingerprint == m.sender }?.signingKey
            return author == signed.sender && (kind == .group ? shared.settings.isMember(signed.sender) : shared.settings.isAdmin(signed.sender))
        }.suffix(ChannelHistory.maxPosts)
        guard !earlier.isEmpty else { return }
        let hour = (historyWithMedia[convo.id] ?? []).filter { now.timeIntervalSince($0) < 3600 }
        let withMedia = hour.count < ChannelHistory.withMediaPerHour
        historyWithMedia[convo.id] = withMedia ? hour + [now] : hour
        var posts: [(id: UUID, item: SignedHistoryPost)] = []
        var media: [(bytes: Data, id: UUID, kind: Attachment.Kind)] = []
        for m in earlier {
            await Task.yield()
            guard let signed = m.signedPost else { continue }
            guard withMedia else {
                // Words and small previews only.
                if signed.inner.count <= ChannelHistory.wordsOnlyBytes { posts.append((m.id, SignedHistoryPost(post: signed))) }
                continue
            }
            var item = SignedHistoryPost(post: signed)
            // The media that followed on its own goes again only if it is still what the author's pointer names.
            if let pointer = m.signedMedia, pointer.sender == signed.sender, let plain = GroupSeal.open(pointer, group: gid),
               case let .clipBlob(clipID, a)? = try? Payload.fromWire(plain), clipID == m.id {
                let bytes: Data? = switch a.kind {
                case .video: videoData(for: m)
                case .photo: imageData(for: m)
                case .voice: voiceAudio(for: m)
                case .file: nil
                }
                if let bytes, !bytes.isEmpty, Data(SHA256.hash(data: bytes)) == a.sha256 {
                    item.media = pointer
                    media.append((bytes, m.id, a.kind))
                }
            }
            posts.append((m.id, item))
        }
        var batch: [SignedHistoryPost] = []
        var sent: Set<UUID> = []
        var bytes = 0
        func flush() {
            guard !batch.isEmpty else { return }
            enqueue(.groupHistory(group: gid, posts: batch), to: follower)
            batch = []
            bytes = 0
        }
        for (postID, post) in posts {
            await Task.yield()
            let size = (try? JSONEncoder.pulshade.encode(post).count) ?? Int.max
            guard size <= ChannelHistory.bytesPerMessage else { continue }
            if batch.count >= ChannelHistory.perMessage || bytes + size > ChannelHistory.bytesPerMessage { flush() }
            batch.append(post)
            sent.insert(postID)
            bytes += size
        }
        flush()
        for item in media where sent.contains(item.id) {
            deliverClip(item.bytes, id: item.id, to: follower, known: nil, kind: item.kind)
        }
    }

    /// Earlier posts of a group or channel, from the admin this account came in through: each checked against the key of
    /// the author it names, who must be in it (in a channel, staff), and put in its place, quietly, if it isn't here
    /// already. Anything that doesn't check is dropped, so the admin can leave posts out but not change or make one up.
    func takeGroupHistory(_ group: UUID, posts: [SignedHistoryPost], from sender: Contact) {
        // Only once, just after joining, from an inviter who is still an admin, while the settings allow it, and only posts
        // from before this account came in (so a copy of a post made since can't get in ahead of the real one).
        guard let i = groupIndex(group, persona: sender.persona), let shared = data.conversations[i].shared,
              shared.settings.kind == .channel || shared.settings.kind == .group, !shared.gone, shared.ownerAccount == sender.fingerprint,
              shared.settings.showsHistory, var window = shared.historyWindow, Date().timeIntervalSince(window.opened) < ChannelHistory.window,
              shared.settings.isAdmin(window.inviter), window.taken < ChannelHistory.maxPosts else { return }
        let gid = data.conversations[i].wireID
        let persona = data.conversations[i].persona
        let kind = shared.settings.kind
        // Each checked and opened first, so a quote is kept when what it quotes comes in the same hand-over.
        var opened: [(wire: WireMessage, item: SignedHistoryPost)] = []
        for item in posts.prefix(ChannelHistory.perMessage) {
            let author = item.post.sender
            let mayPost = kind == .group ? shared.settings.isMember(author) : shared.settings.isAdmin(author)
            guard mayPost, item.post.epoch <= shared.settings.epoch, let plain = GroupSeal.open(item.post, group: gid),
                  case let .message(wire)? = try? Payload.fromWire(plain), wire.conversation == gid, wire.kind == kind,
                  wire.expiresIn == nil, wire.noForward != true, RelayClock.local(wire.date) < window.opened else { continue }
            opened.append((wire, item))
        }
        let handed = Set(opened.map(\.wire.id))
        for (signedWire, item) in opened {
            guard window.taken < ChannelHistory.maxPosts, let author = contact(Identity.fingerprint(of: item.post.sender), in: persona),
                  !data.conversations[i].messages.contains(where: { $0.id == signedWire.id }) else { continue }
            var wire = signedWire
            // A quote carries the quoted words and picture only when the quoted post is here too: otherwise it could pass on
            // words of someone no longer here, or of a post that's gone.
            if let quoted = wire.reply, !handed.contains(quoted.id), !data.conversations[i].messages.contains(where: { $0.id == quoted.id }) {
                wire.reply?.snippet = ""
                wire.reply?.picture = nil
            }
            // Its media, when that follows on its own: only what the author's signed pointer names, by hash. Written down
            // before the post goes in, so nothing already waiting for it fills it unchecked.
            var pointer: (post: SignedGroupPost, clip: Attachment)?
            if let candidate = item.media, candidate.sender == item.post.sender, let plain = GroupSeal.open(candidate, group: gid),
               case let .clipBlob(clipID, a)? = try? Payload.fromWire(plain), clipID == wire.id, a.sha256.count == 32 {
                pointer = (candidate, a)
            }
            let before = window
            window.ids.append(wire.id)
            if let pointer { window.media = (window.media ?? [:]).merging([wire.id.uuidString: pointer.clip.sha256]) { _, new in new } }
            data.conversations[i].shared?.historyWindow = window
            deliver(wire, from: author, history: true)
            guard data.conversations[i].messages.contains(where: { $0.id == wire.id }) else {
                window = before
                data.conversations[i].shared?.historyWindow = window
                continue
            }
            window.taken += 1
            data.conversations[i].shared?.historyWindow = window
            // Kept as it was signed, so this account can hand it on in turn if it becomes an admin.
            keepSigned(item.post, of: .message(signedWire), from: author.fingerprint, at: i)
            if let pointer { keepSigned(pointer.post, of: .clipBlob(id: wire.id, clip: pointer.clip), from: author.fingerprint, at: i) }
        }
        data.conversations[i].shared?.historyWindow = window
        save()
    }

    /// For a post that came among a newcomer's earlier posts: whether `bytes` from `author` may fill its photo, voice note
    /// or video. Only media whose hash the author's signed pointer names, from the inviter within a day of joining, or
    /// from the author. Nil for a post that didn't come that way.
    func historyMedia(_ at: (convo: Int, message: Int), _ bytes: Data, from author: String) -> Bool? {
        let message = data.conversations[at.convo].messages[at.message]
        guard let shared = data.conversations[at.convo].shared, let w = shared.historyWindow, w.ids.contains(message.id) else { return nil }
        guard let want = w.media?[message.id.uuidString], Data(SHA256.hash(data: bytes)) == want else { return false }
        let inviter = shared.ownerAccount == author && Date().timeIntervalSince(w.opened) < ChannelHistory.mediaWindow
            && shared.settings.isAdmin(w.inviter)
        return inviter || message.sender == author
    }
}
