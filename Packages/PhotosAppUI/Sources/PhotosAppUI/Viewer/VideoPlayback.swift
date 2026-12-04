import AVFoundation
import Core
import Photos
import UIKit

/// Plays one viewer page's video. Its layer lives inside the page's zoom container, so
/// pinch-zoom works on video exactly as on photos and the two can't conflict. Created
/// when the page becomes a video page and torn down with it, so it can't get stuck.
@MainActor
final class VideoPlayback {
    let player = AVPlayer()
    private(set) var isReady = false
    private(set) var isPlaying = false
    private(set) var duration: Double = 0
    private(set) var currentTime: Double = 0
    var isMuted: Bool {
        get { player.isMuted }
        set {
            player.isMuted = newValue
            if wantsPlay { applyAudioSession() }
            onChange?()
        }
    }

    /// Sound for videos that start by themselves, for as long as the viewer is open: off at
    /// first (they play muted, as the system viewer does), on once the user unmutes one.
    static var soundOn = false
    var loops = UserDefaults.standard.bool(forKey: PhotosSettings.loopVideos)
    /// Called on play/pause, progress and readiness changes (for the controls).
    var onChange: (() -> Void)?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var externalObservation: NSKeyValueObservation?
    /// True while the video plays on an AirPlay device.
    private(set) var isExternal = false
    /// Called when AirPlay starts or stops for this player.
    var onExternalPlaybackChange: ((Bool) -> Void)?
    private var loadTask: Task<Void, Never>?
    private var phoneRequest: PHImageRequestID?
    private var wantsPlay = false
    /// While true, playback waits for the stream to buffer (see `loadStream(holdUntilBuffered:)`).
    private(set) var isHolding = false
    /// The player has run out of data and waits for more (the spinner shows again).
    private(set) var isWaitingForData = false
    /// How much of a progressively loaded video has arrived (nil when it isn't one).
    private(set) var downloadFraction: Double?
    private var progressive: ProgressiveVideoLoader?
    private var expectedDuration: Double = 0
    private var latestProgress: ProgressiveVideoLoader.Progress?
    enum ProgressiveEvent { case finished(URL), failed }
    private var onProgressiveEvent: ((ProgressiveEvent) -> Void)?
    private var reportedFinish = false
    /// The complete download, once cached: the player moves to it when the video next ends.
    private var localCopy: URL?

    /// Called with the cached file when a progressive download completes.
    func adoptLocalCopy(_ url: URL) { localCopy = url }
    private var holdFraction: Double?
    private var bufferObservation: NSKeyValueObservation?
    private var holdWatch: Task<Void, Never>?

    init() {
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        player.preventsDisplaySleepDuringVideoPlayback = true
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
                self.onChange?()
            }
        }
        externalObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] player, _ in
            let active = player.isExternalPlaybackActive
            Task { @MainActor in
                guard let self, self.isExternal != active else { return }
                self.isExternal = active
                self.onExternalPlaybackChange?(active)
            }
        }
        rateObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let playing = player.timeControlStatus != .paused
            let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            Task { @MainActor in
                guard let self, self.isPlaying != playing || self.isWaitingForData != waiting else { return }
                self.isPlaying = playing
                self.isWaitingForData = waiting
                self.onChange?()
            }
        }
    }

    func tearDown() {
        loadTask?.cancel()
        progressive?.cancel()
        progressive = nil
        onProgressiveEvent = nil
        holdWatch?.cancel()
        bufferObservation = nil
        if let phoneRequest { PHImageManager.default().cancelImageRequest(phoneRequest) }
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        statusObservation = nil
        rateObservation = nil
        externalObservation = nil
        onChange = nil
        onExternalPlaybackChange = nil
    }

    /// A video on the phone (PhotoKit handles slow-motion compositions and iCloud downloads).
    func loadPhoneVideo(localID: String) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject else { return }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        phoneRequest = PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { [weak self] item, _ in
            guard let item else { return }
            Task { @MainActor in self?.use(item) }
        }
    }

    /// A Cloud video, streamed with range requests (the original file; no transcoding).
    /// With `holdUntilBuffered`, playback waits until that share of the video is buffered
    /// (or the buffer stops growing), so a slow server can't make it stutter.
    func loadStream(url: URL, headers: [String: String], holdUntilBuffered fraction: Double? = nil) {
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        holdFraction = fraction
        isHolding = fraction != nil
        use(item)
        guard fraction != nil else { return }
        bufferObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.checkHold() }
        }
        // AVPlayer may cap its buffer below the target: release once it stops growing.
        holdWatch = Task { [weak self] in
            var last = -1.0
            var still = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isHolding else { return }
                let end = self.bufferedEnd()
                still = end > last + 0.1 ? 0 : still + 1
                last = end
                if self.isReady, end > 0, still >= 4, self.player.currentItem?.isPlaybackLikelyToKeepUp == true { self.releaseHold() }
            }
        }
    }

    private func bufferedEnd() -> Double {
        guard let item = player.currentItem else { return 0 }
        let now = item.currentTime()
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            if range.containsTime(now) || range.start >= now { return range.end.seconds }
        }
        return 0
    }

    private func checkHold() {
        guard isHolding, isReady, let holdFraction, duration > 0 else { return }
        let end = bufferedEnd()
        if end >= duration * holdFraction || end >= duration - 0.5 { releaseHold() }
    }

    private func releaseHold() {
        guard isHolding else { return }
        isHolding = false
        holdWatch?.cancel()
        bufferObservation = nil
        if wantsPlay { player.play() }
        onChange?()
    }

    /// A Cloud video that plays while it downloads (see `ProgressiveVideoLoader`). Playback waits
    /// until the rest should arrive before it's needed, judged from the download's speed so far.
    func loadProgressive(_ loader: ProgressiveVideoLoader, expectedDuration: Double, onEvent: @escaping (ProgressiveEvent) -> Void) {
        progressive = loader
        self.expectedDuration = expectedDuration
        onProgressiveEvent = onEvent
        isHolding = true
        holdFraction = nil
        downloadFraction = 0
        loader.onProgress = { [weak self] progress in
            Task { @MainActor in self?.progressChanged(progress) }
        }
        use(AVPlayerItem(asset: loader.makeAsset()))
        loader.start()
    }

    private func progressChanged(_ progress: ProgressiveVideoLoader.Progress) {
        guard progressive != nil else { return }
        latestProgress = progress
        if progress.total > 0 { downloadFraction = Double(progress.downloaded) / Double(progress.total) }
        if progress.failed {
            onProgressiveEvent?(.failed)
            return
        }
        if progress.isFinished, !reportedFinish, let file = progressive?.fileURL {
            reportedFinish = true
            onProgressiveEvent?(.finished(file))
        }
        checkProgressiveHold()
        onChange?()
    }

    /// Safe to start when what's left will arrive in 85 % of the playing time at the speed so far.
    private func checkProgressiveHold() {
        guard isHolding, progressive != nil, isReady, let progress = latestProgress, progress.total > 0 else { return }
        let length = duration > 0 ? duration : expectedDuration
        let remaining = Double(progress.total - progress.downloaded)
        let enoughStarted = progress.downloaded >= min(progress.total, 3 << 20)
        if progress.isFinished || (enoughStarted && progress.bytesPerSecond > 0 && length > 0 && remaining / progress.bytesPerSecond <= length * 0.85) {
            VideoFetchLog.say(String(format: "starting at %.0f %% downloaded (%.1f MB/s)", 100 * Double(progress.downloaded) / Double(progress.total), progress.bytesPerSecond / 1e6))
            releaseHold()
        }
    }

    /// A local file (e.g. a downloaded original or a Live Photo's motion part).
    func loadFile(_ url: URL) {
        use(AVPlayerItem(url: url))
    }

    private var stallObserver: NSObjectProtocol?

    private func use(_ item: AVPlayerItem) {
        player.replaceCurrentItem(with: item)
        if VideoFetchLog.isEnabled {
            let source = (item.asset as? AVURLAsset)?.url.isFileURL == true ? "file" : "stream"
            VideoFetchLog.say("playing from \(source)")
            if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
            stallObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    VideoFetchLog.say(String(format: "STALLED at %.1f s (buffered to %.1f s)", self?.currentTime ?? 0, self?.bufferedEnd() ?? 0))
                }
            }
        }
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let ready = item.status == .readyToPlay
            let failed = item.status == .failed ? item.error?.localizedDescription : nil
            let seconds = item.duration.seconds
            Task { @MainActor in
                guard let self else { return }
                if let failed { Log.media.error("Video failed: \(failed, privacy: .public)") }
                self.isReady = ready
                if ready { self.duration = seconds.isFinite ? seconds : 0 }
                if ready, self.progressive != nil { self.checkProgressiveHold() }
                if ready, self.isHolding, self.duration > 0, let fraction = self.holdFraction {
                    // Ask AVPlayer to buffer well past the point where playback may start.
                    self.player.currentItem?.preferredForwardBufferDuration = self.duration * fraction + 10
                    self.checkHold()
                }
                if ready, self.wantsPlay, !self.isHolding { self.player.play() }
                if failed != nil, self.isHolding { self.isHolding = false }
                self.onChange?()
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let local = self.localCopy {
                    // From the cached file from now on (smooth loops and seeks, no loader).
                    self.localCopy = nil
                    self.progressive?.cancel()
                    self.progressive = nil
                    self.downloadFraction = nil
                    self.use(AVPlayerItem(url: local))
                }
                self.player.seek(to: .zero)
                if self.loops { self.player.play() } else { self.wantsPlay = false }
            }
        }
    }

    /// Continues from the same moment with another source (e.g. a URL an AirPlay receiver can open).
    func switchSource(to url: URL) {
        let time = player.currentTime()
        let resume = wantsPlay || isPlaying
        progressive?.cancel()
        progressive = nil
        downloadFraction = nil
        holdWatch?.cancel()
        bufferObservation = nil
        holdFraction = nil
        isHolding = false
        use(AVPlayerItem(url: url))
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        if resume { play() }
    }

    func play() {
        wantsPlay = true
        applyAudioSession()
        if isReady, !isHolding { player.play() }
    }

    /// With sound, video plays through the silent switch and takes over from other audio.
    /// Muted, it leaves whatever else is playing (music, a podcast) alone.
    private func applyAudioSession() {
        let session = AVAudioSession.sharedInstance()
        if player.isMuted {
            try? session.setCategory(.ambient, mode: .moviePlayback, options: [.mixWithOthers])
        } else {
            try? session.setCategory(.playback, mode: .moviePlayback)
        }
        try? session.setActive(true)
    }

    func pause() {
        wantsPlay = false
        player.pause()
    }

    func togglePlay() {
        isPlaying || wantsPlay ? pause() : play()
    }

    /// `fraction` 0…1. Precise seeks when the finger stops; quick ones while scrubbing.
    func seek(toFraction fraction: Double, precise: Bool) {
        guard duration > 0 else { return }
        let time = CMTime(seconds: duration * min(max(fraction, 0), 1), preferredTimescale: 600)
        let tolerance = precise ? CMTime.zero : CMTime(seconds: 0.25, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance)
        currentTime = time.seconds
        onChange?()
    }

    /// Evenly spaced frames for the scrubber, generated off the main thread.
    func thumbnails(count: Int, height: CGFloat) async -> [UIImage] {
        guard let asset = player.currentItem?.asset else { return [] }
        return await Self.frames(of: asset, count: count, maxSide: height * 3).map(UIImage.init(cgImage:))
    }

    @concurrent
    private static func frames(of asset: AVAsset, count: Int, maxSide: CGFloat) async -> [CGImage] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSide, height: maxSide)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 1, preferredTimescale: 600)
        guard let duration = try? await asset.load(.duration), duration.seconds > 0 else { return [] }
        var images: [CGImage] = []
        for index in 0..<count {
            let time = CMTime(seconds: duration.seconds * (Double(index) + 0.5) / Double(count), preferredTimescale: 600)
            if let (image, _) = try? await generator.image(at: time) { images.append(image) }
        }
        return images
    }
}

/// A view backed by an `AVPlayerLayer`, sized like the photo it replaces.
final class PlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    init(player: AVPlayer) {
        super.init(frame: .zero)
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
