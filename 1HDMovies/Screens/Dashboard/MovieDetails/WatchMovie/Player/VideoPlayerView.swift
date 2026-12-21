import SwiftUI
import AVKit
import AVFoundation
import MediaPlayer
import os

private let log = Logger(subsystem: "com.dajver.one.hd", category: "Player")

struct VideoPlayerView: View {
    let url: String
    let referer: String
    var subtitles: [SubtitleTrack] = []
    var episodes: [MovieEpisodesDataModel] = []
    var currentEpisodeIndex: Int = 0
    /// Title shown in the top bar for a movie (episodes carry their own label).
    var title: String = ""
    var servers: [ServerOption] = []
    var selectedServer: ServerOption?
    /// Stable link of the item being played (episode link / movie watch URL). The
    /// player owns this as an immutable value and hands it back in callbacks, so the
    /// host never has to read its own @State from an escaping closure (unreliable).
    var contentLink: String = ""
    /// Seconds to resume playback from (0 starts at the beginning).
    var resumeAt: Double = 0
    /// Ukrainian dubs of this item; the Audio button appears when non-empty.
    var audioOptions: [DubSource] = []
    /// The dub playing now; nil = original audio.
    var selectedAudio: DubSource?
    let onClose: () -> Void
    /// Called with the absolute target episode index to load.
    var onEpisodeChange: ((Int) -> Void)?
    var onServerChange: ((ServerOption) -> Void)?
    /// Called with the chosen audio (nil = original) and the position to continue from.
    var onAudioChange: ((DubSource?, Double) -> Void)?
    /// Fires when the watched threshold is reached, with the played item's link.
    var onWatchedReached: ((String) -> Void)?
    /// Reports progress (link, position, duration) for resume-on-reopen.
    var onProgress: ((String, Double, Double) -> Void)?

    @State private var presented = false

    var body: some View {
        Color.black.ignoresSafeArea()
            .onAppear {
                guard !presented else { return }
                presented = true
                presentPlayer()
            }
    }

    private func presentPlayer() {
        guard let videoURL = URL(string: url) else { return }

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {}

        // The referer can be a saved link from before a domain move; the stream host
        // validates it, so send the live domain.
        let liveReferer = SiteDomain.live(referer)
        let headers = [
            "Referer": liveReferer,
            "Origin": liveReferer.hasSuffix("/") ? String(liveReferer.dropLast()) : liveReferer,
            "User-Agent": Config.userAgent
        ]

        let asset = AVURLAsset(url: videoURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)

        let playerVC = CustomPlayerViewController(
            player: player,
            subtitles: subtitles,
            episodes: episodes,
            currentEpisodeIndex: currentEpisodeIndex,
            title: title,
            servers: servers,
            selectedServer: selectedServer,
            contentLink: contentLink,
            resumeAt: resumeAt,
            audioOptions: audioOptions,
            selectedAudio: selectedAudio,
            onClose: onClose,
            onEpisodeChange: onEpisodeChange,
            onServerChange: onServerChange,
            onAudioChange: onAudioChange,
            onWatchedReached: onWatchedReached,
            onProgress: onProgress
        )
        playerVC.modalPresentationStyle = .fullScreen

        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first,
              let rootVC = windowScene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }

        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }

        topVC.present(playerVC, animated: true) {
            player.play()
        }
    }
}

// MARK: - Custom Player View Controller

class CustomPlayerViewController: UIViewController {
    private let player: AVPlayer
    private let subtitles: [SubtitleTrack]
    private let episodes: [MovieEpisodesDataModel]
    private let currentEpisodeIndex: Int
    private let titleText: String
    private let servers: [ServerOption]
    private let selectedServer: ServerOption?
    private let contentLink: String
    private let resumeAt: Double
    private let audioOptions: [DubSource]
    private let selectedAudio: DubSource?
    private let onClose: () -> Void
    private let onEpisodeChange: ((Int) -> Void)?
    private let onServerChange: ((ServerOption) -> Void)?
    private let onAudioChange: ((DubSource?, Double) -> Void)?
    private let onWatchedReached: ((String) -> Void)?
    private let onProgress: ((String, Double, Double) -> Void)?

    /// Mark the episode watched after this many seconds of playback position.
    private let watchedThreshold: Double = 300
    private var hasReachedWatchedThreshold = false

    /// Resume-point bookkeeping: seek once on first ready, then save throttled.
    private var hasSeekedToResume = false
    private var lastSavedSeconds: Double = -100
    private let progressSaveInterval: Double = 10

    // Video layer
    private var playerLayer: AVPlayerLayer!

    // Picture in Picture (floating always-on-top window, survives leaving the app)
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private let pipButton = UIButton(type: .system)
    private var isPiPActive: Bool { pipController?.isPictureInPictureActive ?? false }
    /// The app was sent out of the way when PiP started, so it has to be brought back when PiP ends.
    private var collapsedForPiP = false
    /// PiP is ending through its "return to app" button (as opposed to its close button).
    private var isRestoringFromPiP = false
    /// When PiP started — app-return events right after it are our own collapse settling, not the user.
    private var pipStartedAt: Date?
    /// Mac: observers for the app's window coming back (Dock click, ⌘-Tab, unhide).
    private var appReturnObservers: [NSObjectProtocol] = []
    /// The player itself is going away (close / prev / next / server switch).
    private var isLeavingPlayer = false
    /// Set when prev/next is triggered while in PiP (Mac media keys), so the next
    /// episode's player reopens straight into the floating window. Expires so a
    /// failed stream load can't make some later player start in PiP unexpectedly.
    private static var continueInPiPUntil: Date?
    /// Mac media keys (F7/F8/F9 or a keyboard's ⏮ ⏯ ⏭) registered with the remote command center.
    private var remoteCommandTargets: [(MPRemoteCommand, Any)] = []

    // Controls
    private let controlsContainer = UIView()
    private let topBar = UIView()
    private let episodeLabel = UILabel()
    private let playPauseButton = UIButton(type: .system)
    private let seekBar = SeekSlider()
    private let currentTimeLabel = UILabel()
    private let durationLabel = UILabel()
    private let closeButton = UIButton(type: .system)
    private let rewindButton = UIButton(type: .system)
    private let forwardButton = UIButton(type: .system)
    private let prevEpisodeButton = UIButton(type: .system)
    private let nextEpisodeButton = UIButton(type: .system)
    private let loadingIndicator = UIActivityIndicatorView(style: .large)

    // Bottom options row (below seek bar)
    private let subtitlesButton = UIButton(type: .system)
    private let speedButton = UIButton(type: .system)
    private let serverButton = UIButton(type: .system)
    private let audioButton = UIButton(type: .system)
    private let row1Stack = UIStackView()
    private let row2Stack = UIStackView()
    /// Portrait-only: stretch the options into an even 2-column grid.
    private var gridWidthConstraints: [NSLayoutConstraint] = []
    /// Audio renditions inside the current stream itself (e.g. original + English dub
    /// in one HLS playlist). Loaded once the item is ready; only used when > 1.
    private var streamAudioGroup: AVMediaSelectionGroup?
    private var optionsStack: UIStackView?
    private var optionsRowHeightConstraint: NSLayoutConstraint?

    // Subtitles
    private let subtitleLabel = UILabel()
    private var cues: [SubtitleCue] = []
    private var subtitlesEnabled = true
    /// Look of the subtitles (Settings → Subtitles), read once when the player opens.
    private let subtitleStyle = SubtitleStyle.current
    private var selectedTrack: SubtitleTrack?
    private var timeObserver: Any?

    // Speed
    private var currentSpeed: Float = 1.0
    private let speeds: [Float] = [0.5, 1.0, 1.5, 2.0]

    // Controls visibility
    private var controlsVisible = true
    private var hideControlsTask: Task<Void, Never>?
    private var isSeeking = false

    // Observations
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?

    init(player: AVPlayer, subtitles: [SubtitleTrack], episodes: [MovieEpisodesDataModel],
         currentEpisodeIndex: Int, title: String = "", servers: [ServerOption], selectedServer: ServerOption?,
         contentLink: String, resumeAt: Double,
         audioOptions: [DubSource] = [], selectedAudio: DubSource? = nil,
         onClose: @escaping () -> Void, onEpisodeChange: ((Int) -> Void)?,
         onServerChange: ((ServerOption) -> Void)?, onAudioChange: ((DubSource?, Double) -> Void)? = nil,
         onWatchedReached: ((String) -> Void)?,
         onProgress: ((String, Double, Double) -> Void)?) {
        self.player = player
        self.subtitles = subtitles
        self.episodes = episodes
        self.currentEpisodeIndex = currentEpisodeIndex
        self.titleText = title
        self.servers = servers
        self.selectedServer = selectedServer
        self.contentLink = contentLink
        self.resumeAt = resumeAt
        self.audioOptions = audioOptions
        self.selectedAudio = selectedAudio
        self.onClose = onClose
        self.onEpisodeChange = onEpisodeChange
        self.onServerChange = onServerChange
        self.onAudioChange = onAudioChange
        self.onWatchedReached = onWatchedReached
        self.onProgress = onProgress
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Sizing

    /// Controls are enlarged on iPad where there's more screen and touch targets
    /// benefit from being bigger / further apart.
    private var isPad: Bool { traitCollection.userInterfaceIdiom == .pad }
    private func scaled(_ base: CGFloat) -> CGFloat { isPad ? base * 1.6 : base }

    private var isPanelVisible: Bool { view.subviews.contains { $0 is PickerPanelView } }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupPlayerLayer()
        setupSubtitleLabel()
        setupControls()
        setupGestures()
        setupObservers()
        setupAppReturnObservers()

        if !subtitles.isEmpty {
            if subtitleStyle.enabledByDefault {
                let english = subtitles.first { $0.label.lowercased().contains("english") }
                if let track = english ?? subtitles.first {
                    selectTrack(track)
                }
            } else {
                subtitlesEnabled = false
                updateSubtitlesButtonTitle()
            }
        }

        scheduleHideControls()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        playerLayer.frame = view.bounds
        updateOptionsLayout()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        saveProgressNow()
        isLeavingPlayer = true
        // Leaving the player (close / prev / next / server switch) must take the
        // floating window with it, or it would keep showing the old stream.
        if isPiPActive { pipController?.stopPictureInPicture() }
        teardownMediaKeys()
    }

    // MARK: - Keyboard & pointer (Mac, iPad with a hardware keyboard / trackpad)

    override var canBecomeFirstResponder: Bool { true }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isLeavingPlayer = false
        becomeFirstResponder()
        setupMediaKeys()
    }

    // MARK: - Returning to the app while in PiP (Mac only)

    /// Bringing the app back (Dock icon, ⌘-Tab, unhide) while the video is in the
    /// floating window moves the video back into the app's window. AppKit posts
    /// these to the shared notification center, so they're observed by name.
    private func setupAppReturnObservers() {
        #if targetEnvironment(macCatalyst)
        let names = [
            "NSWindowDidDeminiaturizeNotification",
            "NSApplicationDidUnhideNotification",
            "NSApplicationDidBecomeActiveNotification"
        ].map { Notification.Name($0) }
        appReturnObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.restoreFromPiPOnAppReturn()
            }
        }
        #endif
    }

    private func restoreFromPiPOnAppReturn() {
        guard isPiPActive, !isRestoringFromPiP, !isLeavingPlayer,
              let started = pipStartedAt, Date().timeIntervalSince(started) > 1.5 else { return }
        // Goes through the restore delegate callback, so playback carries on in the window.
        pipController?.stopPictureInPicture()
    }

    // MARK: - Media keys (Mac only)

    /// ⏯ toggles playback even when the app isn't focused (the system routes media
    /// keys to the Now Playing app). ⏮ / ⏭ jump to the previous / next episode of a
    /// show and do nothing for a movie or at either end of the episode list.
    private func setupMediaKeys() {
        #if targetEnvironment(macCatalyst)
        guard remoteCommandTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()
        func add(_ command: MPRemoteCommand, enabled: Bool = true,
                 _ action: @escaping (CustomPlayerViewController) -> Void) {
            command.isEnabled = enabled
            let token = command.addTarget { [weak self] _ in
                guard let self else { return .commandFailed }
                action(self)
                return .success
            }
            remoteCommandTargets.append((command, token))
        }
        add(center.togglePlayPauseCommand) { $0.playPauseTapped() }
        add(center.playCommand) { vc in
            if vc.player.timeControlStatus != .playing { vc.playPauseTapped() }
        }
        add(center.pauseCommand) { $0.player.pause() }
        let hasEpisodes = episodes.count > 1
        add(center.previousTrackCommand, enabled: hasEpisodes && currentEpisodeIndex > 0) { $0.prevEpisodeTapped() }
        add(center.nextTrackCommand, enabled: hasEpisodes && currentEpisodeIndex < episodes.count - 1) { $0.nextEpisodeTapped() }
        updateNowPlaying()
        #endif
    }

    private func teardownMediaKeys() {
        #if targetEnvironment(macCatalyst)
        remoteCommandTargets.forEach { command, token in command.removeTarget(token) }
        remoteCommandTargets = []
        let center = MPRemoteCommandCenter.shared()
        center.previousTrackCommand.isEnabled = false
        center.nextTrackCommand.isEnabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
    }

    /// macOS only sends media keys to an app that publishes Now Playing info.
    private func updateNowPlaying() {
        #if targetEnvironment(macCatalyst)
        guard !remoteCommandTargets.isEmpty else { return }
        let isPlaying = player.timeControlStatus == .playing
        var info: [String: Any] = [
            MPNowPlayingInfoPropertyElapsedPlaybackTime: player.currentTime().seconds.isFinite ? player.currentTime().seconds : 0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(currentSpeed) : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue
        ]
        let title = titleText.isEmpty ? episodeLabel.text ?? "" : titleText
        if !title.isEmpty { info[MPMediaItemPropertyTitle] = title }
        if let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        #endif
    }

    /// Space = play/pause, ←/→ = ∓10s, Esc = close.
    override var keyCommands: [UIKeyCommand]? {
        let commands = [
            UIKeyCommand(input: " ", modifierFlags: [], action: #selector(playPauseTapped)),
            UIKeyCommand(input: UIKeyCommand.inputLeftArrow, modifierFlags: [], action: #selector(rewindTapped)),
            UIKeyCommand(input: UIKeyCommand.inputRightArrow, modifierFlags: [], action: #selector(forwardTapped)),
            UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(closeTapped))
        ]
        // Otherwise the focus system swallows the arrows / space.
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return commands
    }

    /// Moving the pointer reveals the controls (they auto-hide again while playing),
    /// so a mouse user never has to click just to see them.
    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed else { return }
        if !controlsVisible {
            controlsVisible = true
            UIView.animate(withDuration: 0.25) { self.controlsContainer.alpha = 1 }
        }
        if player.timeControlStatus == .playing {
            scheduleHideControls()
        }
    }

    private func updateOptionsLayout() {
        guard let stack = optionsStack else { return }
        let isLandscape = view.bounds.width > view.bounds.height
        let rows = [row1Stack, row2Stack]
        let buttons = [subtitlesButton, speedButton, audioButton, serverButton]
        arrangeOptionButtons(buttons.filter { !$0.isHidden }, isLandscape: isLandscape)
        if isLandscape {
            // Landscape: everything in one horizontal row, natural widths
            NSLayoutConstraint.deactivate(gridWidthConstraints)
            stack.axis = .horizontal
            stack.alignment = .center
            stack.spacing = 24
            rows.forEach { $0.distribution = .fill }
            buttons.forEach { $0.contentHorizontalAlignment = .center }
        } else {
            // Portrait: a 2x2 grid — [Subtitles | Speed] over [Audio | Server] —
            // with equal columns and leading-aligned buttons so icons line up.
            stack.axis = .vertical
            stack.alignment = .fill
            stack.spacing = 4
            rows.forEach { $0.distribution = .fillEqually }
            buttons.forEach { $0.contentHorizontalAlignment = .leading }
            NSLayoutConstraint.activate(gridWidthConstraints)
        }
    }

    deinit {
        if let observer = timeObserver { player.removeTimeObserver(observer) }
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        pipPossibleObservation?.invalidate()
        appReturnObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - Setup

    private func setupPlayerLayer() {
        playerLayer = AVPlayerLayer(player: player)
        playerLayer.videoGravity = .resizeAspect
        view.layer.addSublayer(playerLayer)
        setupPictureInPicture()
    }

    private func setupPictureInPicture() {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = AVPictureInPictureController(playerLayer: playerLayer) else { return }
        controller.delegate = self
        // Going home / switching apps while playing drops straight into the
        // floating window, no button press needed.
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        pipController = controller
        pipPossibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                let enabled = controller.isPictureInPicturePossible || controller.isPictureInPictureActive
                self.pipButton.isEnabled = enabled
                self.pipButton.alpha = enabled ? 1.0 : 0.3
                if controller.isPictureInPicturePossible, !controller.isPictureInPictureActive,
                   let until = Self.continueInPiPUntil {
                    Self.continueInPiPUntil = nil
                    if until > Date() { controller.startPictureInPicture() }
                }
            }
        }
    }

    @objc private func pipTapped() {
        guard let pipController else { return }
        if pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else if pipController.isPictureInPicturePossible {
            pipController.startPictureInPicture()
        }
    }

    private func updatePiPButton() {
        configureSymbolButton(pipButton, systemName: isPiPActive ? "pip.exit" : "pip.enter", size: 18)
    }

    private func setupSubtitleLabel() {
        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 0
        // Font / colour / outline come from the attributed text (see updateSubtitle).
        subtitleLabel.backgroundColor = subtitleStyle.uiBackgroundColor
        subtitleLabel.layer.cornerRadius = 4
        subtitleLabel.clipsToBounds = true
        subtitleLabel.isHidden = true
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(subtitleLabel)
        NSLayoutConstraint.activate([
            subtitleLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            subtitleLabel.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                                                  constant: -subtitleStyle.bottomOffset),
            subtitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 60),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -60)
        ])
    }

    private func setupControls() {
        controlsContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controlsContainer)
        NSLayoutConstraint.activate([
            controlsContainer.topAnchor.constraint(equalTo: view.topAnchor),
            controlsContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            controlsContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            controlsContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        // Top bar — close button
        topBar.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(topBar)
        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 44)
        ])

        configureSymbolButton(closeButton, systemName: "xmark", size: 18)
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        topBar.addSubview(closeButton)
        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 8),
            closeButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 44),
            closeButton.heightAnchor.constraint(equalToConstant: 44)
        ])

        // Picture-in-Picture toggle (top bar, trailing). Absent where PiP isn't supported.
        if pipController != nil {
            updatePiPButton()
            pipButton.addTarget(self, action: #selector(pipTapped), for: .touchUpInside)
            topBar.addSubview(pipButton)
            NSLayoutConstraint.activate([
                pipButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -8),
                pipButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
                pipButton.widthAnchor.constraint(equalToConstant: 44),
                pipButton.heightAnchor.constraint(equalToConstant: 44)
            ])
        }

        // Title label (top bar, center): the episode label for a show, or the movie
        // name for a standalone movie.
        let barTitle: String
        if !episodes.isEmpty {
            let ep = episodes[currentEpisodeIndex]
            barTitle = ep.episodeName.isEmpty ? ep.episodeNumber : "\(ep.episodeNumber) - \(ep.episodeName)"
        } else {
            barTitle = titleText
        }
        if !barTitle.isEmpty {
            episodeLabel.text = barTitle
            episodeLabel.font = .systemFont(ofSize: 15, weight: .medium)
            episodeLabel.textColor = .white
            episodeLabel.textAlignment = .center
            episodeLabel.translatesAutoresizingMaskIntoConstraints = false
            topBar.addSubview(episodeLabel)
            NSLayoutConstraint.activate([
                episodeLabel.centerXAnchor.constraint(equalTo: topBar.centerXAnchor),
                episodeLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
                episodeLabel.leadingAnchor.constraint(greaterThanOrEqualTo: closeButton.trailingAnchor, constant: 8),
                episodeLabel.trailingAnchor.constraint(lessThanOrEqualTo: topBar.trailingAnchor, constant: -52)
            ])
        }

        // Center controls
        let hasEpisodes = episodes.count > 1

        configureSymbolButton(prevEpisodeButton, systemName: "backward.end.fill", size: scaled(24))
        configureSymbolButton(rewindButton, systemName: "gobackward.10", size: scaled(30))
        configureSymbolButton(playPauseButton, systemName: "pause.fill", size: scaled(38))
        configureSymbolButton(forwardButton, systemName: "goforward.10", size: scaled(30))
        configureSymbolButton(nextEpisodeButton, systemName: "forward.end.fill", size: scaled(24))

        prevEpisodeButton.addTarget(self, action: #selector(prevEpisodeTapped), for: .touchUpInside)
        rewindButton.addTarget(self, action: #selector(rewindTapped), for: .touchUpInside)
        playPauseButton.addTarget(self, action: #selector(playPauseTapped), for: .touchUpInside)
        forwardButton.addTarget(self, action: #selector(forwardTapped), for: .touchUpInside)
        nextEpisodeButton.addTarget(self, action: #selector(nextEpisodeTapped), for: .touchUpInside)

        prevEpisodeButton.isEnabled = currentEpisodeIndex > 0
        prevEpisodeButton.alpha = currentEpisodeIndex > 0 ? 1.0 : 0.3
        nextEpisodeButton.isEnabled = currentEpisodeIndex < episodes.count - 1
        nextEpisodeButton.alpha = currentEpisodeIndex < episodes.count - 1 ? 1.0 : 0.3

        // Center stack: prev / play-pause / next. The seek (±10s) buttons live at the
        // far left/right screen edges (added below) so they're easy to reach.
        var centerItems: [UIView] = []
        if hasEpisodes { centerItems.append(prevEpisodeButton) }
        centerItems.append(playPauseButton)
        if hasEpisodes { centerItems.append(nextEpisodeButton) }

        let centerStack = UIStackView(arrangedSubviews: centerItems)
        centerStack.axis = .horizontal
        centerStack.spacing = scaled(56)
        centerStack.alignment = .center
        centerStack.translatesAutoresizingMaskIntoConstraints = false

        controlsContainer.addSubview(centerStack)
        NSLayoutConstraint.activate([
            centerStack.centerXAnchor.constraint(equalTo: controlsContainer.centerXAnchor),
            centerStack.centerYAnchor.constraint(equalTo: controlsContainer.centerYAnchor)
        ])

        // Buffering spinner shown in place of the play/pause button. Lives on `view`
        // (not the auto-hiding controls) so it stays visible while the stream loads.
        loadingIndicator.color = .white
        loadingIndicator.hidesWhenStopped = true
        loadingIndicator.isUserInteractionEnabled = false
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: playPauseButton.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: playPauseButton.centerYAnchor)
        ])
        if isPad { loadingIndicator.transform = CGAffineTransform(scaleX: 1.4, y: 1.4) }

        // Seek buttons pinned to the very left / right edges with a generous tap area.
        let edgeInset = scaled(28)
        let tapSize = scaled(64)
        controlsContainer.addSubview(rewindButton)
        controlsContainer.addSubview(forwardButton)
        NSLayoutConstraint.activate([
            rewindButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: edgeInset),
            rewindButton.centerYAnchor.constraint(equalTo: controlsContainer.centerYAnchor),
            rewindButton.widthAnchor.constraint(equalToConstant: tapSize),
            rewindButton.heightAnchor.constraint(equalToConstant: tapSize),
            forwardButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -edgeInset),
            forwardButton.centerYAnchor.constraint(equalTo: controlsContainer.centerYAnchor),
            forwardButton.widthAnchor.constraint(equalToConstant: tapSize),
            forwardButton.heightAnchor.constraint(equalToConstant: tapSize)
        ])

        // Seek bar row
        let seekRow = UIView()
        seekRow.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(seekRow)

        currentTimeLabel.text = "0:00"
        currentTimeLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        currentTimeLabel.textColor = .white
        currentTimeLabel.translatesAutoresizingMaskIntoConstraints = false

        durationLabel.text = "0:00"
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        durationLabel.textColor = .white
        durationLabel.translatesAutoresizingMaskIntoConstraints = false

        seekBar.minimumTrackTintColor = .white
        seekBar.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.3)
        seekBar.thumbTintColor = .white
        seekBar.translatesAutoresizingMaskIntoConstraints = false
        seekBar.addTarget(self, action: #selector(seekStarted), for: .touchDown)
        seekBar.addTarget(self, action: #selector(seekChanged), for: .valueChanged)
        seekBar.addTarget(self, action: #selector(seekEnded), for: [.touchUpInside, .touchUpOutside])

        seekRow.addSubview(currentTimeLabel)
        seekRow.addSubview(seekBar)
        seekRow.addSubview(durationLabel)

        NSLayoutConstraint.activate([
            seekRow.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            seekRow.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            seekRow.heightAnchor.constraint(equalToConstant: 28),
            currentTimeLabel.leadingAnchor.constraint(equalTo: seekRow.leadingAnchor),
            currentTimeLabel.centerYAnchor.constraint(equalTo: seekRow.centerYAnchor),
            currentTimeLabel.widthAnchor.constraint(equalToConstant: 52),
            seekBar.leadingAnchor.constraint(equalTo: currentTimeLabel.trailingAnchor, constant: 8),
            seekBar.trailingAnchor.constraint(equalTo: durationLabel.leadingAnchor, constant: -8),
            seekBar.centerYAnchor.constraint(equalTo: seekRow.centerYAnchor),
            durationLabel.trailingAnchor.constraint(equalTo: seekRow.trailingAnchor),
            durationLabel.centerYAnchor.constraint(equalTo: seekRow.centerYAnchor),
            durationLabel.widthAnchor.constraint(equalToConstant: 52)
        ])

        // Options row (below seek bar) — Subtitles & Speed
        let optionsRow = UIView()
        optionsRow.translatesAutoresizingMaskIntoConstraints = false
        controlsContainer.addSubview(optionsRow)

        NSLayoutConstraint.activate([
            seekRow.bottomAnchor.constraint(equalTo: optionsRow.topAnchor, constant: -4),
            optionsRow.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
            optionsRow.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            optionsRow.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            optionsRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 32)
        ])

        // Subtitles button
        configureTextButton(subtitlesButton, icon: "captions.bubble.fill", title: "Subtitles")
        subtitlesButton.addTarget(self, action: #selector(ccTapped), for: .touchUpInside)
        subtitlesButton.isHidden = subtitles.isEmpty
        optionsRow.addSubview(subtitlesButton)

        // Speed button
        configureTextButton(speedButton, icon: "speedometer", title: "Speed (1x)")
        speedButton.addTarget(self, action: #selector(speedTapped), for: .touchUpInside)
        optionsRow.addSubview(speedButton)

        // Server button
        let serverName = selectedServer?.name ?? "Server"
        configureTextButton(serverButton, icon: "server.rack", title: serverName)
        serverButton.addTarget(self, action: #selector(serverTapped), for: .touchUpInside)
        // The servers only carry the original audio, so hide them while a dub plays
        // (the Audio picker is the way back to English).
        let showServers = servers.count > 1 && selectedAudio == nil
        serverButton.isHidden = !showServers
        optionsRow.addSubview(serverButton)

        // Audio button — only when a Ukrainian dub exists for this item.
        audioButton.addTarget(self, action: #selector(audioTapped), for: .touchUpInside)
        optionsRow.addSubview(audioButton)

        // Two rows; which buttons go where is decided in `updateOptionsLayout`
        // from the ones actually visible (the Audio button can appear later).
        for row in [row1Stack, row2Stack] {
            row.axis = .horizontal
            row.spacing = 24
            row.alignment = .center
        }
        updateAudioButton()

        // Outer stack: row1 on top, row2 below (vertical in portrait, horizontal in landscape)
        let outerItems: [UIView] = [row1Stack, row2Stack]

        optionsStack = UIStackView(arrangedSubviews: outerItems)
        optionsStack!.alignment = .center
        optionsStack!.translatesAutoresizingMaskIntoConstraints = false
        optionsRow.addSubview(optionsStack!)

        NSLayoutConstraint.activate([
            optionsStack!.centerXAnchor.constraint(equalTo: optionsRow.centerXAnchor),
            optionsStack!.topAnchor.constraint(equalTo: optionsRow.topAnchor),
            optionsStack!.bottomAnchor.constraint(lessThanOrEqualTo: optionsRow.bottomAnchor),
            optionsStack!.widthAnchor.constraint(lessThanOrEqualTo: optionsRow.widthAnchor),
            subtitlesButton.heightAnchor.constraint(equalToConstant: 32),
            speedButton.heightAnchor.constraint(equalToConstant: 32),
            serverButton.heightAnchor.constraint(equalToConstant: 32),
            audioButton.heightAnchor.constraint(equalToConstant: 32)
        ])

        let fullWidth = optionsStack!.widthAnchor.constraint(equalTo: optionsRow.widthAnchor)
        fullWidth.priority = .defaultHigh
        gridWidthConstraints = [
            optionsStack!.widthAnchor.constraint(lessThanOrEqualToConstant: scaled(380)),
            fullWidth
        ]

        updateOptionsLayout()
    }

    /// Visible buttons, in order, split into rows: everything on one line in landscape
    /// or when there are at most two; otherwise rows of two.
    private var optionsArrangement: (landscape: Bool, buttons: [UIView])?

    private func arrangeOptionButtons(_ visible: [UIView], isLandscape: Bool) {
        // Runs on every layout pass — only touch the stacks when something changed.
        if let current = optionsArrangement, current.landscape == isLandscape,
           current.buttons.elementsEqual(visible, by: ===) { return }
        optionsArrangement = (isLandscape, visible)

        for row in [row1Stack, row2Stack] {
            row.arrangedSubviews.forEach { row.removeArrangedSubview($0) }
        }
        let oneLine = isLandscape || visible.count <= 2
        let firstRow = oneLine ? visible : Array(visible.prefix(2))
        let secondRow = oneLine ? [] : Array(visible.dropFirst(2))
        firstRow.forEach { row1Stack.addArrangedSubview($0) }
        secondRow.forEach { row2Stack.addArrangedSubview($0) }
        row2Stack.isHidden = secondRow.isEmpty
    }

    private func configureSymbolButton(_ button: UIButton, systemName: String, size: CGFloat) {
        let config = UIImage.SymbolConfiguration(pointSize: size, weight: .medium)
        button.setImage(UIImage(systemName: systemName, withConfiguration: config), for: .normal)
        button.tintColor = .white
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func configureTextButton(_ button: UIButton, icon: String, title: String) {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        config.title = title
        config.baseForegroundColor = .white
        config.imagePadding = 6
        config.titleLineBreakMode = .byTruncatingTail
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .systemFont(ofSize: 13, weight: .medium)
            return out
        }
        button.configuration = config
        button.translatesAutoresizingMaskIntoConstraints = false
    }

    private func setupGestures() {
        // Double-tap left/right to seek -10/+10 (YouTube-style).
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        view.addGestureRecognizer(doubleTap)

        // Single tap toggles the controls; wait for the double-tap to fail first.
        let tap = UITapGestureRecognizer(target: self, action: #selector(toggleControls))
        tap.delegate = self
        tap.require(toFail: doubleTap)
        view.addGestureRecognizer(tap)

        view.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:))))
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard !isPanelVisible else { return }
        let width = view.bounds.width
        guard width > 0 else { return }
        let x = gesture.location(in: view).x
        // Left 40% rewinds, right 40% fast-forwards; the middle is left for play/pause.
        if x < width * 0.4 {
            seekBy(-10)
            showSeekFeedback(forward: false)
        } else if x > width * 0.6 {
            seekBy(10)
            showSeekFeedback(forward: true)
        }
    }

    /// Brief side pill ("−10s" / "+10s") shown when double-tap seeking.
    private func showSeekFeedback(forward: Bool) {
        let pill = UILabel()
        pill.text = forward ? "+10s" : "−10s"
        pill.font = .systemFont(ofSize: scaled(16), weight: .bold)
        pill.textColor = .white
        pill.textAlignment = .center
        pill.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        pill.layer.cornerRadius = scaled(22)
        pill.clipsToBounds = true
        pill.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pill)

        let sideConstraint = forward
            ? pill.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -scaled(56))
            : pill.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: scaled(56))
        NSLayoutConstraint.activate([
            pill.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            sideConstraint,
            pill.widthAnchor.constraint(equalToConstant: scaled(92)),
            pill.heightAnchor.constraint(equalToConstant: scaled(44))
        ])

        pill.alpha = 0
        UIView.animate(withDuration: 0.12, animations: { pill.alpha = 1 }) { _ in
            UIView.animate(withDuration: 0.35, delay: 0.3, options: []) {
                pill.alpha = 0
            } completion: { _ in
                pill.removeFromSuperview()
            }
        }
    }

    private func setupObservers() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            self?.updateTime(time)
            self?.updateSubtitle(at: time.seconds)
            self?.checkWatchedThreshold(at: time.seconds)
            self?.reportProgress(at: time.seconds)
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                let isPlaying = player.timeControlStatus == .playing
                let name = isPlaying ? "pause.fill" : "play.fill"
                let cfg = UIImage.SymbolConfiguration(pointSize: self.scaled(38), weight: .medium)
                self.playPauseButton.setImage(UIImage(systemName: name, withConfiguration: cfg), for: .normal)
                self.updateLoadingState()
                self.updateNowPlaying()
            }
        }

        statusObservation = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                if item.status == .readyToPlay {
                    let duration = CMTimeGetSeconds(item.duration)
                    self.seekBar.maximumValue = Float(duration)
                    self.durationLabel.text = self.formatTime(duration)
                    self.resumePlaybackIfNeeded(duration: duration)
                    self.loadStreamAudioTracks(of: item)
                }
                self.updateLoadingState()
            }
        }

        updateLoadingState()
    }

    /// Shows the spinner (hiding the play/pause button) while the player is
    /// buffering — i.e. waiting to play or the current item isn't ready yet.
    private func updateLoadingState() {
        let isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let notReady = (player.currentItem?.status ?? .unknown) != .readyToPlay
        let loading = isBuffering || notReady
        playPauseButton.isHidden = loading
        if loading {
            loadingIndicator.startAnimating()
        } else {
            loadingIndicator.stopAnimating()
        }
    }

    /// Seeks to the saved resume point once, the first time the item is ready.
    private func resumePlaybackIfNeeded(duration: Double) {
        guard !hasSeekedToResume else { return }
        hasSeekedToResume = true
        guard resumeAt > 5 else { return }
        if duration.isFinite, duration > 0, resumeAt >= duration - 10 { return }
        player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 1))
    }

    /// Reports the current position no more than once per `progressSaveInterval`.
    private func reportProgress(at seconds: Double) {
        guard seconds.isFinite, !isSeeking else { return }
        guard abs(seconds - lastSavedSeconds) >= progressSaveInterval else { return }
        let duration = CMTimeGetSeconds(player.currentItem?.duration ?? .zero)
        guard duration.isFinite, duration > 0 else { return }
        lastSavedSeconds = seconds
        onProgress?(contentLink, seconds, duration)
    }

    /// Final save on the way out (close / next / prev / dismiss).
    private func saveProgressNow() {
        let seconds = CMTimeGetSeconds(player.currentTime())
        let duration = CMTimeGetSeconds(player.currentItem?.duration ?? .zero)
        guard seconds.isFinite, seconds > 0, duration.isFinite, duration > 0 else { return }
        onProgress?(contentLink, seconds, duration)
    }

    // MARK: - Actions

    @objc private func closeTapped() {
        player.pause()
        dismiss(animated: true) { self.onClose() }
    }

    @objc private func prevEpisodeTapped() {
        guard currentEpisodeIndex > 0 else { return }
        if isPiPActive { Self.continueInPiPUntil = Date().addingTimeInterval(60) }
        player.pause()
        dismiss(animated: true) { self.onEpisodeChange?(self.currentEpisodeIndex - 1) }
    }

    @objc private func nextEpisodeTapped() {
        guard currentEpisodeIndex < episodes.count - 1 else { return }
        if isPiPActive { Self.continueInPiPUntil = Date().addingTimeInterval(60) }
        player.pause()
        dismiss(animated: true) { self.onEpisodeChange?(self.currentEpisodeIndex + 1) }
    }

    @objc private func playPauseTapped() {
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            // `play()` would reset rate to 1.0 — resume at the selected speed so
            // 1.5x/2x survives a pause/resume.
            player.rate = currentSpeed
            scheduleHideControls()
        }
    }

    @objc private func rewindTapped() { seekBy(-10) }

    @objc private func forwardTapped() { seekBy(10) }

    private func seekBy(_ delta: Double) {
        let t = CMTimeGetSeconds(player.currentTime())
        guard t.isFinite else { return }
        var target = t + delta
        let d = CMTimeGetSeconds(player.currentItem?.duration ?? .zero)
        if d.isFinite { target = min(target, d) }
        player.seek(to: CMTime(seconds: max(0, target), preferredTimescale: 1))
    }

    @objc private func seekStarted() { isSeeking = true }

    @objc private func seekChanged() {
        let time = CMTime(seconds: Double(seekBar.value), preferredTimescale: 1)
        currentTimeLabel.text = formatTime(Double(seekBar.value))
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    @objc private func seekEnded() {
        isSeeking = false
    }

    @objc private func toggleControls() {
        controlsVisible.toggle()
        hideControlsTask?.cancel()
        UIView.animate(withDuration: 0.25) {
            self.controlsContainer.alpha = self.controlsVisible ? 1 : 0
        }
        // Only auto-hide if currently playing
        if controlsVisible && player.timeControlStatus == .playing {
            scheduleHideControls()
        }
    }

    private func scheduleHideControls() {
        hideControlsTask?.cancel()
        hideControlsTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, !isSeeking else { return }
            controlsVisible = false
            UIView.animate(withDuration: 0.25) { self.controlsContainer.alpha = 0 }
        }
    }

    // MARK: - Subtitles

    @objc private func ccTapped() {
        showPickerPanel(title: "Subtitles", items: buildSubtitleItems())
    }

    private func buildSubtitleItems() -> [PickerItem] {
        var items: [PickerItem] = []
        items.append(PickerItem(title: "Off", isSelected: !subtitlesEnabled) { [weak self] in
            self?.subtitlesEnabled = false
            self?.subtitleLabel.isHidden = true
            self?.updateSubtitlesButtonTitle()
        })
        for track in subtitles {
            let isSelected = subtitlesEnabled && selectedTrack?.url == track.url
            items.append(PickerItem(title: track.label, isSelected: isSelected) { [weak self] in
                self?.selectTrack(track)
            })
        }
        return items
    }

    private func selectTrack(_ track: SubtitleTrack) {
        subtitlesEnabled = true
        selectedTrack = track
        cues = []
        subtitleLabel.isHidden = true
        updateSubtitlesButtonTitle()

        guard let url = URL(string: track.url) else { return }

        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard let content = String(data: data, encoding: .utf8) else { return }
                let parsed = VTTParser.parse(content)
                await MainActor.run { self.cues = parsed }
            } catch {
                log.error("Failed to load subtitle: \(error.localizedDescription)")
            }
        }
    }

    private func updateSubtitlesButtonTitle() {
        let icon = subtitlesEnabled ? "captions.bubble.fill" : "captions.bubble"
        let title = subtitlesEnabled ? (selectedTrack?.label ?? "Subtitles") : "Subtitles"
        configureTextButton(subtitlesButton, icon: icon, title: title)
    }

    private func updateSubtitle(at time: TimeInterval) {
        // The floating window shows only the video layer; don't draw cues over the
        // "playing in Picture in Picture" placeholder left behind in the app.
        guard subtitlesEnabled, !isPiPActive else {
            if isPiPActive { subtitleLabel.isHidden = true }
            return
        }
        if let cue = cues.first(where: { time >= $0.startTime && time <= $0.endTime }) {
            subtitleLabel.attributedText = subtitleStyle.attributed("  \(cue.text)  ")
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.isHidden = true
        }
    }

    // MARK: - Speed

    @objc private func speedTapped() {
        var items: [PickerItem] = []
        for speed in speeds {
            let label = speed == 1.0 ? "Normal" : "\(speed)x"
            items.append(PickerItem(title: label, isSelected: speed == currentSpeed) { [weak self] in
                self?.setSpeed(speed)
            })
        }
        showPickerPanel(title: "Playback Speed", items: items)
    }

    // MARK: - Server

    @objc private func serverTapped() {
        var items: [PickerItem] = []
        for server in servers {
            let isSelected = server.id == selectedServer?.id
            items.append(PickerItem(title: server.name, isSelected: isSelected) { [weak self] in
                self?.player.pause()
                self?.dismiss(animated: true) {
                    self?.onServerChange?(server)
                }
            })
        }
        showPickerPanel(title: "Server", items: items)
    }

    // MARK: - Audio

    @objc private func audioTapped() {
        var items: [PickerItem] = []
        if selectedAudio == nil, let group = streamAudioGroup, let item = player.currentItem {
            // Tracks inside the playing stream: switch in place, no reload.
            let current = item.currentMediaSelection.selectedMediaOption(in: group)
            for option in group.options {
                items.append(PickerItem(title: option.displayName, isSelected: option == current) { [weak self] in
                    self?.selectStreamTrack(option, in: group)
                })
            }
        } else {
            // The 1hd.one stream's own audio — usually English, but it's whatever
            // language the film was made in (a Spanish film is Spanish here).
            items.append(PickerItem(title: "Original", isSelected: selectedAudio == nil) { [weak self] in
                self?.changeAudio(to: nil)
            })
        }
        for dub in audioOptions {
            items.append(PickerItem(title: dub.name, isSelected: dub.streamUrl == selectedAudio?.streamUrl) { [weak self] in
                self?.changeAudio(to: dub)
            })
        }
        showPickerPanel(title: "Audio", items: items)
    }

    private func changeAudio(to dub: DubSource?) {
        guard dub?.streamUrl != selectedAudio?.streamUrl else { return }
        let position = CMTimeGetSeconds(player.currentTime())
        player.pause()
        dismiss(animated: true) { [weak self] in
            self?.onAudioChange?(dub, position.isFinite ? position : 0)
        }
    }

    /// Reads the stream's audio renditions; applies the remembered track language.
    private func loadStreamAudioTracks(of item: AVPlayerItem) {
        guard streamAudioGroup == nil else { return }
        Task { @MainActor [weak self] in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                  group.options.count > 1, let self else { return }
            self.streamAudioGroup = group
            log.info("Stream audio tracks: \(group.options.map { $0.displayName })")
            if let lang = StreamAudioPreference.language,
               let option = group.options.first(where: { $0.extendedLanguageTag == lang }) {
                item.select(option, in: group)
            }
            self.updateAudioButton()
        }
    }

    private func selectStreamTrack(_ option: AVMediaSelectionOption, in group: AVMediaSelectionGroup) {
        player.currentItem?.select(option, in: group)
        StreamAudioPreference.language = option.extendedLanguageTag
        updateAudioButton()
    }

    private func updateAudioButton() {
        let hasStreamTracks = streamAudioGroup != nil && selectedAudio == nil
        audioButton.isHidden = audioOptions.isEmpty && !hasStreamTracks
        updateOptionsLayout()
        let title: String
        if selectedAudio != nil {
            title = "Українська"
        } else if let group = streamAudioGroup, let item = player.currentItem,
                  let current = item.currentMediaSelection.selectedMediaOption(in: group) {
            title = current.displayName
        } else {
            title = "Original"
        }
        configureTextButton(audioButton, icon: "waveform", title: title)
    }

    private func setSpeed(_ speed: Float) {
        currentSpeed = speed
        player.rate = speed
        let label = speed == 1.0 ? "Speed (1x)" : "Speed (\(speed)x)"
        configureTextButton(speedButton, icon: "speedometer", title: label)
    }

    // MARK: - Time

    private func checkWatchedThreshold(at seconds: Double) {
        guard !hasReachedWatchedThreshold, seconds.isFinite, seconds >= watchedThreshold else { return }
        hasReachedWatchedThreshold = true
        onWatchedReached?(contentLink)
    }

    private func updateTime(_ time: CMTime) {
        guard !isSeeking else { return }
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite else { return }
        seekBar.value = Float(seconds)
        currentTimeLabel.text = formatTime(seconds)
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    // MARK: - Picker Panel

    private func showPickerPanel(title: String, items: [PickerItem]) {
        let panel = PickerPanelView(title: title, items: items) { }
        panel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.topAnchor.constraint(equalTo: view.topAnchor),
            panel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            panel.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        panel.alpha = 0
        UIView.animate(withDuration: 0.2) { panel.alpha = 1 }
    }
}

// MARK: - Picture in Picture

extension CustomPlayerViewController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        subtitleLabel.isHidden = true
        updatePiPButton()
        // The floating window replaces the app: get the app out of the way so the
        // user doesn't have to minimise it / go home by hand.
        isRestoringFromPiP = false
        pipStartedAt = Date()
        collapsedForPiP = AppCollapse.collapse()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        updatePiPButton()
        let closedFromPiPWindow = !isRestoringFromPiP && !isLeavingPlayer
        isRestoringFromPiP = false
        guard collapsedForPiP else { return }
        collapsedForPiP = false
        #if targetEnvironment(macCatalyst)
        // Closing the floating window (its ✕) pauses playback and leaves the app
        // minimised; bring it back and carry on playing in the main window.
        if closedFromPiPWindow {
            AppCollapse.reopen()
            player.play()
        } else if isLeavingPlayer, Self.continueInPiPUntil != nil {
            // Prev/next from PiP: the new episode's player can only enter PiP from
            // a visible window, so bring the app back; it collapses again once the
            // new player starts PiP.
            AppCollapse.reopen()
        }
        #endif
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        log.error("PiP failed to start: \(error.localizedDescription)")
        updatePiPButton()
    }

    /// The player stays presented underneath the floating window, so returning to
    /// full screen needs no UI rebuild — just let the system animate back into it.
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        isRestoringFromPiP = true
        // iOS foregrounds the app by itself here; on the Mac the window we
        // minimised has to be brought back before the video animates into it.
        if collapsedForPiP { AppCollapse.reopen() }
        completionHandler(true)
    }
}

/// Sends the app out of the way while Picture in Picture is showing, and brings it back.
private enum AppCollapse {
    #if targetEnvironment(macCatalyst)
    /// Windows we minimised ourselves (AppKit `NSWindow`s, reached dynamically —
    /// Catalyst has no API for minimising).
    private static var minimizedWindows: [NSObject] = []
    private static var didHideApp = false

    private static var nsApp: NSObject? {
        guard let cls = NSClassFromString("NSApplication") as? NSObject.Type else { return nil }
        return cls.perform(NSSelectorFromString("sharedApplication"))?.takeUnretainedValue() as? NSObject
    }
    #endif

    /// Returns whether the app was actually collapsed.
    @discardableResult
    static func collapse() -> Bool {
        #if targetEnvironment(macCatalyst)
        guard let app = nsApp, let windows = app.value(forKey: "windows") as? [NSObject] else { return false }
        let fullScreenMask: UInt = 1 << 14 // NSWindow.StyleMask.fullScreen
        let appWindows = windows.filter {
            NSStringFromClass(type(of: $0)).contains("UINSWindow") && ($0.value(forKey: "visible") as? Bool ?? false)
        }
        guard !appWindows.isEmpty else { return false }
        let isFullScreen = appWindows.contains { (($0.value(forKey: "styleMask") as? UInt) ?? 0) & fullScreenMask != 0 }
        if isFullScreen {
            // A full-screen window can't be minimised; hide the whole app instead.
            app.perform(NSSelectorFromString("hide:"), with: nil)
            didHideApp = true
        } else {
            appWindows.forEach { $0.perform(NSSelectorFromString("miniaturize:"), with: nil) }
            minimizedWindows = appWindows
        }
        return true
        #else
        // Only when the user started PiP from inside the app — if they already
        // left (automatic PiP), there is nothing to collapse.
        guard UIApplication.shared.applicationState == .active else { return false }
        // There is no public API for going to the home screen.
        UIApplication.shared.perform(NSSelectorFromString("suspend"))
        return true
        #endif
    }

    static func reopen() {
        #if targetEnvironment(macCatalyst)
        guard let app = nsApp else { return }
        if didHideApp {
            app.perform(NSSelectorFromString("unhide:"), with: nil)
            didHideApp = false
        }
        minimizedWindows.forEach { $0.perform(NSSelectorFromString("deminiaturize:"), with: nil) }
        minimizedWindows = []
        app.perform(NSSelectorFromString("activate"))
        #endif
    }
}

// MARK: - Gesture Delegate

extension CustomPlayerViewController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // While a picker (subtitles / speed / server) is open it owns every touch.
        // On Mac Catalyst these recognizers otherwise win over the list's row
        // selection and cancel the click.
        if isPanelVisible { return false }
        guard let touchView = touch.view else { return true }
        if touchView is UIButton || touchView is UISlider { return false }
        // Check if touch hits any interactive control
        let point = touch.location(in: controlsContainer)
        if let hit = controlsContainer.hitTest(point, with: nil),
           hit is UIButton || hit is UISlider {
            return false
        }
        return true
    }
}

// MARK: - Seek Slider

/// A slider whose thumb jumps to wherever the track is clicked / tapped and then
/// keeps following the drag. A stock `UISlider` only tracks touches that start
/// on the thumb, so clicking elsewhere on the timeline did nothing.
final class SeekSlider: UISlider {
    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        updateValue(for: touch)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        updateValue(for: touch)
        return true
    }

    /// Taller hit area than the thin track, so the timeline is easy to hit.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        bounds.insetBy(dx: -8, dy: -12).contains(point)
    }

    private func updateValue(for touch: UITouch) {
        let track = trackRect(forBounds: bounds)
        let thumbWidth = thumbRect(forBounds: bounds, trackRect: track, value: value).width
        // The thumb's centre travels between half a thumb in from each end.
        let usable = track.width - thumbWidth
        guard usable > 0, maximumValue > minimumValue else { return }
        let x = touch.location(in: self).x - track.minX - thumbWidth / 2
        var fraction = Float(min(max(x / usable, 0), 1))
        if effectiveUserInterfaceLayoutDirection == .rightToLeft { fraction = 1 - fraction }
        setValue(minimumValue + fraction * (maximumValue - minimumValue), animated: false)
        sendActions(for: .valueChanged)
    }
}

// MARK: - Picker Data

struct PickerItem {
    let title: String
    let isSelected: Bool
    let action: () -> Void
}

// MARK: - Picker Panel View

class PickerPanelView: UIView {
    private let onDismiss: () -> Void

    private let items: [PickerItem]
    private weak var tableView: UITableView?
    private weak var panelContainer: UIView?

    init(title: String, items: [PickerItem], onDismiss: @escaping () -> Void) {
        self.items = items
        self.onDismiss = onDismiss
        super.init(frame: .zero)

        // Dimmed background
        backgroundColor = UIColor.black.withAlphaComponent(0.6)
        let tapBg = UITapGestureRecognizer(target: self, action: #selector(dismiss))
        tapBg.delegate = self
        addGestureRecognizer(tapBg)

        // Panel container
        let panel = UIView()
        panel.backgroundColor = UIColor(white: 0.15, alpha: 1)
        panel.layer.cornerRadius = 12
        panel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(panel)
        self.panelContainer = panel
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: centerXAnchor),
            panel.centerYAnchor.constraint(equalTo: centerYAnchor),
            panel.widthAnchor.constraint(equalToConstant: 280),
            panel.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, constant: -40)
        ])

        // Title
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .systemFont(ofSize: 16, weight: .bold)
        titleLabel.textColor = .white
        titleLabel.textAlignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: panel.topAnchor, constant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16),
            titleLabel.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16)
        ])

        // Scrollable list — self is the dataSource/delegate
        let tv = UITableView(frame: .zero, style: .plain)
        tv.backgroundColor = .clear
        tv.separatorColor = UIColor.white.withAlphaComponent(0.1)
        tv.showsVerticalScrollIndicator = true
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.register(PickerCell.self, forCellReuseIdentifier: "cell")
        tv.dataSource = self
        tv.delegate = self
        panel.addSubview(tv)
        self.tableView = tv

        let tableHeight = min(CGFloat(items.count) * 44, 340)
        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            tv.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            tv.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -8),
            tv.heightAnchor.constraint(equalToConstant: tableHeight)
        ])

        tv.reloadData()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func dismiss() {
        UIView.animate(withDuration: 0.15, animations: { self.alpha = 0 }) { _ in
            self.removeFromSuperview()
            self.onDismiss()
        }
    }
}

extension PickerPanelView: UIGestureRecognizerDelegate {
    /// The dismiss tap only takes touches on the dimmed background. Relying on
    /// recognizer ordering to protect the list worked on iOS but not on Mac
    /// Catalyst, where the background tap swallowed row clicks.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let panelContainer else { return true }
        return !panelContainer.bounds.contains(touch.location(in: panelContainer))
    }
}

extension PickerPanelView: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath) as! PickerCell
        let item = items[indexPath.row]
        cell.configure(title: item.title, isSelected: item.isSelected)
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        items[indexPath.row].action()
        dismiss()
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat { 44 }
}

// MARK: - Picker Cell

class PickerCell: UITableViewCell {
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .default, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        textLabel?.textColor = .white
        textLabel?.font = .systemFont(ofSize: 15)
        selectionStyle = .none
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, isSelected: Bool) {
        textLabel?.text = title
        accessoryType = isSelected ? .checkmark : .none
        tintColor = .white
        textLabel?.textColor = isSelected ? .white : UIColor.white.withAlphaComponent(0.8)
    }
}

/// Language tag of the in-stream audio track the user last picked (e.g. "en"), applied
/// whenever a later stream carries a track in that language.
enum StreamAudioPreference {
    private static let key = "player.preferredStreamAudioLanguage"

    static var language: String? {
        get { UserDefaults.standard.string(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}
