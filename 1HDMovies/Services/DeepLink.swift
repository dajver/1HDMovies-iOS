import Foundation
import Observation

/// Share links + incoming deep links.
///
/// The site (`1hd.*`) isn't ours, so its URLs can never be Universal Links (iOS
/// only opens an app for a domain that serves an `apple-app-site-association`
/// file naming it). Shared links therefore go through our own Firebase Hosting
/// domain, which mirrors the site's paths:
///
///     https://1hd.one/movie/dune-123/   →   https://hd-movies-df708.web.app/movie/dune-123/
///
/// With the app installed, tapping that opens the app (Universal Link). Without
/// it, the hosted page (`hosting/public/index.html`) forwards to the same path on
/// the website. The `onehd://` scheme is the fallback the hosted page's "Open in
/// app" button uses when iOS shows the page instead of the app (pasted into
/// Safari's address bar, or the user opted out of opening the app).
enum DeepLink {
    static let shareHosts = ["hd-movies-df708.web.app", "hd-movies-df708.firebaseapp.com"]
    static let scheme = "onehd"

    /// Path prefixes of shareable content pages (movie details / show details).
    private static let contentPrefixes = ["/movie/", "/series/"]

    /// Link to share for a movie / show details URL. Nil for anything that isn't a
    /// content page.
    static func shareURL(forDetails detailsUrl: String) -> URL? {
        guard let path = contentPath(of: SiteDomain.absolute(detailsUrl)) else { return nil }
        return URL(string: "https://\(shareHosts[0])\(path)")
    }

    /// Live-host details URL for an incoming link, or nil if it isn't one of ours.
    /// Accepts share-host links, `onehd://movie/<slug>/` (and `onehd://open?url=…`),
    /// and plain site URLs on any known site host.
    static func detailsURL(from url: URL) -> String? {
        let path: String?
        if url.scheme?.lowercased() == scheme {
            if url.host == "open",
               let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "url" })?.value {
                path = contentPath(of: raw)
            } else {
                // onehd://movie/dune-123/  →  host "movie", path "/dune-123/"
                path = contentPath(of: "/\(url.host ?? "")\(url.path)")
            }
        } else if let host = url.host?.lowercased(),
                  shareHosts.contains(host) || SiteDomain.isSiteHost(host) {
            path = contentPath(of: url.absoluteString)
        } else {
            path = nil
        }
        return path.map { SiteDomain.absolute($0) }
    }

    /// Normalised content path ("/movie/slug/", "/series/slug/") of a URL or path.
    /// Episode links (`/series/<slug>/<s>-<e>/`) collapse to the show itself.
    private static func contentPath(of urlOrPath: String) -> String? {
        let rawPath = urlOrPath.hasPrefix("/") ? urlOrPath : (URLComponents(string: urlOrPath)?.path ?? "")
        let parts = rawPath.split(separator: "/").map(String.init)
        guard parts.count >= 2,
              contentPrefixes.contains("/\(parts[0])/"),
              let slug = parts[1].removingPercentEncoding,
              !slug.isEmpty,
              slug.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        else { return nil }
        return "/\(parts[0])/\(slug)/"
    }
}

/// Holds a deep link until the dashboard's NavigationStack exists to show it
/// (a cold launch goes through the splash first).
@MainActor
@Observable
final class DeepLinkRouter {
    static let shared = DeepLinkRouter()
    private init() {}

    /// Details URL waiting to be opened.
    var pending: String?

    /// Returns true if the URL was a content deep link.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard let details = DeepLink.detailsURL(from: url) else { return false }
        pending = details
        return true
    }

    func consume() -> String? {
        defer { pending = nil }
        return pending
    }
}
