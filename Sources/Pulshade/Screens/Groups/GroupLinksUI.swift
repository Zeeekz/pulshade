import SwiftUI

/// A group's join link, opened: its preview, then Join (or Ask to join), then what happened.
struct JoinGroupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    var code: GroupLinkCode

    @State private var preview: GroupPreview?
    @State private var loading = true
    @State private var note = ""

    private var ask: JoinAsk? {
        guard let preview else { return nil }
        return model.data.joinAsks.first { $0.group == preview.group && $0.persona == model.activePersona }
    }

    private var isFull: Bool {
        guard let preview else { return false }
        return preview.members >= GroupSettings.maxMembers
    }

    var body: some View {
        SheetBody(width: 420) {
            VStack(spacing: 18) {
                SheetHeader(symbol: "person.3.fill", title: "Join a group")
                if loading {
                    ProgressView().padding(40)
                } else if let preview {
                    hero(preview)
                    Divider().overlay(Ink.line)
                    action(preview)
                    Text("The group sees the name and picture of \(model.profile(for: model.activePersona).displayName), with an identity used only in this group.")
                        .font(.system(size: 11)).foregroundStyle(Ink.faint)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                } else {
                    unavailable
                }
            }
        }
        .task {
            preview = await model.previewGroup(code)
            loading = false
        }
    }

    private func hero(_ p: GroupPreview) -> some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(theme.accent.opacity(0.16)).frame(width: 104, height: 104).blur(radius: 14)
                Avatar(image: p.avatar, seed: p.group.uuidString, size: 84)
                    .overlay(Circle().strokeBorder(theme.gradient, lineWidth: 2.5).padding(-4))
                    .shadow(color: theme.accent.opacity(0.35), radius: 20)
            }
            Text(p.title).font(.system(size: 21, weight: .bold)).foregroundStyle(Ink.text)
                .multilineTextAlignment(.center)
            HStack(spacing: 6) {
                pill("person.2.fill", counted(p.members, "member"))
                if p.approval { pill("checkmark.shield.fill", "Approval") }
            }
            if let about = p.about, !about.isEmpty {
                Text(about).font(.system(size: 13)).foregroundStyle(Ink.dim)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
            }
        }
    }

    @ViewBuilder
    private func action(_ p: GroupPreview) -> some View {
        if model.isInGroup(p, persona: model.activePersona) {
            status(symbol: "checkmark.circle.fill", text: "You're in this group", tint: theme.accent)
            Button("Open group") {
                model.requestedConversation = model.conversationID(forGroup: p.group, persona: model.activePersona)
                dismiss()
            }
            .buttonStyle(PrimaryButtonStyle())
        } else if let ask {
            pending(ask)
        } else if isFull {
            status(symbol: "person.3.fill", text: "This group is full", tint: Ink.dim)
        } else {
            VStack(spacing: 10) {
                if p.approval {
                    VStack(alignment: .trailing, spacing: 4) {
                        TextField("", text: $note, prompt: Text("Add a note for the admins (optional)").foregroundStyle(Ink.faint), axis: .vertical)
                            .autocorrectionDisabled()
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .lineLimit(1...3)
                            .padding(10)
                            .background(Ink.raised, in: .rect(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.line))
                            .onChange(of: note) { _, new in if new.count > 200 { note = String(new.prefix(200)) } }
                        Text("\(note.count)/200").font(.system(size: 10)).foregroundStyle(Ink.faint)
                    }
                }
                Button(p.approval ? "Ask to join" : "Join group") {
                    model.askToJoin(p, note: note, persona: model.activePersona)
                }
                .buttonStyle(PrimaryButtonStyle())
            }
        }
    }

    @ViewBuilder
    private func pending(_ ask: JoinAsk) -> some View {
        if ask.declined {
            status(symbol: "xmark.circle.fill", text: "Your request was turned down", tint: .orange)
            Button("Done") {
                model.cancelJoinAsk(ask.id)
                dismiss()
            }
            .buttonStyle(PrimaryButtonStyle())
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(ask.approval ? "Waiting for an admin to approve" : "You'll be in as soon as an admin's phone sees it")
                    .font(.system(size: 12)).foregroundStyle(Ink.dim)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            Button("Cancel request") { model.cancelJoinAsk(ask.id) }
                .buttonStyle(SecondaryButtonStyle())
        }
    }

    private var unavailable: some View {
        VStack(spacing: 10) {
            Image(systemName: "link.badge.plus").font(.system(size: 36, weight: .light)).foregroundStyle(Ink.faint)
            Text("This link doesn't work").font(.system(size: 15, weight: .semibold)).foregroundStyle(Ink.text)
            Text("It may have been reset or deleted, or it ran out. Ask whoever shared it for a new one.")
                .font(.system(size: 12)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 16)
    }

    private func status(symbol: String, text: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold)).foregroundStyle(tint)
            Text(text).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.text)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(Ink.raised.opacity(0.6), in: .rect(cornerRadius: 12))
    }

    private func pill(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(theme.accent)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(theme.wash, in: .capsule)
    }
}

/// For admins of a group that shares one mailbox: its join links, requests waiting for a yes, and who is banned.
struct GroupLinksSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let id: Conversation.ID

    @State private var making = false
    @State private var showing: JoinLink?
    @State private var copied: UUID?
    @State private var confirm: (title: String, action: () -> Void)?

    var body: some View {
        let links = model.joinLinks(id)
        let held = model.heldJoins(id)
        let list = links?.links ?? []
        VStack(spacing: 18) {
            if !held.isEmpty {
                Card(title: "Join requests · \(held.count)", footer: "People waiting for an admin to let them in.") {
                    ForEach(Array(held.enumerated()), id: \.element.id) { i, request in
                        if i > 0 { Divider().overlay(Ink.line) }
                        requestRow(request)
                    }
                    if held.count > 1 {
                        Divider().overlay(Ink.line)
                        declineAll(held, links: list)
                    }
                }
            }
            Card(title: "Join links", footer: "Anyone with a link sees the group's name, picture, description and size, then joins or asks to join.") {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, link in
                    if i > 0 { Divider().overlay(Ink.line) }
                    linkRow(link)
                }
                if list.count < GroupLinks.maxLinks {
                    if !list.isEmpty { Divider().overlay(Ink.line) }
                    Button { making = true } label: { newLinkRow }
                        .buttonStyle(.plain)
                }
            }
            if let bans = links?.bans, !bans.isEmpty {
                Card(title: "Banned · \(bans.count)") {
                    ForEach(Array(bans.enumerated()), id: \.element) { i, key in
                        if i > 0 { Divider().overlay(Ink.line) }
                        HStack(spacing: 12) {
                            Image(systemName: "hand.raised.fill")
                                .font(.system(size: 12)).foregroundStyle(Ink.faint)
                                .frame(width: 30, height: 30).background(Ink.raised, in: .circle)
                            Text(model.bannedName(key, in: id)).font(.system(size: 14)).foregroundStyle(Ink.text).lineLimit(1)
                            Spacer(minLength: 4)
                            Button("Unban") { model.unban(key, in: id) }
                                .buttonStyle(.plain).font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.accent)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .sheet(isPresented: $making) { NewJoinLinkSheet(id: id) }
        .sheet(item: $showing) { LinkCodeSheet(link: $0, target: model.linkCode($0, in: id)?.text ?? "") }
        .confirmationDialog(confirm?.title ?? "", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible) {
            Button("Continue", role: .destructive) { confirm?.action(); confirm = nil }
        }
    }

    /// "Decline all": for the one link the requests came through, or a choice of link when they came through several.
    @ViewBuilder
    private func declineAll(_ held: [HeldJoin], links: [JoinLink]) -> some View {
        let through = links.filter { link in held.contains { $0.request.link == link.id } }
        let label = HStack(spacing: 8) {
            Image(systemName: "xmark.circle").font(.system(size: 13))
            Text("Decline all").font(.system(size: 14, weight: .semibold))
            Spacer(minLength: 0)
        }
        .foregroundStyle(.red).contentShape(.rect)
        if through.count > 1 {
            Menu {
                ForEach(through) { link in
                    let count = held.count { $0.request.link == link.id }
                    Button("\(linkName(link)) · \(count)") { askDeclineAll(link: link.id, count: count) }
                }
                Button("Every link · \(held.count)", role: .destructive) { askDeclineAll(link: nil, count: held.count) }
            } label: { label }
        } else {
            Button { askDeclineAll(link: through.first?.id, count: held.count) } label: { label }
                .buttonStyle(.plain)
        }
    }

    private func linkName(_ link: JoinLink) -> String { link.label.isEmpty ? "Join link" : link.label }

    private func askDeclineAll(link: UUID?, count: Int) {
        confirm = ("Decline \(count) request\(count == 1 ? "" : "s")? They'll be told no.", { model.declineAllJoins(link: link, in: id) })
    }

    private func requestRow(_ held: HeldJoin) -> some View {
        HStack(spacing: 12) {
            Avatar(image: held.request.card.avatar, seed: held.request.card.fingerprint, size: 38)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(held.request.card.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.text).lineLimit(1)
                    Text(held.seen.chatStamp).font(.system(size: 10)).foregroundStyle(Ink.faint)
                }
                if let note = held.request.note, !note.isEmpty {
                    Text(note).font(.system(size: 12)).foregroundStyle(Ink.dim).lineLimit(2)
                } else {
                    Text("Wants to join").font(.system(size: 12)).foregroundStyle(Ink.dim)
                }
            }
            Spacer(minLength: 4)
            Button { model.declineJoin(held.id, in: id) } label: { Image(systemName: "xmark") }
                .buttonStyle(IconButtonStyle(size: 30))
                .accessibilityLabel("Decline")
            Button { model.approveJoin(held.id, in: id) } label: { Image(systemName: "checkmark") }
                .buttonStyle(IconButtonStyle(size: 30, active: true))
                .accessibilityLabel("Add")
            Menu {
                Button("Decline and ban", systemImage: "hand.raised", role: .destructive) {
                    model.declineAndBan(held.id, in: id)
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Ink.faint)
                    .frame(width: 24, height: 30).contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("More")
        }
        .padding(.vertical, 2)
    }

    private func linkRow(_ link: JoinLink) -> some View {
        let tint = statusColor(link)
        return HStack(spacing: 12) {
            ZStack {
                Circle().fill(tint.opacity(0.14)).frame(width: 34, height: 34)
                Image(systemName: link.approval ? "checkmark.shield.fill" : "link")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(tint)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(link.label.isEmpty ? "Join link" : link.label)
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.text).lineLimit(1)
                Text(summary(link)).font(.system(size: 11)).foregroundStyle(link.isOpen() ? Ink.dim : Ink.faint).lineLimit(1)
            }
            Spacer(minLength: 4)
            let target = model.linkCode(link, in: id)?.text ?? ""
            CopyLinkButton(target: target) { withAnimation(.snappy) { copied = link.id } } label: {
                Image(systemName: copied == link.id ? "checkmark" : "doc.on.doc").font(.system(size: 13))
            }
            .foregroundStyle(theme.accent)
            .accessibilityLabel("Copy link")
            Menu {
                Button("Show QR code", systemImage: "qrcode") { showing = link }
                Button("Reset link", systemImage: "arrow.clockwise") {
                    confirm = ("Reset this link? Everyone who has it now won't be able to use it, and requests waiting through it are dropped.",
                               { model.resetJoinLink(link.id, in: id) })
                }
                Button("Delete link", systemImage: "trash", role: .destructive) {
                    confirm = ("Delete this link?", { model.deleteJoinLink(link.id, in: id) })
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Ink.faint)
                    .frame(width: 30, height: 30).contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("More for this link")
        }
        .padding(.vertical, 2)
    }

    private var newLinkRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "link.badge.plus").font(.system(size: 13, weight: .semibold))
                .frame(width: 34, height: 34).background(theme.wash, in: .circle)
                .foregroundStyle(theme.accent)
            Text("New link").font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.accent)
            Spacer()
        }
        .contentShape(Rectangle())
    }

    private func statusColor(_ link: JoinLink) -> Color {
        if let expires = link.expires, expires <= .now { return Ink.faint }
        if let limit = link.limit, link.used >= limit { return Ink.faint }
        return link.approval ? theme.accent : OnlineDot.color
    }

    private func summary(_ link: JoinLink) -> String {
        if let expires = link.expires, expires <= .now { return "Expired" }
        var parts: [String] = [link.approval ? "Admins approve" : "Anyone can join"]
        if let limit = link.limit { parts.append("\(link.used) of \(limit) used") } else if link.used > 0 { parts.append("\(link.used) joined") }
        if let expires = link.expires { parts.append("until \(expires.formatted(date: .abbreviated, time: .omitted))") }
        return parts.joined(separator: " · ")
    }
}

/// A new join link: a name, whether admins approve each request, how long it works and for how many.
private struct NewJoinLinkSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let id: Conversation.ID

    @State private var label = ""
    @State private var approval = false
    @State private var days = 0
    @State private var limit = 0

    var body: some View {
        SheetBody(width: 400) {
            VStack(alignment: .leading, spacing: 16) {
                SheetHeader(symbol: "link.badge.plus", title: "New join link")
                VStack(alignment: .trailing, spacing: 4) {
                    TextField("", text: $label, prompt: Text("Name (members can see it)").foregroundStyle(Ink.faint))
                        .autocorrectionDisabled()
                        .textFieldStyle(PulseFieldStyle())
                        .onChange(of: label) { _, new in if new.count > 40 { label = String(new.prefix(40)) } }
                    Text("\(label.count)/40").font(.system(size: 10)).foregroundStyle(Ink.faint)
                }
                Card {
                    Toggle(isOn: $approval) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Admins approve each request").font(.system(size: 14))
                            Text("People wait until an admin says yes.").font(.system(size: 11)).foregroundStyle(Ink.faint)
                        }
                    }
                    .tint(theme.accent)
                    Divider().overlay(Ink.line)
                    Field(label: "Works for") {
                        Picker("", selection: $days) {
                            Text("Always").tag(0)
                            Text("1 day").tag(1)
                            Text("1 week").tag(7)
                            Text("1 month").tag(30)
                        }
                        .labelsHidden().fixedSize()
                    }
                    Divider().overlay(Ink.line)
                    Field(label: "People who can join") {
                        Picker("", selection: $limit) {
                            Text("No limit").tag(0)
                            Text("1").tag(1)
                            Text("10").tag(10)
                            Text("50").tag(50)
                            Text("100").tag(100)
                        }
                        .labelsHidden().fixedSize()
                    }
                }
                Text("Anyone with the link can see the group's name, picture, description and size.")
                    .font(.system(size: 11)).foregroundStyle(Ink.faint).fixedSize(horizontal: false, vertical: true)
                Button("Make link") {
                    model.makeJoinLink(in: id, label: label.trimmingCharacters(in: .whitespacesAndNewlines), approval: approval,
                                       expires: days == 0 ? nil : Date().addingTimeInterval(TimeInterval(days) * 86_400),
                                       limit: limit == 0 ? nil : limit)
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: .infinity)
            }
        }
    }
}

/// A link as a QR code, to be scanned from another phone.
private struct LinkCodeSheet: View {
    @Environment(\.theme) private var theme
    let link: JoinLink
    /// The link's code (it names the group's owner).
    let target: String
    @State private var copied = false

    var body: some View {
        SheetBody(width: 380) {
            VStack(spacing: 18) {
                SheetHeader(symbol: "qrcode", title: link.label.isEmpty ? "Join link" : link.label)
                QRCode(text: WebLinks.long(target), size: 220)
                    .shadow(color: theme.accent.opacity(0.18), radius: 18)
                Text(link.approval ? "Admins approve each request." : "Anyone with this link can join.")
                    .font(.system(size: 12)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    SharedLinkButtons(target: target, onCopied: { withAnimation(.snappy) { copied = true } }, copyLabel: {
                        Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 13, weight: .semibold))
                    }, shareLabel: {
                        Label("Share", systemImage: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .semibold))
                    }, copyStyle: AnyButtonStyle(SecondaryButtonStyle()), shareStyle: AnyButtonStyle(PrimaryButtonStyle()))
                }
            }
        }
    }
}

/// A group's or channel's public name: claimed here by a group's owner or a channel's admin, from the same pool of
/// names as @usernames. Anyone can look it up or open its link.
struct PublicNameSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    let id: Conversation.ID
    let kind: ConversationKind

    @State private var editing = false
    @State private var text = ""
    @State private var approval = true
    @State private var busy = false
    @State private var problem: String?
    @State private var copied = false
    @State private var confirmRemove = false

    private var noun: String { kind.noun }

    var body: some View {
        let name = model.publicName(id)
        Card(title: "Public name", footer: footer(name)) {
            if let name, !editing {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("@" + name.handle).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.text)
                        if let link = WebLinks.name(name.handle) {
                            Text(link.replacingOccurrences(of: "https://", with: "")).font(.system(size: 11)).foregroundStyle(Ink.dim)
                        }
                    }
                    Spacer()
                    if let link = WebLinks.name(name.handle) {
                        Button {
                            copyToClipboard(link)
                            withAnimation(.snappy) { copied = true }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.system(size: 12))
                        }
                        .buttonStyle(.plain).foregroundStyle(theme.accent)
                        .accessibilityLabel("Copy link")
                    }
                    Menu {
                        Button("Change name") { text = name.handle; editing = true }
                        Button("Remove name", role: .destructive) { confirmRemove = true }
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 12)).foregroundStyle(Ink.faint).frame(width: 30, height: 30).contentShape(.rect)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("More for the public name")
                }
            } else if editing {
                HStack(spacing: 6) {
                    Text("@").font(.system(size: 14)).foregroundStyle(Ink.faint)
                    TextField("name", text: $text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .onSubmit(claim)
                        .onChange(of: text) { _, new in if new.count > 24 { text = String(new.prefix(24)) } }
                }
                .padding(10)
                .background(Ink.raised, in: .rect(cornerRadius: 8))
                if kind == .group && name == nil {
                    Toggle("Admins approve each request", isOn: $approval).font(.system(size: 13))
                }
                if let problem {
                    Text(problem).font(.system(size: 12)).foregroundStyle(.red)
                }
                HStack {
                    Button("Cancel") { editing = false; problem = nil }
                        .buttonStyle(.plain).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.dim)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button(name == nil ? "Claim" : "Save", action: claim)
                        .buttonStyle(.plain).font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.accent)
                        .disabled(busy || DirectoryProfile.validHandle(text) == nil)
                }
            } else {
                Button { text = ""; editing = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "at").font(.system(size: 12, weight: .semibold))
                            .frame(width: 28, height: 28).background(theme.wash, in: .circle)
                            .foregroundStyle(theme.accent)
                        Text("Give this \(noun) a public name").font(.system(size: 13, weight: .medium)).foregroundStyle(theme.accent)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .confirmationDialog("Remove the public name? Its link stops working, and the name is held for you for three months.",
                            isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { Task { await model.removePublicName(for: id) } }
        }
    }

    private func footer(_ name: PublicName?) -> String {
        kind == .channel
            ? "Anyone can find the channel by its name and follow it, and can see it's run from your account."
            : "Anyone can find the group by its name, see its details and ask to join. Resetting its link doesn't stop that: remove the name."
    }

    private func claim() {
        guard !busy, DirectoryProfile.validHandle(text) != nil else { return }
        busy = true
        problem = nil
        Task {
            do {
                try await model.setPublicName(text, for: id, approval: approval)
                editing = false
            } catch AppModel.PublicNameError.taken {
                problem = "That name is taken. Try another."
            } catch AppModel.PublicNameError.reserved {
                problem = "That name can't be used. Try another."
            } catch AppModel.PublicNameError.held {
                problem = "Someone let go of that name recently, so it can't be claimed yet. Try another."
            } catch AppModel.PublicNameError.invalidHandle {
                problem = "Names are letters, numbers or _"
            } catch AppModel.PublicNameError.unreachable {
                problem = "Can't connect right now. Check your internet and try again."
            } catch AppModel.PublicNameError.notAllowed {
                problem = kind == .channel ? "Only the channel's admins can name it" : "Only the group's owner can name it"
            } catch {
                problem = "That didn't go through. Check your internet and try again."
            }
            busy = false
        }
    }
}
