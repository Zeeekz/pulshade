import UserNotifications
import Foundation
import CryptoKit
import Security

/// Pulshade's notification helper. iOS runs it for a few seconds whenever a message push arrives, even with the
/// phone locked or the app swiped away. It hands the push's one-time code back to the relay, so the friend who sent
/// the message gets their second tick (see `LockedDelivery`), then shows the notification exactly as it came:
/// "New message", nothing more.
///
/// It holds no keys and opens, collects and sends nothing else: the message itself stays on the relay for Pulshade.
final class NotificationService: UNNotificationServiceExtension {
    private let lock = NSLock()
    private var content: UNNotificationContent?
    private var finish: ((UNNotificationContent) -> Void)?
    private var work: Task<Void, Never>?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock {
            content = request.content
            finish = contentHandler
        }
        let code = LockedDelivery.wakeCode(in: request.content.userInfo)
        work = Task { [weak self] in
            if let code { await Helper.handBack(code) }
            self?.done()
        }
    }

    /// iOS is about to stop the helper: the notification goes as it came.
    override func serviceExtensionTimeWillExpire() {
        work?.cancel()
        done()
    }

    private func done() {
        let (handler, shown) = lock.withLock { () -> (((UNNotificationContent) -> Void)?, UNNotificationContent?) in
            defer { finish = nil }
            return (finish, content)
        }
        if let handler, let shown { handler(shown) }
    }
}

private enum Helper {
    /// Tells the relay the wake-up reached this phone. Quietly does nothing when there's no bundle: the setting is off
    /// (or waiting for a yes to connect), or Pulshade hasn't been opened since it was installed.
    static func handBack(_ code: String) async {
        guard let bundle = HelperStore.load(), let base = URL(string: bundle.relay) else { return }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 20
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        // The same constant the app sends, so helper traffic doesn't stand out as a different client.
        config.httpAdditionalHeaders = ["User-Agent": "pulshade", "Accept-Language": "en"]
        let pinning = Pinning(host: base.host())
        let session = URLSession(configuration: config, delegate: pinning, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: base.appending(path: "v1/rang"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let json = try? JSONSerialization.data(withJSONObject: ["code": code]) else { return }
        _ = try? await pinning.collect(request, body: json, in: session, limit: 4 * 1024)
    }
}

/// The same certificate pin the app uses (`RelayPinning`): when the build names the relay certificate's hashes,
/// only those are accepted. Without one, ordinary certificate checks apply, as in the app.
private final class Pinning: NSObject, URLSessionDataDelegate {
    private let hashes: Set<Data>?
    private let host: String?

    private final class Collected {
        let limit: Int
        var data = Data()
        var response: URLResponse?
        var tooBig = false
        let finish: (Result<(Data, URLResponse), Error>) -> Void
        init(limit: Int, finish: @escaping (Result<(Data, URLResponse), Error>) -> Void) {
            self.limit = limit
            self.finish = finish
        }
    }

    private let collecting = NSLock()
    private var open: [ObjectIdentifier: Collected] = [:]

    /// Sends the request and returns its answer, failing (and cancelling the transfer) as soon as the announced
    /// length, or what has really arrived, passes `limit`.
    func collect(_ request: URLRequest, body: Data, in session: URLSession, limit: Int) async throws -> (Data, URLResponse) {
        let task = session.uploadTask(with: request, from: body)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, URLResponse), Error>) in
                let entry = Collected(limit: limit) { continuation.resume(with: $0) }
                collecting.withLock { open[ObjectIdentifier(task)] = entry }
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let refuse = collecting.withLock { () -> Bool in
            guard let entry = open[ObjectIdentifier(dataTask)] else { return false }
            entry.response = response
            if response.expectedContentLength > Int64(entry.limit) { entry.tooBig = true }
            return entry.tooBig
        }
        completionHandler(refuse ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded = collecting.withLock { () -> Bool in
            guard let entry = open[ObjectIdentifier(dataTask)] else { return false }
            entry.data.append(data)
            if entry.data.count > entry.limit { entry.tooBig = true; entry.data = Data() }
            return entry.tooBig
        }
        if exceeded { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = collecting.withLock({ open.removeValue(forKey: ObjectIdentifier(task)) }) else { return }
        if entry.tooBig {
            entry.finish(.failure(URLError(.dataLengthExceedsMaximum)))
        } else if let error {
            entry.finish(.failure(error))
        } else if let response = entry.response ?? task.response {
            entry.finish(.success((entry.data, response)))
        } else {
            entry.finish(.failure(URLError(.badServerResponse)))
        }
    }

    /// A host as it is compared: lowercase, without a trailing dot, so `relay.example.com.` still finds its pin.
    private static func hostKey(_ raw: String) -> String {
        var host = raw.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    init(host: String?) {
        self.host = host.map(Self.hostKey)
        let configured = (Bundle.main.object(forInfoDictionaryKey: "PulshadeRelayPin") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // A pin that's set but unreadable fails closed, as in the app.
        hashes = configured.isEmpty ? nil : Set(configured.split(separator: ",").compactMap {
            Data(base64Encoded: $0.trimmingCharacters(in: .whitespacesAndNewlines))
        })
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard SecTrustEvaluateWithError(trust, nil) else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        if let hashes {
            // The helper only ever talks to the relay it was configured with. If the certificate's host is not that
            // one (a redirect, which is refused, or a different address), there is nothing to check it against:
            // refuse rather than fall back to plain WebPKI trust while believing the relay is pinned.
            guard let host, Self.hostKey(space.host) == host,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
                  // Same as the app: a pin is either the leaf certificate's hash or its public key's (which survives
                  // renewals). Checking only the certificate hash would make a key-only pin fail the helper shut.
                  Self.accepts(hashes, leaf: leaf) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    private static func accepts(_ hashes: Set<Data>, leaf: SecCertificate) -> Bool {
        if hashes.contains(Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))) { return true }
        return keyInfo(of: leaf).map { hashes.contains(Data(SHA256.hash(data: $0))) } ?? false
    }

    /// The leaf's public key as DER SubjectPublicKeyInfo, the form the app's pin check uses. Only P-256 and P-384
    /// keys (what Let's Encrypt issues) are rebuilt; any other kind is left to the certificate hash.
    private static func keyInfo(of certificate: SecCertificate) -> Data? {
        guard let key = SecCertificateCopyKey(certificate),
              let point = SecKeyCopyExternalRepresentation(key, nil) as Data? else { return nil }
        let header: [UInt8]
        switch point.count {
        case 65: header = [0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                           0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00]
        case 97: header = [0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                           0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22, 0x03, 0x62, 0x00]
        default: return nil
        }
        return Data(header) + point
    }

    /// The relay address is the relay: a redirect is never followed.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
