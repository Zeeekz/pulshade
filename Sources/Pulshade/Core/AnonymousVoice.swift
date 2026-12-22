import Foundation
import AVFoundation
import Speech

/// An anonymous voice note: what you said is turned into text on this device, and that text is read out by a stock
/// computer voice. Only the computer voice's recording is sent, so your own voice never leaves the phone.
///
/// Speech recognition is held to the device. If the device can't do it for your language, nothing is sent at all:
/// there's never a quiet fallback to Apple's servers or to your real voice.
enum AnonymousVoice {
    /// The most text one note reads out: more than fast talking fills a recording with (`VoiceRecorder.maxDuration`). A
    /// longer one is refused, never cut: half of what someone said must not go out as if it were all of it.
    static let longestText = 2_500
    /// The most the finished note may weigh, so it still fits in one message to an app that takes its sound that way.
    static let largestNote = 1_000_000

    enum Failure: LocalizedError, Equatable {
        case notAllowed
        case notOnDevice
        case nothingHeard
        case couldNotSpeak
        case tooLong

        var errorDescription: String? {
            switch self {
            case .notAllowed:
                "Anonymous voice needs Speech Recognition. Turn it on for PULSHADE in Settings, then try again."
            case .notOnDevice:
                "This iPhone can't turn speech into text on the device for your language, so nothing was sent. PULSHADE never sends your voice to Apple to do it."
            case .nothingHeard:
                "No words were heard, so nothing was sent."
            case .couldNotSpeak:
                "The computer voice couldn't read the text, so nothing was sent."
            case .tooLong:
                "That was too long for a computer voice to read out, so nothing was sent. Record a shorter one and try again."
            }
        }
    }

    /// The recogniser for the device's language, or nil if it can't run on the device.
    private static func recognizer() -> SFSpeechRecognizer? {
        guard let r = SFSpeechRecognizer(), r.supportsOnDeviceRecognition else { return nil }
        return r
    }

    private static func allowed() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { done in
                SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }

    /// Turns the recording into text, on this device only. Returns the text and the language it was heard in.
    static func transcribe(_ buffers: [AVAudioPCMBuffer]) async throws -> (text: String, language: String) {
        guard await allowed() else { throw Failure.notAllowed }
        guard let recognizer = recognizer() else { throw Failure.notOnDevice }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        // Partial results too, so if the recogniser ends with an error after hearing words, those words are kept.
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        for b in buffers { request.append(b) }
        request.endAudio()

        let text: String = try await withCheckedThrowingContinuation { done in
            let once = Once()
            let heard = Heard()
            _ = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    heard.text = result.bestTranscription.formattedString
                    if result.isFinal { once.run { done.resume(returning: heard.text) } }
                }
                if error != nil {
                    // An error with nothing heard is how the recogniser reports silence; with words, keep them.
                    let text = heard.text
                    once.run {
                        if text.isEmpty { done.resume(throwing: Failure.nothingHeard) } else { done.resume(returning: text) }
                    }
                }
            }
        }
        return (try words(in: text), recognizer.locale.identifier)
    }

    /// The words to read out, whole. Throws when there are none, or more than one note reads out.
    static func words(in text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.nothingHeard }
        guard trimmed.count <= longestText else { throw Failure.tooLong }
        return trimmed
    }

    /// Reads the text out in Apple's stock voice for the language and records it, in memory only, as a voice note.
    static func speak(_ text: String, language: String) async throws -> VoiceNote {
        let words = try Self.words(in: text)
        let utterance = AVSpeechUtterance(string: words)
        let code = Locale(identifier: language).language.languageCode?.identifier
        utterance.voice = AVSpeechSynthesisVoice(language: language.replacingOccurrences(of: "_", with: "-"))
            ?? code.flatMap { AVSpeechSynthesisVoice(language: $0) }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate

        let collected = Collected()
        let synthesizer = AVSpeechSynthesizer()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let once = Once()
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    once.run { done.resume() }
                    return
                }
                if !collected.add(pcm) { once.run { done.resume(throwing: Failure.couldNotSpeak) } }
            }
        }
        // The synthesizer stops writing if it's freed, so it's held until the last buffer has come in.
        withExtendedLifetime(synthesizer) {}
        guard let note = collected.note() else { throw Failure.couldNotSpeak }
        guard note.audio.count <= largestNote else { throw Failure.tooLong }
        return note
    }

    /// The computer voice's audio as it arrives: encoded straight to AAC, with a loudness sample per stretch.
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var stream: AACStream?
        private var frames: Double = 0
        private var rate: Double = 0
        private var levels: [UInt8] = []

        /// False if the audio can't be encoded.
        func add(_ buffer: AVAudioPCMBuffer) -> Bool {
            lock.withLock {
                if stream == nil {
                    stream = AACStream(input: buffer.format)
                    rate = buffer.format.sampleRate
                }
                guard let stream, rate > 0 else { return false }
                stream.append(buffer)
                frames += Double(buffer.frameLength)
                levels.append(UInt8(max(0, min(1, AACStream.level(of: buffer))) * 255))
                return true
            }
        }

        func note() -> VoiceNote? {
            lock.withLock {
                guard let stream, rate > 0 else { return nil }
                let audio = stream.finish()
                let duration = frames / rate
                guard !audio.isEmpty, duration >= 0.3 else { return nil }
                return VoiceNote(audio: audio, duration: duration, levels: VoiceRecorder.downsample(levels, to: 48))
            }
        }
    }

    /// The latest words the recogniser has heard.
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        var text: String {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    /// Lets a continuation be resumed only once, whichever callback gets there first.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func run(_ body: () -> Void) {
            let first = lock.withLock { () -> Bool in
                defer { done = true }
                return !done
            }
            if first { body() }
        }
    }
}
