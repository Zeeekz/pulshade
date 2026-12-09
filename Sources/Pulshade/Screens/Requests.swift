import SwiftUI
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// Everyone you know, in one place: search them, find new people by @handle, and answer requests.
struct ContactsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var openChat: (Conversation.ID) -> Void

    @State private var query = ""
    @State private var searching = false
    @State private var found: DirectoryProfile?
    @State private var notFound = false
    @State private var problem: String?
    @State private var reporting: ReportSubject?
    @State private var reportingSomeone = false
    @State private var removing: Contact?
    /// Searching @abuse, @report or @safety shows the Pulshade Safety contact instead of a lookup.
    @State private var safety = false
    /// A profile link filled in the search: look it up once the field has taken it.
    @State private var lookUpWhenFilled = false
    /// From a profile link: the handle and the key check its profile has to match.
    @State private var linkCheck: (handle: String, keyCheck: String)?
    @State private var addingFriend = false

    /// What's typed, as a handle: "@Nova" and "nova" both look up "nova".
    private var handle: String? { DirectoryProfile.validHandle(query) }

    private var contacts: [Contact] {
        let all = model.visibleContacts.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let text = query.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        guard !text.isEmpty else { return all }
        return all.filter { $0.displayName.localizedCaseInsensitiveContains(text) || $0.name.localizedCaseInsensitiveContains(text) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 8) {
                    Text("Contacts").font(.system(size: 20, weight: .bold)).foregroundStyle(Ink.text)
                    if !model.requests.isEmpty || !model.groupFriendInvites.isEmpty || !model.groupOffers.isEmpty {
                        Text("\(model.requests.count + model.groupFriendInvites.count + model.groupOffers.count)")
                            .font(.system(size: 12, weight: .bold)).foregroundStyle(Ink.onAccent)
                            .padding(.horizontal, 8).frame(height: 20).background(theme.accent, in: .capsule)
                    }
                    Spacer()
                    Button { addingFriend = true } label: { Image(systemName: "person.badge.plus") }
                        .buttonStyle(BarButtonStyle(prominent: true))
                        .help("Add a friend")
                        .accessibilityLabel("Add a friend")
                }
                searchField
                if safety { safetyCard }
                if found != nil || notFound || problem != nil { lookupResult }
                if !model.requests.isEmpty && query.isEmpty { requestsSection }
                if !model.groupFriendInvites.isEmpty && query.isEmpty { GroupFriendInvitesSection() }
                if !model.groupOffers.isEmpty && query.isEmpty { GroupOffersSection() }
                if !model.sentRequests.isEmpty && query.isEmpty { waitingSection }
                contactsSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .sheet(item: $reporting) { ReportSheet(subject: $0) }
        .sheet(isPresented: $reportingSomeone) { ReportSheet(subject: nil) }
        .sheet(isPresented: $addingFriend) { PeopleView(openChat: openChat, inSheet: true) }
        .animation(.snappy, value: found)
        .animation(.snappy, value: notFound)
        .animation(.snappy, value: model.requests.count)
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
                TextField("", text: $query, prompt: Text("Search contacts or find @username").foregroundStyle(Ink.faint))
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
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
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(Ink.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line))
            if let handle, found == nil, !notFound, problem == nil, !safety {
                Button(action: search) {
                    HStack(spacing: 10) {
                        Image(systemName: "at").font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Ink.onAccent)
                            .frame(width: 30, height: 30)
                            .background(theme.accent.opacity(0.85), in: .rect(cornerRadius: 8))
                        Text("Find @\(handle)").font(.system(size: 15)).foregroundStyle(Ink.text)
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.faint)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 50)
                    .background(Ink.surface, in: .rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line))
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
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.line))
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

    private var requestsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Requests")
            ForEach(model.requests) { r in
                RequestRow(request: r,
                           accept: { if let c = model.acceptRequest(r.id) { openChat(c.id) } },
                           decline: { model.declineRequest(r.id) },
                           block: { model.blockRequest(r.id) },
                           report: { reporting = ReportSubject(key: r.card.signingKey, handle: nil, name: r.card.name) })
                    .transition(.asymmetric(insertion: .scale.combined(with: .opacity),
                                            removal: .move(edge: .trailing).combined(with: .opacity)))
            }
        }
    }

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
        if contacts.isEmpty {
            VStack(spacing: 10) {
                Constellation(symbol: "person.2", text: query.isEmpty ? "No contacts yet" : "No contacts match")
                if query.isEmpty {
                    Text("Find someone by their @username above, or swap codes with them: no username needed.")
                        .font(.system(size: 12)).foregroundStyle(Ink.faint)
                        .multilineTextAlignment(.center)
                    Button { addingFriend = true } label: { Label("Add a friend", systemImage: "person.badge.plus") }
                        .buttonStyle(SecondaryButtonStyle())
                        .frame(maxWidth: 240)
                        .padding(.top, 6)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 30)
        } else {
            SettingsGroup(query.isEmpty ? (contacts.count == 1 ? "1 contact" : "\(contacts.count) contacts") : "Matching contacts") {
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

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .medium))
            .tracking(0.4)
            .foregroundStyle(Ink.faint)
            .padding(.leading, 14)
    }

    /// Opens your chat with them, starting one if there isn't one yet.
    private func message(_ contact: Contact) {
        let convo = model.startConversation(kind: .direct, title: contact.displayName, members: [contact.fingerprint])
        openChat(convo.id)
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
            Avatar(image: contact.avatar, seed: contact.fingerprint, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(contact.displayName).font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(1)
                    if contact.verified {
                        Image(systemName: "checkmark.seal.fill").font(.system(size: 11)).foregroundStyle(theme.accent)
                    }
                }
                if let detail {
                    Text(detail).font(.system(size: 12)).foregroundStyle(Ink.faint)
                } else if !contact.nickname.isEmpty, contact.nickname != contact.name, !contact.name.isEmpty {
                    Text(contact.name).font(.system(size: 12)).foregroundStyle(Ink.faint)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 58)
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
        let tint = Signature.color(request.card.color, seed: request.fingerprint)
        HStack(alignment: .top, spacing: 14) {
            Avatar(image: request.card.avatar, seed: request.fingerprint, size: 48)
                .overlay(Circle().strokeBorder(tint, lineWidth: 2).padding(-3))
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(request.card.name.isEmpty ? "Anonymous" : request.card.name)
                        .font(.system(size: 14, weight: .bold))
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
                    Text(request.receivedAt.chatStamp).font(.system(size: 11)).foregroundStyle(Ink.faint)
                }
                if !request.note.isEmpty {
                    Text(request.note)
                        .font(.system(size: 13))
                        .foregroundStyle(Ink.dim)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(Ink.raised.opacity(0.7), in: .rect(cornerRadius: 12))
                }
                HStack(spacing: 8) {
                    Button(action: accept) {
                        Label("Accept", systemImage: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Ink.onAccent.opacity(0.85))
                            .padding(.horizontal, 14).frame(height: 30)
                            .background(theme.gradient, in: .capsule)
                    }
                    .buttonStyle(.plain)
                    Button(action: decline) { Image(systemName: "xmark") }
                        .buttonStyle(IconButtonStyle(size: 30))
                        .help("Decline")
                        .accessibilityLabel("Decline")
                    Button(action: block) { Image(systemName: "hand.raised.fill") }
                        .buttonStyle(IconButtonStyle(size: 30))
                        .help("Block: their requests vanish silently")
                        .accessibilityLabel("Block")
                    Button(action: report) { Image(systemName: "flag.fill") }
                        .buttonStyle(IconButtonStyle(size: 30))
                        .help("Report to the PULSHADE team")
                        .accessibilityLabel("Report")
                }
                .padding(.top, 4)
            }
        }
        .padding(14)
        .glass(14)
    }
}
