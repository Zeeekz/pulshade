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

// Group and channel management: who may post, a group's details, roles, adding and removing people.

extension AppModel {
    /// Whether you can post here right now.
    func canPost(in convo: Conversation) -> Bool {
        switch convo.kind {
        case .direct: peerNeedingUpdate(in: convo) == nil
        case .broadcast: true
        // A group or channel kept in the older format (a copy sent to each member) can still be read, but nothing goes in it.
        case .group, .channel: !convo.isOldFormat && convo.canPost("me") && !(convo.shared.map { $0.joining || $0.gone } ?? false)
        }
    }

    /// Why you can't post in a group or channel when the cause isn't who may post: still joining, or no longer in it.
    func cantPostReason(in convo: Conversation) -> String? {
        guard convo.kind == .group || convo.kind == .channel, let shared = convo.shared else { return nil }
        let noun = convo.kind.noun
        if shared.gone { return "You're no longer in this \(noun)." }
        if shared.joining { return "Joining. You can post once an admin's phone has added you." }
        return nil
    }


    /// In a channel you run: everyone who isn't an admin.
    func followers(of convo: Conversation) -> [String] {
        convo.members.filter { !convo.isAdmin($0) }
    }

    func updateDetails(_ id: Conversation.ID, title: String, about: String, avatar: Data?) {
        guard let i = index(of: id), data.conversations[i].shared != nil, data.conversations[i].amAdmin else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        data.conversations[i].title = trimmed.isEmpty ? data.conversations[i].title : String(trimmed.prefix(80))
        data.conversations[i].about = about.isEmpty ? nil : String(about.prefix(500))
        data.conversations[i].avatar = avatar
        publishGroupChange(i)
    }

    /// A channel you post in: whether what you post from now on asks followers' apps not to offer Copy and Forward.
    func setProtectPosts(_ id: Conversation.ID, _ on: Bool) {
        guard let i = index(of: id), data.conversations[i].kind == .channel, data.conversations[i].amAdmin else { return }
        data.conversations[i].protectPosts = on ? true : nil
        save()
    }

    func setPostPolicy(_ id: Conversation.ID, _ policy: PostPolicy) {
        guard let i = index(of: id), data.conversations[i].shared != nil, data.conversations[i].amOwner else { return }
        data.conversations[i].postPolicy = policy
        publishGroupChange(i)
    }

    /// Only the owner appoints or removes admins.
    func setAdmin(_ id: Conversation.ID, _ fingerprint: String, _ on: Bool) {
        guard let i = index(of: id), data.conversations[i].shared != nil, data.conversations[i].amOwner,
              data.conversations[i].members.contains(fingerprint) else { return }
        // A follower of a channel that shares one mailbox has no card: they're asked for one first, and made an admin when
        // they answer.
        if on, let shared = data.conversations[i].shared, shared.settings.kind == .channel,
           let known = shared.knownAs[fingerprint], shared.roster?.live.contains(where: { Identity.fingerprint(of: $0.signingKey) == known }) == true {
            promoteFollower(fingerprint, at: i)
            return
        }
        let wasAdmin = data.conversations[i].admins.contains(fingerprint)
        data.conversations[i].admins.removeAll { $0 == fingerprint }
        if on {
            data.conversations[i].admins.append(fingerprint)
            data.conversations[i].mods.removeAll { $0 == fingerprint }
        }
        publishGroupChange(i)
        // An admin let go no longer has the staff mailbox.
        if !on, wasAdmin, data.conversations[i].shared?.settings.kind == .channel { rotateStaffKey(at: i) }
    }

    /// Only the owner appoints or removes mods, and only in groups. An admin is already more than a mod.
    func setMod(_ id: Conversation.ID, _ fingerprint: String, _ on: Bool) {
        guard let i = index(of: id), data.conversations[i].shared != nil, data.conversations[i].amOwner, data.conversations[i].kind == .group,
              data.conversations[i].members.contains(fingerprint), !data.conversations[i].isAdmin(fingerprint) else { return }
        data.conversations[i].mods.removeAll { $0 == fingerprint }
        if on { data.conversations[i].mods.append(fingerprint) }
        publishGroupChange(i)
    }

    /// Adds contacts (of this chat's persona) to a group or channel, and gives back the ones whose app is too old to take
    /// part: they aren't added, and the caller says so (see `membersNeedingUpdate`).
    @discardableResult
    func addMembers(_ id: Conversation.ID, _ fingerprints: [String]) -> [String] {
        guard let i = index(of: id), data.conversations[i].shared != nil, data.conversations[i].amAdmin else { return [] }
        let already = contactsIn(data.conversations[i])
        return invite(fingerprints.filter { !data.conversations[i].members.contains($0) && !already.contains($0) }, at: i)
    }

    /// Adds people, sending again to any whose add is still waiting (their app may have missed it), in one go: one new
    /// epoch at most, and nobody announced twice. An add that couldn't be sent again keeps its record, so it still runs
    /// out and is taken back (`cancelInvite`) as before.
    @discardableResult
    func addOrResend(_ id: Conversation.ID, _ fingerprints: [String]) -> [String] {
        guard let i = index(of: id), let shared = data.conversations[i].shared, data.conversations[i].amAdmin else { return [] }
        let already = contactsIn(data.conversations[i])
        let waiting = fingerprints.filter { shared.invited[$0] != nil }
        let fresh = fingerprints.filter { !data.conversations[i].members.contains($0) && !already.contains($0) }
        for fp in waiting {
            data.conversations[i].shared?.invited[fp] = nil
            data.conversations[i].shared?.invitedEpoch[fp] = nil
        }
        let tooOld = invite(fresh + waiting, at: i, announced: Set(waiting))
        for fp in waiting where data.conversations[i].shared?.invited[fp] == nil {
            data.conversations[i].shared?.invited[fp] = shared.invited[fp]
            data.conversations[i].shared?.invitedEpoch[fp] = shared.invitedEpoch[fp]
        }
        save()
        return tooOld
    }

    /// Owners can remove anyone; admins can remove people who aren't admins; mods only ordinary members.
    func removeMember(_ id: Conversation.ID, _ fingerprint: String) {
        guard let i = index(of: id), data.conversations[i].shared != nil else { return }
        let c = data.conversations[i]
        guard c.canRemove(fingerprint, by: "me"), contact(fingerprint, in: c.persona) != nil else { return }
        removeGroupMember(fingerprint, at: i)
    }

    func role(of fingerprint: String, in convo: Conversation) -> String? {
        if convo.owner == fingerprint { return "Owner" }
        if convo.admins.contains(fingerprint) { return "Admin" }
        if convo.mods.contains(fingerprint) { return "Mod" }
        return nil
    }
}
