import Foundation
import SwiftSoup
import os

private let log = Logger(subsystem: "com.dajver.one.hd", category: "UkrainianDub")

/// What the 1hd.one watch page tells us about the item being played — enough to find
/// the same title on another site.
struct WatchPageInfo: Equatable {
    let title: String
    let year: Int?
    /// Both set for a TV episode (parsed from `/series/<slug>/<season>-<episode>/`).
    let season: Int?
    let episode: Int?

    var isEpisode: Bool { season != nil && episode != nil }

    /// Parses `<title>1HD | Watch Inception (2010) Online free on 1HD</title>` and the URL.
    static func parse(html: String, url: String) -> WatchPageInfo? {
        guard let rawTitle = try? SwiftSoup.parse(html).title() else { return nil }
        let title: String
        var year: Int?
        if let m = rawTitle.firstMatch(of: #/Watch (.+) \((\d{4})\) Online/#) {
            title = String(m.1)
            year = Int(m.2)
        } else if let m = rawTitle.firstMatch(of: #/Watch (.+?) Online/#) {
            title = String(m.1)
        } else {
            return nil
        }
        var season: Int?
        var episode: Int?
        if let m = url.firstMatch(of: #/\/(\d+)-(\d+)\/?$/#) {
            season = Int(m.1)
            episode = Int(m.2)
        }
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        return WatchPageInfo(title: trimmed, year: year, season: season, episode: episode)
    }
}

/// A Ukrainian-dubbed stream of the item being played.
struct DubSource: Hashable, Identifiable {
    var id: String { streamUrl }
    /// Shown in the player's Audio picker, e.g. "Українська · багатоголосий закадровий".
    let name: String
    let streamUrl: String
    /// Sent as Referer/Origin by the player.
    let referer: String
}

/// The audio the user last picked, applied to every movie / episode opened afterwards.
/// `nil` = the original (English) audio served by the 1hd.one servers.
enum AudioPreference {
    private static let key = "player.preferredDub"

    static var preferredDubName: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// Finds Ukrainian dubs on UAFLIX (uafix.net).
///
/// 1hd.one only serves the original audio, so dubs come from a second site. The flow:
/// search UAFLIX by the English title → keep results whose "Українська назва / English
/// title" heading matches exactly → confirm the year on the details page → read the
/// player embed. Movies embed a direct `.m3u8`; series embed a JSON playlist
/// (`dub → season → episode → .m3u8`). Each title is looked up once per session.
actor UkrainianDubRepository {
    static let shared = UkrainianDubRepository()

    static let siteHost = "https://uafix.net"
    /// The embed host refuses requests without a UAFLIX Referer.
    private static let referer = "https://uafix.net/"

    private struct EpisodeStream {
        let dub: String
        let season: Int
        let episode: Int
        let url: String
    }

    private enum Catalog {
        case movie([DubSource])
        case show([EpisodeStream])
        case none
    }

    private var cache: [String: Catalog] = [:]
    private var inFlight: [String: Task<Catalog, Never>] = [:]

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config)
    }()

    /// Dubs available for this movie / episode (empty when UAFLIX doesn't have it).
    func dubs(for info: WatchPageInfo) async -> [DubSource] {
        let key = "\(Self.normalize(info.title))|\(info.year ?? 0)|\(info.isEpisode)"
        let catalog: Catalog
        if let cached = cache[key] {
            catalog = cached
        } else if let running = inFlight[key] {
            catalog = await running.value
        } else {
            let task = Task { await self.load(info) }
            inFlight[key] = task
            catalog = await task.value
            inFlight[key] = nil
            cache[key] = catalog
        }

        switch catalog {
        case .none:
            return []
        case .movie(let sources):
            return info.isEpisode ? [] : sources
        case .show(let episodes):
            guard let season = info.season, let episode = info.episode else { return [] }
            return episodes
                .filter { $0.season == season && $0.episode == episode }
                .map { DubSource(name: Self.displayName($0.dub), streamUrl: $0.url, referer: Self.referer) }
        }
    }

    // MARK: - Lookup

    private func load(_ info: WatchPageInfo) async -> Catalog {
        let wanted = Self.normalize(info.title)
        guard !wanted.isEmpty else { return .none }
        // The site's search is literal about punctuation ("Ocean's" ≠ "oceans"), so try
        // the title as-is first, then the punctuation-free form.
        var candidates: [String] = []
        let queries = info.title == wanted ? [wanted] : [info.title, wanted]
        for query in queries {
            candidates = await searchCandidates(query: query, wanted: wanted)
            if !candidates.isEmpty { break }
        }

        for href in candidates.prefix(4) {
            let url = href.hasPrefix("http") ? href : Self.siteHost + href
            guard let page = await fetch(url) else { continue }
            guard Self.yearMatches(page: page, year: info.year) else { continue }
            guard let embed = Self.embedUrl(in: page) else { continue }
            // `/serial/<id>` embeds a season playlist, `/vod/<id>` a single video.
            let isSerialEmbed = embed.contains("/serial/")
            guard isSerialEmbed == info.isEpisode else { continue }
            guard let embedHtml = await fetch(embed, referer: Self.referer),
                  let file = Self.fileValue(in: embedHtml) else { continue }

            if info.isEpisode {
                let episodes = Self.parsePlaylist(file)
                log.info("UAFLIX show '\(info.title)': \(episodes.count) episode streams")
                if !episodes.isEmpty { return .show(episodes) }
            } else {
                let sources = Self.parseMovie(file)
                log.info("UAFLIX movie '\(info.title)': \(sources.count) streams")
                if !sources.isEmpty { return .movie(sources) }
            }
        }
        log.info("UAFLIX: no Ukrainian dub for '\(info.title)' (\(candidates.count) title matches)")
        return .none
    }

    /// Search result links whose "Українська назва / English Title" heading has a part
    /// that matches `wanted` exactly (the search itself is fuzzy).
    private func searchCandidates(query: String, wanted: String) async -> [String] {
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? query
        let searchUrl = "\(Self.siteHost)/index.php?do=search&subaction=search&story=\(encoded)"
        guard let html = await fetch(searchUrl),
              let doc = try? SwiftSoup.parse(html),
              let results = try? doc.select("a.sres-wrap").array() else { return [] }
        var candidates: [String] = []
        for result in results {
            guard let href = try? result.attr("href"), !href.isEmpty,
                  let heading = try? result.select("h2").text() else { continue }
            let parts = heading.components(separatedBy: " / ").map(Self.normalize)
            if parts.contains(wanted) { candidates.append(href) }
        }
        return candidates
    }

    private func fetch(_ urlString: String, referer: String? = nil) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(Config.userAgent, forHTTPHeaderField: "User-Agent")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Parsing

    /// Lowercased letters/digits separated by single spaces ("Ocean's Eleven" → "oceans eleven").
    static func normalize(_ s: String) -> String {
        let folded = s.replacingOccurrences(of: "&", with: " and ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var out = ""
        for ch in folded {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
            } else if ch.isWhitespace || ch == "-" || ch == ":" || ch == "," || ch == "." || ch == "/" {
                out.append(" ")
            } // apostrophes and other punctuation are dropped
        }
        return out.split(separator: " ").joined(separator: " ")
    }

    /// The details page states the year in its og:title / description meta
    /// ("Початок / Inception (2010)", "(фільм 2023)"). Unknown on either side → accept.
    private static func yearMatches(page: String, year: Int?) -> Bool {
        guard let year else { return true }
        guard let doc = try? SwiftSoup.parse(page) else { return true }
        let meta = [
            (try? doc.select("meta[property=og:title]").attr("content")) ?? "",
            (try? doc.select("meta[name=description]").attr("content")) ?? "",
            (try? doc.select("meta[itemprop=description]").attr("content")) ?? ""
        ].joined(separator: " ")
        let years = meta.matches(of: #/\b(19\d{2}|20\d{2})\b/#).compactMap { Int($0.1) }
        guard !years.isEmpty else { return true }
        return years.contains { abs($0 - year) <= 1 }
    }

    private static func embedUrl(in page: String) -> String? {
        guard let doc = try? SwiftSoup.parse(page),
              let frames = try? doc.select("iframe[src]").array() else { return nil }
        for frame in frames {
            guard let src = try? frame.attr("src") else { continue }
            if src.contains("/serial/") || src.contains("/vod/") {
                return src.hasPrefix("//") ? "https:" + src : src
            }
        }
        return nil
    }

    /// The player config's `file:` value — a plain URL (movies) or a JSON playlist (series).
    private static func fileValue(in html: String) -> String? {
        guard let marker = html.range(of: #"file\s*:\s*['"]"#, options: .regularExpression) else { return nil }
        let quote = html[html.index(before: marker.upperBound)]
        let rest = html[marker.upperBound...]
        if rest.hasPrefix("[") {
            // Ukrainian titles contain apostrophes, so don't stop at the first quote —
            // the JSON ends at "]'".
            guard let end = rest.range(of: "]\(quote)") else { return nil }
            return String(rest[rest.startIndex..<end.lowerBound]) + "]"
        }
        guard let end = rest.firstIndex(of: quote) else { return nil }
        return String(rest[rest.startIndex..<end])
    }

    private static func streamUrl(in file: String) -> String? {
        // Usually a bare URL; tolerate the "[1080p]url,[720p]url" multi-quality form.
        file.firstMatch(of: #/https?:\/\/[^\s,\[\]"']+\.m3u8[^\s,\[\]"']*/#).map { String($0.0) }
    }

    private static func parseMovie(_ file: String) -> [DubSource] {
        if file.hasPrefix("[") {
            return leaves(of: file).compactMap { path, url in
                let dub = path.joined(separator: " · ")
                return DubSource(name: displayName(dub), streamUrl: url, referer: referer)
            }
        }
        guard let url = streamUrl(in: file) else { return [] }
        return [DubSource(name: displayName(""), streamUrl: url, referer: referer)]
    }

    private static func parsePlaylist(_ file: String) -> [EpisodeStream] {
        guard file.hasPrefix("[") else { return [] }
        var result: [EpisodeStream] = []
        for (path, url) in leaves(of: file) {
            guard let leafTitle = path.last,
                  let episode = leafTitle.firstMatch(of: #/(\d+)/#).flatMap({ Int($0.1) }) else { continue }
            var season = 1
            var dubParts: [String] = []
            for part in path.dropLast() {
                if let m = part.firstMatch(of: #/(?i)(?:сезон|season)\s*(\d+)/#), let n = Int(m.1) {
                    season = n
                } else {
                    dubParts.append(part)
                }
            }
            result.append(EpisodeStream(dub: dubParts.joined(separator: " · "), season: season,
                                        episode: episode, url: url))
        }
        return result
    }

    /// Flattens a `[{title, folder: [...]}, {title, file}]` tree into (title path, stream URL).
    private static func leaves(of json: String) -> [([String], String)] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var out: [([String], String)] = []
        func walk(_ nodes: [[String: Any]], _ path: [String]) {
            for node in nodes {
                let title = (node["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let here = title.isEmpty ? path : path + [title]
                if let children = node["folder"] as? [[String: Any]] {
                    walk(children, here)
                } else if let file = node["file"] as? String, let url = streamUrl(in: file) {
                    out.append((here, url))
                }
            }
        }
        walk(root, [])
        return out
    }

    private static func displayName(_ dub: String) -> String {
        dub.isEmpty ? "Українська" : "Українська · \(dub)"
    }
}
