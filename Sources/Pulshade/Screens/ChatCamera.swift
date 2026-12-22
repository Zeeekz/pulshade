import SwiftUI
import AVFoundation

extension View {
    /// The chat camera, full screen. `taken` gets cleaned JPEGs ready to attach.
    /// `filmed` gets a video, recorded by holding the button or picked from the library, still to be made ready.
    /// `room` is how many more photos the message takes.
    func chatCamera(isPresented: Binding<Bool>, room: Int, taken: @escaping ([Data]) -> Void,
                    filmed: @escaping (MemoryClip, ZoomTrack) -> Void = { _, _ in }) -> some View {
        #if os(iOS)
        fullScreenCover(isPresented: isPresented) { ChatCamera(room: room, taken: taken, filmed: filmed) }
        #else
        sheet(isPresented: isPresented) { ChatCamera(room: room, taken: taken, filmed: filmed) } // macOS: test build only
        #endif
    }
}

/// Where the camera's picture would be when there is none: that Pulshade isn't allowed the camera, with the way to
/// Settings, or that there is no camera; and what can be done `instead`.
struct CameraUnavailable: View {
    var refused: Bool
    var instead: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "camera.fill").font(.system(size: 34)).foregroundStyle(Ink.faint)
            Text(refused ? "Pulshade isn't allowed to use the camera" : "No camera available")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(Ink.text)
            Text(refused ? "Allow it in Settings, or \(instead)." : "You can \(instead).")
                .font(.system(size: 13)).foregroundStyle(Ink.dim).multilineTextAlignment(.center)
            if refused {
                Button("Open Settings") { Platform.openSettings() }
                    .font(.system(size: 14, weight: .semibold))
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, 32)
    }
}

/// Take a photo or a video to send: tap the button for a photo, hold it for a video (up to 30 seconds; drag up and
/// down while holding to zoom). Either goes into the message being written, where it can be removed or sent with a
/// caption. The buttons at the bottom left pick photos or a video from the library instead.
struct ChatCamera: View {
    @Environment(\.dismiss) private var dismiss
    @State private var camera = Camera()
    @State private var ready: Bool?
    @State private var taking = false
    @State private var pressStart: Date?
    @State private var holdTask: Task<Void, Never>?
    @State private var holding = false
    @State private var zoomAtPress: CGFloat = 1
    /// The camera is closing: a clip that ends because of it (the camera stopping) is thrown away, not attached.
    @State private var closing = false
    /// The shutter is held. Reset when the touch is cancelled (a call, Control Center), which the drag's end never hears.
    @GestureState private var shutterDown = false
    @Environment(\.scenePhase) private var scenePhase
    /// What wasn't added, said once, and whether the camera closes after it.
    @State private var note: String?
    @State private var leaving = false
    /// How many more photos the message takes.
    var room = 10
    var taken: ([Data]) -> Void
    var filmed: (MemoryClip, ZoomTrack) -> Void = { _, _ in }

    private static let maxSide: CGFloat = 1600
    private static let full = "This message already has 10 photos. Send it, or remove some, to add more."

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if ready == true {
                LayerView(layer: camera.preview).ignoresSafeArea()
                    .accessibilityLabel("Camera preview")
            } else if ready == false {
                CameraUnavailable(refused: camera.refused, instead: "choose a photo from your library instead")
            }
            VStack {
                HStack {
                    Button { closing = true; dismiss() } label: { face("xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close")
                    Spacer()
                    if camera.hasFlash && ready == true {
                        Button { camera.flash.toggle() } label: { face(camera.flash ? "bolt.fill" : "bolt.slash.fill") }
                            .buttonStyle(.plain)
                            .accessibilityLabel(camera.flash ? "Flash on" : "Flash off")
                    }
                }
                Spacer()
                HStack(alignment: .center) {
                    Button(action: pickPhotos) { face("photo.on.rectangle") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Choose photos from your library")
                    Button(action: pickVideo) { face("film") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Choose a video from your library")
                    Spacer()
                    shutter
                    Spacer()
                    // Balances the two buttons on the left, so the shutter stays in the middle.
                    face("camera").opacity(0).accessibilityHidden(true)
                    #if os(iOS)
                    Button { camera.flip() } label: { face("arrow.triangle.2.circlepath.camera") }
                        .buttonStyle(.plain)
                        .disabled(ready != true)
                        .accessibilityLabel("Switch camera")
                    #else
                    face("camera").opacity(0)
                    #endif
                }
                .padding(.horizontal, 28)
            }
            .padding(.vertical, 18)
            .padding(.horizontal, 16)
        }
        .preferredColorScheme(.dark)
        .task {
            camera.clipLimit = ChatVideo.maxSeconds
            ready = await camera.start()
        }
        .onDisappear { closing = true; holdTask?.cancel(); camera.stop() }
        .alert("Some of it wasn't added", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) {
            Button("OK", role: .cancel) { if leaving { dismiss() } }
        } message: { Text(note ?? "") }
        .onChange(of: shutterDown) { _, down in
            guard !down else { return }
            // After the drag's own end has had its turn: only a press it never heard about is left.
            DispatchQueue.main.async { if pressStart != nil { shutterCancelled() } }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active, pressStart != nil { shutterCancelled() } }
        .overlay(alignment: .top) {
            if camera.recording, let start = camera.recordingStart {
                TimelineView(.periodic(from: start, by: 0.5)) { context in
                    let seconds = min(Int(context.date.timeIntervalSince(start)), Int(ChatVideo.maxSeconds))
                    Text(String(format: "0:%02d", seconds))
                        .font(.system(size: 14, weight: .semibold)).monospacedDigit().foregroundStyle(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.red.opacity(0.85), in: .capsule)
                }
                .padding(.top, 22)
                .accessibilityLabel("Recording")
            }
        }
    }

    /// White for a photo; while it's held, a red square inside a ring that fills over the 30 seconds.
    private var shutter: some View {
        ZStack {
            Circle().strokeBorder(.white.opacity(0.5), lineWidth: 4).frame(width: 82, height: 82)
            if camera.recording, let start = camera.recordingStart {
                TimelineView(.animation) { context in
                    Circle().trim(from: 0, to: min(context.date.timeIntervalSince(start) / ChatVideo.maxSeconds, 1))
                        .stroke(.red, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 82, height: 82)
                }
            }
            RoundedRectangle(cornerRadius: camera.recording ? 10 : 33)
                .fill(camera.recording ? Color.red : .white)
                .frame(width: camera.recording ? 36 : 66, height: camera.recording ? 36 : 66)
                .animation(.snappy(duration: 0.2), value: camera.recording)
        }
        .frame(width: 90, height: 90)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0).updating($shutterDown) { _, down, _ in down = true }
            .onChanged(shutterMoved).onEnded(shutterLifted))
        .opacity(ready == true && !taking ? 1 : 0.35)
        .accessibilityElement()
        .accessibilityLabel(camera.recording ? "Stop recording" : "Take photo")
        .accessibilityHint("Hold for a video")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { camera.recording ? camera.finishRecording() : shoot() }
        .accessibilityAction(named: "Record video") { startClip() }
    }

    /// Down starts the clock; a press that lasts starts a video, and dragging up or down then zooms.
    private func shutterMoved(_ drag: DragGesture.Value) {
        guard ready == true, !taking else { return }
        if pressStart == nil {
            pressStart = Date()
            zoomAtPress = camera.zoom
            holdTask = Task {
                try? await Task.sleep(for: .seconds(ShutterTiming.holdAfter))
                guard !Task.isCancelled else { return }
                startClip()
            }
        }
        if holding {
            camera.setZoom(ZoomMath.zoom(start: zoomAtPress, drag: drag.translation.height, min: camera.minZoom, max: camera.maxZoom))
        }
    }

    /// Up: stops the video, or, if it was only a tap, takes the photo.
    private func shutterLifted(_ drag: DragGesture.Value) {
        holdTask?.cancel()
        let start = pressStart
        pressStart = nil
        if holding {
            holding = false
            camera.finishRecording()
        } else if let start, ShutterTiming.isTap(duration: Date().timeIntervalSince(start),
                                                 travel: hypot(drag.translation.width, drag.translation.height)) {
            shoot()
        }
    }

    /// A press whose end never came: whatever it started stops, and the clip it made is kept as if let go.
    private func shutterCancelled() {
        holdTask?.cancel()
        pressStart = nil
        if holding {
            holding = false
            camera.finishRecording()
        }
    }

    private func startClip() {
        guard ready == true, !holding, !camera.recording else { return }
        // The first video asks for the microphone (photos never do). The press that asked doesn't record: one without
        // sound would have gone out silently. The next one does, with sound if it was allowed.
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            holdTask?.cancel()
            pressStart = nil
            Task { await camera.allowSound() }
            return
        }
        holding = true
        Haptics.tick()
        camera.record { made, track in
            holding = false
            // Closed part way through: the camera stopping ended the clip, and it isn't wanted.
            guard let made, !closing else { return }
            filmed(made, track)
            dismiss()
        }
    }

    /// Photos from the library, the same way as "Upload media". What couldn't be added is said before the camera closes.
    private func pickPhotos() {
        guard room > 0 else { note = Self.full; return }
        ChatMediaPicker.present(limit: room, maxSide: Self.maxSide) { picked in
            if !picked.photos.isEmpty { taken(picked.photos) }
            if let clip = picked.clip { filmed(clip, .none) }
            let added = !picked.photos.isEmpty || picked.clip != nil
            if let left = picked.note { leaving = added; note = left } else if added { dismiss() }
        }
    }

    /// A video from the library, with the photo picker. Held in memory, never copied to a file of ours.
    private func pickVideo() {
        #if os(iOS)
        LibraryPicker.present(videosOnly: true) { kind, _ in
            guard case let .clip(clip, track) = kind else { return }
            filmed(clip, track)
            dismiss()
        }
        #endif
    }

    private func shoot() {
        guard ready == true, !taking else { return }
        guard room > 0 else { note = Self.full; return }
        taking = true
        Haptics.tick()
        camera.capture { image in
            guard let image else { taking = false; dismiss(); return }
            // Shrunk and cleaned off the main thread, so the camera doesn't freeze while it's done.
            let maxSide = Self.maxSide
            Task {
                let data = await Task.detached(priority: .userInitiated) { cleanJPEG(image, maxSide: maxSide) }.value
                if let data { taken([data]) }
                dismiss()
            }
        }
    }

    private func face(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(.black.opacity(0.35), in: .circle)
    }
}
