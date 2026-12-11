import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

/// Photos and videos from the library for a chat message, straight from the attach menu ("Upload media"): up to ten
/// photos, and one video, picked together. Photos come back as cleaned JPEGs, the video as a clip held in memory
/// (mapped from the picker's own file, never copied to a file of ours), still to be made ready for the chat.
@MainActor
enum ChatMediaPicker {
    struct Picked {
        var photos: [Data] = []
        var clip: MemoryClip?
        /// Videos past the first: a message carries one.
        var extraVideos = 0
        /// Items that couldn't be read (an iCloud video while offline, say, or one too big to hold).
        var failed = 0
        /// Photos past what the message has room for (ten in all).
        var dropped = 0

        /// What to tell the person about what was left out, if anything.
        var note: String? {
            var parts: [String] = []
            if extraVideos > 0 { parts.append("Only one video can go at a time, so the first one you picked was added.") }
            if dropped > 0 {
                parts.append(dropped == 1 ? "A message takes up to 10 photos, so one was left out."
                                          : "A message takes up to 10 photos, so \(dropped) were left out.")
            }
            if failed > 0 {
                parts.append(failed == 1 ? "One item couldn't be loaded. If it's kept in iCloud, check you're online and try again."
                                         : "\(failed) items couldn't be loaded. If they're kept in iCloud, check you're online and try again.")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
    }

    /// The biggest video held in memory, as for stories (it's mapped, so mostly the phone's storage).
    nonisolated static let largestVideo = 1_500_000_000

    static func present(limit: Int, maxSide: CGFloat, done: @escaping (Picked) -> Void) {
        #if os(iOS)
        PhotoLibrarySheet.present(limit: limit, maxSide: maxSide, done: done)
        #endif
    }
}

#if os(iOS)
/// Apple's photo picker, shown from UIKit like `LibraryPicker` (SwiftUI's own was closed under other sheets before it
/// could answer), with several items allowed and photos and videos mixed.
@MainActor
private final class PhotoLibrarySheet: NSObject, PHPickerViewControllerDelegate {
    private static var current: PhotoLibrarySheet?
    private var done: ((ChatMediaPicker.Picked) -> Void)?
    private let maxSide: CGFloat

    private init(maxSide: CGFloat, done: @escaping (ChatMediaPicker.Picked) -> Void) {
        self.maxSide = maxSide
        self.done = done
    }

    static func present(limit: Int, maxSide: CGFloat, done: @escaping (ChatMediaPicker.Picked) -> Void) {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .any(of: [.images, .videos])
        configuration.selectionLimit = max(1, limit)
        configuration.selection = .ordered
        // An HDR or otherwise unusual clip is turned into an ordinary one by iOS before the app sees it.
        configuration.preferredAssetRepresentationMode = .compatible
        configuration.dropLocation()
        guard var top = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.keyWindow?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        let controller = PHPickerViewController(configuration: configuration)
        let sheet = PhotoLibrarySheet(maxSide: maxSide, done: done)
        controller.delegate = sheet
        current = sheet
        top.present(controller, animated: true)
    }

    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let providers = results.map(\.itemProvider)
        let movies = providers.contains { $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier) }
        // Every item is asked for here and now, all at once, while the picker is still up. Asking for each only after
        // the one before was done, and after the picker had gone, left the later ones unreadable: picking several
        // photos ended in "Some of it wasn't added".
        let loading = providers.isEmpty ? nil : Task.detached(priority: .userInitiated) { [maxSide] in
            await Self.load(providers, maxSide: maxSide)
        }
        Task { @MainActor in
            picker.dismiss(animated: true)
            guard let loading, let done = self.done else { loading?.cancel(); Self.current = nil; return }
            self.done = nil
            // Said at once: a video kept in iCloud is downloaded first, which can take a while.
            LoadingHUD.show(movies ? "Getting your video…" : "Getting your photos…")
            let picked = await loading.value
            LoadingHUD.hide()
            Self.current = nil
            done(picked)
        }
    }

    /// What one picked item came back as, before photos are made ready.
    private enum Fetched {
        case file(Data)
        case image(UIImage)
        case clip(MemoryClip)
        /// A video past the first: a message carries one, so it isn't read at all.
        case extraVideo
        case failed
    }

    /// Fetched together, then the photos made ready one at a time and in the order picked: each is briefly a
    /// decoded picture, and ten of those at once would be too much memory.
    private nonisolated static func load(_ providers: [NSItemProvider], maxSide: CGFloat) async -> ChatMediaPicker.Picked {
        let isVideo = providers.map { $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier) }
        let firstVideo = isVideo.firstIndex(of: true)
        let fetched = await withTaskGroup(of: (Int, Fetched).self) { group -> [Fetched] in
            for (index, provider) in providers.enumerated() {
                group.addTask {
                    if isVideo[index] {
                        guard index == firstVideo else { return (index, .extraVideo) }
                        return (index, await clip(from: provider).map(Fetched.clip) ?? .failed)
                    }
                    return (index, await picture(from: provider))
                }
            }
            var all = [Fetched](repeating: .failed, count: providers.count)
            for await (index, item) in group { all[index] = item }
            return all
        }
        var picked = ChatMediaPicker.Picked()
        for item in fetched {
            switch item {
            case .clip(let clip): picked.clip = clip
            case .extraVideo: picked.extraVideos += 1
            case .failed: picked.failed += 1
            case .file, .image:
                let photo = autoreleasepool { () -> Data? in
                    switch item {
                    case .file(let data):
                        return cleanJPEG(fromFile: data, maxSide: maxSide)
                            ?? UIImage(data: data).flatMap { cleanJPEG($0, maxSide: maxSide) }
                    case .image(let image): return cleanJPEG(image, maxSide: maxSide)
                    default: return nil
                    }
                }
                if let photo { picked.photos.append(photo) } else { picked.failed += 1 }
            }
        }
        return picked
    }

    /// The picker's file is only there until its callback returns, so it's mapped into memory then.
    private nonisolated static func clip(from provider: NSItemProvider) async -> MemoryClip? {
        await withCheckedContinuation { continuation in
            // The system puts the video in the temporary folder for the length of this callback: a lock's sweep of
            // that folder waits until it has been read.
            let hold = TempFiles.hold()
            provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                defer { TempFiles.release(hold) }
                guard let url, let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                      size > 0, size <= ChatMediaPicker.largestVideo,
                      let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: MemoryClip(bytes))
            }
        }
    }

    /// A photo's file as the picker gives it (its location already taken out on iOS 27), or failing that the picture
    /// itself. Either way it's redrawn before it goes (`load`), which leaves every hidden detail behind.
    private nonisolated static func picture(from provider: NSItemProvider) async -> Fetched {
        let file: Data? = await withCheckedContinuation { continuation in
            let hold = TempFiles.hold()
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                TempFiles.release(hold)
                continuation.resume(returning: data)
            }
        }
        if let file, !file.isEmpty { return .file(file) }
        guard provider.canLoadObject(ofClass: UIImage.self) else { return .failed }
        return await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: UIImage.self) { object, _ in
                continuation.resume(returning: (object as? UIImage).map(Fetched.image) ?? .failed)
            }
        }
    }
}
#endif
