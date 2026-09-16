import Foundation
import FirebaseAuth
import FirebaseFirestore
import SwiftData
import Observation
import os

private let log = Logger(subsystem: "com.dajver.one.hd", category: "Sync")

extension Notification.Name {
    /// Posted on the main thread after `syncAll()` finishes (successfully or not),
    /// so screens showing synced state can re-read it.
    static let syncDidComplete = Notification.Name("FirebaseSyncService.syncDidComplete")
}

/// Cross-device sync for favorites, watched marks, watched episodes and playback
/// progress (plus episode snapshots / notifications, which are never deleted).
///
/// Deletions are the hard part. Every record is keyed by a site URL and carries a
/// date; a cloud doc is either **active** or a **tombstone** (`deleted: true`), and
/// both sides reconcile **last-writer-wins by that date**. Deleting never removes
/// a cloud doc — it soft-deletes it — and a local delete leaves a `SyncTombstone`
/// until the cloud has it. Without this, a plain "upload what's missing / download
/// what's missing" union would resurrect anything removed on one device from the
/// copy still held by another.
@Observable
@MainActor
final class FirebaseSyncService {
    static let shared = FirebaseSyncService()

    var isSyncing = false
    var lastSyncDate: Date? {
        get { UserDefaults.standard.object(forKey: "lastSyncDate") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "lastSyncDate") }
    }

    /// Re-sync when the app returns to the foreground if the last one is older than this.
    private let foregroundSyncInterval: TimeInterval = 2 * 60

    private let db = Firestore.firestore()
    private init() {}

    private var uid: String? { AuthenticationService.shared.currentUser?.uid }

    // MARK: - Full Sync

    func syncAll() async {
        guard let uid else {
            log.warning("Sync skipped — no user ID")
            return
        }
        guard !isSyncing else {
            log.warning("Sync skipped — already syncing")
            return
        }
        isSyncing = true
        defer {
            isSyncing = false
            lastSyncDate = Date()
            NotificationCenter.default.post(name: .syncDidComplete, object: nil)
        }

        log.info("Starting full sync for user: \(uid)")

        // Let in-flight single-record writes land first so the reconcilers see
        // the cloud state they produced.
        await drainPendingWrites()

        // Domain-move hygiene, always before reconciling: re-key local + cloud
        // records to the live host so old-host docs match instead of being
        // duplicated. This must live here (not just at launch) because syncAll
        // is also reachable mid-session (sign-in, the Sync Now button).
        if let context = FavoriteRepository.shared.modelContext {
            LinkMigration.run(modelContext: context)
        }
        await migrateStoredLinks(uid: uid)

        do {
            try await reconcileFavorites(uid: uid)
            try await reconcileWatched(uid: uid)
            try await reconcileWatchedEpisodes(uid: uid)
            try await reconcilePlaybackProgress(uid: uid)
            try await uploadEpisodeSnapshots(uid: uid)
            try await downloadEpisodeSnapshots(uid: uid)
            try await uploadShowNotifications(uid: uid)
            try await downloadShowNotifications(uid: uid)
            log.info("Full sync completed")
        } catch {
            log.error("Sync failed: \(error.localizedDescription)")
        }
    }

    /// Foreground re-sync: picks up what another device did while this one was in
    /// the background (a removal, a new resume point) without a cold launch.
    func syncIfStale() async {
        guard uid != nil else { return }
        if let last = lastSyncDate, Date().timeIntervalSince(last) < foregroundSyncInterval { return }
        await syncAll()
        if let context = FavoriteRepository.shared.modelContext {
            LinkMigration.run(modelContext: context)
        }
    }

    // MARK: - Serialized single-record writes

    /// Cloud writes for one record are chained so they land in the order they
    /// were issued. Every write is a query-then-write, so two unordered ones (a
    /// throttled progress upload racing the "finished" clear) could otherwise
    /// re-create a doc the later one had just soft-deleted.
    private var pendingWrites: [String: (generation: Int, task: Task<Void, Never>)] = [:]
    private var writeGeneration = 0

    private func enqueue(_ collection: SyncCollection, _ key: String,
                         _ op: @escaping @MainActor () async -> Void) {
        let queueKey = "\(collection.rawValue)|\(key)"
        writeGeneration += 1
        let generation = writeGeneration
        let previous = pendingWrites[queueKey]?.task
        let task = Task { @MainActor in
            await previous?.value
            await op()
            if self.pendingWrites[queueKey]?.generation == generation {
                self.pendingWrites[queueKey] = nil
            }
        }
        pendingWrites[queueKey] = (generation, task)
    }

    private func drainPendingWrites() async {
        for (_, entry) in pendingWrites { await entry.task.value }
    }

    // MARK: - Cloud doc helpers

    private struct CloudEntry {
        let ref: DocumentReference
        let data: [String: Any]
        let date: Date
        let deleted: Bool
    }

    private struct LocalEntry<Model: PersistentModel> {
        let model: Model
        let date: Date
    }

    private func collectionRef(_ collection: SyncCollection, uid: String) -> CollectionReference {
        db.collection("users").document(uid).collection(collection.rawValue)
    }

    private func cloudDate(_ data: [String: Any], _ collection: SyncCollection) -> Date {
        if let ts = data["updatedAt"] as? Timestamp { return ts.dateValue() }
        if let ts = data[collection.legacyDateField] as? Timestamp { return ts.dateValue() }
        return .distantPast
    }

    private func activeData(_ data: [String: Any], date: Date) -> [String: Any] {
        var data = data
        data["deleted"] = false
        data["updatedAt"] = Timestamp(date: date)
        return data
    }

    private func tombstoneData(_ collection: SyncCollection, key: String, deletedAt: Date) -> [String: Any] {
        [collection.keyField: key, "deleted": true, "updatedAt": Timestamp(date: deletedAt)]
    }

    private func newest(_ docs: [QueryDocumentSnapshot], _ collection: SyncCollection) -> QueryDocumentSnapshot? {
        docs.max { cloudDate($0.data(), collection) < cloudDate($1.data(), collection) }
    }

    /// One entry per key. Older builds could leave several docs for one key
    /// (they `addDocument`ed freely); the newest wins and the rest are removed.
    private func loadCloud(_ collection: SyncCollection, uid: String) async throws -> [String: CloudEntry] {
        let snapshot = try await collectionRef(collection, uid: uid).getDocuments()
        var result: [String: CloudEntry] = [:]
        for doc in snapshot.documents {
            let data = doc.data()
            guard let key = data[collection.keyField] as? String else { continue }
            let entry = CloudEntry(ref: doc.reference, data: data,
                                   date: cloudDate(data, collection),
                                   deleted: data["deleted"] as? Bool ?? false)
            if let existing = result[key] {
                if entry.date > existing.date {
                    try await existing.ref.delete()
                    result[key] = entry
                } else {
                    try await entry.ref.delete()
                }
            } else {
                result[key] = entry
            }
        }
        return result
    }

    /// Upserts one active record, last-writer-wins against whatever the cloud holds
    /// (an older active copy or an older tombstone).
    private func upsert(_ collection: SyncCollection, key: String, date: Date, data: [String: Any]) {
        guard let uid else { return }
        enqueue(collection, key) {
            do {
                let ref = self.collectionRef(collection, uid: uid)
                let docs = try await ref.whereField(collection.keyField, isEqualTo: key).getDocuments().documents
                let payload = self.activeData(data, date: date)
                if let doc = self.newest(docs, collection) {
                    if date >= self.cloudDate(doc.data(), collection) {
                        try await doc.reference.setData(payload)
                    }
                } else {
                    try await ref.addDocument(data: payload)
                }
                log.info("Uploaded \(collection.rawValue): \(key)")
            } catch {
                log.error("Failed to upload \(collection.rawValue): \(error.localizedDescription)")
            }
        }
    }

    /// Soft-deletes one record (writes a tombstone if the cloud never had it), so
    /// other devices learn about the removal instead of re-uploading their copy.
    private func softDelete(_ collection: SyncCollection, key: String, deletedAt: Date) {
        guard let uid else { return }
        enqueue(collection, key) {
            do {
                let ref = self.collectionRef(collection, uid: uid)
                let docs = try await ref.whereField(collection.keyField, isEqualTo: key).getDocuments().documents
                if let doc = self.newest(docs, collection) {
                    if deletedAt >= self.cloudDate(doc.data(), collection) {
                        try await doc.reference.updateData(["deleted": true, "updatedAt": Timestamp(date: deletedAt)])
                    }
                } else {
                    try await ref.addDocument(data: self.tombstoneData(collection, key: key, deletedAt: deletedAt))
                }
                log.info("Deleted \(collection.rawValue): \(key)")
            } catch {
                log.error("Failed to delete \(collection.rawValue): \(error.localizedDescription)")
            }
        }
    }

    /// Reconciles one collection, last-writer-wins by date on every key:
    /// - local record vs cloud tombstone: the newer side wins (delete locally, or re-activate the cloud doc);
    /// - local tombstone vs cloud record: likewise (soft-delete the cloud doc, or re-insert locally);
    /// - present on one side only: copy it over (tombstones included);
    /// - active on both: `merge` (progress does content LWW; the rest have nothing to merge).
    /// Local tombstones are dropped once the cloud reflects them.
    private func reconcile<Model: PersistentModel>(
        _ collection: SyncCollection, uid: String, context: ModelContext,
        locals: [String: LocalEntry<Model>],
        encode: (Model) -> [String: Any],
        insert: (CloudEntry) -> Void,
        merge: (Model, CloudEntry) async throws -> Void = { _, _ in }
    ) async throws {
        let ref = collectionRef(collection, uid: uid)
        let cloud = try await loadCloud(collection, uid: uid)
        let tombstones = SyncTombstones.all(collection, in: context)
        var uploaded = 0, downloaded = 0, removedLocal = 0, removedCloud = 0

        for (key, local) in locals {
            if let entry = cloud[key] {
                if !entry.deleted {
                    try await merge(local.model, entry)
                } else if entry.date > local.date {
                    context.delete(local.model)
                    removedLocal += 1
                } else {
                    try await entry.ref.setData(activeData(encode(local.model), date: local.date))
                    uploaded += 1
                }
            } else {
                try await ref.addDocument(data: activeData(encode(local.model), date: local.date))
                uploaded += 1
            }
        }

        for (key, tombstone) in tombstones {
            if locals[key] == nil {
                if let entry = cloud[key] {
                    if entry.deleted {
                        // Cloud already knows.
                    } else if tombstone.deletedAt > entry.date {
                        try await entry.ref.updateData(["deleted": true, "updatedAt": Timestamp(date: tombstone.deletedAt)])
                        removedCloud += 1
                    } else {
                        insert(entry)
                        downloaded += 1
                    }
                } else {
                    try await ref.addDocument(data: tombstoneData(collection, key: key, deletedAt: tombstone.deletedAt))
                }
            }
            // Either the cloud carries the deletion now, or the record was re-added
            // locally since (and the record's own date settles it). Drop the tombstone.
            context.delete(tombstone)
        }

        for (key, entry) in cloud where !entry.deleted && locals[key] == nil && tombstones[key] == nil {
            insert(entry)
            downloaded += 1
        }

        try? context.save()
        log.info("\(collection.rawValue): uploaded \(uploaded), downloaded \(downloaded), removed \(removedLocal) local / \(removedCloud) cloud")
    }

    // MARK: - Domain-move link migration

    /// Re-keys site URLs stored in cloud docs to the currently-live host, updating
    /// field values in place (doc IDs are untouched, so `firebaseId` links stay
    /// valid). Must run **before** `syncAll`: reconciliation matches records by
    /// link value, so old-host cloud docs would otherwise be treated as different
    /// content and duplicated by the upload/download passes.
    ///
    /// If a doc already exists under the live-host key (written after the move,
    /// so necessarily fresher), the old-host doc is dropped in its favor —
    /// mirroring `LinkMigration`'s local collision rule.
    private func migrateStoredLinks(uid: String) async {
        await migrateCollection("favorites", uid: uid, keyField: "linkToDetails") { data in
            var updates = movedFields(data, fields: ["linkToDetails", "linkToWatch", "watchMovieLinkWithEpisodeId"])
            if let seasons = data["seasonsList"] as? [[String: Any]] {
                var seasonsChanged = false
                let migrated = seasons.map { season -> [String: Any] in
                    var season = season
                    if let episodes = season["episodes"] as? [[String: Any]] {
                        season["episodes"] = episodes.map { episode -> [String: Any] in
                            var episode = episode
                            if let link = episode["link"] as? String {
                                let live = SiteDomain.live(link)
                                if live != link {
                                    episode["link"] = live
                                    seasonsChanged = true
                                }
                            }
                            return episode
                        }
                    }
                    return season
                }
                if seasonsChanged { updates["seasonsList"] = migrated }
            }
            return updates
        }

        await migrateCollection("watched", uid: uid, keyField: "linkToDetails") {
            movedFields($0, fields: ["linkToDetails"])
        }
        await migrateCollection("watchedEpisodes", uid: uid, keyField: "episodeLink") {
            movedFields($0, fields: ["episodeLink"])
        }
        await migrateCollection("playbackProgress", uid: uid, keyField: "contentLink") {
            movedFields($0, fields: ["contentLink"])
        }
        await migrateCollection("episodeSnapshots", uid: uid, keyField: "linkToDetails") { data in
            var updates = movedFields(data, fields: ["linkToDetails"])
            if let links = data["knownEpisodeLinks"] as? [String] {
                let live = links.map { SiteDomain.live($0) }
                if live != links { updates["knownEpisodeLinks"] = live }
            }
            return updates
        }
        await migrateCollection("showNotifications", uid: uid, keyField: "showLinkToDetails") {
            movedFields($0, fields: ["showLinkToDetails"])
        }
    }

    /// The subset of `fields` whose string value changes under a live-host rewrite.
    private func movedFields(_ data: [String: Any], fields: [String]) -> [String: Any] {
        var updates: [String: Any] = [:]
        for field in fields {
            guard let value = data[field] as? String else { continue }
            let live = SiteDomain.live(value)
            if live != value { updates[field] = live }
        }
        return updates
    }

    private func migrateCollection(_ name: String, uid: String, keyField: String,
                                   rewrite: ([String: Any]) -> [String: Any]) async {
        do {
            let snapshot = try await db.collection("users").document(uid)
                .collection(name).getDocuments()
            var keys = Set(snapshot.documents.compactMap { $0.data()[keyField] as? String })
            var migrated = 0, dropped = 0
            for doc in snapshot.documents {
                let data = doc.data()
                let updates = rewrite(data)
                guard !updates.isEmpty else { continue }
                if let oldKey = data[keyField] as? String,
                   let newKey = updates[keyField] as? String {
                    keys.remove(oldKey)
                    if keys.contains(newKey) {
                        try await doc.reference.delete()
                        dropped += 1
                        continue
                    }
                    keys.insert(newKey)
                }
                try await doc.reference.updateData(updates)
                migrated += 1
            }
            if migrated > 0 || dropped > 0 {
                log.info("Re-keyed \(migrated) \(name) docs to live host (dropped \(dropped) stale)")
            }
        } catch {
            log.error("Link migration failed for \(name): \(error.localizedDescription)")
        }
    }

    // MARK: - Favorites

    /// Pushes a freshly favorited item (its `addedAt` is the LWW date).
    func uploadFavorite(_ movie: MoviesDetailsDataModel) {
        upsert(.favorites, key: movie.linkToDetails, date: movie.addedAt ?? Date(), data: favoriteToFirestore(movie))
    }

    func deleteFavorite(_ movie: MoviesDetailsDataModel, deletedAt: Date = Date()) {
        softDelete(.favorites, key: movie.linkToDetails, deletedAt: deletedAt)
    }

    private func reconcileFavorites(uid: String) async throws {
        guard let context = FavoriteRepository.shared.modelContext else { return }
        let models = FavoriteRepository.shared.fetchAllFavoriteModels()
        let locals = Dictionary(models.map { ($0.linkToDetails, LocalEntry(model: $0, date: $0.addedAt)) },
                                uniquingKeysWith: { a, _ in a })
        try await reconcile(.favorites, uid: uid, context: context, locals: locals,
            encode: { favoriteToFirestore($0.toDetailsModel()) },
            insert: { entry in
                let movie = firestoreToFavorite(entry.data)
                FavoriteRepository.shared.addWithoutSync(movie)
                let link = movie.linkToDetails
                var descriptor = FetchDescriptor<FavoriteMovie>(predicate: #Predicate { $0.linkToDetails == link })
                descriptor.fetchLimit = 1
                (try? context.fetch(descriptor).first)?.firebaseId = entry.ref.documentID
            },
            merge: { local, entry in
                if local.firebaseId == nil { local.firebaseId = entry.ref.documentID }
            })
    }

    // MARK: - Watched (show-level)

    func uploadWatchedStatus(linkToDetails: String, watchedAt: Date = Date()) {
        upsert(.watched, key: linkToDetails, date: watchedAt,
               data: ["linkToDetails": linkToDetails, "watchedAt": Timestamp(date: watchedAt)])
    }

    func deleteWatchedStatus(linkToDetails: String, deletedAt: Date = Date()) {
        softDelete(.watched, key: linkToDetails, deletedAt: deletedAt)
    }

    private func reconcileWatched(uid: String) async throws {
        guard let context = WatchedRepository.shared.modelContext else { return }
        let models = (try? context.fetch(FetchDescriptor<WatchedMovie>())) ?? []
        let locals = Dictionary(models.map { ($0.linkToDetails, LocalEntry(model: $0, date: $0.watchedAt)) },
                                uniquingKeysWith: { a, _ in a })
        try await reconcile(.watched, uid: uid, context: context, locals: locals,
            encode: { ["linkToDetails": $0.linkToDetails, "watchedAt": Timestamp(date: $0.watchedAt)] },
            insert: { entry in
                guard let link = entry.data["linkToDetails"] as? String else { return }
                let item = WatchedMovie(linkToDetails: link)
                item.watchedAt = entry.date
                context.insert(item)
            })
    }

    // MARK: - Watched Episodes

    func uploadWatchedEpisodeStatus(episodeLink: String, watchedAt: Date = Date()) {
        upsert(.watchedEpisodes, key: episodeLink, date: watchedAt,
               data: ["episodeLink": episodeLink, "watchedAt": Timestamp(date: watchedAt)])
    }

    func deleteWatchedEpisodeStatus(episodeLink: String, deletedAt: Date = Date()) {
        softDelete(.watchedEpisodes, key: episodeLink, deletedAt: deletedAt)
    }

    private func reconcileWatchedEpisodes(uid: String) async throws {
        guard let context = WatchedEpisodeRepository.shared.modelContext else { return }
        let models = (try? context.fetch(FetchDescriptor<WatchedEpisode>())) ?? []
        let locals = Dictionary(models.map { ($0.episodeLink, LocalEntry(model: $0, date: $0.watchedAt)) },
                                uniquingKeysWith: { a, _ in a })
        try await reconcile(.watchedEpisodes, uid: uid, context: context, locals: locals,
            encode: { ["episodeLink": $0.episodeLink, "watchedAt": Timestamp(date: $0.watchedAt)] },
            insert: { entry in
                guard let link = entry.data["episodeLink"] as? String else { return }
                let item = WatchedEpisode(episodeLink: link)
                item.watchedAt = entry.date
                context.insert(item)
            })
    }

    // MARK: - Playback Progress

    /// Upserts one resume point, last-writer-wins by `updatedAt` so the device that
    /// watched most recently determines the position other devices resume from.
    func uploadPlaybackProgress(contentLink: String, position: Double, duration: Double, updatedAt: Date,
                                title: String = "", thumbnail: String = "", contentType: String = "") {
        upsert(.playbackProgress, key: contentLink, date: updatedAt, data: [
            "contentLink": contentLink,
            "position": position,
            "duration": duration,
            "title": title,
            "thumbnail": thumbnail,
            "contentType": contentType
        ])
    }

    func deletePlaybackProgress(contentLink: String, deletedAt: Date = Date()) {
        softDelete(.playbackProgress, key: contentLink, deletedAt: deletedAt)
    }

    private func progressData(_ item: PlaybackProgress) -> [String: Any] {
        [
            "contentLink": item.contentLink,
            "position": item.position,
            "duration": item.duration,
            "title": item.title,
            "thumbnail": item.thumbnail,
            "contentType": item.contentType
        ]
    }

    private func applyProgress(_ entry: CloudEntry, to item: PlaybackProgress) {
        item.position = entry.data["position"] as? Double ?? 0
        item.duration = entry.data["duration"] as? Double ?? 0
        item.title = entry.data["title"] as? String ?? ""
        item.thumbnail = entry.data["thumbnail"] as? String ?? ""
        item.contentType = entry.data["contentType"] as? String ?? ""
        item.updatedAt = entry.date
    }

    private func reconcilePlaybackProgress(uid: String) async throws {
        guard let context = PlaybackProgressRepository.shared.modelContext else { return }
        let models = (try? context.fetch(FetchDescriptor<PlaybackProgress>())) ?? []
        let locals = Dictionary(models.map { ($0.contentLink, LocalEntry(model: $0, date: $0.updatedAt)) },
                                uniquingKeysWith: { a, _ in a })
        try await reconcile(.playbackProgress, uid: uid, context: context, locals: locals,
            encode: { progressData($0) },
            insert: { entry in
                guard let link = entry.data["contentLink"] as? String else { return }
                let item = PlaybackProgress(contentLink: link, position: 0, duration: 0)
                applyProgress(entry, to: item)
                context.insert(item)
            },
            merge: { local, entry in
                // Both sides have a resume point: the most recent one wins.
                if entry.date > local.updatedAt {
                    applyProgress(entry, to: local)
                } else if local.updatedAt > entry.date {
                    try await entry.ref.setData(activeData(progressData(local), date: local.updatedAt))
                }
            })
    }

    // MARK: - Episode Snapshots Sync

    func uploadEpisodeSnapshot(linkToDetails: String, knownEpisodeLinks: [String], lastCheckedAt: Date) async {
        guard let uid else { return }
        do {
            let snap = try await db.collection("users").document(uid)
                .collection("episodeSnapshots")
                .whereField("linkToDetails", isEqualTo: linkToDetails)
                .getDocuments()
            let data: [String: Any] = [
                "linkToDetails": linkToDetails,
                "knownEpisodeLinks": knownEpisodeLinks,
                "lastCheckedAt": Timestamp(date: lastCheckedAt)
            ]
            if let doc = snap.documents.first {
                let cloudDate = (doc.data()["lastCheckedAt"] as? Timestamp)?.dateValue() ?? .distantPast
                if lastCheckedAt > cloudDate { try await doc.reference.setData(data) }
            } else {
                try await db.collection("users").document(uid)
                    .collection("episodeSnapshots").addDocument(data: data)
            }
        } catch {
            log.error("Failed to upload episode snapshot: \(error.localizedDescription)")
        }
    }

    private func uploadEpisodeSnapshots(uid: String) async throws {
        guard let context = NewEpisodeService.shared.modelContext else { return }
        let locals = (try? context.fetch(FetchDescriptor<ShowEpisodeSnapshot>())) ?? []
        for snapshot in locals {
            await uploadEpisodeSnapshot(linkToDetails: snapshot.linkToDetails,
                                        knownEpisodeLinks: snapshot.knownEpisodeLinks,
                                        lastCheckedAt: snapshot.lastCheckedAt)
        }
    }

    private func downloadEpisodeSnapshots(uid: String) async throws {
        guard let context = NewEpisodeService.shared.modelContext else { return }
        let snapshot = try await db.collection("users").document(uid)
            .collection("episodeSnapshots").getDocuments()
        let locals = (try? context.fetch(FetchDescriptor<ShowEpisodeSnapshot>())) ?? []
        var localByLink: [String: ShowEpisodeSnapshot] = [:]
        for item in locals { localByLink[item.linkToDetails] = item }

        var changed = false
        for doc in snapshot.documents {
            let data = doc.data()
            guard let link = data["linkToDetails"] as? String else { continue }
            let links = data["knownEpisodeLinks"] as? [String] ?? []
            let date = (data["lastCheckedAt"] as? Timestamp)?.dateValue() ?? .distantPast
            if let local = localByLink[link] {
                if date > local.lastCheckedAt {
                    local.knownEpisodeLinks = links
                    local.lastCheckedAt = date
                    changed = true
                }
            } else {
                let item = ShowEpisodeSnapshot(linkToDetails: link, knownEpisodeLinks: links)
                item.lastCheckedAt = date
                context.insert(item)
                changed = true
            }
        }
        if changed { try? context.save() }
    }

    // MARK: - Show Notifications Sync

    /// Push one show's notification. Last-writer-wins by detectedAt (a newer batch
    /// overwrites the cloud count); same batch only propagates a local "read".
    func uploadShowNotification(_ notification: ShowNotification) async {
        guard let uid else { return }
        do {
            let link = notification.showLinkToDetails
            let snap = try await db.collection("users").document(uid)
                .collection("showNotifications")
                .whereField("showLinkToDetails", isEqualTo: link)
                .getDocuments()
            if let doc = snap.documents.first {
                let cloudDate = (doc.data()["detectedAt"] as? Timestamp)?.dateValue() ?? .distantPast
                let cloudRead = doc.data()["isRead"] as? Bool ?? false
                if notification.detectedAt > cloudDate {
                    try await doc.reference.setData(showNotificationData(notification))
                } else if notification.detectedAt == cloudDate && notification.isRead && !cloudRead {
                    try await doc.reference.updateData(["isRead": true])
                }
            } else {
                try await db.collection("users").document(uid)
                    .collection("showNotifications").addDocument(data: showNotificationData(notification))
            }
        } catch {
            log.error("Failed to upload show notification: \(error.localizedDescription)")
        }
    }

    func markShowNotificationsRead(_ showLinks: [String]) async {
        guard let uid, !showLinks.isEmpty else { return }
        do {
            let linkSet = Set(showLinks)
            let snapshot = try await db.collection("users").document(uid)
                .collection("showNotifications").getDocuments()
            for doc in snapshot.documents {
                guard let link = doc.data()["showLinkToDetails"] as? String, linkSet.contains(link) else { continue }
                if (doc.data()["isRead"] as? Bool) != true {
                    try await doc.reference.updateData(["isRead": true])
                }
            }
        } catch {
            log.error("Failed to mark show notifications read: \(error.localizedDescription)")
        }
    }

    private func uploadShowNotifications(uid: String) async throws {
        guard let context = NewEpisodeService.shared.modelContext else { return }
        let locals = (try? context.fetch(FetchDescriptor<ShowNotification>())) ?? []
        for notification in locals {
            await uploadShowNotification(notification)
        }
    }

    private func downloadShowNotifications(uid: String) async throws {
        guard let context = NewEpisodeService.shared.modelContext else { return }
        let snapshot = try await db.collection("users").document(uid)
            .collection("showNotifications").getDocuments()
        let locals = (try? context.fetch(FetchDescriptor<ShowNotification>())) ?? []
        var localByLink: [String: ShowNotification] = [:]
        for item in locals { localByLink[item.showLinkToDetails] = item }

        var changed = false
        for doc in snapshot.documents {
            let data = doc.data()
            guard let link = data["showLinkToDetails"] as? String else { continue }
            let cloudDate = (data["detectedAt"] as? Timestamp)?.dateValue() ?? .distantPast
            let cloudRead = data["isRead"] as? Bool ?? false

            if let local = localByLink[link] {
                if cloudDate > local.detectedAt {
                    local.newEpisodeCount = data["newEpisodeCount"] as? Int ?? local.newEpisodeCount
                    local.latestEpisodeNumber = data["latestEpisodeNumber"] as? String ?? ""
                    local.latestEpisodeName = data["latestEpisodeName"] as? String ?? ""
                    local.detectedAt = cloudDate
                    local.isRead = cloudRead
                    changed = true
                } else if cloudDate == local.detectedAt && cloudRead && !local.isRead {
                    local.isRead = true
                    changed = true
                }
            } else {
                let item = ShowNotification(
                    showLinkToDetails: link,
                    showName: data["showName"] as? String ?? "",
                    showThumbnail: data["showThumbnail"] as? String ?? "",
                    newEpisodeCount: data["newEpisodeCount"] as? Int ?? 0,
                    latestEpisodeNumber: data["latestEpisodeNumber"] as? String ?? "",
                    latestEpisodeName: data["latestEpisodeName"] as? String ?? ""
                )
                if let ts = data["detectedAt"] as? Timestamp { item.detectedAt = ts.dateValue() }
                item.isRead = cloudRead
                context.insert(item)
                changed = true
            }
        }
        if changed {
            try? context.save()
            NewEpisodeService.shared.refresh()
        }
    }

    private func showNotificationData(_ notification: ShowNotification) -> [String: Any] {
        [
            "showLinkToDetails": notification.showLinkToDetails,
            "showName": notification.showName,
            "showThumbnail": notification.showThumbnail,
            "newEpisodeCount": notification.newEpisodeCount,
            "latestEpisodeNumber": notification.latestEpisodeNumber,
            "latestEpisodeName": notification.latestEpisodeName,
            "detectedAt": Timestamp(date: notification.detectedAt),
            "isRead": notification.isRead
        ]
    }

    // MARK: - Serialization

    private func favoriteToFirestore(_ movie: MoviesDetailsDataModel) -> [String: Any] {
        var data: [String: Any] = [
            "name": movie.name,
            "thumbnail": movie.thumbnail,
            "linkToWatch": movie.linkToWatch,
            "linkToDetails": movie.linkToDetails,
            "watchMovieLinkWithEpisodeId": movie.watchMovieLinkWithEpisodeId,
            "type": movie.type.rawValue,
            "description": movie.description,
            "quality": movie.quality,
            "cast": movie.cast,
            "genre": movie.genre,
            "duration": movie.duration,
            "country": movie.country,
            "imdb": movie.imdb,
            "release": movie.release,
            "production": movie.production,
            "addedAt": Timestamp(date: movie.addedAt ?? Date())
        ]

        if let seasons = movie.seasonsList {
            let seasonsData: [[String: Any]] = seasons.map { season in
                let episodes: [[String: Any]] = season.episodes.map { ep in
                    [
                        "episodeNumber": ep.episodeNumber,
                        "episodeName": ep.episodeName,
                        "link": ep.link
                    ]
                }
                return [
                    "seasonId": season.seasonId,
                    "seasonNumber": season.seasonNumber,
                    "episodes": episodes
                ]
            }
            data["seasonsList"] = seasonsData
        }

        return data
    }

    private func firestoreToFavorite(_ data: [String: Any]) -> MoviesDetailsDataModel {
        let typeString = data["type"] as? String ?? "Movie"
        let type = MovieType(rawValue: typeString) ?? .movie

        var movie = MoviesDetailsDataModel(
            name: data["name"] as? String ?? "",
            thumbnail: data["thumbnail"] as? String ?? "",
            linkToWatch: data["linkToWatch"] as? String ?? "",
            linkToDetails: data["linkToDetails"] as? String ?? "",
            watchMovieLinkWithEpisodeId: data["watchMovieLinkWithEpisodeId"] as? String ?? "",
            type: type,
            description: data["description"] as? String ?? "",
            quality: data["quality"] as? String ?? "",
            cast: data["cast"] as? String ?? "",
            genre: data["genre"] as? String ?? "",
            duration: data["duration"] as? String ?? "",
            country: data["country"] as? String ?? "",
            imdb: data["imdb"] as? String ?? "",
            release: data["release"] as? String ?? "",
            production: data["production"] as? String ?? ""
        )

        if let seasonsData = data["seasonsList"] as? [[String: Any]] {
            movie.seasonsList = seasonsData.map { seasonData in
                let episodes = (seasonData["episodes"] as? [[String: Any]] ?? []).map { epData in
                    MovieEpisodesDataModel(
                        episodeNumber: epData["episodeNumber"] as? String ?? "",
                        episodeName: epData["episodeName"] as? String ?? "",
                        link: epData["link"] as? String ?? ""
                    )
                }
                return MovieSeasonDataModel(
                    seasonId: seasonData["seasonId"] as? String ?? "",
                    seasonNumber: seasonData["seasonNumber"] as? String ?? "",
                    episodes: episodes
                )
            }
        }

        if let addedAt = data["addedAt"] as? Timestamp {
            movie.addedAt = addedAt.dateValue()
        }

        return movie
    }
}
