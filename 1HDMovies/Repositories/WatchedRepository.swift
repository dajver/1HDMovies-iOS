import Foundation
import SwiftData

@MainActor
class WatchedRepository {
    static let shared = WatchedRepository()

    var modelContext: ModelContext?

    func allWatchedLinks() -> Set<String> {
        guard let context = modelContext else { return [] }
        let descriptor = FetchDescriptor<WatchedMovie>()
        let items = (try? context.fetch(descriptor)) ?? []
        return Set(items.map { $0.linkToDetails })
    }

    func isWatched(linkToDetails: String) -> Bool {
        guard let context = modelContext else { return false }
        var descriptor = FetchDescriptor<WatchedMovie>(
            predicate: #Predicate { $0.linkToDetails == linkToDetails }
        )
        descriptor.fetchLimit = 1
        return ((try? context.fetchCount(descriptor)) ?? 0) > 0
    }

    func toggleWatched(linkToDetails: String) {
        if isWatched(linkToDetails: linkToDetails) {
            removeWatched(linkToDetails: linkToDetails)
        } else {
            markWatched(linkToDetails: linkToDetails)
        }
    }

    /// Marks the show/movie watched locally and pushes it to the cloud (no-op when signed out).
    func markWatched(linkToDetails: String) {
        guard let context = modelContext else { return }
        guard !isWatched(linkToDetails: linkToDetails) else { return }
        let item = WatchedMovie(linkToDetails: linkToDetails)
        context.insert(item)
        SyncTombstones.clear(.watched, link: linkToDetails, in: context)
        try? context.save()
        FirebaseSyncService.shared.uploadWatchedStatus(linkToDetails: linkToDetails, watchedAt: item.watchedAt)
    }

    /// Un-marks locally, leaves a tombstone so the removal survives sync, and
    /// soft-deletes the cloud copy.
    func removeWatched(linkToDetails: String) {
        guard let context = modelContext else { return }
        let descriptor = FetchDescriptor<WatchedMovie>(
            predicate: #Predicate { $0.linkToDetails == linkToDetails }
        )
        if let items = try? context.fetch(descriptor) {
            for item in items { context.delete(item) }
        }
        let deletedAt = SyncTombstones.record(.watched, link: linkToDetails, in: context)
        try? context.save()
        FirebaseSyncService.shared.deleteWatchedStatus(linkToDetails: linkToDetails, deletedAt: deletedAt)
    }
}
