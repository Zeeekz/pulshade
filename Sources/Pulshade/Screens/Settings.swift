import SwiftUI
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// The pages Settings opens, each from a row on the main list.
enum SettingsPage: String, Hashable {
    case profile, myProfile, profilePreview, profileLinks, profileNotes, profileCollectibles, invite, handles, pinned, privacy, privacyLock, privacyHolds, privacyMessages, privacyPasscodes, privacyBackup, blocked, notifications, appearance, storage, network, networkWaiting, anonymity, account
}

/// Settings, laid out like a phone's own: your profile on top, then a short list of rows,
/// each opening its own page.
struct SettingsView: View {
    /// "1.1", with the build in brackets when it has one of its own ("1.1 (27)"); a build put on a phone straight from
    /// the Mac is numbered 1, which says nothing.
    static var versionLine: String? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, !version.isEmpty else { return nil }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { $0.isEmpty || $0 == "1" ? version : "\(version) (\($0))" } ?? version
    }
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var path: [SettingsPage] = []
    #if DEBUG
    @State private var demoCrop: PendingCrop?
    @State private var demoFrame = CropFrame.avatar
    @State private var demoCollection = false
    @State private var demoDetail: Collectible?
    #endif

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 22) {
                    header
                    SettingsGroup("Profile") {
                        MenuRow(page: .profile, symbol: "pencil", color: .hex(0x3D8BFF), title: "Edit profile",
                                value: model.activeProfile.handle.map { "@\($0)" } ?? "No username")
                        RowDivider(inset: 54)
                        MenuRow(page: .invite, symbol: "person.badge.plus", color: .hex(0x30D158), title: "Add a friend",
                                value: "Code, link or @username")
                    }
                    SettingsGroup("Security") {
                        MenuRow(page: .privacy, symbol: "lock.fill", color: .hex(0x8E8E93), title: "Privacy & Security")
                        RowDivider(inset: 54)
                        MenuRow(page: .notifications, symbol: "bell.badge.fill", color: .hex(0xFF453A), title: "Notifications",
                                value: model.data.security.notifications ? "On" : "Off")
                    }
                    SettingsGroup("App") {
                        MenuRow(page: .appearance, symbol: "paintpalette.fill", color: .hex(0x30B0FF), title: "Appearance",
                                value: model.theme.name)
                        RowDivider(inset: 54)
                        MenuRow(page: .storage, symbol: "internaldrive.fill", color: .hex(0x8E8E93), title: "Storage",
                                value: ByteCountFormatter.string(fromByteCount: Int64(model.receivedMediaBytes), countStyle: .file))
                    }
                    SettingsGroup("Connection") {
                        MenuRow(page: .network, symbol: "antenna.radiowaves.left.and.right", color: .hex(0x30D158), title: "Network",
                                value: model.link == .online ? anonymityValue : model.connecting ? "Connecting…" : "Offline")
                    }
                    SettingsGroup("Account") {
                        MenuRow(page: .account, symbol: "key.fill", color: .hex(0xBF5AF2), title: "Account & Recovery")
                    }
                    HStack(spacing: 8) {
                        PulseMark(size: 18)
                        Wordmark(size: 9, color: Ink.faint)
                        // Which version this is, for when someone is asked "what are you on?".
                        if let version = Self.versionLine {
                            Text(version).font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(Ink.faint)
                                .accessibilityLabel("Version \(version)")
                        }
                    }
                    .padding(.vertical, 6)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
            .background(Ink.base)
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
            .navigationDestination(for: SettingsPage.self) { page in
                Group {
                    switch page {
                    case .profile, .pinned: ProfileEditScreen()
                    case .myProfile: MyProfileView()
                    case .profilePreview: MyProfileView(fromEditor: true)
                    case .profileLinks: SettingsScreen(title: "", back: "Edit") { ProfileLinksEditor() }
                    case .profileNotes: SettingsScreen(title: "", back: "Edit") { ProfileNotesEditor() }
                    case .profileCollectibles: SettingsScreen(title: "", back: "Edit") { ShowcaseEditor() }
                    case .invite: PeopleView(openChat: { model.requestedConversation = $0 }, inSettings: true)
                    case .handles: HandleSettings()
                    case .privacy: PrivacySettings()
                    case .privacyLock: LockSettings()
                    case .privacyHolds: HoldTimeSettings()
                    case .privacyMessages: MessagePrivacySettings()
                    case .privacyPasscodes: PasscodeSettings()
                    case .privacyBackup: BackupSettings()
                    case .blocked: BlockedSettings()
                    case .notifications: NotificationSettings()
                    case .appearance: AppearanceSettings()
                    case .storage: StorageSettings()
                    case .network: NetworkSettings()
                    case .networkWaiting: WaitingToSendView()
                    case .anonymity: AnonymityReport()
                    case .account: AccountSettings()
                    }
                }
                #if os(iOS)
                .toolbar(.hidden, for: .navigationBar)
                #endif
            }
        }
        .environment(\.openSettingsPage) { path.append($0) }
        #if DEBUG
        .onAppear {
            // Screenshots: PULSHADE_DEMO_SETTINGS=privacy opens that page.
            if AppModel.demoRequested, let raw = ProcessInfo.processInfo.environment["PULSHADE_DEMO_SETTINGS"],
               let page = SettingsPage(rawValue: raw) { path = [page] }
            // PULSHADE_DEMO_CROP=avatar|story opens the framing editor on a sample picture.
            if AppModel.demoRequested, let kind = ProcessInfo.processInfo.environment["PULSHADE_DEMO_CROP"],
               let art = ImageRenderer(content: GenerativeArt(seed: "crop").frame(width: 1200, height: 900)).cgImage {
                demoFrame = kind == "story" ? .story : .avatar
                demoCrop = PendingCrop(image: .from(cgImage: art))
            }
        }
        .cropper($demoCrop, frame: demoFrame) { _ in }
        .onAppear {
            // PULSHADE_DEMO_SHEET=collection opens your collection; =detail the rarest copy's card.
            guard AppModel.demoRequested, let sheet = ProcessInfo.processInfo.environment["PULSHADE_DEMO_SHEET"] else { return }
            if sheet == "collection" { demoCollection = true }
            if sheet == "detail" { demoDetail = model.collection(for: model.activePersona).first }
        }
        .sheet(isPresented: $demoCollection) { NavigationStack { CollectionScreen() } }
        .sheet(item: $demoDetail) { copy in CollectibleDetail(copy: copy, isMine: true) }
        #endif
    }

    private var anonymityValue: String {
        guard let relay = URL(string: model.data.relay) else { return "Direct" }
        if Tor.isOnion(relay) && AppData.directRelay == nil { return "Tor" }
        let local = relay.host().map { Invite.isLocal($0.lowercased()) } ?? false
        return model.data.security.tor ? (local ? "Offline" : "Tor") : "Direct"
    }

    /// Your card at the top of the page: picture, name and @handle. A tap opens your profile as others see it.
    private var header: some View {
        NavigationLink(value: SettingsPage.myProfile) {
            HStack(spacing: 14) {
                Avatar(image: model.activeProfile.avatar, seed: model.fingerprint, size: 64, showsStory: false)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.activeProfile.displayName)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Ink.text)
                        .lineLimit(1)
                    Text(model.activeProfile.handle.map { "@\($0)" } ?? "No username")
                        .font(.system(size: 14))
                        .foregroundStyle(model.activeProfile.handle == nil ? Ink.faint : theme.accent)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.faint)
            }
            .padding(14)
            .background {
                ZStack(alignment: .top) {
                    Ink.surface
                    LinearGradient(colors: [theme.accent.opacity(theme.scheme == .light ? 0.12 : 0.18), theme.accent.opacity(0)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
            }
            .clipShape(.rect(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Ink.line))
            .contentShape(.rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(model.activeProfile.displayName), view profile")
    }
}

// MARK: - Building blocks

/// A row on the main list: coloured icon, title, an optional value, and a chevron.
private struct MenuRow: View {
    var page: SettingsPage
    var symbol: String
    var color: Color
    var title: String
    var value: String?

    var body: some View {
        NavigationLink(value: page) {
            HStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(color, in: .rect(cornerRadius: 8))
                Text(title).font(.system(size: 15)).foregroundStyle(Ink.text)
                Spacer(minLength: 8)
                if let value {
                    Text(value).font(.system(size: 14)).foregroundStyle(Ink.faint).lineLimit(1)
                }
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.faint)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 50)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A rounded block of rows. What it does isn't spelled out under it: an "i" by its title opens the explanation, so the
/// page stays short and anyone who wants the detail is one tap from it.
struct SettingsGroup<Content: View>: View {
    var title: String?
    var footer: String?
    /// A live status line that stays under the group (how the connection is doing), unlike the explanation.
    var note: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, footer: String? = nil, note: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.note = note
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if title != nil || footer != nil {
                HStack(spacing: 6) {
                    if let title {
                        Text(title.uppercased())
                            .font(.system(size: 11, weight: .medium))
                            .tracking(0.4)
                            .foregroundStyle(Ink.faint)
                    }
                    if let footer { InfoButton(title: title ?? "About this", text: footer) }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 14)
            }
            VStack(spacing: 0) { content }
                .background(Ink.surface, in: .rect(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.line))
            if let note {
                Text(branded: note)
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.faint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
            }
        }
    }
}

/// A small "i" that opens a setting's explanation in a sheet.
struct InfoButton: View {
    var title: String
    var text: String
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 13))
                .foregroundStyle(Ink.dim)
                .frame(width: 28, height: 28)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.vertical, -8)
        .accessibilityLabel("About \(title)")
        .sheet(isPresented: $open) { InfoSheet(title: title, text: text) }
    }
}

/// The explanation an "i" opens.
struct InfoSheet: View {
    @Environment(\.dismiss) private var dismiss
    var title: String
    var text: String

    var body: some View {
        SheetBody(width: 420) {
            VStack(alignment: .leading, spacing: 16) {
                SheetHeader(symbol: "info.circle.fill", title: title)
                Text(branded: text)
                    .font(.system(size: 15)).foregroundStyle(Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Done") { dismiss() }
                    .buttonStyle(SecondaryButtonStyle())
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct RowDivider: View {
    var inset: CGFloat = 16
    var body: some View { Divider().overlay(Ink.line).padding(.leading, inset) }
}

/// A plain row inside a group: title on the left, a control on the right.
struct SettingRow<Trailing: View>: View {
    var title: String
    var symbol: String?
    /// What the row does, behind an "i" beside its title.
    var info: String?
    @ViewBuilder var trailing: Trailing

    init(_ title: String, symbol: String? = nil, info: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.symbol = symbol
        self.info = info
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 15)).foregroundStyle(Ink.dim).frame(width: 24)
            }
            Text(title).font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(1).minimumScaleFactor(0.85)
            if let info { InfoButton(title: title, text: info).padding(.leading, -8) }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 50)
    }
}

/// A switch bound to one of the security settings.
private struct SecurityToggle: View {
    @Environment(AppModel.self) private var model
    var title: String
    var key: WritableKeyPath<SecuritySettings, Bool>

    var body: some View {
        SettingRow(title) {
            Toggle(title, isOn: Binding(get: { model.data.security[keyPath: key] },
                                     set: { v in withAnimation(.snappy) { model.updateSecurity { $0[keyPath: key] = v } } }))
                .toggleStyle(GlowToggleStyle())
        }
    }
}

/// Link previews are never built with Tor on, so the switch shows off and can't be turned on until Tor is.
private struct LinkPreviewsRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let tor = model.data.security.tor
        SettingRow("Link previews") {
            Toggle("Link previews", isOn: Binding(
                get: { model.data.security.linkPreviews && !tor },
                set: { v in withAnimation(.snappy) { model.updateSecurity { $0.linkPreviews = v } } }))
                .toggleStyle(GlowToggleStyle())
                .disabled(tor)
        }
    }
}

/// The switch for confirming delivery while locked. Nothing that can open or send messages is kept for it, so it needs
/// no warning; it can't be on with Tor (the helper connects directly).
private struct LockedDeliveryRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingRow(LockedDeliveryWarning.title, info: LockedDeliveryWarning.short) {
            Toggle(LockedDeliveryWarning.title, isOn: Binding(
                get: { model.data.security.lockedDeliveryChosen && !model.data.security.tor },
                set: { v in withAnimation(.snappy) { model.updateSecurity { $0.lockedDeliveryChosen = v } } }))
                .toggleStyle(GlowToggleStyle())
                .disabled(model.data.security.tor)
        }
    }
}

/// A whole-row button, red when it destroys something.
struct ActionRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var enabled
    var title: String
    var destructive = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15))
                .foregroundStyle(destructive ? Color.red : theme.accent)
                .opacity(enabled ? 1 : 0.4)
                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                .padding(.horizontal, 16)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A row of choices; the chosen one is ticked, as in a phone's own settings.
private struct ChoiceRows<Value: Hashable>: View {
    @Environment(\.theme) private var theme
    var values: [Value]
    var selected: Value
    var label: (Value) -> String
    var choose: (Value) -> Void

    var body: some View {
        ForEach(Array(values.enumerated()), id: \.offset) { i, v in
            if i > 0 { RowDivider() }
            Button { withAnimation(.snappy) { choose(v) } } label: {
                SettingRow(label(v)) {
                    if v == selected {
                        Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.accent)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }
}

/// A row that opens a small menu of choices, so a short list takes one line instead of one row per choice.
private struct MenuChoiceRow<Value: Hashable>: View {
    var title: String
    var values: [Value]
    var selected: Value
    var label: (Value) -> String
    var choose: (Value) -> Void

    var body: some View {
        SettingRow(title) {
            Menu {
                ForEach(values, id: \.self) { v in
                    Button { withAnimation(.snappy) { choose(v) } } label: {
                        if v == selected { Label(label(v), systemImage: "checkmark") } else { Text(label(v)) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(label(selected)).font(.system(size: 14)).foregroundStyle(Ink.dim)
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.faint)
                }
                .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
        }
    }
}

/// Long explanations stay out of the way: a small line that opens the full text in a sheet, like the "i" by a group.
private struct LearnMore: View {
    var title = "How this works"
    var text: String
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "info.circle").font(.system(size: 12))
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(Ink.dim)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.top, -14)
        .sheet(isPresented: $open) { InfoSheet(title: title, text: text) }
    }
}

/// One settings page: a back button and title, then its groups.
struct SettingsScreen<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    var title: String
    /// Where the back button goes.
    var back = "Settings"
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.text)
                HStack {
                    Button { dismiss() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left").font(.system(size: 16, weight: .semibold))
                            Text(back).font(.system(size: 15))
                        }
                        .foregroundStyle(Ink.dim)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    Spacer()
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .padding(.top, 0)
            ScrollView {
                VStack(spacing: 20) { content }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 30)
                    .frame(maxWidth: 560)
                    .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
        }
        .background(Ink.base)
    }
}

// MARK: - Profile

/// Edit profile, laid out like Telegram's: the picture, name and bio on top, then one short list of rows, each opening
/// its own page (username, links, notes, collectibles). With personas, the chips at the top pick which one you edit.
struct ProfileEditScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var name = ""
    @State private var bio = ""
    @State private var burningPersona = false

    private static let bioLimit = 120

    private var usernameValue: String {
        guard let handle = model.activeProfile.handle else { return "None" }
        let more = model.activeProfile.activeHandles.count - 1
        return more > 0 ? "@\(handle) +\(more)" : "@\(handle)"
    }

    private func count(_ n: Int) -> String { n == 0 ? "None" : "\(n)" }

    private var collectiblesValue: String {
        if model.data.hideCollection == true { return "Hidden" }
        return count(model.showcase(for: model.activePersona).count)
    }

    /// Which persona this page is editing, with a tap to switch: every persona has its own profile, handles and pins.
    private var personaBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                personaChip(nil, name: model.data.profile.displayName, avatar: model.data.profile.avatar,
                            seed: model.identity?.fingerprint ?? "me", caption: "Main")
                ForEach(model.personas) { persona in
                    personaChip(persona.id, name: persona.profile.displayName, avatar: persona.profile.avatar,
                                seed: persona.id.uuidString, caption: "Persona")
                }
            }
            .padding(.horizontal, 2).padding(.vertical, 2)
        }
        .scrollIndicators(.never)
    }

    private func personaChip(_ id: UUID?, name: String, avatar: Data?, seed: String, caption: String) -> some View {
        let on = model.activePersona == id
        return Button { model.switchPersona(id) } label: {
            HStack(spacing: 8) {
                Avatar(image: avatar, seed: seed, size: 26)
                Text(name).font(.system(size: 13, weight: .semibold)).foregroundStyle(on ? Ink.text : Ink.dim).lineLimit(1)
            }
            .padding(.leading, 5).padding(.trailing, 12).padding(.vertical, 5)
            .background(on ? theme.accent.opacity(0.16) : Ink.surface, in: .capsule)
            .overlay(Capsule().strokeBorder(on ? theme.accent.opacity(0.6) : Ink.line))
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(caption): \(name)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    var body: some View {
        SettingsScreen(title: "Edit profile", back: "Me") {
            if !model.personas.isEmpty { personaBar }
            VStack(spacing: 10) {
                AvatarPicker(image: Binding(get: { model.activeProfile.avatar },
                                            set: { v in model.updateProfile { $0.avatar = v } }),
                             seed: model.fingerprint, size: 96)
                NavigationLink(value: SettingsPage.profilePreview) {
                    Text("Preview")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 12).frame(height: 30)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 4)
            SettingsGroup("Name") {
                TextField("", text: $name, prompt: Text("Your name").foregroundStyle(Ink.faint))
                    .autocorrectionDisabled()
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .foregroundStyle(Ink.text)
                    .padding(.horizontal, 16).frame(minHeight: 50)
                    .onChange(of: name) { model.updateProfile { $0.name = name.trimmingCharacters(in: .whitespaces) } }
            }
            SettingsGroup("Bio", footer: "Shown on your profile.") {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    TextField("", text: $bio, prompt: Text("Write something about yourself").foregroundStyle(Ink.faint), axis: .vertical)
                        .autocorrectionDisabled()
                        .textFieldStyle(.plain)
                        .font(.system(size: 16))
                        .foregroundStyle(Ink.text)
                        .lineLimit(1...3)
                        .onChange(of: bio) {
                            if bio.count > Self.bioLimit { bio = String(bio.prefix(Self.bioLimit)) }
                            model.updateProfile { $0.bio = bio }
                        }
                    // Only near the limit, the way Telegram shows it.
                    if bio.count >= Self.bioLimit - 20 {
                        Text("\(Self.bioLimit - bio.count)")
                            .font(.system(size: 12)).monospacedDigit()
                            .foregroundStyle(bio.count >= Self.bioLimit ? Color.orange : Ink.faint)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
                .frame(minHeight: 50)
            }
            SettingsGroup("Profile") {
                MenuRow(page: .handles, symbol: "at", color: .hex(0x3D8BFF), title: "Username", value: usernameValue)
                RowDivider(inset: 56)
                MenuRow(page: .profileLinks, symbol: "link", color: .hex(0x30B0C7), title: "Links",
                        value: count((model.activeProfile.links ?? []).count))
                RowDivider(inset: 56)
                MenuRow(page: .profileNotes, symbol: "doc.text.fill", color: .hex(0xFF9F0A), title: "Notes",
                        value: count((model.activeProfile.notes ?? []).count))
                RowDivider(inset: 56)
                MenuRow(page: .profileCollectibles, symbol: "sparkles", color: .hex(0xBF5AF2), title: "Collectibles",
                        value: collectiblesValue)
            }
            if let id = model.activePersona {
                SettingsGroup {
                    ActionRow(title: "Burn persona", destructive: true) { burningPersona = true }
                }
                .sheet(isPresented: $burningPersona) { PersonaBurnSheet(persona: id) }
            }
        }
        .onChange(of: model.activePersona, initial: true) {
            name = model.activeProfile.name
            bio = String((model.activeProfile.bio ?? "").prefix(Self.bioLimit))
        }
    }

}

// MARK: - Handles

/// The page for a persona's handles, opened from Edit profile.
private struct HandleSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsScreen(title: "Username", back: "Edit") {
            HandlesEditor()
            if model.activeProfile.handle != nil {
                SettingsGroup {
                    ActionRow(title: "Stop being discoverable", destructive: true) { Task { await model.unpublishProfile() } }
                }
            }
        }
    }
}

/// Every handle tied to the persona you're editing: up to three, each with a switch. A handle that's on is in the
/// directory, leads to this profile and takes chat requests, and all that are on work at once. One that's off is
/// kept for this persona for three months so nobody else can take it, and can be turned back on or let go of early.
/// The profile shows every handle that's on, the main one first. A handle belongs to the persona that claimed it.
struct HandlesEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var held: [AppModel.HeldHandle] = []
    @State private var loading = true
    @State private var working: String?
    @State private var problem: String?
    @State private var lettingGo: AppModel.HeldHandle?
    @State private var draft = ""
    @State private var copied: String?

    private var active: [String] { model.activeProfile.activeHandles }
    private var off: [AppModel.HeldHandle] { held.filter { !active.contains($0.handle) } }
    private var used: Int { active.count + off.count }

    var body: some View {
        SettingsGroup("Username", footer: "Optional. Anyone who knows a username that's on can find you. Up to \(AppModel.maxHandles) per persona; one you turn off stays yours for 3 months.") {
            if active.isEmpty && off.isEmpty && !loading {
                SettingRow("No username", symbol: "at") { Text("Code or link only").font(.system(size: 13)).foregroundStyle(Ink.faint) }
                RowDivider()
            }
            if model.data.nameTrouble != nil {
                NameTroubleNotice().padding(.horizontal, 14).padding(.vertical, 10)
                RowDivider()
            }
            ForEach(active, id: \.self) { handle in
                activeRow(handle)
                RowDivider()
            }
            ForEach(off) { kept in
                offRow(kept)
                RowDivider()
            }
            if loading {
                SettingRow("Checking…") { ProgressView().controlSize(.small) }
            } else if used < AppModel.maxHandles {
                HStack(spacing: 4) {
                    Text("@").font(.system(size: 15)).foregroundStyle(Ink.faint)
                    TextField("", text: $draft, prompt: Text(active.isEmpty ? "username" : "add another").foregroundStyle(Ink.faint))
                        .textFieldStyle(.plain)
                        .font(.system(size: 15))
                        .foregroundStyle(Ink.text)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .onSubmit { turnOn(draft) }
                    if working == draft.lowercased(), !draft.isEmpty { ProgressView().controlSize(.small) }
                    Button("Claim") { turnOn(draft) }
                        .font(.system(size: 14, weight: .semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(draft.isEmpty ? Ink.faint : theme.accent)
                        .disabled(draft.isEmpty || working != nil)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 50)
            } else {
                SettingRow("All \(AppModel.maxHandles) usernames used") { EmptyView() }
            }
            if let problem {
                Text(problem)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
        .task(id: model.activePersona) { await load() }
        .confirmationDialog(lettingGo.map { "Let go of @\($0.handle)?" } ?? "", isPresented: Binding(get: { lettingGo != nil }, set: { if !$0 { lettingGo = nil } }),
                            titleVisibility: .visible, presenting: lettingGo) { kept in
            Button("Let go", role: .destructive) { letGo(kept) }
        } message: { _ in
            Text("Frees a spot. Nobody can claim it for 30 days, you included. Shared links stop working.")
        }
    }

    /// A handle in use: its name, whether it's the main one, a copy-link button and its switch.
    private func activeRow(_ handle: String) -> some View {
        let main = handle == model.activeProfile.handle
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("@\(handle)").font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                    if main && active.count > 1 {
                        Text("Main").font(.system(size: 10, weight: .bold)).foregroundStyle(Ink.onAccent)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(theme.accent, in: .capsule)
                    }
                }
                if model.data.nameAlerts?.contains(handle) == true {
                    Label("This name is showing as someone else's. People who look it up may reach them and not you. Let go of it and claim it again, or pick another.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if model.data.nameSlips?.contains(handle) == true {
                    Label("This name left your account for a while without you letting go of it. Anyone who looked it up in that time may have reached someone else, so tell the people it matters to.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("OK, I've seen this") { withAnimation(.snappy) { model.dismissNameSlip(handle) } }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.accent)
                }
                if main || active.count == 1 {
                    Text(active.count > 1 ? "Shown on your profile" : "On · anyone can find you by it")
                        .font(.system(size: 12)).foregroundStyle(Ink.faint)
                } else {
                    let quiet = model.activeProfile.quietHandles?.contains(handle) == true
                    HStack(spacing: 14) {
                        Button("Make main") { withAnimation(.snappy) { model.makeMainHandle(handle) } }
                        Button(quiet ? "Show on profile" : "Hide from profile") {
                            withAnimation(.snappy) { model.showOnProfile(handle, quiet) }
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(theme.accent)
                    if quiet {
                        Text("Not on your profile. It still opens it for anyone who knows it.")
                            .font(.system(size: 12)).foregroundStyle(Ink.faint)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 8)
            if let me = model.me(model.activePersona) {
                // Carries a check of your key, so it can never open someone else's profile.
                Button {
                    copyToClipboard(WebLinks.profile(handle, key: me.card.signing))
                    withAnimation(.snappy) { copied = handle }
                } label: { Image(systemName: copied == handle ? "checkmark" : "link") }
                    .buttonStyle(IconButtonStyle(size: 28))
                    .help("Copy profile link")
                    .accessibilityLabel(copied == handle ? "Link copied" : "Copy the link to @\(handle)")
            }
            if working == handle { ProgressView().controlSize(.small) }
            Toggle("", isOn: Binding(get: { true }, set: { on in if !on { turnOff(handle) } }))
                .labelsHidden()
                .toggleStyle(GlowToggleStyle())
                .disabled(working != nil)
                .accessibilityLabel("@\(handle) in use")
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
    }

    /// A handle that's off: kept for this persona until a date, with a switch to use it again and a way to let it go.
    private func offRow(_ kept: AppModel.HeldHandle) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("@\(kept.handle)").font(.system(size: 15, weight: .medium)).foregroundStyle(Ink.dim).lineLimit(1)
                Text("Off · yours until \(kept.until.formatted(date: .abbreviated, time: .omitted))")
                    .font(.system(size: 12)).foregroundStyle(Ink.faint)
            }
            Spacer(minLength: 8)
            Button { lettingGo = kept } label: { Image(systemName: "trash") }
                .buttonStyle(IconButtonStyle(size: 28))
                .disabled(working != nil)
                .help("Let go of it for good")
                .accessibilityLabel("Let go of @\(kept.handle)")
            if working == kept.handle { ProgressView().controlSize(.small) }
            Toggle("", isOn: Binding(get: { false }, set: { on in if on { turnOn(kept.handle) } }))
                .labelsHidden()
                .toggleStyle(GlowToggleStyle())
                .disabled(working != nil)
                .accessibilityLabel("@\(kept.handle) in use")
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
    }

    private func load() async {
        loading = true
        do { held = try await model.heldHandles(); problem = nil } catch { problem = "Can't connect right now, so your kept usernames couldn't be checked. Try again in a moment." }
        loading = false
    }

    private func turnOn(_ raw: String) {
        let handle = raw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !handle.isEmpty, working == nil else { return }
        working = handle
        problem = nil
        Task {
            do {
                try await model.publishProfile(handle: handle)
                draft = ""
                held.removeAll { $0.handle == handle }
            } catch AppModel.DirectoryError.taken {
                problem = "@\(handle) is taken. Try another."
            } catch AppModel.DirectoryError.reserved {
                problem = "@\(handle) can't be claimed. Try another."
            } catch AppModel.DirectoryError.held {
                problem = "@\(handle) was let go of recently, so nobody can claim it yet. It frees up within 3 months. Try another for now."
            } catch AppModel.DirectoryError.full {
                problem = "You've used your \(AppModel.maxHandles) usernames. Turn one off and let go of it to free a spot."
            } catch AppModel.DirectoryError.invalidHandle {
                problem = "Use 3–24 letters, numbers or _"
            } catch AppModel.DirectoryError.unreachable {
                problem = "Can't connect right now. Check your internet and try again."
            } catch {
                problem = "That username couldn't be claimed. Check your internet and try again."
            }
            working = nil
        }
    }

    private func turnOff(_ handle: String) {
        guard working == nil else { return }
        working = handle
        problem = nil
        Task {
            await model.stopUsingHandle(handle)
            await load()
            working = nil
        }
    }

    private func letGo(_ kept: AppModel.HeldHandle) {
        guard working == nil else { return }
        working = kept.handle
        Task {
            do {
                try await model.letGo(of: kept.handle)
                held.removeAll { $0.handle == kept.handle }
            } catch { problem = "Couldn't let go of @\(kept.handle) because there's no connection. Check your internet and try again." }
            working = nil
        }
    }
}

// MARK: - Privacy & Security

private struct PrivacySettings: View {
    @Environment(AppModel.self) private var model
    @State private var changing = false

    var body: some View {
        SettingsScreen(title: "Privacy & Security") {
            // Shown once, while the passcode is digits only and shorter than 8 (a 4-digit PIN has its own, firmer prompt).
            if model.showsShortPasscodeNote, !model.hasShortPIN {
                SettingsGroup("Passcode", footer: LockStyle.shortDigitsNote) {
                    ActionRow(title: "Choose a longer passcode") { changing = true }
                    RowDivider()
                    ActionRow(title: "Not now") {
                        withAnimation(.snappy) { model.updateSecurity { $0.shortPasscodeNoteSeen = true } }
                    }
                }
            }
            SettingsGroup("Security") {
                MenuRow(page: .privacyLock, symbol: "lock.fill", color: .hex(0x8E8E93), title: "Lock & screen",
                        value: model.hasShortPIN ? "Change your 4-digit PIN"
                            : model.data.security.lockImmediately ? "Immediately"
                            : model.data.security.autoLockMinutes == 0 ? "No auto-lock" : "\(model.data.security.autoLockMinutes) min")
                RowDivider(inset: 54)
                MenuRow(page: .privacyHolds, symbol: "flame.fill", color: .hex(0xFF5A36), title: "Burn hold times",
                        value: [LeaveMode.lock, .detach, .burn].map { shortHold($0.hold(in: model.data.security)) }.joined(separator: " · "))
                RowDivider(inset: 54)
                MenuRow(page: .privacyPasscodes, symbol: "theatermasks.fill", color: .hex(0xFF9F0A), title: "Decoy & panic passcodes",
                        value: model.hasDecoy || model.hasPanic ? "On" : "Off")
            }
            SettingsGroup("Privacy") {
                MenuRow(page: .privacyMessages, symbol: "bubble.left.and.bubble.right.fill", color: .hex(0x3D8BFF), title: "What others see")
                RowDivider(inset: 54)
                MenuRow(page: .blocked, symbol: "hand.raised.fill", color: .hex(0xFF453A), title: "Blocked",
                        value: model.data.blocked.isEmpty ? "Nobody" : "\(model.data.blocked.count)")
            }
            SettingsGroup("Backup") {
                MenuRow(page: .privacyBackup, symbol: "externaldrive.fill.badge.checkmark", color: .hex(0x30D158), title: "Backup",
                        value: model.data.security.keepBackup ? "On" : "Off")
            }
        }
        .sheet(isPresented: $changing, onDismiss: {
            // Changed to something longer, or looked at and left: either way, said once.
            model.updateSecurity { $0.shortPasscodeNoteSeen = true }
        }) { ChangePasscodeSheet(style: model.lockStyle.forChoosing) }
    }
}

/// How long the Burn tab's ring is held for Lock, Detach and Burn. Here rather than on the Burn tab once chosen, so
/// someone who picks up your phone can't shorten them where the actions are.
private struct HoldTimeSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsScreen(title: "Burn hold times", back: "Privacy") {
            VStack(spacing: 12) {
                ForEach([LeaveMode.lock, .detach, .burn], id: \.self) { mode in
                    HoldTimeControl(mode: mode).frame(maxWidth: .infinity)
                }
                Text("How long you hold the ring on the Burn tab. Detach and Burn always need at least 2 seconds.")
                    .font(.system(size: 12)).foregroundStyle(Ink.faint)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            .onAppear { if !model.data.security.holdTimesChosen { model.updateSecurity { $0.holdTimesChosen = true } } }
        }
    }
}

private struct LockSettings: View {
    @Environment(AppModel.self) private var model
    @State private var biometrics = false
    @State private var changing = false
    @State private var confirmWipe: Int?

    private var wipeFooter: String {
        let backup = model.data.security.keepBackup
            ? "Your recovery code brings back your profile, contacts and groups, never your chats."
            : "Backup is off, so nothing can be brought back."
        return "After this many wrong guesses in a row, this device is wiped, the same as Detach. \(backup)"
    }

    private var lockFooter: String {
        let device = "your iPhone"
        let when = model.data.security.autoLockMinutes == 0 && !model.data.security.lockImmediately
            ? "Never auto-locks, not even when \(device) locks."
            : "Also locks when \(device) locks."
        return model.data.security.fullLock
            ? "\(when) An automatic lock closes everything: nothing can be read and nothing comes in until you unlock."
            : "\(when) An automatic lock hides everything but keeps receiving. For a full lock, press Lock or turn on Close everything."
    }

    var body: some View {
        SettingsScreen(title: "Lock & screen", back: "Privacy") {
            // Shown in a decoy too: a page with no passcode row would give the decoy away.
            SettingsGroup("Passcode", footer: model.hasShortPIN
                          ? "Your PIN is only 4 digits, which can be guessed. Change it for a passcode of at least 6 digits."
                          : "A longer passcode is the strongest protection you control.") {
                ActionRow(title: model.hasShortPIN ? "Change your 4-digit PIN" : "Change passcode") { changing = true }
                RowDivider()
                MenuChoiceRow(title: "Wipe after wrong guesses", values: WipeAfterFailures.choices,
                              selected: model.wipeAfterAttempts, label: { $0 == 0 ? "Off" : "\($0) in a row" }) { n in
                    if n == 0 || n >= 10 { model.setWipeAfterAttempts(n) } else { confirmWipe = n }
                }
            }
            LearnMore(title: "What a wipe does", text: wipeFooter)
            SettingsGroup("Lock", footer: model.biometricsBlocked
                          ? "\(Vault.biometryName) is off while a decoy or panic passcode is set."
                          : "Locks PULSHADE when you leave it.") {
                if Vault.biometricsAvailable {
                    SettingRow("Unlock with \(Vault.biometryName)") {
                        Toggle("Unlock with \(Vault.biometryName)", isOn: Binding(get: { biometrics }, set: { on in
                            model.setBiometrics(on)
                            withAnimation(.snappy) { biometrics = model.biometricsOn }
                        }))
                        .toggleStyle(GlowToggleStyle())
                        .disabled(model.biometricsBlocked)
                    }
                    RowDivider()
                }
                // -1 is "Immediately": saved as a minute of idling plus locking the moment you leave.
                MenuChoiceRow(title: "Auto-lock", values: [-1, 1, 5, 15, 0],
                              selected: model.data.security.lockImmediately ? -1 : model.data.security.autoLockMinutes,
                              label: { $0 < 0 ? "Immediately" : $0 == 0 ? "Never" : $0 == 1 ? "1 minute" : "\($0) minutes" }) { m in
                    model.updateSecurity {
                        $0.lockImmediately = m < 0
                        $0.autoLockMinutes = max(m, m < 0 ? 1 : 0)
                    }
                }
                RowDivider()
                SecurityToggle(title: "Close everything when it locks", key: \.fullLock)
            }
            LearnMore(title: "What an automatic lock does", text: lockFooter)
            SettingsGroup("Screen", footer: "Keeps chats out of screenshots, recordings and the app switcher.") {
                SecurityToggle(title: "Hide in app switcher", key: \.blurWhenInactive)
                RowDivider()
                SecurityToggle(title: "Block screenshots & recording", key: \.blockCapture)
            }
            SettingsGroup("Saving", footer: "Saved media goes to Photos, outside PULSHADE's encryption. Burn can't erase it.") {
                SecurityToggle(title: "Warn before saving photos and videos", key: \.warnBeforeSaving)
            }
        }
        .onAppear { biometrics = model.biometricsOn }
        .sheet(isPresented: $changing) { ChangePasscodeSheet(style: model.lockStyle.forChoosing) }
        .alert("Wipe after \(confirmWipe ?? 0) wrong guesses?", isPresented: Binding(get: { confirmWipe != nil }, set: { if !$0 { confirmWipe = nil } })) {
            Button("Turn on", role: .destructive) { if let n = confirmWipe { model.setWipeAfterAttempts(n) }; confirmWipe = nil }
            Button("Cancel", role: .cancel) { confirmWipe = nil }
        } message: {
            Text("Few tries leave little room for slips. \(wipeFooter)")
        }
    }
}

/// Changes the passcode of the account that's open (a decoy's changes its own). Asks for the current one first.
/// `required`: shown at unlock while the lock screen still takes a 4-digit PIN (`AppModel.hasShortPIN`); it can't be
/// put off, and goes away by itself once the PIN is longer. Then a decoy or panic passcode, if there is one, is chosen
/// again in the same go (`AppModel.renewDisguises`), so it isn't left on the old keypad; a decoy asks the same for the
/// ones it pretends to have.
struct ChangePasscodeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var current = ""
    @State private var style: LockStyle
    var required = false
    @State private var passcode = ""
    @State private var confirm = ""
    @State private var working = false
    @State private var problem: String?
    @State private var shake = 0
    @State private var decoy = ""
    @State private var decoyAgain = ""
    @State private var panic = ""
    @State private var panicAgain = ""
    /// The account's own passcode was changed already in this sheet (what's left failed): not changed again.
    @State private var changed = false

    init(style: LockStyle, required: Bool = false) {
        _style = State(initialValue: style)
        self.required = required
    }

    var body: some View {
        SheetBody(width: 420) {
            VStack(spacing: 18) {
                SheetHeader(symbol: "lock.rotation", title: required ? "Choose a longer PIN" : "Change passcode")
                if required {
                    Text("A 4-digit PIN can be guessed. Choose one of at least 6 digits, or a passcode, to carry on.")
                        .font(.system(size: 13)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PasscodeField(placeholder: "Current passcode or PIN", text: $current, onSubmit: save)
                LockStylePicker(style: $style, options: LockStyle.forNewSecret)
                    .onChange(of: style) { _, _ in passcode = ""; confirm = ""; decoy = ""; decoyAgain = ""; panic = ""; panicAgain = "" }
                if let length = style.length {
                    // With a decoy or panic passcode still to choose, the button below saves.
                    PinSetup(length: length, passcode: $passcode, confirm: $confirm, onDone: { if !renewsDecoy && !renewsPanic { save() } })
                } else {
                    PasscodeField(placeholder: "New passcode", text: $passcode, onSubmit: save)
                    PasscodeField(placeholder: "Again", text: $confirm, onSubmit: save)
                        .modifier(Shake(trigger: shake))
                }
                if let advice = LockStyle.guidance(for: passcode, style: style) {
                    Text(advice).font(.system(size: 12)).foregroundStyle(Ink.faint).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if renewsDecoy || renewsPanic {
                    Text("Choose new \(renewsDecoy && renewsPanic ? "decoy and panic passcodes" : renewsDecoy ? "decoy passcode" : "panic passcode") too, so \(renewsDecoy && renewsPanic ? "they" : "it") can be typed on the new keypad.")
                        .font(.system(size: 13)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if renewsDecoy {
                    PasscodeField(placeholder: "New decoy \(style.noun)", text: $decoy, style: style, onSubmit: save)
                    PasscodeField(placeholder: "Decoy \(style.noun) again", text: $decoyAgain, style: style, onSubmit: save)
                }
                if renewsPanic {
                    PasscodeField(placeholder: "New panic \(style.noun)", text: $panic, style: style, onSubmit: save)
                    PasscodeField(placeholder: "Panic \(style.noun) again", text: $panicAgain, style: style, onSubmit: save)
                }
                if let problem { ProblemText(problem) }
                Button(action: save) {
                    if working { ProgressView().controlSize(.small).tint(Ink.onAccent) } else { Image(systemName: "checkmark") }
                }
                .buttonStyle(GlowButtonStyle(size: 48))
                .disabled(working)
                .accessibilityLabel(working ? "Saving" : "Save")
            }
        }
    }

    private var renewsDecoy: Bool { required && model.hasDecoy }
    private var renewsPanic: Bool { required && model.hasPanic }

    private func save() {
        func refuse(_ text: String) {
            problem = text
            withAnimation(.default) { shake += 1 }
        }
        guard !current.isEmpty, style.accepts(passcode), passcode == confirm else {
            return refuse(style.accepts(passcode) ? "Entries don't match" : style.problem(for: passcode))
        }
        let others = [(renewsDecoy, decoy, decoyAgain, "decoy"), (renewsPanic, panic, panicAgain, "panic")].filter(\.0)
        for (_, new, again, name) in others {
            guard style.accepts(new) else { return refuse("The \(name) \(style.noun): " + style.problem(for: new).lowercased()) }
            guard new == again else { return refuse("The \(name) entries don't match") }
        }
        let all = [passcode] + others.map(\.1)
        guard Set(all).count == all.count else { return refuse("Each passcode must be different") }
        working = true
        Task {
            do {
                if !changed {
                    try await model.changePasscode(current: current, to: passcode)
                    changed = true
                }
                try await model.renewDisguises(decoy: renewsDecoy ? decoy : nil, panic: renewsPanic ? panic : nil)
                model.lockStyle = style
                model.openedWithShortSecret = false
                dismiss()
            } catch AppModel.PasscodeSetupError.wrongCurrent {
                problem = "The current passcode isn't right. Try again."
            } catch AppModel.PasscodeSetupError.inUse {
                problem = "That passcode is already used on this iPhone. Choose a different one."
            } catch {
                problem = "That couldn't be saved on this iPhone. Check there's free space and try again."
            }
            working = false
        }
    }
}

private struct MessagePrivacySettings: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        SettingsScreen(title: "What others see", back: "Privacy") {
            SettingsGroup("Messages", footer: "Turn one off and you stop seeing theirs too.") {
                LinkPreviewsRow()
                RowDivider()
                SecurityToggle(title: "Read receipts", key: \.readReceipts)
                RowDivider()
                SecurityToggle(title: "Typing indicators", key: \.typingIndicators)
            }
            SettingsGroup("Who can message me", footer: model.data.security.messagesFrom == .everyone
                          ? "Anyone who finds your username can start a chat. It waits under Message requests until you reply."
                          : "Someone who finds your username sends a request first, and can write only once you accept it.") {
                ChoiceRows(values: MessagesFrom.allCases, selected: model.data.security.messagesFrom, label: \.label) { option in
                    model.updateSecurity { $0.messagesFrom = option }
                }
            }
            SettingsGroup("Presence", footer: "Off by default. Only contacts who show theirs see yours.") {
                SecurityToggle(title: "Online status", key: \.onlineStatus)
            }
            SettingsGroup("Forwarding", footer: "Off, people can't forward or copy what you send from now on. Nothing can stop a screenshot.") {
                SecurityToggle(title: "Let people forward my messages", key: \.allowForwarding)
            }
            SettingsGroup("New devices", footer: "When a friend's account turns up on a new phone (a new iPhone, a reinstall, or logging back in after Detach).\n\nOff (the default): you see a note in your chat with them, and messages carry on to the new phone at once.\n\nOn: the new phone gets nothing you send, and nothing it sends is shown, until you tap Allow in your chat with them. If someone stole your friend's recovery code and logged in as them, this gives you the chance to check with your friend first.") {
                SecurityToggle(title: "Approve friends' new phones", key: \.holdNewDevices)
            }
            LearnMore(title: "Link previews",
                      text: "Fetched when you paste or type a link, before you send it. The site sees your IP address, so previews are never made with Tor on.")
        }
    }
}

private struct PasscodeSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var settingUp: DisguiseKind?
    @State private var confirmRemove: DisguiseKind?

    var body: some View {
        SettingsScreen(title: "Decoy & panic", back: "Privacy") {
            SettingsGroup("Passcodes", footer: "Decoy opens an empty PULSHADE. Panic erases everything, then does the same. \(Vault.biometryName) is off while either is set.") {
                disguiseRow(.decoy, title: "Decoy passcode", isSet: model.hasDecoy)
                RowDivider()
                disguiseRow(.panic, title: "Panic passcode", isSet: model.hasPanic)
            }
        }
        .sheet(item: $settingUp) { kind in DisguiseSetup(kind: kind) }
        .confirmationDialog(confirmRemove == .decoy ? "Remove the decoy?" : "Remove the panic passcode?",
                            isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })) {
            Button("Remove", role: .destructive) {
                if confirmRemove == .decoy { model.removeDecoy() } else { model.removePanic() }
                confirmRemove = nil
            }
        }
    }

    private func disguiseRow(_ kind: DisguiseKind, title: String, isSet: Bool) -> some View {
        SettingRow(title) {
            Button(isSet ? "Remove" : "Set up") {
                if isSet { confirmRemove = kind } else { settingUp = kind }
            }
            .font(.system(size: 14, weight: .semibold))
            .buttonStyle(.plain)
            .foregroundStyle(isSet ? Ink.dim : theme.accent)
        }
    }
}

private struct BackupSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsScreen(title: "Backup", back: "Privacy") {
            SettingsGroup("Backup", footer: "An encrypted copy of your profile, contacts, groups and settings (never messages) on the server. Only your recovery code opens it. Off erases it.") {
                SettingRow("Keep a backup") {
                    Toggle("Keep a backup", isOn: Binding(get: { model.data.security.keepBackup },
                                             set: { v in withAnimation(.snappy) { model.setKeepBackup(v) } }))
                        .toggleStyle(GlowToggleStyle())
                }
                if model.data.security.keepBackup {
                    RowDivider()
                    SettingRow("Last saved") {
                        Text(model.backupStatus).font(.system(size: 14)).foregroundStyle(Ink.faint)
                    }
                }
            }
        }
    }
}

// MARK: - Blocked

private struct BlockedSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsScreen(title: "Blocked", back: "Privacy") {
            SettingsGroup("Blocked people", footer: "Blocked people's messages are dropped without telling them.") {
                if model.data.blocked.isEmpty {
                    SettingRow("Nobody") { EmptyView() }
                } else {
                    ForEach(Array(model.data.blocked.enumerated()), id: \.element) { i, fp in
                        if i > 0 { RowDivider() }
                        SettingRow(model.data.blockedNames[fp] ?? "Unknown · \(fp.prefix(8))") {
                            Button("Unblock") { model.unblock(fp) }
                                .buttonStyle(.plain)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(model.theme.accent)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Notifications

private struct NotificationSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let on = model.data.security.notifications
        let security = model.data.security
        SettingsScreen(title: "Notifications") {
            SettingsGroup("Alerts", footer: on && security.notificationContent != .hidden
                          ? "The system keeps notification text outside PULSHADE's encryption." : nil) {
                SecurityToggle(title: "Notifications", key: \.notifications)
                if on {
                    RowDivider()
                    MenuChoiceRow(title: "Show in notifications", values: Array(NotificationContent.allCases),
                                  selected: security.notificationContent, label: \.label) { option in
                        model.updateSecurity { $0.notificationContent = option }
                    }
                    RowDivider()
                    SecurityToggle(title: "Sound", key: \.notificationSound)
                    if security.notificationSound {
                        RowDivider()
                        MenuChoiceRow(title: "Message tone", values: Array(MessageTone.allCases),
                                      selected: security.messageTone, label: \.label) { tone in
                            model.updateSecurity { $0.messageTone = tone }
                            tone.play()
                        }
                    }
                    #if os(iOS)
                    if AppModel.lockedDeliveryAvailable {
                        RowDivider()
                        LockedDeliveryRow()
                    }
                    #endif
                }
            }
            #if os(iOS)
            if on, !model.pushStatus.isEmpty {
                // Where it stands: registered with how many mailboxes (yours for friends and for friend requests), or
                // why not.
                Text(model.pushStatus)
                    .font(.system(size: 12)).foregroundStyle(Ink.faint)
                    .padding(.horizontal, 14)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if on, AppModel.lockedDeliveryAvailable, security.tor {
                Text("Off while Tor is on, because it would show the server this iPhone's IP address.")
                    .font(.system(size: 12)).foregroundStyle(Ink.faint)
                    .padding(.horizontal, 14)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if on {
                LearnMore(title: "Waking a locked iPhone",
                          text: "Apple delivers a notification that only says \"New message\". Apple learns when, and the server keeps the address Apple gives this iPhone for notifications."
                              + (AppModel.lockedDeliveryAvailable ? " With Confirm delivery when locked, this iPhone also tells the server the notification arrived, so friends see the message as delivered. Apple learns nothing more from it." : ""))
            }
            #endif
        }
    }
}

// MARK: - Appearance

private struct AppearanceSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsScreen(title: "Appearance") {
            SettingsGroup("Theme") {
                let columns = [GridItem(.adaptive(minimum: 96), spacing: 12)]
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(Theme.all) { t in
                        ThemeCard(theme: t, selected: t.id == model.theme.id) { model.setTheme(t) }
                    }
                }
                .padding(14)
            }
            ChatBackgroundSettings()
        }
    }
}

/// The built-in chat backgrounds, the theme's own marked, and a photo of your own you can move, zoom, fade and blur.
private struct ChatBackgroundSettings: View {
    @Environment(AppModel.self) private var model
    @State private var editing: EditingPhoto?
    /// The pattern size while the slider is held, saved when it's let go.
    @State private var patternSize: Double?

    private var current: ChatBackground { model.data.chatBackground }

    var body: some View {
        let theme = model.theme
        let shown = current.shown(in: theme)
        SettingsGroup("Chat background", footer: "Your photo is kept encrypted on this iPhone and isn't part of your backup.") {
            let columns = [GridItem(.adaptive(minimum: 92), spacing: 12)]
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(ChatBackground.Style.builtIn) { style in
                    BackdropTile(background: with(style), theme: theme, label: style.name,
                                 note: style == theme.backdrop ? "Default" : nil, selected: shown == style) {
                        model.setChatBackground(with(style))
                    }
                }
                ImagePickButton(maxSide: ChatBackground.photoSide, picked: { data in
                    var next = current
                    next.photo = data
                    next.zoom = 1
                    next.focusX = 0.5
                    next.focusY = 0.5
                    next.blur = 0
                    next.style = .photo
                    editing = EditingPhoto(background: next)
                }) {
                    photoTile(theme: theme, selected: shown == .photo)
                }
                .buttonStyle(.plain)
            }
            .padding(14)
            if shown == .dots || shown == .waves {
                RowDivider()
                SettingRow("Pattern size") {
                    Slider(value: Binding(get: { patternSize ?? current.patternSize }, set: { patternSize = $0 }),
                           in: ChatBackground.patternRange) { held in
                        guard !held, let size = patternSize else { return }
                        var next = current
                        next.patternSize = size
                        model.setChatBackground(next)
                        patternSize = nil
                    }
                    .tint(theme.accent)
                    .frame(maxWidth: 200)
                }
            }
            if current.photo != nil {
                RowDivider()
                ActionRow(title: shown == .photo ? "Move and scale photo" : "Use your photo") {
                    var next = current
                    next.style = .photo
                    if shown == .photo { editing = EditingPhoto(background: next) } else { model.setChatBackground(next) }
                }
                RowDivider()
                ActionRow(title: "Remove photo", destructive: true) {
                    var next = current
                    next.photo = nil
                    if next.style == .photo { next.style = .theme }
                    model.setChatBackground(next)
                }
            }
        }
        .sheet(item: $editing) { item in
            PhotoBackdropEditor(start: item.background, theme: theme) { result in
                editing = nil
                if let result { model.setChatBackground(result) }
            }
        }
    }

    /// The current settings with another look picked, for its tile and when it's chosen.
    private func with(_ style: ChatBackground.Style) -> ChatBackground {
        var next = current
        next.style = style
        if let patternSize { next.patternSize = patternSize }
        return next
    }

    private func photoTile(theme: Theme, selected: Bool) -> some View {
        VStack(spacing: 8) {
            ZStack {
                if current.photo != nil {
                    ChatBackdrop(background: with(.photo), theme: theme)
                } else {
                    theme.ink.raised
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(theme.accent)
                }
            }
            .frame(height: 128)
            .clipShape(.rect(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(selected ? AnyShapeStyle(theme.accent) : AnyShapeStyle(Ink.line),
                              style: StrokeStyle(lineWidth: selected ? 2 : 1, dash: current.photo == nil ? [5, 4] : [])))
            VStack(spacing: 1) {
                HStack(spacing: 4) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 12))
                        .foregroundStyle(selected ? AnyShapeStyle(theme.accent) : AnyShapeStyle(Ink.faint))
                    Text("Your photo").font(.system(size: 13, weight: .medium)).foregroundStyle(selected ? Ink.text : Ink.dim)
                }
                Text(current.photo == nil ? "Choose…" : "Change…").font(.system(size: 11)).foregroundStyle(Ink.faint)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
        .accessibilityLabel(current.photo == nil ? "Choose your own photo" : "Change your photo")
    }
}

/// A photo background being placed, as a sheet item.
private struct EditingPhoto: Identifiable {
    let id = UUID()
    let background: ChatBackground
}

// MARK: - Devices

private struct StorageSettings: View {
    @Environment(AppModel.self) private var model
    @State private var pending: Pending?

    private func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    var body: some View {
        SettingsScreen(title: "Storage") {
            SettingsGroup("Media", footer: "Only received photos, videos, voice notes and story media. Your own messages and text are never removed.") {
                SettingRow("Received media") {
                    Text(size(model.receivedMediaBytes)).font(.system(size: 14)).foregroundStyle(Ink.faint)
                }
            }
            if let notice = model.storageNotice {
                Text(notice)
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.dim)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            let usage = model.mediaUsage()
            if usage.isEmpty {
                Text("No received media is stored.")
                    .font(.system(size: 14))
                    .foregroundStyle(Ink.faint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            } else {
                SettingsGroup("By chat") {
                    ForEach(usage.indices, id: \.self) { index in
                        let row = usage[index]
                        if index > 0 { RowDivider(inset: 54) }
                        SettingRow(row.name) {
                            HStack(spacing: 14) {
                                Text(size(row.bytes)).font(.system(size: 14)).foregroundStyle(Ink.faint)
                                Button("Clear") {
                                    pending = Pending(title: "Clear what you received from \(row.name)?",
                                                      message: "Its photos, videos and voice notes are deleted from this iPhone for good. The messages stay.",
                                                      confirm: "Clear") { model.clearMedia(scopeID: row.id) }
                                }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.red.opacity(0.85))
                            }
                        }
                    }
                }
                .confirms($pending)
            }
        }
    }
}

// MARK: - Network

private struct NetworkSettings: View {
    @Environment(AppModel.self) private var model
    /// Set while the trade-offs of switching to Tor (true) or to Fast (false) are on screen.
    @State private var changingTor: Bool?
    @State private var bridges = Bridges.current
    @State private var editingBridges = false
    /// Set when a change of bridges only applies from the next start.
    @State private var bridgesPending = false

    private var relayURL: URL? { URL(string: model.data.relay) }
    private var onion: Bool { relayURL.map(Tor.isOnion) ?? false }
    /// Only Tor reaches an onion relay, so the switch stays on until the relay has a direct address too.
    private var torLocked: Bool { onion && AppData.directRelay == nil }
    private var localRelay: Bool { relayURL?.host().map(Invite.isLocal) ?? false }

    var body: some View {
        SettingsScreen(title: "Network") {
            SettingsGroup("Connection", note: connectionFooter) {
                SettingRow("Status") { LinkBadge() }
                RowDivider()
                SettingRow("Route") { Text(routeText).font(.system(size: 14)).foregroundStyle(Ink.dim) }
                if torLocked || model.data.security.tor {
                    RowDivider()
                    SettingRow("Tor") { TorProgress() }
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    VStack(spacing: 0) {
                        RowDivider()
                        SettingRow("Last connected") { Self.dim(Self.ago(model.lastRelayReached)) }
                        RowDivider()
                        SettingRow("Mail received") { Self.dim(Self.ago(model.lastMailReceived)) }
                        RowDivider()
                        if model.waitingToSend.count > 0 {
                            // Opens what's waiting, why, and for whom.
                            NavigationLink(value: SettingsPage.networkWaiting) {
                                SettingRow("Waiting to send") {
                                    HStack(spacing: 6) {
                                        Self.dim(waitingText)
                                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
                                    }
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        } else {
                            SettingRow("Waiting to send") { Self.dim(waitingText) }
                        }
                    }
                }
                RowDivider()
                ActionRow(title: model.retryingRelay ? "Checking…" : "Check connection") { Task { await model.retryRelay() } }
            }
            // Only a relay other than the built-in one is worth naming (a development build pointed elsewhere).
            if model.data.relay != AppData.defaultRelay {
                SettingsGroup("Relay", footer: "Passes on your encrypted messages. It can't read them.") {
                    SettingRow("Server") {
                        Text(relayURL?.host() ?? model.data.relay)
                            .font(.system(size: 14, design: .monospaced)).foregroundStyle(Ink.dim)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            SettingsGroup("Tor", footer: torShortFooter) {
                SettingRow("Connect over Tor") {
                    Toggle("Connect over Tor", isOn: Binding(get: { torLocked || model.data.security.tor },
                                             set: { v in
                                                 // Either way asks first, with the trade-offs and a tick: Fast can't
                                                 // be undone for what the relay sees, and Tor gives things up too.
                                                 if v != model.data.security.tor { changingTor = v }
                                             }))
                        .toggleStyle(GlowToggleStyle())
                        .disabled(torLocked)
                }
            }
            LearnMore(title: "What Tor does", text: torFooter)
            if torLocked || model.data.security.tor {
                SettingsGroup("Bridges", footer: bridgesShortFooter) {
                    ChoiceRows(values: Bridges.choices, selected: bridges, label: \.title) { choice in
                        if choice == .custom { editingBridges = true; return }
                        bridges = choice
                        bridgesPending = !Bridges.choose(choice)
                    }
                    if bridges == .custom {
                        RowDivider()
                        Button { editingBridges = true } label: {
                            SettingRow("Edit bridges") {
                                Text("\(Bridges.usable(Bridges.customLines))").foregroundStyle(Ink.dim)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                LearnMore(title: "About bridges", text: bridgesFooter)
            }
            SettingsGroup("Route", footer: "What the server and the hops before it can see.") {
                MenuRow(page: .anonymity, symbol: "eye.slash.fill", color: .hex(0x64D2FF), title: "Anonymity Report",
                        value: nil)
            }
        }
        .sheet(isPresented: $editingBridges) {
            BridgeLinesSheet { lines in
                bridges = .custom
                bridgesPending = !Bridges.choose(.custom, custom: lines)
            }
        }
        .sheet(isPresented: Binding(get: { changingTor != nil }, set: { if !$0 { changingTor = nil } })) {
            if let toTor = changingTor {
                ConnectionChangeSheet(toTor: toTor, torHistory: toTor ? nil : torHistory) {
                    withAnimation(.snappy) { model.updateSecurity { $0.tor = toTor } }
                }
            }
        }
    }

    /// Said before leaving Tor: how long only Tor has reached the server, and that this can't be taken back.
    private var torHistory: String {
        let security = model.data.security
        let since = security.torFromStart ? "Since you created your account, PULSHADE has"
            : security.torSince.map { "Since \($0.formatted(date: .long, time: .omitted)), PULSHADE has" } ?? "PULSHADE has"
        return since + " only reached the server over Tor. Once the server sees your address, that can't be undone."
    }

    private var bridgesFooter: String {
        let what: String
        switch bridges {
        case .auto: what = "Tries Tor directly, then switches to Snowflake by itself if it can't connect in about 40 seconds."
            + (Bridges.autoUsesSnowflake ? " Using Snowflake now." : "")
        case .off: what = "Bridges help on networks that block Tor. Off connects to Tor directly."
        case .snowflake: what = "Disguises Tor as a video call. Works on most networks."
        case .custom: what = "Your own bridges, such as from bridges.torproject.org. Hardest for a network to block."
        }
        let snowflake = bridges == .snowflake || (bridges == .auto && Bridges.autoUsesSnowflake)
        let stun = snowflake
            ? " Snowflake also contacts other companies' servers directly, outside Tor, so your network can tell it's in use."
            : ""
        return (bridgesPending ? what + " PULSHADE will use them from the next time it opens." : what) + stun
    }

    private var routeText: String {
        guard torLocked || model.data.security.tor else { return "Direct" }
        switch bridges {
        case .off: return "Tor"
        case .auto: return Bridges.autoUsesSnowflake ? "Tor via Snowflake" : "Tor"
        case .snowflake: return "Tor via Snowflake"
        case .custom: return "Tor via your bridges"
        }
    }

    private var connectionFooter: String {
        if model.link == .online { return "Everything is sending normally." }
        if !(torLocked || model.data.security.tor) { return "No connection right now. Messages wait on this iPhone and send by themselves." }
        return "Tor can take a minute or two to connect. Messages wait on this device until it does."
    }

    private var waitingText: String {
        let (count, oldest) = model.waitingToSend
        guard count > 0 else { return "Nothing" }
        let age = oldest.map { " · oldest \(Self.ago($0, suffix: ""))" } ?? ""
        return "\(count)" + age
    }

    private static func dim(_ text: String) -> some View {
        Text(text).font(.system(size: 14)).foregroundStyle(Ink.dim).monospacedDigit()
    }

    private static func ago(_ date: Date?, suffix: String = " ago") -> String {
        guard let date else { return "Not yet" }
        // Clamp before converting: a far-future date would not fit an Int and would trap.
        let seconds = Int(min(max(Date().timeIntervalSince(date), 0), 1_000_000_000_000))
        if seconds < 5 { return "Just now" }
        if seconds < 60 { return "\(seconds) s" + suffix }
        if seconds < 3600 { return "\(seconds / 60) min" + suffix }
        return "\(seconds / 3600) h" + suffix
    }

    /// A line under the Tor row; the detail is under "What Tor does".
    private var torShortFooter: String {
        if torLocked { return "Always on: the server is only reachable over Tor." }
        if model.data.security.tor && localRelay { return "Can't reach a server on your own network." }
        if !model.data.security.tor { return "Off: the server sees your IP address." }
        return "Hides your IP from the server. Slower."
    }

    /// A line under the bridges; the detail is under "About bridges".
    private var bridgesShortFooter: String {
        let what: String
        switch bridges {
        case .auto: what = "Picks a route automatically."
        case .off: what = "Connects to Tor directly."
        case .snowflake: what = "Disguises Tor as a video call."
        case .custom: what = "Your own bridges."
        }
        return bridgesPending ? what + " Applies next time PULSHADE opens." : what
    }

    private var torFooter: String {
        if torLocked { return "PULSHADE's server is only reachable over Tor, so Tor is always on. " + Self.torDelivery }
        if model.data.security.tor && localRelay {
            return "Tor can't reach a server on your own network, so PULSHADE can't connect. Turn Tor off, or use the server's Tor address."
        }
        if !model.data.security.tor {
            return "Off: faster, but the server sees your IP address (or your VPN's) and can tie your personas together by it."
        }
        return "Hides your IP address from the server, separately for each persona. Slower. " + Self.torDelivery
    }

    /// What Tor costs the people who write to you, as the first-run screen says it (`Onboarding`).
    static let torDelivery = "Friends see their messages to you as sent, not delivered, until you open PULSHADE. Notifications are not affected."
}

/// What's waiting on this device to reach the relay: what it is, why it hasn't gone, and who it's for. Nothing here
/// leaves the phone; it's worked out from the outbox each time the page draws.
private struct WaitingToSendView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsScreen(title: "Waiting to send", back: "Network") {
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                let report = model.waitingReport
                VStack(spacing: 22) {
                    if report.kinds.isEmpty {
                        SettingsGroup(footer: "Everything has been sent.") {
                            SettingRow("Waiting") { Self.dim("Nothing") }
                        }
                    } else {
                        group("Why it's waiting", report.reasons,
                              footer: "From the last time each one was tried. They're tried again on their own.")
                        group("What it is", report.kinds, footer: nil)
                        group("Who it's for", report.people,
                              footer: "\(report.mailboxes) \(report.mailboxes == 1 ? "device" : "devices") in all. A friend's old phone that never opens PULSHADE can fill up its inbox.")
                    }
                    SettingsGroup {
                        ActionRow(title: model.retryingRelay ? "Trying…" : "Try again now") { Task { await model.retryRelay() } }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ rows: [(String, Int)], footer: String?) -> some View {
        SettingsGroup(title, footer: footer) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                if i > 0 { RowDivider() }
                SettingRow(row.0) { Self.dim("\(row.1)") }
            }
        }
    }

    private static func dim(_ text: String) -> some View {
        Text(text).font(.system(size: 14)).foregroundStyle(Ink.dim).monospacedDigit()
    }
}

/// Pasting bridge lines someone gave you.
private struct BridgeLinesSheet: View {
    @Environment(\.dismiss) private var dismiss
    var use: (String) -> Void
    @State private var lines = Bridges.customLines

    var body: some View {
        SheetBody(width: 520) {
            VStack(alignment: .leading, spacing: 18) {
                SheetHeader(symbol: "point.3.connected.trianglepath.dotted", title: "Your bridges")
                Text("Paste bridge lines, one per line (webtunnel or Snowflake). Get them from bridges.torproject.org.")
                    .font(.system(size: 14)).foregroundStyle(Ink.dim)
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $lines)
                    .font(.system(size: 12, design: .monospaced))
                    .autocorrectionDisabled()
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .frame(minHeight: 140)
                    .background(Ink.line.opacity(0.4), in: .rect(cornerRadius: 10))
                let usable = Bridges.usable(lines)
                Text(usable == 0 ? "No usable bridges yet" : usable == 1 ? "1 usable bridge" : "\(usable) usable bridges")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(usable == 0 ? .orange : Ink.dim)
                Button("Use these bridges") {
                    use(lines)
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(usable == 0)
            }
        }
    }
}

/// How far Tor has got connecting.
private struct TorProgress: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let progress = Tor.progress
            Text(progress < 0 ? "Couldn't start" : progress >= 100 ? "Connected" : "Connecting… \(progress)%")
                .font(.system(size: 14)).foregroundStyle(progress < 0 ? Color.orange : Ink.dim)
                .monospacedDigit()
        }
    }
}

// MARK: - Account & Recovery

private struct AccountSettings: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var revealCode = false
    @State private var copiedKey = false

    var body: some View {
        SettingsScreen(title: "Account & Recovery") {
            SettingsGroup("Safety number", footer: "Compare it in person with someone to be sure no one is impersonating you.") {
                Text(model.fingerprint.prefix(32).uppercased().chunked(4).joined(separator: " "))
                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                    .foregroundStyle(Ink.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                RowDivider()
                ActionRow(title: copiedKey ? "Copied" : "Copy public key") {
                    copyToClipboard(model.publicKey)
                    withAnimation(.snappy) { copiedKey = true }
                }
            }
            SettingsGroup("Recovery code",
                          footer: "Your recovery code is the only way back into this account. Keep it somewhere safe and offline.") {
                ActionRow(title: revealCode ? "Hide recovery code" : "Show recovery code") {
                    withAnimation(.snappy) { revealCode.toggle() }
                }
                if revealCode {
                    RowDivider()
                    RecoveryCodeGrid(code: model.recoveryCode)
                        .padding(16)
                        .transition(.opacity)
                }
            }
        }
    }
}

/// A small picture of a theme: its background, a message each way and its accent, drawn in its own colours.
private struct ThemeCard: View {
    var theme: Theme
    var selected: Bool
    var action: () -> Void
    @Environment(\.theme) private var current
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                preview
                    .frame(height: 118)
                    .clipShape(.rect(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(selected ? AnyShapeStyle(current.accent) : AnyShapeStyle(Ink.line), lineWidth: selected ? 2 : 1))
                    .shadow(color: selected ? current.accent.opacity(0.3) : .clear, radius: 10)
                    .scaleEffect(hover ? 1.02 : 1)
                HStack(spacing: 5) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13))
                        .foregroundStyle(selected ? AnyShapeStyle(current.accent) : AnyShapeStyle(Ink.faint))
                    Text(theme.name).font(.system(size: 13, weight: .medium)).foregroundStyle(selected ? Ink.text : Ink.dim)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.snappy(duration: 0.25)) { hover = h } }
        .animation(.snappy, value: selected)
        .accessibilityLabel("\(theme.name) theme")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var preview: some View {
        let ink = theme.ink
        return ZStack {
            ink.void
            VStack(alignment: .leading, spacing: 6) {
                Capsule().fill(ink.text.opacity(0.7)).frame(width: 34, height: 5)
                RoundedRectangle(cornerRadius: 7).fill(ink.raised)
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(ink.line))
                    .frame(width: 52, height: 18)
                RoundedRectangle(cornerRadius: 7).fill(theme.gradient)
                    .frame(width: 60, height: 18)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                RoundedRectangle(cornerRadius: 7).fill(ink.raised)
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(ink.line))
                    .frame(width: 40, height: 18)
                Spacer(minLength: 0)
                RoundedRectangle(cornerRadius: 6).fill(ink.surface)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(ink.line))
                    .frame(height: 14)
            }
            .padding(10)
        }
    }
}

/// A glowing pill switch that matches the theme. It draws only the switch: the row beside it shows the title,
/// and the toggle's own label names it for VoiceOver.
struct GlowToggleStyle: ToggleStyle {
    @Environment(\.theme) private var theme

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(configuration.isOn ? AnyShapeStyle(theme.gradient) : AnyShapeStyle(Ink.raised))
                .overlay(Capsule().strokeBorder(configuration.isOn ? .clear : Ink.line))
                .frame(width: 46, height: 26)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 20, height: 20).padding(3)
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                }
                .shadow(color: configuration.isOn ? theme.accent.opacity(0.45) : .clear, radius: 8)
                .animation(.snappy(duration: 0.3), value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityLabel { _ in configuration.label }
        .accessibilityValue(configuration.isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

enum DisguiseKind: String, Identifiable {
    case decoy, panic
    var id: String { rawValue }
}

/// Sets a decoy or panic passcode, with a plain explanation of what it does.
private struct DisguiseSetup: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    let kind: DisguiseKind
    @State private var style = LockStyle.passcode
    @State private var passcode = ""
    @State private var confirm = ""
    @State private var working = false
    @State private var problem: String?
    @State private var shake = 0

    var body: some View {
        SheetBody(width: 420) {
            VStack(spacing: 18) {
                SheetHeader(symbol: kind == .decoy ? "theatermasks.fill" : "flame.circle.fill",
                            title: kind == .decoy ? "Decoy passcode" : "Panic passcode")
                Image(systemName: kind == .decoy ? "theatermasks" : "flame")
                    .font(.system(size: 52, weight: .light))
                    .foregroundStyle(kind == .decoy ? AnyShapeStyle(theme.gradient) : AnyShapeStyle(Color.orange))
                    .symbolEffect(.pulse, isActive: !Platform.reduceMotion)
                Text(branded: kind == .decoy
                     ? "Opens an empty PULSHADE with your name and theme. Your real chats stay hidden."
                     : "Silently erases your real identity and chats, then opens an empty PULSHADE. This can't be undone.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Ink.dim)
                    .multilineTextAlignment(.center)
                    .frame(width: 320)
                LockStylePicker(style: $style, options: LockStyle.forDisguise)
                    .onChange(of: style) { _, _ in passcode = ""; confirm = "" }
                if let length = style.length {
                    PinSetup(length: length, passcode: $passcode, confirm: $confirm, onDone: save)
                } else {
                    PasscodeField(placeholder: "Passcode", text: $passcode, onSubmit: save)
                    PasscodeField(placeholder: "Again", text: $confirm, onSubmit: save)
                        .modifier(Shake(trigger: shake))
                }
                if let problem {
                    ProblemText(problem)
                }
                Button(action: save) {
                    if working { ProgressView().controlSize(.small).tint(Ink.onAccent) } else { Image(systemName: "checkmark") }
                }
                .buttonStyle(GlowButtonStyle(size: 48))
                .disabled(working)
                .accessibilityLabel(working ? "Saving" : "Save")
            }
        }
    }

    private func save() {
        guard style.accepts(passcode), passcode == confirm else {
            problem = style.accepts(passcode) ? "Entries don't match" : style.problem(for: passcode)
            withAnimation(.default) { shake += 1 }
            return
        }
        working = true
        Task {
            do {
                if kind == .decoy { try await model.setDecoy(passcode: passcode) }
                else { try await model.setPanic(passcode: passcode) }
                dismiss()
            } catch AppModel.PasscodeSetupError.inUse {
                problem = "That passcode is already used on this iPhone. Choose a different one."
                withAnimation(.default) { shake += 1 }
            } catch {
                problem = "That couldn't be saved. Try again."
            }
            working = false
        }
    }
}

extension EnvironmentValues {
    /// Pushes a page onto the Me tab's stack, as a `NavigationLink(value:)` would. Pages reached some other way
    /// (`navigationDestination(isPresented:)`) end up below value-pushed ones, so links on them go astray.
    @Entry var openSettingsPage: ((SettingsPage) -> Void)? = nil
}
