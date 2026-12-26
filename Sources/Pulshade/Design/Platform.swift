import SwiftUI
import ImageIO
import UniformTypeIdentifiers
#if os(macOS)
// macOS: test build only.
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
import PhotosUI
typealias PlatformImage = UIImage
#endif

/// How big a picture that arrived may be before it is refused unread. A small file can claim billions of pixels
/// (a compressed picture inflates enormously), and decoding one would use all the memory there is.
enum ImageLimits {
    static let maxPixels = 50_000_000

    /// How many pictures one file may hold. A photo is one (a HEIF can carry a few: depth, a thumbnail); a TIFF, icon or
    /// HEIF with many more could put a huge one behind a small first one.
    static let maxFrames = 8

    /// Reads only the pictures' headers: false when there's none, too many, or any of them (not only the first: the
    /// system may draw the file's primary one, or the largest) has no readable size or is over `maxPixels`.
    static func isReasonable(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return false }
        let count = CGImageSourceGetCount(source)
        guard count > 0, count <= maxFrames else { return false }
        for index in 0..<count {
            guard let info = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = (info[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let height = (info[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
                  width > 0, height > 0, width <= maxPixels / height else { return false }
        }
        return true
    }
}

extension PlatformImage {
    /// A picture from bytes that came from outside, decoded only if its size is sane.
    static func checked(_ data: Data) -> PlatformImage? {
        ImageLimits.isReasonable(data) ? PlatformImage(data: data) : nil
    }
}

/// Pictures already decoded, so a list that redraws doesn't decode every avatar again. Held in memory only, and
/// emptied by the system when it needs the room.
enum DecodedImages {
    /// The bytes are kept beside the picture so a hit is checked, not trusted: two photos that happen to share a
    /// key can never show one in place of the other.
    private final class Entry {
        let data: Data
        let image: PlatformImage
        init(data: Data, image: PlatformImage) { self.data = data; self.image = image }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 200
        return cache
    }()

    /// `fit` is the longest side, in pixels, the picture is drawn at: a big photo is then decoded once, at the size
    /// it shows, instead of again on every redraw while scrolling.
    static func image(_ data: Data, fit: CGFloat? = nil) -> PlatformImage? {
        let key = "\(data.count)-\(data.hashValue)-\(Int(fit ?? 0))" as NSString
        if let hit = cache.object(forKey: key), hit.data == data { return hit.image }
        guard let made = PlatformImage.checked(data) else { return nil }
        var shown = made
        #if os(iOS)
        let longest = max(made.size.width, made.size.height) * made.scale
        if let fit, longest > fit {
            let ratio = fit / longest
            shown = made.preparingThumbnail(of: CGSize(width: made.size.width * ratio, height: made.size.height * ratio)) ?? made
        } else {
            shown = made.preparingForDisplay() ?? made
        }
        #endif
        cache.setObject(Entry(data: data, image: shown), forKey: key)
        return shown
    }

    /// The picture if it has been decoded already, without decoding it now.
    static func cached(_ data: Data, fit: CGFloat? = nil) -> PlatformImage? {
        let key = "\(data.count)-\(data.hashValue)-\(Int(fit ?? 0))" as NSString
        if let hit = cache.object(forKey: key), hit.data == data { return hit.image }
        return nil
    }

    /// Decodes away from the main thread, so a chat full of photos scrolls while they're made ready.
    static func decoded(_ data: Data, fit: CGFloat? = nil) async -> PlatformImage? {
        if let hit = cached(data, fit: fit) { return hit }
        return await Task.detached(priority: .userInitiated) { image(data, fit: fit) }.value
    }

    private static let sizes: NSCache<NSString, NSValue> = {
        let cache = NSCache<NSString, NSValue>()
        cache.countLimit = 2000
        return cache
    }()

    /// The picture's shape, the way it is shown (turned upright), read from its header alone: enough to lay out a
    /// bubble before the picture itself is decoded. Nil for anything that isn't a sane picture.
    static func size(of data: Data) -> CGSize? {
        let key = "\(data.count)-\(data.hashValue)" as NSString
        if let hit = sizes.object(forKey: key) {
            #if os(iOS)
            return hit.cgSizeValue
            #else
            return hit.sizeValue
            #endif
        }
        guard ImageLimits.isReasonable(data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let info = CGImageSourceCopyPropertiesAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) as? [CFString: Any],
              let width = (info[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (info[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        // Orientations 5 to 8 are stored on their side.
        let turned = ((info[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        let size = turned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        #if os(iOS)
        sizes.setObject(NSValue(cgSize: size), forKey: key)
        #else
        sizes.setObject(NSValue(size: size), forKey: key)
        #endif
        return size
    }

    /// Burn and lock: nothing decoded stays behind.
    static func forget() {
        cache.removeAllObjects()
        sizes.removeAllObjects()
    }
}

/// A photo in a chat, decoded in the background the first time it shows; a quiet tile stands in for that moment.
struct ChatPhoto: View {
    var data: Data
    var fit: CGFloat = 1100
    @State private var image: PlatformImage?

    var body: some View {
        ZStack {
            if let shown = DecodedImages.cached(data, fit: fit) ?? image {
                Image(platformImage: shown).resizable().scaledToFill()
            } else {
                Ink.text.opacity(0.08)
            }
        }
        .task(id: data.count ^ data.hashValue) {
            guard DecodedImages.cached(data, fit: fit) == nil else { return }
            image = await DecodedImages.decoded(data, fit: fit)
        }
    }
}

/// The few system services the screens use, kept in one place. On macOS (the test build only) they do nothing.
enum Platform {
    /// Whether the person asked the system for less movement. Looping animations stay still when they did.
    @MainActor static var reduceMotion: Bool {
        #if os(iOS)
        UIAccessibility.isReduceMotionEnabled
        #else
        false
        #endif
    }

    /// Waits for whatever sheet is on its way out to be gone (a second and a half at most): one opened before then is dropped.
    @MainActor static func sheetsClosed() async {
        #if os(iOS)
        for _ in 0..<30 {
            let root = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }.first
            guard root?.presentedViewController != nil else { return }
            try? await Task.sleep(for: .milliseconds(50))
        }
        #endif
    }

    @MainActor static var isActive: Bool {
        #if os(iOS)
        UIApplication.shared.applicationState == .active
        #else
        false
        #endif
    }

    @MainActor static func open(_ url: URL) {
        #if os(iOS)
        UIApplication.shared.open(url)
        #endif
    }

    /// Pulshade's own page in the iPhone's Settings, where the camera and microphone are allowed.
    @MainActor static func openSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #endif
    }

    @MainActor static func setBadge(_ count: Int) {
        #if os(iOS)
        UNUserNotificationCenter.current().setBadgeCount(count)
        #endif
    }

    /// Copies a picture, staying on this device (no Universal Clipboard), and asks clipboard managers not to keep it.
    @MainActor static func copyImage(_ jpeg: Data) {
        #if os(iOS)
        // A picture isn't left on the clipboard for good, any more than text is.
        ClipboardGuard.shared.write([[UTType.jpeg.identifier: jpeg]],
                                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
        #endif
    }

    /// The text on the clipboard, read only when the person taps Paste (iOS may ask them first). Nil when there is none.
    @MainActor static func pastedText() -> String? {
        #if os(iOS)
        UIPasteboard.general.string
        #else
        nil
        #endif
    }

    /// Copies text and wipes it from the clipboard later, if nothing else was copied since. It stays on this
    /// device (no Universal Clipboard), and clipboard managers are asked not to keep it. Two minutes unless a
    /// shorter or longer time is given.
    @MainActor static func copy(_ text: String, clearAfter seconds: Double? = 120) {
        #if os(iOS)
        var options: [UIPasteboard.OptionsKey: Any] = [.localOnly: true]
        if let seconds { options[.expirationDate] = Date().addingTimeInterval(seconds) }
        ClipboardGuard.shared.write([[UTType.plainText.identifier: text]], options: options)
        #endif
    }
}

#if os(iOS)
/// The system's own Copy (on selected text in a message, a note, a code) puts text on the clipboard for good and lets
/// it travel to the owner's other devices. Whatever is copied inside Pulshade is put there again at once the way
/// `Platform.copy` does it: on this device only, gone after two minutes.
@MainActor
final class ClipboardGuard {
    static let shared = ClipboardGuard()
    /// The clipboard's count after Pulshade's own last write, which needs no second one.
    private var own = -1
    /// While Pulshade itself is writing. The clipboard says it changed before the write returns, so the count alone
    /// would take that write for the system's and write again, without end.
    private var writing = false

    /// Every write Pulshade makes to the clipboard goes through here.
    func write(_ items: [[String: Any]], options: [UIPasteboard.OptionsKey: Any]) {
        writing = true
        defer { writing = false }
        UIPasteboard.general.setItems(items, options: options)
        own = UIPasteboard.general.changeCount
    }
    private var installed = false

    func install() {
        guard !installed else { return }
        installed = true
        // Sent only for changes made inside this app.
        NotificationCenter.default.addObserver(forName: UIPasteboard.changedNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ClipboardGuard.shared.changed() }
        }
    }

    private func changed() {
        let board = UIPasteboard.general
        guard !writing, board.changeCount != own else { return }
        let items = board.items
        guard !items.isEmpty else { own = board.changeCount; return }
        write(items, options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
    }
}
#endif

extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

extension PlatformImage {
    var cgImageValue: CGImage? {
        #if os(macOS)
        cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        cgImage
        #endif
    }

    static func from(cgImage: CGImage) -> PlatformImage {
        #if os(macOS)
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        UIImage(cgImage: cgImage)
        #endif
    }
}

/// Redraws a picture into a fresh JPEG. Re-drawing the pixels drops metadata such as GPS location
/// and camera serial numbers.
func cleanJPEG(_ image: PlatformImage, maxSide: CGFloat) -> Data? {
    guard let cg = image.cgImageValue else { return nil }
    // The size the picture is seen at. An iPhone photo's pixels are stored sideways, with a rotation to stand it
    // upright; measuring the pixels instead would squeeze the upright picture into a sideways frame.
    var (width, height) = (cg.width, cg.height)
    #if os(iOS)
    if [.left, .leftMirrored, .right, .rightMirrored].contains(image.imageOrientation) { swap(&width, &height) }
    #endif
    let scale = min(1, maxSide / CGFloat(max(width, height)))
    let w = Int(CGFloat(width) * scale), h = Int(CGFloat(height) * scale)
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    ctx.interpolationQuality = .high
    #if os(iOS)
    // UIKit images can carry a rotation; draw upright.
    if image.imageOrientation != .up {
        UIGraphicsBeginImageContextWithOptions(CGSize(width: w, height: h), true, 1)
        image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
        let upright = UIGraphicsGetImageFromCurrentImageContext()?.cgImage
        UIGraphicsEndImageContext()
        if let upright { ctx.draw(upright, in: CGRect(x: 0, y: 0, width: w, height: h)) }
    } else {
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    #else
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    #endif
    guard let out = ctx.makeImage() else { return nil }
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return data as Data
}

/// A picture's file (JPEG, HEIC, PNG and the like) made into a clean JPEG of at most `maxSide`, read at that size
/// rather than decoded whole first: a 24-megapixel photo is about 100 MB once decoded, and ten picked together
/// was too much. Turned upright from its orientation tag, then redrawn by `cleanJPEG`, so nothing of the file's
/// details (location, camera, times) comes along. Nil if it can't be read.
func cleanJPEG(fromFile data: Data, maxSide: CGFloat) -> Data? {
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
          CGImageSourceGetCount(source) > 0 else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxSide)),
        kCGImageSourceShouldCacheImmediately: true,
    ]
    guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return cleanJPEG(PlatformImage.from(cgImage: picture), maxSide: maxSide)
}

/// Picks a photo with the photo picker and hands back a cleaned JPEG. With a crop frame, the picture is framed
/// first (zoom and move), as on Instagram.
struct ImagePickButton<Label: View>: View {
    var maxSide: CGFloat
    var crop: CropFrame? = nil
    /// When there is already a picture, tapping asks whether to change or remove it.
    var hasImage = false
    var removeTitle = "Remove picture"
    var onRemove: (() -> Void)? = nil
    var picked: (Data) -> Void = { _ in }
    @ViewBuilder var label: Label
    @State private var pending: PendingCrop?
    @State private var asking = false
    /// The picture chosen couldn't be read.
    @State private var failed = false
    #if os(iOS)
    @State private var choosing = false
    @State private var item: PhotosPickerItem?
    #endif

    var body: some View {
        Button {
            if hasImage, onRemove != nil { asking = true } else { choose() }
        } label: { label }
            .confirmationDialog("", isPresented: $asking, titleVisibility: .hidden) {
                Button("Choose a new picture") { choose() }
                Button(removeTitle, role: .destructive) { onRemove?() }
                Button("Cancel", role: .cancel) {}
            }
            #if os(iOS)
            .photosPicker(isPresented: $choosing, selection: $item, matching: .images)
            .modifier(PickerDropsLocation())
            .onChange(of: item) { _, new in
                guard let new else { return }
                Task {
                    if let raw = try? await new.loadTransferable(type: Data.self), let image = UIImage(data: raw) {
                        await use(image)
                    } else {
                        failed = true
                    }
                    item = nil
                }
            }
            .alert("That photo couldn't be loaded", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("If it's kept in iCloud, check you're online and try again, or choose another photo.")
            }
            #endif
            .cropper($pending, frame: crop ?? .avatar, done: picked)
    }

    /// Off the main thread, so the screen doesn't freeze while a big photo is redrawn.
    private func use(_ image: PlatformImage) async {
        if crop != nil {
            pending = PendingCrop(image: image)
            return
        }
        let maxSide = maxSide
        let data = await Task.detached(priority: .userInitiated) { cleanJPEG(image, maxSide: maxSide) }.value
        if let data { picked(data) } else { failed = true }
    }

    private func choose() {
        #if os(iOS)
        choosing = true
        #endif
    }
}

#if os(iOS)
/// Has Apple's photo picker take out a photo's location and caption before handing it to Pulshade, so the picker
/// no longer says "Location included". Pulshade redraws every picture anyway (`cleanJPEG`), which drops them too;
/// this keeps them from reaching the app at all. Before iOS 27 there is no such setting and the redraw does it.
struct PickerDropsLocation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            content.photosPickerMetadataOptions([.removeLocation, .removeCaptions])
        } else {
            content
        }
    }
}

extension PHPickerConfiguration {
    /// The UIKit picker's side of `PickerDropsLocation`.
    mutating func dropLocation() {
        if #available(iOS 27, *) { metadataOptions = [.removeLocation, .removeCaptions] }
    }
}
#endif

/// Hosts a CALayer-backed view, such as a camera preview.
#if os(macOS)
// macOS: test build only.
struct LayerView: View {
    let layer: CALayer
    var body: some View { EmptyView() }
}
#else
struct LayerView: UIViewRepresentable {
    let layer: CALayer
    final class Host: UIView {
        var hosted: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            hosted?.frame = bounds
        }
    }
    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.hosted = layer
        view.layer.addSublayer(layer)
        return view
    }
    func updateUIView(_ view: Host, context: Context) {}
}
#endif

#if os(iOS)
/// Closes the keyboard when you tap outside a text box, anywhere in the app.
@MainActor
final class KeyboardDismisser: NSObject, UIGestureRecognizerDelegate {
    static let shared = KeyboardDismisser()
    /// Off while a chat is open: there, taps on the send button mustn't close the keyboard.
    var enabled = true
    private var installed = false

    static func hide() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func install() {
        guard !installed, let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else { return }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        window.addGestureRecognizer(tap)
        installed = true
    }

    @objc private func tapped() {
        if enabled { Self.hide() }
    }

    nonisolated func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Taps on a text box (or anything inside one) keep the keyboard up.
        MainActor.assumeIsolated {
            var view = touch.view
            while let current = view {
                if current is UITextInput { return false }
                view = current.superview
            }
            return true
        }
    }

    nonisolated func gestureRecognizer(_ gesture: UIGestureRecognizer,
                                       shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif

/// Where on screen the open chat's received messages are. A swipe to the right that starts on one replies to it, so
/// there the swipe back from anywhere stands aside (the one from the screen's left edge still goes back).
@MainActor final class ReplySwipeZones {
    static let shared = ReplySwipeZones()
    var frames: [UUID: CGRect] = [:]

    func contains(_ point: CGPoint) -> Bool {
        frames.values.contains { $0.contains(point) }
    }
}

#if os(iOS)
/// Hiding the system navigation bar also switches off iOS's swipe-from-the-edge to go back.
/// This turns it back on for every navigation stack in the app, both from the edge and from anywhere on the screen.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
        // Swiping right from anywhere on the screen goes back too, with the screen following the finger.
        if #available(iOS 26.0, *) { interactiveContentPopGestureRecognizer?.delegate = self }
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Never on the first screen, and never while a screen is still sliding in or out: a swipe back that starts
        // in the middle of a chat opening leaves the stack half-moved, with the screen frozen until the app is closed.
        // (iOS checks this itself, but only while it is the gesture's delegate.)
        guard viewControllers.count > 1, transitionCoordinator == nil else { return false }
        // The swipe from anywhere only takes a drag that is plainly sideways and towards "back", so scrolling a chat
        // and swiping a message to reply never start it.
        if #available(iOS 26.0, *), gestureRecognizer === interactiveContentPopGestureRecognizer,
           let pan = gestureRecognizer as? UIPanGestureRecognizer {
            // Not over a received message in the open chat (the stack on the main screen, not one inside a sheet):
            // there a swipe to the right replies.
            let started = pan.location(in: nil), moved = pan.translation(in: nil)
            if presentingViewController == nil,
               ReplySwipeZones.shared.contains(CGPoint(x: started.x - moved.x, y: started.y - moved.y)) { return false }
            let v = pan.velocity(in: view)
            let back = view.effectiveUserInterfaceLayoutDirection == .rightToLeft ? -v.x : v.x
            return back > 0 && back > abs(v.y) * 1.5
        }
        return true
    }
}
#endif
