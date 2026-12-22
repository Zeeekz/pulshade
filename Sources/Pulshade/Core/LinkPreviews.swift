import Foundation
#if canImport(PulshadeShared)
import PulshadeShared
#endif

/// Builds link previews on the sender's device. The receiver only ever sees what's inside the
/// encrypted message; it never fetches anything, so the site never learns who read it.
enum LinkPreviews {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Plain http(s) addresses only.
    static func isWebLink(_ text: String) -> Bool {
        guard text.count <= 2_000, let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return false }
        // Pulshade's own links are opened in Pulshade, never fetched for a preview.
        return (scheme == "http" || scheme == "https") && url.host != nil && WebLinks.parse(url) == nil
    }

    /// The address a tapped link is allowed to open: a plain host name (no look-alike letters, no address, no
    /// `user@`, no port, no hidden characters) over https. A plain http link opens as https, never unencrypted.
    static func openable(_ url: URL?) -> URL? {
        guard let url, url.absoluteString.count <= 2_000, !ProfileLinkKind.hasHidden(url.absoluteString),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host?.lowercased(), ProfileLinkKind.isPlainHost(host) else { return nil }
        parts.scheme = "https"
        parts.host = host
        parts.fragment = nil
        return parts.url
    }

    /// The first web link in some text.
    static func firstLink(in text: String) -> URL? {
        let range = NSRange(text.startIndex..., in: text)
        return detector?.matches(in: text, range: range).compactMap(\.url).first { isWebLink($0.absoluteString) }
    }

    /// Whether the first link in the text is followed by a space or a new line: typing has moved past it. (A full stop or
    /// question mark straight after isn't enough: the link found leaves it off, so "https://example." would count.)
    static func linkIsFinished(in text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = detector?.matches(in: text, range: range).first(where: { $0.url.map { isWebLink($0.absoluteString) } == true }),
              let end = Range(match.range, in: text)?.upperBound else { return false }
        return end < text.endIndex && text[end].isWhitespace
    }

    /// Finding links is slow next to drawing, and a chat redraws its bubbles often, so each text is looked at once.
    /// In memory only, and emptied on lock and Burn with the decoded pictures.
    private final class Linked {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let linkedCache: NSCache<NSString, Linked> = {
        let cache = NSCache<NSString, Linked>()
        cache.countLimit = 600
        return cache
    }()

    static func forgetLinked() { linkedCache.removeAllObjects() }

    /// Text with every web link made clickable.
    static func linked(_ text: String) -> AttributedString {
        if let hit = linkedCache.object(forKey: text as NSString) { return hit.value }
        let made = findLinks(text)
        linkedCache.setObject(Linked(made), forKey: text as NSString)
        return made
    }

    private static func findLinks(_ text: String) -> AttributedString {
        var out = AttributedString(text)
        let range = NSRange(text.startIndex..., in: text)
        for match in detector?.matches(in: text, range: range) ?? [] {
            guard let url = match.url, isWebLink(url.absoluteString), let r = Range(match.range, in: text),
                  let lower = AttributedString.Index(r.lowerBound, within: out),
                  let upper = AttributedString.Index(r.upperBound, within: out) else { continue }
            out[lower..<upper].link = url
            out[lower..<upper].underlineStyle = .single
        }
        return out
    }

    /// Previews are never built with Tor on (or for an onion link): visiting a site from a Tor user's phone is a risk
    /// not worth a picture. Only the page and one picture are fetched.
    static var available: Bool { !Tor.enabled }

    /// Whether the system sends web traffic through a proxy (set for the Wi-Fi network, or by a profile). A preview's
    /// connection goes straight to the address it checked, which would go around that proxy and show the site the
    /// phone's own address, so none is made while one is set.
    static var systemProxySet: Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return false }
        return proxied(settings)
    }

    static func proxied(_ settings: [String: Any]) -> Bool {
        func on(_ key: String) -> Bool { (settings[key] as? NSNumber)?.intValue == 1 }
        func named(_ key: String) -> Bool { (settings[key] as? String).map { !$0.isEmpty } ?? false }
        return (on("HTTPEnable") && named("HTTPProxy")) || (on("HTTPSEnable") && named("HTTPSProxy"))
            || (on("SOCKSEnable") && named("SOCKSProxy")) || (on("ProxyAutoConfigEnable") && named("ProxyAutoConfigURLString"))
            || on("ProxyAutoDiscoveryEnable")
    }

    static func fetch(_ url: URL) async -> LinkPreview? {
        guard available, !Tor.uses(url), !systemProxySet else { return nil }
        // The start of the page is enough: that is where it names its title and picture. Some large sites put a lot in
        // front of them (a video page names its title 900 KB in), so the start is generous.
        guard let (data, mime, page) = await get(url, limit: pageLimit, cut: true), (mime ?? "text/html").contains("html") else { return nil }
        let meta = Meta(html: String(decoding: data, as: UTF8.self))
        var image: Data?
        if let src = meta.image, let imageURL = URL(string: src, relativeTo: page)?.absoluteURL,
           let (raw, _, _) = await get(imageURL, limit: 3 * 1024 * 1024),
           let picture = PlatformImage.checked(raw) {
            image = cleanJPEG(picture, maxSide: 600)
        }
        let site = meta.site ?? page.host()?.replacingOccurrences(of: "www.", with: "")
        guard meta.title != nil || image != nil else { return nil }
        return LinkPreview(url: url.absoluteString, title: meta.title.map { String($0.prefix(200)) }, site: site, image: image)
    }

    static let pageLimit = 2 * 1024 * 1024

    /// Whether a preview may fetch this at all: https, to a site named by name, and nothing Tor should carry. (Plain
    /// http was never fetched: the system refuses it. A link that is a bare number has no name for the site's
    /// certificate to be checked against.)
    static func fetchable(_ url: URL) -> Bool {
        guard isWebLink(url.absoluteString), url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host()?.lowercased(), !Invite.isLocal(host), !Tor.uses(url) else { return false }
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var v4 = in_addr(), v6 = in6_addr()
        return inet_aton(bare, &v4) != 1 && inet_pton(AF_INET6, bare, &v6) != 1
    }

    /// Every address the name resolves to, as numbers, if all of them are public. Empty when any points into your own
    /// network (or this machine), and when the name doesn't resolve.
    nonisolated static func publicAddresses(_ host: String) -> [String] {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var found: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &found) == 0, let first = found else { return [] }
        defer { freeaddrinfo(found) }
        var node: UnsafeMutablePointer<addrinfo>? = first
        var all: [String] = []
        while let current = node {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard let addr = current.pointee.ai_addr,
                  getnameinfo(addr, current.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0
            else { return [] }
            // A link-local address comes back with its interface after a % sign; it is local either way.
            let number = String(cString: buffer)
            if number.contains("%") || Invite.isLocal(number) { return [] }
            if !all.contains(number) { all.append(number) }
            node = current.pointee.ai_next
        }
        return all
    }

    /// Every address the name resolves to must be public. Names that don't resolve are refused.
    nonisolated static func resolvesToPublicAddresses(_ host: String) -> Bool {
        !publicAddresses(host).isEmpty
    }

    /// Fetches a page or a picture of at most `limit` bytes (with `cut`, the first `limit` bytes), following a few redirects. The name is looked up once for
    /// each hop, every address it gives must be public, and the connection is then made to one of those addresses and
    /// no other (`PinnedFetch`): a name that answers differently a moment later gets nowhere.
    private static func get(_ url: URL, limit: Int, cut: Bool = false) async -> (data: Data, mime: String?, page: URL)? {
        var url = url
        // One allowance for the whole way there, redirects and second tries included: a site can't keep a preview
        // going by sending it round and round.
        let patience: Double = cut ? 12 : 8
        let giveUp = Date().addingTimeInterval(patience * 2)
        for _ in 0..<6 {
            guard fetchable(url), let host = url.host()?.lowercased() else { return nil }
            let addresses = await Task.detached { publicAddresses(host) }.value
            var reply: PinnedFetch.Reply?
            // The second is tried when the first can't be reached (a v6 address on a v4-only network, say).
            for address in addresses.prefix(2) {
                let left = giveUp.timeIntervalSinceNow
                guard left > 0.5, !Task.isCancelled else { return nil }
                reply = await PinnedFetch.get(url, address: address, limit: limit, cut: cut, seconds: min(patience, left))
                if reply != nil { break }
            }
            guard let reply else { return nil }
            if let location = reply.location {
                guard let next = URL(string: location, relativeTo: url)?.absoluteURL else { return nil }
                url = next
                continue
            }
            guard (200..<300).contains(reply.status) else { return nil }
            return (reply.body, reply.mimeType, url)
        }
        return nil
    }

    /// The few tags a preview needs, read from the page's head.
    struct Meta {
        var title: String?
        var site: String?
        var image: String?

        init(html: String) {
            var head = String(html.prefix(LinkPreviews.pageLimit))
            // Nothing after the last ">" can be a whole tag. Left in, a page of tags that never close would have each one
            // looked through to the end of the page, which takes hours.
            head = head.lastIndex(of: ">").map { String(head[...$0]) } ?? ""
            var tags: [String: String] = [:]
            for match in head.matches(of: Self.metaTag).prefix(Self.maxTags) {
                let tag = String(head[match.range])
                guard let key = Self.attribute("property", in: tag) ?? Self.attribute("name", in: tag),
                      let value = Self.attribute("content", in: tag) else { continue }
                let k = key.lowercased()
                if tags[k] == nil { tags[k] = value }
            }
            let titleTag = head.firstMatch(of: Self.titleTag).flatMap { $0.output[1].substring.map(String.init) }
            title = (tags["og:title"] ?? tags["twitter:title"] ?? titleTag).flatMap(Self.clean)
            site = tags["og:site_name"].flatMap(Self.clean)
            image = tags["og:image"] ?? tags["og:image:url"] ?? tags["twitter:image"]
        }

        private static let metaTag = try! Regex("<meta\\s[^>]*>").ignoresCase()
        private static let titleTag = try! Regex("<title[^<>]*>([^<]*)</title>").ignoresCase()
        /// Far more than a real page has: a page of nothing else isn't read for ever.
        private static let maxTags = 500

        private static func attribute(_ name: String, in tag: String) -> String? {
            let pattern = try? Regex("\\b\(name)\\s*=\\s*(\"([^\"]*)\"|'([^']*)')").ignoresCase()
            guard let pattern, let match = tag.firstMatch(of: pattern) else { return nil }
            return (match.output[2].substring ?? match.output[3].substring).map { decode(String($0)) }
        }

        private static func clean(_ text: String) -> String? {
            let out = decode(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return out.isEmpty ? nil : out
        }

        private static func decode(_ text: String) -> String {
            var out = text
            for (entity, char) in [("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"),
                                   ("&nbsp;", " "), ("&amp;", "&")] {
                out = out.replacingOccurrences(of: entity, with: char)
            }
            return out
        }
    }
}
