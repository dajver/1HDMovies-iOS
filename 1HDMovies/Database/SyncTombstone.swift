import Foundation
import SwiftData

/// The Firestore collections reconciled with tombstones (see `FirebaseSyncService`).
enum SyncCollection: String, CaseIterable {
    case favorites, watched, watchedEpisodes, playbackProgress

    /// The doc field holding the record's identity (a site URL).
    var keyField: String {
        switch self {
        case .favorites, .watched: return "linkToDetails"
        case .watchedEpisodes: return "episodeLink"
        case .playbackProgress: return "contentLink"
        }
    }

    /// Date field written by builds that predate the shared `updatedAt`; read as a
    /// fallback so pre-existing cloud docs still take part in last-writer-wins.
    var legacyDateField: String {
        switch self {
        case .favorites: return "addedAt"
        case .watched, .watchedEpisodes: return "watchedAt"
        case .playbackProgress: return "updatedAt"
        }
    }
}

/// Remembers that a record was deleted locally, until that deletion has reached
/// the cloud. Without it, sync can't tell "never had it" from "removed it": a
/// record deleted on one device would be re-uploaded by another device that
/// still held a copy, then downloaded back — resurrecting it everywhere.
@Model
final class SyncTombstone {
    @Attribute(.unique) var id: String     // "<collection>|<link>"
    var collection: String
    var link: String
    var deletedAt: Date

    init(collection: SyncCollection, link: String, deletedAt: Date = Date()) {
        self.id = SyncTombstone.makeId(collection: collection.rawValue, link: link)
        self.collection = collection.rawValue
        self.link = link
        self.deletedAt = deletedAt
    }

    static func makeId(collection: String, link: String) -> String {
        "\(collection)|\(link)"
    }
}

@MainActor
enum SyncTombstones {

    /// Records a local deletion (replacing any earlier tombstone for the same key)
    /// and returns the deletion time to push to the cloud. Caller saves the context.
    @discardableResult
    static func record(_ collection: SyncCollection, link: String, in context: ModelContext) -> Date {
        let now = Date()
        if let existing = fetch(collection, link: link, in: context) {
            existing.deletedAt = now
        } else {
            context.insert(SyncTombstone(collection: collection, link: link, deletedAt: now))
        }
        return now
    }

    /// Drops the tombstone when the record is (re-)added locally. Caller saves.
    static func clear(_ collection: SyncCollection, link: String, in context: ModelContext) {
        if let existing = fetch(collection, link: link, in: context) {
            context.delete(existing)
        }
    }

    static func exists(_ collection: SyncCollection, link: String, in context: ModelContext) -> Bool {
        fetch(collection, link: link, in: context) != nil
    }

    static func all(_ collection: SyncCollection, in context: ModelContext) -> [String: SyncTombstone] {
        let raw = collection.rawValue
        let descriptor = FetchDescriptor<SyncTombstone>(predicate: #Predicate { $0.collection == raw })
        let items = (try? context.fetch(descriptor)) ?? []
        return Dictionary(items.map { ($0.link, $0) }, uniquingKeysWith: { a, b in a.deletedAt >= b.deletedAt ? a : b })
    }

    private static func fetch(_ collection: SyncCollection, link: String, in context: ModelContext) -> SyncTombstone? {
        let id = SyncTombstone.makeId(collection: collection.rawValue, link: link)
        var descriptor = FetchDescriptor<SyncTombstone>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
