// Websites people name by voice ("open youtube", "search cats on amazon") and their search URLs.

import Foundation
import VeloDiveShared

enum KnownSites {
    struct Site {
        let names: [String]          // spoken names, lowercased
        let home: String             // URL opened for "open <name>"
        let search: String?          // search URL with {q} for the percent-encoded query
        let display: String
    }

    static let all: [Site] = [
        Site(names: ["youtube", "you tube", "yt"], home: "https://www.youtube.com",
             search: "https://www.youtube.com/results?search_query={q}", display: "YouTube"),
        Site(names: ["gmail", "g mail", "google mail", "my email", "my mail", "my inbox"],
             home: "https://mail.google.com", search: "https://mail.google.com/mail/u/0/#search/{q}",
             display: "Gmail"),
        Site(names: ["google", "google search"], home: "https://www.google.com",
             search: "https://www.google.com/search?q={q}", display: "Google"),
        Site(names: ["github", "git hub"], home: "https://github.com",
             search: "https://github.com/search?q={q}", display: "GitHub"),
        Site(names: ["x", "twitter", "x.com", "x dot com"], home: "https://x.com",
             search: "https://x.com/search?q={q}", display: "X"),
        Site(names: ["reddit"], home: "https://www.reddit.com",
             search: "https://www.reddit.com/search/?q={q}", display: "Reddit"),
        Site(names: ["netflix"], home: "https://www.netflix.com",
             search: "https://www.netflix.com/search?q={q}", display: "Netflix"),
        Site(names: ["chatgpt", "chat gpt", "chat g p t", "openai chat"], home: "https://chatgpt.com",
             search: nil, display: "ChatGPT"),
        Site(names: ["claude", "claude ai", "claude.ai"], home: "https://claude.ai", search: nil,
             display: "Claude"),
        Site(names: ["google maps", "maps", "the map", "map"], home: "https://www.google.com/maps",
             search: "https://www.google.com/maps/search/{q}", display: "Google Maps"),
        Site(names: ["amazon"], home: "https://www.amazon.com",
             search: "https://www.amazon.com/s?k={q}", display: "Amazon"),
        Site(names: ["wikipedia", "wiki"], home: "https://www.wikipedia.org",
             search: "https://en.wikipedia.org/wiki/Special:Search?search={q}", display: "Wikipedia"),
        Site(names: ["linkedin", "linked in"], home: "https://www.linkedin.com",
             search: "https://www.linkedin.com/search/results/all/?keywords={q}", display: "LinkedIn"),
        Site(names: ["instagram", "insta"], home: "https://www.instagram.com", search: nil,
             display: "Instagram"),
        Site(names: ["facebook", "fb"], home: "https://www.facebook.com",
             search: "https://www.facebook.com/search/top?q={q}", display: "Facebook"),
        Site(names: ["whatsapp web", "whatsapp", "whats app", "what's app"], home: "https://web.whatsapp.com",
             search: nil, display: "WhatsApp Web"),
    ]

    /// The site a spoken name refers to ("YouTube", "the youtube website"), or nil.
    static func site(named raw: String) -> Site? {
        var n = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
        for p in ["the ", "my "] where n.hasPrefix(p) && !all.contains(where: { $0.names.contains(n) }) {
            n = String(n.dropFirst(p.count))
        }
        for s in [" website", " web site", " site", " page", " homepage", " home page", " dot com"] where n.hasSuffix(s) {
            n = String(n.dropLast(s.count))
        }
        return all.first { $0.names.contains(n) }
    }

    /// The search URL for a query on a site (Google when the site has no search).
    static func searchURL(_ query: String, on site: Site?) -> String? {
        let q = query.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?\"'"))
        guard !q.isEmpty, q.count <= 500 else { return nil }
        let template = site?.search ?? "https://www.google.com/search?q={q}"
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let encoded = q.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return template.replacingOccurrences(of: "{q}", with: encoded)
    }
}
