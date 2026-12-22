import SwiftUI
#if canImport(PulshadeShared)
import PulshadeShared
#endif

enum Section: String, CaseIterable, Identifiable {
    case chats, contacts, burn, people, settings
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .chats: "bubble.left.and.bubble.right.fill"
        case .contacts: "person.2.fill"
        case .burn: "flame.fill"
        case .people: "qrcode"
        case .settings: "gearshape.fill"
        }
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            #if os(iOS)
            PhoneMainView()
            #else
            EmptyView() // macOS: test build only
            #endif
        }
        .sheet(isPresented: Binding(get: { model.openedCode != nil }, set: { if !$0 { model.openedCode = nil } })) {
            ScanSheet(initial: model.openedCode)
        }
        .sheet(item: Binding(get: { model.openedGroupLink }, set: { model.openedGroupLink = $0 })) { JoinGroupSheet(code: $0.code) }
        // A short link: looked up now Pulshade is open, then opened like the link it stands for.
        .onChange(of: model.openedShort, initial: true) { _, code in
            guard let code else { return }
            model.openedShort = nil
            Task { await model.openShortLink(code) }
        }
        .alert("Couldn't open the link", isPresented: Binding(get: { model.linkProblem != nil }, set: { if !$0 { model.linkProblem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.linkProblem ?? "")
        }
        .alert("Some saved items couldn't be opened",
               isPresented: Binding(get: { model.setAsideNotice != nil }, set: { if !$0 { model.setAsideNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            let count = model.setAsideNotice ?? 0
            Text("\(count == 1 ? "One saved item" : "\(count) saved items") couldn't be read by this version, so \(count == 1 ? "it was" : "they were") kept aside safely on this iPhone. Updating PULSHADE may bring \(count == 1 ? "it" : "them") back.")
        }
        .microphoneAlert(Binding(get: { model.callProblem }, set: { model.callProblem = $0 }))
        .overlay { CallView() }
        .overlay { PersonaSwitchOverlay() }
        .animation(.smooth(duration: 0.3), value: model.call == nil)
        // A glowing picture anywhere in the app plays its story from here.
        .background {
            Color.clear.viewerCover(item: Binding(get: { model.storyToOpen }, set: { model.storyToOpen = $0 })) { reel in
                StoryViewer(stories: reel.stories, start: reel.start, following: reel.following, preceding: reel.preceding)
            }
        }
    }
}

#if os(iOS)
/// The story camera sliding in from the left of the chats, under the finger, as on Instagram.
@Observable final class CameraSlide {
    /// How far in the camera is, 0 to 1. Nil when it's away (and not running).
    var progress: CGFloat?
    /// The screen's width, which a full slide covers.
    var width: CGFloat = 390
    /// A sideways swipe has taken hold and is moving the camera, or the tab beside this one.
    var dragging = false
    /// When a sideways swipe last let go: a tap that comes with it isn't one.
    @ObservationIgnored var swipeEnded = Date.distantPast
    /// The camera's page is built and waiting off screen, so the first swipe has nothing to wait for.
    var mounted = false
    /// The chat list has sideways drags to itself for now: chats are being picked, or one is swiped open.
    @ObservationIgnored var listBusy = false
    /// The chat being looked at by holding its row, over everything else on the main screen.
    var peek: ChatPeekRequest?
    /// Whether a chat's row is under a point on screen. Set by the chat list.
    @ObservationIgnored var rowUnder: (CGPoint) -> Bool = { _ in false }

    /// Lets go: the camera carries on at the finger's speed (in screen widths a second) and eases into place.
    func settle(open: Bool, speed: CGFloat = 0) {
        dragging = false
        swipeEnded = Date()
        let from = progress ?? 0
        let target: CGFloat = open ? 1 : 0
        let left = target - from
        // The spring wants its starting speed as a share of the way left to go.
        let push = abs(left) > 0.02 ? min(max(speed / left, 0), 14) : 0
        withAnimation(.interpolatingSpring(duration: 0.36, bounce: 0, initialVelocity: push)) {
            progress = target
        } completion: { [self] in
            if !open, !dragging, progress == 0 { progress = nil }
        }
    }
}

/// The chats give way a little as the camera comes across them. A modifier of its own, so only this is worked out
/// again on each frame of a swipe, not the whole main screen.
private struct CameraShift: ViewModifier {
    var slide: CameraSlide
    func body(content: Content) -> some View {
        content.offset(x: (slide.progress ?? 0) * slide.width * 0.3)
    }
}

/// The story camera's page, kept just off the left edge once the chats have settled, so a swipe only has to move it.
/// The camera itself is off until the page starts to show.
private struct CameraPage: View {
    var slide: CameraSlide
    var screenHeight: CGFloat
    /// Where a swipe to put it away took hold, so the page moves from under the finger without a jump.
    @State private var anchor: CGFloat?

    var body: some View {
        if slide.mounted || slide.progress != nil {
            let progress = slide.progress ?? 0
            SlidCamera(live: slide.progress != nil, slide: slide).equatable()
                .offset(x: -(1 - progress) * slide.width)
                // Swipe left on the picture to put the camera away, following the finger like opening it.
                // The bottom controls (looks, shutter) keep their own touches.
                .simultaneousGesture(DragGesture(minimumDistance: 10, coordinateSpace: .global)
                    .onChanged { drag in
                        let dx = drag.translation.width, dy = drag.translation.height
                        if anchor == nil {
                            guard slide.progress == 1, dx < 0, abs(dx) > abs(dy) * 1.3,
                                  drag.startLocation.y < screenHeight - 230 else { return }
                            anchor = dx
                            slide.dragging = true
                        }
                        slide.progress = min(max(1 + (dx - (anchor ?? dx)) / slide.width, 0), 1)
                    }
                    .onEnded { drag in
                        guard let start = anchor else { return }
                        anchor = nil
                        let speed = drag.velocity.width / slide.width
                        let at = min(max(1 + (drag.translation.width - start) / slide.width, 0), 1)
                        let shut = at + speed * 0.18 < 0.5
                        if shut { Haptics.tick() }
                        slide.settle(open: !shut, speed: speed)
                    })
                .opacity(slide.progress == nil ? 0 : 1)
                .allowsHitTesting(slide.progress != nil)
                .accessibilityHidden(progress < 1)
        }
    }
}

/// The look at a chat that holding its row brings up, over the tabs and the tab bar. It goes away with anything that
/// takes the screen: the lock, the cover, leaving the app, or the chat being deleted.
private struct ChatPeekLayer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    var slide: CameraSlide

    var body: some View {
        ZStack {
            if let request = slide.peek, model.phase == .unlocked, !model.covered, model.conversation(request.id) != nil {
                ChatPeek(request: request, close: { slide.peek = nil })
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { slide.peek = nil } }
        .onChange(of: model.covered) { slide.peek = nil }
        .onChange(of: model.phase) { slide.peek = nil }
        .onChange(of: model.activePersona) { slide.peek = nil }
    }
}

/// The camera, drawn again only when it turns on or off, not on every frame of the slide.
private struct SlidCamera: View, Equatable {
    var live: Bool
    var slide: CameraSlide

    static func == (a: SlidCamera, b: SlidCamera) -> Bool { a.live == b.live }

    var body: some View {
        StoryCamera(close: { slide.settle(open: false) }, live: live)
    }
}

/// iPhone: tabs along the bottom, chats pushed onto a navigation stack.
private struct PhoneMainView: View {
    @Environment(AppModel.self) private var model
    @State private var slide = CameraSlide()
    @State private var section: Section = .chats
    @State private var selection: Conversation.ID?
    @State private var switchingPersona = false
    @State private var screenHeight: CGFloat = 800
    /// The tabs in the order the tab bar shows them, which is the order a sideways swipe moves through.
    private static let tabs: [Section] = [.chats, .contacts, .burn, .settings]

    var body: some View {
        TabView(selection: $section) {
            Tab("Chats", systemImage: "bubble.left.and.bubble.right", value: Section.chats) {
                NavigationStack {
                    ChatList(selection: $selection, section: $section)
                        .background(Ink.base)
                        .toolbar(.hidden, for: .navigationBar)
                        .navigationDestination(item: $selection) { id in
                            ConversationView(id: id).toolbar(.hidden, for: .navigationBar)
                        }
                }
            }
            .badge(model.unreadInView)
            Tab("Contacts", systemImage: "person.2", value: Section.contacts) {
                ContactsView(openChat: open).background(Ink.base)
            }
            .badge(model.requests.count + model.groupOffers.count)
            Tab("Burn", systemImage: "flame", value: Section.burn) {
                LeaveView().background(Ink.base)
            }
            // Your account: its picture is the tab. A tap opens settings; double-tapping it switches to your next persona, and holding it picks one or adds one.
            Tab(value: Section.settings) {
                SettingsView().background(Ink.base)
            } label: {
                Label { Text("Me") } icon: { accountIcon }
            }
        }
        .tint(model.theme.accent)
        .modifier(CameraShift(slide: slide))
        .overlay { CameraPage(slide: slide, screenHeight: screenHeight) }
        // Sideways swipes: the camera from the chats, and the tab beside this one from anywhere else.
        .background(SideSwipe(slide: slide, selected: Self.tabs.firstIndex(of: section) ?? 0,
                              select: { index in
                                  guard Self.tabs.indices.contains(index), section != Self.tabs[index] else { return }
                                  section = Self.tabs[index]
                              },
                              allowed: { selection == nil && !slide.listBusy && slide.peek == nil }))
        .overlay { ChatPeekLayer(slide: slide) }
        .task {
            // Once the chats have had a moment to settle, the camera's page is built ahead of the first swipe.
            try? await Task.sleep(for: .seconds(1))
            slide.mounted = true
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { slide.width = max($0, 1) }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { screenHeight = $0 }
        .environment(slide)
        .inAppBanners()
        .onChange(of: section, initial: true) {
            model.onChatsTab = section == .chats
            if section == .chats { model.dismissBanner() }
        }
        // Only on the Me tab itself, and the double tap only once Me is open (the first tap opens it).
        .background(TabHold(tab: 3, action: { switchingPersona = true },
                            doubleTap: { if section == .settings { model.switchToNextPersona() } }))
        .sheet(isPresented: $switchingPersona) {
            PersonaSwitcher(done: { switchingPersona = false })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        #if DEBUG
        .onAppear {
            // Screenshots: PULSHADE_DEMO_SCREEN=contacts|burn|settings|chat opens that screen (Invite is a page in Account: PULSHADE_DEMO_SETTINGS=invite).
            guard AppModel.demoRequested else { return }
            // PULSHADE_DEMO_CHAT=Kai opens the chat with that title.
            if let title = ProcessInfo.processInfo.environment["PULSHADE_DEMO_CHAT"],
               let chat = model.data.conversations.first(where: { $0.title == title }) { open(chat.id); return }
            guard let name = ProcessInfo.processInfo.environment["PULSHADE_DEMO_SCREEN"] else { return }
            if name == "chat", let first = model.data.conversations.first { open(first.id) }
            else if let s = Section(rawValue: name) { section = s }
        }
        #endif
        .onChange(of: model.requestedConversation, initial: true) { _, id in
            guard let id, model.conversation(id) != nil else { return }
            open(id)
            model.requestedConversation = nil
        }
        .onChange(of: model.openedHandle, initial: true) { _, handle in
            if handle != nil { section = .contacts }
        }
        // The open chat was deleted (by them, another of your devices, a burn or a block): go back to the list
        // rather than leave an empty screen.
        .onChange(of: selection.map { model.conversation($0) == nil } ?? false) { _, gone in
            if gone { selection = nil }
        }
        // Switching persona closes a chat that belongs to another: what's on screen must always be the persona that
        // sends.
        .onChange(of: model.activePersona) {
            if let open = selection, let c = model.conversation(open), !model.belongsHere(c) { selection = nil }
        }
    }

    private func open(_ id: Conversation.ID) {
        model.becomeOwner(of: id)
        section = .chats
        selection = id
        model.markRead(id)
    }

    /// The active persona's picture as a round image for the tab bar, which only takes images, and turns any image
    /// into a one-colour shape unless it's marked to keep its own colours.
    private var accountIcon: Image {
        // Drawn once per picture: this runs every time anything on the main screen changes, and a new image each
        // time also makes iOS rebuild the tab bar.
        let avatar = model.activeProfile.avatar
        let key = avatar.map { "p-\($0.count)-\($0.hashValue)" }
            ?? "a-\(model.fingerprint)-\(Signature.tint(for: model.fingerprint, model: model))"
        if let kept = Self.keptIcon, kept.key == key { return kept.image }
        let made = drawAccountIcon()
        Self.keptIcon = (key, made)
        return made
    }

    private static var keptIcon: (key: String, image: Image)?

    private func drawAccountIcon() -> Image {
        let size = CGSize(width: 28, height: 28)
        let picture: UIImage? = model.activeProfile.avatar.flatMap(UIImage.init(data:)) ?? {
            let renderer = ImageRenderer(content: PulseArt(tint: Signature.tint(for: model.fingerprint, model: model), size: 28)
                .frame(width: 28, height: 28))
            renderer.scale = 3
            return renderer.uiImage
        }()
        guard let picture else { return Image(systemName: "person.crop.circle") }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let round = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).addClip()
            // Fill the circle, cropping the longer side, as a profile picture does.
            let scale = max(size.width / picture.size.width, size.height / picture.size.height)
            let drawn = CGSize(width: picture.size.width * scale, height: picture.size.height * scale)
            picture.draw(in: CGRect(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2,
                                    width: drawn.width, height: drawn.height))
        }
        return Image(uiImage: round.withRenderingMode(.alwaysOriginal)).renderingMode(.original)
    }
}

/// Holding one tab of the tab bar, which SwiftUI has no gesture for. iOS draws the tab buttons in a layer of its own,
/// keeps their touches to itself, and rebuilds the buttons whenever the bar redraws (a new picture on the tab, a theme
/// change), taking any gesture put on them along. So the long press and double tap sit on the window, which sees every
/// touch, and only take touches that land on this tab's place while the bar is showing.
private struct TabHold: UIViewRepresentable {
    /// Which tab, counting from the first.
    var tab: Int
    var action: () -> Void
    /// A quick double tap on the same tab, if it should do something.
    var doubleTap: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.coordinator = context.coordinator
        return probe
    }

    func updateUIView(_ probe: Probe, context: Context) {
        context.coordinator.tab = tab
        context.coordinator.action = action
        context.coordinator.doubleTap = doubleTap
        probe.attach()
    }

    final class Probe: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        func attach() {
            guard let window else { return }
            coordinator?.attach(to: window)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var tab = 0
        var action: () -> Void = {}
        var doubleTap: (() -> Void)?
        static let name = "pulshade.tabhold"
        static let doubleName = "pulshade.tabdouble"
        /// The tab's place on screen and when it was last looked up: finding it walks every view, so not on each touch.
        private var cached: (frame: CGRect, at: Date)?

        /// Where this tab's button sits on screen now, or nil when the tab bar isn't showing.
        private func target(in window: UIWindow) -> CGRect? {
            if let cached, Date.now.timeIntervalSince(cached.at) < 1 { return cached.frame.isNull ? nil : cached.frame }
            var places: [CGRect] = []
            func showing(_ view: UIView) -> Bool {
                var v: UIView? = view
                while let current = v {
                    if current.isHidden || current.alpha < 0.05 { return false }
                    v = current.superview
                }
                return true
            }
            func collect(_ view: UIView) {
                if String(describing: type(of: view)).contains("TabButton"), view.bounds.width > 0, showing(view) {
                    let frame = view.convert(view.bounds, to: window).integral
                    if window.bounds.intersects(frame), !places.contains(frame) { places.append(frame) }
                }
                view.subviews.forEach(collect)
            }
            collect(window)
            var found: CGRect?
            if places.count > tab {
                let xs = places.map(\.midX), ys = places.map(\.midY)
                let across = (xs.max()! - xs.min()!) >= (ys.max()! - ys.min()!)
                found = places.sorted { across ? $0.minX < $1.minX : $0.minY < $1.minY }[tab]
            }
            cached = (found ?? .null, .now)
            return found
        }

        /// Puts the long press and double tap on the window, once.
        func attach(to window: UIWindow) {
            let names = Set((window.gestureRecognizers ?? []).compactMap(\.name))
            if !names.contains(Self.name) {
                let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
                press.name = Self.name
                press.minimumPressDuration = 0.4
                press.cancelsTouchesInView = false
                press.delegate = self
                window.addGestureRecognizer(press)
            }
            // The tap still selects the tab; this only notices the second one, and holds back no other touch.
            if !names.contains(Self.doubleName) {
                let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
                tap.name = Self.doubleName
                tap.numberOfTapsRequired = 2
                tap.cancelsTouchesInView = false
                tap.delaysTouchesEnded = false
                tap.delegate = self
                window.addGestureRecognizer(tap)
            }
        }

        /// Only touches on this tab reach these gestures; everywhere else they never hear of it.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let window = gestureRecognizer.view as? UIWindow, let frame = target(in: window) else { return false }
            return frame.insetBy(dx: -4, dy: -4).contains(touch.location(in: window))
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard tap.state == .ended else { return }
            doubleTap?()
        }

        @objc func pressed(_ press: UILongPressGestureRecognizer) {
            guard press.state == .began else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            action()
        }
    }
}
#endif

// MARK: - Chat list

private struct ChatList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Binding var selection: Conversation.ID?
    @Binding var section: Section
    @State private var filter: ConversationKind?
    @State private var search = ""
    /// Bumped by Return in the search field, which looks the typed @handle up.
    @State private var searchSubmitted = 0
    @FocusState private var searchFocused: Bool
    private var searching: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty }
    @State private var composing = false
    /// The story camera and viewer are shown from here, not from the story strip: it sits in a lazy list whose rows
    /// SwiftUI throws away and rebuilds, and whatever they were showing went with them.
    @State private var composingStory = false
    @State private var viewingStory: StoryReel?
    @State private var confirmDelete: Conversation?
    @State private var confirmClear = false
    @State private var scanningCode = false
    @State private var addingFriend = false
    @State private var choosingUsername = false
    @State private var savingRecovery = false
    /// How tall the search bar and stories are together, so the list can snap past them.
    @State private var storiesHeight: CGFloat = 0
    /// Where the story strip is on screen, kept out of view state: it changes with every scroll frame.
    @State private var stripBox = FrameBox()
    /// Showing the archived chats instead of the rest.
    @State private var showingArchive = false
    /// Showing the message requests (chats from people not in your contacts) instead of the rest.
    @State private var showingRequests = false
    /// The chats picked (held on a picture). Empty while not picking.
    @State private var picked: Set<Conversation.ID> = []
    /// A hold-and-slide over the pictures under way.
    @State private var paint: Paint?
    /// Where each chat row on screen is in the list, for the slide to find the row under the finger. Kept out of view
    /// state, like `stripBox`.
    @State private var rowFrames = RowFrames()
    /// A row being swiped left, and the one left open with its buttons showing.
    @State private var swipe: RowSwipe?
    @State private var opened: Conversation.ID?
    /// When a sideways swipe on a row last ended. The row moves under the finger, so letting go also counts as a tap on
    /// it; that tap is ignored, or it would shut the row that was just swiped open.
    @State private var swipeEnded = Date.distantPast
    /// True while a finger is swiping a row. A swipe the list takes over (to scroll) never ends, it only stops; this
    /// going false is what puts the row back.
    @GestureState private var swipingRow = false
    /// Several chats waiting for "Delete" to be confirmed.
    @State private var confirmDeleteMany: [Conversation.ID] = []
    /// Where the list's top left corner is on screen. Kept out of view state, like `stripBox`.
    @State private var listOrigin = PointBox()
    /// How far the list is pulled down past its top, and whether a pull is checking for new messages now.
    @State private var pullState = PullState()
    @State private var refreshing = false
    #if os(iOS)
    @Environment(CameraSlide.self) private var slide
    #endif

    private var picking: Bool { !picked.isEmpty }

    private struct Paint {
        /// Picking the rows passed over, or letting them go: whichever the first row wasn't.
        var adding: Bool
        var anchor: Int
        var before: Set<Conversation.ID>
    }

    private struct RowSwipe: Equatable {
        var id: Conversation.ID
        var dx: CGFloat
    }

    /// How far a swiped row stays open to show its two buttons, and past where letting go archives it.
    private static let revealWidth: CGFloat = 168
    private static let fullSwipe: CGFloat = 230

    private var items: [Conversation] {
        model.sortedConversations.filter { c in
            (filter == nil || c.kind == filter) && (c.isRequest == true) == showingRequests
                && (showingRequests || c.archived == showingArchive) &&
                (search.isEmpty || c.title.localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Lock on the left, scan and a new chat on the right, and the title between them.
            HStack(spacing: 8) {
                Button { Haptics.tick(); model.lock() } label: { Image(systemName: "lock.fill") }
                    .buttonStyle(BarButtonStyle())
                    .help("Lock Pulshade")
                    .accessibilityLabel("Lock")
                Spacer(minLength: 4)
                Menu {
                    Button("Clear all chats…", role: .destructive) { confirmClear = true }
                        .disabled(model.clearableChats.isEmpty)
                } label: {
                    HStack(spacing: 4) {
                        Text("Chats").font(.system(size: 20, weight: .bold)).foregroundStyle(Ink.text)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.faint)
                    }
                    // Checking for new messages: beside the heading, so the list stays where it is.
                    .overlay(alignment: .trailing) {
                        if refreshing {
                            ProgressView().controlSize(.small).tint(Ink.dim)
                                .offset(x: 26)
                                .transition(.opacity.combined(with: .scale(scale: 0.6)))
                                .accessibilityLabel("Checking for new messages")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Chats, more")
                Spacer(minLength: 4)
                Button { scanningCode = true } label: { Image(systemName: "qrcode.viewfinder") }
                    .buttonStyle(BarButtonStyle())
                    .help("Scan a code")
                    .accessibilityLabel("Scan a code")
                Button { composing = true } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(BarButtonStyle(prominent: true))
                    .keyboardShortcut("n")
                    .help("New  ⌘N")
                    .accessibilityLabel("New chat")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 12)

            // Search and stories scroll away with the chats, as in Telegram, so the list gets the whole screen;
            // the filters stay pinned under the heading.
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    VStack(spacing: 0) {
                        searchField
                        // While searching, the results take the place of stories and filters, as in Telegram.
                        if !searching {
                            StoryStrip(composing: $composingStory, viewing: $viewingStory)
                                .padding(.vertical, 12)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("chatlist")) } action: { stripBox.rect = $0 }
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { storiesHeight = searching ? 0 : $0 }
                    if searching {
                        ChatSearchResults(query: search, submitted: searchSubmitted) { id in
                            selection = id
                            search = ""; searchFocused = false
                        }
                        .padding(.top, 4)
                    } else {
                        SwiftUI.Section {
                            rows
                        } header: {
                            FilterChips(filter: $filter)
                                .padding(.horizontal, 16)
                                .padding(.bottom, 8)
                                .background(Ink.base)
                        }
                    }
                }
            }
            .scrollIndicators(.never)
            .scrollDismissesKeyboard(.immediately)
            .scrollTargetBehavior(StoriesSnap(height: storiesHeight))
            // Pull down to check for new messages now. Done here rather than with iOS's own pull to refresh, which
            // holds the whole list a spinner's height lower while it works: the chats sat away from where they were
            // drawn, and a tap opened the chat above or below. Here nothing moves: the ring shows in the gap the pull
            // opens, and the spinner sits beside the heading.
            .onScrollGeometryChange(for: CGFloat.self) { max(0, -($0.contentOffset.y + $0.contentInsets.top)).rounded() } action: { old, new in
                if pullState.held, !refreshing, (old < PullState.enough) != (new < PullState.enough) { Haptics.tick() }
                pullState.distance = new
            }
            .onScrollPhaseChange { old, new in
                pullState.held = new == .interacting
                if old == .interacting, new != .interacting, pullState.distance >= PullState.enough { refresh() }
            }
            .overlay(alignment: .top) { PullRing(state: pullState, hidden: refreshing) }
            .coordinateSpace(.named("chatlist"))
            #if os(iOS)
            // Where the list is on screen, for the sideways swipe to tell a chat's row from the space around them.
            .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: { listOrigin.point = $0 }
            #endif
        }
        .overlay(alignment: .bottom) {
            if picking {
                pickBar
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.3), value: picking)
        .onChange(of: swipingRow) { _, held in
            guard !held else { return }
            // A moment later: a swipe that did end has by then been dealt with where it ended.
            DispatchQueue.main.async {
                guard !swipingRow, swipe != nil else { return }
                swipeEnded = Date()
                withAnimation(.snappy(duration: 0.3)) { swipe = nil }
            }
        }
        #if os(iOS)
        // While chats are picked or one is swiped open, sideways drags are the list's own.
        .onChange(of: picking || swipe != nil || opened != nil || paint != nil, initial: true) { _, busy in slide.listBusy = busy }
        .onAppear {
            slide.rowUnder = { [rowFrames, listOrigin] point in
                let local = CGPoint(x: point.x - listOrigin.point.x, y: point.y - listOrigin.point.y)
                return local.y >= 0 && rowFrames.frames.values.contains { $0.contains(local) }
            }
        }
        #endif
        .onChange(of: filter) { picked = []; opened = nil }
        .onChange(of: searching) { picked = []; opened = nil }
        // Chats picked as one persona aren't in the list of the next: Delete would have acted on chats out of sight.
        .onChange(of: model.activePersona) { picked = []; opened = nil; confirmDeleteMany = [] }
        .onChange(of: model.archivedConversations.isEmpty) { _, empty in
            if empty, showingArchive { withAnimation(.snappy) { showingArchive = false } }
        }
        .confirmationDialog(manyWarning.title,
                            isPresented: Binding(get: { !confirmDeleteMany.isEmpty }, set: { if !$0 { confirmDeleteMany = [] } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let ids = confirmDeleteMany
                if let s = selection, ids.contains(s) { selection = nil }
                withAnimation(.smooth(duration: 0.35)) { model.delete(ids) }
                picked = []
                confirmDeleteMany = []
            }
        } message: {
            Text(manyWarning.detail)
        }
        .confirmationDialog(confirmDelete?.deleteWarning.title ?? "",
                            isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { c in
            Button("Delete", role: .destructive) {
                if selection == c.id { selection = nil }
                model.delete(c.id)
            }
        } message: { c in
            Text(c.deleteWarning.detail)
        }
        .confirmationDialog("Clear all \(model.clearableChats.count) chats?", isPresented: $confirmClear,
                            titleVisibility: .visible) {
            Button("Clear all chats", role: .destructive) {
                selection = nil
                withAnimation(.smooth(duration: 0.35)) { model.clearAllChats() }
            }
        } message: {
            Text("Every one-to-one chat is deleted for both sides. Groups, channels and lists stay.")
        }
        .sheet(isPresented: $composing) {
            NewConversationSheet { id in selection = id }
        }
        .sheet(isPresented: $scanningCode) { ScanSheet() }
        .sheet(isPresented: $addingFriend) { PeopleView(openChat: { id in selection = id }, inSheet: true) }
        .sheet(isPresented: $choosingUsername) { UsernameSheet() }
        .sheet(isPresented: $savingRecovery) { RecoverySheet() }
        // Each cover on an anchor of its own: two full-screen covers on one view cancel each other out.
        .background { Color.clear.storyCamera(isPresented: $composingStory) }
        .background {
            Color.clear.viewerCover(item: $viewingStory) { reel in
                StoryViewer(stories: reel.stories, start: reel.start, following: reel.following, preceding: reel.preceding)
            }
        }
    }

    /// A rounded bar, as in Telegram. It searches chats, contacts and messages, and finds anyone by @handle.
    private var searchField: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Ink.faint)
                TextField("", text: $search, prompt: Text("Search chats, people or @username").foregroundStyle(Ink.faint))
                    .autocorrectionDisabled()
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .foregroundStyle(Ink.text)
                    .focused($searchFocused)
                    .submitLabel(.search)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .onSubmit { searchSubmitted += 1 }
                if !search.isEmpty {
                    Button { search = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                            .foregroundStyle(Ink.faint)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Ink.raised, in: .capsule)
            .contentShape(.capsule)
            .onTapGesture { searchFocused = true }
            if searchFocused || searching {
                Button("Cancel") {
                    withAnimation(.snappy(duration: 0.25)) { search = ""; searchFocused = false }
                }
                .buttonStyle(.plain)
                .font(.system(size: 16))
                .foregroundStyle(theme.accent)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: searchFocused)
        .padding(.horizontal, 16)
    }

    @ViewBuilder private var rows: some View {
        let archived = model.archivedConversations.filter { $0.isRequest != true }
        let requests = model.messageRequests
        if model.recoveryReminderDue, search.isEmpty { RecoveryReminder { savingRecovery = true } }
        if model.sortedConversations.isEmpty, filter == nil, search.isEmpty {
            // Nothing here yet: say how to start, with or without a username.
            GettingStartedCard(addFriend: { addingFriend = true }, chooseUsername: { choosingUsername = true })
        } else {
            LazyVStack(spacing: 1) {
                if showingRequests {
                    requestsHeader(count: requests.count)
                } else if showingArchive {
                    archiveHeader(count: archived.count)
                } else if filter == nil, search.isEmpty {
                    if !requests.isEmpty { requestsRow(requests) }
                    if !archived.isEmpty { archivedRow(archived) }
                }
                if items.isEmpty {
                    Constellation(symbol: showingRequests ? "tray" : showingArchive ? "archivebox" : (filter?.symbol ?? "bubble.left.and.bubble.right"),
                                  text: !search.isEmpty ? "No results" : showingRequests ? "No message requests" : showingArchive ? "Nothing archived" : "No conversations")
                        .padding(.top, 80)
                } else {
                    ForEach(items) { c in row(c) }
                }
            }
            .padding(.horizontal, 8)
            // Room for the bar of actions while picking, so the last chat can scroll out from under it.
            .padding(.bottom, picking ? 90 : 12)
        }
    }

    private func row(_ c: Conversation) -> some View {
        let dx = swipe?.id == c.id ? swipe!.dx : (opened == c.id ? -Self.revealWidth : 0)
        return ZStack(alignment: .trailing) {
            if dx < 0 { swipeButtons(c, dx: dx) }
            Button { tap(c) } label: {
                ChatRow(conversation: c, selected: !picking && selection == c.id, openStory: { viewingStory = $0 },
                        picked: picking ? picked.contains(c.id) : nil, hold: hold(for: c), menu: AnyView(rowMenu(c)),
                        peek: picking ? nil : peek(for: c))
                    .background(dx < 0 ? Ink.base : .clear)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ChatRow.spoken(c, model: model))
            .offset(x: dx)
        }
        .clipShape(.rect(cornerRadius: 10))
        #if os(iOS)
        .simultaneousGesture(swipeGesture(c), including: picking ? .none : .all)
        #endif
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("chatlist")) } action: { rowFrames.frames[c.id] = $0 }
        .onDisappear { rowFrames.frames[c.id] = nil }
        .transition(.asymmetric(insertion: .scale(scale: 0.9).combined(with: .opacity), removal: .opacity))
    }

    @ViewBuilder private func rowMenu(_ c: Conversation) -> some View {
        Button(c.pinned ? "Unpin" : "Pin") { model.togglePin(c.id) }
        Button(c.muted ? "Unmute" : "Mute") { model.toggleMute(c.id) }
        Button(c.archived ? "Unarchive" : "Archive") { model.setArchived([c.id], !c.archived) }
        Button("Select") { Haptics.tick(); picked = [c.id]; opened = nil }
        Divider()
        Button("Delete…", role: .destructive) { confirmDelete = c }
    }

    /// Holding a chat shows its last messages and these actions (`ChatPeek`), without opening it.
    private func peek(for c: Conversation) -> (() -> Void)? {
        #if os(iOS)
        return {
            guard swipe == nil, opened == nil, !slide.dragging, slide.peek == nil else { return }
            Haptics.snap()
            searchFocused = false
            let id = c.id
            slide.peek = ChatPeekRequest(id: id, actions: [
                .init(title: c.pinned ? "Unpin" : "Pin", symbol: c.pinned ? "pin.slash" : "pin") { model.togglePin(id) },
                .init(title: c.muted ? "Unmute" : "Mute", symbol: c.muted ? "bell" : "bell.slash") { model.toggleMute(id) },
                .init(title: c.archived ? "Unarchive" : "Archive", symbol: c.archived ? "tray.and.arrow.up" : "archivebox") {
                    withAnimation(.snappy(duration: 0.3)) { model.setArchived([id], !c.archived) }
                },
                .init(title: "Select", symbol: "checkmark.circle") { picked = [id]; opened = nil },
                .init(title: "Delete…", symbol: "trash", destructive: true) { confirmDelete = model.conversation(id) },
            ], open: {
                guard model.conversation(id) != nil else { return }
                selection = id
                model.markRead(id)
            })
        }
        #else
        return nil
        #endif
    }

    // MARK: Picking chats

    private func tap(_ c: Conversation) {
        // The end of a swipe, not a tap.
        if swipe != nil || Date().timeIntervalSince(swipeEnded) < 0.35 { return }
        #if os(iOS)
        if slide.dragging || Date().timeIntervalSince(slide.swipeEnded) < 0.35 { return }
        // The finger lifting after a hold that opened the preview.
        if slide.peek != nil { return }
        #endif
        if opened != nil {
            withAnimation(.snappy(duration: 0.3)) { opened = nil }
            return
        }
        if picking {
            toggle(c)
            return
        }
        selection = c.id
        model.markRead(c.id)
    }

    /// Checks for new messages now. The spinner stays long enough to be seen.
    private func refresh() {
        guard !refreshing else { return }
        withAnimation(.snappy(duration: 0.2)) { refreshing = true }
        Task {
            async let shown: Void? = try? Task.sleep(for: .milliseconds(600))
            await model.refresh()
            _ = await shown
            withAnimation(.snappy(duration: 0.2)) { refreshing = false }
        }
    }

    private func toggle(_ c: Conversation) {
        Haptics.tick()
        if picked.contains(c.id) { picked.remove(c.id) } else { picked.insert(c.id) }
    }

    private func hold(for c: Conversation) -> PickHold {
        PickHold(began: {
            guard paint == nil, let anchor = items.firstIndex(where: { $0.id == c.id }) else { return }
            Haptics.tick()
            opened = nil
            let next = Paint(adding: !picked.contains(c.id), anchor: anchor, before: picked)
            paint = next
            apply(next, upTo: anchor)
        }, moved: { point in
            guard let paint,
                  let id = rowFrames.frames.first(where: { $0.value.minY <= point.y && point.y < $0.value.maxY })?.key,
                  let index = items.firstIndex(where: { $0.id == id }) else { return }
            apply(paint, upTo: index)
        }, ended: {
            paint = nil
        }, tapped: {
            toggle(c)
        })
    }

    /// Picks, or lets go of, every row from where the hold started to `index`, and gives back the rest to how they were.
    private func apply(_ paint: Paint, upTo index: Int) {
        let span = Set(items[min(paint.anchor, index)...max(paint.anchor, index)].map(\.id))
        let next = paint.adding ? paint.before.union(span) : paint.before.subtracting(span)
        guard next != picked else { return }
        if picked.count != next.count && !(picked.isEmpty && paint.adding) { Haptics.tick() }
        picked = next
    }

    private var manyWarning: (title: String, detail: String) {
        Conversation.deleteWarning(confirmDeleteMany.compactMap { model.conversation($0) })
    }

    /// The actions for the picked chats, floating over the bottom of the list.
    private var pickBar: some View {
        let chats = picked.compactMap { model.conversation($0) }
        let ids = chats.map(\.id)
        let allPinned = !chats.isEmpty && chats.allSatisfy(\.pinned)
        let allMuted = !chats.isEmpty && chats.allSatisfy(\.muted)
        let anyUnread = chats.contains { $0.unread > 0 }
        func done() { withAnimation(.snappy(duration: 0.3)) { picked = [] } }
        return HStack(spacing: 2) {
            Text("\(chats.count)")
                .font(.system(size: 14, weight: .bold).monospacedDigit())
                .foregroundStyle(Ink.onAccent)
                .frame(minWidth: 30, minHeight: 30)
                .background(theme.accent, in: .circle)
                .contentTransition(.numericText())
                .padding(.trailing, 6)
                .accessibilityLabel("\(chats.count) selected")
            pickAction("Read", symbol: "envelope.open", enabled: anyUnread) { model.markRead(ids); done() }
            pickAction(allPinned ? "Unpin" : "Pin", symbol: allPinned ? "pin.slash" : "pin") { model.setPinned(ids, !allPinned); done() }
            pickAction(allMuted ? "Unmute" : "Mute", symbol: allMuted ? "bell" : "bell.slash") { model.setMuted(ids, !allMuted); done() }
            pickAction(showingArchive ? "Unarchive" : "Archive", symbol: showingArchive ? "tray.and.arrow.up" : "archivebox") {
                model.setArchived(ids, !showingArchive)
                done()
            }
            pickAction("Delete", symbol: "trash", tint: .red) { confirmDeleteMany = ids }
            Rectangle().fill(Ink.faint.opacity(0.4)).frame(width: 1, height: 26).padding(.horizontal, 4)
            Button { done() } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(Ink.dim)
                    .frame(width: 34, height: 34).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Done  esc")
            .accessibilityLabel("Done selecting")
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(.regularMaterial, in: .capsule)
        .overlay(Capsule().strokeBorder(Ink.raised, lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        .animation(.snappy(duration: 0.25), value: chats.count)
    }

    private func pickAction(_ label: String, symbol: String, tint: Color? = nil, enabled: Bool = true,
                            action: @escaping () -> Void) -> some View {
        Button { Haptics.tick(); action() } label: {
            VStack(spacing: 2) {
                Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                Text(label).font(.system(size: 9.5, weight: .medium))
            }
            .foregroundStyle(tint ?? Ink.text)
            .frame(width: 50, height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .help(label)
    }

    // MARK: Swiping a chat

    /// Behind a row swiped left: Delete, and Archive at the edge, which stretches with the finger and is what a long
    /// swipe does.
    private func swipeButtons(_ c: Conversation, dx: CGFloat) -> some View {
        let archiveWidth = max(Self.revealWidth / 2, -dx - Self.revealWidth / 2)
        return HStack(spacing: 0) {
            Spacer(minLength: 0)
            Button {
                withAnimation(.snappy(duration: 0.3)) { opened = nil }
                confirmDelete = c
            } label: {
                swipeLabel("Delete", symbol: "trash.fill").frame(width: Self.revealWidth / 2).frame(maxHeight: .infinity).background(.red)
            }
            .buttonStyle(.plain)
            Button {
                withAnimation(.snappy(duration: 0.3)) { opened = nil; model.setArchived([c.id], !c.archived) }
            } label: {
                swipeLabel(c.archived ? "Unarchive" : "Archive", symbol: c.archived ? "tray.and.arrow.up.fill" : "archivebox.fill")
                    .frame(width: archiveWidth, alignment: dx < -Self.fullSwipe ? .leading : .center)
                    .padding(.leading, dx < -Self.fullSwipe ? 22 : 0)
                    .frame(maxHeight: .infinity)
                    .background(Ink.dim)
            }
            .buttonStyle(.plain)
        }
    }

    private func swipeLabel(_ text: String, symbol: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
            Text(text).font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(.white)
    }

    #if os(iOS)
    /// Left only: right is the story camera's (`SideSwipe`). A short swipe leaves Delete and Archive showing; a long one archives.
    private func swipeGesture(_ c: Conversation) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .updating($swipingRow) { _, held, _ in held = true }
            .onChanged { value in
                let base: CGFloat = opened == c.id ? -Self.revealWidth : 0
                if swipe?.id != c.id {
                    guard !slide.dragging, slide.progress == nil else { return }
                    guard abs(value.translation.width) > abs(value.translation.height) * 1.4,
                          value.translation.width < 0 || opened == c.id else { return }
                    if opened != c.id { opened = nil }
                }
                let raw = min(0, base + value.translation.width)
                // Past the long-swipe point it follows less, and ticks once on crossing it.
                let dx = raw < -Self.fullSwipe ? -Self.fullSwipe + (raw + Self.fullSwipe) * 0.6 : raw
                if let before = swipe?.dx, (before < -Self.fullSwipe) != (dx < -Self.fullSwipe) { Haptics.tick() }
                swipe = RowSwipe(id: c.id, dx: dx)
            }
            .onEnded { value in
                guard let current = swipe, current.id == c.id else { return }
                swipeEnded = Date()
                let base: CGFloat = opened == c.id ? -Self.revealWidth : 0
                let flung = base + value.predictedEndTranslation.width
                withAnimation(.snappy(duration: 0.3)) {
                    if current.dx < -Self.fullSwipe {
                        opened = nil
                        model.setArchived([c.id], !c.archived)
                    } else if current.dx < -Self.revealWidth / 2 || flung < -Self.revealWidth {
                        opened = c.id
                    } else {
                        opened = nil
                    }
                    swipe = nil
                }
            }
    }
    #endif

    // MARK: Archived

    private var rowAvatar: CGFloat { 56 }

    /// At the top of the chats: the archived ones, folded into one row.
    private func archivedRow(_ archived: [Conversation]) -> some View {
        let unread = archived.filter { !$0.muted }.reduce(0) { $0 + $1.unread }
        let muted = archived.filter(\.muted).reduce(0) { $0 + $1.unread }
        return Button {
            withAnimation(.snappy(duration: 0.3)) { showingArchive = true; picked = []; opened = nil }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "archivebox.fill")
                    .font(.system(size: rowAvatar * 0.36))
                    .foregroundStyle(Ink.dim)
                    .frame(width: rowAvatar, height: rowAvatar)
                    .background(Ink.raised, in: .circle)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Archived").font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Ink.text)
                    Text(archived.prefix(5).map(\.title).joined(separator: ", "))
                        .font(.system(size: 15)).foregroundStyle(Ink.dim).lineLimit(1)
                }
                Spacer(minLength: 4)
                if unread + muted > 0 {
                    Text("\(unread + muted)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Ink.onAccent.opacity(0.85))
                        .padding(.horizontal, 7).frame(minWidth: 21, minHeight: 21)
                        .background(unread > 0 ? theme.accent : Ink.faint, in: .capsule)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Archived, \(archived.count) chats")
        .transition(.opacity)
    }

    /// At the top of the chats: chats from people not in your contacts, folded into one row.
    private func requestsRow(_ requests: [Conversation]) -> some View {
        let unread = requests.reduce(0) { $0 + $1.unread }
        return Button {
            withAnimation(.snappy(duration: 0.3)) { showingRequests = true; showingArchive = false; picked = []; opened = nil }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "tray.fill")
                    .font(.system(size: rowAvatar * 0.36))
                    .foregroundStyle(Ink.dim)
                    .frame(width: rowAvatar, height: rowAvatar)
                    .background(Ink.raised, in: .circle)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Message requests").font(.system(size: 16.5, weight: .semibold)).foregroundStyle(Ink.text)
                    Text(requests.prefix(5).map(\.title).joined(separator: ", "))
                        .font(.system(size: 15)).foregroundStyle(Ink.dim).lineLimit(1)
                }
                Spacer(minLength: 4)
                if unread > 0 {
                    Text("\(unread)")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Ink.onAccent.opacity(0.85))
                        .padding(.horizontal, 7).frame(minWidth: 21, minHeight: 21)
                        .background(theme.accent, in: .capsule)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Message requests, \(requests.count) chats")
        .transition(.opacity)
    }

    /// Over the message requests: the way back, and what they are.
    private func requestsHeader(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.snappy(duration: 0.3)) { showingRequests = false; picked = []; opened = nil }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                    Text("Message requests").font(.system(size: 15, weight: .semibold))
                    Text("\(count)").font(.system(size: 13)).foregroundStyle(Ink.faint)
                    Spacer()
                }
                .foregroundStyle(Ink.text)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(picking ? nil : .cancelAction)
            .accessibilityLabel("Back to chats")
            Text("From people not in your contacts. They don't see that you've read them until you reply.")
                .font(.system(size: 11.5)).foregroundStyle(Ink.faint)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }

    /// Over the archived chats: the way back, and what keeps a chat here.
    private func archiveHeader(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.snappy(duration: 0.3)) { showingArchive = false; picked = []; opened = nil }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
                    Text("Archived").font(.system(size: 15, weight: .semibold))
                    Text("\(count)").font(.system(size: 13)).foregroundStyle(Ink.faint)
                    Spacer()
                }
                .foregroundStyle(Ink.text)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(picking ? nil : .cancelAction)
            .accessibilityLabel("Back to chats")
            Text("A new message brings a chat back, unless it's muted.")
                .font(.system(size: 11.5)).foregroundStyle(Ink.faint)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
    }
}

/// Where each chat row is in the list (`ChatList.rowFrames`).
private final class RowFrames {
    var frames: [Conversation.ID: CGRect] = [:]
}

/// Like Telegram: the search bar and stories never stop half shown. A scroll that would end part way through them
/// carries on to show them in full or hide them completely, whichever way it was going; past them, the chats
/// scroll freely.
private struct StoriesSnap: ScrollTargetBehavior {
    var height: CGFloat

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        let y = target.rect.minY
        guard height > 0, y > 0, y < height else { return }
        let hide: Bool
        if context.velocity.dy > 0.1 { hide = true }
        else if context.velocity.dy < -0.1 { hide = false }
        else { hide = y > height / 2 }
        target.rect.origin.y = hide ? height : 0
    }
}

private struct FilterChips: View {
    @Environment(\.theme) private var theme
    @Binding var filter: ConversationKind?

    var body: some View {
        HStack(spacing: 4) {
            chip(nil, label: "All")
            chip(.direct, label: "Direct")
            chip(.group, label: "Groups")
            chip(.channel, label: "Channels")
            Spacer(minLength: 0)
        }
    }

    private func chip(_ kind: ConversationKind?, label: String) -> some View {
        let on = filter == kind
        return Button { withAnimation(.snappy(duration: 0.25)) { filter = kind } } label: {
            Text(label)
                .font(.system(size: 12, weight: on ? .semibold : .medium))
                .foregroundStyle(on ? theme.accent : Ink.dim)
                .padding(.horizontal, 9).frame(height: 24)
                .background(on ? theme.wash : .clear, in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }
}

struct ChatRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var conversation: Conversation
    var selected: Bool
    /// Opens their story when the picture is tapped and they have one.
    var openStory: (StoryReel) -> Void = { _ in }
    /// While chats are being picked: whether this one is. Nil while nothing is.
    var picked: Bool? = nil
    /// Holding the picture starts picking, and sliding up or down picks the rows passed over (`ChatList`). Nil where
    /// rows can't be picked.
    var hold: PickHold? = nil
    /// The long-press menu, kept off the picture, where holding picks instead.
    var menu: AnyView? = nil
    /// On the phone, holding the row shows the chat's last messages with its actions instead of the menu.
    var peek: (() -> Void)? = nil
    @State private var hover = false
    /// Rows are roomy, like Telegram's and WhatsApp's.
    private var avatarSize: CGFloat { 56 }
    private var titleSize: CGFloat { 16.5 }
    private var lineSize: CGFloat { 15 }
    private var stampSize: CGFloat { 12.5 }

    /// Their live stories, when this is a one-to-one chat with someone who has posted.
    private var stories: [Story] {
        guard conversation.kind == .direct, let fp = conversation.members.first else { return [] }
        return model.friendStories.first { $0.author == fp }?.stories ?? []
    }

    /// What the row says, for VoiceOver: who it is, the warning when they aren't who they seem, what's unread, the last
    /// message and when it came.
    static func spoken(_ c: Conversation, model: AppModel) -> String {
        var parts = [c.title]
        if let real = model.lookalike(in: c) { parts.append("Not your contact \(real)") }
        if c.unread > 0 { parts.append("\(c.unread) unread") }
        if let last = c.messages.last {
            let words = model.foldedAsBlocked(last, in: c) ? "Message from someone you blocked" : AppModel.snippet(of: last)
            parts.append(last.isMine ? "You: \(words)" : words)
        } else {
            parts.append("No messages yet")
        }
        parts.append(c.lastActivity.chatStamp)
        if c.pinned { parts.append("Pinned") }
        if c.muted { parts.append("Muted") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let c = conversation
        let stories = stories
        HStack(spacing: 12) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Avatar(image: c.avatar ?? (c.kind == .direct ? model.contact(c.members.first ?? "")?.avatar : nil),
                           seed: c.kind == .direct ? (c.members.first ?? c.id.uuidString) : c.id.uuidString,
                           size: avatarSize, symbol: c.kind == .direct ? nil : c.kind.symbol, showsStory: false)
                        .overlay {
                            if c.kind == .direct, let fp = c.members.first {
                                Circle().strokeBorder(model.signature(fp).opacity(0.8), lineWidth: 1.5).padding(-2.5)
                            }
                        }
                        .overlay {
                            if !stories.isEmpty {
                                let fresh = stories.contains { !$0.seen }
                                Circle().strokeBorder(fresh ? theme.accent : Ink.faint, lineWidth: 2.5).padding(-5)
                                    .shadow(color: theme.accent.opacity(fresh ? 0.85 : 0), radius: fresh ? 5 : 0)
                            }
                        }
                        .opacity(picked == true ? 0 : 1)
                        .overlay {
                            // Picking: an empty ring around the ones not picked yet.
                            if picked == false { Circle().strokeBorder(theme.accent.opacity(0.55), lineWidth: 2).padding(-5) }
                        }
                    // The picture turns over to a tick when the chat is picked.
                    Circle().fill(theme.accent)
                        .overlay {
                            Image(systemName: "checkmark").font(.system(size: avatarSize * 0.38, weight: .bold)).foregroundStyle(Ink.onAccent)
                        }
                        .frame(width: avatarSize, height: avatarSize)
                        .rotation3DEffect(.degrees(180), axis: (x: 0, y: 1, z: 0))
                        .opacity(picked == true ? 1 : 0)
                }
                .rotation3DEffect(.degrees(picked == true ? 180 : 0), axis: (x: 0, y: 1, z: 0), perspective: 0.4)
                .animation(.spring(duration: 0.4, bounce: 0.3), value: picked)
                .contentShape(Circle())
                .gesture(pickGesture.exclusively(before: TapGesture().onEnded {
                    if picked != nil, let hold { hold.tapped(); return }
                    guard !stories.isEmpty else { return }
                    Haptics.tick()
                    openStory(StoryReel(stories: stories, start: stories.firstIndex { !$0.seen } ?? 0))
                }), including: hold == nil && stories.isEmpty && picked == nil ? .none : .all)
                .accessibilityAddTraits(stories.isEmpty && picked == nil ? [] : .isButton)
                .accessibilityValue(picked == true ? "Selected" : "")
                if let burner = model.burner(c.persona) {
                    Image(systemName: "flame.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(Burn.gradient, in: .circle)
                        .overlay(Circle().strokeBorder(Ink.base, lineWidth: 2))
                        .offset(x: 3, y: 3)
                        .help("Burns \(burner.burnsAt!.formatted(.relative(presentation: .named)))")
                } else if c.kind != .direct {
                    SymbolBadge(symbol: c.kind.symbol, size: 20).offset(x: 3, y: 3)
                } else if let fp = c.members.first, model.isOnline(fp) {
                    OnlineDot(size: 14).offset(x: 2, y: 2)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(c.title)
                        .font(.system(size: titleSize, weight: .semibold))
                        .foregroundStyle(Ink.text)
                        .lineLimit(1)
                    // Someone not in your contacts using a contact's name: said plainly, so they can't pass as them.
                    if let real = model.lookalike(in: c) {
                        Text("Not your contact \(real)")
                            .font(.system(size: stampSize - 1.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.red, in: .capsule)
                            .lineLimit(1)
                    }
                    if stories.contains(where: { !$0.seen }) {
                        Text("New story")
                            .font(.system(size: stampSize - 1.5, weight: .semibold))
                            .foregroundStyle(Ink.onAccent.opacity(0.9))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(theme.accent, in: .capsule)
                    }
                    if c.muted { Image(systemName: "bell.slash.fill").font(.system(size: 10)).foregroundStyle(Ink.faint) }
                    Spacer(minLength: 4)
                    // Like Telegram: your own last message's ticks sit beside the time, top right.
                    if let last = c.messages.last, last.isMine {
                        StatusTicks(status: last.shownStatus).foregroundStyle(Ink.faint)
                    }
                    Text(c.lastActivity.chatStamp)
                        .font(.system(size: stampSize))
                        .foregroundStyle(Ink.faint)
                }
                HStack(spacing: 6) {
                    if let last = c.messages.last, model.foldedAsBlocked(last, in: c) {
                        Text("Message from someone you blocked")
                            .font(.system(size: lineSize))
                            .foregroundStyle(Ink.faint)
                            .lineLimit(1)
                    } else if let last = c.messages.last {
                        if last.isVideo || last.image != nil || last.imageFile != nil { Image(systemName: last.isVideo ? "video" : "photo").font(.system(size: lineSize - 2)).foregroundStyle(Ink.dim) }
                        if last.voice != nil { Image(systemName: "waveform").font(.system(size: lineSize - 2)).foregroundStyle(Ink.dim) }
                        if last.hasTimer || c.disappearAfter != nil {
                            Image(systemName: "timer").font(.system(size: 10)).foregroundStyle(Ink.faint)
                        }
                        Text(AppModel.snippet(of: last))
                            .font(.system(size: lineSize))
                            .foregroundStyle(Ink.dim)
                            .lineLimit(1)
                    } else {
                        Text("No messages yet").font(.system(size: lineSize)).foregroundStyle(Ink.faint)
                    }
                    Spacer(minLength: 4)
                    if c.pinned { Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(Ink.faint) }
                    if c.unread > 0 {
                        Text("\(c.unread)")
                            .font(.system(size: stampSize, weight: .semibold))
                            .foregroundStyle(Ink.onAccent.opacity(0.85))
                            .padding(.horizontal, 7).frame(minWidth: 21, minHeight: 21)
                            .background(c.muted ? Ink.faint : theme.accent, in: .capsule)
                    }
                }
            }
            .contentShape(Rectangle())
            .modifier(PhoneRowMenu(menu: menu, peek: peek, conversation: c))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 11)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(selected ? Ink.raised : (hover ? Ink.surface : .clear))
        }
        .contentShape(Rectangle())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
    }

    /// Hold the picture, then slide: the hold starts picking, the slide reports where the finger is in the list.
    private var pickGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.3)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("chatlist")))
            .onChanged { value in
                guard let hold, case .second(true, let drag) = value else { return }
                if let drag { hold.moved(drag.location) } else { hold.began() }
            }
            .onEnded { _ in hold?.ended() }
    }
}

/// What a chat row's picture does while picking chats (`ChatRow.hold`).
struct PickHold {
    var began: () -> Void
    var moved: (CGPoint) -> Void
    var ended: () -> Void
    var tapped: () -> Void
}

/// Holding a chat: on the phone its last messages show with its actions (`ChatPeek`); elsewhere the system menu opens.
private struct PhoneRowMenu: ViewModifier {
    var menu: AnyView?
    var peek: (() -> Void)?
    var conversation: Conversation
    func body(content: Content) -> some View {
        if let peek {
            content.simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in peek() })
        } else if let menu {
            content.contextMenu { menu }
        } else {
            content
        }
    }
}

/// Switch between your main identity and personas, or make a new one.
private struct PersonaSwitcher: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var done: () -> Void
    @State private var adding = false
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row(nil)
            ForEach(model.personas) { p in row(p.id) }
            Divider().overlay(Ink.line).padding(.vertical, 4)
            if adding {
                HStack(spacing: 8) {
                    TextField("", text: $name, prompt: Text("Persona name").foregroundStyle(Ink.faint))
                        .autocorrectionDisabled()
                        .textFieldStyle(PulseFieldStyle())
                        .onSubmit(create)
                    Button(action: create) { Image(systemName: "checkmark") }
                        .buttonStyle(GlowButtonStyle(size: 36))
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityLabel("Create persona")
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            } else if model.canAddPersona {
                Button { withAnimation(.snappy) { adding = true } } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "plus").frame(width: 34, height: 34).background(Ink.raised, in: .circle)
                        Text("New persona").font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(Ink.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                Text("Up to \(AppModel.personaLimit) personas besides your main. Burn one to make another.")
                    .font(.system(size: 11)).foregroundStyle(Ink.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Ink.surface)
        .preferredColorScheme(Ink.scheme)
    }

    private func row(_ id: UUID?) -> some View {
        let profile = model.profile(for: id)
        let active = model.activePersona == id
        let unread = model.data.conversations.filter { $0.persona == id && !$0.muted }.reduce(0) { $0 + $1.unread }
        return Button {
            model.switchPersona(id)
            done()
        } label: {
            HStack(spacing: 10) {
                Avatar(image: profile.avatar, seed: model.me(id)?.fingerprint ?? "", size: 34)
                    .overlay(Circle().strokeBorder(Signature.color(profile.color, seed: model.me(id)?.fingerprint ?? ""),
                                                   lineWidth: active ? 2 : 0).padding(-3))
                VStack(alignment: .leading, spacing: 1) {
                    Text(profile.displayName).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text)
                    if id == nil { Text("Main").font(.system(size: 10, weight: .medium)).foregroundStyle(Ink.faint) }
                }
                Spacer()
                if unread > 0 {
                    Text("\(unread)").font(.system(size: 10, weight: .bold)).foregroundStyle(Ink.onAccent)
                        .padding(.horizontal, 6).frame(height: 17).background(theme.gradient, in: .capsule)
                }
                if active { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(theme.gradient) }
            }
            .padding(6)
            .background(active ? Ink.raised.opacity(0.8) : .clear, in: .rect(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func create() {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let persona = model.createPersona(name: trimmed) else { return }
        model.switchPersona(persona.id)
        done()
    }
}

/// How far the chat list is pulled down past its top. Read only by the ring, so a pull redraws the ring and not the list.
@Observable private final class PullState {
    /// Pulled this far, letting go checks for new messages.
    static let enough: CGFloat = 76
    var distance: CGFloat = 0
    /// A finger is on the list.
    @ObservationIgnored var held = false
}

/// The ring that fills in the gap as the chat list is pulled down, and closes when it's far enough to let go.
private struct PullRing: View {
    @Environment(\.theme) private var theme
    var state: PullState
    var hidden: Bool

    var body: some View {
        let pull = state.distance
        if pull > 6, !hidden {
            let share = min(pull / PullState.enough, 1)
            ZStack {
                Circle().stroke(Ink.line, lineWidth: 2.5)
                Circle().trim(from: 0, to: share)
                    .stroke(share >= 1 ? theme.accent : Ink.dim, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "arrow.down").font(.system(size: 10, weight: .bold))
                    .foregroundStyle(share >= 1 ? theme.accent : Ink.dim)
                    .rotationEffect(.degrees(share >= 1 ? 180 : 0))
                    .animation(.snappy(duration: 0.2), value: share >= 1)
            }
            .frame(width: 24, height: 24)
            .opacity(min(pull / 30, 1))
            .offset(y: max(pull / 2 - 12, 2))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// A rectangle that can change without redrawing anything that holds it.
private final class FrameBox {
    var rect = CGRect.null
}

/// A point that can change without redrawing anything that holds it.
private final class PointBox {
    var point = CGPoint.zero
}


/// A short animation over the app when you switch persona: the app dims and blurs, the new persona's picture rises into
/// the middle with a ring that opens round it and its name beneath, then it all lets go. Touches go through it.
private struct PersonaSwitchOverlay: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = false

    var body: some View {
        ZStack {
            if let flash = model.personaFlash, shown {
                Rectangle().fill(.ultraThinMaterial).overlay(Color.black.opacity(0.25))
                    .ignoresSafeArea()
                    .transition(.opacity)
                VStack(spacing: 14) {
                    ZStack {
                        Circle().strokeBorder(theme.accent.opacity(0.5), lineWidth: 2)
                            .frame(width: 128, height: 128)
                            .scaleEffect(shown ? 1.25 : 0.8).opacity(shown ? 0 : 1)
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.9), value: shown)
                        Avatar(image: flash.avatar, seed: flash.seed, size: 96, showsStory: false)
                            .overlay(Circle().strokeBorder(theme.accent, lineWidth: 3).padding(-5))
                            .shadow(color: theme.accent.opacity(0.6), radius: 24)
                    }
                    VStack(spacing: 2) {
                        Text(flash.name).font(.system(size: 20, weight: .semibold)).foregroundStyle(Ink.text)
                        Text(flash.isMain ? "Main account" : "Persona").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.dim)
                    }
                }
                .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Switched to \(flash.name)")
            }
        }
        .allowsHitTesting(false)
        .onChange(of: model.personaFlash) { _, flash in
            guard flash != nil else { return }
            Haptics.tick()
            withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.4, bounce: 0.3)) { shown = true }
        }
        .task(id: model.personaFlash?.id) {
            guard model.personaFlash != nil else { return }
            try? await Task.sleep(for: .seconds(1.0))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.3)) { shown = false }
            try? await Task.sleep(for: .seconds(0.35))
            if !Task.isCancelled { model.personaFlash = nil }
        }
    }
}
