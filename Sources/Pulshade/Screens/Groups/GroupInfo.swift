import SwiftUI
#if canImport(PulshadeShared)
import PulshadeShared
#endif

// The group and channel parts of a conversation's info page (`ConversationInfo`), and the sheet for adding people.

extension ConversationInfo {
    func announcementsSection(_ c: Conversation) -> some View {
        Card(title: "About", footer: "Signed by PULSHADE and checked on this device.") {
            Text(c.about ?? "")
                .foregroundStyle(Ink.text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Group & channel card

    /// A group's or channel's card, like a person's profile: cover, picture and name (editable by admins), what it is and
    /// your role, its description, a strip of numbers, and Mute, Pin and Add.
    func groupHero(_ c: Conversation) -> some View {
        let editable = c.amAdmin && !c.isOldFormat
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return VStack(spacing: 0) {
            ProfileCover().frame(height: 92)
            Group {
                if editable {
                    AvatarPicker(image: Binding(get: { avatar }, set: { avatar = $0; commitDetails(c) }), seed: c.id.uuidString, size: 96)
                } else {
                    Avatar(image: c.avatar, seed: c.id.uuidString, size: 96, symbol: c.kind.symbol)
                }
            }
            .padding(4)
            .background(Ink.surface, in: .circle)
            .padding(.top, -52)
            VStack(spacing: 0) {
                if editable {
                    TextField("", text: $title, prompt: Text("Name").foregroundStyle(Ink.faint))
                        .textFieldStyle(.plain)
                        .font(.system(size: 24, weight: .bold))
                        .multilineTextAlignment(.center)
                        .onSubmit { commitDetails(c) }
                        .padding(.top, 10)
                } else {
                    Text(c.title)
                        .font(.system(size: 24, weight: .bold)).foregroundStyle(Ink.text)
                        .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.7)
                        .padding(.top, 10)
                }
                HStack(spacing: 8) {
                    Label(c.kind.label, systemImage: c.kind.symbol)
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.dim)
                    Text(roleName(c))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(theme.accent.opacity(0.14), in: .capsule)
                }
                .padding(.top, 6)
                aboutField(c, editable: editable).padding(.top, 12)
                ProfileFactStrip(facts: groupFacts(c)).padding(.top, 14)
                HStack(spacing: 8) {
                    ProfileActionTile(title: c.muted ? "Unmute" : "Mute", symbol: c.muted ? "bell.fill" : "bell.slash.fill") {
                        model.toggleMute(id)
                    }
                    ProfileActionTile(title: c.pinned ? "Unpin" : "Pin", symbol: c.pinned ? "pin.slash.fill" : "pin.fill") {
                        model.togglePin(id)
                    }
                    if c.amAdmin && !c.isOldFormat && c.shared?.gone != true {
                        ProfileActionTile(title: c.kind == .channel ? "Add followers" : "Add members",
                                          symbol: "person.badge.plus", prominent: true) { adding = true }
                    }
                }
                .padding(.top, 14)
            }
            .padding(.horizontal, 16)
        }
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .background(Ink.surface)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Ink.line, lineWidth: 1))
        .onDisappear { if c.amAdmin && (about != (c.about ?? "") || title != c.title) { commitDetails(c) } }
    }

    @ViewBuilder private func aboutField(_ c: Conversation, editable: Bool) -> some View {
        if editable {
            TextField("", text: $about, prompt: Text("Add a description").foregroundStyle(Ink.faint), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .multilineTextAlignment(.center)
                .lineLimit(1...6)
                .onSubmit { commitDetails(c) }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Ink.raised.opacity(0.6), in: .rect(cornerRadius: 12, style: .continuous))
        } else if let text = c.about, !text.isEmpty {
            Text(LinkPreviews.linked(text))
                .font(.system(size: 15)).foregroundStyle(Ink.text)
                .tint(theme.accent)
                .confirmsLinkTaps()
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func roleName(_ c: Conversation) -> String {
        c.amOwner ? "Owner" : c.amAdmin ? "Admin" : c.amMod ? "Mod" : c.kind == .channel ? "Follower" : "Member"
    }

    /// Members (or followers, for a channel's staff), admins, messages, and when it started.
    private func groupFacts(_ c: Conversation) -> [ProfileFact] {
        var facts: [ProfileFact] = []
        if c.kind == .group {
            let n = c.members.count + 1
            facts.append(ProfileFact(value: "\(n)", label: n == 1 ? "Member" : "Members"))
        } else if c.amAdmin {
            let n = model.followers(of: c).count
            facts.append(ProfileFact(value: n.formatted(.number.notation(.compactName)), label: n == 1 ? "Follower" : "Followers"))
        }
        let admins = Set([c.owner] + c.admins).count
        facts.append(ProfileFact(value: "\(admins)", label: admins == 1 ? "Admin" : "Admins"))
        let posts = c.messages.filter { !$0.isSystem }.count
        facts.append(ProfileFact(value: posts.formatted(.number.notation(.compactName)),
                                 label: c.kind == .channel ? (posts == 1 ? "Post" : "Posts") : (posts == 1 ? "Message" : "Messages")))
        // Three fit the card; when it already has three, when it started is the one left out.
        if facts.count < 3 {
            facts.append(ProfileFact(value: c.createdAt.formatted(.dateTime.month(.abbreviated).year()), label: "Since"))
        }
        return facts
    }

    @ViewBuilder func groupSections(_ c: Conversation) -> some View {
        mailboxSection(c)

        if model.isFollower(c), c.shared?.missedKey == true { missedKeySection(c) }

        if c.kind == .channel && c.amAdmin && !c.isOldFormat { inviteSection(c) }

        if model.canNamePublicly(c.id) { PublicNameSection(id: c.id, kind: c.kind) }

        settingsCard(c)

        if c.kind == .group, let shared = c.shared, !shared.gone, !shared.joining, c.amAdmin { GroupLinksSection(id: c.id) }

        membersSection(c)
    }

    /// Who can post, and for a channel you post in, whether followers can copy what you post.
    private func settingsCard(_ c: Conversation) -> some View {
        let noun = c.kind == .channel ? "channel" : "group"
        return VStack(spacing: 6) {
            ProfileSectionTitle(title: "Settings")
            ProfileCard {
                manageRow("text.bubble", "Who can post") {
                    if c.amOwner && !c.isOldFormat {
                        Menu {
                            Picker("", selection: Binding(get: { c.postPolicy }, set: { model.setPostPolicy(c.id, $0) })) {
                                ForEach(c.kind == .channel ? [PostPolicy.admins, .owner] : PostPolicy.allCases) { Text($0.label).tag($0) }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(c.postPolicy.label)
                                Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold))
                            }
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(theme.accent)
                        }
                        .menuIndicator(.hidden)
                        .fixedSize()
                    } else {
                        Text(c.postPolicy.label).font(.system(size: 14)).foregroundStyle(Ink.dim)
                    }
                }
                if c.kind == .channel && c.amAdmin && !c.isOldFormat {
                    Divider().overlay(Ink.line).padding(.leading, 52)
                    manageRow("hand.raised", "Protect posts") {
                        Toggle("", isOn: Binding(get: { c.protectPosts == true }, set: { model.setProtectPosts(c.id, $0) }))
                            .labelsHidden()
                            .toggleStyle(GlowToggleStyle())
                    }
                }
            }
            Text((c.kind == .channel && c.amAdmin
                  ? "Followers' apps won't offer Copy, Forward or Save on new posts. Screenshots still work."
                  : c.amOwner ? "Only you can change who can post in this \(noun)." : "The owner decides who can post in this \(noun)."))
                .font(.system(size: 11)).foregroundStyle(Ink.faint)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
        }
    }

    /// Leave, or delete a group you own, in red at the very bottom.
    func leaveCard(_ c: Conversation) -> some View {
        let deletes = c.amOwner
        return ProfileCard {
            Button { confirmDelete = true } label: {
                manageRow(deletes ? "trash" : "rectangle.portrait.and.arrow.right",
                          deletes ? "Delete \(c.kind == .channel ? "channel" : "group")" : c.kind == .channel ? "Leave channel" : "Leave group",
                          tint: .red) { EmptyView() }
            }
            .buttonStyle(.plain)
            .confirmationDialog(c.deleteWarning.title, isPresented: $confirmDelete, titleVisibility: .visible) {
                Button(deletes ? "Delete" : "Leave", role: .destructive) {
                    dismiss()
                    model.delete(id)
                }
            } message: {
                Text(c.deleteWarning.detail + (model.isFollower(c) && !model.canTellInviter(c)
                     ? " The person who added you can't be reached, so the staff won't be told: you leave on this device only."
                     : ""))
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.red.opacity(0.35)))
    }

    /// What the group says about itself when it can't be used: joining, left, or saved in an older format.
    @ViewBuilder
    private func mailboxSection(_ c: Conversation) -> some View {
        if let shared = c.shared {
            if shared.gone {
                Card(title: "Group") {
                    Text("You're no longer in this group.")
                        .font(.system(size: 12)).foregroundStyle(Ink.dim)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else if c.isOldFormat {
            Card(title: "Group") {
                Text("This group is on an old format and can't be used any more. Ask the owner to start it again.")
                    .font(.system(size: 12)).foregroundStyle(Ink.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// A follower who was away while the channel changed its key can't read new posts until the staff member who added them
    /// sends it again.
    private func missedKeySection(_ c: Conversation) -> some View {
        let asked = c.shared?.keyAskedAt
        let reachable = model.canTellInviter(c)
        return Card(title: "Key", footer: !reachable ? "The person who added you can't be reached. Ask the channel's staff to add you again."
                    : asked == nil ? nil
                    : "If nothing comes, the owner may be offline, or you may no longer be a follower.") {
            VStack(alignment: .leading, spacing: 8) {
                Text(asked.map { "You asked \($0.formatted(.relative(presentation: .named)))." }
                     ?? "You were away while this channel changed its key, so you can't read new posts.")
                    .font(.system(size: 12)).foregroundStyle(Ink.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button { model.askForKeyAgain(c.id) } label: {
                    Label(asked == nil ? "Ask for the key again" : "Ask again", systemImage: "key")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent)
                .disabled(!model.canAskForKey(c))
            }
        }
    }

    private func inviteSection(_ c: Conversation) -> some View {
        let code = model.makeInviteCode(channel: c.id)
        return VStack(spacing: 6) {
            ProfileSectionTitle(title: "Invite link")
            ProfileCard(padded: true) {
                HStack(spacing: 14) {
                    QRCode(text: WebLinks.long(code), size: 84)
                        .padding(6)
                        .background(Color.white, in: .rect(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Anyone with this link or code can follow.")
                            .font(.system(size: 13)).foregroundStyle(Ink.dim)
                            .fixedSize(horizontal: false, vertical: true)
                        CopyLinkButton(target: code) { withAnimation(.snappy) { copied = true } } label: {
                            Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "link")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Ink.onAccent)
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(theme.accent.gradient, in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    func membersSection(_ c: Conversation) -> some View {
        let people = c.members
        let title = c.kind == .channel ? (c.amAdmin ? "Followers & admins" : "Admins") : "Members"
        let invited = model.contactsInvited(to: c)
        return VStack(spacing: 6) {
            ProfileSectionTitle(title: "\(title) · \(people.count + (c.kind == .group ? 1 : 0))")
            ProfileCard {
                // Groups and channels have Add on their card above.
                if c.kind == .broadcast, c.amAdmin {
                    Button { adding = true } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus").font(.system(size: 14, weight: .semibold))
                                .frame(width: 34, height: 34).background(theme.wash, in: .circle)
                                .foregroundStyle(theme.accent)
                            Text(c.kind == .channel ? "Add followers" : c.kind == .broadcast ? "Add people" : "Add members")
                                .font(.system(size: 15, weight: .medium)).foregroundStyle(theme.accent)
                            Spacer()
                        }
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().overlay(Ink.line).padding(.leading, 60)
                }
                if c.kind == .group {
                    personRow(name: "\(model.profile(for: c.persona).displayName) (you)", fp: "me", c: c, avatar: model.profile(for: c.persona).avatar,
                              seed: model.me(c.persona)?.fingerprint ?? "")
                }
                ForEach(Array(people.enumerated()), id: \.element) { i, fp in
                    if i > 0 || c.kind == .group { Divider().overlay(Ink.line).padding(.leading, 60) }
                    personRow(name: model.displayName(fp), fp: fp, c: c, avatar: model.contact(fp, in: c.persona)?.avatar, seed: fp)
                }
                // Added, and their app hasn't picked it up yet (it does by itself, the next time it's open): shown with
                // everyone else.
                ForEach(invited, id: \.self) { fp in
                    Divider().overlay(Ink.line).padding(.leading, 60)
                    HStack(spacing: 12) {
                        Avatar(image: model.contact(fp, in: c.persona)?.avatar, seed: fp, size: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(model.displayName(fp)).font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(1)
                            Text("Being added").font(.system(size: 11)).foregroundStyle(Ink.faint)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                }
            }
        }
    }

    private func personRow(name: String, fp: String, c: Conversation, avatar: Data?, seed: String) -> some View {
        HStack(spacing: 10) {
            Button { if fp != "me" { profileOf = MemberRef(fingerprint: fp) } } label: {
            HStack(spacing: 12) {
            Avatar(image: avatar, seed: seed, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(1)
            }
            Spacer()
            if let role = model.role(of: fp, in: c) {
                Text(role)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(theme.accent.opacity(0.14), in: .capsule)
            }
            }
            .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if fp != "me", c.kind != .broadcast, !c.isOldFormat, c.amAdmin || (c.amMod && c.canRemove(fp, by: "me")), fp != c.owner {
                Menu {
                    if c.amOwner {
                        if c.admins.contains(fp) {
                            Button("Remove as admin") { model.setAdmin(c.id, fp, false) }
                        } else {
                            Button("Make admin") { model.setAdmin(c.id, fp, true) }
                        }
                        if c.kind == .group, !c.isAdmin(fp) {
                            if c.mods.contains(fp) {
                                Button("Remove as mod") { model.setMod(c.id, fp, false) }
                            } else {
                                Button("Make mod") { model.setMod(c.id, fp, true) }
                            }
                        }
                    }
                    if c.canRemove(fp, by: "me") {
                        Button("Remove from \(c.kind == .channel ? "channel" : "group")", role: .destructive) {
                            // A removed member still knows every open link, so they're told they can come back that way
                            // unless banned.
                            let openLinks = c.kind == .group && c.shared?.links?.links.contains(where: { $0.isOpen() }) == true
                            let title = "Remove \(name) from the \(c.kind == .channel ? "channel" : "group")?"
                                + (openLinks ? " They can still ask to join again through your open links. Use Remove and ban to stop that." : "")
                            pending = Pending(title: title, confirm: "Remove") {
                                model.removeMember(c.id, fp)
                            }
                        }
                        if c.shared != nil, c.amAdmin {
                            Button("Remove and ban", role: .destructive) {
                                pending = Pending(title: "Remove \(name) and turn down their requests to join again?", confirm: "Ban") {
                                    model.banMember(fp, in: c.id)
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Ink.faint).frame(width: 30, height: 30)
                        .contentShape(.rect)
                }
                .accessibilityLabel("More for \(name)")
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}

/// Pick contacts to add to a group or channel. Every contact of the chat's identity is listed, so nobody seems to be
/// missing: those already in are greyed, and those invited whose app hasn't answered yet can be sent it again.
struct AddPeopleSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let id: Conversation.ID
    @State private var picked: Set<String> = []

    var body: some View {
        if let c = model.conversation(id) {
            let already = model.contactsIn(c)
            let known = model.data.contacts.filter { !$0.hidden && !$0.awaitingAcceptance && $0.persona == c.persona }
            PickerScreen(title: c.kind == .channel ? "Add followers" : "Add members",
                         action: picked.isEmpty ? "Add" : "Add \(picked.count)", actionEnabled: !picked.isEmpty, onAction: { add(c) }) {
                // Only the contacts of the identity the chat belongs to can be added, and the contacts list shows the
                // identity in use now.
                if c.persona != model.activePersona {
                    Text("This \(c.kind == .channel ? "channel" : "group") belongs to your identity \(model.profile(for: c.persona).displayName), so its contacts are the ones listed.")
                        .font(.system(size: 13)).foregroundStyle(Ink.dim)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }
                ContactPickList(people: known, picked: $picked, state: { state(of: $0, in: c, already: already) })
            }
        }
    }

    private func state(of person: Contact, in c: Conversation, already: Set<String>) -> PickState {
        let fp = person.fingerprint
        let invited = c.shared?.invited[fp] != nil
        if already.contains(fp) && !invited {
            return PickState(note: c.kind == .channel ? "Already in this channel" : "Already in this group", pickable: false)
        }
        // A group that shares one mailbox can only take people whose app can.
        if c.shared != nil, !model.takesSharedGroups(person) { return PickState(note: "Needs a newer Pulshade", pickable: false) }
        if invited { return PickState(note: picked.contains(fp) ? "Will be sent again" : "Being added · tap to send again") }
        return PickState()
    }

    private func add(_ c: Conversation) {
        model.addOrResend(id, Array(picked))
        dismiss()
    }
}
