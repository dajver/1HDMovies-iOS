import Foundation
import SwiftData

@MainActor
class PlaybackProgressRepository {
    static let shared = PlaybackProgressRepository()

    var modelContext: ModelContext?

    /// Don't resume from the very start (treat as "not started") or from the tail
    /// end (treat as "finished"); both should just play from the beginning.
    private let minResumeSeconds: Double = 5
    private let endTailSeconds: Double = 15

    /// Watching past this fraction of the runtime counts as "finished" — the movie /
    /// episode drops out of Continue Watching (last-episode-watched shows leave the row
    /// entirely; abandoned-then-resumed items advance to the next episode instead).
    private let finishedFraction: Double = 0.85

    /// Progress saves locally every ~10s; throttle the cloud push so we don't write
    /// to Firestore on every tick. Cross-device handoff is still near-real-time.
    private var lastCloudUpload: Date = .distantPast
    private let cloudUploadInterval: TimeInterval = 15

    /// Saved resume position for a content link, or nil if there's nothing useful
    /// to resume (no record, too early, or effectively finished).
    func position(for link: String) -> Double? {
        guard let context = modelContext, let item = fetch(link, in: context) else { return nil }
        guard isResumable(item) else { return nil }
        return item.position
    }

    /// Whether a record is at a genuinely in-progress point (started, not finished).
    private func isResumable(_ item: PlaybackProgress) -> Bool {
        guard item.position >= minResumeSeconds else { return false }
        if item.duration > 0 {
            if item.position >= item.duration - endTailSeconds { return false }
            if item.position >= item.duration * finishedFraction { return false }
        }
        return true
    }

    /// In-progress movies (for the Continue Watching row). Only records that carry
    /// display metadata and a movie type, most-recently-watched first.
    func inProgressMovies() -> [PlaybackProgress] {
        guard let context = modelContext else { return [] }
        let all = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        return all
            .filter { $0.contentType == MovieType.movie.rawValue && !$0.title.isEmpty && isResumable($0) }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// Upserts the resume point. Clears it once playback reaches the end so the
    /// next open starts fresh instead of resuming at the credits. `title`/`thumbnail`/
    /// `type` are only written when provided (movies pass them; episodes don't).
    func save(link: String, position: Double, duration: Double,
              title: String? = nil, thumbnail: String? = nil, type: String? = nil) {
        guard let context = modelContext, position.isFinite, position >= 0 else { return }

        if duration > 0, position >= duration - endTailSeconds {
            clear(link: link)
            return
        }

        let now = Date()
        let item: PlaybackProgress
        if let existing = fetch(link, in: context) {
            existing.position = position
            existing.duration = duration
            existing.updatedAt = now
            item = existing
        } else {
            item = PlaybackProgress(contentLink: link, position: position, duration: duration)
            context.insert(item)
            // A fresh start after an earlier clear (finished / removed) is newer
            // than that deletion, so it must win in sync.
            SyncTombstones.clear(.playbackProgress, link: link, in: context)
        }
        if let title { item.title = title }
        if let thumbnail { item.thumbnail = thumbnail }
        if let type { item.contentType = type }
        try? context.save()

        // Push to the cloud (throttled) so another device resumes from here.
        if now.timeIntervalSince(lastCloudUpload) >= cloudUploadInterval {
            lastCloudUpload = now
            FirebaseSyncService.shared.uploadPlaybackProgress(
                contentLink: link, position: position, duration: duration, updatedAt: item.updatedAt,
                title: item.title, thumbnail: item.thumbnail, contentType: item.contentType)
        }
    }

    /// Forgets the resume point (finished, or removed from Continue Watching).
    /// Leaves a tombstone so a stale copy on another device can't bring it back.
    func clear(link: String) {
        guard let context = modelContext else { return }
        let item = fetch(link, in: context)
        // Nothing local and already tombstoned (e.g. the player keeps saving
        // through the credits) — the deletion is already on its way.
        if item == nil, SyncTombstones.exists(.playbackProgress, link: link, in: context) { return }
        if let item { context.delete(item) }
        let deletedAt = SyncTombstones.record(.playbackProgress, link: link, in: context)
        try? context.save()
        FirebaseSyncService.shared.deletePlaybackProgress(contentLink: link, deletedAt: deletedAt)
    }

    private func fetch(_ link: String, in context: ModelContext) -> PlaybackProgress? {
        var descriptor = FetchDescriptor<PlaybackProgress>(
            predicate: #Predicate { $0.contentLink == link }
        )
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
