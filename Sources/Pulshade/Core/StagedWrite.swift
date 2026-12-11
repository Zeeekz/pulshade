import Foundation
import os
#if canImport(Darwin)
import Darwin
#endif

/// Puts a sealed file in place whole, without its bytes ever passing through the temporary folder.
///
/// The system's own atomic write stages its file under `tmp/TemporaryItems` and renames it over the destination. That
/// folder is swept when Pulshade starts and locks (`TempFiles`), and a sweep that caught a staging file just as it was
/// renamed reached the live file. Here the staging file is made beside the destination, under a name of its own, and
/// renamed over it: a reader finds the old file or the whole new one, and nothing of it is ever in a folder that is
/// emptied.
///
/// Only for bytes that are already sealed: nothing here encrypts, and nothing falls back to another way of writing.
enum StagedWrite {
    /// What a staging file's name starts with, then 32 random hex characters. No data file, filler, media file or
    /// sealed file of Pulshade's is named like it, so one left by a write the app died in is never taken for any of
    /// them; it is overwritten and removed by the next write in its folder, and at launch.
    static let mark = ".staged-"

    static func isStaging(_ name: String) -> Bool { name.hasPrefix(mark) }

    /// One write at a time, so a staging file found in a folder while this is held can only be a leftover.
    private static let turn = NSLock()

    #if DEBUG
    private struct Hooks {
        var fails: (@Sendable (URL) -> Bool)?
        var staged: (@Sendable (URL) -> Void)?
    }
    private static let hooks = OSAllocatedUnfairLock(initialState: Hooks())
    /// Tests only: a write to a file this says yes for fails before anything is made, as a full disk would.
    static var failsForTests: (@Sendable (URL) -> Bool)? {
        get { hooks.withLock { $0.fails } }
        set { hooks.withLock { $0.fails = newValue } }
    }
    /// Tests only: called with the staging file once it is written, before it is renamed.
    static var stagedForTests: (@Sendable (URL) -> Void)? {
        get { hooks.withLock { $0.staged } }
        set { hooks.withLock { $0.staged = newValue } }
    }
    #endif

    /// Writes `data` to `url`, replacing what is there. `protection` is the file's Data Protection class on iPhone
    /// (macOS, the test build, has none to give). The new file is readable by its owner only. Throws with the old file
    /// untouched if the new one couldn't be written or put in place. `tidy`: staging files left in the folder go first.
    static func write(_ data: Data, to url: URL, protection: Data.WritingOptions, tidy: Bool = true) throws {
        try turn.withLock {
            #if DEBUG
            if failsForTests?(url) == true { throw CocoaError(.fileWriteOutOfSpace) }
            #endif
            let folder = url.deletingLastPathComponent()
            if tidy { removeLeftovers(in: folder) }
            let staging = folder.appendingPathComponent(mark + Data.random(16).hex)
            do {
                var options: Data.WritingOptions = [.withoutOverwriting]
                #if os(iOS)
                options.insert(protection)
                #endif
                try data.write(to: staging, options: options)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
                // On the disk before it takes the old file's place. Not possible on an iPhone that has locked (the file
                // can't be opened again until it unlocks); the write itself still stands.
                if let handle = try? FileHandle(forWritingTo: staging) {
                    try? handle.synchronize()
                    try? handle.close()
                }
                #if DEBUG
                stagedForTests?(staging)
                #endif
                guard rename(staging.path, url.path) == 0 else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
                }
            } catch {
                discard(staging)
                throw error
            }
        }
    }

    /// Overwrites and removes staging files left in a folder by a write the app died in.
    static func clear(_ folder: URL) {
        turn.withLock { removeLeftovers(in: folder) }
    }

    private static func removeLeftovers(in folder: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where isStaging(name) {
            discard(folder.appendingPathComponent(name))
        }
    }

    /// Sealed bytes all the same: overwritten before it is removed, like any other file of Pulshade's.
    private static func discard(_ staging: URL) {
        if let size = (try? staging.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0, size <= 64_000_000 {
            try? Data.random(size).write(to: staging)
        }
        try? FileManager.default.removeItem(at: staging)
    }
}
