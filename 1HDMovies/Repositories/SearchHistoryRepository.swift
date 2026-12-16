import Foundation

/// Recent search queries, most recent first, stored on-device in UserDefaults.
///
/// Search runs as-you-type, so a query is only saved when the user commits to it —
/// presses Return or opens one of its results — never for every debounced keystroke
/// (that would fill the list with "a", "av", "aven"…).
@Observable
final class SearchHistoryRepository {
    static let shared = SearchHistoryRepository()

    private static let key = "search.history"
    private static let limit = 20

    private(set) var queries: [String]

    private init() {
        queries = UserDefaults.standard.stringArray(forKey: Self.key) ?? []
    }

    func add(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Case-insensitive de-dupe, and drop shorter versions of the same search
        // ("aven" once "avengers" is saved).
        let lower = trimmed.lowercased()
        queries.removeAll { existing in
            let e = existing.lowercased()
            return e == lower || lower.hasPrefix(e)
        }
        queries.insert(trimmed, at: 0)
        if queries.count > Self.limit { queries.removeLast(queries.count - Self.limit) }
        save()
    }

    func remove(_ query: String) {
        queries.removeAll { $0 == query }
        save()
    }

    func clear() {
        queries = []
        save()
    }

    private func save() {
        UserDefaults.standard.set(queries, forKey: Self.key)
    }
}
