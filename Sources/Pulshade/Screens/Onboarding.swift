import SwiftUI

struct WelcomeView: View {
    enum Route { case connection, privacy, home, create, restore }
    /// With no account on the device, it asks how to connect before it connects to anything, then how private to be.
    @State private var route: Route = Tor.needsChoice ? .connection : (PendingPrivacy.asked ? .home : .privacy)
    @State private var appeared = false

    var body: some View {
        ZStack {
            switch route {
            case .connection:
                ConnectionChoice { tor in
                    Tor.enabled = tor
                    go(PendingPrivacy.asked ? .home : .privacy)
                }
                .transition(.opacity)
            case .privacy:
                PrivacyChoice(back: Tor.needsChoice ? { go(.connection) } : nil) { go(.home) }
                    .transition(.opacity)
            case .home: home.transition(.opacity)
            case .create: CreateFlow(back: { go(.home) }).transition(.push(from: .trailing))
            case .restore: RestoreFlow(back: { go(.home) }).transition(.push(from: .trailing))
            }
        }
        .onAppear { withAnimation(.smooth(duration: 1.0).delay(0.1)) { appeared = true } }
    }

    private var home: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 40)
            VStack(spacing: 22) {
                PulseMark(size: 92, animated: true)
                Wordmark(size: 20)
            }
            Spacer(minLength: 40)
            actions
        }
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 14)
        .onboardingColumn()
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button { go(.restore) } label: { Label("Log in with recovery code", systemImage: "key.horizontal") }
                .buttonStyle(PrimaryButtonStyle())
            Button("Create account") { go(.create) }
                .buttonStyle(SecondaryButtonStyle())
        }
        .padding(.bottom, 8)
    }

    private func go(_ r: Route) { withAnimation(.smooth(duration: 0.45)) { route = r } }
}

/// The first thing a fresh install asks, before it connects to anything: through Tor, or straight to the server. Fast is
/// chosen already and recommended; Tor is one tap away for anyone who wants the server never to see their IP address. What each gives and gives up is listed under the choice, and
/// Continue waits until the person ticks that they understand it (a new choice needs a new tick).
struct ConnectionChoice: View {
    var chosen: (_ tor: Bool) -> Void
    @State private var tor = false
    @State private var agreed = false

    var body: some View {
        OnboardingPage(title: "How should PULSHADE connect?",
                       subtitle: "Fast is set for you and suits most people. Choose Tor if the server should never see your IP address. You can change it later in Settings.", back: nil) {
            VStack(spacing: 14) {
                option(symbol: "bolt.fill", title: "Fast (recommended)",
                       detail: "Quick, and friends see their messages as delivered straight away. The server sees your IP address and roughly where you are.", tor: false)
                option(symbol: "lock.shield.fill", title: "Most private, through Tor",
                       detail: "The server never sees your IP address. Slower, and friends see their messages as delivered only once you open the app.", tor: true)
                ConnectionTradeOffs(tor: tor)
                AgreeBox(text: tor ? "I understand Tor's trade-offs" : "I understand what Fast gives away", agreed: $agreed)
            }
        } actions: {
            Button("Continue") { chosen(tor) }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!agreed)
        }
    }

    private func option(symbol: String, title: String, detail: String, tor value: Bool) -> some View {
        let selected = tor == value
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                if tor != value { agreed = false }
                tor = value
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Label(title, systemImage: symbol)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Ink.text)
                    Spacer(minLength: 8)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Ink.text : Ink.dim)
                }
                Text(branded: detail)
                    .font(.system(size: 14))
                    .foregroundStyle(Ink.dim)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.raised, in: .rect(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(selected ? Ink.text : Ink.line, lineWidth: selected ? 2 : 1))
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// What a connection gives and gives up, said the same way at the start and in Settings.
enum ConnectionTerms {
    static func gains(tor: Bool) -> [String] {
        tor ? ["The server never sees your IP address or roughly where you are, and can't tie your personas together by it.",
               "Your internet provider sees Tor, not PULSHADE."]
            : ["Messages, photos and videos send and arrive quicker.",
               "Messages sent to you show as delivered even while your phone is locked.",
               "Link previews, if you turn them on."]
    }

    static func costs(tor: Bool) -> [String] {
        tor ? ["Friends see their messages to you as sent, not delivered, until you open PULSHADE. Notifications are not affected.",
               "Slower: messages can arrive late, and some networks block Tor (Bridges in Settings can help).",
               "No link previews."]
            : ["The server sees your IP address and roughly where you are, and can tie your personas together by it.",
               "Your internet provider sees you use PULSHADE.",
               "A VPN hides both, but the VPN company sees them instead."]
    }

    static let either = "Either way, messages are end-to-end encrypted and the people you talk to never see your address."
}

/// The trade-offs of one connection: what you get, what you give up, and what holds either way.
struct ConnectionTradeOffs: View {
    var tor: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            section(tor ? "With Tor you get" : "With Fast you get", ConnectionTerms.gains(tor: tor), symbol: "plus.circle.fill", tint: .green)
            section("You give up", ConnectionTerms.costs(tor: tor), symbol: "minus.circle.fill", tint: .orange)
            Text(branded: ConnectionTerms.either)
                .font(.system(size: 13)).foregroundStyle(Ink.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Ink.raised, in: .rect(cornerRadius: 14))
        .animation(.snappy(duration: 0.2), value: tor)
    }

    private func section(_ title: String, _ lines: [String], symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.dim)
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(tint)
                    Text(branded: line)
                        .font(.system(size: 14)).foregroundStyle(Ink.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// A tick box the person must tick before going on.
struct AgreeBox: View {
    var text: String
    @Binding var agreed: Bool

    var body: some View {
        Button { withAnimation(.snappy(duration: 0.15)) { agreed.toggle() } } label: {
            HStack(spacing: 10) {
                Image(systemName: agreed ? "checkmark.square.fill" : "square")
                    .font(.system(size: 20))
                    .foregroundStyle(agreed ? Ink.text : Ink.dim)
                Text(text).font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.text)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text)
        .accessibilityAddTraits(agreed ? [.isButton, .isSelected] : .isButton)
    }
}

/// Switching between Tor and Fast in Settings: the same trade-offs as at the start, a tick, then the switch.
struct ConnectionChangeSheet: View {
    @Environment(\.dismiss) private var dismiss
    /// True when switching Tor on.
    var toTor: Bool
    /// Leaving Tor: since when only Tor reached the server, said before it can't be taken back.
    var torHistory: String?
    var confirm: () -> Void
    @State private var agreed = false

    var body: some View {
        SheetBody(width: 440) {
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(symbol: toTor ? "lock.shield.fill" : "bolt.fill", title: toTor ? "Connect over Tor?" : "Switch to Fast?")
                ConnectionTradeOffs(tor: toTor)
                if !toTor, let torHistory {
                    Text(branded: torHistory)
                        .font(.system(size: 14)).foregroundStyle(Ink.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                AgreeBox(text: toTor ? "I understand Tor's trade-offs" : "I understand what Fast gives away", agreed: $agreed)
                Button(toTor ? "Connect over Tor" : "Switch to Fast") {
                    confirm()
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!agreed)
                Button(toTor ? "Not now" : "Keep Tor on") { dismiss() }
                    .buttonStyle(SecondaryButtonStyle())
            }
        }
        .presentationDetents([.large])
    }
}

/// The shared frame of every sign-in screen: a back button, a title, one line of explanation,
/// the content, and the actions pinned to the bottom.
struct OnboardingPage<Content: View, Actions: View>: View {
    var title: String
    var subtitle: String
    var step: (current: Int, count: Int)? = nil
    var back: (() -> Void)?
    @ViewBuilder var content: Content
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let step { StepDots(count: step.count, current: step.current) }
                HStack {
                    if let back {
                        Button(action: back) { Image(systemName: "chevron.left") }
                            .buttonStyle(IconButtonStyle(size: 36))
                            .accessibilityLabel("Back")
                    }
                    Spacer()
                }
            }
            .frame(height: 44)
            ScrollView {
                VStack(spacing: 28) {
                    VStack(spacing: 8) {
                        Text(title)
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(Ink.text)
                            .multilineTextAlignment(.center)
                        Text(branded: subtitle)
                            .font(.system(size: 15))
                            .foregroundStyle(Ink.dim)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    content
                }
                .padding(.top, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            VStack(spacing: 12) { actions }
                .padding(.top, 12)
        }
        .onboardingColumn()
    }
}

extension View {
    /// A narrow centred column, the full height of the screen.
    func onboardingColumn() -> some View {
        padding(.horizontal, 24)
            .padding(.vertical, 8)
            .frame(maxWidth: 420, maxHeight: .infinity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The label for a primary button, or a spinner while it works.
struct WorkingLabel: View {
    var title: String
    var working: Bool
    var body: some View {
        if working { ProgressView().controlSize(.small).tint(Ink.onAccent) } else { Text(title) }
    }
}

// MARK: - Create

struct CreateFlow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var back: () -> Void

    enum Step: Int { case profile, passcode }
    @State private var step: Step = .profile
    @State private var identity = Identity.generate()
    @State private var profile = Profile()
    @State private var style = LockStyle.passcode
    @State private var passcode = ""
    @State private var confirm = ""
    @State private var problem: String?
    @State private var working = false
    @State private var shake = 0

    var body: some View {
        ZStack {
            switch step {
            case .profile: profileStep.transition(.asymmetric(insertion: .push(from: .trailing), removal: .push(from: .leading)))
            case .passcode: passcodeStep.transition(.asymmetric(insertion: .push(from: .trailing), removal: .push(from: .leading)))
            }
        }
    }

    private var profileStep: some View {
        OnboardingPage(title: "Set up your profile", subtitle: "Only people you chat with see this. Both are optional.",
                       step: (0, 2), back: stepBack) {
            VStack(spacing: 22) {
                AvatarPicker(image: $profile.avatar, seed: identity.fingerprint, size: 112)
                TextField("", text: $profile.name, prompt: Text("Name").foregroundStyle(Ink.faint))
                    .autocorrectionDisabled()
                    .textFieldStyle(LargeFieldStyle())
                    .onSubmit(next)
            }
        } actions: {
            Button("Continue", action: next).buttonStyle(PrimaryButtonStyle())
        }
    }

    private var passcodeStep: some View {
        OnboardingPage(title: "Choose a \(style.noun)",
                       subtitle: style.isPIN
                           ? "It locks and encrypts PULSHADE on this device. A passcode is stronger than a PIN."
                           : "It locks and encrypts PULSHADE on this device. Use at least 6 characters.",
                       step: (1, 2), back: stepBack) {
            VStack(spacing: 12) {
                LockStylePicker(style: $style, options: LockStyle.forNewSecret).padding(.bottom, 4)
                if let length = style.length {
                    PinSetup(length: length, passcode: $passcode, confirm: $confirm, onDone: next).padding(.top, 8)
                } else {
                    PasscodeField(placeholder: "Passcode", text: $passcode, onSubmit: next)
                    PasscodeField(placeholder: "Confirm passcode", text: $confirm, onSubmit: next)
                        .modifier(Shake(trigger: shake))
                    StrengthBar(passcode: passcode).padding(.top, 4)
                }
                if let advice = LockStyle.guidance(for: passcode, style: style) {
                    Text(advice).font(.system(size: 12)).foregroundStyle(Ink.faint).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let problem {
                    ProblemText(problem)
                }
            }
        } actions: {
            // A PIN moves on by itself once it has been entered twice.
            if !style.isPIN {
                Button(action: next) { WorkingLabel(title: "Continue", working: working) }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(working)
            } else if working {
                ProgressView()
            }
        }
        .onChange(of: style) { _, _ in passcode = ""; confirm = ""; problem = nil }
    }

    private func next() {
        switch step {
        case .profile: advance(to: .passcode)
        case .passcode:
            guard style.accepts(passcode), passcode == confirm else {
                problem = style.accepts(passcode) ? "The \(style.noun)s don't match" : style.problem(for: passcode)
                withAnimation(.default) { shake += 1 }
                return
            }
            problem = nil
            // The recovery code is shown afterwards, from the chats list (`RecoveryReminder`), not here.
            guard !working else { return }
            finish()
        }
    }

    private func finish() {
        working = true
        Task {
            model.lockStyle = style
            do {
                try await model.create(identity: identity, profile: profile, passcode: passcode)
            } catch {
                withAnimation(.snappy) { problem = "Couldn't set up the account on this device. Check there's free space and try again." }
            }
            working = false
        }
    }

    private func stepBack() {
        switch step {
        case .profile: back()
        case .passcode: advance(to: .profile)
        }
    }

    private func advance(to s: Step) { withAnimation(.smooth(duration: 0.4)) { step = s } }
}

// MARK: - Restore

struct RestoreFlow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    var back: () -> Void

    @State private var code = ""
    @State private var style = LockStyle.passcode
    @State private var passcode = ""
    @State private var pinConfirm = ""
    @State private var shake = 0
    @State private var working = false
    /// More than one public profile was found: which to keep.
    @State private var choices: [DirectoryProfile] = []
    @State private var chosen: String?
    @State private var problem: String?
    /// Asking the relay for the account, so it can be cancelled.
    @State private var lookup: Task<Void, Never>?
    @State private var startedAt = Date()
    /// The backup the relay gave, waiting for a yes once its date has been shown.
    @State private var found: AppData?

    /// How long to wait for the relay before saying so. Over Tor, a relay that has just moved networks can take a
    /// few minutes to be reachable again; better to say that than to spin.
    private static let patience: Duration = .seconds(75)

    private var seed: Data? { Identity.seed(fromRecoveryCode: code) }

    var body: some View {
        ZStack {
            if choices.isEmpty {
                entry.transition(.opacity)
            } else {
                chooser.transition(.push(from: .trailing))
            }
        }
        .animation(.smooth(duration: 0.35), value: choices.isEmpty)
        .alert("Restore this backup?", isPresented: Binding(get: { found != nil }, set: { if !$0 { found = nil } })) {
            Button("Restore") {
                let backup = found
                found = nil
                if let backup { finish(keeping: nil, backup: backup) }
            }
            Button("Cancel", role: .cancel) {
                found = nil
                working = false
            }
        } message: {
            Text(Self.backupDate(found?.backupStamp?.madeAt))
        }
    }

    /// What the restore screen says about a backup's age, so a copy older than expected is noticed before it is used.
    static func backupDate(_ date: Date?) -> String {
        guard let date else { return "This backup was saved by an older version of Pulshade, so it doesn't say when it was made." }
        return "Backup from \(date.formatted(date: .abbreviated, time: .shortened)). If you expected a newer one, cancel and try again later."
    }

    private var entry: some View {
        OnboardingPage(title: "Restore your account",
                       subtitle: "Enter your recovery code, then choose a new PIN or passcode for this device.",
                       // Going back stops the search, or it could still log in to the account that was backed away from.
                       back: { cancelLookUp(); back() }) {
            VStack(spacing: 12) {
                ZStack(alignment: .topTrailing) {
                    TextField("", text: $code, prompt: Text("Recovery code").foregroundStyle(Ink.faint), axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: 15, design: .monospaced))
                        .foregroundStyle(Ink.text)
                        #if os(iOS)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        #endif
                        .lineLimit(3...5)
                        .padding(14)
                        .padding(.trailing, 24)
                        .background(Ink.raised, in: .rect(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(seed == nil ? Ink.line : theme.accent.opacity(0.6)))
                    Image(systemName: seed == nil ? "circle.dashed" : "checkmark.circle.fill")
                        .foregroundStyle(seed == nil ? AnyShapeStyle(Ink.faint) : AnyShapeStyle(theme.accent))
                        .contentTransition(.symbolEffect(.replace))
                        .padding(14)
                }
                .modifier(Shake(trigger: shake))
                LockStylePicker(style: $style, options: LockStyle.forNewSecret)
                    .onChange(of: style) { _, _ in passcode = ""; pinConfirm = "" }
                if let length = style.length {
                    PinSetup(length: length, passcode: $passcode, confirm: $pinConfirm, onDone: lookUp)
                } else {
                    PasscodeField(placeholder: "New passcode", text: $passcode, onSubmit: lookUp)
                }
                if working && choices.isEmpty {
                    LookUpProgress(relay: model.data.relay, since: startedAt)
                }
                if let problem {
                    ProblemText(problem)
                        .multilineTextAlignment(.center)
                }
                Text("Your profile, usernames, contacts and groups come back. Chats don't.")
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.faint)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
        } actions: {
            if working && lookup != nil {
                Button("Cancel", action: cancelLookUp)
                    .buttonStyle(SecondaryButtonStyle())
            } else {
                Button(action: lookUp) { WorkingLabel(title: "Restore", working: working) }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(working || seed == nil || !style.accepts(passcode))
            }
        }
    }

    private var chooser: some View {
        OnboardingPage(title: "Choose your profile",
                       subtitle: "This account has more than one username. Keep one; the others are released.",
                       back: { choices = []; working = false }) {
            VStack(spacing: 10) {
                ForEach(choices, id: \.handle) { profile in
                    Button { withAnimation(.snappy) { chosen = profile.handle } } label: {
                        HStack(spacing: 12) {
                            Avatar(image: profile.avatar, seed: profile.fingerprint, size: 44, showsStory: false)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name.isEmpty ? "Anonymous" : profile.name)
                                    .font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.text)
                                Text("@\(profile.handle)").font(.system(size: 13)).foregroundStyle(theme.accent)
                            }
                            Spacer()
                            Image(systemName: chosen == profile.handle ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 20))
                                .foregroundStyle(chosen == profile.handle ? AnyShapeStyle(theme.accent) : AnyShapeStyle(Ink.faint))
                        }
                        .padding(12)
                        .background(Ink.raised, in: .rect(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(chosen == profile.handle ? theme.accent.opacity(0.6) : Ink.line))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                if let problem { ProblemText(problem).multilineTextAlignment(.center) }
            }
        } actions: {
            Button { problem = nil; finish(keeping: choices.first { $0.handle == chosen }) } label: {
                WorkingLabel(title: "Continue", working: working)
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(working || chosen == nil)
        }
    }

    /// Looks for what a log out left behind first. Without it, the account's public profiles are the next best thing.
    private func lookUp() {
        guard let seed, style.accepts(passcode), let identity = try? Identity(seed: seed) else {
            withAnimation(.default) { shake += 1 }
            return
        }
        working = true
        problem = nil
        startedAt = Date()
        let task = Task {
            let timer = Task {
                try? await Task.sleep(for: Self.patience)
                guard !Task.isCancelled, lookup != nil else { return }
                lookup?.cancel()
                lookup = nil
                working = false
                withAnimation(.snappy) {
                    problem = "That took too long. Check your internet and try again."
                }
            }
            defer { timer.cancel() }
            let result = await model.backup(of: identity)
            // Cancelled, or out of time: nothing more happens, and nothing is restored.
            guard !Task.isCancelled else { return }
            switch result {
            case let .found(backup):
                // Its date is shown first, and nothing is restored without a yes.
                lookup = nil
                found = backup
                return
            case let .older(date):
                // The relay handed back a copy older than one this device already had: never restored.
                lookup = nil
                working = false
                withAnimation(.snappy) {
                    problem = "The backup that came back" + (date.map { " (from \($0.formatted(date: .abbreviated, time: .shortened)))" } ?? "")
                        + " is older than the one this iPhone last saved, so it wasn't used. Try again in a few minutes."
                }
                return
            case .unreachable:
                // Restoring without it would start the account over, so it waits until the relay answers.
                lookup = nil
                working = false
                withAnimation(.snappy) { problem = "Can't connect right now. Check your internet and try again." }
                return
            case .unreadable:
                // Carrying on would start the account over, and the next backup would replace this one.
                lookup = nil
                working = false
                withAnimation(.snappy) { problem = "A backup is saved for this code, but this version of Pulshade can't open it. Update Pulshade and try again." }
                return
            case .none:
                break
            }
            let found = await model.publicProfiles(of: identity)
            guard !Task.isCancelled else { return }
            lookup = nil
            if found.count > 1 {
                chosen = found.first?.handle
                working = false
                choices = found
            } else {
                finish(keeping: found.first)
            }
        }
        lookup = task
    }

    private func cancelLookUp() {
        lookup?.cancel()
        lookup = nil
        working = false
        problem = nil
    }

    private func finish(keeping profile: DirectoryProfile?, backup: AppData? = nil) {
        guard let seed else { return }
        working = true
        let others = choices
        Task {
            do {
                model.lockStyle = style
                try await model.restore(seed: seed, passcode: passcode, from: backup)
            } catch {
                working = false
                withAnimation(.snappy) { problem = "Couldn't set up the account on this device. Check there's free space and try again." }
                return
            }
            if let profile { await model.adoptRestoredProfile(profile, releasing: others) }
        }
    }
}

/// What restoring is waiting on: Tor connecting, then the relay answering.
private struct LookUpProgress: View {
    var relay: String
    var since: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let tor = URL(string: relay).map(Tor.uses) ?? false
            let progress = Tor.progress
            let waited = context.date.timeIntervalSince(since)
            VStack(spacing: 3) {
                Text(!tor ? "Finding your account…"
                     : progress < 0 ? "Tor couldn't start."
                     : progress < 100 ? "Connecting to Tor… \(progress)%"
                     : "Finding your account, over Tor…")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.dim)
                    .monospacedDigit()
                if waited > 15 {
                    Text("This can take up to a minute.").font(.system(size: 11)).foregroundStyle(Ink.faint)
                }
            }
            .multilineTextAlignment(.center)
        }
    }
}

// MARK: - Unlock

struct UnlockView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var passcode = ""
    /// A PIN pad first when that's what was chosen; "Use passcode instead" opens the full keyboard, which a
    /// decoy or panic passcode may need.
    @State private var usePasscode = false
    private var style: LockStyle { usePasscode ? .passcode : model.lockStyle }
    @State private var shake = 0
    @State private var working = false
    @State private var leaving = false
    @Environment(\.scenePhase) private var scenePhase
    /// Pulshade has been off the screen since Face ID was last asked for by itself. Only then is it asked for again:
    /// Face ID's own sheet makes the app inactive and active again, and one that was cancelled must not come straight back.
    @State private var wasAway = false
    /// The cover hides the keypad until it's swiped away. `drag` is how far a finger has pulled it: left to open, right to close.
    @State private var opened = false
    @State private var drag: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            // 0 is the cover, 1 the keypad. A finger moves it either way, so the page follows it both ways.
            let progress = opened ? 1 - min(max(drag / width, 0), 1) : min(max(-drag / width, 0), 1)
            ZStack {
                if progress > 0 {
                    pad.opacity(0.25 + 0.75 * progress)
                }
                LockWallpaper(onOpen: { open() })
                    .offset(x: -width * progress)
                    .allowsHitTesting(!opened)
            }
            .contentShape(.rect)
            // Swipe left to open the keypad, right to put the cover back. Only sideways drags count, so the
            // keypad's own buttons and the passcode field keep working.
            .simultaneousGesture(DragGesture(minimumDistance: 12)
                .onChanged { v in
                    guard abs(v.translation.width) > abs(v.translation.height) else { return }
                    drag = opened ? max(v.translation.width, 0) : min(v.translation.width, 0)
                }
                .onEnded { v in
                    let sideways = abs(v.translation.width) > abs(v.translation.height)
                    let thrown = v.predictedEndTranslation.width * 0.5
                    if opened {
                        let pulled = max(v.translation.width, thrown)
                        if sideways, pulled > width * 0.25 { close() } else { withAnimation(.snappy) { drag = 0 } }
                    } else {
                        let pushed = max(-v.translation.width, -thrown)
                        if sideways, pushed > width * 0.3 { open() } else { withAnimation(.snappy) { drag = 0 } }
                    }
                })
        }
        .task { model.warmUp() }
        // Locked on its way off the screen, this appears where Face ID can't be shown: it's asked for on coming back.
        .onAppear { if scenePhase == .background { wasAway = true } else if model.biometricsOn { unlockWithTouchID() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { wasAway = true }
            guard phase == .active, wasAway else { return }
            wasAway = false
            if model.biometricsOn, !leaving { unlockWithTouchID() }
        }
        .sheet(isPresented: $leaving) { LockedLeaveSheet() }
    }

    private func open() {
        withAnimation(.smooth(duration: 0.35)) { opened = true; drag = 0 }
    }

    private func close() {
        passcode = ""
        withAnimation(.smooth(duration: 0.35)) { opened = false; drag = 0 }
    }

    /// The keypad page, top to bottom: Burn or detach in the corner, the mark and what to enter, the keypad or the
    /// passcode box with its buttons, and the switch between PIN and passcode at the bottom.
    private var pad: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button { leaving = true } label: { Image(systemName: "flame") }
                    .buttonStyle(IconButtonStyle(size: 36))
                    .help("Burn or detach")
                    .accessibilityLabel("Burn or detach")
            }
            .frame(height: 44)
            Spacer(minLength: 8)
            PulseMark(size: 44)
            Text("Enter your \(style.noun)")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Ink.text)
                .padding(.top, 18)
            Text(branded: "PULSHADE is locked")
                .font(.system(size: 14))
                .foregroundStyle(Ink.dim)
                .padding(.top, 4)
            Group {
                if let length = style.length {
                    // The keypad's length is only a hint: a shorter secret (a decoy or panic PIN from before PINs had to be
                    // 6 digits, say) goes in with Enter, so none visibly can't be typed.
                    PinPad(length: length, text: $passcode, disabled: working, onFull: unlock, onEnter: unlock,
                           extra: model.biometricsOn
                               ? .init(symbol: Vault.biometrySymbol, label: "Unlock with \(Vault.biometryName)", action: unlockWithTouchID)
                               : nil)
                } else {
                    PasscodeField(placeholder: "Passcode", text: $passcode, onSubmit: unlock)
                }
            }
            .modifier(Shake(trigger: shake))
            .disabled(working)
            .padding(.top, 28)
            // A PIN unlocks by itself on its last digit, or with the keypad's Enter key.
            if !style.isPIN {
                VStack(spacing: 12) {
                    Button(action: unlock) { WorkingLabel(title: "Unlock", working: working) }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(working || passcode.isEmpty)
                        .keyboardShortcut(.defaultAction)
                    if model.biometricsOn {
                        Button(action: unlockWithTouchID) {
                            Label("Unlock with \(Vault.biometryName)", systemImage: Vault.biometrySymbol)
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(working)
                    }
                }
                .padding(.top, 12)
            }
            if model.dataUnreadable {
                Text(branded: "Right passcode, but this account's data couldn't be read. Nothing was changed. An update may fix it.")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
                if let reason = model.unreadableReason {
                    Text(reason)
                        .font(.system(size: 12))
                        .foregroundStyle(Ink.dim)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
            }
            Spacer(minLength: 8)
            if model.lockStyle.isPIN {
                Button(style.isPIN ? "Use passcode instead" : "Use PIN instead") {
                    passcode = ""
                    usePasscode = style.isPIN
                }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Ink.dim)
                .frame(minHeight: 44)
                .disabled(working)
            }
        }
        .onboardingColumn()
    }

    private func unlockWithTouchID() {
        guard !working else { return }
        working = true
        Task {
            _ = await model.unlockWithBiometrics()
            working = false
        }
    }

    private func unlock() {
        guard !passcode.isEmpty, !working else { return }
        working = true
        Task {
            let ok = await model.unlock(passcode: passcode)
            working = false
            if !ok {
                passcode = ""
                withAnimation(.default) { shake += 1 }
            }
        }
    }
}

// MARK: - Pieces

struct PasscodeField: View {
    var placeholder: String
    @Binding var text: String
    var style: LockStyle = .passcode
    /// For a PIN: submit as soon as the last digit goes in (a number pad has no return key).
    var submitsWhenFull = false
    var onSubmit: () -> Void

    var body: some View {
        SecureField("", text: $text, prompt: Text(placeholder).foregroundStyle(Ink.faint))
            .textFieldStyle(LargeFieldStyle())
            #if os(iOS)
            .keyboardType(style.isPIN ? .numberPad : .default)
            #endif
            .onSubmit(onSubmit)
            .onChange(of: text) { _, typed in
                let kept = style.filtered(typed)
                if kept != typed { text = kept }
                if submitsWhenFull, let length = style.length, kept.count == length { onSubmit() }
            }
            .onChange(of: style) { _, _ in text = style.filtered(text) }
    }
}

/// A number pad with a dot for each digit. Taps and (with a keyboard attached) typed digits both work.
/// Calls `onFull` as the last digit goes in. With `onEnter`, an Enter key (and Return) hands over however many digits
/// there are. `extra` is one more key in the bottom-left corner, shown while nothing is typed (Face ID, say).
struct PinPad: View {
    /// A key of the caller's own, in the bottom-left corner.
    struct Extra {
        var symbol: String
        var label: String
        var action: () -> Void
    }

    @Environment(\.theme) private var theme
    var length: Int
    @Binding var text: String
    var disabled = false
    var onFull: () -> Void
    var onEnter: (() -> Void)?
    var extra: Extra?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 32) {
            HStack(spacing: 18) {
                ForEach(0..<length, id: \.self) { i in
                    let filled = i < text.count
                    Circle()
                        .fill(filled ? theme.accent : .clear)
                        .overlay { if !filled { Circle().strokeBorder(Ink.faint, lineWidth: 1.5) } }
                        .frame(width: 12, height: 12)
                }
            }
            .animation(.snappy(duration: 0.15), value: text.count)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(text.count) of \(length) digits entered")
            Grid(horizontalSpacing: 24, verticalSpacing: 16) {
                ForEach(0..<3, id: \.self) { row in
                    GridRow { ForEach(1...3, id: \.self) { col in digit(String(row * 3 + col)) } }
                }
                GridRow {
                    corner
                    digit("0")
                    Button { remove() } label: { Image(systemName: "delete.left") }
                        .buttonStyle(PinKeyStyle(plain: true))
                        .accessibilityLabel("Delete")
                        .opacity(text.isEmpty ? 0.35 : 1)
                }
            }
        }
        .disabled(disabled)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(characters: .decimalDigits) { press in
            for c in press.characters where c.isASCII { add(String(c)) }
            return .handled
        }
        .onKeyPress(.delete) { remove(); return .handled }
        .onKeyPress(.return) {
            guard let onEnter, !disabled, !text.isEmpty else { return .ignored }
            onEnter()
            return .handled
        }
        .sensoryFeedback(.impact(weight: .light), trigger: text.count)
    }

    /// Bottom left: Enter once something is typed, the caller's own key before that, or nothing.
    @ViewBuilder private var corner: some View {
        if let onEnter, !text.isEmpty {
            Button(action: onEnter) { Image(systemName: "return") }
                .buttonStyle(PinKeyStyle(plain: true))
                .accessibilityLabel("Enter")
        } else if let extra, text.isEmpty {
            Button(action: extra.action) { Image(systemName: extra.symbol).font(.system(size: 26, weight: .regular)) }
                .buttonStyle(PinKeyStyle(plain: true))
                .accessibilityLabel(extra.label)
        } else {
            Color.clear.frame(width: PinKeyStyle.size, height: PinKeyStyle.size)
        }
    }

    private func digit(_ d: String) -> some View {
        Button { add(d) } label: { Text(d) }
            .buttonStyle(PinKeyStyle())
            .accessibilityLabel(d)
    }

    private func add(_ d: String) {
        guard !disabled, text.count < length else { return }
        text += d
        if text.count == length { onFull() }
    }

    private func remove() {
        guard !disabled, !text.isEmpty else { return }
        text.removeLast()
    }
}

/// One round key of the number pad: a digit on a quiet disc that darkens while pressed. `plain` keys (Delete, Enter,
/// Face ID) have no disc until they're pressed.
private struct PinKeyStyle: ButtonStyle {
    static let size: CGFloat = 76
    var plain = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: plain ? 22 : 30, weight: plain ? .medium : .regular))
            .foregroundStyle(plain ? Ink.dim : Ink.text)
            .frame(width: Self.size, height: Self.size)
            .background(fill(pressed: configuration.isPressed), in: .circle)
            .overlay { if !plain { Circle().strokeBorder(Ink.line) } }
            .contentShape(Circle())
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }

    private func fill(pressed: Bool) -> Color {
        if plain { return pressed ? Ink.raised : .clear }
        return pressed ? Ink.hover : Ink.raised
    }
}

/// Choosing a new PIN: once, then again to be sure. Sets both bindings and calls `onDone` when they match.
struct PinSetup: View {
    var length: Int
    @Binding var passcode: String
    @Binding var confirm: String
    var onDone: () -> Void
    @State private var entry = ""
    @State private var first: String?
    @State private var note: String?
    @State private var busy = false
    @State private var shake = 0

    var body: some View {
        VStack(spacing: 22) {
            Text(first == nil ? "Enter a PIN" : "Enter it again")
                .font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.dim)
            PinPad(length: length, text: $entry, disabled: busy, onFull: full)
                .modifier(Shake(trigger: shake))
            Text(branded: note ?? " ")
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.orange)
        }
        .id(length)
    }

    private func full() {
        busy = true
        Task {
            // Long enough to see the last dot fill.
            try? await Task.sleep(for: .milliseconds(180))
            if let first {
                if entry == first {
                    passcode = first
                    confirm = entry
                    busy = false
                    onDone()
                    return
                }
                note = "Those didn't match. Start again."
                self.first = nil
                withAnimation(.default) { shake += 1 }
            } else if LockStyle.isPattern(entry) {
                note = "Easy to guess: pick digits that aren't a pattern."
                withAnimation(.default) { shake += 1 }
            } else {
                first = entry
                note = nil
            }
            entry = ""
            busy = false
        }
    }
}

/// Picks between PIN and passcode when a new secret is being chosen.
struct LockStylePicker: View {
    @Binding var style: LockStyle
    var options: [LockStyle] = LockStyle.allCases

    var body: some View {
        Picker("Lock with", selection: $style) {
            ForEach(options) { Text($0.short).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

private struct StrengthBar: View {
    @Environment(\.theme) private var theme
    var passcode: String

    private var score: Double {
        var s = min(Double(passcode.count) / 14, 1) * 0.6
        if passcode.contains(where: \.isNumber) { s += 0.1 }
        if passcode.contains(where: \.isUppercase) { s += 0.1 }
        if passcode.contains(where: { !$0.isLetter && !$0.isNumber }) { s += 0.2 }
        return min(s, 1)
    }

    var body: some View {
        GeometryReader { geo in
            Capsule().fill(Ink.raised)
                .overlay(alignment: .leading) {
                    Capsule().fill(theme.gradient).frame(width: geo.size.width * score)
                        .animation(.snappy, value: score)
                }
        }
        .frame(height: 5)
    }
}

/// A roomy text box for the sign-in screens.
struct LargeFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.system(size: 16))
            .foregroundStyle(Ink.text)
            .padding(.horizontal, 16)
            .frame(height: 50)
            .background(Ink.raised, in: .rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line))
    }
}

struct StepDots: View {
    @Environment(\.theme) private var theme
    var count: Int
    var current: Int
    var body: some View {
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { i in
                Capsule()
                    .fill(i == current ? AnyShapeStyle(theme.accent) : AnyShapeStyle(Ink.hover))
                    .frame(width: i == current ? 22 : 6, height: 6)
            }
        }
        .animation(.snappy, value: current)
    }
}

struct RecoveryCodeGrid: View {
    var code: String
    var body: some View {
        let groups = code.split(separator: " ").map(String.init)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 60, maximum: 78), spacing: 10), count: 4), spacing: 10) {
            ForEach(Array(groups.enumerated()), id: \.offset) { i, g in
                Text(g)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .glass(10)
                    .transition(.scale.combined(with: .opacity))
                    .animation(.snappy.delay(Double(i) * 0.03), value: code)
            }
        }
        // Never offered for copying: clipboards sync between devices and keep history.
        .textSelection(.disabled)
    }
}

struct Shake: GeometryEffect {
    var trigger: Int
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }
    private var progress: CGFloat = 0

    init(trigger: Int) {
        self.trigger = trigger
        progress = CGFloat(trigger)
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 10 * sin(progress * .pi * 6), y: 0))
    }
}


/// Asked after how to connect and before anything else: one tap picks a starting point, and every setting behind it
/// can still be chosen one by one. Applies to the account made next; logging in to an existing one keeps that
/// account's own.
struct PrivacyChoice: View {
    var back: (() -> Void)?
    var done: () -> Void
    @State private var s = PendingPrivacy.chosen ?? SecuritySettings()
    @State private var customising = false

    var body: some View {
        OnboardingPage(title: "Your privacy",
                       subtitle: "Pick a starting point. You can change every setting later in Settings.",
                       back: back) {
            VStack(alignment: .leading, spacing: 14) {
                preset(symbol: "checkmark.shield.fill", title: "Recommended",
                       detail: "Like other messengers: read receipts, typing, and notifications without message text. Locks after 5 minutes.",
                       settings: SecuritySettings())
                preset(symbol: "eye.slash.fill", title: "Maximum privacy",
                       detail: "No read receipts, typing or notifications. Locks after 1 minute.",
                       settings: .strictest)
                Button(customising ? "Hide the settings" : "Choose each setting myself") {
                    withAnimation(.snappy) { customising.toggle() }
                }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Ink.dim)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
                if customising { settings.transition(.opacity) }
            }
        } actions: {
            if customising {
                Button("Continue") { finish(s) }.buttonStyle(PrimaryButtonStyle())
            }
        }
    }

    private func finish(_ chosen: SecuritySettings) {
        PendingPrivacy.chosen = chosen
        PendingPrivacy.asked = true
        done()
    }

    /// A starting point. One tap takes it and moves on; with the settings open, it fills them in instead.
    private func preset(symbol: String, title: String, detail: String, settings: SecuritySettings) -> some View {
        Button {
            if customising { withAnimation(.snappy) { s = settings } } else { finish(settings) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Label(title, systemImage: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Ink.text)
                Text(branded: detail)
                    .font(.system(size: 14))
                    .foregroundStyle(Ink.dim)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.raised, in: .rect(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.line))
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 22) {
            group("What others see", footer: "Turn one off and you stop seeing theirs too.") {
                toggle("Read receipts", $s.readReceipts, "Tells people when you've seen their message.")
                toggle("Typing indicators", $s.typingIndicators, "Shows people when you're writing to them.")
                toggle("Online status", $s.onlineStatus, "Shows accepted contacts when PULSHADE is open.")
            }
            group("Links & backup") {
                toggle("Link previews", $s.linkPreviews, "Builds a preview of a link before you send it, which visits the website. Never with Tor on.")
                toggle("Backup", $s.keepBackup, "An encrypted copy of your profile, contacts and groups (never messages) that only your recovery code opens.")
            }
            group("Notifications") {
                toggle("Notifications", $s.notifications,
                       "Banners for new messages and friend requests. Apple delivers them, so Apple knows when one arrives, never what it says.")
                choice("On the lock screen", $s.notificationContent, NotificationContent.allCases.map { ($0, $0.label) },
                       "How much a notification shows: nothing, who it's from, or the message.")
            }
            group("Lock & screen") {
                choice("Auto-lock", $s.autoLockMinutes, [(1, "1 min"), (5, "5 min"), (15, "15 min"), (0, "Never")],
                       "Locks PULSHADE after this long, so a borrowed or stolen phone shows nothing.")
                toggle("Block screenshots & recording", $s.blockCapture, "Keeps chats out of screenshots and screen recordings.")
                toggle("Hide in app switcher", $s.blurWhenInactive,
                       "Covers your chats whenever PULSHADE isn't in front.")
            }
        }
    }

    private func group<C: View>(_ title: String, footer: String? = nil, @ViewBuilder _ content: () -> C) -> some View {
        SettingsGroup(title, footer: footer) { content() }
    }

    private func toggle(_ title: String, _ value: Binding<Bool>, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingRow(title) {
                Toggle(title, isOn: value).toggleStyle(GlowToggleStyle())
            }
            explain(detail)
        }
        .overlay(alignment: .bottom) { RowDivider() }
    }

    private func choice<V: Hashable>(_ title: String, _ value: Binding<V>, _ options: [(V, String)], _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingRow(title) { EmptyView() }
            Picker(title, selection: value) {
                ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            explain(detail)
        }
        .overlay(alignment: .bottom) { RowDivider() }
    }

    private func explain(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Ink.faint)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
    }
}
