import SwiftUI
import UniformTypeIdentifiers
import AVFoundation
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// A part of a big screen, drawn on its own. Built straight into the screen, all the parts make one value, and SwiftUI
/// copies it about while it draws: the chat screen took two thirds of the iPhone's 1 MB stack that way. A message that came
/// in with the chat open redraws it from deep inside the receiving code, which needed the rest, and Pulshade crashed.
private struct ScreenPart<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View { content() }
}

struct ConversationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let id: Conversation.ID
    @State private var draft = ""
    /// The message being forwarded, while the chat picker is up.
    @State private var forwarding: Message?
    /// Someone in the chat whose profile is open (tapped their name).
    @State private var profileOf: MemberRef?
    @State private var attachments: [Data] = []
    /// A video for the next message, while it's made ready and once it is.
    @State private var videoDraft: VideoDraft?
    @State private var videoTask: Task<Void, Never>?
    @State private var takingPhoto = false
    /// What was left out of a pick from the library (a second video, one that wouldn't load), said once.
    @State private var mediaNote: String?
    @State private var choosingFile = false
    /// A file picked to send, waiting for "send" or "send with its name" (see `FileScrub`).
    @State private var pickedFile: URL?
    @State private var quickSending = false
    @State private var showInfo = false
    /// One of your messages whose Info (sent, delivered and read times) is open.
    @State private var infoFor: Message?
    @State private var verifying = false
    @State private var confirmingAllow = false
    @State private var confirmingBlock = false
    /// Their picture at full size, opened from the header on the phone.
    @State private var headerPicture: Data?
    @State private var recorder = VoiceRecorder()
    /// Why a recording didn't start.
    @State private var micProblem: String?
    /// The note being recorded is to go out in a computer voice instead of yours.
    @State private var anonymise = false
    /// An anonymous note being turned into text and read out by the computer voice.
    @State private var anonymousWorking = false
    /// Why the last anonymous note couldn't be sent.
    @State private var anonymousProblem: String?
    @State private var replyingTo: Message?
    @State private var draftPreview: LinkPreview?
    /// People picked from the "@" list for the message being written.
    @State private var picks: [(fingerprint: String, name: String)] = []
    @State private var dismissedPreview: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var flash: UUID?
    /// Search inside this chat: the words, the messages that have them (oldest first) and the one being looked at.
    /// Kept only while the chat is open; nothing typed here is saved.
    @State private var finding = false
    @State private var findText = ""
    @State private var findHits: [UUID] = []
    @State private var findAt = 0
    /// A message the list should scroll to, set from outside the list.
    @State private var jumpRequest: UUID?
    /// The "Send later" sheet for what is typed.
    @State private var scheduling = false
    @FocusState private var findFocused: Bool
    /// Messages from someone you blocked that you tapped to show.
    @State private var shownBlocked: Set<UUID> = []
    /// The chat follows the bottom as it fills and settles, until you scroll away from it yourself.
    @State private var pinnedToEnd = true
    /// The first moment after the chat opens, while its rows are still being measured.
    @State private var opening = true
    /// Updated every scroll frame, so it lives outside view state: only crossing the threshold redraws.
    @State private var scrollTrack = ScrollTrack()
    @State private var showJumpDown = false
    /// How many of the newest messages are laid out. A long chat opens with its last page and brings in earlier ones
    /// as you scroll up to them, so opening it costs the same however long it is.
    @State private var shown = ConversationView.page
    @State private var bringingEarlier = false
    static let page = 120
    @State private var unreadBelow = 0
    @State private var swipe: (id: UUID, dx: CGFloat)?
    /// True while a finger is dragging a message sideways. When the drag is taken over by something else (the chat
    /// scrolling, the swipe back) it never ends, only stops; this going false is what puts the message back.
    @GestureState private var swiping = false
    /// A message held on the phone, lifted over the chat with its reactions and actions.
    @State private var lifted: LiftedMessage?
    /// A short note over the chat after saving a video from the hold menu.
    @State private var saveNotice: (text: String, symbol: String)?
    /// A video from the hold menu, waiting on the warning about saving it out of Pulshade.
    @State private var videoToSave: Data?
    /// Making a poll.
    @State private var makingPoll = false
    /// Which pinned message the bar under the header shows: 0 is the newest pin.
    @State private var pinAt = 0
    @FocusState private var focused: Bool

    /// How far a swipe has to travel before letting go starts a reply.
    private let replyThreshold: CGFloat = 56

    var body: some View {
        // Only a chat of the persona you're using now: never show one identity's chat (and its composer) while another
        // is active, or what you write would go out as someone you don't think you are.
        if let c = model.conversation(id), model.belongsHere(c) {
            VStack(spacing: 0) {
                // Each part is a view of its own (`ScreenPart`), so this screen never takes more than a little of the stack.
                ScreenPart { header(c) }
                ScreenPart { pinnedBar(c) }
                if finding { ScreenPart { findBar(c) }.transition(.move(edge: .top).combined(with: .opacity)) }
                ScreenPart { strangerBar(c) }
                ScreenPart { verifyPrompt(c) }
                ScreenPart { messages(c) }
                if model.canPost(in: c) {
                    ScreenPart { composer(c) }
                } else if c.isOldFormat || c.shared?.gone == true || model.peerNeedingUpdate(in: c) != nil {
                    // Only when something is wrong. Someone who just can't post here (a follower, a member while only
                    // admins post, or someone still being added) sees the chat with no bar, as in other apps.
                    ReadOnlyBar(kind: c.kind, announcements: c.isAnnouncements, oldFormat: c.isOldFormat, needsUpdate: model.peerNeedingUpdate(in: c), reason: model.cantPostReason(in: c))
                }
            }
            .overlay { if let lifted { focus(lifted, in: c) } }
            .saveWarning(isPresented: Binding(get: { videoToSave != nil }, set: { if !$0 { videoToSave = nil } }), kind: "video") {
                if let clip = videoToSave { saveVideo(clip) }
            }
            .overlay(alignment: .top) {
                if let saveNotice {
                    Label(saveNotice.text, systemImage: saveNotice.symbol)
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.text)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(.regularMaterial, in: .capsule)
                        .padding(.top, 70)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            // Fills the whole screen, keyboard or not, so the background doesn't jump when it opens.
            .background { ChatBackdrop(background: model.data.chatBackground.with(c.backdrop), theme: model.theme).equatable().ignoresSafeArea() }
            .onAppear {
                takeFind(c)
                // What was being written here when the chat was left, or Pulshade locked over it.
                if draft.isEmpty { draft = model.draft(for: id) }
                model.openConversation = id
                model.markRead(id)
                model.readySendLane(for: id)
                #if DEBUG
                // Screenshots: PULSHADE_DEMO_INFO=1 opens the chat's details.
                if AppModel.demoRequested, ProcessInfo.processInfo.environment["PULSHADE_DEMO_INFO"] != nil { showInfo = true }
                #endif
                #if os(iOS)
                KeyboardDismisser.shared.enabled = false
                #endif
            }
            .onDisappear {
                if model.openConversation == id { model.openConversation = nil }
                ReplySwipeZones.shared.frames = [:]
                recorder.cancel()
                previewTask?.cancel()
                #if os(iOS)
                KeyboardDismisser.shared.enabled = true
                #endif
            }
            .onChange(of: c.messages.count) { model.markRead(id) }
            .onChange(of: model.chatFind) { takeFind(c) }
            .onChange(of: findText) { search(c, keeping: nil) }
            .onChange(of: swiping) { _, held in
                guard !held else { return }
                // A moment later: a swipe that did end has by then been dealt with where it ended.
                DispatchQueue.main.async {
                    guard !swiping else { return }
                    scrollTrack.swipeTaken = nil
                    if swipe != nil { withAnimation(.snappy(duration: 0.25)) { swipe = nil } }
                }
            }
            .sheet(isPresented: $showInfo) { ConversationInfo(id: id) }
            .sheet(isPresented: $scheduling) {
                ScheduleSheet(text: draft.trimmingCharacters(in: .whitespacesAndNewlines)) { date in
                    guard model.schedule(draft, at: date, in: id) else { return }
                    Haptics.snap()
                    draft = ""
                    picks = []
                    draftPreview = nil
                    dismissedPreview = nil
                    previewTask?.cancel()
                }
                .presentationDetents([.medium, .large])
            }
            .alert("Anonymous voice note not sent", isPresented: Binding(get: { anonymousProblem != nil },
                                                                          set: { if !$0 { anonymousProblem = nil } })) {
                Button("OK", role: .cancel) { anonymousProblem = nil }
            } message: {
                Text(anonymousProblem ?? "")
            }
            .sheet(item: $profileOf) { MemberProfileSheet(fingerprint: $0.fingerprint, conversation: id) }
            .sheet(item: $infoFor) { m in MessageInfoSheet(message: m.id, conversation: id) }
            .sheet(item: $forwarding) { m in
                ForwardSheet(message: m, from: id).presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $quickSending) {
                QuickSendSheet(conversation: id).presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $makingPoll) {
                PollComposer { question, options, multiple in
                    guard model.sendPoll(question: question, options: options, multiple: multiple, in: id) else { return false }
                    Haptics.snap()
                    return true
                }
                .presentationDetents([.large])
            }
            // The bar starts again from the newest pin whenever the pins change.
            .onChange(of: c.pins) { pinAt = 0 }
        }
    }

    // MARK: Pinned messages

    /// The bar under the header: one pinned message at a time, newest first. A tap goes to it, and the bar moves on to
    /// the pin before it (round to the newest again after the oldest).
    @ViewBuilder private func pinnedBar(_ c: Conversation) -> some View {
        let pins = c.pinnedMessages
        if !pins.isEmpty {
            let at = min(pinAt, pins.count - 1)
            let message = c.messages.first { $0.id == pins[at].id }
            PinnedBar(snippet: message.map(AppModel.snippet(of:)) ?? "Message", position: at + 1, count: pins.count) {
                Haptics.tick()
                jumpRequest = pins[at].id
                pinAt = (at + 1) % pins.count
            }
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    // MARK: Search in this chat

    /// Takes a request to open the search (from the chat's details, or a message picked in the chat list's search).
    private func takeFind(_ c: Conversation) {
        guard let ask = model.chatFind, ask.conversation == id else { return }
        model.chatFind = nil
        withAnimation(.snappy(duration: 0.25)) { finding = true }
        findText = ask.query
        search(c, keeping: ask.target)
        if let target = ask.target {
            // A moment later, once the list is there to scroll.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { jumpRequest = target }
        } else {
            findFocused = true
        }
    }

    /// Finds the messages with the words in them and goes to the newest, or stays on `keeping` if it is one of them.
    private func search(_ c: Conversation, keeping: UUID?) {
        findHits = ChatFind.hits(findText, in: c.messages) { model.foldedAsBlocked($0, in: c) && !shownBlocked.contains($0.id) }
        if let keeping, let at = findHits.firstIndex(of: keeping) {
            findAt = at
        } else {
            findAt = max(0, findHits.count - 1)
            if finding, let last = findHits.last { jumpRequest = last }
        }
    }

    private func step(_ by: Int) {
        guard !findHits.isEmpty else { return }
        findAt = (findAt + by + findHits.count) % findHits.count
        Haptics.tick()
        jumpRequest = findHits[findAt]
    }

    private func findBar(_ c: Conversation) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.faint)
                TextField("", text: $findText, prompt: Text("Search this chat").foregroundStyle(Ink.faint))
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .foregroundStyle(Ink.text)
                    .focused($findFocused)
                    .submitLabel(.search)
                    .onSubmit { step(-1) }
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                if !findText.isEmpty {
                    Text(findHits.isEmpty ? "None" : "\(findHits.count - findAt) of \(findHits.count)")
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.faint)
                        .accessibilityLabel(findHits.isEmpty ? "No messages found" : "Message \(findHits.count - findAt) of \(findHits.count), newest first")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Ink.raised, in: .rect(cornerRadius: 10, style: .continuous))
            // Up goes to older messages, down to newer, as they sit on the page.
            Button { step(-1) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(BarButtonStyle()).disabled(findHits.count < 2).accessibilityLabel("Older match")
            Button { step(1) } label: { Image(systemName: "chevron.down") }
                .buttonStyle(BarButtonStyle()).disabled(findHits.count < 2).accessibilityLabel("Newer match")
            Button("Done") {
                findFocused = false
                withAnimation(.snappy(duration: 0.25)) { finding = false }
                findText = ""
                findHits = []
            }
            .buttonStyle(.plain)
            .font(.system(size: 15, weight: .semibold)).foregroundStyle(theme.accent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Ink.base)
        .overlay(alignment: .bottom) { Rectangle().fill(Ink.line).frame(height: 1) }
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    // MARK: Header

    private func header(_ c: Conversation) -> some View {
        ZStack {
            // The name sits in the middle of the bar, whatever is on either side.
            Button { showInfo = true } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 5) {
                        Text(c.title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Ink.text)
                            .lineLimit(1)
                        if c.isAnnouncements { Image(systemName: "checkmark.seal.fill").font(.system(size: 11)).foregroundStyle(theme.accent) }
                        if c.kind == .direct, model.contact(c.members.first ?? "")?.verified == true {
                            Image(systemName: "checkmark.seal.fill").font(.system(size: 11)).foregroundStyle(theme.accent)
                        }
                        if c.kind == .direct, let peer = model.contact(c.members.first ?? "", in: c.persona),
                           let badge = model.nameBadge(of: peer), let item = model.collectibleList?.item(badge.item) {
                            CollectibleArt(item: item, size: 20, animated: false)
                                .frame(width: 20, height: 20)
                                .accessibilityLabel("\(item.name) #\(badge.serial)")
                        }
                    }
                    let here = c.kind == .direct && c.members.first.map(model.isOnline) == true
                    let waitingSince = c.kind == .direct ? c.members.first.flatMap(model.keysPendingSince) : nil
                    // New keys are on their way: messages queue and go by themselves, so nothing is said for the first
                    // few minutes, and then only a quiet "Sending soon".
                    TimelineView(.periodic(from: .now, by: 30)) { timeline in
                        let slow = waitingSince.map { timeline.date.timeIntervalSince($0) > AppModel.keysQuietFor } ?? false
                        Group {
                            if slow {
                                Label("Sending soon", systemImage: "clock").labelStyle(.titleAndIcon)
                            } else {
                                Text(here ? "Online" : subtitle(c))
                            }
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(here && !slow ? OnlineDot.color : Ink.faint)
                        .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 96)
            .accessibilityLabel("\(c.title), details")

            HStack(spacing: 8) {
                Button { dismiss() } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(BarButtonStyle())
                    .accessibilityLabel("Back")
                // Their picture beside the back button: an unwatched story opens first (the picture does that itself),
                // otherwise their profile. A group's or channel's own picture still opens full size.
                let picture = c.avatar ?? (c.kind == .direct ? model.contact(c.members.first ?? "", in: c.persona)?.avatar : nil)
                Button {
                    if c.kind != .direct, let picture { headerPicture = picture } else { showInfo = true }
                } label: {
                    Avatar(image: picture, seed: c.kind == .direct ? (c.members.first ?? "") : c.id.uuidString,
                           size: 34, symbol: c.kind == .direct ? nil : c.kind.symbol)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(c.kind != .direct && picture != nil ? "\(c.title), picture" : "\(c.title), profile")
                Spacer(minLength: 0)
                if let burner = model.burner(c.persona), let at = burner.burnsAt {
                    HStack(spacing: 5) {
                        Image(systemName: "flame.fill")
                        Text(at, style: .timer).monospacedDigit()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Burn.gradient)
                    .padding(.horizontal, 10).frame(height: 28)
                    .glass(8)
                    .help("This burner destroys itself when the timer ends")
                }
                if c.kind == .direct, let peer = c.members.first, model.contact(peer, in: c.persona) != nil {
                    Button { model.startCall(with: peer, persona: c.persona) } label: { Image(systemName: "phone.fill") }
                        .buttonStyle(BarButtonStyle())
                        .disabled(model.call != nil)
                        .help("Call")
                        .accessibilityLabel("Call")
                }
                if c.kind == .direct || (c.kind == .group && !c.isOldFormat) { TimerMenu(conversation: c) }
                // The relay indicator only speaks up when something is wrong.
                if model.link != .online { LinkBadge() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(Ink.base)
        .overlay(alignment: .bottom) { Rectangle().fill(Ink.line).frame(height: 1) }
        .modifier(ImageViewerCover(isPresented: Binding(get: { headerPicture != nil }, set: { if !$0 { headerPicture = nil } }),
                                   data: headerPicture ?? Data()))
    }

    /// For a friend added in the last two weeks and not verified yet: a short line asking to compare the Pulse check, the
    /// one thing that proves nobody stood in the middle when you connected. Put away until the app is next opened, and gone
    /// for good once verified.
    /// Someone not in your contacts: a message request to take or turn down, or a chat you started that they haven't
    /// opened yet, or simply a way to add them.
    @ViewBuilder private func strangerBar(_ c: Conversation) -> some View {
        if c.kind == .direct, let fp = c.members.first, let peer = model.contact(fp, in: c.persona), !peer.isSelf,
           c.isRequest == true || peer.hidden || peer.awaitingAcceptance {
            VStack(alignment: .leading, spacing: 8) {
                Text(c.isRequest == true
                     ? "\(model.displayName(fp)) isn't in your contacts. They won't know you've read this until you reply."
                     : peer.awaitingAcceptance
                        ? "What you write goes once \(model.displayName(fp))'s app opens the chat."
                        : "\(model.displayName(fp)) isn't in your contacts.")
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 18) {
                    if peer.hidden {
                        Button("Add to contacts") { withAnimation(.snappy) { model.addToContacts(fp, persona: c.persona) } }
                            .foregroundStyle(theme.accent)
                    }
                    if c.isRequest == true {
                        Button("Accept") { withAnimation(.snappy) { model.acceptMessageRequest(c.id) } }
                            .foregroundStyle(theme.accent)
                        Button("Delete") { model.declineMessageRequest(c.id) }
                            .foregroundStyle(Ink.dim)
                    }
                    if peer.hidden || c.isRequest == true {
                        Button("Block") { confirmingBlock = true }
                            .foregroundStyle(Color.red)
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.raised)
            .overlay(alignment: .bottom) { Rectangle().fill(Ink.line).frame(height: 1) }
            .transition(.move(edge: .top).combined(with: .opacity))
            .confirmationDialog("Block \(model.displayName(fp))?", isPresented: $confirmingBlock, titleVisibility: .visible) {
                Button("Block", role: .destructive) { model.blockContact(fp, persona: c.persona) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("They can't reach you again, and this chat goes.")
            }
        }
    }

    @ViewBuilder private func verifyPrompt(_ c: Conversation) -> some View {
        if c.kind == .direct, let fp = c.members.first, model.heldDevices(of: fp, persona: c.persona) > 0 {
            // A device their account added while "ask before new devices" is on: your messages wait for it until you say.
            HStack(spacing: 10) {
                Image(systemName: "iphone.gen3").foregroundStyle(Color.orange)
                Text("\(model.displayName(fp)) set up PULSHADE again, on a new phone or after reinstalling. Nothing goes to it or is shown from it until you allow it. Not sure? Ask them another way first.")
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Allow") { confirmingAllow = true }
                    .font(.system(size: 13, weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.accent)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Ink.raised)
            .overlay(alignment: .bottom) { Rectangle().fill(Ink.line).frame(height: 1) }
            .transition(.move(edge: .top).combined(with: .opacity))
            .confirmationDialog("Let \(model.displayName(fp))'s new phone have your messages?", isPresented: $confirmingAllow, titleVisibility: .visible) {
                Button("Allow") { withAnimation(.snappy) { model.allowHeldDevices(of: fp, persona: c.persona) } }
                Button("Not yet", role: .cancel) {}
            } message: {
                Text("Only allow it if they told you it's theirs.")
            }
        } else if c.kind == .direct, let fp = c.members.first, let peer = model.contact(fp, in: c.persona),
           !peer.verified, !peer.isSelf, !peer.hidden, Date().timeIntervalSince(peer.addedAt) < 14 * 86_400,
           !model.verifyPromptDismissed.contains(fp) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.shield").foregroundStyle(theme.accent)
                Text("Compare your Pulse check with \(model.displayName(fp)) to be sure it's really them.")
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Compare") { verifying = true }
                    .font(.system(size: 13, weight: .semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(theme.accent)
                Button { withAnimation(.snappy) { _ = model.verifyPromptDismissed.insert(fp) } } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Ink.faint)
                    .accessibilityLabel("Not now")
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Ink.raised)
            .overlay(alignment: .bottom) { Rectangle().fill(Ink.line).frame(height: 1) }
            .sheet(isPresented: $verifying) { PulseCheckView(fingerprint: fp, persona: c.persona) }
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    private func subtitle(_ c: Conversation) -> String {
        switch c.kind {
        case .direct: "End-to-end encrypted"
        case .group: "\(c.members.count + 1) members"
        case .channel where c.isAnnouncements: "@\(Announcement.handle) · Official"
        case .channel: c.amAdmin ? counted(model.followers(of: c).count, "follower") : "Channel"
        case .broadcast: "Broadcast to \(c.members.count)"
        }
    }

    // MARK: Messages

    /// One message's bubble. The copy lifted over the chat (`focus`) is drawn by the same code, with nothing to tap.
    private func bubble(_ m: Message, prev: Message?, next: Message?, in c: Conversation, unsent: Set<UUID>,
                        proxy: ScrollViewProxy?, copy: Bool = false) -> Bubble {
        Bubble(message: m, kind: c.kind,
               senderName: m.isMine ? nil : model.displayName(m.sender),
               senderAvatar: m.isMine ? nil : model.contact(m.sender)?.avatar,
               tint: model.signature(m.sender),
               quoteAuthor: m.reply.flatMap { $0.author.isEmpty ? nil : ($0.author == "me" ? "You" : model.displayName($0.author)) },
               first: prev?.sender != m.sender || prev?.isSystem == true,
               last: next?.sender != m.sender,
               canReact: c.kind != .broadcast,
               highlighted: !copy && flash == m.id,
               swipe: !copy && swipe?.id == m.id ? swipe?.dx ?? 0 : 0,
               react: { model.react($0, to: m.id, in: id) },
               reply: { startReply(m) },
               getMedia: { model.getMediaAnyway(messageID: m.id, in: id) },
               unsend: { model.unsend(m.id, in: id) },
               jump: { target in if let proxy { jump(to: target, proxy: proxy) } },
               notSent: unsent.contains(m.id),
               retry: { model.retrySend(m.id, in: id) },
               canForward: model.canForward(m, in: c),
               canCopy: model.canCopy(m),
               forward: { forwarding = m },
               pinned: c.isPinned(m.id),
               canPin: model.canPin(in: c),
               togglePin: { model.setPinned(!c.isPinned(m.id), message: m.id, in: id) },
               canVote: m.poll != nil && model.canVote(in: c),
               countedPoll: m.poll.map(c.counted),
               pollNote: m.poll == nil ? nil : model.peerNeedingUpdateToVote(in: c).map { "\($0) needs to update Pulshade to vote" },
               vote: { model.vote($0, on: m.id, in: id) },
               info: { infoFor = m },
               openSender: { profileOf = MemberRef(fingerprint: m.sender) },
               lift: copy ? nil : { frame in
                   guard lifted == nil, swipe == nil else { return }
                   lifted = LiftedMessage(id: m.id, frame: frame)
               },
               isLifted: !copy && lifted?.id == m.id)
    }

    /// The held message over the blurred chat, with its reactions and what can be done with it.
    @ViewBuilder private func focus(_ held: LiftedMessage, in c: Conversation) -> some View {
        if let i = c.messages.firstIndex(where: { $0.id == held.id }) {
            let m = c.messages[i]
            let unsent = model.unsentMessages
            MessageFocus(frame: held.frame,
                         lead: !m.isMine && c.kind == .group ? 34 : 0,
                         mine: m.isMine,
                         current: m.reactions["me"],
                         canReact: c.kind != .broadcast,
                         actions: focusActions(m, in: c, notSent: unsent.contains(m.id)),
                         content: AnyView(bubble(m, prev: i > 0 ? c.messages[i - 1] : nil,
                                                 next: i + 1 < c.messages.count ? c.messages[i + 1] : nil,
                                                 in: c, unsent: unsent, proxy: nil, copy: true)),
                         react: { model.react($0, to: m.id, in: id) },
                         close: { lifted = nil })
                .transition(.identity)
        }
    }

    private func saveVideo(_ clip: Data) {
        Task {
            let outcome = await VideoSaver.save(clip)
            if outcome == .saved { Haptics.tick() }
            guard let said = VideoSaver.notice(outcome) else { return }
            withAnimation(.snappy) { saveNotice = said }
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeOut) { saveNotice = nil }
        }
    }

    private func focusActions(_ m: Message, in c: Conversation, notSent: Bool) -> [MessageFocus.Action] {
        var actions: [MessageFocus.Action] = []
        if notSent && m.isMine {
            actions.append(.init(title: "Try sending again", symbol: "arrow.clockwise") { model.retrySend(m.id, in: id) })
        }
        actions.append(.init(title: "Reply", symbol: "arrowshape.turn.up.left") { startReply(m) })
        if model.canForward(m, in: c) {
            actions.append(.init(title: "Forward", symbol: "arrowshape.turn.up.right") { forwarding = m })
        }
        if let wallet = Bubble.wallet(in: m) {
            actions.append(.init(title: "Copy address", symbol: "doc.on.doc") { copyToClipboard(wallet.address, clearAfter: 120) })
        } else if !m.text.isEmpty, model.canCopy(m) {
            actions.append(.init(title: "Copy", symbol: "doc.on.doc") { copyToClipboard(m.text, clearAfter: 60) })
        }
        if m.isVideo, model.hasVideo(for: m), model.canCopy(m) {
            actions.append(.init(title: "Save video", symbol: "arrow.down.to.line") {
                guard let clip = model.videoData(for: m), !clip.isEmpty else { return }
                if model.data.security.warnBeforeSaving { videoToSave = clip } else { saveVideo(clip) }
            })
        }
        if model.canPin(in: c) {
            let pinned = c.isPinned(m.id)
            actions.append(.init(title: pinned ? "Unpin" : "Pin", symbol: pinned ? "pin.slash" : "pin") {
                model.setPinned(!pinned, message: m.id, in: id)
            })
        }
        if m.isMine {
            actions.append(.init(title: "Info", symbol: "info.circle") { infoFor = m })
            actions.append(.init(title: "Unsend for everyone", symbol: "trash", destructive: true) { model.unsend(m.id, in: id) })
        }
        return actions
    }

    private func messages(_ c: Conversation) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if c.messages.isEmpty && c.isAnnouncements {
                        Constellation(symbol: "megaphone", text: "News from PULSHADE shows up here")
                            .padding(.top, 120)
                    } else if c.messages.isEmpty {
                        Constellation(symbol: "lock", text: "Messages here are end-to-end encrypted")
                            .padding(.top, 120)
                    }
                    let unsent = model.unsentMessages
                    let start = max(0, c.messages.count - shown)
                    if start > 0 {
                        // Reaching it brings the page before; a tap does too, should reaching it ever not.
                        Button { showEarlier(c, proxy: proxy) } label: {
                            Text("Earlier messages")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Ink.dim)
                                .padding(.horizontal, 12).frame(height: 28)
                                .background(Ink.raised.opacity(0.92), in: .capsule)
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 8)
                        .onAppear { showEarlier(c, proxy: proxy) }
                    }
                    ForEach(Array(zip(c.messages.indices[start...], c.messages[start...])), id: \.1.id) { i, m in
                        let prev = i > 0 ? c.messages[i - 1] : nil
                        let next = i + 1 < c.messages.count ? c.messages[i + 1] : nil
                        // One view per message, its day marker inside it, so the list measures and moves each row
                        // as a whole instead of rows that come and go beside it.
                        VStack(spacing: 0) {
                            // Either way: an old message that arrived late says when it is from, and so does what follows it.
                            if prev.map({ abs(m.date.timeIntervalSince($0.date)) > 3600 }) ?? true {
                                DayPill(date: m.date).padding(.vertical, 14)
                            }
                            if m.isSystem {
                                SystemPill(text: m.text).padding(.vertical, 8)
                            } else if model.foldedAsBlocked(m, in: c), !shownBlocked.contains(m.id) {
                                BlockedFold(name: model.blockedName(m.sender)) {
                                    withAnimation(.snappy) { _ = shownBlocked.insert(m.id) }
                                }
                                .padding(.vertical, 4)
                            } else {
                                bubble(m, prev: prev, next: next, in: c, unsent: unsent, proxy: proxy)
                                    .equatable()
                            }
                        }
                        .id(m.id)
                        .modifier(NewestRow(id: m.id, watched: next == nil, track: scrollTrack))
                        .modifier(PhoneSwipe(enabled: !m.isSystem, gesture: swipeGesture(for: m)))
                        .transition(messageTransition)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 16)
                TypingDots(names: model.typers(in: id).map(model.displayName))
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    .id("typing")
                Color.clear.frame(height: 1).id("end")
            }
            .scrollIndicators(.automatic)
            // The chat holds still while a message is swiped, instead of sliding up and down under the finger.
            .scrollDisabled(swipe != nil)
            // Opens at the newest message, and a short chat sits at the bottom like any messenger.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            // Following the bottom, like other messengers: whenever the chat or its window changes size (a new
            // message, the three dots, the keyboard, the text box growing as you type, a photo measured late) and
            // you were at or near the newest message, it moves down with it. Scrolled up to read, it stays where you
            // are. Never while your finger is on it. This is the one place that moves the chat on its own, so
            // nothing fights it.
            .onScrollGeometryChange(for: ScrollShape.self) {
                ScrollShape(content: $0.contentSize.height, container: $0.containerSize.height, bottom: $0.visibleRect.maxY)
            } action: { old, new in
                scrollTrack.distance = new.content - new.bottom
                guard new.content != old.content || new.container != old.container, !scrollTrack.touching else { return }
                let wasNear = old.content - old.bottom < 120
                guard pinnedToEnd || wasNear else { return }
                // Already there: nothing to move. And never more than a set number of moves a second, so rows whose
                // measured height keeps changing (each move measuring more of them) can't keep the chat busy forever.
                let now = Date()
                guard scrollTrack.distance > 0.5, scrollTrack.mayFollow(at: now) else { return }
                // Rows are only measured as they come into view, so a chat that has just opened settles from a guess:
                // straight there, not in a glide. The same while an earlier glide is still running, so glides don't
                // pile up on each other.
                if opening || now < scrollTrack.glidingUntil {
                    proxy.scrollTo("end", anchor: .bottom)
                } else {
                    scrollTrack.glidingUntil = now.addingTimeInterval(0.25)
                    withAnimation(.smooth(duration: 0.25)) { proxy.scrollTo("end", anchor: .bottom) }
                }
                settleAtEnd(proxy)
            }
            .onAppear {
                opening = true
                DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { opening = false }
            }
            .onScrollGeometryChange(for: Bool.self) { $0.contentSize.height - $0.visibleRect.maxY > 320 } action: { _, far in
                if showJumpDown != far { withAnimation(.snappy(duration: 0.2)) { showJumpDown = far } }
                if !far { unreadBelow = 0 }
            }
            .onScrollPhaseChange { old, new in
                scrollTrack.touching = new == .interacting || new == .decelerating
                if new == .interacting {
                    opening = false
                    scrollTrack.settleTurn += 1
                }
                if new == .interacting, pinnedToEnd { pinnedToEnd = false }
                if new == .idle, old == .interacting || old == .decelerating {
                    let near = scrollTrack.distance < 80
                    if pinnedToEnd != near { pinnedToEnd = near }
                }
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            .onTapGesture { focused = false }
            #endif
            .onChange(of: id) { shown = Self.page }
            .onChange(of: jumpRequest) { _, target in
                guard let target else { return }
                jumpRequest = nil
                jump(to: target, proxy: proxy)
            }
            .onChange(of: c.messages.count) { old, new in
                // The page grows with what arrives, so nothing drops off its top while you read.
                if new > old, old > 0 { shown += new - old }
                guard new > old, let last = c.messages.last else { return }
                // A knock as your own message goes onto the page, and the lightest tick for one that comes in while
                // you're in a one-to-one chat. Not in groups, where they'd never stop.
                if old > 0, !last.isSystem {
                    if last.isMine { Haptics.snap() } else if c.kind == .direct, !c.muted { Haptics.tick() }
                }
                // Near the bottom, following it (above) brings a new message into view. Scrolled up to read, it
                // waits below with a count, except your own, which always takes you down to it: even if the chat was
                // still gliding from your finger as you sent it.
                if last.isMine {
                    scrollTrack.touching = false
                    unreadBelow = 0
                    if !pinnedToEnd {
                        pinnedToEnd = true
                        withAnimation(.smooth(duration: 0.3)) { proxy.scrollTo("end", anchor: .bottom) }
                    }
                    settleAtEnd(proxy)
                } else if pinnedToEnd {
                    settleAtEnd(proxy)
                } else if !last.isSystem {
                    unreadBelow += 1
                }
            }
            .overlay(alignment: .bottomTrailing) {
                // Only once you've scrolled up yourself: while the chat follows the bottom it can be far from it for
                // a moment (a tall photo arriving, a chat still settling as it opens), and the button flashed up.
                if showJumpDown && !pinnedToEnd {
                    Button {
                        pinnedToEnd = true
                        unreadBelow = 0
                        withAnimation(.smooth(duration: 0.35)) { proxy.scrollTo("end", anchor: .bottom) }
                        settleAtEnd(proxy, after: 0.45)
                    } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Ink.text)
                                .frame(width: 40, height: 40)
                                .background(Ink.raised, in: .circle)
                                .overlay(Circle().strokeBorder(Ink.line))
                                .shadow(color: .black.opacity(0.18), radius: 4, y: 1)
                            if unreadBelow > 0 {
                                Text(unreadBelow > 99 ? "99+" : "\(unreadBelow)")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Ink.onAccent)
                                    .padding(.horizontal, 5).frame(minWidth: 18, minHeight: 18)
                                    .background(theme.accent, in: .capsule)
                                    .offset(x: 6, y: -6)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 14).padding(.bottom, 12)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                    .accessibilityLabel(unreadBelow > 0 ? "Scroll to latest, \(unreadBelow) new" : "Scroll to latest")
                }
            }
        }
    }

    /// Makes sure the newest message really is in view once the chat has had time to come to rest, and brings it there
    /// if not. The chat's own height is partly a guess (rows out of view aren't measured), so it can believe it is at
    /// the bottom with the newest message still below the edge: this asks the message itself where it is. Called off by
    /// a finger on the chat, or by the chat going somewhere else.
    private func settleAtEnd(_ proxy: ScrollViewProxy, after delay: Double = 0.35, tries: Int = 3) {
        scrollTrack.settleTurn += 1
        let turn = scrollTrack.settleTurn
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard scrollTrack.settleTurn == turn, !scrollTrack.touching,
                  let last = model.conversation(id)?.messages.last?.id else { return }
            if !pinnedToEnd { pinnedToEnd = true }
            let cutOff = scrollTrack.newest != last || scrollTrack.newestBelow > 1
            guard cutOff || scrollTrack.distance > 1 else { return }
            // To the message first, which has the chat measure it, then the last bit of space under it.
            if cutOff { proxy.scrollTo(last, anchor: .bottom) }
            DispatchQueue.main.async {
                guard scrollTrack.settleTurn == turn else { return }
                proxy.scrollTo("end", anchor: .bottom)
                if tries > 1 { settleAtEnd(proxy, after: 0.15, tries: tries - 1) }
            }
        }
    }

    /// Lays out the page of messages before the ones showing, keeping the message that was at the top where it is.
    private func showEarlier(_ c: Conversation, proxy: ScrollViewProxy) {
        // Not while the chat is still settling at the bottom as it opens: its top can pass through view for a moment.
        guard !opening, !bringingEarlier, shown < c.messages.count else { return }
        let first = c.messages[c.messages.count - shown].id
        bringingEarlier = true
        pinnedToEnd = false
        scrollTrack.settleTurn += 1
        shown += Self.page
        DispatchQueue.main.async {
            proxy.scrollTo(first, anchor: .top)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { bringingEarlier = false }
        }
    }

    private func jump(to target: UUID, proxy: ScrollViewProxy) {
        scrollTrack.settleTurn += 1
        pinnedToEnd = false
        // A message from before the page that's laid out: lay out back to it first.
        if let c = model.conversation(id), let at = c.messages.firstIndex(where: { $0.id == target }),
           at < c.messages.count - shown {
            shown = c.messages.count - at + 20
            DispatchQueue.main.async { jump(to: target, proxy: proxy) }
            return
        }
        withAnimation(.smooth(duration: 0.35)) { proxy.scrollTo(target, anchor: .center) }
        withAnimation(.easeOut(duration: 0.2)) { flash = target }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
            withAnimation(.easeOut(duration: 0.6)) { if flash == target { flash = nil } }
        }
    }

    private func startReply(_ message: Message) {
        withAnimation(.snappy(duration: 0.25)) { replyingTo = message }
        focused = true
    }

    /// On iPhone: drag a message sideways to reply, towards the middle of the screen: your own to the left, someone
    /// else's to the right. (Over their messages the swipe back from anywhere gives way to it, see `ReplySwipeZones`;
    /// from the screen's left edge it is always "go back".)
    private func swipeGesture(for message: Message) -> some Gesture {
        let way: CGFloat = message.isMine ? -1 : 1
        return DragGesture(minimumDistance: 14, coordinateSpace: .global)
            .updating($swiping) { _, held, _ in held = true }
            .onChanged { value in
                // Decided once, as the drag starts: sideways and the right way for this message, it is a reply swipe
                // until the finger lifts, however it wanders after; anything else is the chat scrolling (or, from the
                // left edge, going back), and never becomes one part-way.
                if scrollTrack.swipeTaken == nil {
                    scrollTrack.swipeTaken = lifted == nil && value.translation.width * way > 0
                        && abs(value.translation.width) > abs(value.translation.height) * 1.4
                        && value.startLocation.x > 28
                }
                guard scrollTrack.swipeTaken == true else { return }
                // The message follows the finger, then gives less and less past the point where letting go replies.
                let raw = max(0, value.translation.width * way)
                let give = replyThreshold + 8
                let pulled = min(96, raw < give ? raw : give + (raw - give) * 0.25)
                // A tick on crossing that point, either way, so you can feel when to let go.
                if (abs(swipe?.dx ?? 0) >= replyThreshold) != (pulled >= replyThreshold) { Haptics.tick() }
                swipe = (message.id, pulled * way)
            }
            .onEnded { _ in
                let taken = scrollTrack.swipeTaken == true
                scrollTrack.swipeTaken = nil
                if taken, let swipe, swipe.id == message.id, abs(swipe.dx) >= replyThreshold, !message.isSystem { startReply(message) }
                withAnimation(.snappy(duration: 0.25)) { swipe = nil }
            }
    }

    // MARK: Composer

    /// What's typed after the last "@" when it starts a word, for picking someone to mention. Nil when not typing one.
    private var mentionQuery: String? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex, !draft[draft.index(before: at)].isWhitespace { return nil }
        let query = String(draft[draft.index(after: at)...])
        return query.count > 30 || query.contains(where: \.isNewline) ? nil : query
    }

    private func mentionSuggestions(_ c: Conversation) -> [Contact] {
        guard let query = mentionQuery else { return [] }
        let all = model.mentionable(in: c)
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return Array(all.prefix(5)) }
        let starts = all.filter { $0.displayName.localizedCaseInsensitiveContains(q) && $0.displayName.lowercased().hasPrefix(q.lowercased()) }
        let rest = all.filter { c in c.displayName.localizedCaseInsensitiveContains(q) && !starts.contains { $0.fingerprint == c.fingerprint } }
        return Array((starts + rest).prefix(5))
    }

    private func pick(_ contact: Contact) {
        guard let at = draft.lastIndex(of: "@") else { return }
        draft = String(draft[..<at]) + "@" + contact.displayName + " "
        picks.removeAll { $0.fingerprint == contact.fingerprint }
        picks.append((contact.fingerprint, contact.displayName))
    }

    /// The text box with its buttons: attach on the left, the microphone or send on the right.
    private func writingBar(_ c: Conversation) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            // Camera, files and pinned items behind one pulse button, so the text box gets the room.
            // Pinned only shows when there's something pinned to send.
            AttachMenu(hasPinned: !(model.activeProfile.links ?? []).isEmpty || !(model.activeProfile.notes ?? []).isEmpty,
                       camera: { takingPhoto = true },
                       library: chooseMedia,
                       file: { choosingFile = true },
                       poll: model.canPoll(in: c) ? { focused = false; makingPoll = true } : nil,
                       pinned: { quickSending = true })

            TextField("", text: $draft, prompt: Text(placeholder(c)).foregroundStyle(Ink.faint), axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: Bubble.textSize))
                .lineLimit(1...6)
                // Autocorrect learns what you type and keeps it outside Pulshade's encryption.
                .autocorrectionDisabled()
                .focused($focused)
                .padding(.leading, 16)
                .padding(.trailing, 16)
                .padding(.vertical, 9)
                .frame(minHeight: Self.barHeight)
                // Round ends, like other messengers: a pill on one line, softly rounded as it grows.
                .background(Ink.raised, in: .rect(cornerRadius: Self.barHeight / 2, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Self.barHeight / 2, style: .continuous)
                        .strokeBorder(focused ? theme.accent.opacity(0.45) : Ink.line)
                }
                .animation(.easeOut(duration: 0.15), value: focused)
                .onSubmit(send)
                #if os(iOS)
                // Pasted text keeps its paragraphs and lists (PastedText).
                .onChange(of: focused, initial: true) { _, now in if now { ShapedPaste.attachToFocusedField() } }
                #endif
                .onChange(of: draft) { old, new in
                    // A draft put back as the chat opens isn't typing, and its link isn't visited again.
                    guard new != model.draft(for: id) else { return }
                    model.keepDraft(new, for: id)
                    if !new.isEmpty { model.noteTyping(in: id) }
                    refreshPreview(for: new, pasted: new.count - old.count >= 8)
                }

            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && videoDraft == nil {
                Button {
                    anonymise = false
                    Task { if !(await recorder.start()) { micProblem = "The recording couldn't start. Allow PULSHADE the microphone in Settings if it's off, then try again." } }
                } label: { Image(systemName: "mic") }
                    .buttonStyle(BarButtonStyle(size: Self.barHeight))
                    .help("Record a voice message")
                    .accessibilityLabel("Record voice note")
                    .transition(.opacity)
            } else {
                Button(action: send) { Image(systemName: "arrow.up") }
                    .buttonStyle(BarButtonStyle(prominent: true, size: Self.barHeight))
                    .keyboardShortcut(.return, modifiers: .command)
                    .accessibilityLabel("Send")
                    // Held: a plain text message can be set to go later.
                    .contextMenu {
                        if canSchedule {
                            Button { focused = false; scheduling = true } label: { Label("Send later…", systemImage: "clock") }
                        }
                    }
                    // A video still being made ready can't go yet.
                    .disabled(videoDraft?.preparing == true)
                    .opacity(videoDraft?.preparing == true ? 0.4 : 1)
                    .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.2), value: draft.isEmpty && attachments.isEmpty && videoDraft == nil)
    }

    private func composer(_ c: Conversation) -> some View {
        VStack(spacing: 8) {
            ScheduledBar(conversation: id)
            let suggestions = mentionSuggestions(c)
            if !suggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(suggestions, id: \.fingerprint) { person in
                        Button { pick(person) } label: {
                            HStack(spacing: 10) {
                                Text("@").foregroundStyle(theme.accent)
                                Text(person.displayName).foregroundStyle(Ink.text).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .font(.system(size: 14))
                            .padding(.horizontal, 12).padding(.vertical, 9)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Mention \(person.displayName)")
                    }
                }
                .background(Ink.raised, in: .rect(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.line) }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let replyingTo {
                ComposerContext(symbol: "arrowshape.turn.up.left.fill",
                                title: replyingTo.isMine ? "Replying to yourself" : "Replying to \(model.displayName(replyingTo.sender))",
                                detail: AppModel.snippet(of: replyingTo),
                                image: model.imageData(for: replyingTo)) {
                    withAnimation(.snappy(duration: 0.2)) { self.replyingTo = nil }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let draftPreview {
                ComposerContext(symbol: "link", title: draftPreview.title ?? draftPreview.site ?? "Link",
                                detail: draftPreview.site ?? draftPreview.url, image: draftPreview.image) {
                    dismissedPreview = draftPreview.url
                    withAnimation(.snappy(duration: 0.2)) { self.draftPreview = nil }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if !attachments.isEmpty || videoDraft != nil {
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        if let videoDraft {
                            VideoDraftTile(draft: videoDraft) {
                                videoTask?.cancel()
                                withAnimation(.snappy) { self.videoDraft = nil }
                            }
                        }
                        ForEach(Array(attachments.enumerated()), id: \.offset) { i, data in
                            if let img = PlatformImage(data: data) {
                                Image(platformImage: img).resizable().scaledToFill()
                                    .frame(width: 84, height: 84).clipShape(.rect(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Ink.line))
                                    .overlay(alignment: .topTrailing) {
                                        Button {
                                            // `i` comes from a ForEach snapshot; a second tap can outlive a removal.
                                            guard attachments.indices.contains(i) else { return }
                                            withAnimation(.snappy) { _ = attachments.remove(at: i) }
                                        } label: { Image(systemName: "xmark") }
                                            .buttonStyle(IconButtonStyle(size: 22)).offset(x: 6, y: -6)
                                            .accessibilityLabel("Remove photo")
                                    }
                            }
                        }
                    }
                    .padding(.top, 8).padding(.trailing, 8)
                }
                .scrollIndicators(.never)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.scale(scale: 0.8, anchor: .bottomLeading).combined(with: .opacity))
            }
            if anonymousWorking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Sending in a computer voice…").font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.dim)
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Ink.raised.opacity(0.95), in: .capsule)
                .frame(maxWidth: .infinity, alignment: .leading)
                .transition(.scale(scale: 0.8, anchor: .bottomLeading).combined(with: .opacity))
            }
            if recorder.isRecording {
                VStack(alignment: .leading, spacing: 8) {
                    AnonymiseChip(on: $anonymise)
                        .transition(.scale(scale: 0.6, anchor: .bottomLeading).combined(with: .opacity))
                    RecordingBar(recorder: recorder, cancel: { withAnimation(.snappy) { recorder.cancel() } }, send: sendVoice)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                ScreenPart { writingBar(c) }
            }
        }
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(Ink.base)
        .overlay(alignment: .top) { Rectangle().fill(Ink.line).frame(height: 1) }
        // A call has come in: the recording stops there, and what was said so far can still be sent.
        .onChange(of: model.call != nil) { _, calling in if calling { recorder.hold() } }
        .microphoneAlert($micProblem)
        .chatCamera(isPresented: $takingPhoto, room: max(0, 10 - attachments.count)) { photos in
            withAnimation(.snappy) { attachments = Array((attachments + photos).prefix(10)) }
        } filmed: { clip, zoom in
            prepareVideo(clip, zoom)
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.item]) { result in
            if case let .success(url) = result { pickedFile = url }
        }
        .confirmationDialog("Send file", isPresented: Binding(get: { pickedFile != nil }, set: { if !$0 { pickedFile = nil } }),
                            titleVisibility: .visible, presenting: pickedFile) { url in
            Button("Send as \"\(FileScrub.neutralName(for: url, type: Self.fileType(url)))\"") { sendPicked(url, keepName: false) }
            Button("Send as \"\(url.lastPathComponent)\"") { sendPicked(url, keepName: true) }
            Button("Cancel", role: .cancel) { pickedFile = nil }
        } message: { url in
            Text(Self.fileNote(url))
        }
        .alert("Some of it wasn't added", isPresented: Binding(get: { mediaNote != nil }, set: { if !$0 { mediaNote = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(mediaNote ?? "") }
        .alert("Can't send that file", isPresented: Binding(get: { model.fileProblem != nil }, set: { if !$0 { model.fileProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.fileProblem ?? "") }
        .animation(.snappy(duration: 0.25), value: videoDraft)
        .animation(.snappy(duration: 0.25), value: recorder.isRecording)
        .animation(.snappy(duration: 0.25), value: attachments.count)
        .animation(.snappy(duration: 0.25), value: replyingTo?.id)
        .animation(.snappy(duration: 0.25), value: draftPreview)
    }

    private func sendPicked(_ url: URL, keepName: Bool) {
        model.sendFile(url, keepName: keepName, replyTo: replyingTo, in: id)
        replyingTo = nil
        pickedFile = nil
    }

    static func fileType(_ url: URL) -> UTType? {
        (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? UTType(filenameExtension: url.pathExtension)
    }

    /// What a picked file gives away besides what's in it, said before it goes.
    static func fileNote(_ url: URL) -> String {
        let name = "Its own name stays on this device unless you choose to send it."
        switch FileScrub.kind(of: fileType(url)) {
        case .image:
            return "Pulshade removes the picture's hidden details (place, time, device) before it goes. " + name
        case .mayCarryDetails:
            return "Files can carry hidden details, such as an author or a location, which Pulshade can't remove. " + name
        case .plain:
            return name
        }
    }

    /// The height of the text box on one line, and of the round buttons beside it.
    static let barHeight: CGFloat = 40

    private func placeholder(_ c: Conversation) -> String {
        switch c.kind {
        case .direct, .group: "Message"
        case .channel: "Post to followers"
        case .broadcast: "Broadcast to \(c.members.count)"
        }
    }

    /// Builds a preview for the first link in the draft once it's whole: pasted in (eight or more characters at once, so a
    /// suggested word or the ".com" key doesn't count), or typed and followed by a space or a new line. A link still being typed is never fetched (each half-typed address would be visited along the way).
    private func refreshPreview(for text: String, pasted: Bool) {
        previewTask?.cancel()
        guard model.data.security.linkPreviews, LinkPreviews.available, let url = LinkPreviews.firstLink(in: text) else {
            if draftPreview != nil { draftPreview = nil }
            return
        }
        guard url.absoluteString != draftPreview?.url, url.absoluteString != dismissedPreview else { return }
        guard pasted || LinkPreviews.linkIsFinished(in: text) else { return }
        previewTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, let preview = await LinkPreviews.fetch(url), !Task.isCancelled,
                  LinkPreviews.firstLink(in: draft)?.absoluteString == preview.url else { return }
            draftPreview = preview
        }
    }

    /// Photos and a video from the library, picked together, go into the message being written like ones from the camera.
    private func chooseMedia() {
        let room = max(0, 10 - attachments.count)
        guard room > 0 || videoDraft == nil else {
            mediaNote = "This message already has 10 photos and a video. Send it, or remove some, to add more."
            return
        }
        ChatMediaPicker.present(limit: room + (videoDraft == nil ? 1 : 0), maxSide: 1600) { picked in
            var picked = picked
            let fits = min(picked.photos.count, max(0, 10 - attachments.count))
            picked.dropped += picked.photos.count - fits
            if fits > 0 {
                withAnimation(.snappy) { attachments += picked.photos.prefix(fits) }
            }
            if let clip = picked.clip { prepareVideo(clip, .none) }
            mediaNote = picked.note
        }
    }

    /// Shrinks a recorded or picked video to what a chat carries (30 seconds, its own shape), off the main thread;
    /// the tile shows a spinner until it's done.
    private func prepareVideo(_ clip: MemoryClip, _ zoom: ZoomTrack) {
        videoTask?.cancel()
        withAnimation(.snappy) { videoDraft = VideoDraft() }
        videoTask = Task {
            let made = await ChatVideo.prepare(clip, zoom: zoom)
            guard !Task.isCancelled else { return }
            if let made {
                videoDraft = VideoDraft(poster: made.poster, clip: made.clip, seconds: made.seconds, preparing: false)
            } else {
                videoDraft = VideoDraft(preparing: false, failed: true)
            }
        }
    }

    /// Only words can wait: no photos, video, reply or voice note with them.
    private var canSchedule: Bool {
        attachments.isEmpty && videoDraft == nil && replyingTo == nil
            && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func send() {
        let preview = draftPreview.flatMap { draft.contains($0.url) ? $0 : nil }
        if videoDraft?.preparing == true { return }
        if let video = videoDraft, let clip = video.clip {
            // The video takes the text and the reply; any photos follow as their own messages.
            model.sendVideo(clip, poster: video.poster, seconds: video.seconds, caption: draft, replyTo: replyingTo, in: id)
            for photo in attachments { model.send("", image: photo, in: id) }
        } else if videoDraft != nil, attachments.isEmpty,
                  draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Only a video that couldn't be read: nothing to send.
            videoDraft = nil
            return
        } else if attachments.isEmpty {
            // Nothing but spaces: don't wipe the draft for a message that won't be sent.
            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
            // A chat that has become read-only refuses the send; keep what was typed.
            guard model.send(draft, replyTo: replyingTo, preview: preview, mentioning: picks, in: id) else { return }
        } else {
            for (i, photo) in attachments.enumerated() {
                model.send(i == 0 ? draft : "", image: photo, replyTo: i == 0 ? replyingTo : nil,
                           preview: i == 0 ? preview : nil, mentioning: i == 0 ? picks : [], in: id)
            }
        }
        model.playSendSound()
        draft = ""
        picks = []
        attachments = []
        videoDraft = nil
        replyingTo = nil
        draftPreview = nil
        dismissedPreview = nil
        previewTask?.cancel()
    }

    private func sendVoice() {
        if anonymise {
            anonymise = false
            // Your own recording is never sent: it's turned into text first, and a computer voice reads that out.
            guard let raw = recorder.finishRaw() else { return }
            let reply = replyingTo
            replyingTo = nil
            withAnimation(.snappy) { anonymousWorking = true }
            Task {
                do {
                    let heard = try await AnonymousVoice.transcribe(raw)
                    let note = try await AnonymousVoice.speak(heard.text, language: heard.language)
                    model.send("", voice: note, replyTo: reply, in: id)
                    model.playSendSound()
                } catch {
                    anonymousProblem = (error as? LocalizedError)?.errorDescription ?? "Something went wrong, so nothing was sent."
                }
                withAnimation(.snappy) { anonymousWorking = false }
            }
            return
        }
        guard let note = recorder.finish() else { return }
        model.send("", voice: note, replyTo: replyingTo, in: id)
        model.playSendSound()
        replyingTo = nil
    }

    private func avatar(_ c: Conversation) -> Data? {
        c.avatar ?? (c.kind == .direct ? model.contact(c.members.first ?? "")?.avatar : nil)
    }

    private func seed(_ c: Conversation) -> String {
        c.kind == .direct ? (c.members.first ?? c.id.uuidString) : c.id.uuidString
    }
}

/// What is being written in each chat, so leaving the chat or an automatic lock doesn't lose it. In memory only, never on
/// disk: forgotten when Pulshade closes everything (a lock you press, another passcode, Burn or Detach).
@MainActor
private enum MessageDrafts {
    /// By the model the chats belong to; one that goes away takes its drafts along.
    private static let kept = NSMapTable<AppModel, Texts>.weakToStrongObjects()

    final class Texts { var byChat: [Conversation.ID: String] = [:] }

    static func texts(of model: AppModel) -> Texts {
        if let known = kept.object(forKey: model) { return known }
        let new = Texts()
        kept.setObject(new, forKey: model)
        return new
    }
}

extension AppModel {
    /// What was being written in a chat, or nothing.
    func draft(for id: Conversation.ID) -> String { MessageDrafts.texts(of: self).byChat[id] ?? "" }

    func keepDraft(_ text: String, for id: Conversation.ID) {
        guard isOpen else { return }
        let texts = MessageDrafts.texts(of: self)
        texts.byChat[id] = text.isEmpty ? nil : text
        // A chat that has been deleted takes its draft with it.
        texts.byChat = texts.byChat.filter { conversation($0.key) != nil }
    }

    /// Everything is being closed: nothing half-written is kept, and a voice note stops playing.
    func leaveChatsBehind() {
        MessageDrafts.texts(of: self).byChat = [:]
        VoicePlayer.shared.stop()
    }
}

extension View {
    /// Says why the microphone couldn't be used, with the way to where it is allowed.
    func microphoneAlert(_ problem: Binding<String?>) -> some View {
        alert("The microphone couldn't be used", isPresented: Binding(get: { problem.wrappedValue != nil }, set: { if !$0 { problem.wrappedValue = nil } })) {
            Button("Open Settings") { Platform.openSettings() }
            Button("Not now", role: .cancel) {}
        } message: { Text(problem.wrappedValue ?? "") }
    }
}

/// The pulse button left of the text box. It opens a short menu: take a photo or video, upload photos and videos from
/// the library, a file, and pinned when there is any.
private struct AttachMenu: View {
    @Environment(\.theme) private var theme
    var hasPinned: Bool
    var camera: () -> Void
    var library: () -> Void
    var file: () -> Void
    /// Opens the poll sheet; nil where polls aren't offered.
    var poll: (() -> Void)? = nil
    var pinned: () -> Void

    var body: some View {
        Menu {
            Button(action: camera) {
                Label { Text("Take photo"); Text("Hold the button for a video") } icon: { Image(systemName: "camera") }
            }
            Button(action: library) {
                Label { Text("Upload media"); Text("Photos and videos") } icon: { Image(systemName: "photo.on.rectangle") }
            }
            Button(action: file) { Label("File", systemImage: "paperclip") }
            if let poll { Button(action: poll) { Label("Poll", systemImage: "chart.bar") } }
            if hasPinned { Button(action: pinned) { Label("Pinned", systemImage: "pin") } }
        } label: {
            PulseLine()
                .stroke(theme.accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                .frame(width: 20, height: 15)
                .frame(width: ConversationView.barHeight, height: ConversationView.barHeight)
                .background(Circle().fill(Ink.raised))
                .overlay(Circle().strokeBorder(Ink.line))
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .fixedSize()
        .help("Photo, video, file, poll or pinned")
        .accessibilityLabel("Add a photo, video, file, poll or something pinned")
    }
}

/// What the next message is attached to: a reply, or a link preview. Click × to drop it.
private struct ComposerContext: View {
    @Environment(\.theme) private var theme
    var symbol: String
    var title: String
    var detail: String
    var image: Data?
    var dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(theme.accent).frame(width: 2).clipShape(.capsule)
            if let image, let ns = PlatformImage.checked(image) {
                Image(platformImage: ns).resizable().scaledToFill().frame(width: 34, height: 34).clipShape(.rect(cornerRadius: 6))
            } else {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(theme.accent).frame(width: 20)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.accent).lineLimit(1)
                Text(detail).font(.system(size: 12)).foregroundStyle(Ink.dim).lineLimit(1)
            }
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Ink.faint)
                .frame(width: 22, height: 22)
                .accessibilityLabel("Remove")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .frame(height: 46)
        .background(Ink.surface, in: .rect(cornerRadius: 10))
    }
}

private struct DayPill: View {
    var date: Date
    var body: some View {
        Text(date.chatStamp)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Ink.faint)
    }
}

/// Shown instead of the composer where you can't post.
private struct ReadOnlyBar: View {
    var kind: ConversationKind
    var announcements = false
    /// A group or channel saved in the format from before groups shared one mailbox: readable, but closed.
    var oldFormat = false
    /// The friend in a one-to-one chat whose app has to update first.
    var needsUpdate: String?
    /// Why posting is closed when it isn't who-can-post (joining, left), so the bar never blames the admins wrongly.
    var reason: String?
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock")
            Text(needsUpdate.map { "\($0) needs to update Pulshade first." } ?? reason ?? (oldFormat ? "This \(kind.noun) is on an old format and can't be used. Ask the owner to start it again."
                 : announcements ? "Only PULSHADE can post here"
                 : "Only admins can post in this \(kind.noun)"))
                .multilineTextAlignment(.center)
        }
        .font(.system(size: 12))
        .foregroundStyle(Ink.faint)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity).frame(minHeight: 52)
        .background(Ink.base)
        .overlay(alignment: .top) { Rectangle().fill(Ink.line).frame(height: 1) }
    }
}

fileprivate struct Bubble: View, Equatable {
    @Environment(\.theme) private var theme
    @Environment(AppModel.self) private var model
    var message: Message
    var kind: ConversationKind
    var senderName: String?
    var senderAvatar: Data?
    /// The sender's signature colour.
    var tint: Color
    var quoteAuthor: String?
    var first: Bool
    var last: Bool
    var canReact: Bool
    var highlighted: Bool
    /// How far a swipe has pulled this message sideways.
    var swipe: CGFloat
    var react: (String) -> Void
    var reply: () -> Void
    /// Asks the sender for media that was not saved because this device is holding too much already.
    var getMedia: () -> Void = {}
    var unsend: () -> Void
    var jump: (UUID) -> Void
    /// It never reached the relay: said under the bubble, with a tap to send it again.
    var notSent = false
    var retry: () -> Void = {}
    /// Forward is offered (see `AppModel.canForward`), and Copy (not on the messages of someone who said no to both).
    var canForward = false
    var canCopy = true
    var forward: () -> Void = {}
    /// Pinned in this chat: a pin sits beside its time. `canPin` offers Pin or Unpin to whoever may.
    var pinned = false
    var canPin = false
    var togglePin: () -> Void = {}
    /// On a poll: whether you can answer here, a quiet line under it (whose app has to update), and sending an answer.
    var canVote = false
    /// The poll as it is counted here (`Conversation.counted`): in a group, without the answers of people no longer in it.
    var countedPoll: Poll?
    var pollNote: String?
    var vote: ([Int]) -> Void = { _ in }
    /// Opens Info on one of your messages: when it was sent, delivered and read.
    var info: () -> Void = {}
    /// Opens the sender's profile (their name was tapped).
    var openSender: () -> Void = {}
    /// On the phone, holding the message lifts it into `MessageFocus`, given where its row is on screen. Nil keeps the
    /// system menu (the lifted copy itself).
    var lift: ((CGRect) -> Void)? = nil
    /// Lifted right now: the copy over the blur stands in for it.
    var isLifted = false
    /// Where the row is on screen, kept out of view state: it changes with every scroll frame.
    @State private var rowBox = RowBox()
    @State private var viewingImage = false
    /// Where an opened photo grows out of, and shrinks back into.
    @Namespace private var zoomSpace
    /// A wallet card's address was just copied: its pill says so for a moment.
    @State private var copiedAddress = false
    /// Counts double-tap hearts, so each one plays the burst again.
    @State private var hearts = 0

    /// A bubble is drawn again only when what it shows changes, not each time anything in the app does (someone
    /// typing, a tick on another message, a chat elsewhere). The actions only carry the message's id, so they
    /// stay right between redraws.
    static func == (a: Bubble, b: Bubble) -> Bool {
        a.message == b.message && a.kind == b.kind && a.senderName == b.senderName && a.senderAvatar == b.senderAvatar
            && a.tint == b.tint && a.quoteAuthor == b.quoteAuthor && a.first == b.first && a.last == b.last
            && a.canReact == b.canReact && a.highlighted == b.highlighted && a.swipe == b.swipe && a.notSent == b.notSent
            && a.canForward == b.canForward && a.canCopy == b.canCopy && a.isLifted == b.isLifted
            && a.pinned == b.pinned && a.canPin == b.canPin && a.canVote == b.canVote && a.pollNote == b.pollNote
            && a.countedPoll == b.countedPoll
    }

    /// Message text: a size up from before, so chats read easily at a glance.
    static let textSize: CGFloat = 17

    static let quick = ["❤️", "😂", "🔥", "😮", "😢", "👍"]

    private var showsSender: Bool { !message.isMine && kind == .group }

    /// The "@Name" parts of the words in bold, and in the accent colour when they name you (on your own
    /// messages the bubble already is the accent colour, so there it is bold only).
    private func mentioned(_ text: AttributedString) -> AttributedString {
        var out = text
        let plain = message.text
        for m in message.mentions {
            guard let r = Range(NSRange(location: m.start, length: m.length), in: plain),
                  let lower = AttributedString.Index(r.lowerBound, within: out),
                  let upper = AttributedString.Index(r.upperBound, within: out) else { continue }
            out[lower..<upper].font = .system(size: Self.textSize, weight: .bold)
            if !message.isMine { out[lower..<upper].foregroundColor = m.fingerprint == "me" ? theme.accent : Ink.text }
        }
        return out
    }

    var body: some View {
        let mine = message.isMine
        HStack(alignment: .bottom, spacing: 8) {
            if mine { Spacer(minLength: 44) }
            if showsSender {
                // An unwatched story opens first (the picture does that itself); otherwise their profile.
                Avatar(image: senderAvatar, seed: message.sender, size: 26).opacity(last ? 1 : 0)
                    .contentShape(.circle)
                    .onTapGesture { if last { openSender() } }
                    .accessibilityAddTraits(last ? .isButton : [])
                    .accessibilityHint(last ? "Shows their profile" : "")
            }
            VStack(alignment: mine ? .trailing : .leading, spacing: -5) {
                bubble
                    .overlay { if canReact { HeartBurst(trigger: hearts) } }
                    // A double tap loves the message, at once. It only adds: taking it back is the reaction itself.
                    .simultaneousGesture(TapGesture(count: 2).onEnded { loveIt() })
                    .accessibilityAction(named: "Love") { loveIt() }
                if !message.reactions.isEmpty {
                    ReactionChips(reactions: message.reactions, mine: mine) { react($0) }
                        .padding(.horizontal, 8)
                        .transition(.scale(scale: 0.6, anchor: mine ? .topTrailing : .topLeading).combined(with: .opacity))
                }
                if notSent && mine {
                    Button(action: retry) {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.circle.fill")
                            Text("Not sent · Tap to retry")
                        }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.red)
                        .padding(.top, 9).padding(.horizontal, 4)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Not sent. Try again")
                    .transition(.opacity)
                }
            }
            if !mine { Spacer(minLength: 44) }
        }
        .offset(x: swipe)
        .overlay(alignment: swipe < 0 ? .trailing : .leading) {
            // The reply arrow, in the room the message leaves as it slides: at the right edge for yours, the left for
            // theirs. It fills in as you pull and turns to the accent once letting go will reply.
            if swipe != 0 {
                let pulled = abs(swipe), armed = pulled >= 56
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(armed ? theme.accent : Ink.faint)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Ink.raised))
                    .opacity(min(1, pulled / 40))
                    .scaleEffect(armed ? 1.1 : 0.6 + 0.4 * min(1, pulled / 56))
                    .animation(.snappy(duration: 0.15), value: armed)
                    .allowsHitTesting(false)
            }
        }
        .padding(.top, first ? 8 : 0)
        .padding(.bottom, message.reactions.isEmpty ? 0 : 8)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(theme.accent.opacity(highlighted ? 0.12 : 0))
                .padding(.horizontal, -8)
        }
        .opacity(isLifted ? 0 : 1)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            rowBox.rect = $0
            // Where a swipe to the right is a reply, not "go back". The copy lifted over the chat has no swipe.
            if !mine, lift != nil { ReplySwipeZones.shared.frames[message.id] = $0 }
        }
        .onDisappear { ReplySwipeZones.shared.frames[message.id] = nil }
        .modifier(HoldToLift(lift: lift.map { lift in { lift(rowBox.rect) } }, menu: AnyView(menuItems)))
    }

    /// The message's context menu; the reactions sit in one submenu instead of a line each.
    @ViewBuilder private var menuItems: some View {
        let mine = message.isMine
        if notSent && mine { Button("Try sending again", action: retry) }
        Button("Reply", action: reply)
        if canForward { Button("Forward", action: forward) }
        if let wallet {
            Button("Copy address") { copyAddress(wallet) }
        } else if !message.text.isEmpty, canCopy {
            Button("Copy") { copyToClipboard(message.text, clearAfter: 60) }
        }
        if canReact {
            Menu("React") {
                ForEach(Self.quick, id: \.self) { e in
                    Button(message.reactions["me"] == e ? "\(e)  ✓" : e) { react(e) }
                }
            }
        }
        if canPin { Button(pinned ? "Unpin" : "Pin", action: togglePin) }
        if mine {
            Button("Info", action: info)
            Divider()
            Button("Unsend for everyone", role: .destructive, action: unsend)
        }
    }

    private func loveIt() {
        guard canReact, !message.isSystem else { return }
        if message.reactions["me"] != "❤️" { react("❤️") }
        hearts += 1
        Haptics.tick()
    }

    @ViewBuilder private var bubble: some View {
        if let wallet {
            walletBubble(wallet)
        } else if let natural = mediaSize {
            mediaBubble(MediaFrame.size(for: natural))
        } else {
            textBubble
        }
    }

    /// A wallet address sent from someone's pinned sheet: drawn as its card, whatever picture came with it.
    private var wallet: WalletMessage? { Self.wallet(in: message) }

    static func wallet(in message: Message) -> WalletMessage? {
        guard message.note == nil, message.voice == nil, !message.isVideo, message.poll == nil else { return nil }
        return WalletMessage(text: message.text)
    }

    /// The wallet card is the whole bubble. A tap copies the address.
    private func walletBubble(_ wallet: WalletMessage) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if hasHeader {
                VStack(alignment: .leading, spacing: 6) { header }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            WalletCard(wallet: wallet, width: MediaFrame.maxWidth, copied: copiedAddress,
                       corner: AnyView(timeLine(on: .dark).foregroundStyle(.white.opacity(0.85))))
                .contentShape(.rect)
                .onTapGesture { copyAddress(wallet) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(wallet.kind.title) address \(wallet.address)")
                .accessibilityHint("Copies the address")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { copyAddress(wallet) }
        }
        .frame(width: MediaFrame.maxWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background { shape }
        .clipShape(corners)
        .help("Click to copy the address")
    }

    private func copyAddress(_ wallet: WalletMessage) {
        copyToClipboard(wallet.address, clearAfter: 120)
        Haptics.tick()
        withAnimation(.snappy) { copiedAddress = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { withAnimation(.snappy) { copiedAddress = false } }
    }

    /// The shape of the photo or video this message shows, if it shows one.
    private var mediaSize: CGSize? {
        // Only the picture's header is read here; the picture is decoded in the background (`ChatPhoto`).
        guard let data = model.imageData(for: message), let size = DecodedImages.size(of: data) else {
            return message.isVideo ? CGSize(width: 9, height: 16) : nil
        }
        return size
    }

    /// The sender's name in a group, and the message answered: above everything else in the bubble.
    @ViewBuilder private var header: some View {
        let mine = message.isMine
        if showsSender, first, let senderName {
            Text(senderName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .contentShape(.rect)
                .onTapGesture(perform: openSender)
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Shows their profile")
        }
        if message.forwarded == true {
            // Only that it was forwarded: never from whom, or from where.
            Label("Forwarded", systemImage: "arrowshape.turn.up.right")
                .font(.system(size: 12).italic())
                .foregroundStyle(mine ? Ink.onAccent.opacity(0.65) : Ink.dim)
                .labelStyle(.titleAndIcon)
        }
        if let quote = message.reply {
            Button { jump(quote.id) } label: {
                // As wide as its words up to 320 points, and never wider than the bubble: a long quote wraps (two lines,
                // then …) instead of asking for its whole length on one line, which pushed the row off the screen.
                WidthLimit(limit: 320) {
                    HStack(spacing: 8) {
                        Rectangle().fill(mine ? Ink.onAccent.opacity(0.35) : tint).frame(width: 2).clipShape(.capsule)
                        if let data = quote.picture, let img = DecodedImages.image(data, fit: 200) {
                            // A story's quote is tall, like the story; a photo's is a small square.
                            let tall = img.size.height > img.size.width * 1.5
                            Image(platformImage: img).resizable().scaledToFill()
                                .frame(width: tall ? 36 : 44, height: tall ? 64 : 44)
                                .clipShape(.rect(cornerRadius: 5))
                                .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            if let quoteAuthor, !quoteAuthor.isEmpty {
                                Text(quoteAuthor)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(mine ? Ink.onAccent.opacity(0.7) : tint)
                            }
                            Text(quote.snippet)
                                .font(.system(size: 13))
                                .foregroundStyle(mine ? Ink.onAccent.opacity(0.6) : Ink.dim)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 4).padding(.horizontal, 6)
                }
                .background(mine ? Ink.onAccent.opacity(0.08) : Ink.surface, in: .rect(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("Show the original")
        }
    }

    private var hasHeader: Bool { (showsSender && first && senderName != nil) || message.reply != nil || message.forwarded == true }

    @ViewBuilder private var words: some View {
        let mine = message.isMine
        let full = mentioned(LinkPreviews.linked(message.text))
        Group {
            if ListLine.hasList(message.text), let rows = Self.rows(message.text, in: full) {
                // A list keeps its shape: each item's lines wrap under its words, not under its bullet.
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(rows.indices, id: \.self) { n in
                        let row = rows[n]
                        if let marker = row.marker {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(marker).monospacedDigit()
                                    .frame(minWidth: marker.count > 1 ? 18 : 10, alignment: .trailing)
                                Text(row.words)
                            }
                            .padding(.leading, CGFloat(row.level) * 16)
                        } else {
                            // An empty line keeps its height, as a gap between paragraphs.
                            Text(row.words.characters.isEmpty ? AttributedString(" ") : row.words)
                        }
                    }
                }
            } else {
                Text(full)
            }
        }
            .font(.system(size: Self.textSize))
            .foregroundStyle(mine ? Ink.onAccent.opacity(0.88) : Ink.text)
            .tint(mine ? Ink.onAccent.opacity(0.85) : theme.accent)
            .modifier(SelectableText(enabled: canCopy))
            .confirmsLinkTaps()
    }

    private struct Row { var level: Int; var marker: String?; var words: AttributedString }

    /// The message cut into lines, list items split into marker and words, each keeping its links and @mentions. Nil if
    /// the styled text doesn't line up with the plain one, and the bubble shows it whole instead.
    private static func rows(_ text: String, in full: AttributedString) -> [Row]? {
        // A very long message is shown whole: thousands of rows would make the chat slow to draw.
        guard text.count <= 5_000 else { return nil }
        var rows: [Row] = []
        var start = text.startIndex
        while start <= text.endIndex {
            let end = text[start...].firstIndex(of: "\n") ?? text.endIndex
            let line = text[start..<end]
            var from = start
            var row = Row(level: 0, marker: nil, words: AttributedString())
            if let item = ListLine.parse(line), let r = line.range(of: item.rest, options: [.backwards, .anchored]) {
                row.level = item.level
                row.marker = item.marker
                from = r.lowerBound
            }
            guard let lower = AttributedString.Index(from, within: full),
                  let upper = AttributedString.Index(end, within: full) else { return nil }
            row.words = AttributedString(full[lower..<upper])
            rows.append(row)
            if rows.count > 200 { return nil }
            if end == text.endIndex { break }
            start = text.index(after: end)
        }
        return rows
    }

    private func timeLine(on backdrop: StatusTicks.Backdrop) -> some View {
        HStack(spacing: 4) {
            if pinned { Image(systemName: "pin.fill").font(.system(size: 9, weight: .medium)).accessibilityLabel("Pinned") }
            if message.hasTimer { Image(systemName: "timer") }
            Text(message.date.formatted(date: .omitted, time: .shortened))
            if message.isMine {
                StatusTicks(status: message.shownStatus, on: backdrop).animation(.snappy(duration: 0.2), value: message.shownStatus)
            }
        }
        .font(.system(size: 11, weight: .medium))
    }

    /// A photo or video fills its bubble to the edges, as on Telegram. Words sent with it sit underneath; without
    /// any, the time floats on the picture.
    private func mediaBubble(_ size: CGSize) -> some View {
        let mine = message.isMine
        let caption = !message.text.isEmpty
        let below = caption || message.preview != nil
        return VStack(alignment: .leading, spacing: 0) {
            if hasHeader {
                VStack(alignment: .leading, spacing: 6) { header }
                    .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            media(size)
                .overlay(alignment: .bottomTrailing) {
                    if !below && showsTime {
                        timeLine(on: .dark)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.black.opacity(0.45), in: .capsule)
                            .padding(7)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
            if below {
                VStack(alignment: .leading, spacing: 6) {
                    if caption { words.frame(maxWidth: .infinity, alignment: .leading) }
                    if let preview = message.preview { PreviewCard(preview: preview, mine: mine) }
                    if showsTime {
                        timeLine(on: mine ? .bubble : .plain)
                            .foregroundStyle(mine ? Ink.onAccent.opacity(0.5) : Ink.faint)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 9)
            }
        }
        .frame(width: size.width)
        .fixedSize(horizontal: false, vertical: true)
        .background { shape }
        .clipShape(corners)
        .overlay { if !mine { corners.strokeBorder(tint.opacity(0.22)) } }
        .help(message.status == .queued ? "Waiting to send" : "")
    }

    @ViewBuilder private func media(_ size: CGSize) -> some View {
        if message.isVideo {
            VideoBubble(message: message, fill: size)
        } else if message.awaiting == .photo {
            // The photo is still on its way: its tiny preview, softened, until it lands.
            ZStack {
                if let data = message.image, let img = DecodedImages.image(data, fit: 64) {
                    Image(platformImage: img).resizable().scaledToFill().blur(radius: 14)
                } else {
                    Ink.text.opacity(0.08)
                }
                ProgressView().tint(.white)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Photo, loading")
        } else if let data = model.imageData(for: message) {
            ChatPhoto(data: data)
                .frame(width: size.width, height: size.height)
                .clipped()
                .contentShape(.rect)
                .matchedTransitionSource(id: message.id, in: zoomSpace)
                .onTapGesture { viewingImage = true }
                .modifier(ImageViewerCover(isPresented: $viewingImage, data: data,
                                           title: message.isMine ? "You" : senderName, date: message.date,
                                           caption: message.text.isEmpty ? nil : message.text,
                                           canSave: model.canCopy(message),
                                           source: (message.id, zoomSpace)))
                .accessibilityLabel("Photo")
                .accessibilityAddTraits(.isButton)
        }
    }

    /// A file-backed item whose sealed file is missing or cannot be opened.
    private var storedMediaMissing: Bool {
        if message.videoFile != nil { return !model.hasMedia(message.videoFile) }
        if message.imageFile != nil { return model.imageData(for: message) == nil }
        if message.voice?.audioFile != nil { return !model.hasMedia(message.voice?.audioFile) }
        return false
    }

    /// The voice note with its sound, which may come from the sealed pool.
    private var playableVoice: VoiceNote? {
        guard var voice = message.voice else { return nil }
        if voice.audio.isEmpty, let audio = model.voiceAudio(for: message) { voice.audio = audio }
        return voice
    }

    private var mediaUnavailable: some View {
        Label("Media unavailable", systemImage: "exclamationmark.triangle")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(message.isMine ? Ink.onAccent.opacity(0.8) : Ink.dim)
    }

    @ViewBuilder private var droppedMedia: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(message.mediaGone == true ? "No longer available" : "Not saved - storage full",
                  systemImage: "exclamationmark.triangle")
                .font(.system(size: 12, weight: .semibold))
            if message.mediaGone != true {
                Button("Get it anyway", action: getMedia)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
            }
        }
        .foregroundStyle(message.isMine ? Ink.onAccent.opacity(0.8) : Ink.dim)
        .padding(.vertical, 2)
    }

    private var textBubble: some View {
        let mine = message.isMine
        return VStack(alignment: mine ? .trailing : .leading, spacing: 6) {
            header
            if message.mediaDropped == true {
                droppedMedia
            } else if storedMediaMissing {
                mediaUnavailable
            } else if let voice = playableVoice {
                VoiceBubble(note: voice, id: message.id, mine: mine, loading: message.awaiting == .voice)
            }
            if message.attachment?.kind == .file {
                FileBubble(message: message, mine: mine)
            }
            if let card = message.note {
                NoteCardView(card: card, message: message, mine: mine)
            }
            if message.gift != nil {
                GiftBubble(message: message, mine: mine)
            }
            if let poll = countedPoll ?? message.poll {
                PollBody(card: poll.card, tally: poll.tally, voters: poll.voters, chosen: poll.mine, mine: mine,
                         canVote: canVote, note: pollNote, vote: vote)
            }
            if message.note != nil || message.gift != nil || message.poll != nil {
                // The card says it all; the words are only for apps that don't know cards.
            } else if bare {
                BigEmoji(text: message.text, fresh: Date().timeIntervalSince(message.date) < 6)
            } else if !message.text.isEmpty {
                words
            }
            if let preview = message.preview {
                PreviewCard(preview: preview, mine: mine)
            }
            if showsTime {
                timeLine(on: mine && !bare ? .bubble : .plain)
                    .foregroundStyle(mine && !bare ? Ink.onAccent.opacity(0.5) : Ink.faint)
                    .transition(.opacity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, bare ? 2 : 14)
        .padding(.vertical, bare ? 2 : 10)
        .background {
            if !bare { shape }
        }
        .help(message.status == .queued ? "Waiting to send" : "")
    }

    /// The time shows under the last message of a run, and under a pinned one wherever it is, so its pin has a place.
    private var showsTime: Bool { last || pinned }

    /// Emoji-only messages float without a bubble, big.
    private var bare: Bool {
        message.poll == nil && message.image == nil && message.imageFile == nil && !message.isVideo && message.voice == nil && message.reply == nil
            && message.text.isOnlyEmoji
    }

    /// The bubble's outline: rounder on the outside, tighter where it joins the one above or below.
    private var corners: UnevenRoundedRectangle {
        let mine = message.isMine
        let r: CGFloat = 18, tight: CGFloat = 6
        return UnevenRoundedRectangle(cornerRadii: .init(
            topLeading: !mine && !first ? tight : r, bottomLeading: !mine && !last ? tight : r,
            bottomTrailing: mine && !last ? tight : r, topTrailing: mine && !first ? tight : r))
    }

    private var shape: some View {
        let mine = message.isMine
        return corners
            .fill(mine ? AnyShapeStyle(theme.gradient) : AnyShapeStyle(Ink.raised))
            .overlay {
                if !mine { corners.strokeBorder(tint.opacity(0.22)) }
            }
    }
}

/// A few emoji on their own float without a bubble. One is big, like WhatsApp's, and pops in when it arrives and
/// bounces when it's tapped, like Telegram's. With Reduce Motion on it just sits there, big.
private struct BigEmoji: View {
    var text: String
    @State private var popped: Bool
    @State private var taps = 0

    init(text: String, fresh: Bool) {
        self.text = text
        // Old messages are simply there: only one that has just arrived pops in.
        _popped = State(initialValue: !fresh || Platform.reduceMotion)
    }

    /// One emoji is the biggest; each one more makes them smaller, so three still fit a line.
    private var size: CGFloat {
        switch text.filter({ !$0.isWhitespace }).count {
        case 1: 96
        case 2: 68
        default: 52
        }
    }

    private struct Bounce {
        var scale = 1.0
        var angle = 0.0
    }

    var body: some View {
        Text(text)
            .font(.system(size: size))
            .scaleEffect(popped ? 1 : 0.2)
            .rotationEffect(.degrees(popped ? 0 : -16))
            .keyframeAnimator(initialValue: Bounce(), trigger: taps) { view, bounce in
                view.scaleEffect(bounce.scale).rotationEffect(.degrees(bounce.angle))
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    SpringKeyframe(1.3, duration: 0.16, spring: .snappy)
                    SpringKeyframe(0.92, duration: 0.14)
                    SpringKeyframe(1.0, duration: 0.3, spring: .bouncy)
                }
                KeyframeTrack(\.angle) {
                    LinearKeyframe(-12, duration: 0.09)
                    LinearKeyframe(12, duration: 0.11)
                    LinearKeyframe(-7, duration: 0.1)
                    SpringKeyframe(0, duration: 0.3, spring: .bouncy)
                }
            }
            .onAppear {
                guard !popped else { return }
                withAnimation(.spring(response: 0.55, dampingFraction: 0.42)) { popped = true }
            }
            .onTapGesture {
                guard !Platform.reduceMotion else { return }
                taps += 1
                Haptics.tick()
            }
            .accessibilityLabel(text)
    }
}


/// A note sent as a card. Only its title travelled: tapping reads it from the sender's profile, so a locked one asks
/// for its password, one made for you says "Access Granted", and one that isn't yours to read says so.
private struct NoteCardView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var card: NoteCard
    var message: Message
    var mine: Bool
    @State private var reading: ProfileNote?
    @State private var unavailable = false

    private var symbol: String { card.locked ? "lock.fill" : card.restricted ? "person.fill.checkmark" : "doc.text.fill" }

    private var subtitle: String {
        card.locked ? "Locked with a password" : card.restricted ? "Only for chosen people" : "Note"
    }

    /// The note itself: yours, or what the sender's profile has given you.
    private func note() -> ProfileNote? {
        model.note(for: card, sentBy: message.sender, mine: message.isMine)
    }

    var body: some View {
        Button {
            if let found = note() { reading = found } else { unavailable = true }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(mine ? Ink.onAccent : theme.accent)
                    .frame(width: 40, height: 40)
                    .background((mine ? Ink.onAccent : theme.accent).opacity(0.16), in: .rect(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title).font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(mine ? Ink.onAccent : Ink.text).lineLimit(2).multilineTextAlignment(.leading)
                    Text(subtitle).font(.system(size: 12))
                        .foregroundStyle(mine ? Ink.onAccent.opacity(0.7) : Ink.dim)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(mine ? Ink.onAccent.opacity(0.6) : Ink.faint)
            }
            .frame(minWidth: 210, maxWidth: 270, alignment: .leading)
            .padding(.vertical, 4)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(card.title), \(subtitle). Opens the note.")
        .sheet(item: $reading) { found in NoteReaderSheet(note: found, tint: theme.accent) }
        .alert("You can't read this note", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("It isn't shared with you, or it hasn't reached your phone yet.")
        }
    }
}

/// A link preview inside a message. Opening it is your choice; nothing is fetched to show it.
private struct PreviewCard: View {
    @Environment(\.theme) private var theme
    var preview: LinkPreview
    var mine: Bool
    @State private var asking: URL?

    var body: some View {
        Button {
            if let url = URL(string: preview.url), LinkPreviews.isWebLink(preview.url) { asking = url }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                if let image = preview.image, let ns = DecodedImages.image(image, fit: 900) {
                    Image(platformImage: ns).resizable().scaledToFill()
                        .frame(width: 250, height: 125).clipped()
                }
                VStack(alignment: .leading, spacing: 3) {
                    if let title = preview.title {
                        Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                            .foregroundStyle(mine ? Ink.onAccent.opacity(0.85) : Ink.text)
                    }
                    // The real host, never the sender's own word for it.
                    Text(LinkPreviews.openable(URL(string: preview.url))?.host() ?? URL(string: preview.url)?.host() ?? "link")
                        .font(.system(size: 11))
                        .foregroundStyle(mine ? Ink.onAccent.opacity(0.55) : Ink.faint)
                        .lineLimit(1)
                }
                .padding(10)
                .frame(width: 250, alignment: .leading)
            }
            .background(mine ? Ink.onAccent.opacity(0.1) : Ink.surface)
            .clipShape(.rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(mine ? Ink.onAccent.opacity(0.08) : Ink.line))
        }
        .buttonStyle(.plain)
        .help(preview.url)
        .confirmsExternalLink($asking)
    }
}

private struct EmojiButtonStyle: ButtonStyle {
    @Environment(\.theme) private var theme
    var selected: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 38, height: 38)
            .background(Circle().fill(selected ? AnyShapeStyle(theme.gradient.opacity(0.35)) : AnyShapeStyle(.clear)))
            .scaleEffect(configuration.isPressed ? 1.35 : 1)
            .animation(.snappy(duration: 0.25), value: configuration.isPressed)
    }
}

private struct ReactionChips: View {
    @Environment(\.theme) private var theme
    var reactions: [String: String]
    var mine: Bool
    var tap: (String) -> Void

    var body: some View {
        let counts = Dictionary(grouping: reactions.values, by: { $0 }).mapValues(\.count)
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        HStack(spacing: 3) {
            ForEach(counts, id: \.key) { emoji, count in
                Button { tap(emoji) } label: {
                    HStack(spacing: 3) {
                        if emoji == "❤️" { PulseHeart(size: 15) } else { Text(emoji).font(.system(size: 13)) }
                        if count > 1 { Text("\(count)").font(.system(size: 10, weight: .bold)).foregroundStyle(Ink.dim) }
                    }
                    .padding(.horizontal, 7).frame(height: 24)
                    .background(Ink.surface, in: .capsule)
                    .overlay(Capsule().strokeBorder(reactions["me"] == emoji ? AnyShapeStyle(theme.gradient) : AnyShapeStyle(Ink.line)))
                }
                .buttonStyle(.plain)
                // The heart is drawn, not text, so without this VoiceOver had nothing to say for it.
                .accessibilityLabel("\(emoji), \(count == 1 ? "1 reaction" : "\(count) reactions")\(reactions["me"] == emoji ? ", yours" : "")")
            }
        }
    }
}

/// Play button, waveform and time for a voice note.
private struct VoiceBubble: View {
    @Environment(\.theme) private var theme
    var note: VoiceNote
    var id: UUID
    var mine: Bool
    /// The sound is still on its way: the length and waveform show, but nothing plays yet.
    var loading = false
    private var player: VoicePlayer { .shared }

    var body: some View {
        let open = player.playing == id
        let playing = open && !player.paused
        HStack(spacing: 10) {
            if loading {
                ProgressView()
                    .controlSize(.small)
                    .tint(mine ? theme.colors[0] : Ink.onAccent)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(mine ? AnyShapeStyle(Ink.onAccent.opacity(0.8)) : AnyShapeStyle(theme.gradient)))
                    .accessibilityLabel("Voice note, loading")
            } else {
            Button { player.toggle(note, id: id) } label: {
                Image(systemName: playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(mine ? AnyShapeStyle(theme.colors[0]) : AnyShapeStyle(Ink.onAccent.opacity(0.85)))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(mine ? AnyShapeStyle(Ink.onAccent.opacity(0.8)) : AnyShapeStyle(theme.gradient)))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(playing ? "Pause" : "Play voice note")
            }
            // Gives up some of its length where there is little room (someone else's note in a group, with their picture
            // beside it): the length of the note was squeezed to nothing instead.
            Waveform(levels: note.levels, progress: open ? player.progress : 0,
                     color: mine ? Ink.onAccent.opacity(0.75) : Ink.text)
                .frame(minWidth: 80, idealWidth: 150, maxWidth: 150).frame(height: 28)
            Text(Duration.seconds(note.duration).formatted(.time(pattern: .minuteSecond)))
                .fixedSize()
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(mine ? Ink.onAccent.opacity(0.6) : Ink.dim)
            Button { Haptics.tick(); player.cycleRate() } label: {
                Text(player.rate == 1 ? "1×" : (player.rate == 2 ? "2×" : "1.5×"))
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(mine ? Ink.onAccent.opacity(0.85) : Ink.text)
                    .frame(minWidth: 30)
                    .padding(.vertical, 3)
                    .background(mine ? Ink.onAccent.opacity(0.18) : Ink.text.opacity(0.1), in: .capsule)
                    .contentTransition(.numericText())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback speed \(player.rate == 1.5 ? "1.5" : "\(Int(player.rate))") times")
        }
    }
}

struct Waveform: View {
    var levels: [UInt8]
    var progress: Double
    var color: Color

    var body: some View {
        GeometryReader { geo in
            let count = max(levels.count, 1)
            let bar = geo.size.width / CGFloat(count)
            HStack(alignment: .center, spacing: bar * 0.35) {
                ForEach(Array(levels.enumerated()), id: \.offset) { i, level in
                    Capsule()
                        .fill(color.opacity(Double(i) / Double(count) <= progress ? 1 : 0.4))
                        .frame(width: bar * 0.65, height: max(3, geo.size.height * CGFloat(level) / 255))
                }
            }
            .frame(maxHeight: .infinity)
        }
    }
}

/// The small popup over a recording that sends it in a computer voice instead of yours.
private struct AnonymiseChip: View {
    @Environment(\.theme) private var theme
    @Binding var on: Bool

    var body: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { on.toggle() } } label: {
            HStack(spacing: 6) {
                Image(systemName: on ? "checkmark.circle.fill" : "person.crop.circle.badge.questionmark")
                    .font(.system(size: 13, weight: .semibold))
                Text(on ? "Anonymous voice" : "Anonymise voice")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(on ? Ink.onAccent : theme.accent)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(on ? AnyShapeStyle(theme.accent) : AnyShapeStyle(Ink.raised.opacity(0.95)), in: .capsule)
            .overlay(Capsule().strokeBorder(on ? Color.clear : Ink.line))
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "Anonymous voice on" : "Anonymise voice")
        .accessibilityHint("Sends what you say in a computer voice instead of your own")
    }
}

/// Live recording: pulsing dot, rolling waveform, timer, cancel and send.
private struct RecordingBar: View {
    @Environment(\.theme) private var theme
    var recorder: VoiceRecorder
    var cancel: () -> Void
    var send: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Button(action: cancel) { Image(systemName: "trash") }
                .buttonStyle(IconButtonStyle(size: 42))
                .accessibilityLabel("Cancel recording")
            Circle().fill(.red).frame(width: 10, height: 10)
                .phaseAnimator(Platform.reduceMotion ? [1.0] : [1.0, 0.3]) { v, o in v.opacity(o) } animation: { _ in .easeInOut(duration: 0.6) }
            Waveform(levels: Array(recorder.levels.suffix(60)), progress: 1, color: theme.accent)
                .frame(height: 30)
                .animation(.linear(duration: 0.1), value: recorder.levels.count)
            Text(Duration.seconds(recorder.elapsed).formatted(.time(pattern: .minuteSecond)))
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundStyle(Ink.text)
                .contentTransition(.numericText())
            Button(action: send) { Image(systemName: "arrow.up") }
                .buttonStyle(GlowButtonStyle(size: 44))
                .keyboardShortcut(.return, modifiers: [])
                .accessibilityLabel("Send voice note")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Ink.raised.opacity(0.85), in: .capsule)
        .overlay(Capsule().strokeBorder(theme.gradient.opacity(0.5)))
    }
}

/// Three bouncing dots and who's typing.
/// A value that changes often but shouldn't redraw anything when it does.
private final class ScrollTrack {
    var distance: CGFloat = 0
    /// A finger on the chat, or the chat still gliding from one: it's yours, nothing moves it.
    var touching = false
    /// Until when a glide to the bottom, started by the chat itself, is still running.
    var glidingUntil = Date.distantPast
    /// Counts the checks that the chat reached the bottom: only the latest still counts, and adding one calls it off.
    var settleTurn = 0
    /// The newest message that has been laid out, and how much of it is below the chat's bottom edge.
    var newest: UUID?
    var newestBelow: CGFloat = 0
    /// The drag under way: true once it's a swipe to reply, false once it's anything else, nil between drags.
    var swipeTaken: Bool?
    private var windowStart = Date.distantPast
    private var moves = 0

    /// Whether the chat may move itself to the bottom once more: at most 30 times in any one second.
    func mayFollow(at now: Date) -> Bool {
        if now.timeIntervalSince(windowStart) > 1 {
            windowStart = now
            moves = 0
        }
        moves += 1
        return moves <= 30
    }
}

/// Notes where the newest message really is, measured on the message itself.
private struct NewestRow: ViewModifier {
    var id: UUID
    var watched: Bool
    var track: ScrollTrack

    func body(content: Content) -> some View {
        let watched = watched
        content.onGeometryChange(for: CGFloat?.self) { row in
            guard watched, let window = row.bounds(of: .scrollView) else { return nil }
            return row.size.height - window.maxY
        } action: { below in
            guard let below else { return }
            track.newest = id
            track.newestBelow = below
        }
    }
}

/// The sizes that decide whether the chat should follow the bottom.
private struct ScrollShape: Equatable {
    var content: CGFloat
    var container: CGFloat
    /// The bottom of what's on screen, in the content's own measure: at the newest message it equals `content`.
    var bottom: CGFloat
}

private struct TypingDots: View {
    @Environment(\.theme) private var theme
    var names: [String]

    var body: some View {
        HStack(spacing: 8) {
            if !names.isEmpty {
                HStack(spacing: 4) {
                    ForEach(0..<3) { i in
                        Circle().fill(theme.gradient).frame(width: 7, height: 7)
                            .phaseAnimator(Platform.reduceMotion ? [0.0] : [0.0, -5.0, 0.0]) { v, y in v.offset(y: y) } animation: { _ in
                                .easeInOut(duration: 0.35).delay(Double(i) * 0.12)
                            }
                    }
                }
                .padding(.horizontal, 14).frame(height: 32)
                .background(Ink.raised.opacity(0.92), in: .capsule)
                Text(names.joined(separator: ", "))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Ink.faint)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: names.isEmpty ? 0 : 34)
        .opacity(names.isEmpty ? 0 : 1)
        .animation(.snappy, value: names)
    }
}

private struct SystemPill: View {
    @Environment(\.theme) private var theme
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(theme.gradient)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(Ink.raised.opacity(0.6), in: .capsule)
            .overlay(Capsule().strokeBorder(theme.accent.opacity(0.25)))
            .frame(maxWidth: .infinity)
    }
}

/// A message from someone you blocked, folded away (as Telegram's apps that offer it do): who it's from and a tap to
/// show it. Only this phone knows: they and everyone else in the group see the chat as normal.
private struct BlockedFold: View {
    @Environment(\.theme) private var theme
    var name: String
    var show: () -> Void
    var body: some View {
        Button(action: show) {
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").font(.system(size: 11))
                Text("You blocked \(String(name.prefix(40)))").foregroundStyle(Ink.dim)
                Text("·").foregroundStyle(Ink.faint)
                Text("Show message").foregroundStyle(theme.accent)
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Ink.faint)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Ink.raised.opacity(0.6), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 34)
        .accessibilityLabel("Message from \(name), who you blocked. Show message")
    }
}

/// Header button for the disappearing-message timer.
private struct TimerMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var conversation: Conversation

    var body: some View {
        let on = conversation.disappearAfter != nil
        Menu {
            // Said plainly: a phone that is locked or closed when a timer ends removes the message when it is next opened.
            SwiftUI.Section("Messages are removed when their time is up, or the next time Pulshade is opened after that.") {
                Button { model.setDisappearing(nil, in: conversation.id) } label: {
                    Label("Off", systemImage: on ? "circle" : "checkmark.circle.fill")
                }
                ForEach(Disappear.allCases) { d in
                    Button { model.setDisappearing(d.rawValue, in: conversation.id) } label: {
                        Label(d.label, systemImage: conversation.disappearAfter == d.rawValue ? "checkmark.circle.fill" : "circle")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "timer")
                if on { Text(Disappear.short(conversation.disappearAfter)) }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(on ? AnyShapeStyle(theme.gradient) : AnyShapeStyle(Ink.dim))
            .padding(.horizontal, on ? 12 : 0)
            .frame(minWidth: 38, minHeight: 38)
            .background(Ink.raised, in: .capsule)
            .overlay(Capsule().strokeBorder(Ink.line))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Disappearing messages")
        .accessibilityLabel("Disappearing messages")
    }
}

extension String {
    /// One to three emoji and nothing else: shown big, like other messengers do.
    var isOnlyEmoji: Bool {
        let trimmed = filter { !$0.isWhitespace }
        return !trimmed.isEmpty && trimmed.count <= 3
            && trimmed.allSatisfy { $0.unicodeScalars.first?.properties.isEmojiPresentation == true || ($0.unicodeScalars.count > 1 && $0.unicodeScalars.first?.properties.isEmoji == true) }
    }
}

/// Live relay status: a heartbeat when connected, a dim dot when not.
struct LinkBadge: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        let online = model.link == .online
        HStack(spacing: 7) {
            ZStack {
                if online, !Platform.reduceMotion {
                    Circle().fill(theme.accent).frame(width: 8, height: 8)
                        .phaseAnimator([1.0, 2.6]) { v, s in v.scaleEffect(s).opacity(2.8 - s) } animation: { _ in .easeOut(duration: 1.4) }
                }
                Circle().fill(online ? AnyShapeStyle(theme.gradient) : AnyShapeStyle(Color.orange)).frame(width: 8, height: 8)
            }
            Image(systemName: online ? "waveform.path.ecg" : "wifi.slash")
                .contentTransition(.symbolEffect(.replace))
        }
        .font(.system(size: 12, weight: .bold))
        .foregroundStyle(online ? AnyShapeStyle(theme.gradient) : AnyShapeStyle(Ink.faint))
        .padding(.horizontal, 11).frame(height: 30)
        .glass(15)
        .animation(.smooth, value: online)
        .help(online ? "Connected" : "No connection. Messages wait on this iPhone and send by themselves.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(online ? "Connected" : "No connection")
    }
}

// MARK: - Details

/// Details and management for any chat: a person's nickname and verification, or a group or
/// channel's name, description, posting rights, admins and members.
struct ConversationInfo: View {
    @Environment(AppModel.self) var model
    @Environment(\.theme) var theme
    @Environment(\.dismiss) var dismiss
    let id: Conversation.ID
    /// Drawn without its scroll view and already faded in, for rendering it in tests.
    var flat = false
    @State private var nickname = ""
    @State var title = ""
    @State var about = ""
    @State var avatar: Data?
    @State var copied = false
    @State private var pulseCheck = false
    @State var confirmDelete = false
    @State private var confirmRemove = false
    @State private var confirmBlock = false
    @State var pending: Pending?
    @State private var reporting: ReportSubject?
    @State var adding = false
    /// A member whose profile is open.
    @State var profileOf: MemberRef?
    /// Flips on as the sheet opens, so the profile eases in instead of just appearing.
    @State private var arrived = false

    var body: some View {
        if let c = model.conversation(id) {
            let person = c.kind == .direct ? model.contact(c.members.first ?? "", in: c.persona) : nil
            VStack(spacing: 0) {
                // Every sheet keeps its title bar, so a person's profile is plainly a profile.
                Group {
                    HStack {
                        Text(c.kind == .direct || person != nil ? "Profile" : c.kind.label)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Ink.text)
                        Spacer()
                        // A look for this chat alone, from the built-in ones.
                        Menu {
                            Picker("Background", selection: Binding(get: { c.backdrop }, set: { model.setBackdrop($0, in: id) })) {
                                Text("Same as other chats").tag(ChatBackground.Style?.none)
                                ForEach(ChatBackground.Style.builtIn) { Text($0.name).tag(ChatBackground.Style?.some($0)) }
                            }
                        } label: { Image(systemName: "paintbrush") }
                            .buttonStyle(IconButtonStyle(size: 26))
                            .accessibilityLabel("Background for this chat")
                        if !c.messages.isEmpty {
                            Button {
                                model.chatFind = ChatFind(conversation: id, query: "", target: nil)
                                dismiss()
                            } label: { Image(systemName: "magnifyingglass") }
                                .buttonStyle(IconButtonStyle(size: 26))
                                .accessibilityLabel("Search this chat")
                        }
                        Button { dismiss() } label: { Image(systemName: "xmark") }
                            .buttonStyle(IconButtonStyle(size: 26))
                            .keyboardShortcut(.cancelAction)
                            .accessibilityLabel("Close")
                    }
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    Rectangle().fill(Ink.line).frame(height: 1)
                }

                scroller {
                    if let person {
                        personProfile(person, in: c)
                            .opacity(arrived || flat ? 1 : 0)
                            .offset(y: arrived || flat ? 0 : 18)
                    }
                    VStack(spacing: 18) {
                        if person == nil {
                            if c.isGroupLike { groupHero(c) } else { identity(c) }
                        }
                        if let persona = c.persona, model.isBurner(persona) { burnButton(persona) }
                        switch c.kind {
                        case .direct: directSection(c)
                        case .channel where c.isAnnouncements: announcementsSection(c)
                        case .group, .channel: groupSections(c)
                        case .broadcast: membersSection(c)
                        }
                        // A person's chat has its own cards under their profile; everything else keeps this one.
                        if c.isGroupLike { leaveCard(c) }
                        else if c.kind != .direct || model.contact(c.members.first ?? "", in: c.persona) == nil { actions(c) }
                    }
                    .padding(20)
                    .confirms($pending)
                    .opacity(arrived || flat ? 1 : 0)
                    .offset(y: arrived || flat ? 0 : 18)
                    .scaleEffect(arrived || flat ? 1 : 0.96, anchor: .top)
                }
            }
            .background(Ink.base)
            .preferredColorScheme(Ink.scheme)
            .onAppear {
                withAnimation(.smooth(duration: 0.55).delay(0.08)) { arrived = true }
                nickname = model.contact(c.members.first ?? "", in: c.persona)?.nickname ?? ""
                title = c.title
                about = c.about ?? ""
                avatar = c.avatar
            }
            // Changed by another admin while this page is open: shown here too, unless it is being edited, so closing the
            // page doesn't save what was here before over it.
            .onChange(of: c.title) { old, new in if title == old { title = new } }
            .onChange(of: c.about) { old, new in if about == old ?? "" { about = new ?? "" } }
            .onChange(of: c.avatar) { _, new in avatar = new }
            .sheet(isPresented: $adding) { AddPeopleSheet(id: id) }
            .sheet(item: $profileOf) { MemberProfileSheet(fingerprint: $0.fingerprint, conversation: id) }
        }
    }

    @ViewBuilder private func scroller<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if flat { VStack(spacing: 0) { content() } } else { ScrollView { content() }.scrollIndicators(.never) }
    }

    // MARK: Top

    @ViewBuilder private func identity(_ c: Conversation) -> some View {
        if c.kind == .direct, let peer = model.contact(c.members.first ?? "", in: c.persona) {
            personProfile(peer, in: c)
        } else {
            let editable = c.kind != .direct && c.amAdmin && !c.isOldFormat
            VStack(spacing: 10) {
                if editable {
                    AvatarPicker(image: Binding(get: { avatar }, set: { avatar = $0; commitDetails(c) }), seed: c.id.uuidString, size: 84)
                } else {
                    Avatar(image: c.avatar, seed: c.kind == .direct ? (c.members.first ?? "") : c.id.uuidString,
                           size: 84, symbol: c.kind == .direct ? nil : c.kind.symbol)
                }
                if editable {
                    TextField("", text: $title, prompt: Text("Name").foregroundStyle(Ink.faint))
                        .autocorrectionDisabled()
                        .textFieldStyle(.plain)
                        .font(.system(size: 18, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .onSubmit { commitDetails(c) }
                } else {
                    Text(c.title).font(.system(size: 18, weight: .semibold)).foregroundStyle(Ink.text)
                }
                Text(summary(c)).font(.system(size: 12)).foregroundStyle(Ink.faint)
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// A person's whole profile, as they made it: the card with Message, Call and Mute, then the tabs. What only you
    /// set for them (nickname, safety number, pin) and the ways to report, block or delete come after, in
    /// `directSection`.
    private func personProfile(_ peer: Contact, in c: Conversation) -> some View {
        let theirName = peer.name.isEmpty ? "Anonymous" : peer.name
        let shared = model.data.conversations.filter { $0.kind == .group && $0.persona == c.persona && $0.members.contains(peer.fingerprint) }
            .map { ProfileGroupRef(id: $0.id, title: $0.title, avatar: $0.avatar, count: $0.members.count + 1) }
        return VStack(spacing: 14) {
            ProfileHero(avatar: c.avatar ?? peer.avatar, seed: peer.fingerprint,
                        name: peer.nickname.isEmpty ? theirName : peer.nickname,
                        subtitle: peer.isSelf ? "This is you" : peer.nickname.isEmpty ? nil : "Calls themselves \(theirName)",
                        handle: peer.handle, moreHandles: peer.moreHandles ?? [], bio: peer.bio, verified: peer.verified,
                        links: peer.links ?? [], walletChangedAt: peer.walletChangedAt, isMine: peer.isSelf,
                        signingKey: peer.signingKey, facts: peer.isSelf ? [] : friendFacts(peer, in: c, groups: shared.count)) {
                HStack(spacing: 8) {
                    ProfileActionTile(title: "Message", symbol: "bubble.left.fill", prominent: true) { dismiss() }
                    if !peer.isSelf {
                        ProfileActionTile(title: "Call", symbol: "phone.fill") {
                            dismiss()
                            model.startCall(with: peer.fingerprint, persona: c.persona)
                        }
                    }
                    ProfileActionTile(title: c.muted ? "Unmute" : "Mute", symbol: c.muted ? "bell.fill" : "bell.slash.fill") {
                        model.toggleMute(c.id)
                    }
                }
            }
            ProfileTabs(notes: peer.notes ?? [],
                        collectibles: peer.isSelf ? model.showcase(for: c.persona) : model.showcase(of: peer),
                        groups: shared, messages: c.messages, isMine: peer.isSelf,
                        hasCollectibleList: model.collectibleList != nil)
        }
        .padding(.horizontal, 16).padding(.top, 16)
        .frame(maxWidth: .infinity)
    }

    /// When you became friends, the groups you share and how much you've said to each other.
    private func friendFacts(_ peer: Contact, in c: Conversation, groups: Int) -> [ProfileFact] {
        let messages = c.messages.filter { !$0.isSystem }.count
        return [ProfileFact(value: peer.addedAt.formatted(.dateTime.month(.abbreviated).year()), label: "Friends since"),
                ProfileFact(value: "\(groups)", label: groups == 1 ? "Group" : "Groups"),
                ProfileFact(value: messages.formatted(.number.notation(.compactName)), label: messages == 1 ? "Message" : "Messages")]
    }

    private func summary(_ c: Conversation) -> String {
        switch c.kind {
        case .direct: "End-to-end encrypted"
        case .group: "Group · \(c.members.count + 1) members"
        case .channel where c.isAnnouncements: "@\(Announcement.handle) · Official"
        case .channel: c.amAdmin ? "Channel · \(counted(model.followers(of: c).count, "follower"))" : "Channel"
        case .broadcast: "Broadcast list · \(c.members.count == 1 ? "1 person" : "\(c.members.count) people")"
        }
    }

    func commitDetails(_ c: Conversation) {
        model.updateDetails(c.id, title: title, about: about.trimmingCharacters(in: .whitespacesAndNewlines), avatar: avatar)
    }

    private func burnButton(_ persona: UUID) -> some View {
        Button {
            pending = Pending(title: "Burn this persona now?",
                              message: "It's deleted for good, with its chats and contacts.",
                              confirm: "Burn") {
                dismiss()
                model.burn(persona)
            }
        } label: {
            Label("Burn now", systemImage: "flame.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity).frame(height: 36)
                .background(Burn.gradient, in: .rect(cornerRadius: 9))
        }
        .buttonStyle(.plain)
    }

    // MARK: Direct

    /// Under a person's profile: first what only you see (your nickname for them, whether you've checked their safety
    /// number, the chat's encryption, pinning it), then reporting, blocking, removing and deleting, together in red.
    @ViewBuilder private func directSection(_ c: Conversation) -> some View {
        if let fp = c.members.first, let contact = model.contact(fp, in: c.persona) {
            VStack(spacing: 7) {
                ProfileSectionTitle(title: "Only you see this")
                ProfileCard {
                    if !contact.isSelf {
                        manageRow("pencil", "Nickname") {
                            TextField("", text: $nickname, prompt: Text(contact.name.isEmpty ? "Add one" : contact.name)
                                .foregroundStyle(Ink.faint))
                                .autocorrectionDisabled()
                                .textFieldStyle(.plain)
                                .font(.system(size: 15))
                                .foregroundStyle(Ink.text)
                                .multilineTextAlignment(.trailing)
                                .onSubmit { model.rename(fp, to: nickname.trimmingCharacters(in: .whitespaces), persona: c.persona) }
                                // On iPhone the sheet is usually closed without pressing Return.
                                .onDisappear {
                                    let wanted = nickname.trimmingCharacters(in: .whitespaces)
                                    // Only when it was changed here; their own name, typed out, isn't a nickname.
                                    let held = model.contact(fp, in: c.persona)?.nickname ?? ""
                                    if wanted != held, wanted != contact.name { model.rename(fp, to: wanted, persona: c.persona) }
                                }
                        }
                        RowDivider(inset: 52)
                        Button { pulseCheck = true } label: {
                            manageRow(contact.verified ? "checkmark.seal.fill" : "checkmark.seal", "Safety number") {
                                HStack(spacing: 6) {
                                    Text(contact.verified ? "Verified" : "Not verified")
                                        .font(.system(size: 14))
                                        .foregroundStyle(contact.verified ? theme.accent : Ink.faint)
                                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.faint)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .sheet(isPresented: $pulseCheck) { PulseCheckView(fingerprint: fp, persona: c.persona) }
                        RowDivider(inset: 52)
                    }
                    manageRow("lock.fill", "Encryption") {
                        Text(summary(c)).font(.system(size: 14)).foregroundStyle(Ink.faint)
                    }
                    RowDivider(inset: 52)
                    Button { model.togglePin(id) } label: {
                        manageRow(c.pinned ? "pin.slash" : "pin", c.pinned ? "Unpin chat" : "Pin chat to top") { EmptyView() }
                    }
                    .buttonStyle(.plain)
                }
            }
            ProfileCard {
                if !contact.isSelf {
                    Button { reporting = ReportSubject(key: contact.signingKey, handle: nil, name: contact.name) } label: {
                        manageRow("flag", "Report", tint: .red) { EmptyView() }
                    }
                    .buttonStyle(.plain)
                    .sheet(item: $reporting) { ReportSheet(subject: $0) }
                    RowDivider(inset: 52)
                    Button { confirmBlock = true } label: {
                        manageRow("hand.raised", "Block", tint: .red) { EmptyView() }
                    }
                    .buttonStyle(.plain)
                    .confirmationDialog("Block \(contact.displayName)?", isPresented: $confirmBlock, titleVisibility: .visible) {
                        Button("Block", role: .destructive) {
                            dismiss()
                            model.blockContact(fp, persona: c.persona)
                        }
                    } message: {
                        Text("Deleted on your side; anything they send is dropped. They aren't told. Unblock in Privacy & Security.")
                    }
                    if !contact.hidden {
                        RowDivider(inset: 52)
                        Button { confirmRemove = true } label: {
                            manageRow("person.crop.circle.badge.minus", "Remove contact", tint: .red) { EmptyView() }
                        }
                        .buttonStyle(.plain)
                        .confirmationDialog(RemoveContact.title(contact), isPresented: $confirmRemove, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) {
                                dismiss()
                                model.removeContact(fp, persona: c.persona)
                            }
                        } message: {
                            Text(RemoveContact.detail)
                        }
                    }
                    RowDivider(inset: 52)
                }
                Button { confirmDelete = true } label: {
                    manageRow("trash", "Delete chat", tint: .red) { EmptyView() }
                }
                .buttonStyle(.plain)
                .confirmationDialog(c.deleteWarning.title, isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        dismiss()
                        model.delete(id)
                    }
                } message: {
                    Text(c.deleteWarning.detail)
                }
            }
        }
    }

    func manageRow<Trailing: View>(_ symbol: String, _ title: String, tint: Color? = nil,
                                           @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(tint.map { $0.opacity(0.9) } ?? theme.accent).frame(width: 26)
            Text(title).font(.system(size: 15)).foregroundStyle(tint.map { $0.opacity(0.9) } ?? Ink.text).lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
        .contentShape(.rect)
    }

    // MARK: Bottom

    private func actions(_ c: Conversation) -> some View {
        Card {
            Button { model.togglePin(id) } label: {
                Field(label: c.pinned ? "Unpin" : "Pin to top") { Image(systemName: c.pinned ? "pin.slash" : "pin").foregroundStyle(Ink.dim) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Divider().overlay(Ink.line)
            Button { model.toggleMute(id) } label: {
                Field(label: c.muted ? "Unmute" : "Mute notifications") {
                    Image(systemName: c.muted ? "bell" : "bell.slash").foregroundStyle(Ink.dim)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if c.kind == .direct, let fp = c.members.first, let contact = model.contact(fp, in: c.persona) {
                Divider().overlay(Ink.line)
                Button { reporting = ReportSubject(key: contact.signingKey, handle: nil, name: contact.name) } label: {
                    Field(label: "Report") { Image(systemName: "flag").foregroundStyle(Ink.dim) }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sheet(item: $reporting) { ReportSheet(subject: $0) }
                if !contact.isSelf {
                    Divider().overlay(Ink.line)
                    Button { confirmBlock = true } label: {
                        HStack {
                            Text("Block").foregroundStyle(Color.red.opacity(0.9))
                            Spacer()
                            Image(systemName: "hand.raised").foregroundStyle(Color.red.opacity(0.9))
                        }
                        .font(.system(size: 13, weight: .medium))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .confirmationDialog("Block \(contact.displayName)?", isPresented: $confirmBlock, titleVisibility: .visible) {
                        Button("Block", role: .destructive) {
                            dismiss()
                            model.blockContact(fp, persona: c.persona)
                        }
                    } message: {
                        Text("Deleted on your side; anything they send is dropped. They aren't told. Unblock in Privacy & Security.")
                    }
                }
                if !contact.hidden && !contact.isSelf {
                    Divider().overlay(Ink.line)
                    Button { confirmRemove = true } label: {
                        HStack {
                            Text("Remove contact").foregroundStyle(Color.red.opacity(0.9))
                            Spacer()
                        }
                        .font(.system(size: 13, weight: .medium))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .confirmationDialog(RemoveContact.title(contact), isPresented: $confirmRemove, titleVisibility: .visible) {
                        Button("Remove", role: .destructive) {
                            dismiss()
                            model.removeContact(fp, persona: c.persona)
                        }
                    } message: {
                        Text(RemoveContact.detail)
                    }
                }
            }
            Divider().overlay(Ink.line)
            Button { confirmDelete = true } label: {
                HStack {
                    Text(c.kind == .direct || c.amOwner || c.kind == .broadcast ? "Delete chat" : c.kind == .channel && !c.isAnnouncements ? "Leave channel" : "Leave")
                        .foregroundStyle(Color.red.opacity(0.9))
                    Spacer()
                }
                .font(.system(size: 13, weight: .medium))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .confirmationDialog(c.deleteWarning.title, isPresented: $confirmDelete, titleVisibility: .visible) {
                Button(c.kind == .direct || c.amOwner || c.kind == .broadcast ? "Delete" : "Leave", role: .destructive) {
                    dismiss()
                    model.delete(id)
                }
            } message: {
                Text(c.deleteWarning.detail + (model.isFollower(c) && !model.canTellInviter(c)
                     ? " The person who added you can't be reached, so the staff won't be told: you leave on this device only."
                     : ""))
            }
        }
    }
}

/// A titled group of rows, like System Settings.
struct Card<Content: View>: View {
    var title: String?
    /// A short explanation under the card.
    var footer: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title { ProfileSectionTitle(title: title) }
            VStack(alignment: .leading, spacing: 10) { content }
                .font(.system(size: 14))
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Ink.surface, in: .rect(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Ink.line))
            if let footer {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.faint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
            }
        }
    }
}

/// A label on the left and a value or control on the right.
struct Field<Trailing: View>: View {
    var label: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack {
            Text(label).foregroundStyle(Ink.text)
            Spacer()
            trailing
        }
        .font(.system(size: 13))
    }
}

/// Where a message's row is on screen (`Bubble.rowBox`).
private final class RowBox {
    var rect = CGRect.zero
}

/// Holding a message: on the phone it lifts into `MessageFocus`; elsewhere the system menu opens.
private struct HoldToLift: ViewModifier {
    var lift: (() -> Void)?
    var menu: AnyView
    func body(content: Content) -> some View {
        if let lift {
            content.simultaneousGesture(LongPressGesture(minimumDuration: 0.3).onEnded { _ in
                Haptics.tick()
                lift()
            })
        } else {
            content.contextMenu { menu }
        }
    }
}

/// A message lifted into `MessageFocus`, and where its row was.
private struct LiftedMessage: Equatable {
    var id: UUID
    var frame: CGRect
}

/// Adds the swipe-to-reply drag, except on system messages.
private struct PhoneSwipe<G: Gesture>: ViewModifier {
    var enabled: Bool
    var gesture: G
    func body(content: Content) -> some View {
        if enabled { content.simultaneousGesture(gesture) } else { content }
    }
}

/// The Message and Call buttons on a person's profile.
struct ProfileActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Ink.text)
            .padding(.horizontal, 18)
            .frame(height: 38)
            .background(Ink.surface, in: .capsule)
            .overlay(Capsule().strokeBorder(Ink.line))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.capsule)
    }
}


/// An unsent message goes out like a zap: it flashes bright, swells and blurs into a pulse, and is gone.
struct ZapTransition: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        let gone = phase == .identity ? 0.0 : 1.0
        content
            .brightness(gone * 0.55)
            .saturation(1 + gone * 0.6)
            .scaleEffect(1 + gone * 0.14)
            .blur(radius: gone * 9)
            .opacity(1 - gone)
    }
}

/// New messages slide up; unsent ones zap out. Kept out of the message list's body so it still type-checks quickly.
private let messageTransition: AnyTransition = .asymmetric(
    // A short rise and fade, like other messengers: the bubble arrives without the rows around it jumping.
    insertion: .offset(y: 14).combined(with: .opacity),
    removal: AnyTransition(ZapTransition()))

/// Text that can be selected (and so copied), unless its sender asked that it isn't passed on.
private struct SelectableText: ViewModifier {
    var enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.textSelection(.enabled) } else { content.textSelection(.disabled) }
    }
}

/// Picks the chat to forward a message to: this persona's chats where you can write. Tapping one sends it there.
struct ForwardSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var message: Message
    var from: Conversation.ID
    @State private var query = ""

    private var targets: [Conversation] {
        let all = model.forwardTargets(from: from)
        guard !query.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Forward to").font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.text)
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.buttonStyle(.plain).foregroundStyle(Ink.dim)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(.horizontal, 16).frame(height: 52)
            TextField("Search", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .padding(10)
                .background(Ink.surface, in: .rect(cornerRadius: 10))
                .padding(.horizontal, 16).padding(.bottom, 8)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(targets) { c in
                        Button {
                            model.forward(message, from: from, to: c.id)
                            Haptics.tick()
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                Avatar(image: c.avatar ?? (c.kind == .direct ? model.contact(c.members.first ?? "")?.avatar : nil),
                                       seed: c.kind == .direct ? (c.members.first ?? c.id.uuidString) : c.id.uuidString,
                                       size: 40, symbol: c.kind == .direct ? nil : c.kind.symbol, showsStory: false)
                                Text(c.title).font(.system(size: 16)).foregroundStyle(Ink.text).lineLimit(1)
                                Spacer()
                                Image(systemName: "arrowshape.turn.up.right").foregroundStyle(Ink.faint)
                            }
                            .padding(.horizontal, 16).padding(.vertical, 8)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                    if targets.isEmpty {
                        Text(query.isEmpty ? "No chats to forward to" : "No chats match")
                            .font(.system(size: 13)).foregroundStyle(Ink.faint).padding(.top, 30)
                    }
                }
            }
        }
        .background(Ink.base)
    }
}
