import Foundation
import Network

/// One https request to an address that was looked up and checked first. The system's own loader looks a name up
/// again when it connects, and a name can answer differently the second time (first a public address, then one inside
/// your own network). Here the connection goes to the checked address itself; the name is used only for the
/// certificate, which must still be valid for it.
enum PinnedFetch {
    struct Reply: Equatable {
        var status: Int
        /// Names in lower case.
        var headers: [String: String]
        var body: Data

        /// Where a redirect points, as written.
        var location: String? { (300..<400).contains(status) ? headers["location"] : nil }
        var mimeType: String? {
            headers["content-type"]?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        }
    }

    static let headLimit = 64 * 1024

    /// The request, with the same few constant headers for everyone, so a site learns neither the app's version nor
    /// the user's language. Nil for an address that can't be written safely on a request line.
    static func request(for url: URL) -> Data? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true), let host = parts.percentEncodedHost, !host.isEmpty else { return nil }
        var target = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        if let query = parts.percentEncodedQuery { target += "?" + query }
        let named = parts.port.map { "\(host):\($0)" } ?? host
        // Nothing that could end the line early or start another header.
        guard (target + named).unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7f }) else { return nil }
        let lines = ["GET \(target) HTTP/1.1", "Host: \(named)", "Accept: text/html,image/*", "User-Agent: pulshade",
                     "Accept-Language: en", "Accept-Encoding: identity", "Connection: close", "", ""]
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    enum Progress: Equatable {
        case more, bad, done(Reply)
    }

    /// Reads an answer as it arrives, a piece at a time, looking at each byte once: a site that sends a byte at a time
    /// costs no more work than one that sends it whole. A body over `limit` is refused, stated or not; with `cut`, its
    /// first `limit` bytes are the answer instead (a page's title and picture are named near its start, however long
    /// the page).
    struct Reader {
        let limit: Int
        let cut: Bool
        private var raw = Data()
        /// Where the search for the end of the head goes on from.
        private var searched = 0
        private var interim = 0
        private var head: (status: Int, headers: [String: String], body: Int)?
        private var chunked = false
        private var stated: Int?
        /// In a chunked body: where the next piece's length line starts, and the pieces so far.
        private var at = 0
        private var out = Data()
        private var over = false

        init(limit: Int, cut: Bool = false) {
            self.limit = limit
            self.cut = cut
        }

        /// How much has arrived in all.
        var count: Int { raw.count }

        /// Takes the next piece. `atEnd` says the other side has closed: a body with no stated length ends there.
        mutating func add(_ piece: Data, atEnd: Bool) -> Progress {
            guard !over else { return .bad }
            raw.append(piece)
            let progress = step(atEnd: atEnd)
            if progress != .more { over = true }
            return progress
        }

        private mutating func step(atEnd: Bool) -> Progress {
            let gap = Data("\r\n\r\n".utf8)
            while head == nil {
                // An interim answer (100, 103) comes before the real one.
                guard interim < 4 else { return .bad }
                let start = raw.startIndex + at
                guard let end = raw.range(of: gap, in: max(start, raw.startIndex + searched - 3)..<raw.endIndex) else {
                    searched = raw.count
                    return raw.count - at > headLimit || atEnd ? .bad : .more
                }
                guard end.lowerBound - start <= headLimit, let text = String(data: raw[start..<end.lowerBound], encoding: .utf8) else { return .bad }
                var lines = text.components(separatedBy: "\r\n")
                let first = lines.removeFirst().split(separator: " ", maxSplits: 2)
                guard first.count >= 2, first[0].hasPrefix("HTTP/1."), first[1].count == 3, let status = Int(first[1]) else { return .bad }
                at = end.upperBound - raw.startIndex
                searched = at
                if (100..<200).contains(status) { interim += 1; continue }
                var headers: [String: String] = [:]
                for line in lines {
                    guard let colon = line.firstIndex(of: ":") else { return .bad }
                    let name = line[..<colon].lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    // Two different lengths, or a length beside a chunked body, is how one answer is passed off as another.
                    if name == "content-length", let seen = headers[name], seen != value { return .bad }
                    headers[name] = value
                }
                if let coding = headers["content-encoding"], coding.lowercased() != "identity" { return .bad }
                if let transfer = headers["transfer-encoding"] {
                    guard transfer.lowercased() == "chunked", headers["content-length"] == nil else { return .bad }
                    chunked = true
                } else if let length = headers["content-length"] {
                    guard length.count <= 12, length.allSatisfy(\.isASCII), length.allSatisfy(\.isNumber), let n = Int(length), n <= limit || cut else { return .bad }
                    stated = n
                }
                head = (status, headers, at)
            }
            guard let head else { return .bad }
            func reply(_ body: Data) -> Progress { .done(Reply(status: head.status, headers: head.headers, body: body)) }
            if chunked {
                switch pieces() {
                case .done(let body): return reply(body)
                case .bad: return .bad
                case .more: return atEnd ? .bad : .more
                }
            }
            let have = raw.count - head.body
            if let stated {
                let wanted = min(stated, limit)
                if have >= wanted { return reply(Data(raw[(raw.startIndex + head.body)...].prefix(wanted))) }
                return atEnd ? .bad : .more
            }
            if have > limit { return cut ? reply(Data(raw[(raw.startIndex + head.body)...].prefix(limit))) : .bad }
            return atEnd ? reply(Data(raw[(raw.startIndex + head.body)...])) : .more
        }

        /// A chunked body: each piece is its length in hex on a line, then that many bytes; a piece of no length ends
        /// it. Goes on from the last whole piece.
        private mutating func pieces() -> Unchunked {
            let newline = Data("\r\n".utf8)
            while true {
                let start = raw.startIndex + at
                guard let end = raw.range(of: newline, in: start..<min(raw.endIndex, start + 66)) else {
                    return raw.endIndex - start > 64 ? .bad : .more
                }
                // Anything after a semicolon is an extension nobody uses.
                guard let line = String(data: raw[start..<end.lowerBound], encoding: .ascii),
                      let hex = line.split(separator: ";", omittingEmptySubsequences: false).first.map({ $0.trimmingCharacters(in: .whitespaces) }),
                      !hex.isEmpty, hex.count <= 8, hex.allSatisfy(\.isHexDigit), let size = Int(hex, radix: 16) else { return .bad }
                if size == 0 { return .done(out) }
                guard out.count + size <= limit || cut else { return .bad }
                let body = end.upperBound
                if out.count + size > limit {
                    // Cut: as much of this piece as fits, once it is here.
                    let room = limit - out.count
                    guard raw.endIndex - body >= room else { return .more }
                    out.append(raw[body..<(body + room)])
                    return .done(out)
                }
                guard raw.endIndex - body >= size + 2 else { return .more }
                out.append(raw[body..<(body + size)])
                guard raw[(body + size)..<(body + size + 2)] == newline else { return .bad }
                at = body + size + 2 - raw.startIndex
            }
        }
    }

    enum Unchunked: Equatable {
        case more, bad, done(Data)
    }

    /// A whole answer (or what there is of one) read in one go.
    static func read(_ raw: Data, atEnd: Bool, limit: Int, cut: Bool = false) -> Progress {
        var reader = Reader(limit: limit, cut: cut)
        return reader.add(raw, atEnd: atEnd)
    }

    /// Asks `address` (a number, already checked) for `url`. Nil for anything but a whole, well-formed answer in time
    /// (with `cut`, the first `limit` bytes of a longer one). The link has to name its site: one that is itself a number
    /// has no name for the certificate to be checked against, and isn't asked.
    static func get(_ url: URL, address: String, limit: Int, cut: Bool = false, seconds: Double = 8) async -> Reply? {
        guard !Task.isCancelled, seconds > 0, url.scheme?.lowercased() == "https", let host = url.host()?.lowercased(),
              let request = request(for: url),
              let port = NWEndpoint.Port(rawValue: UInt16(clamping: url.port ?? 443)), port.rawValue != 0,
              IPv4Address(address) != nil || IPv6Address(address) != nil,
              IPv4Address(host) == nil, IPv6Address(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))) == nil else { return nil }
        let tls = NWProtocolTLS.Options()
        // The certificate has to be good for the name in the link, though the connection is made to a number.
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let parameters = NWParameters(tls: tls)
        // A proxy would look the name up again itself, which is what this is here to avoid; previews aren't made at all
        // while the system has one set (`LinkPreviews.available`).
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(address), port: port, using: parameters)
        let queue = DispatchQueue(label: "pulshade.pinned-fetch")
        let deadline = DispatchTime.now() + seconds
        // However it ends, the connection is closed; one that takes too long is closed under it.
        queue.asyncAfter(deadline: deadline) { connection.cancel() }
        defer { connection.cancel() }

        return await withTaskCancellationHandler {
            guard await ready(connection, on: queue, by: deadline), await send(request, on: connection, queue: queue, by: deadline) else { return nil }
            var reader = Reader(limit: limit, cut: cut)
            while true {
                guard let (piece, ended) = await receive(connection, queue: queue, by: deadline) else { return nil }
                switch reader.add(piece, atEnd: ended) {
                case .done(let reply): return reply
                case .bad: return nil
                case .more: if ended || reader.count > limit + headLimit + 64 * 1024 { return nil }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    /// Answers once, whichever comes first: the connection, or the deadline (a connection closed before it began, or
    /// one that never calls back, must not leave its caller waiting for good).
    private final class Once<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Never>?
        init(_ continuation: CheckedContinuation<Value, Never>, on queue: DispatchQueue, by deadline: DispatchTime, late: Value) {
            self.continuation = continuation
            queue.asyncAfter(deadline: deadline + 0.2) { self.answer(late) }
        }
        func answer(_ value: Value) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }
    }

    private static func ready(_ connection: NWConnection, on queue: DispatchQueue, by deadline: DispatchTime) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = Once(continuation, on: queue, by: deadline, late: false)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.answer(true)
                // Waiting means no route or a refused handshake: not worth the wait for a preview.
                case .failed, .cancelled, .waiting: once.answer(false)
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    private static func send(_ data: Data, on connection: NWConnection, queue: DispatchQueue, by deadline: DispatchTime) async -> Bool {
        await withCheckedContinuation { continuation in
            let once = Once(continuation, on: queue, by: deadline, late: false)
            connection.send(content: data, completion: .contentProcessed { error in once.answer(error == nil) })
        }
    }

    private static func receive(_ connection: NWConnection, queue: DispatchQueue, by deadline: DispatchTime) async -> (Data, Bool)? {
        await withCheckedContinuation { (continuation: CheckedContinuation<(Data, Bool)?, Never>) in
            let once = Once(continuation, on: queue, by: deadline, late: nil)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
                if let data, !data.isEmpty {
                    once.answer((data, complete))
                } else if complete, error == nil {
                    once.answer((Data(), true))
                } else {
                    once.answer(nil)
                }
            }
        }
    }
}
