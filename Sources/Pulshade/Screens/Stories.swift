import SwiftUI

/// Story palettes for text stories: always dark, always glowing.
enum StoryPalette {
    static let all: [[Color]] = [
        [.hex(0x2EF2C8), .hex(0x6A5CFF)], [.hex(0xFF7A3D), .hex(0x9B1DFF)], [.hex(0x3DB8FF), .hex(0x0B0B40)],
        [.hex(0xB6FF3D), .hex(0x00494A)], [.hex(0xFF5FD2), .hex(0x2B0B4A)], [.hex(0xFFC93D), .hex(0x6A0F3A)],
    ]
    static func gradient(_ i: Int) -> LinearGradient {
        LinearGradient(colors: all[i.wrapped(all.count)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// The Stories tab: your own story first, then each friend with a live one. A tap plays it; the camera at the top adds one.
struct StoriesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var composing = false
    @State private var viewing: StoryReel?
    @State private var pending: Pending?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Stories").font(.system(size: 18, weight: .bold)).foregroundStyle(Ink.text)
                HStack {
                    Spacer()
                    Button { composing = true } label: { Image(systemName: "camera") }
                        .buttonStyle(BarButtonStyle(tint: AnyShapeStyle(theme.accent)))
                        .accessibilityLabel("New story")
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 52)
            ScrollView {
                VStack(spacing: 0) {
                    mine
                    if model.friendStories.isEmpty {
                        Constellation(symbol: "circle.dashed", text: "No stories from friends")
                            .padding(.top, 90)
                    } else {
                        Divider().overlay(Ink.line).padding(.horizontal, 20).padding(.vertical, 8)
                        ForEach(model.friendStories, id: \.author) { entry in friend(entry.author, entry.stories) }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 24)
                .frame(maxWidth: 600)
                .frame(maxWidth: .infinity)
                .animation(.snappy, value: model.friendStories.map(\.author))
            }
            .scrollIndicators(.never)
        }
        .confirms($pending)
        // Each cover on an anchor of its own: two full-screen covers on one view cancel each other out.
        .background { Color.clear.storyCamera(isPresented: $composing) }
        .background {
            Color.clear.viewerCover(item: $viewing) { reel in
                StoryViewer(stories: reel.stories, start: reel.start, following: reel.following, preceding: reel.preceding)
            }
        }
    }

    /// Yours: opens it, or the camera when you have none. Holding it offers each one to delete.
    private var mine: some View {
        let none = model.myStories.isEmpty
        return Button {
            none ? (composing = true)
                : (viewing = StoryReel(stories: model.myStories, following: unseenReels(after: nil)))
        } label: {
            StoryRow(image: model.activeProfile.avatar, seed: model.fingerprint, name: "Your story",
                     detail: model.storyUpload != nil ? "Sending…" : none ? "Add a photo or video" : Self.ago(model.myStories),
                     hasStory: !none, active: !none && model.hasUnviewedStory, uploading: model.storyUpload)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("New story", systemImage: "plus") { composing = true }
            ForEach(model.myStories) { story in
                Button("Delete story from \(story.date.formatted(date: .omitted, time: .shortened))",
                       systemImage: "trash", role: .destructive) {
                    pending = Pending(title: "Delete this story?", message: "It disappears for everyone who can see it.", confirm: "Delete") { model.deleteStory(story.id) }
                }
            }
        }
    }

    private func friend(_ author: String, _ stories: [Story]) -> some View {
        Button {
            viewing = StoryReel(stories: stories, start: stories.firstIndex { !$0.seen } ?? 0,
                                following: unseenReels(after: author), preceding: reels(before: author))
        } label: {
            StoryRow(image: model.contact(author)?.avatar, seed: author, name: model.displayName(author),
                     detail: Self.ago(stories), hasStory: true, active: stories.contains { !$0.seen })
        }
        .buttonStyle(.plain)
    }

    /// When the newest of them was posted: "20 minutes ago".
    private static func ago(_ stories: [Story]) -> String {
        guard let newest = stories.map(\.date).max() else { return "" }
        return Date().timeIntervalSince(newest) < 60 ? "Just now" : newest.formatted(.relative(presentation: .named))
    }

    /// Everyone in the row before `author`, seen or not, your own story first: where a swipe back goes.
    private func reels(before author: String) -> [[Story]] {
        let all = model.friendStories
        let earlier = all.firstIndex { $0.author == author }.map { Array(all[..<$0]) } ?? []
        return (model.myStories.isEmpty ? [] : [model.myStories]) + earlier.map(\.stories)
    }

    /// The row's stories that haven't all been seen, after `author`'s (or all of them, from your own).
    private func unseenReels(after author: String?) -> [[Story]] {
        let all = model.friendStories
        let rest = author.flatMap { a in all.firstIndex { $0.author == a }.map { Array(all[($0 + 1)...]) } } ?? all
        return rest.filter { $0.stories.contains { !$0.seen } }.map(\.stories)
    }
}

struct StoryReel: Identifiable {
    let id = UUID()
    var stories: [Story]
    var start = 0
    /// Whose stories play next when these run out: the people after them in the row who have something unseen.
    var following: [[Story]] = []
    /// The people before them in the row, so a swipe right goes back to them.
    var preceding: [[Story]] = []
}

/// One person on the Stories tab: their picture, ringed while there is something new, their name, and when it was posted.
private struct StoryRow: View {
    var image: Data?
    var seed: String
    var name: String
    var detail: String
    var hasStory: Bool
    var active: Bool
    var uploading: Double?

    var body: some View {
        HStack(spacing: 14) {
            if hasStory || uploading != nil {
                StoryRing(active: active, size: 62, uploading: uploading) {
                    Avatar(image: image, seed: seed, size: 52, showsStory: false)
                }
            } else {
                Avatar(image: image, seed: seed, size: 52, showsStory: false).frame(width: 62, height: 62)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(name).font(.system(size: 17, weight: .semibold)).foregroundStyle(Ink.text).lineLimit(1)
                Text(detail).font(.system(size: 15)).foregroundStyle(Ink.dim).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 80)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// The visible face of a story, shared by the card, the composer preview and the viewer.
/// Story pictures, decoded once. Decoding a photo takes long enough to be felt when it happens as the next story
/// slides in, so the ones either side of the story on screen are decoded ahead, off the main thread.
enum StoryImages {
    private static let cache = NSCache<NSString, PlatformImage>()

    /// Drops every decoded story picture. Called when Pulshade locks, like the other picture caches, so the
    /// process that stays alive for a decoy holds none of the last account's images.
    static func forget() { cache.removeAllObjects() }

    static func image(id: UUID, data: Data) -> PlatformImage? {
        let key = "\(id.uuidString)-\(data.count)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        // A story comes from a contact: a tiny file may declare an enormous picture. Cap it before decoding,
        // like every other received image.
        guard ImageLimits.isReasonable(data) else { return nil }
        #if os(iOS)
        guard let raw = UIImage(data: data) else { return nil }
        let image = raw.preparingForDisplay() ?? raw
        #else
        guard let image = PlatformImage(data: data) else { return nil } // macOS: test build only
        #endif
        cache.setObject(image, forKey: key)
        return image
    }

    static func prefetch(_ story: Story) {
        guard case let .image(data, _) = story.style else { return }
        let id = story.id
        Task.detached(priority: .userInitiated) { _ = image(id: id, data: data) }
    }
}

struct StoryFace: View {
    /// Not there when the face is drawn off-screen for a thumbnail.
    @Environment(AppModel.self) private var model: AppModel?
    var story: Story
    var compact = false
    /// Set while a video story is playing.
    var clip: StoryClip?

    /// A video still arriving says how far it has got, once its first piece is in.
    private var loadingLabel: String {
        let what = if case .image = story.style { "Loading photo" } else { "Loading video" }
        guard let got = model?.clipProgress(of: story.id, persona: story.persona), got.have > 0, got.of > 1 else { return what }
        return "\(what) · \(got.have) of \(got.of)"
    }

    /// Media that was not stored because this device is holding too much already.
    private var mediaMissing: some View {
        VStack(spacing: 10) {
            Text(story.mediaGone == true ? "No longer available" : "Not saved - storage full")
                .font(.system(size: 13, weight: .semibold))
                .multilineTextAlignment(.center)
            if story.mediaGone != true, !compact, let model {
                Button("Get it anyway") { model.getStoryAnyway(story) }
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(.white.opacity(0.18), in: .capsule)
            }
        }
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 28)
    }

    /// A video still on its way: how far it has got, and once it has been asked for, who it is waiting on, with a
    /// way to ask again. Read again every few seconds, since the asking happens out of sight.
    private var waiting: some View {
        TimelineView(.periodic(from: .now, by: 4)) { _ in
            let got = model?.clipProgress(of: story.id, persona: story.persona)
            let started = (got?.have ?? 0) > 0
            let wait = model?.clipWait(of: story)
            VStack(spacing: 8) {
                Text(loadingLabel).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                if !started, let wait, wait.asked {
                    Text("Waiting for \(wait.name) to send it. Pulshade needs to be open on their phone.")
                        .font(.system(size: 12)).multilineTextAlignment(.center).padding(.horizontal, 28)
                    Button("Ask again") { model?.askAgain(for: story) }
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(.white.opacity(0.18), in: .capsule)
                }
            }
            .foregroundStyle(.white.opacity(0.85))
        }
    }

    var body: some View {
        ZStack {
            switch story.style {
            case let .text(text, palette):
                StoryPalette.gradient(palette)
                GenerativeArt(seed: story.id.uuidString).opacity(0.18).blendMode(.overlay)
                Text(text)
                    .font(.system(size: compact ? 20 : 34, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .shadow(color: .black.opacity(0.35), radius: 10)
                    .padding(compact ? 16 : 40)
            case let .image(data, caption):
                Color.black
                let shown = model?.storyData(for: story) ?? data
                if story.mediaDropped == true {
                    mediaMissing
                } else if !shown.isEmpty, let img = StoryImages.image(id: story.id, data: shown) {
                    Image(platformImage: img).resizable().scaledToFill()
                } else if story.mediaFile != nil {
                    Text("Media unavailable")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                } else {
                    // Still arriving: it shows as soon as the picture is in.
                    VStack(spacing: 10) {
                        ProgressView().tint(.white)
                        if !compact { waiting }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(loadingLabel)
                }
                if !caption.isEmpty { StoryCaption(text: caption, compact: compact) }
            case let .video(data, caption):
                Color.black
                let shown = model?.storyData(for: story) ?? data
                if story.mediaDropped == true {
                    mediaMissing
                } else if let clip {
                    LayerView(layer: clip.layer).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !shown.isEmpty {
                    StoryPoster(data: shown, key: "\(story.id.uuidString)-\(shown.count)")
                } else if story.mediaFile != nil {
                    Text("Media unavailable")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                } else {
                    // Still arriving: it plays as soon as the last piece is in.
                    VStack(spacing: 10) {
                        ProgressView().tint(.white)
                        if !compact { waiting }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(loadingLabel)
                }
                if !caption.isEmpty { StoryCaption(text: caption, compact: compact) }
            }
        }
        .clipped()
    }
}

struct StoryCaption: View {
    var text: String
    var compact: Bool

    var body: some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: compact ? 13 : 18, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.black.opacity(0.45), in: .capsule)
                .padding(.bottom, compact ? 36 : 60)
        }
    }
}

// MARK: - Composer

/// Writes a new story, or edits one you posted: its words, who sees it and how long it lasts.
struct StoryComposer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var text = ""
    @State private var palette = 0
    @State private var image: Data?
    /// A recorded or picked clip, not yet compressed. Held in memory only.
    @State private var clip: MemoryClip?
    /// Zoom recorded with the clip, for cameras that couldn't zoom for real.
    @State private var clipZoom = ZoomTrack.none
    @State private var clipPreview: ClipPreview?
    /// Where a clip sits in the story's frame: it starts fitted whole, and pinch, drag and the button change it. The
    /// box is what the preview and the export read it from.
    @State private var framing = StoryFraming.fill
    @State private var framingBox = FramingBox()
    @State private var sourceSize: CGSize?
    @State private var framingBase: StoryFraming?
    @State private var filter = StoryFilter.none
    /// The photo with the look applied, for the preview.
    @State private var looked: Data?
    @State private var exporting = false
    /// The parts of a video being made and posted. Closing the editor stops it after the part under way.
    @State private var exportTask: Task<Void, Never>?
    /// How long the picked clip is, up to five minutes, and which part is being made when it is cut into several.
    @State private var clipSeconds = 0.0
    @State private var partMaking = 0
    @State private var failure: String?
    @State private var audience: StoryAudience = .everyone
    @State private var lifetime = StoryLifetime.day.rawValue
    /// A video story plays again from the start when it ends, until the viewer moves on.
    @State private var loops = false
    @State private var choosingAudience = false
    /// Text placed on the picture, clip or colours, and the piece being worked on.
    @State private var overlays: [StoryTextOverlay] = []
    /// The piece being typed, and the one pinch and twist act on (the last touched).
    @State private var typing: UUID?
    @State private var active: UUID?
    @State private var choosingSettings = false
    @State private var seed = UUID().uuidString
    /// A piece of text or the clip is being held: the buttons step aside.
    @State private var interacting = false
    /// The story's frame on screen. It ignores the keyboard, so typing never shrinks the picture behind.
    @State private var canvasSize = CGSize.zero
    /// The part of the clip that is kept.
    @State private var trim = StoryTrim()
    /// The clip's framing settling after a pinch or the fill button, and whether it last clicked onto fill or fit.
    @State private var settling: Task<Void, Never>?
    @State private var zoomSnapped = false
    @State private var turnSnapped = false
    /// Light and colour, and the crop, straighten, turn and flip (see `StoryLook`).
    @State private var adjust = StoryAdjust()
    @State private var crop = StoryCrop()
    /// Which backdrop fills the frame around the picture, counted through `backdrops`.
    @State private var backdropChoice = 0
    /// Two colours taken from the photo, for its default backdrop.
    @State private var photoColours: [StoryRGB]?
    /// The look, read by the video preview for every frame.
    @State private var lookBox = LookBox()
    /// The photo's place on the canvas, followed live by the photo alone while a finger moves it.
    @State private var live = LiveFraming()
    /// A clip's shape the right way up, before any crop.
    @State private var clipUpright: CGSize?
    /// The tool open over the editor, if any.
    @State private var tool: EditTool?
    @State private var adjustTool = StoryAdjust.Tool.brightness
    /// The whole picture for the crop screen, the right way up and uncut.
    @State private var cropSource: PlatformImage?
    /// The crop changed: the picture goes back to fitting the frame once its new shape is known.
    @State private var refit = false
    /// The photo decoded once, small enough to redraw quickly, and the renders of it, one at a time with the newest next.
    @State private var previewBase: CGImage?
    @State private var previewBaseKey = 0
    @State private var renderer = LatestRender()
    /// A paused clip redrawn once a run of changes stops, not for every one.
    @State private var redrawTask: Task<Void, Never>?
    private enum EditTool { case crop, adjust }
    /// The story being edited, if this isn't a new one.
    private var editing: Story?
    /// After posting, so the camera behind closes too.
    var posted: () -> Void = {}

    init(image: Data? = nil, clip: MemoryClip? = nil, zoom: ZoomTrack = .none, filter: StoryFilter = .none, posted: @escaping () -> Void = {}) {
        _image = State(initialValue: image)
        _clip = State(initialValue: clip)
        _clipZoom = State(initialValue: zoom)
        _filter = State(initialValue: filter)
        self.posted = posted
    }

    init(editing story: Story) {
        editing = story
        switch story.style {
        case let .text(text, palette):
            _text = State(initialValue: StoryText.clipped(text))
            _palette = State(initialValue: palette)
        case let .image(data, caption):
            _image = State(initialValue: data)
            _text = State(initialValue: StoryText.clipped(caption))
        case let .video(_, caption):
            _text = State(initialValue: StoryText.clipped(caption))
        }
        _audience = State(initialValue: story.shownTo)
        _lifetime = State(initialValue: story.lifetime ?? StoryLifetime.day.rawValue)
        _loops = State(initialValue: story.loops == true)
    }

    /// Whether this is a video, new or being edited: the only kind a loop applies to.
    private var isVideoStory: Bool { clip != nil || isVideoEdit }

    /// Whether the picture or clip can still change its look (a posted story keeps the one it was posted with).
    private var canFilter: Bool { editing == nil && (image != nil || clip != nil) }

    private var preview: Story {
        // A posted story keeps its picture or clip, wherever that is kept.
        if let editing {
            var shown = Story(id: editing.id, author: "me", style: .text(text.isEmpty ? "✦" : text, palette: palette))
            shown.mediaFile = editing.mediaFile
            switch editing.style {
            case let .image(photo, _): shown.style = .image(photo, caption: text)
            case let .video(clip, _): shown.style = .video(clip, caption: text)
            case .text: break
            }
            return shown
        }
        return Story(id: UUID(), author: "me",
                     style: (looked ?? image).map { .image($0, caption: text) } ?? .text(text.isEmpty ? "✦" : text, palette: palette))
    }

    var body: some View {
        Group {
            if editing == nil { creator } else { legacyBody }
        }
        .onAppear {
            guard editing == nil else { return }
            audience = model.storyChoice.audience
            lifetime = model.storyChoice.lifetime
            startTyping()
        }
        .onChange(of: image == nil && clip == nil) { _, plain in if plain { startTyping() } }
        .task(id: clip?.id) {
            // How the clip is shaped first, so it opens fitted whole rather than jumping from filled to fitted.
            sourceSize = nil
            clipUpright = nil
            trim = StoryTrim()
            if let clip, editing == nil, let size = await StoryVideo.uprightSize(of: clip) {
                clipUpright = size
                let shaped = crop.outputSize(of: size)
                sourceSize = shaped
                setFraming(.fit(source: shaped, frame: StoryVideo.size))
            } else if clip != nil {
                setFraming(.fill)
            }
            openClip()
            if let clip {
                clipSeconds = await StoryVideo.fullDuration(of: clip)
                trim = .whole(clipSeconds)
                clipPreview?.play(trim)
            }
        }
        .task(id: LookKey(filter: filter, adjust: adjust, crop: crop, image: image?.count ?? 0)) { await look() }
        .onChange(of: currentLook, initial: true) { _, new in
            lookBox.value = new
            redrawTask?.cancel()
            redrawTask = Task {
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
                clipPreview?.redraw()
            }
        }
        .onDisappear {
            // Closed by a lock: what was being made stops. Behind the cover the same account is still open, and it carries on.
            if !model.covered { stopExport() }
            settling?.cancel()
            clipPreview?.close()
            clip = nil
        }
    }

    private var legacyBody: some View {
        legacyContent
            .sheet(isPresented: $choosingAudience) { StoryAudiencePicker(audience: $audience) }
    }

    private var legacyContent: some View {
        SheetBody(width: 440) {
            VStack(spacing: 18) {
                SheetHeader(symbol: "circle.dashed.inset.filled", title: "Edit story")
                face
                    .frame(width: 260, height: 400)
                    .clipShape(.rect(cornerRadius: 26))
                    .animation(.smooth, value: palette)
                    .animation(.smooth, value: image)
                if let note = partsNote {
                Text(exporting ? "Preparing part \(partMaking) of \(partCount)…" : note)
                    .font(.system(size: 13)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6).background(.black.opacity(0.5), in: .capsule)
            }
            if canReframe {
                Text("Pinch to resize · Drag to move")
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.75))
            }
            if canFilter { FilterDots(filter: $filter) }

                if image == nil && clip == nil && !isVideoEdit {
                    HStack(spacing: 10) {
                        ForEach(0..<StoryPalette.all.count, id: \.self) { i in
                            Circle().fill(StoryPalette.gradient(i))
                                .frame(width: 28, height: 28)
                                .overlay(Circle().strokeBorder(.white, lineWidth: palette == i ? 2.5 : 0))
                                .scaleEffect(palette == i ? 1.15 : 1)
                                .onTapGesture { withAnimation(.snappy) { palette = i } }
                                .accessibilityElement()
                                .accessibilityLabel("Background colours \(i + 1)")
                                .accessibilityAddTraits(palette == i ? [.isButton, .isSelected] : .isButton)
                        }
                    }
                }

                TextField(image == nil && clip == nil && !isVideoEdit ? "Say something" : "Caption", text: $text)
                    .textFieldStyle(PulseFieldStyle())
                    .autocorrectionDisabled()
                    .onChange(of: text) { _, new in
                        if new.count > StoryText.maxLength { text = StoryText.clipped(new) }
                    }
                if text.count > 1_800 {
                    Text("\(text.count)/\(StoryText.maxLength)")
                        .font(.system(size: 11))
                        .foregroundStyle(Ink.faint)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }

                SettingsGroup {
                    Button { choosingAudience = true } label: {
                        SettingRow("Who can see it", symbol: "person.2") {
                            Text(model.summary(of: audience)).font(.system(size: 14)).foregroundStyle(Ink.faint).lineLimit(1)
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.faint)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    RowDivider(inset: 52)
                    SettingRow("Lasts", symbol: "clock") {
                        Picker("", selection: $lifetime) {
                            ForEach(StoryLifetime.allCases) { Text($0.label).tag($0.rawValue) }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                    }
                    if isVideoStory {
                        RowDivider(inset: 52)
                        SettingRow("Loop", symbol: "repeat") { Toggle("", isOn: $loops).labelsHidden() }
                    }
                }

                if let failure {
                    Text(failure).font(.system(size: 13)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
                }

                HStack(spacing: 12) {
                    if editing == nil {
                        if image != nil || clip != nil {
                            Button { withAnimation { image = nil; clip = nil; looked = nil; filter = .none } } label: { Image(systemName: "textformat") }
                                .buttonStyle(IconButtonStyle(size: 46))
                                .disabled(exporting)
                                .accessibilityLabel("Write a text story instead")
                        } else {
                            StoryMediaPicker(picked: { kind in
                                withAnimation {
                                    switch kind {
                                    case let .photo(data): image = data
                                    case let .clip(picked, zoom): clip = picked; clipZoom = zoom
                                    }
                                }
                            }) {
                                Image(systemName: "photo.fill")
                            }
                            .buttonStyle(IconButtonStyle(size: 46))
                            .accessibilityLabel("Choose a photo or video")
                        }
                    }
                    Button { post() } label: {
                        if exporting {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: editing == nil ? "arrow.up" : "checkmark")
                        }
                    }
                    .buttonStyle(GlowButtonStyle(size: 46))
                    .disabled(exporting || !canPost)
                    .accessibilityLabel(exporting ? "Preparing video" : editing == nil ? "Post" : "Save")
                }
            }
        }
    }


    // MARK: New story

    /// The biggest 9:16 frame that fits.
    private func fit(_ size: CGSize) -> CGSize {
        let width = max(min(size.width, size.height * 9 / 16), 1)
        return CGSize(width: width, height: width * 16 / 9)
    }

    private func addText() {
        // New text starts like the last piece, so a few lines match without fiddling.
        var item = StoryTextOverlay()
        if let last = overlays.last(where: { !$0.isEmpty }) {
            item.color = last.color; item.face = last.face; item.backed = last.backed; item.size = last.size
        }
        withAnimation(.snappy(duration: 0.2)) { overlays.append(item) }
        active = item.id
        typing = item.id
    }

    /// The editor: the story full screen with text on it, controls floating over the edges.
    private var creator: some View {
        GeometryReader { geo in
            let canvas = fit(geo.size)
            ZStack {
                Color.black.ignoresSafeArea()
                ZStack {
                    baseFace
                        .frame(width: canvas.width, height: canvas.height)
                        .modifier(OptionalFilterSwipe(filter: $filter, enabled: canFilter && typing == nil))
                    StoryOverlayCanvas(items: $overlays, active: $active, typing: $typing, interacting: $interacting,
                                       canvas: canvas, media: mediaHandle(canvas: canvas), swipe: swipeAction, add: addText)
                }
                .frame(width: canvas.width, height: canvas.height)
                .clipShape(.rect(cornerRadius: 0))

                if tool == .adjust {
                    VStack {
                        Spacer()
                        StoryAdjustPanel(adjust: $adjust, tool: $adjustTool) { withAnimation(.snappy) { tool = nil } }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if typing == nil && !interacting {
                    VStack {
                        HStack(spacing: 8) {
                            floating("xmark", label: "Close") { stopExport(); dismiss() }
                            Spacer()
                            floating("textformat", label: "Add text") { addText() }
                            if hasMedia {
                                floating("crop.rotate", label: "Crop and straighten") { openCrop() }
                                    .disabled(exporting)
                                floating("slider.horizontal.3", label: "Adjust") { withAnimation(.snappy) { tool = .adjust } }
                                    .disabled(exporting)
                                floating("paintpalette", label: "Change the background") { nextBackdrop() }
                                    .disabled(exporting)
                            }
                            if hasMedia, sourceSize != nil {
                                floating(isFilled ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                         label: isFilled ? "Fit the whole picture" : "Fill the screen") { toggleFill(canvas: canvas) }
                                    .disabled(exporting)
                            }
                        }
                        .padding(.horizontal, 14).padding(.top, 6)
                        Spacer()
                        bottomControls
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .transition(.opacity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        // The keyboard covers the picture rather than squeezing it: text kept its place and size while typing.
        .ignoresSafeArea(.keyboard)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { canvasSize = fit($0) }
        .overlay {
            if typing != nil, canvasSize.width > 0 {
                StoryTypingOverlay(items: $overlays, typing: $typing, canvasWidth: canvasSize.width)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .animation(.snappy(duration: 0.2), value: typing)
        .animation(.easeOut(duration: 0.18), value: interacting)
        .sheet(isPresented: $choosingSettings) { settingsSheet }
        .overlay {
            if tool == .crop, let cropSource {
                StoryCropTool(source: cropSource, draft: crop, done: { new in
                    withAnimation(.snappy) { tool = nil }
                    guard new != crop else { return }
                    crop = new
                    // The backdrop's colours come from what's kept now.
                    photoColours = nil
                    refit = image != nil
                    if let clipUpright {
                        // A clip's new shape is known at once.
                        let shaped = new.outputSize(of: clipUpright)
                        sourceSize = shaped
                        refit = false
                        setFraming(.fit(source: shaped, frame: StoryVideo.size))
                    }
                }, cancel: { withAnimation(.snappy) { tool = nil } })
                .transition(.opacity)
            }
        }
    }

    // MARK: Picture tools

    private var hasMedia: Bool { editing == nil && (image != nil || clip != nil) }

    /// What can go behind the picture, in turn: the photo's own colours first (for a photo), then a blurred copy of
    /// it, black and white.
    private var backdrops: [StoryBackdrop] {
        var all: [StoryBackdrop] = []
        // A photo's own colours are always first, a plain dark grey until they're known, so a choice made meanwhile
        // doesn't move when they arrive.
        if image != nil {
            all.append(photoColours.flatMap { $0.count == 2 ? .gradient($0[0], $0[1]) : nil } ?? .solid(StoryRGB(r: 0.12, g: 0.12, b: 0.14)))
        }
        return all + [.blur, .solid(.black), .solid(.white)]
    }

    private var backdrop: StoryBackdrop { backdrops[backdropChoice % backdrops.count] }

    private var currentLook: StoryLook { StoryLook(filter: filter, adjust: adjust, crop: crop, backdrop: backdrop) }

    private func nextBackdrop() {
        Haptics.tick()
        withAnimation(.easeInOut(duration: 0.2)) { backdropChoice = (backdropChoice + 1) % backdrops.count }
    }

    /// Opens the crop screen on the whole picture: the photo itself, or the clip's first kept frame.
    private func openCrop() {
        if let image {
            let data = image
            Task {
                let made: CGImage? = await Task.detached(priority: .userInitiated) {
                    guard let source = StoryCanvas.source(data, maxSide: 1600) else { return nil }
                    return StoryFilter.context.createCGImage(source, from: source.extent)
                }.value
                guard let made else { return }
                cropSource = .from(cgImage: made)
                withAnimation(.snappy) { tool = .crop }
            }
        } else if let clip {
            let at = trim.start
            Task {
                guard let poster = await StoryVideo.poster(of: clip, at: at) else { return }
                cropSource = .from(cgImage: poster)
                withAnimation(.snappy) { tool = .crop }
            }
        }
    }

    /// A sideways swipe on empty space: the next look for a photo, the next colours for a text story.
    private var swipeAction: ((Int) -> Void)? {
        if clip != nil { return nil }
        if canFilter { return { d in Haptics.tick(); filter = filter.shifted(by: d) } }
        if image == nil {
            return { d in
                Haptics.tick()
                let count = StoryPalette.all.count
                withAnimation(.snappy) { palette = (palette + d + count) % count }
            }
        }
        return nil
    }

    private func floating(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(.black.opacity(0.4), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var bottomControls: some View {
        VStack(spacing: 12) {
            if let failure {
                Text(failure).font(.system(size: 13)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6).background(.black.opacity(0.5), in: .capsule)
            }
            if exporting, partCount > 1 {
                Text("Preparing part \(partMaking) of \(partCount)…")
                    .font(.system(size: 13)).foregroundStyle(.white).monospacedDigit()
                    .padding(.horizontal, 12).padding(.vertical, 6).background(.black.opacity(0.5), in: .capsule)
            }
            if let clip, clipSeconds > 0, editing == nil {
                StoryTrimBar(clip: clip, duration: clipSeconds, trim: $trim, preview: clipPreview)
                    .padding(.horizontal, 14)
                    .disabled(exporting)
                    .opacity(exporting ? 0.5 : 1)
            }
            if canFilter { FilterDots(filter: $filter) }
            if image == nil && clip == nil {
                HStack(spacing: 12) {
                    ForEach(0..<StoryPalette.all.count, id: \.self) { i in
                        Circle().fill(StoryPalette.gradient(i))
                            .frame(width: 26, height: 26)
                            .overlay(Circle().strokeBorder(.white, lineWidth: palette == i ? 2.5 : 0))
                            .scaleEffect(palette == i ? 1.15 : 1)
                            .onTapGesture { withAnimation(.snappy) { palette = i } }
                            .accessibilityElement()
                            .accessibilityLabel("Background colours \(i + 1)")
                            .accessibilityAddTraits(palette == i ? [.isButton, .isSelected] : .isButton)
                    }
                }
            }
            HStack(spacing: 10) {
                if image != nil || clip != nil {
                    floating("textformat.abc", label: "Write a text story instead") {
                        withAnimation {
                            image = nil; clip = nil; looked = nil; filter = .none
                            adjust = StoryAdjust(); crop = StoryCrop(); sourceSize = nil; photoColours = nil; backdropChoice = 0
                            refit = false; previewBase = nil; live.value = .fill
                        }
                    }
                    .disabled(exporting)
                } else {
                    StoryMediaPicker(picked: { kind in
                        withAnimation {
                            switch kind {
                            case let .photo(data): image = data
                            case let .clip(picked, zoom): clip = picked; clipZoom = zoom
                            }
                        }
                    }) {
                        Image(systemName: "photo.fill")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 40, height: 40).background(.black.opacity(0.4), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Choose a photo or video")
                }
                Spacer()
                Button { choosingSettings = true } label: {
                    Label(model.summary(of: audience), systemImage: "person.2.fill")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        .padding(.horizontal, 14).frame(height: 40)
                        .background(.black.opacity(0.4), in: .capsule)
                }
                .buttonStyle(.plain)
                Button { post() } label: {
                    if exporting { ProgressView().controlSize(.small).tint(.white) } else { Image(systemName: "arrow.up") }
                }
                .buttonStyle(GlowButtonStyle(size: 44))
                .disabled(exporting || !canPost)
                .accessibilityLabel(exporting ? "Preparing video" : "Post")
            }
            .padding(.horizontal, 14)
        }
        .padding(.bottom, 8)
    }

    /// Who can see it and how long it lasts, one tap from the editor.
    private var settingsSheet: some View {
        SheetBody(width: 420) {
            VStack(spacing: 18) {
                SheetHeader(symbol: "person.2.fill", title: "Share story")
                SettingsGroup {
                    Button { choosingAudience = true } label: {
                        SettingRow("Who can see it", symbol: "person.2") {
                            Text(model.summary(of: audience)).font(.system(size: 14)).foregroundStyle(Ink.faint).lineLimit(1)
                            Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.faint)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    RowDivider(inset: 52)
                    SettingRow("Lasts", symbol: "clock") {
                        Picker("", selection: $lifetime) {
                            ForEach(StoryLifetime.allCases) { Text($0.label).tag($0.rawValue) }
                        }
                        .pickerStyle(.menu).labelsHidden().fixedSize()
                    }
                    if isVideoStory {
                        RowDivider(inset: 52)
                        SettingRow("Loop", symbol: "repeat") { Toggle("", isOn: $loops).labelsHidden() }
                    }
                }
            }
        }
        .presentationDetents([.medium])
        .sheet(isPresented: $choosingAudience) { StoryAudiencePicker(audience: $audience) }
    }

    /// Whether there's something to post: text on a colour, a picture or a clip, or an edit.
    private var canPost: Bool {
        if editing != nil { return image != nil || isVideoEdit || !text.trimmingCharacters(in: .whitespaces).isEmpty }
        return image != nil || clip != nil || overlays.contains { !$0.isEmpty }
    }

    /// A story of only colours and words opens with a line of text ready to type, in the middle.
    private func startTyping() {
        guard editing == nil, image == nil, clip == nil, overlays.allSatisfy(\.isEmpty) else { return }
        var first = StoryTextOverlay()
        first.size = 0.1
        overlays = [first]
        active = first.id
        typing = first.id
    }

    @ViewBuilder private var baseFace: some View {
        if clip != nil, let clipPreview {
            ZStack {
                Color.black
                LayerView(layer: clipPreview.layer)
            }
            .accessibilityLabel("Video preview")
        } else if clip != nil {
            Color.black.overlay { ProgressView().tint(.white) }
        } else if image != nil, let shown = looked, let img = PlatformImage.checked(shown), let size = sourceSize {
            StoryPhotoStage(image: img, source: size, backdrop: backdrop, live: live, canvas: canvasSize)
        } else if image != nil {
            Color.black.overlay { ProgressView().tint(.white) }
        } else {
            StoryTextBackdrop(palette: palette, seed: seed)
        }
    }

    private var isVideoEdit: Bool {
        if let editing, case .video = editing.style { return true }
        return false
    }

    @ViewBuilder private var face: some View {
        if clip != nil, let clipPreview {
            ZStack {
                Color.black
                LayerView(layer: clipPreview.layer)
                if !text.isEmpty { StoryCaption(text: text, compact: false) }
            }
            .accessibilityLabel("Video preview")
        } else if clip != nil {
            Color.black.overlay { ProgressView().tint(.white) }
        } else {
            StoryFace(story: preview)
        }
    }

    private func openClip() {
        clipPreview?.close()
        clipPreview = nil
        guard let clip else { clipSeconds = 0; return }
        lookBox.value = currentLook
        clipPreview = ClipPreview(clip: clip, filter: filter, zoom: clipZoom, framing: framingBox, trim: trim.length > 0 ? trim : nil,
                                  look: lookBox)
    }

    private func setFraming(_ new: StoryFraming) {
        settling?.cancel()
        framing = new
        show(new)
    }

    /// Where the picture is now, for the video preview (read each frame) and the photo (redrawn alone).
    private func show(_ value: StoryFraming) {
        framingBox.value = value
        if image != nil { live.value = value }
    }

    /// Whether a pinch or drag on the picture moves a clip. Touches on text move the text instead.
    private var canReframe: Bool { hasMedia && typing == nil && tool == nil && !exporting && sourceSize != nil }

    private var isFilled: Bool { framing.zoom >= 0.999 }

    private func toggleFill(canvas: CGSize) {
        guard let size = sourceSize else { return }
        settle(to: isFilled && framing.angle == 0 ? .fit(source: size, frame: StoryVideo.size) : .fill)
    }

    /// Pinch and drag on the clip, given to the text layer so the two share one set of touches.
    private func mediaHandle(canvas: CGSize) -> StoryMediaHandle? {
        guard canReframe, let size = sourceSize else { return nil }
        return StoryMediaHandle(
            began: {
                settling?.cancel()
                framingBase = framingBox.value
                zoomSnapped = false
                turnSnapped = false
            },
            changed: { value in reframe(value, canvas: canvas, source: size) },
            ended: {
                framingBase = nil
                // A full twist is upright: brought round first, so settling doesn't spin it back.
                var now = framingBox.value
                now.angle = StoryFraming.wrapped(now.angle)
                show(now)
                settle(to: now.loose(fit: fitNow))
            })
    }

    /// Follows the fingers, Instagram-style: the spot under them stays under them as they pinch and twist, and the picture
    /// can be made smaller than the frame, larger, turned, and moved anywhere its middle stays on the frame. Fill, fit,
    /// upright and the centre lines click into place. Past the size limits and the edges it stretches, and settles back on
    /// letting go. Only what the preview reads is changed while moving, so the editor itself isn't redrawn for every touch.
    private func reframe(_ value: TransformValue, canvas: CGSize, source: CGSize) -> (x: Bool, y: Bool) {
        let base = framingBase ?? framingBox.value
        let frame = StoryVideo.size
        let w = max(canvas.width, 1), h = max(canvas.height, 1)
        let fit = StoryFraming.fitZoom(source: source, frame: frame)
        var zoom = base.zoom * value.scale
        let snapZoom: CGFloat? = abs(zoom - 1) < 0.04 ? 1 : fit < 0.999 && abs(zoom - fit) < 0.03 ? fit : nil
        if let snapZoom, value.fingers > 1 {
            if !zoomSnapped { Haptics.snap() }
            zoom = snapZoom
        }
        zoomSnapped = snapZoom != nil && value.fingers > 1
        zoom = exp(RubberBand.clamp(log(max(zoom, 0.01)), log(StoryFraming.lowest(fit: fit))...log(StoryFraming.mostZoom), span: 0.2))
        // The turn, clicking onto upright and the quarters.
        var angle = base.angle
        if value.fingers > 1 {
            let (turned, snapped) = StoryOverlayCanvas.snapTurn(Double(base.angle) + value.rotation)
            if snapped, !turnSnapped { Haptics.snap() }
            turnSnapped = snapped
            angle = CGFloat(turned)
        }
        // The picture's middle, carried round the point the fingers started on as it grows and turns.
        let k = zoom / max(base.zoom, 0.001), turn = angle - base.angle
        let p = CGPoint(x: value.location.x - value.translation.width, y: value.location.y - value.translation.height)
        let c = CGPoint(x: w / 2 + base.dx * w, y: h / 2 + base.dy * h)
        let v = CGPoint(x: (c.x - p.x) * k, y: (c.y - p.y) * k)
        let moved = CGPoint(x: p.x + v.x * cos(turn) - v.y * sin(turn) + value.translation.width,
                            y: p.y + v.x * sin(turn) + v.y * cos(turn) + value.translation.height)
        var next = StoryFraming(zoom: zoom, dx: (moved.x - w / 2) / w, dy: (moved.y - h / 2) / h, angle: angle)
        let lineX = abs(next.dx) < 0.012, lineY = abs(next.dy) < 0.012
        if lineX { next.dx = 0 }
        if lineY { next.dy = 0 }
        next.dx = RubberBand.clamp(next.dx, -0.5...0.5, span: 0.08)
        next.dy = RubberBand.clamp(next.dy, -0.5...0.5, span: 0.08)
        show(next)
        return (lineX, lineY)
    }

    /// Eases the clip's framing to `target` over a moment, a step for each frame of the screen.
    private func settle(to target: StoryFraming) {
        settling?.cancel()
        let from = framingBox.value
        framing = target
        guard from != target, !reduceMotion else { show(target); return }
        settling = Task { @MainActor in
            let steps = 16
            for n in 1...steps {
                try? await Task.sleep(for: .milliseconds(16))
                if Task.isCancelled { return }
                let t = Double(n) / Double(steps)
                let e = CGFloat(1 - pow(1 - t, 3))
                show(StoryFraming(zoom: from.zoom + (target.zoom - from.zoom) * e,
                                  dx: from.dx + (target.dx - from.dx) * e,
                                  dy: from.dy + (target.dy - from.dy) * e,
                                  angle: from.angle + (target.angle - from.angle) * e))
            }
            show(target)
        }
    }

    /// How many stories the clip becomes, and what to tell the person about it.
    private var partCount: Int { StoryVideo.parts(of: trim.length > 0 ? trim.length : clipSeconds) }
    private var partsNote: String? {
        guard partCount > 1 else { return nil }
        return "Posts as \(partCount) stories of 15 seconds" + (clipSeconds >= StoryVideo.longestSeconds ? " (the first 5 minutes)" : "")
    }

    /// The photo cut, adjusted and given its look, for the preview, with two of its colours for the backdrop. The first
    /// time (and after a new crop) it opens fitted whole in the frame, over its colours.
    private func look() async {
        guard let image, editing == nil else { looked = nil; return }
        let wanted = StoryLook(filter: filter, adjust: adjust, crop: crop)
        // One render at a time: while one runs, only the newest change waits for it, so a slider never piles them up.
        renderer.run { await renderPreview(image, wanted) }
    }

    private func renderPreview(_ image: Data, _ wanted: StoryLook) async {
        if previewBase == nil || previewBaseKey != image.count {
            let base = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let source = StoryCanvas.source(image, maxSide: 1400) else { return nil }
                return StoryFilter.context.createCGImage(source, from: source.extent)
            }.value
            previewBase = base
            previewBaseKey = image.count
        }
        guard let base = previewBase else { return }
        let made = await Task.detached(priority: .userInitiated) { StoryCanvas.preview(base: base, look: wanted) }.value
        // The photo was changed meanwhile (a text story instead, say): nothing to show.
        guard self.image == image, let made, let shown = PlatformImage(data: made.jpeg), let cg = shown.cgImageValue else { return }
        let first = looked == nil
        if photoColours == nil, let c = made.colours { photoColours = [c.0, c.1] }
        let size = CGSize(width: cg.width, height: cg.height)
        let reshaped = sourceSize.map { abs($0.width / $0.height - size.width / size.height) > 0.001 } ?? true
        sourceSize = size
        looked = made.jpeg
        if first || refit || reshaped {
            refit = false
            setFraming(.fit(source: size, frame: StoryVideo.size))
        }
    }

    /// The zoom at which the whole picture shows, the lower end of what the editor allows for a panorama.
    private var fitNow: CGFloat { sourceSize.map { StoryFraming.fitZoom(source: $0, frame: StoryVideo.size) } ?? 1 }

    /// The account and persona a story goes out from. Making a long video takes minutes; if another account was opened
    /// meanwhile (or none is open), the rest isn't posted, or it would go to that one's contacts.
    private struct Poster: Equatable { var account: String?; var persona: UUID? }
    private var whoPosts: Poster { Poster(account: model.identity?.fingerprint, persona: model.activePersona) }

    private func post() {
        if let editing {
            model.editStory(editing.id, style: preview.style, audience: audience, lifetime: lifetime, loops: loops)
            finish()
        } else if let clip {
            exporting = true
            failure = nil
            settling?.cancel()
            let look = filter, track = clipZoom, placed = framing.loose(fit: fitNow), kept = trim, edit = currentLook
            let words = StoryOverlayRender.text(overlays), here = whoPosts
            exportTask = Task {
                // The kept part goes up as several stories, in order, each 15 seconds. The parts share a size budget,
                // since every contact receives every one of them.
                let total = await StoryVideo.fullDuration(of: clip)
                let pieces = (kept.length > 0 ? kept : .whole(total)).parts
                let parts = pieces.count
                let budget = StoryVideo.budget(parts: parts)
                var posted = 0
                do {
                    for (part, piece) in pieces.enumerated() {
                        // Closed while it was being made: what's posted stays, nothing more goes, and the camera stays.
                        if Task.isCancelled { exporting = false; return }
                        partMaking = part + 1
                        let data = try await StoryVideo.export(from: clip, filter: look, zoom: track, maxBytes: budget,
                                                               maxSeconds: piece.seconds, text: words, from: piece.start, framing: placed,
                                                               look: edit)
                        if Task.isCancelled || whoPosts != here { exporting = false; return }
                        model.postStory(.video(data, caption: ""), audience: audience, lifetime: lifetime, loops: loops)
                        posted += 1
                    }
                    exporting = false
                    finish()
                } catch {
                    exporting = false
                    let why = (error as? LocalizedError)?.errorDescription ?? "The video couldn't be prepared."
                    // Parts already up stay up; say so, so the same video isn't posted again from the top by mistake.
                    failure = posted > 0 ? "\(posted) of \(parts) parts are posted. \(why)" : why
                }
            }
        } else if let image {
            // Drawn as it looks in the editor: cut, adjusted, given its look, placed on its backdrop, the words on top.
            exporting = true
            failure = nil
            settling?.cancel()
            let words = StoryOverlayRender.text(overlays), edit = currentLook, placed = framing.loose(fit: fitNow), here = whoPosts
            exportTask = Task {
                let made = await Task.detached(priority: .userInitiated) {
                    StoryCanvas.photo(image, look: edit, framing: placed, text: words)
                }.value
                exporting = false
                guard !Task.isCancelled, whoPosts == here else { return }
                guard let made else { failure = "That photo couldn't be used. Try another photo."; return }
                model.postStory(.image(made, caption: ""), audience: audience, lifetime: lifetime)
                finish()
            }
        } else if let made = StoryOverlayRender.textStory(overlays, palette: palette, seed: seed) {
            // A story of colours and words goes out as a picture, so it looks the same for everyone, however
            // the text was placed.
            model.postStory(.image(made, caption: ""), audience: audience, lifetime: lifetime)
            finish()
        } else {
            failure = "That couldn't be made into a story. Try another photo or video."
        }
    }

    private func finish() {
        dismiss()
        posted()
    }

    /// The editor closed (its X, or swiped away): a video still being made stops.
    private func stopExport() {
        exportTask?.cancel()
        exportTask = nil
    }
}

extension View {
    /// The story viewer: full screen, so the picture reaches the top and bottom of the screen.
    func viewerCover<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        #if os(iOS)
        fullScreenCover(item: item) { content($0) }
        #else
        sheet(item: item) { content($0) } // macOS: test build only
        #endif
    }

    /// The story editor, full screen.
    func composerCover<Item: Identifiable, Content: View>(item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        #if os(iOS)
        fullScreenCover(item: item) { content($0) }
        #else
        sheet(item: item) { content($0) } // macOS: test build only
        #endif
    }

    func composerCover<Content: View>(isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented, content: content)
        #else
        sheet(isPresented: isPresented) { content() } // macOS: test build only
        #endif
    }
}

/// Adds the swipe-to-change-look gesture only when there's something to colour.
/// Runs one piece of work at a time; work asked for while one runs waits, and only the newest of it.
@MainActor
final class LatestRender {
    private var running = false
    private var queued: (() async -> Void)?

    func run(_ work: @escaping () async -> Void) {
        if running { queued = work; return }
        running = true
        Task { @MainActor in
            await work()
            running = false
            if let next = queued { queued = nil; run(next) }
        }
    }
}

/// What the photo preview is drawn from: a change to any of it draws it again.
private struct LookKey: Equatable {
    var filter: StoryFilter
    var adjust: StoryAdjust
    var crop: StoryCrop
    var image: Int
}

private struct OptionalFilterSwipe: ViewModifier {
    @Binding var filter: StoryFilter
    var enabled: Bool
    func body(content: Content) -> some View {
        // The editor's own touch layer does the swiping; this only shows the look's name when it changes.
        if enabled { content.filterSwipe($filter, swipes: false) } else { content }
    }
}

/// Who sees a story: all contacts, only some, or all but some.
struct StoryAudiencePicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Binding var audience: StoryAudience
    @State private var mode = Mode.everyone
    @State private var picked: Set<String> = []

    enum Mode: CaseIterable {
        case everyone, only, except
        var label: String {
            switch self {
            case .everyone: "All contacts"
            case .only: "Selected contacts"
            case .except: "All contacts except…"
            }
        }
    }

    private var chosen: StoryAudience {
        let list = model.visibleContacts.map(\.fingerprint).filter(picked.contains)
        switch mode {
        case .everyone: return .everyone
        case .only: return .only(list)
        case .except: return .except(list)
        }
    }

    private var contacts: [Contact] {
        model.visibleContacts.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    var body: some View {
        SheetBody(width: 420) {
            VStack(alignment: .leading, spacing: 20) {
                SheetHeader(symbol: "person.2.fill", title: "Who can see it")
                SettingsGroup(footer: footer) {
                    ForEach(Array(Mode.allCases.enumerated()), id: \.offset) { i, m in
                        if i > 0 { RowDivider() }
                        Button { withAnimation(.snappy) { mode = m } } label: {
                            SettingRow(m.label) {
                                if mode == m {
                                    Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.accent)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                if mode != .everyone {
                    SettingsGroup(mode == .only ? "Share with" : "Hide from") {
                        if contacts.isEmpty {
                            SettingRow("No contacts yet") { EmptyView() }
                        }
                        ForEach(Array(contacts.enumerated()), id: \.element.id) { i, c in
                            if i > 0 { RowDivider(inset: 62) }
                            Button {
                                withAnimation(.snappy(duration: 0.2)) {
                                    if picked.contains(c.fingerprint) { picked.remove(c.fingerprint) } else { picked.insert(c.fingerprint) }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Avatar(image: c.avatar, seed: c.fingerprint, size: 34, showsStory: false)
                                    Text(c.displayName).font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(1)
                                    Spacer()
                                    Image(systemName: picked.contains(c.fingerprint) ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 20))
                                        .foregroundStyle(picked.contains(c.fingerprint) ? theme.accent : Ink.faint)
                                }
                                .padding(.horizontal, 14)
                                .frame(minHeight: 52)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .transition(.opacity)
                }
                Button("Done") {
                    audience = chosen
                    dismiss()
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(mode == .only && picked.isEmpty)
            }
        }
        .onAppear {
            switch audience {
            case .everyone: mode = .everyone
            case let .only(list): mode = .only; picked = Set(list)
            case let .except(list): mode = .except; picked = Set(list)
            }
        }
    }

    private var footer: String {
        switch mode {
        case .everyone: "Everyone in your contacts sees it."
        case .only: "Only the people you pick see it."
        case .except: "Everyone in your contacts sees it, except the people you pick."
        }
    }
}

/// The progress of the story on screen.
@Observable
final class StoryClock {
    var progress: Double = 0
}

/// One bar per story, filling as each plays. It is the only thing that redraws as time passes.
private struct StoryBars: View {
    var count: Int
    var index: Int
    var clock: StoryClock

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<count, id: \.self) { i in
                GeometryReader { geo in
                    Capsule().fill(.white.opacity(0.25))
                        .overlay(alignment: .leading) {
                            Capsule().fill(.white)
                                .frame(width: geo.size.width * (i < index ? 1 : i == index ? clock.progress : 0))
                        }
                }
                .frame(height: 3)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Who viewed one of your stories.
struct StoryViewers: View {
    @Environment(AppModel.self) private var model
    var story: Story

    var body: some View {
        let viewers = model.viewers(of: story.id)
        SheetBody(width: 420) {
            VStack(alignment: .leading, spacing: 20) {
                SheetHeader(symbol: "eye.fill", title: viewers.isEmpty ? "Views" : "Views · \(viewers.count)")
                SettingsGroup(footer: footer) {
                    if viewers.isEmpty {
                        SettingRow("No views yet") { EmptyView() }
                    }
                    ForEach(Array(viewers.enumerated()), id: \.element.fingerprint) { i, v in
                        if i > 0 { RowDivider(inset: 62) }
                        HStack(spacing: 12) {
                            Avatar(image: model.contact(v.fingerprint, in: story.persona)?.avatar, seed: v.fingerprint, size: 34, showsStory: false)
                            Text(model.contact(v.fingerprint, in: story.persona)?.displayName ?? "Unknown")
                                .font(.system(size: 15)).foregroundStyle(Ink.text).lineLimit(1)
                            Spacer()
                            Text(v.at.formatted(.relative(presentation: .named)))
                                .font(.system(size: 13)).foregroundStyle(Ink.faint)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 52)
                    }
                }
                SettingsGroup {
                    SettingRow("Shared with", symbol: "person.2") {
                        Text(model.summary(of: story.shownTo)).font(.system(size: 14)).foregroundStyle(Ink.faint)
                    }
                    RowDivider(inset: 52)
                    SettingRow("Disappears", symbol: "clock") {
                        Text(story.expires.formatted(.relative(presentation: .named))).font(.system(size: 14)).foregroundStyle(Ink.faint)
                    }
                }
            }
        }
    }

    private var footer: String {
        "Views travel encrypted. People with story views off aren't listed."
    }
}

// MARK: - Camera

extension View {
    /// The story camera, full screen.
    func storyCamera(isPresented: Binding<Bool>) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented) { StoryCamera() }
        #else
        sheet(isPresented: isPresented) { StoryCamera() } // macOS: test build only
        #endif
    }
}

/// Where a new story starts: the camera, with the library and text stories a tap away. Tap the button for a
/// photo, hold it for a video (drag up and down while holding to zoom, up to 15 seconds). Swipe left or right on
/// the picture to change the look, pinch to zoom (out to the ultra wide lens where there is one), tap to focus,
/// double-tap to switch cameras, also while recording. A photo is framed to the story's shape, then captioned and
/// posted; a clip goes straight to the composer.
struct StoryCamera: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    /// Set when the camera wasn't presented but slid in beside the chats: closing it is the owner's to do.
    var close: (() -> Void)?
    /// False while the camera waits off screen beside the chats: it is set up, but off (no green dot) until it shows.
    var live = true
    private func leave() { if let close { close() } else { dismiss() } }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var camera = Camera()
    @State private var ready: Bool?
    @State private var pending: PendingCrop?
    /// What the camera has opened over itself: the editor for a picked item, or the text-story editor. One cover, not
    /// two: SwiftUI can't keep two full-screen covers on one view straight, and it dismissed the photo picker.
    private enum Cover: Identifiable {
        case framed(StoryPick), writing
        var id: String {
            switch self {
            case let .framed(pick): "framed-\(pick.id)"
            case .writing: "writing"
            }
        }
    }
    @State private var cover: Cover?
    /// A photo framed in the cropper, waiting for the cropper to finish leaving before the editor opens over the
    /// camera: UIKit refuses to present over a screen still being dismissed, and the editor then never appeared.
    @State private var cropped: StoryPick?
    /// The shutter is held down. Unlike the drag's end, this is reset when the touch is cancelled (a call, Control
    /// Center), so a press that never ended can't go on to record with no finger on the button.
    @GestureState private var shutterDown = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var filter = StoryFilter.none
    // The shutter: a press that lasts becomes a clip.
    @State private var pressStart: Date?
    @State private var holdTask: Task<Void, Never>?
    @State private var holdRecording = false
    @State private var zoomAtPress: CGFloat = 1
    // Pinching to zoom.
    @State private var pinchBase: CGFloat?
    @State private var pinching = false
    // Tap to focus: where, and a token so the ring fades by itself.
    @State private var focusAt: CGPoint?
    @State private var focusToken = UUID()
    /// The picture blurs for a moment as the camera switches.
    @State private var flipBlur: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if ready == true {
                GeometryReader { geo in
                    // The preview is the story's own 9:16 frame, centred, so what is on screen is what is posted: a
                    // preview that filled the whole (taller) screen showed a narrower slice than the story keeps.
                    let frame = CGSize(width: max(min(geo.size.width, geo.size.height * 9 / 16), 1),
                                       height: max(min(geo.size.width, geo.size.height * 9 / 16), 1) * 16 / 9)
                    ZStack {
                        LayerView(layer: camera.preview)
                            .blur(radius: flipBlur)
                        if let focusAt {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color.yellow, lineWidth: 1.5)
                                .frame(width: 72, height: 72)
                                .position(focusAt)
                                .transition(.scale(scale: 1.3).combined(with: .opacity))
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(width: frame.width, height: frame.height)
                    .clipped()
                    .contentShape(Rectangle())
                    .simultaneousGesture(ExclusiveGesture(SpatialTapGesture(count: 2), SpatialTapGesture(count: 1))
                        .onEnded { result in
                            switch result {
                            case .first: flipCamera()
                            case let .second(tap): focus(at: tap.location, in: frame)
                            }
                        })
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
                .ignoresSafeArea()
                    .filterSwipe($filter, enabled: !pinching && pressStart == nil, swipes: false)
                    .simultaneousGesture(MagnifyGesture()
                        .onChanged { value in
                            pinching = true
                            if pinchBase == nil { pinchBase = camera.zoom }
                            camera.setZoom((pinchBase ?? 1) * value.magnification)
                        }
                        .onEnded { _ in pinchBase = nil; pinching = false })
                    .accessibilityLabel("Camera preview")
            } else if ready == false {
                CameraUnavailable(refused: camera.refused, instead: "choose a photo or video, or write a text story")
            }
            ZoomBadge(camera: camera)
            VStack {
                HStack {
                    control("xmark", label: "Close") { leave() }
                    Spacer()
                    if camera.recording, let start = camera.recordingStart {
                        TimelineView(.periodic(from: start, by: 0.25)) { context in
                            let seconds = min(Int(context.date.timeIntervalSince(start)), Int(StoryVideo.maxSeconds))
                            Text("0:" + String(format: "%02d", seconds))
                                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12).frame(height: 32)
                                .background(.red.opacity(0.85), in: .capsule)
                                .accessibilityLabel("Recording, \(seconds) seconds")
                        }
                    }
                    Spacer()
                    if camera.hasFlash && ready == true {
                        control(camera.flash ? "bolt.fill" : "bolt.slash.fill", label: camera.flash ? "Flash on" : "Flash off") {
                            camera.flash.toggle()
                        }
                    }
                }
                Spacer()
                if camera.lensStops.count > 1 && ready == true { LensPills(camera: camera).padding(.bottom, 10) }
                FilterStrip(filter: $filter).padding(.bottom, 10)
                    .opacity(camera.recording ? 0 : 1)
                    .allowsHitTesting(!camera.recording)
                HStack(alignment: .center) {
                    StoryMediaPicker(picked: { kind in cover = .framed(StoryPick(kind: kind, filter: filter)) }) {
                        controlFace("photo.on.rectangle")
                    }
                    .accessibilityLabel("Choose a photo or video")
                    .disabled(camera.recording)
                    .opacity(camera.recording ? 0.35 : 1)
                    Spacer()
                    shutter
                    Spacer()
                    #if os(iOS)
                    control("arrow.triangle.2.circlepath.camera", label: "Switch camera") { flipCamera() }
                        .disabled(ready != true)
                    #else
                    controlFace("camera").opacity(0)
                    #endif
                }
                .padding(.horizontal, 28)
                HStack(spacing: 12) {
                    Text("Tap for photo · Hold for video · Double-tap to flip")
                        .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                    Button { cover = .writing } label: {
                        Text("Aa  Text")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.white.opacity(0.15), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Text story")
                }
                .padding(.top, 14)
                .opacity(camera.recording ? 0 : 1)
                .disabled(camera.recording)
            }
            .padding(.vertical, 18)
            .padding(.horizontal, 16)
        }
        // Only while it shows: waiting off screen it must not turn the rest of the app dark.
        .preferredColorScheme(live ? .dark : nil)
        .task(id: live) {
            if live {
                ready = await camera.start()
                if ready == true { await camera.allowSound() }
            } else {
                camera.stop()
                // Set up for next time, so sliding it in only has to turn it on.
                await camera.prepare()
            }
        }
        .onDisappear { camera.stop() }
        // Nothing to look at behind the editor or the cropper: the camera (and the microphone, and the green and orange
        // dots) are off while they're open, and come back when they close.
        .onChange(of: cover == nil && pending == nil && cropped == nil) { _, free in
            if free, live { Task { ready = await camera.start() } } else { camera.stop() }
        }
        .onChange(of: shutterDown) { _, down in
            guard !down else { return }
            // After the drag's own end has had its turn: only a press it never heard about is left.
            DispatchQueue.main.async { if pressStart != nil { shutterCancelled() } }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active, pressStart != nil { shutterCancelled() } }
        .onChange(of: filter) { _, new in camera.filter = new }
        .onChange(of: camera.recording) { _, now in if !now { holdRecording = false } }
        .task(id: focusToken) {
            guard focusAt != nil else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { focusAt = nil }
        }
        .cropper($pending, frame: .story, onDismiss: {
            if let cropped { self.cropped = nil; cover = .framed(cropped) }
        }) { data in cropped = StoryPick(kind: .photo(data), filter: filter) }
        .composerCover(item: $cover) { cover in
            switch cover {
            case let .framed(pick):
                switch pick.kind {
                case let .photo(data): StoryComposer(image: data, filter: pick.filter, posted: { leave() })
                case let .clip(url, zoom): StoryComposer(clip: url, zoom: zoom, filter: pick.filter, posted: { leave() })
                }
            case .writing: StoryComposer(posted: { leave() })
            }
        }
    }

    // MARK: Camera controls

    private func flipCamera() {
        #if os(iOS)
        guard ready == true else { return }
        Haptics.tick()
        camera.flip()
        guard !reduceMotion else { return }
        withAnimation(.easeIn(duration: 0.1)) { flipBlur = 24 }
        Task {
            try? await Task.sleep(for: .seconds(0.3))
            withAnimation(.easeOut(duration: 0.25)) { flipBlur = 0 }
        }
        #endif
    }

    private func focus(at point: CGPoint, in size: CGSize) {
        guard ready == true else { return }
        camera.focus(at: point, in: size)
        withAnimation(.spring(duration: 0.25)) { focusAt = point }
        focusToken = UUID()
    }

    // MARK: Shutter

    /// Down starts the clock; a press that lasts starts a clip, and dragging up or down then zooms.
    private func shutterMoved(_ drag: DragGesture.Value) {
        guard ready == true else { return }
        if pressStart == nil {
            pressStart = Date()
            zoomAtPress = camera.zoom
            holdTask = Task {
                try? await Task.sleep(for: .seconds(ShutterTiming.holdAfter))
                guard !Task.isCancelled else { return }
                startClip()
            }
        }
        if holdRecording {
            camera.setZoom(ZoomMath.zoom(start: zoomAtPress, drag: drag.translation.height, min: camera.minZoom, max: camera.maxZoom))
        }
    }

    /// Up: stops the clip, or, if it was only a tap, takes the photo.
    private func shutterLifted(_ drag: DragGesture.Value) {
        holdTask?.cancel()
        let start = pressStart
        pressStart = nil
        if holdRecording {
            holdRecording = false
            camera.finishRecording()
        } else if let start, ready == true,
                  ShutterTiming.isTap(duration: Date().timeIntervalSince(start), travel: hypot(drag.translation.width, drag.translation.height)) {
            Haptics.tick()
            camera.capture { image in if let image { useShot(image) } }
        }
    }

    /// A photo just taken goes straight into the editor (cleaned of its details off the main thread), where it's cropped,
    /// placed and turned.
    private func useShot(_ image: PlatformImage) {
        let look = filter
        Task {
            let data = await Task.detached(priority: .userInitiated) { cleanJPEG(image, maxSide: StoryPick.photoSide) }.value
            if let data { cover = .framed(StoryPick(kind: .photo(data), filter: look)) }
        }
    }

    /// A press whose end never came (the touch was cancelled): whatever it started stops, and nothing is taken.
    private func shutterCancelled() {
        holdTask?.cancel()
        pressStart = nil
        if holdRecording {
            holdRecording = false
            camera.finishRecording()
        }
    }

    private func startClip() {
        guard !holdRecording, !camera.recording else { return }
        holdRecording = true
        Haptics.tick()
        camera.record { made, track in
            if let made { cover = .framed(StoryPick(kind: .clip(made, track), filter: filter)) }
        }
    }

    /// The button: white for a photo, and while you hold it a red square inside a ring that fills over the 15
    /// seconds.
    private var shutter: some View {
        ZStack {
            Circle().strokeBorder(.white.opacity(0.5), lineWidth: 4).frame(width: 82, height: 82)
            if camera.recording, let start = camera.recordingStart {
                TimelineView(.animation(minimumInterval: 1 / 20)) { context in
                    Circle()
                        .trim(from: 0, to: min(context.date.timeIntervalSince(start) / StoryVideo.maxSeconds, 1))
                        .stroke(.red, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 82, height: 82)
                }
            }
            RoundedRectangle(cornerRadius: camera.recording ? 10 : 33)
                .fill(camera.recording ? Color.red : .white)
                .frame(width: camera.recording ? 36 : 66, height: camera.recording ? 36 : 66)
                .animation(reduceMotion ? nil : .snappy, value: camera.recording)
        }
        .frame(width: 90, height: 90)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0).updating($shutterDown) { _, down, _ in down = true }
            .onChanged(shutterMoved).onEnded(shutterLifted))
        .opacity(ready == true ? 1 : 0.35)
        .accessibilityElement()
        .accessibilityLabel(camera.recording ? "Stop recording" : "Take photo")
        .accessibilityHint("Hold to record a video")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            if camera.recording { camera.finishRecording() } else { camera.capture { image in if let image { useShot(image) } } }
        }
        .accessibilityAction(named: camera.recording ? "Stop recording" : "Record video") {
            if camera.recording { camera.finishRecording() } else { startClip() }
        }
    }

    private func control(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { controlFace(symbol) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }

    private func controlFace(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(.black.opacity(0.35), in: .circle)
    }
}

// MARK: - Viewer

/// Shows the cover while a story of yours is going out. Apart from the viewer, so the viewer isn't drawn again every
/// time one more copy leaves.
private struct UploadingGate: View {
    @Environment(AppModel.self) private var model
    var story: Story.ID

    var body: some View {
        if model.isUploading(story) {
            UploadingCover(progress: model.uploadProgress(of: story)).transition(.opacity)
        }
    }
}

/// Over a story of yours that hasn't finished going out, as on Instagram.
struct UploadingCover: View {
    var progress: Double?

    var body: some View {
        ZStack {
            Color.black.opacity(0.5)
            VStack(spacing: 14) {
                ProgressView().controlSize(.large).tint(.white)
                Text("Uploading")
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                if let progress {
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(size: 13, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.smooth(duration: 0.3), value: progress)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Uploading")
    }
}

struct StoryViewer: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var start = 0
    /// The stories on screen now, and the people queued after them.
    @State private var reel: [Story]
    @State private var upcoming: [[Story]]
    /// The people already passed, nearest last, so a swipe right comes back to them.
    @State private var previousReels: [[Story]]
    /// Which way the page turns when the person changes. Set a moment before the change, since a page going away
    /// turns the way it was last drawn.
    @State private var turnsForward = true
    @State private var index = 0
    /// How far through the story on screen. Kept out of the view's own state so the 30 ticks a second redraw only
    /// the bars, not the picture, the header and the buttons.
    @State private var clock = StoryClock()
    @State private var editing: Story?
    @State private var showingViewers: Story?
    @State private var confirmDelete = false
    /// Where the story has been pulled to on its way to being thrown away.
    @State private var dragOffset: CGSize = .zero
    /// Decided as a drag starts: whether it's the swipe that throws the story away.
    @State private var swipingAway: Bool?
    /// Stories deleted while the viewer is open.
    @State private var gone: Set<Story.ID> = []
    /// The video of the story on screen, if it is one.
    @State private var clip: StoryClip?
    /// Sound off, kept from one video to the next while the viewer is open.
    @State private var muted = false
    /// A like or reply on its way, so a second tap doesn't send it twice.
    @State private var answering = false
    /// A finger is on the story. Reset when the touch is cancelled, which the drag's end never hears about.
    @GestureState private var pressing = false
    @Environment(\.scenePhase) private var scenePhase
    /// A finger is held down: the story waits.
    @State private var holding = false
    @State private var touching = false
    @State private var holdTask: Task<Void, Never>?
    /// A reply being written to a friend's story. Typing holds the story still.
    @State private var replyText = ""
    @FocusState private var replying: Bool
    /// Shown for a moment after a like or reply goes.
    @State private var sentNote: String?
    private let duration: Double = 5

    init(stories: [Story], start: Int = 0, following: [[Story]] = [], preceding: [[Story]] = []) {
        self.start = start
        _reel = State(initialValue: stories)
        _upcoming = State(initialValue: following)
        _previousReels = State(initialValue: preceding)
    }
    private let tick = Timer.publish(every: 1 / 30, on: .main, in: .common).autoconnect()

    /// The stories still up, as they are now (one may have been edited since the viewer opened).
    private var current: [Story] {
        // Only what's still up: one deleted or expired elsewhere while this is open goes from it too.
        reel.filter { !gone.contains($0.id) }.compactMap { s in model.data.stories.first { $0.id == s.id } }
    }

    private var paused: Bool {
        editing != nil || showingViewers != nil || confirmDelete || holding || replying || !replyText.isEmpty || loading
            || scenePhase != .active
    }

    /// The story on screen is a video still arriving: it waits, unwatched, until it can play.
    private var loading: Bool { current.indices.contains(index) && !current[index].isReady }

    private var currentID: Story.ID? { current.indices.contains(index) ? current[index].id : nil }

    /// One person's stories as a page: the picture, bars, header and buttons. Changing person turns the whole page.
    private func page(_ stories: [Story]) -> some View {
        ZStack(alignment: .top) {
            if stories.indices.contains(index) {
                // The picture goes under the status bar and home bar; everything written over it stays inside them.
                // The story's own 9:16 shape, fitted whole to the screen: filling a taller or wider screen cut off
                // the sides (and any words near them), so whatever was framed in the editor is what everyone sees.
                StoryFace(story: stories[index], clip: clip)
                    .aspectRatio(9.0 / 16.0, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                    .id(stories[index].id)
                    .transition(.opacity)
                if stories[index].author == "me" { UploadingGate(story: stories[index].id) }
            }
            StoryBars(count: stories.count, index: index, clock: clock)
                .padding(14)
                .opacity(holding ? 0 : 1)
            GeometryReader { geo in
                Color.clear.contentShape(Rectangle())
                    .ignoresSafeArea()
                    .gesture(DragGesture(minimumDistance: 0)
                        .updating($pressing) { _, down, _ in down = true }
                        .onChanged { drag in touchBegan(); dragMoved(drag) }
                        .onEnded { drag in touchEnded(drag, width: geo.size.width) })
                    .accessibilityElement()
                    .accessibilityLabel("Story")
                    .accessibilityAction(named: "Next story") { step(1) }
                    .accessibilityAction(named: "Previous story") { step(-1) }
            }
            if stories.indices.contains(index), !holding {
                storyHeader(stories[index])
            }
            if clip != nil, !holding {
                HStack {
                    Spacer()
                    Button { muted.toggle(); clip?.muted = muted } label: {
                        Image(systemName: clip?.muted == true ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(.black.opacity(0.45), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(clip?.muted == true ? "Unmute" : "Mute")
                }
                .padding(.top, 26).padding(.horizontal, 14)
            }
            if stories.indices.contains(index), stories[index].author == "me", !holding {
                VStack {
                    Spacer()
                    ownerBar(stories[index])
                }
            }
            if stories.indices.contains(index), stories[index].author != "me", !holding {
                VStack {
                    Spacer()
                    if let sentNote {
                        Text(sentNote)
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.black.opacity(0.55), in: .capsule)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                            .padding(.bottom, 8)
                    }
                    friendBar(stories[index])
                }
            }
        }
    }

    /// Identifies the person on screen: a new one is a new page.
    private var pageKey: String {
        reel.first.map { "\($0.author)|\($0.persona?.uuidString ?? "")" } ?? "none"
    }

    var body: some View {
        let stories = current
        ZStack {
            page(stories)
                .id(pageKey)
                .transition(reduceMotion ? .opacity : .turning(forward: turnsForward))
        }
        .clipped()
        .scaleEffect(SwipeAway.scale(dragOffset))
        .offset(dragOffset)
        .background(Color.black.opacity(1 - Double(SwipeAway.progress(dragOffset)) * 0.95).ignoresSafeArea())
        #if os(iOS)
        // What's behind shows through as the story is pulled away.
        .presentationBackground(.clear)
        #endif
        .onAppear { index = min(start, max(stories.count - 1, 0)) }
        .onChange(of: index, initial: true) { markSeenIfReady(); prefetchAround(index) }
        .onChange(of: loading) { _, now in
            // The last piece just came in: play it from the start.
            guard !now else { return }
            openClip()
            markSeenIfReady()
        }
        .onChange(of: currentID, initial: true) { openClip() }
        .onChange(of: currentID) {
            replyText = ""
            replying = false
            // A new person's page can start at the same index as the last one, which `index` alone never notices.
            markSeenIfReady()
            prefetchAround(index)
        }
        // A story before the one on screen went (expired, or deleted elsewhere): stay on the same story.
        .onChange(of: current.map(\.id)) { old, new in
            guard old.indices.contains(index) else { index = min(index, max(new.count - 1, 0)); return }
            if let moved = new.firstIndex(of: old[index]) { index = moved } else { index = min(index, max(new.count - 1, 0)) }
        }
        // A touch the system took away (a call, Control Center): the story doesn't stay held with its bars hidden.
        .onChange(of: pressing) { _, down in
            guard !down else { return }
            DispatchQueue.main.async { if touching { touchCancelled() } }
        }
        .onChange(of: paused) { _, now in
            if now { clip?.pause() } else { clip?.play() }
        }
        .onDisappear { clip?.close(); clip = nil }
        .onReceive(tick) { _ in
            guard !paused else { return }
            if let clip {
                clock.progress = clip.progress
                // A story set to loop plays again from the start, and so does one of yours that is still going out (so
                // the picture behind "Uploading" keeps moving); a tap moves on.
                if clip.finished { if loopsNow { clip.restart() } else { step(1) } }
                return
            }
            clock.progress += 1 / (duration * 30)
            if clock.progress >= 1 { step(1) }
        }
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
        .onKeyPress(.escape) { dismiss(); return .handled }
        .onChange(of: current.isEmpty) { _, empty in if empty { dismiss() } }
        // The drag down closes it, so the sheet's own swipe doesn't fight it.
        .interactiveDismissDisabled()
        .sheet(item: $editing) { StoryComposer(editing: $0) }
        .sheet(item: $showingViewers) { StoryViewers(story: $0) }
        .confirmationDialog("Delete this story?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { deleteCurrent() }
        } message: {
            Text("It disappears for everyone who can see it.")
        }
    }

    /// Decodes the pictures either side of the one now showing, so the next tap finds them ready.
    private func prefetchAround(_ i: Int) {
        let stories = current
        for n in [i + 1, i - 1] where stories.indices.contains(n) { StoryImages.prefetch(stories[n]) }
    }

    private func markSeenIfReady() {
        if current.indices.contains(index), current[index].isReady { model.markSeen(current[index].id, persona: current[index].persona) }
    }

    /// Whether the video on screen plays again when it ends: the author asked for a loop, or it is one of yours that is
    /// still being sent.
    private var loopsNow: Bool {
        guard current.indices.contains(index) else { return false }
        let story = current[index]
        return story.loops == true || (story.author == "me" && model.isUploading(story.id))
    }

    /// Plays the video of the story now on screen, and lets go of the last one.
    private func openClip() {
        clip?.close()
        clip = nil
        clock.progress = 0
        guard current.indices.contains(index), case .video = current[index].style,
              let data = model.storyData(for: current[index]), !data.isEmpty else { return }
        clip = StoryClip(data: data)
        clip?.muted = muted
        if !paused { clip?.play() }
    }

    /// Touch down starts a hold (the story waits); a quick tap on the left or right side steps.
    private func touchBegan() {
        guard !touching else { return }
        touching = true
        holdTask = Task {
            try? await Task.sleep(for: .milliseconds(220))
            if !Task.isCancelled { holding = true }
        }
    }

    /// A drag that starts out up or down carries the story with the finger, to be thrown away. Upward on your own
    /// story is the one exception: that shows who has seen it.
    private func dragMoved(_ drag: DragGesture.Value) {
        if swipingAway == nil, abs(drag.translation.height) > 10 || abs(drag.translation.width) > 10 {
            let own = current.indices.contains(index) && current[index].author == "me"
            swipingAway = SwipeAway.starts(drag.translation) && !(own && drag.translation.height < 0)
        }
        if swipingAway == true { dragOffset = drag.translation }
    }

    /// A touch that ended without the drag hearing of it.
    private func touchCancelled() {
        holdTask?.cancel()
        touching = false
        holding = false
        if swipingAway == true { withAnimation(.smooth(duration: 0.25)) { dragOffset = .zero } }
        swipingAway = nil
    }

    private func touchEnded(_ drag: DragGesture.Value, width: Double) {
        holdTask?.cancel()
        touching = false
        let wasHolding = holding
        holding = false
        let wasSwiping = swipingAway == true
        swipingAway = nil
        // Pulled far enough up or down, or flicked: thrown away. Otherwise it springs back.
        if wasSwiping {
            if SwipeAway.closes(drag.translation, predicted: drag.predictedEndTranslation) {
                SwipeAway.fling($dragOffset, predicted: drag.predictedEndTranslation, height: 900) { dismiss() }
            } else {
                withAnimation(.smooth(duration: 0.25)) { dragOffset = .zero }
            }
            return
        }
        // Swiping up on your own story shows who has seen it.
        if drag.translation.height < -70, abs(drag.translation.height) > abs(drag.translation.width) * 1.5,
           current.indices.contains(index), current[index].author == "me" {
            showingViewers = current[index]
            return
        }
        // A swipe sideways goes to the next person (left) or the one before (right).
        let across = drag.translation.width
        if abs(across) > abs(drag.translation.height) * 1.5, abs(across) > 60 || abs(drag.predictedEndTranslation.width) > 220 {
            goPerson(across < 0 ? 1 : -1)
            return
        }
        guard !wasHolding, abs(drag.translation.width) < 24, abs(drag.translation.height) < 24 else { return }
        step(drag.startLocation.x < width / 2 ? -1 : 1)
    }

    /// Under a friend's story: write them a reply, or like it. Either arrives in your chat with them.
    private func friendBar(_ story: Story) -> some View {
        let liked = story.liked == true
        let canSend = !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 10) {
            TextField("", text: $replyText, prompt: Text("Reply to \(model.displayName(story.author))")
                .foregroundStyle(.white.opacity(0.7)))
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .font(.system(size: 14))
                .foregroundStyle(.white)
                .focused($replying)
                .submitLabel(.send)
                .onSubmit { sendReply(to: story) }
                .padding(.horizontal, 16).frame(height: 40)
                .background(.black.opacity(0.35), in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(0.45), lineWidth: 1))
            if canSend {
                barButton("arrow.up", label: "Send reply") { sendReply(to: story) }
            } else {
                Button { like(story) } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(liked ? Color.red : .white)
                        .frame(width: 40, height: 40)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .disabled(liked)
                .accessibilityLabel(liked ? "Liked" : "Like story")
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 18)
    }

    private func like(_ story: Story) {
        guard story.liked != true, !answering else { return }
        answering = true
        Task {
            let sent = await model.answerStory(story, like: true)
            answering = false
            guard sent else { return }
            await MainActor.run {
                model.playSendSound()
                flash("Liked")
            }
        }
    }

    private func sendReply(to story: Story) {
        let words = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, !answering else { return }
        // Cleared at once, so Return and the send button together can't send it twice.
        answering = true
        replyText = ""
        replying = false
        Task {
            let sent = await model.answerStory(story, text: words)
            await MainActor.run {
                answering = false
                if sent {
                    model.playSendSound()
                    flash("Reply sent")
                } else {
                    // The words come back so they can try again.
                    if replyText.isEmpty { replyText = words }
                    flash("Couldn't send")
                }
            }
        }
    }

    private func flash(_ note: String) {
        withAnimation(.snappy) { sentNote = note }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if sentNote == note { withAnimation(.snappy) { sentNote = nil } }
        }
    }

    /// Who posted the story on screen and how long ago, under the progress bars.
    private func storyHeader(_ story: Story) -> some View {
        let mine = story.author == "me"
        let name = mine ? "Your story" : model.displayName(story.author)
        let avatar = mine ? model.activeProfile.avatar : model.contact(story.author)?.avatar
        return HStack(spacing: 8) {
            Avatar(image: avatar, seed: mine ? model.fingerprint : story.author, size: 30, showsStory: false)
            Text(name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Text(Self.age(of: story.date)).font(.system(size: 13)).opacity(0.75)
            Spacer()
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.5), radius: 4)
        .padding(.top, 26).padding(.leading, 14).padding(.trailing, clip != nil ? 54 : 14)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    /// "Just now", "12 min ago", "3 hr ago".
    private static func age(of date: Date) -> String {
        if Date().timeIntervalSince(date) < 60 { return "Just now" }
        return date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }

    private func ownerBar(_ story: Story) -> some View {
        let views = model.viewers(of: story.id).count
        return HStack(spacing: 10) {
            Button { showingViewers = story } label: {
                Label(views == 1 ? "1 view" : "\(views) views",
                      systemImage: "eye")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).frame(height: 36)
                    .background(.black.opacity(0.45), in: .capsule)
            }
            .buttonStyle(.plain)
            Spacer()
            barButton("pencil", label: "Edit story") { editing = story }
            barButton("trash", label: "Delete story") { confirmDelete = true }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 18)
    }

    private func barButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(.black.opacity(0.45), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func deleteCurrent() {
        guard current.indices.contains(index) else { return }
        let id = current[index].id
        model.deleteStory(id)
        gone.insert(id)
        clock.progress = 0
        if current.isEmpty { dismiss() } else { index = min(index, current.count - 1) }
    }

    /// Past the last story of this person: on to the next person with something new, or close.
    private func nextReel() { goPerson(1, closeAtEnd: true) }

    /// To the next person (1) or the one before (-1), the page turning like a cube. Past either end it closes (if
    /// asked to, going forward) or does nothing.
    private func goPerson(_ d: Int, closeAtEnd: Bool = false) {
        // People whose stories have all gone (expired, or taken down) since the viewer opened are passed over.
        func up(_ stories: [Story]) -> Bool { stories.contains { s in model.data.stories.contains { $0.id == s.id } } }
        while let first = upcoming.first, !up(first) { upcoming.removeFirst() }
        while let last = previousReels.last, !up(last) { previousReels.removeLast() }
        guard d > 0 ? !upcoming.isEmpty : !previousReels.isEmpty else {
            if d > 0, closeAtEnd { dismiss() }
            return
        }
        // The story on screen stops now, so a late tick can't step twice while the page turns.
        clip?.close()
        clip = nil
        clock.progress = 0
        turnsForward = d > 0
        // Take the next reel now, while the check above still holds: a second call during the sleep below
        // would otherwise pass the same guard and drain an empty queue.
        let next = d > 0 ? upcoming.removeFirst() : previousReels.removeLast()
        Task { @MainActor in
            // A moment for the direction to be drawn, then the change itself.
            try? await Task.sleep(for: .milliseconds(30))
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.45)) {
                if d > 0 {
                    previousReels.append(reel)
                    reel = next
                } else {
                    upcoming.insert(reel, at: 0)
                    reel = next
                }
                gone = []
                // Counted among the stories still up, as they are now, which is what the page shows.
                index = current.firstIndex { !$0.seen } ?? 0
            }
            clock.progress = 0
        }
    }

    private func step(_ d: Int) {
        let next = index + d
        guard current.indices.contains(next) else {
            if d > 0 { nextReel() } else if !previousReels.isEmpty { goPerson(-1) } else { clock.progress = 0; clip?.restart() }
            return
        }
        // Let go of this clip now, so a late tick can't step twice.
        clip?.close()
        clip = nil
        withAnimation(.easeOut(duration: 0.18)) { index = next }
        clock.progress = 0
        prefetchAround(next)
    }
}


// MARK: - Turning between people

/// A page swinging round a vertical edge as another comes in beside it, like a cube turning.
private struct PageTurn: ViewModifier {
    /// 0 in place; +1 waiting off the right, -1 gone off the left.
    var turn: Double

    func body(content: Content) -> some View {
        content.visualEffect { view, proxy in
            view
                .offset(x: proxy.size.width * turn)
                .rotation3DEffect(.degrees(-turn * 60), axis: (x: 0, y: 1, z: 0),
                                  anchor: turn > 0 ? .leading : .trailing, perspective: 0.45)
        }
    }
}

extension AnyTransition {
    /// The page in view leaves one way as the next arrives from the other; `forward` is towards the next person.
    fileprivate static func turning(forward: Bool) -> AnyTransition {
        let way = forward ? 1.0 : -1.0
        return .asymmetric(insertion: .modifier(active: PageTurn(turn: way), identity: PageTurn(turn: 0)),
                           removal: .modifier(active: PageTurn(turn: -way), identity: PageTurn(turn: 0)))
    }
}

/// Jumps between the lenses, as 0.5 · 1 · 3 above the shutter. Its own view, so a pinch redraws only this and the
/// zoom badge, not the whole camera screen.
private struct LensPills: View {
    let camera: Camera
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            ForEach(camera.lensStops, id: \.self) { stop in
                let on = abs(camera.zoom - stop) < 0.08
                Button { camera.setZoom(stop, smooth: true) } label: {
                    Text(on ? ZoomMath.label(stop) : String(format: "%g", Double(stop)))
                        .font(.system(size: on ? 13 : 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(on ? Color.yellow : .white)
                        .frame(width: on ? 40 : 32, height: on ? 40 : 32)
                        .background(.black.opacity(0.4), in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Zoom \(String(format: "%g", Double(stop))) times")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(4)
        .background(.black.opacity(0.25), in: .capsule)
        .animation(reduceMotion ? nil : .snappy, value: camera.zoom)
    }
}

/// The zoom, such as "2.4×", shown while it changes and for a moment after.
private struct ZoomBadge: View {
    let camera: Camera
    @State private var shown = false
    @State private var token = UUID()

    var body: some View {
        ZStack {
            if shown {
                Text(ZoomMath.label(camera.zoom))
                    .font(.system(size: 14, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(.black.opacity(0.45), in: .capsule)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 190)
                    .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onChange(of: camera.zoom) { _, _ in
            if !shown { withAnimation(.easeOut(duration: 0.15)) { shown = true } }
            token = UUID()
        }
        .task(id: token) {
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { shown = false }
        }
    }
}
