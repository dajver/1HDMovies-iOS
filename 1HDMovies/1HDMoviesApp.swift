import SwiftUI
import SwiftData
import FirebaseCore
import GoogleSignIn

class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        FirebaseApp.configure()
        return true
    }

    func application(_ app: UIApplication,
                     open url: URL,
                     options: [UIApplication.OpenURLOptionsKey: Any] = [:]) -> Bool {
        return GIDSignIn.sharedInstance.handle(url)
    }
}

@main
struct onehdApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @Environment(\.scenePhase) private var scenePhase

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([FavoriteMovie.self, WatchedMovie.self, WatchedEpisode.self,
                             ShowEpisodeSnapshot.self, ShowNotification.self, PlaybackProgress.self,
                             SyncTombstone.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    var body: some Scene {
        WindowGroup {
            SplashView()
                .onAppear {
                    let context = sharedModelContainer.mainContext
                    FavoriteRepository.shared.modelContext = context
                    WatchedRepository.shared.modelContext = context
                    WatchedEpisodeRepository.shared.modelContext = context
                    PlaybackProgressRepository.shared.modelContext = context
                    NewEpisodeService.shared.modelContext = context
                    FavoriteMigration.migrateIfNeeded(modelContext: context)
                    // Re-key stored records saved under a previous site domain so
                    // they match freshly-scraped links on the live one.
                    LinkMigration.run(modelContext: context)
                }
                .task {
                    // If an outage left the app on a fallback mirror, go back to
                    // the main domain before syncing — sync re-keys local + cloud
                    // records to whatever host is live at that moment.
                    if await SiteDomain.returnToPreferredIfNeeded() {
                        LinkMigration.run(modelContext: sharedModelContainer.mainContext)
                    }
                    if AuthenticationService.shared.isSignedIn {
                        // syncAll migrates old-host links (local + cloud) itself
                        // before reconciling.
                        await FirebaseSyncService.shared.syncAll()
                        // Anything the download passes still handed us under an
                        // old host (e.g. written by a device on an older build)
                        // gets re-keyed on the spot.
                        LinkMigration.run(modelContext: sharedModelContainer.mainContext)
                    }
                    await NewEpisodeService.shared.checkForNewEpisodes()
                }
                // Shared links: Universal Links on our share host arrive as a
                // browsing activity, `onehd://` links as an open-URL.
                .onOpenURL { url in
                    if !DeepLinkRouter.shared.handle(url) {
                        _ = GIDSignIn.sharedInstance.handle(url)
                    }
                }
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL {
                        DeepLinkRouter.shared.handle(url)
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    // Coming back from the background: pick up what another device
                    // did meanwhile. Throttled inside syncIfStale, and a launch-time
                    // firing is absorbed by syncAll's already-syncing guard.
                    Task { await FirebaseSyncService.shared.syncIfStale() }
                }
        }
        .modelContainer(sharedModelContainer)
    }
}
