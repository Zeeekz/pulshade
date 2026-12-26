import SwiftUI
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// Everyone you know, inside New chat: search them, find new people by @handle, and start a chat with a tap. `menu` is
/// what else New chat offers, put away while something is typed.
struct ContactsView<Menu: View>: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var openChat: (Conversation.ID) -> Void
    var addFriend: () -> Void
    @ViewBuilder var menu: Menu

    @State private var query = ""
    @State private var searching = false
    @State private var found: DirectoryProfile?
    @State private var notFound = false
    @State private var problem: String?
    @State private var reportingSomeone = false
    @State private var removing: Contact?
    /// Searching @abuse, @report or @safety shows the Pulshade Safety contact instead of a lookup.
    @State private var safety = false
    /// A profile link filled in the search: look it up once the field has taken it.
    @State private var lookUpWhenFilled = false
    /// From a profile link: the handle and the key check its profile has to match.
    @State private var linkCheck: (handle: String, keyCheck: String)?

    /// What's typed, as a handle: "@Nova" and "nova" both look up "nova".
    private var handle: String? { DirectoryProfile.validHandle(query) }

    private var contacts: [Contact] {
        let all = model.visibleContacts.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let text = query.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        guard !text.isEmpty else { return all }
        return all.filter { $0.displayName.localizedCaseInsensitiveContains(text) || $0.name.localizedCaseInsensitiveContains(text) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            searchField
            if query.isEmpty { menu }
            if safety { safetyCard }
            if found != nil || notFound || problem != nil { lookupResult }
            if !model.sentRequests.isEmpty && query.isEmpty { waitingSection }
            contactsSection
        }
        .sheet(isPresented: $reportingSomeone) { ReportSheet(subject: nil) }
        .animation(.snappy, value: found)
        .animation(.snappy, value: notFound)
        .onChange(of: model.openedHandle, initial: true) { _, opened in
            guard let opened else { return }
            model.openedHandle = nil
            linkCheck = model.openedKeyCheck.map { (opened, $0) }
            model.openedKeyCheck = nil
            if query == "@" + opened { search() } else { lookUpWhenFilled = true; query = "@" + opened }
        }
    }

    // MARK: Search

    private var searchField: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(Ink.faint)
                TextField("", text: $query, prompt: Text("Name or @username").foregroundStyle(Ink.faint))
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .foregroundStyle(Ink.text)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .onSubmit(search)
                    .onChange(of: query) {
                        found = nil; notFound = false; problem = nil; safety = false
                        if lookUpWhenFilled { lookUpWhenFilled = false; search() }
                    }
                if searching { ProgressView().controlSize(.small) }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Ink.faint) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear")
                }
            }
            .modifier(SearchBox())
            if let handle, found == nil, !notFound, problem == nil, !safety {
                Button(action: search) {
                    MenuLine(symbol: "at", title: "Find @\(handle)")
                        .background(Ink.surface, in: .rect(cornerRadius: 14))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(searching)
            }
        }
    }

    @ViewBuilder private var lookupResult: some View {
        if let found {
            FoundProfileView(profile: found, openChat: openChat)
                .padding(.horizontal, -16)
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
        } else if notFound {
            Text("No one has @\(handle ?? query). Usernames are exact, so check the spelling.")
                .font(.system(size: 13)).foregroundStyle(Ink.dim)
        } else if let problem {
            ProblemText(problem)
        }
    }

    /// Pulshade's own safety contact: the way to report someone.
    private var safetyCard: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                PulseMark(size: 52)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(branded: "PULSHADE Safety").font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.text)
                        Image(systemName: "checkmark.seal.fill").font(.system(size: 13)).foregroundStyle(theme.accent)
                    }
                    Text("@\(handle ?? "abuse")").font(.system(size: 13)).foregroundStyle(theme.accent)
                    Text("Report spam, harassment, impersonation or anything else that breaks the rules.")
                        .font(.system(size: 13)).foregroundStyle(Ink.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            Button { reportingSomeone = true } label: { Label("Report someone", systemImage: "flag.fill") }
                .buttonStyle(PrimaryButtonStyle())
        }
        .padding(16)
        .background(Ink.surface, in: .rect(cornerRadius: 14))
        .transition(.opacity.combined(with: .scale(scale: 0.97)))
    }

    private func search() {
        guard let handle, !searching else { return }
        if DirectoryProfile.reportHandles.contains(handle) {
            withAnimation(.snappy) { safety = true }
            return
        }
        searching = true
        Task {
            do {
                found = try await model.findProfile(query)
                notFound = found == nil
                problem = nil
                if let check = linkCheck, check.handle == handle, let profile = found, !profile.matches(keyCheck: check.keyCheck) {
                    // The name is listed by an account other than the one the link was made for.
                    found = nil
                    problem = "This link was for a different account than the one using @\(handle) now"
                }
            } catch AppModel.DirectoryError.invalidHandle {
                problem = "Usernames are letters, numbers or _"
            } catch AppModel.DirectoryError.unreachable {
                problem = "Can't connect right now. Check your internet and try again."
            } catch AppModel.DirectoryError.publicName {
                found = nil; notFound = false
                if let check = linkCheck, check.handle == handle {
                    // A profile link made for a person, but the name is a group's or channel's now.
                    problem = "This link was for a different account than the one using @\(handle) now"
                } else {
                    // A group's or channel's name: its join screen.
                    problem = nil
                    model.openFoundPublicName(handle)
                }
            } catch {
                problem = "This profile couldn't be confirmed as genuine, so it wasn't opened. Ask them for a new link."
            }
            searching = false
        }
    }

    // MARK: Lists

    private var waitingSection: some View {
        SettingsGroup("Waiting for them to accept") {
            ForEach(Array(model.sentRequests.enumerated()), id: \.element.id) { i, c in
                if i > 0 { RowDivider(inset: 66) }
                HStack(spacing: 0) {
                    ContactRow(contact: c, detail: "Request sent")
                        .opacity(0.75)
                    Button("Cancel") { withAnimation(.snappy) { model.cancelRequest(to: c.fingerprint) } }
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Ink.dim)
                        .padding(.trailing, 14)
                        .accessibilityLabel("Cancel request to \(c.displayName)")
                }
            }
        }
    }

    @ViewBuilder private var contactsSection: some View {
        if contacts.isEmpty, found != nil || notFound || problem != nil || safety {
            // The answer to the username above says it all.
        } else if contacts.isEmpty {
            VStack(spacing: 10) {
                Constellation(symbol: "person.2", text: query.isEmpty ? "No contacts yet" : "No contacts match")
                if query.isEmpty {
                    Button(action: addFriend) { Label("Add a friend", systemImage: "person.badge.plus") }
                        .buttonStyle(SecondaryButtonStyle())
                        .frame(maxWidth: 240)
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 30)
        } else {
            SettingsGroup(query.isEmpty ? "Contacts" : "Matching contacts") {
                ForEach(Array(contacts.enumerated()), id: \.element.id) { i, c in
                    if i > 0 { RowDivider(inset: 66) }
                    Button { message(c) } label: { ContactRow(contact: c, detail: nil) }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Message", systemImage: "bubble.left") { message(c) }
                            Button("Remove contact", systemImage: "person.badge.minus", role: .destructive) { removing = c }
                        }
                }
            }
            .confirmationDialog(removing.map(RemoveContact.title) ?? "", isPresented: Binding(get: { removing != nil },
                                                                                          set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible, presenting: removing) { c in
                Button("Remove", role: .destructive) { model.removeContact(c.fingerprint, persona: c.persona) }
            } message: { _ in
                Text(RemoveContact.detail)
            }
        }
    }

    /// Opens your chat with them, starting one if there isn't one yet.
    private func message(_ contact: Contact) {
        let convo = model.startConversation(kind: .direct, title: contact.displayName, members: [contact.fingerprint])
        openChat(convo.id)
    }
}

/// Everyone waiting for a yes: friend requests, people from your groups, and invites to groups and channels. Shown over
/// the message requests in Chats.
struct RequestsList: View {
    @Environment(AppModel.self) private var model
    var openChat: (Conversation.ID) -> Void
    @State private var reporting: ReportSubject?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !model.requests.isEmpty {
                VStack(spacing: 10) {
                    ForEach(model.requests) { r in
                        RequestRow(request: r,
                                   accept: { if let c = model.acceptRequest(r.id) { openChat(c.id) } },
                                   decline: { model.declineRequest(r.id) },
                                   block: { model.blockRequest(r.id) },
                                   report: { reporting = ReportSubject(key: r.card.signingKey, handle: nil, name: r.card.name) })
                            .transition(.opacity)
                    }
                }
            }
            if !model.groupFriendInvites.isEmpty { GroupFriendInvitesSection() }
            if !model.groupOffers.isEmpty { GroupOffersSection() }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .sheet(item: $reporting) { ReportSheet(subject: $0) }
        .animation(.snappy, value: model.requests.count)
    }
}

extension AppModel {
    /// How many are waiting for a yes, not counting chats from people you don't know (`messageRequests`).
    var waitingForAYes: Int { requests.count + groupFriendInvites.count + groupOffers.count }

    /// Who they are, for the one line in Chats.
    var waitingNames: [String] {
        requests.map { $0.card.name.isEmpty ? "Anonymous" : $0.card.name } + groupFriendInvites.map(\.name) + groupOffers.map(\.title)
    }
}

/// What removing a contact does, in plain words.
enum RemoveContact {
    static func title(_ contact: Contact) -> String { "Remove \(contact.displayName)?" }
    static let detail = "They're taken out of your contacts, and your chat is deleted for both of you. "
        + "They can only reach you again with a new invite or request."
}

/// A person in your contacts: picture, name, and a verified tick once you've compared safety numbers.
private struct ContactRow: View {
    @Environment(\.theme) private var theme
    var contact: Contact
    var detail: String?

    var body: some View {
        HStack(spacing: 12) {
            Avatar(image: contact.avatar, seed: contact.fingerprint, size: 42)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(contact.displayName).font(.system(size: 17)).foregroundStyle(Ink.text).lineLimit(1)
                    if contact.verified {
                        Image(systemName: "checkmark.seal.fill").font(.system(size: 11)).foregroundStyle(theme.accent)
                    }
                }
                if let detail {
                    Text(detail).font(.system(size: 14)).foregroundStyle(Ink.dim)
                } else if !contact.nickname.isEmpty, contact.nickname != contact.name, !contact.name.isEmpty {
                    Text(contact.name).font(.system(size: 14)).foregroundStyle(Ink.dim)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 60)
        .contentShape(.rect)
    }
}

private struct RequestRow: View {
    @Environment(\.theme) private var theme
    @Environment(AppModel.self) private var model
    var request: FriendRequest
    var accept: () -> Void
    var decline: () -> Void
    var block: () -> Void
    var report: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Avatar(image: request.card.avatar, seed: request.fingerprint, size: 48, name: request.card.name)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(request.card.name.isEmpty ? "Anonymous" : request.card.name)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Ink.text)
                    if let real = model.lookalike(of: request.card.name, fingerprint: request.fingerprint, persona: request.persona) {
                        Text("Not your contact \(real)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.red, in: .capsule)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(request.receivedAt.chatStamp).font(.system(size: 13)).foregroundStyle(Ink.dim)
                }
                if !request.note.isEmpty {
                    Text(request.note)
                        .font(.system(size: 15))
                        .foregroundStyle(Ink.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    Button("Accept", action: accept).buttonStyle(AnswerButtonStyle(yes: true))
                    Button("Decline", action: decline).buttonStyle(AnswerButtonStyle())
                    Spacer(minLength: 0)
                    SwiftUI.Menu {
                        Button("Block", systemImage: "hand.raised", role: .destructive, action: block)
                        Button("Report", systemImage: "flag", role: .destructive, action: report)
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 17)).foregroundStyle(Ink.dim)
                            .frame(width: 36, height: 36).contentShape(.rect)
                    }
                    .accessibilityLabel("Block or report")
                }
                .padding(.top, 4)
            }
        }
        .padding(14)
        .glass(14)
    }
}

/// The two answers to a request, side by side: yes in the accent, no in grey.
struct AnswerButtonStyle: ButtonStyle {
    @Environment(\.theme) private var theme
    var yes = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(yes ? Ink.onAccent : Ink.text)
            .padding(.horizontal, 16)
            .frame(height: 36)
            .background(yes ? theme.accent : Ink.raised, in: .capsule)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.capsule)
    }
}
