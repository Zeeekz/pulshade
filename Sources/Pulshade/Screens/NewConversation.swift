import SwiftUI

/// New: a short list of what can be made, then your contacts, where a tap opens the chat with them. A group asks for a
/// name and its members on one page; a channel only for a name, since followers join with its link or are added after.
struct NewConversationSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var opened: (Conversation.ID) -> Void

    private enum Step: Equatable { case start, group, channel, link }
    @State private var step: Step = .start
    @State private var addingFriend = false
    @State private var title = ""
    @State private var avatar: Data?
    @State private var picked: Set<String> = []
    @State private var seed = UUID().uuidString
    @State private var problem: String?

    var body: some View {
        if addingFriend {
            PeopleView(openChat: { id in opened(id) }, inSheet: true)
        } else {
            switch step {
            case .start: start
            case .group: groupForm
            case .channel: channelForm
            case .link:
                PickerScreen(title: "One-time chat link", back: ("Back", { step = .start })) {
                    ChatLinkForm(back: { step = .start }, opened: { id in opened(id); dismiss() }, showsBack: false)
                }
            }
        }
    }

    private var start: some View {
        PickerScreen(title: "New chat") {
            VStack(spacing: 0) {
                actionRow("person.3.fill", .hex(0x3D8BFD), "New group") { reset(); step = .group }
                RowDivider(inset: 58)
                actionRow("megaphone.fill", .hex(0xF08C2E), "New channel") { reset(); step = .channel }
                RowDivider(inset: 58)
                actionRow("person.badge.plus", .hex(0x34B36A), "Add a friend") { addingFriend = true }
                RowDivider(inset: 58)
                actionRow("link", .hex(0xE5484D), "One-time chat link") { step = .link }
            }
            .background(Ink.surface, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line))
            ContactPickList(people: model.visibleContacts.filter { !$0.isSelf }, single: true, picked: $picked, chose: { person in
                let convo = model.startConversation(kind: .direct, title: "", members: [person.fingerprint])
                opened(convo.id)
                dismiss()
            })
        }
    }

    private func actionRow(_ symbol: String, _ color: Color, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(color, in: .rect(cornerRadius: 8))
                Text(title).font(.system(size: 15)).foregroundStyle(Ink.text)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.faint)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 50)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// The picture and name, side by side, as the first block of a new group or channel.
    private var nameBlock: some View {
        HStack(spacing: 14) {
            AvatarPicker(image: $avatar, seed: seed, size: 64)
            TextField("", text: $title, prompt: Text(step == .channel ? "Channel name" : "Group name").foregroundStyle(Ink.faint))
                .autocorrectionDisabled()
                .font(.system(size: 17)).foregroundStyle(Ink.text)
                .submitLabel(.done)
        }
        .padding(14)
        .background(Ink.surface, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line))
    }

    private var groupForm: some View {
        PickerScreen(title: "New group", back: ("Back", { step = .start }), action: "Create", actionEnabled: valid(.group),
                     onAction: { create(.group) }) {
            nameBlock
            if let problem { ProblemText(problem) }
            ContactPickList(people: model.visibleContacts.filter { !$0.isSelf }, picked: $picked, state: { person in
                model.takes(person, .group) ? PickState() : PickState(note: "Needs a newer Pulshade", pickable: false)
            }, title: picked.isEmpty ? "Add members" : "Members · \(picked.count)")
        }
    }

    private var channelForm: some View {
        PickerScreen(title: "New channel", back: ("Back", { step = .start }), action: "Create", actionEnabled: valid(.channel),
                     onAction: { create(.channel) }) {
            nameBlock
            Text("Only admins post in a channel. People follow it with its invite link, or you add them from your contacts once it's made.")
                .font(.system(size: 13)).foregroundStyle(Ink.faint)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
            if let problem { ProblemText(problem) }
        }
    }

    private func reset() {
        title = ""
        avatar = nil
        picked = []
        problem = nil
        seed = UUID().uuidString
    }

    private func valid(_ kind: ConversationKind) -> Bool {
        let named = !title.trimmingCharacters(in: .whitespaces).isEmpty
        switch kind {
        case .group: return named && !picked.isEmpty && picked.count < GroupSettings.maxMembers
        case .channel: return named
        default: return false
        }
    }

    private func create(_ kind: ConversationKind) {
        guard valid(kind) else { return }
        // Nobody whose app is too old goes into a group: it would have to be in an old format that is gone.
        let tooOld = model.membersNeedingUpdate(Array(picked), persona: model.activePersona, kind: kind)
        if kind == .group, !tooOld.isEmpty {
            problem = model.needsUpdateMessage(tooOld)
            return
        }
        let convo = model.startConversation(kind: kind, title: title.trimmingCharacters(in: .whitespaces),
                                            members: kind == .group ? Array(picked).sorted() : [], avatar: avatar)
        opened(convo.id)
        dismiss()
    }
}

/// Burner colours: always fire, whatever the theme.
enum Burn {
    static let gradient = LinearGradient(colors: [.hex(0xFFB547), .hex(0xFF5A36), .hex(0xD42A6B)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing)
    static let lifetimes: [(label: String, seconds: TimeInterval)] = [("10m", 600), ("1h", 3600), ("1d", 86_400), ("1w", 604_800)]
}

/// Makes a one-time chat link, or opens someone else's. Whoever opens it first gets a private chat with
/// you; both sides are anonymous, and the chat is wiped from both when the time runs out.
private struct ChatLinkForm: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var back: () -> Void
    var opened: (Conversation.ID) -> Void
    /// Off where the screen around it has its own Back.
    var showsBack = true

    @State private var lifetime: TimeInterval = 3600
    @State private var link: ChatLink?
    @State private var code: ChatCode?
    @State private var codeFailed = false
    @State private var joining = false
    @State private var theirLink = ""
    @State private var copied = false
    @State private var problem: String?
    @State private var shake = 0

    var body: some View {
        VStack(spacing: 18) {
            if let link {
                QRCode(text: WebLinks.chat(link), size: 170)
                    .transition(.scale.combined(with: .opacity))
                VStack(spacing: 4) {
                    if let code {
                        Text("Or have them type this code")
                            .font(.system(size: 12)).foregroundStyle(Ink.faint)
                        Text(code.display)
                            .font(.system(size: 22, weight: .semibold, design: .monospaced)).foregroundStyle(Ink.text)
                            .lineLimit(1).minimumScaleFactor(0.5)
                            .textSelection(.enabled)
                    } else if codeFailed {
                        Text("Couldn't make a code without a connection. The QR code and link still work.")
                            .font(.system(size: 12)).foregroundStyle(Ink.faint).multilineTextAlignment(.center)
                        Button("Try again") { makeCode(for: link) }
                            .font(.system(size: 13, weight: .semibold)).buttonStyle(.plain).foregroundStyle(theme.accent)
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Making a code…").font(.system(size: 12)).foregroundStyle(Ink.faint)
                        }
                    }
                }
                .frame(minHeight: 50)
                Text("Works once. The chat is deleted for both of you \(link.endsAt.formatted(.relative(presentation: .named))).")
                    .font(.system(size: 12)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    SharedLinkButtons(target: link.text, onCopied: { withAnimation(.snappy) { copied = true } }, copyLabel: {
                        Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }, shareLabel: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }, copyStyle: AnyButtonStyle(SecondaryButtonStyle()), shareStyle: AnyButtonStyle(PrimaryButtonStyle()))
                }
            } else {
                Text("Anyone with the link can chat with you until it runs out. The chat is deleted for both of you at the end.")
                    .font(.system(size: 12)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    ForEach(Burn.lifetimes, id: \.seconds) { option in
                        let on = lifetime == option.seconds
                        Button { withAnimation(.snappy) { lifetime = option.seconds } } label: {
                            Text(option.label)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(on ? AnyShapeStyle(Ink.onAccent.opacity(0.85)) : AnyShapeStyle(Ink.dim))
                                .frame(width: 54, height: 32)
                                .background(on ? AnyShapeStyle(Burn.gradient) : AnyShapeStyle(Ink.raised.opacity(0.7)), in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button("Create link") {
                    let made = model.makeChatLink(lasting: lifetime)
                    withAnimation(.snappy) { link = made }
                    makeCode(for: made)
                }
                    .buttonStyle(PrimaryButtonStyle())

                HStack(spacing: 8) {
                    TextField("", text: $theirLink, prompt: Text("Have a link or code? Enter it here").foregroundStyle(Ink.faint))
                        .autocorrectionDisabled()
                        .textFieldStyle(PulseFieldStyle())
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit(join)
                        .modifier(Shake(trigger: shake))
                    Button(action: join) {
                        if joining { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.right") }
                    }
                        .buttonStyle(IconButtonStyle(size: 44))
                        .accessibilityLabel("Open the chat")
                        .disabled(theirLink.isEmpty || joining)
                }
                if let problem {
                    ProblemText(problem)
                }
            }

            if showsBack {
                Button(action: back) { Image(systemName: "chevron.left") }
                    .buttonStyle(IconButtonStyle(size: 40))
            }
        }
        .frame(maxWidth: .infinity)
        .animation(.snappy, value: link)
    }

    private func join() {
        if let code = ChatCode(theirLink) {
            joining = true
            problem = nil
            Task {
                let result = await model.joinChatCode(code)
                joining = false
                switch result {
                case let .success(id): opened(id)
                case .failure(.unreachable): fail("Can't connect right now. Check your internet and try again.")
                case .failure(.expired): fail("This chat has run out.")
                case .failure(.unknown): fail("No chat has that code, or someone already used it.")
                }
            }
            return
        }
        guard let parsed = ChatLink(theirLink) else {
            problem = ChatCode.isOutdated(theirLink)
                ? "That code is from an older version of PULSHADE. Ask them to update the app and make a new one."
                : "That isn't a one-time chat link or code."
            withAnimation(.default) { shake += 1 }
            return
        }
        guard let id = model.joinChatLink(parsed) else {
            problem = "This chat link has run out or was already used. Ask them for a new one."
            withAnimation(.default) { shake += 1 }
            return
        }
        opened(id)
    }

    private func makeCode(for link: ChatLink) {
        withAnimation(.snappy) { codeFailed = false }
        Task {
            let made = await model.makeChatCode(for: link)
            withAnimation(.snappy) { code = made; codeFailed = made == nil }
        }
    }

    private func fail(_ message: String) {
        problem = message
        withAnimation(.default) { shake += 1 }
    }
}
