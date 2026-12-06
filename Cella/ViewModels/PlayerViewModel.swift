//
//  PlayerViewModel.swift
//  Cella
//
//  Manages the player state, automix analysis, and audio playback.
//

import SwiftUI
import AVFoundation
import MediaPlayer

@Observable
class PlayerViewModel {
    // MARK: - State

    var playerState: PlayerState = .idle {
        didSet {
            guard playerState != oldValue else { return }
            switch playerState {
            case .playing:
                scheduleLegacyLrcUpgradeIfNeeded()
            case .paused:
                cancelLegacyLrcUpgrade(clearStaged: false)
            case .autoMix, .idle, .loading, .analyzing:
                cancelLegacyLrcUpgrade(clearStaged: true)
            }
        }
    }
    var currentVolume: Float = 1.0
    /// The transition style chosen for the blend currently in progress
    /// (nil when not mixing). Drives the playing pill's transition-method label.
    private(set) var activeTransitionStyle: TransitionStyle?
    /// Beatmatch Only mode: force only Beatmatch Blend transitions (full
    /// beatmatch). Hold B 3s to activate; tap B again to turn off.
    var beatmatchOnly: Bool = false {
        didSet { crossfader.beatmatchOnly = beatmatchOnly }
    }

    /// Song dragged onto the 21:9 stage to arm as the next transition.
    /// Does NOT reorder `mixQueue` — album order / current index are untouched.
    private(set) var preparedTransitionTrack: TrackAsset?
    /// Incremented on every scroll/drag/mute interaction so the volume rail wakes
    /// even when pushing against 0% or 100%.
    var volumeInteractionTick: Int = 0
    /// Elastic rubber-band stretch `[-1, 1]` when pushing past 0% or 100%.
    var volumeOverscroll: CGFloat = 0
    /// True while actively scrolling/dragging volume so the rail smoothly blooms wider.
    var isVolumeActivelyAdjusting: Bool = false
    var importError: String?
    var analysisProgress: Double = 0
    var analyzedTrackCount: Int = 0
    var totalTrackCount: Int = 0

    private var nowPlayingTimer: Timer?
    private var playbackTimer: Timer?
    /// Manual skip/tap blend held for the next outgoing downbeat (beat-fit
    /// handoff). Cancelled by a newer request or an auto track-end blend.
    private var pendingDownbeatTimer: Timer?

    var currentPreset: OrquestaPreset = .natural

    // MARK: - Automix Components

    var mixQueue: MixQueue? {
        didSet {
            // Queue identity changed — drop memoized groupings (rebuilt lazily).
            // Without this, views reading `albums` pay O(N) grouping on every
            // 20Hz clock tick instead of only when the queue actually changes.
            cachedAlbums = nil
            cachedAlbumSongsDir = nil
            cachedAlbumSongs = nil
        }
    }
    /// Last scanned Cluster library — survives tab switches (ClusterView is
    /// rebuilt on every return) so coming back is instant, not a rescan.
    var clusterLibrary: ClusterLibrary?
    private let audioEngine: MixAudioEngine
    private let trackAnalyzer: TrackAnalyzer
    private var crossfader: Crossfader
    private let config: AudioConfig

    // MARK: - Import State

    private var requestedStartFileName: String?
    private var cacheTask: Task<Void, Never>?
    private var activeAnalysisHeadURL: URL?

    /// Blend (smooth crossfade to) state. When set, the currently playing track
    /// keeps playing while the target pack is prepared; we crossfade directly
    /// into the requested track.
    private var blendSourceTrack: TrackAsset?
    private var blendPending = false

    // MARK: - Engine Log

    var engineLog: [String] = []
    private let maxLogLines = 30

    // MARK: - Lyrics

    var currentLyrics: [LrcLine] = []
    /// Source format of the currently loaded lyrics — '...' gap behavior
    /// (recenter, header hide, reveal pulse) applies only to .clarc.
    var currentLyricsIsClarc = false
    var nextLyrics: [LrcLine] = []
    var lyricsMode: LyricsMode = .off
    var currentLyricsTrackURL: URL?
    /// Resolved lyric file URL backing `currentLyrics` (`.clarc` or legacy `.lrc`).
    var currentLyricsFileURL: URL?

    /// During a crossfade the audible track is already switching, but the
    /// engine's currentTime still tracks the outgoing player until the handoff
    /// completes. Override the lyric clock with the incoming entry point so
    /// the Cella tab shows the NEW song's lyrics at the right place from the
    /// first blended beat — cleared once the engine swaps players.
    var lyricTimeOverride: TimeInterval?

    /// Last track lyrics were resolved for (hit or miss). Until this matches
    /// the current track, "no lyrics" UI stays hidden — no centered flash.
    var lyricsResolvedURL: URL?
    var highlightLyricIndex: Int? = nil
    var showLyricSwipe: Bool = false
    var lastLyricBadgeTrackID: String?
    var lastQualityTrackID: String?

    // Album pill state — owned by the view model so it survives tab switches.
    var albumPillVisible: Bool = false
    var albumPillTitle: String = ""
    var albumPillSourceName: String = ""
    var albumPillCover: NSImage?
    var albumPillHiRes: Bool = false
    var albumPillHiSoVisible: Bool = false
    var albumPillHiSoAlbumDir: String?
    var albumPillAlbumDir: String? {
        didSet {
            if albumPillAlbumDir != oldValue {
                cachedAlbumSongsDir = nil
                cachedAlbumSongs = nil
            }
        }
    }
    var albumPillRevealTick: Int = 0
    private(set) var albumPillDelayPending: Bool = false
    private var albumPillDelayTask: Task<Void, Never>?
    var albumPickerVisible: Bool = false

    // MARK: - Dropped LRC Import & Legacy LRC Upgrade

    /// Staged `.lrc` awaiting one-tap Return (Enter) confirmation to convert/upgrade
    /// into Cella's native `CLARC/1` format.
    struct PendingLrcConversion: Identifiable, Equatable {
        let id = UUID()
        let sourceURL: URL
        let targetTrackURL: URL
        let targetTrackTitle: String
        let targetTrackArtists: [String]
        let targetAlbumName: String?
        let targetDuration: TimeInterval
        let lineCount: Int
        /// `false` for a freshly dropped `.lrc` (lyrics hidden until confirmed);
        /// `true` for a song already backed by a legacy `.lrc` (appears after 5s of playback).
        let isUpgrade: Bool
    }

    /// Brief drop feedback (app-wide .lrc/.clarc drops). Auto-clears.
    var dropNotice: String?
    private var dropNoticeTask: Task<Void, Never>?

    /// .lrc/.clarc files awaiting a target song pick (picker shows them in turn).
    /// ContentView presents the song picker while this is non-empty.
    var pendingLrcQueue: [URL] = []

    /// Dropped or legacy `.lrc` files waiting for Return (Enter) confirmation to convert to `.clarc`.
    var pendingLrcConversions: [PendingLrcConversion] = []

    /// Active `.lrc → .clarc` confirmation shown in the pill below the playing bar.
    var pendingLrcConversion: PendingLrcConversion? {
        pendingLrcConversions.first
    }

    /// 5-second delay task before offering a Clarc upgrade pill on songs using legacy `.lrc`.
    private var legacyLrcUpgradeTask: Task<Void, Never>?
    /// Standardized URLs of legacy `.lrc` files whose upgrade prompt was dismissed this session.
    private var dismissedUpgradeLrcURLs: Set<URL> = []

    /// Lyric files a drop may attach: .lrc + .clarc.
    static let droppedLrcExtensions: Set<String> = ["lrc", "clarc"]

    /// Audio extensions accepted as a dragged song to arm a transition.
    static let droppedAudioExtensions: Set<String> = ["mp3", "wav", "m4a", "flac", "aac", "caf", "ogg", "aif"]
    /// Lyric read precedence per directory (CLARC newer — tried first).
    static let lyricFileExtensions = ["clarc", "lrc"]

    func showDropNotice(_ text: String) {
        dropNoticeTask?.cancel()
        dropNotice = text
        dropNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.dropNotice = nil
        }
    }

    /// App-wide lyric drop entry point. A lone `.clarc` attaches straight to the
    /// playing song; a lone `.lrc` stages for Return (Enter) conversion under the
    /// playing bar (lyrics do not show until confirmed). Multi-file drops queue
    /// for the song picker (one pick per file, in order).
    func handleDroppedLrc(_ url: URL) {
        handleDroppedLrcs([url])
    }

    func handleDroppedLrcs(_ urls: [URL]) {
        let files = urls.filter {
            Self.droppedLrcExtensions.contains($0.pathExtension.lowercased())
                && FileManager.default.fileExists(atPath: $0.path)
        }
        guard !files.isEmpty else { return }
        if files.count == 1, let track = mixQueue?.currentTrack {
            let file = files[0]
            if file.pathExtension.lowercased() == "lrc" {
                stagePendingLrcConversion(file, for: track, replaceSingle: true)
            } else {
                attachDroppedLrc(file, to: track)
            }
            return
        }
        guard let queue = mixQueue, !queue.isEmpty else {
            showDropNotice("Play a song first, then drop the .lrc")
            return
        }
        // Dedupe: overlapping drop zones may re-deliver the same files.
        let fresh = files.filter { !pendingLrcQueue.contains($0) }
        pendingLrcQueue.append(contentsOf: fresh)
    }

    /// Stages a dropped `.lrc` file for user confirmation (Return / Enter) to convert
    /// to `.clarc`. Does NOT move the file or display lyrics until confirmed.
    func stagePendingLrcConversion(_ srcURL: URL, for track: TrackAsset, replaceSingle: Bool = false) {
        guard FileManager.default.fileExists(atPath: srcURL.path) else { return }
        let standardized = srcURL.standardizedFileURL

        // Dedupe overlapping drop zones delivering the same file twice.
        if pendingLrcConversions.contains(where: {
            !$0.isUpgrade && $0.sourceURL.standardizedFileURL == standardized && $0.targetTrackURL == track.url
        }) {
            return
        }

        // Validate readable lyric content before showing the confirmation pill.
        let parsed = LrcParser.load(from: srcURL)
        let lineCount: Int
        if !parsed.lines.isEmpty || !parsed.metadata.isEmpty {
            lineCount = parsed.lines.count
        } else if let raw = try? String(contentsOf: srcURL, encoding: .utf8),
                  let clarcDoc = ClarcParser.parse(raw),
                  !clarcDoc.lines.isEmpty || !clarcDoc.metadata.isEmpty {
            lineCount = clarcDoc.lines.count
        } else {
            showDropNotice("No lyrics inside \(srcURL.lastPathComponent)")
            return
        }

        // An explicit manual drop takes priority over any background 5s legacy upgrade prompt.
        cancelLegacyLrcUpgrade(clearStaged: true)

        let duration = track.analysis?.duration
            ?? (track.url == mixQueue?.currentTrack?.url ? currentDuration : 0)

        let item = PendingLrcConversion(
            sourceURL: srcURL,
            targetTrackURL: track.url,
            targetTrackTitle: track.trackTitle,
            targetTrackArtists: track.artists,
            targetAlbumName: track.albumName,
            targetDuration: duration,
            lineCount: lineCount,
            isUpgrade: false
        )

        if replaceSingle, pendingLrcConversions.count <= 1 {
            pendingLrcConversions = [item]
        } else {
            pendingLrcConversions.append(item)
        }
    }

    /// Cancels the 5-second legacy `.lrc` upgrade countdown; optionally clears any
    /// staged background upgrade pill (never touches manually dropped `.lrc` entries).
    private func cancelLegacyLrcUpgrade(clearStaged: Bool) {
        legacyLrcUpgradeTask?.cancel()
        legacyLrcUpgradeTask = nil
        if clearStaged {
            pendingLrcConversions.removeAll { $0.isUpgrade }
        }
    }

    /// When the currently playing song is backed by a legacy `.lrc` file, waits 5 seconds
    /// of active playback (mirroring AlbumPill's Hi-So reveal) before offering the
    /// transparent LRC → Clarc upgrade pill below the playing bar.
    private func scheduleLegacyLrcUpgradeIfNeeded() {
        legacyLrcUpgradeTask?.cancel()
        legacyLrcUpgradeTask = nil

        guard playerState == .playing,
              !currentLyricsIsClarc,
              !currentLyrics.isEmpty,
              let track = mixQueue?.currentTrack,
              let lrcURL = currentLyricsFileURL,
              currentLyricsTrackURL == track.url,
              lrcURL.pathExtension.lowercased() == "lrc",
              FileManager.default.fileExists(atPath: lrcURL.path) else {
            return
        }

        let standardized = lrcURL.standardizedFileURL
        guard !dismissedUpgradeLrcURLs.contains(standardized) else { return }
        // Never interrupt a manually dropped `.lrc`, and don't double-stage the same upgrade.
        guard !pendingLrcConversions.contains(where: { !$0.isUpgrade }) else { return }
        if pendingLrcConversions.contains(where: {
            $0.isUpgrade && $0.sourceURL.standardizedFileURL == standardized && $0.targetTrackURL == track.url
        }) {
            return
        }

        let targetURL = track.url
        let lineCount = currentLyrics.count
        legacyLrcUpgradeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.legacyLrcUpgradeTask = nil

            guard self.playerState == .playing,
                  !self.currentLyricsIsClarc,
                  let current = self.mixQueue?.currentTrack,
                  current.url == targetURL,
                  self.currentLyricsFileURL?.standardizedFileURL == standardized,
                  FileManager.default.fileExists(atPath: lrcURL.path),
                  !self.dismissedUpgradeLrcURLs.contains(standardized),
                  !self.pendingLrcConversions.contains(where: { !$0.isUpgrade }) else {
                return
            }

            let duration = current.analysis?.duration ?? self.currentDuration
            let item = PendingLrcConversion(
                sourceURL: lrcURL,
                targetTrackURL: current.url,
                targetTrackTitle: current.trackTitle,
                targetTrackArtists: current.artists,
                targetAlbumName: current.albumName,
                targetDuration: duration,
                lineCount: lineCount,
                isUpgrade: true
            )
            self.pendingLrcConversions.removeAll { $0.isUpgrade }
            self.pendingLrcConversions.append(item)
        }
    }

    /// Converts the active pending `.lrc` into a valid `CLARC/1` file inside the
    /// song's album `lrc/` folder, trashes the old `.lrc`, and reloads lyrics live.
    func confirmPendingLrcConversion() {
        guard !pendingLrcConversions.isEmpty else { return }
        cancelLegacyLrcUpgrade(clearStaged: false)
        let pending = pendingLrcConversions.removeFirst()
        dismissedUpgradeLrcURLs.remove(pending.sourceURL.standardizedFileURL)
        guard FileManager.default.fileExists(atPath: pending.sourceURL.path) else {
            showDropNotice("Source .lrc file no longer exists")
            return
        }

        // Parse legacy LRC (or rescue if a CLARC document was saved with .lrc extension).
        var meta: ClarcMetadata
        let lines: [LrcLine]
        if let raw = try? String(contentsOf: pending.sourceURL, encoding: .utf8),
           let existingClarc = ClarcParser.parse(raw) {
            meta = existingClarc.metadata
            lines = existingClarc.lines
        } else {
            let loaded = LrcParser.load(from: pending.sourceURL)
            meta = ClarcParser.from(lrc: loaded.metadata)
            lines = loaded.lines
        }

        // Enrich missing metadata fields from the target track so the generated .clarc is complete.
        if meta.title.isEmpty {
            meta.title = pending.targetTrackTitle
        }
        if meta.artists.isEmpty, !pending.targetTrackArtists.isEmpty {
            meta.artists = pending.targetTrackArtists
        }
        if meta.album.isEmpty, let album = pending.targetAlbumName, !album.isEmpty {
            meta.album = album
        }
        if meta.duration.isEmpty, pending.targetDuration > 0 {
            let totalSec = Int(pending.targetDuration.rounded())
            meta.duration = String(format: "%02d:%02d", totalSec / 60, totalSec % 60)
        }

        let clarcContent = ClarcParser.compose(metadata: meta, lines: lines)
        let albumDir = pending.targetTrackURL.deletingLastPathComponent()
        let lrcDir = albumDir.appendingPathComponent("lrc")
        let base = pending.targetTrackURL.deletingPathExtension().lastPathComponent
        let dest = lrcDir.appendingPathComponent(base + ".clarc")

        do {
            try FileManager.default.createDirectory(at: lrcDir, withIntermediateDirectories: true)
            try clarcContent.write(to: dest, atomically: true, encoding: .utf8)

            // Move the source .lrc (and any stale sibling .lrc) to Trash so .clarc is the clean twin.
            if pending.sourceURL.standardizedFileURL != dest.standardizedFileURL {
                do {
                    try FileManager.default.trashItem(at: pending.sourceURL, resultingItemURL: nil)
                } catch {
                    try? FileManager.default.removeItem(at: pending.sourceURL)
                }
            }
            let staleSiblingLrc = lrcDir.appendingPathComponent(base + ".lrc")
            if staleSiblingLrc.standardizedFileURL != pending.sourceURL.standardizedFileURL,
               FileManager.default.fileExists(atPath: staleSiblingLrc.path) {
                try? FileManager.default.trashItem(at: staleSiblingLrc, resultingItemURL: nil)
            }

            if pending.targetTrackURL == mixQueue?.currentTrack?.url {
                loadLyrics(for: pending.targetTrackURL)
            }
            let verb = pending.isUpgrade ? "Upgraded" : "Converted"
            log("\(verb) LRC → Clarc: \(pending.targetTrackTitle) ← \(pending.sourceURL.lastPathComponent)")
            showDropNotice("\(verb) to Clarc: \(pending.targetTrackTitle)")
        } catch {
            showDropNotice("Couldn't convert to Clarc: \(error.localizedDescription)")
        }
    }

    /// Dismisses the active pending `.lrc → .clarc` confirmation without modifying any files.
    func cancelPendingLrcConversion() {
        guard !pendingLrcConversions.isEmpty else { return }
        let removed = pendingLrcConversions.removeFirst()
        if removed.isUpgrade {
            dismissedUpgradeLrcURLs.insert(removed.sourceURL.standardizedFileURL)
        }
    }

    /// Attaches a dropped lyric file to a song: `.lrc` stages for Return confirmation
    /// to convert to `.clarc`; `.clarc` moves directly into `<album>/lrc/<Song>.clarc`.
    func attachDroppedLrc(_ srcURL: URL, to track: TrackAsset) {
        let ext = srcURL.pathExtension.lowercased()
        guard Self.droppedLrcExtensions.contains(ext) else {
            showDropNotice("Not a lyric file")
            return
        }
        if ext == "lrc" {
            stagePendingLrcConversion(srcURL, for: track, replaceSingle: false)
            return
        }
        guard FileManager.default.fileExists(atPath: srcURL.path) else { return }
        let albumDir = track.url.deletingLastPathComponent()
        let lrcDir = albumDir.appendingPathComponent("lrc")
        let base = track.url.deletingPathExtension().lastPathComponent
        let dest = lrcDir.appendingPathComponent(base + ".clarc")
        do {
            try FileManager.default.createDirectory(at: lrcDir, withIntermediateDirectories: true)
            if srcURL.standardizedFileURL != dest.standardizedFileURL {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                do {
                    try FileManager.default.moveItem(at: srcURL, to: dest)
                } catch {
                    // Cross-volume move: copy + remove instead.
                    try FileManager.default.copyItem(at: srcURL, to: dest)
                    try? FileManager.default.removeItem(at: srcURL)
                }
            }
            // Clean up any stale .lrc sibling now that a .clarc is attached.
            let staleLrc = lrcDir.appendingPathComponent(base + ".lrc")
            if FileManager.default.fileExists(atPath: staleLrc.path) {
                try? FileManager.default.trashItem(at: staleLrc, resultingItemURL: nil)
            }
            if track.url == mixQueue?.currentTrack?.url {
                loadLyrics(for: track.url)
            }
            log("Lyrics attached: \(track.trackTitle) ← \(srcURL.lastPathComponent)")
            showDropNotice("Lyrics attached: \(track.trackTitle)")
        } catch {
            showDropNotice("Couldn't attach lyrics: \(error.localizedDescription)")
        }
    }

    // Transient "Intro skipped Ns" badge on the Cella screen. Set when a
    // blend skips an incoming intro, auto-cleared after a few seconds.
    var introSkipBadge: String?
    private var introSkipTask: Task<Void, Never>?

    /// Shows the intro-skip badge for a computed crossfade (no-op when the
    /// blend keeps the full intro).
    func announceIntroSkip(params: CrossfadeParams) {
        guard params.skipIntro, params.vocalConnectionPoint > 0.5 else { return }
        introSkipTask?.cancel()
        introSkipBadge = String(format: "Intro skipped %.0fs", params.vocalConnectionPoint)
        introSkipTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            self?.introSkipBadge = nil
        }
    }

    // Quality / bitrate pill state — survives tab switches.
    var qualityPillsVisible: Bool = false
    var currentAudioMetadata: AudioFileMetadata?
    var currentAudioMetadataURL: URL?
    private var playlistFolderURL: URL?
    private var cueSheet: CueSheet?
    private var cueTracksByFile: [String: CueTrack] = [:]
    private var cueAlbumNames: [String: String] = [:]
    private var albumCueArtists: [String: String] = [:]

    /// Artist mode: non-nil when queue filtered to single artist via Cluster Artist tab.
    /// Cella tab shows flat artist songs + Artist pill instead of albums.
    var activeArtistFilter: String?
    var activeArtistPackURL: URL?

    var currentTrackHasLrc: Bool {
        guard let url = mixQueue?.currentTrack?.url else { return false }
        return hasLyric(for: url)
    }

    /// Lyric file candidates for a track, in read order: album's own lrc/ dir,
    /// then the effective pack's lrc/ dir, then legacy same-dir placement.
    /// Within each directory, .clarc is preferred over .lrc (CLARC newer),
    /// but directory depth wins — album/lrc/Song.lrc beats pack-root/Song.clarc.
    private func lyricCandidates(for trackURL: URL, folder: URL) -> [URL] {
        let base = trackURL.deletingPathExtension().lastPathComponent
        let albumDir = trackURL.deletingLastPathComponent()
        // Follow cella playlist structure: owning pack for second fallback
        // (library mode folder is *.cluster, LRCs live in pack/lrc).
        let effectiveFolder: URL
        if folder.pathExtension.lowercased() == "cluster" {
            effectiveFolder = owningPack(for: trackURL, fallback: folder)
        } else {
            effectiveFolder = folder
        }
        let dirs = [
            albumDir.appendingPathComponent("lrc"),
            effectiveFolder.appendingPathComponent("lrc"),
            effectiveFolder
        ]
        var candidates: [URL] = []
        for dir in dirs {
            for ext in Self.lyricFileExtensions {
                candidates.append(dir.appendingPathComponent(base + "." + ext))
            }
        }
        return candidates
    }

    /// Parses whichever lyric container the URL points at (.clarc vs .lrc).
    private func parseLyricFile(at url: URL) -> [LrcLine] {
        if url.pathExtension.lowercased() == "clarc" {
            return ClarcParser.load(from: url).lines
        }
        return LrcParser.load(from: url).lines
    }

    func hasLyric(for url: URL) -> Bool {
        guard let folder = playlistFolderURL else { return false }
        return lyricCandidates(for: url, folder: folder)
            .contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    func hasLyric(for track: TrackAsset) -> Bool {
        hasLyric(for: track.url)
    }

    /// True when the resolved lyric file for `track` uses the native `.clarc` format.
    func hasClarcLyric(for track: TrackAsset) -> Bool {
        guard let folder = playlistFolderURL else { return false }
        guard let first = lyricCandidates(for: track.url, folder: folder)
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            return false
        }
        return first.pathExtension.lowercased() == "clarc"
    }

    /// Returns the timestamps of the first and last non-gap sung lyric lines for `trackURL`
    /// when a `.clarc` or `.lrc` file exists, allowing AutoMix to finish the outgoing track's
    /// final sung phrase cleanly and preserve a generous runway before the incoming first vocal.
    private func lyricBounds(for trackURL: URL) -> (first: Double?, last: Double?) {
        let lines: [LrcLine]
        if trackURL == currentLyricsTrackURL, !currentLyrics.isEmpty {
            lines = currentLyrics
        } else if let folder = playlistFolderURL,
                  let candidate = lyricCandidates(for: trackURL, folder: folder)
                    .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            lines = parseLyricFile(at: candidate)
        } else {
            return (nil, nil)
        }
        let sung = lines.filter { line in
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed != "..." && trimmed != "…"
        }
        return (sung.first?.time, sung.last?.time)
    }

    var isTransitioning: Bool {
        playerState == .autoMix
    }

    // MARK: - Computed Properties

    var playlistCount: Int { mixQueue?.count ?? 0 }
    var hasTracks: Bool { mixQueue?.isEmpty == false }

    var activeEngine: String {
        return "Real-Time"
    }

    func log(_ message: String) {
        let ts = String(format: "%.1f", Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 100))
        engineLog.append("[\(ts)] \(message)")
        if engineLog.count > maxLogLines {
            engineLog.removeFirst(engineLog.count - maxLogLines)
        }
    }

    var statusText: String? {
        guard let queue = mixQueue, !queue.isEmpty else {
            switch playerState {
            case .idle: return nil
            case .analyzing(let progress):
                return "Analyzing: \(Int(progress * 100))%"
            case .loading:
                return "Building mix queue..."
            default:
                return nil
            }
        }

        let track = queue.currentTrack
        let trackName = track?.fileName ?? "Unknown"

        switch playerState {
        case .idle:
            return "Ready"
        case .playing:
            var text = "Playing: \(trackName)"
            if soloMode { text = "Solo: \(trackName)" }
            if let analysis = track?.analysis {
                if let bpm = analysis.bpm {
                    text += " • \(Int(bpm)) BPM"
                }
                if let key = analysis.keySignature {
                    text += " • \(key.tonic) \(key.mode)"
                }
            }
            return text
        case .paused:
            return soloMode ? "Solo paused: \(trackName)" : "Paused: \(trackName)"
        case .analyzing(let progress):
            return "Analyzing \(analyzedTrackCount)/\(totalTrackCount) • \(Int(progress * 100))%"
        case .loading:
            return "Building mix queue..."
        case .autoMix:
            return "AutoMix"
        }
    }

    // MARK: - Initialization

    init() {
        self.config = .standard
        self.audioEngine = MixAudioEngine(config: .standard)
        self.trackAnalyzer = TrackAnalyzer(config: .standard)
        self.crossfader = Crossfader(config: .standard)

        setupRemoteCommandCenter()
        setupTrackEndHandler()
        startNowPlayingTimer()
        startAlbumPillObservation()
    }

    deinit {
        nowPlayingTimer?.invalidate()
        playbackTimer?.invalidate()
    }

    // MARK: - Setup

    private func setupTrackEndHandler() {
        audioEngine.onTrackEnd = { [weak self] in
            print("[PlayerViewModel] onTrackEnd callback fired")
            self?.handleTrackEnd()
        }
        audioEngine.onCrossfadeCompleted = { [weak self] in
            self?.completePendingSwitch()
        }
        audioEngine.onCrossfadeStarted = { [weak self] style in
            self?.activeTransitionStyle = style
        }
    }

    /// Runs the pending track-switch completion only once the engine has actually
    /// swapped players. Without this, the wall-clock asyncAfter could fire before
    /// the swap and index the new song's lyrics against the outgoing clock.
    private var pendingSwitchCompletion: (() -> Void)?

    private func completePendingSwitch() {
        guard let pending = pendingSwitchCompletion else { return }
        pendingSwitchCompletion = nil
        activeTransitionStyle = nil
        // The engine has swapped players — drop the incoming lyric override
        // so the real clock drives the (already loaded) new song's lyrics.
        lyricTimeOverride = nil
        // Force-sync clock BEFORE state flip so lyrics index the new song immediately.
        syncPlaybackTime()
        pending()
    }

    /// Call at crossfade start: the incoming track is audible from the first
    /// blended beat, so the Cella tab must show ITS lyrics (at its actual entry
    /// point) instead of continuing to highlight the outgoing song.
    private func beginCrossfadeLyrics(for incoming: TrackAsset, entryTime: Double) {
        loadLyrics(for: incoming.url)
        lyricTimeOverride = max(0, entryTime)
    }

    private func startNowPlayingTimer() {
        nowPlayingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.updateNowPlayingInfo()
        }
        // Fast playback-time sync (drives lyric lines, progress bar) — 20Hz
        // instead of the old 1Hz, so lyric changes appear immediately.
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.syncPlaybackTime()
        }
    }

    private func syncPlaybackTime() {
        lagProbeTick()
        let engineTime = audioEngine.currentTime
        let newDuration = audioEngine.duration
        // While blending, the incoming song is already audible — show its
        // lyrics at its own entry point instead of the outgoing clock.
        let newTime = lyricTimeOverride ?? engineTime
        if abs(newTime - currentTime) > 2.0 && lyricTimeOverride == nil {
            print("[TICK] currentTime jump \(String(format: "%.1f", currentTime)) -> \(String(format: "%.1f", newTime)) dur=\(String(format: "%.1f", newDuration)) state=\(playerState)")
        }
        // Epsilon guard: @Observable notifies on every set, so unconditional
        // 20Hz writes re-evaluate every observing view even when paused or
        // the clock barely moved. Skip no-op writes to keep large queues cheap.
        if abs(newTime - currentTime) > 0.01 {
            currentTime = newTime
        }
        if abs(newDuration - currentDuration) > 0.01 {
            currentDuration = newDuration
        }
    }

    // MARK: - Lag probe (temporary diagnostics)

    /// Measures 20Hz timer callback delay: late callbacks mean the main
    /// thread is blocked or starved. Summarized per 10s window with the
    /// analysis progress attached, so jank correlates with its cause.
    private var probeLastTick: CFTimeInterval = 0
    private var probeOverruns = 0
    private var probeMaxDelay: CFTimeInterval = 0
    private var probeWindowStart: CFTimeInterval = 0

    private func lagProbeTick() {
        let now = Date().timeIntervalSinceReferenceDate
        if probeLastTick > 0 {
            let dt = now - probeLastTick
            if dt > 0.1 { probeOverruns += 1 }
            probeMaxDelay = max(probeMaxDelay, dt)
        }
        probeLastTick = now
        if probeWindowStart == 0 { probeWindowStart = now }
        if now - probeWindowStart >= 10 {
            let line = "[LAG] overruns=\(probeOverruns) maxDelay=\(String(format: "%.3f", probeMaxDelay)) analyzed=\(analyzedTrackCount)/\(totalTrackCount) state=\(playerState)"
            print(line, terminator: "\n")
            let url = URL(fileURLWithPath: "/tmp/cella-lag.log")
            let entry = line + "\n"
            if FileManager.default.fileExists(atPath: url.path),
               let fh = try? FileHandle(forWritingTo: url) {
                try? fh.seekToEnd()
                try? fh.write(contentsOf: Data(entry.utf8))
                try? fh.close()
            } else {
                try? entry.write(to: url, atomically: true, encoding: .utf8)
            }
            probeOverruns = 0
            probeMaxDelay = 0
            probeWindowStart = now
        }
    }

    // MARK: - Playback Info

    var currentTime: TimeInterval = 0
    var currentDuration: TimeInterval = 0

    func seekTo(time: TimeInterval) {
        guard playerState == .playing || playerState == .paused else { return }
        guard let queue = mixQueue, !queue.isEmpty else { return }
        let clamped = max(0, min(time, audioEngine.duration))
        audioEngine.seek(to: clamped)
        if playerState == .playing, queue.count > 1,
           let current = queue.currentTrack, let next = queue.nextTrack,
           next.url != current.url {
            let nextLyrics = lyricBounds(for: next.url)
            let params = crossfader.computeCrossfadeParams(
                outgoing: current,
                incoming: next,
                incomingFirstLyric: nextLyrics.first
            )
            if audioEngine.crossfadeTriggerDelay <= 12.0 {
                audioEngine.prepareCrossfadeBuffer(
                    incomingURL: next.url,
                    params: params,
                    incomingAnalysis: next.analysis
                )
            } else {
                scheduleCrossfadeWarmup()
            }
        }
        syncPlaybackTime()
        updateNowPlayingInfo()
    }

    // MARK: - Lyric Insert (palette)

    /// The lyric FILE this track's edits belong to (clarc preferred, exactly
    /// like the reader) — nil when the pack has no lyric file for it.
    private func resolveLrcURL(for trackURL: URL) -> URL? {
        guard let folder = playlistFolderURL else { return nil }
        return lyricCandidates(for: trackURL, folder: folder)
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Resolution, or a creation target when the pack has none yet.
    /// New lyric files are born CLARC — the editor's native format.
    private func resolveOrCreateLrcURL(for trackURL: URL) -> URL? {
        if let existing = resolveLrcURL(for: trackURL) { return existing }
        guard playlistFolderURL != nil else { return nil }
        let base = trackURL.deletingPathExtension().lastPathComponent
        let lrcDir = trackURL.deletingLastPathComponent().appendingPathComponent("lrc")
        if !FileManager.default.fileExists(atPath: lrcDir.path) {
            try? FileManager.default.createDirectory(at: lrcDir, withIntermediateDirectories: true)
        }
        return lrcDir.appendingPathComponent(base + ".clarc")
    }

    private func lrcTimestamp(_ time: TimeInterval) -> String {
        let ms = Int((time * 100).truncatingRemainder(dividingBy: 100))
        let totalSec = Int(time)
        let sec = totalSec % 60
        let min = totalSec / 60
        return String(format: "%02d:%02d.%02d", min, sec, ms)
    }

    func insertBreak(at time: TimeInterval) -> Bool {
        return insertLyricLine(at: time, text: "...")
    }

    /// Palette command: drops a lyric line at the current time.
    /// `text` is what the user quoted in `addLy "…"`; empty falls back to the
    /// placeholder so a bare `addLy` still marks a spot to fill in later.
    func addLyric(at time: TimeInterval, text: String = "") -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return insertLyricLine(at: time, text: trimmed.isEmpty ? Self.lyricPlaceholder : trimmed)
    }

    static let lyricPlaceholder = "lyricGoeshere"

    private func insertLyricLine(at time: TimeInterval, text: String) -> Bool {
        guard let trackURL = mixQueue?.currentTrack?.url,
              let lyricURL = resolveOrCreateLrcURL(for: trackURL) else { return false }

        // CLARC is the native lyric format — every insert lands in a .clarc
        // document (converting a legacy .lrc source), never raw .lrc lines.
        var meta = ClarcMetadata()
        var lines = [LrcLine]()
        if lyricURL.pathExtension.lowercased() == "clarc" {
            let doc = ClarcParser.load(from: lyricURL)
            meta = doc.metadata
            lines = doc.lines
        } else {
            let loaded = LrcParser.load(from: lyricURL)
            meta = ClarcParser.from(lrc: loaded.metadata)
            lines = loaded.lines
        }
        lines.append(LrcLine(time: time, text: text))
        lines.sort { $0.time < $1.time }
        let content = ClarcParser.compose(metadata: meta, lines: lines)
        let writeURL: URL = lyricURL.pathExtension.lowercased() == "clarc"
            ? lyricURL
            : (lyricURL.deletingLastPathComponent().appendingPathComponent(
                   lyricURL.deletingPathExtension().lastPathComponent + ".clarc"))
        do {
            try content.write(to: writeURL, atomically: true, encoding: .utf8)
        } catch {
            print("[Clarc] Lyric insert failed: \(error)")
            return false
        }
        loadLyrics(for: trackURL)

        let insertedIndex = currentLyrics.firstIndex { abs($0.time - time) < 0.01 }
        highlightLyricIndex = insertedIndex
        showLyricSwipe = true
        return true
    }

    func insertInit() -> Bool {
        return insertBreak(at: 0)
    }

    private func sortLrcLines(_ lines: [String]) -> [String] {
        let parsed: [(String, TimeInterval)] = lines.map { line in
            let time = extractLrcTime(line)
            return (line, time)
        }
        return parsed.sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    private func extractLrcTime(_ line: String) -> TimeInterval {
        guard let range = line.range(of: #"^\[[0-9:.]+\]"#, options: .regularExpression) else {
            return -1
        }
        let tag = String(line[range]).dropFirst().dropLast()
        let parts = tag.components(separatedBy: ":")
        guard parts.count == 2 else { return -1 }
        let minParts = parts[1].components(separatedBy: ".")
        guard let m = Double(parts[0]) else { return -1 }
        guard let s = Double(minParts[0]) else { return -1 }
        var ms: Double = 0
        if minParts.count > 1, let msVal = Double(minParts[1]) {
            ms = msVal / pow(10.0, Double(minParts[1].count))
        }
        return m * 60 + s + ms
    }

    // MARK: - Queue Management

    func moveTrack(from source: IndexSet, to destination: Int) {
        guard var queue = mixQueue else { return }
        queue.tracks.move(fromOffsets: source, toOffset: destination)

        let wasPlaying = queue.currentIndex
        var newIndex = wasPlaying
        for srcIdx in source {
            if srcIdx < wasPlaying {
                newIndex = min(newIndex + 1, queue.tracks.count - 1)
            } else if srcIdx > wasPlaying {
                newIndex = max(newIndex - 1, 0)
            }
        }
        if source.contains(wasPlaying) {
            newIndex = destination > wasPlaying ? destination - 1 : destination
        }
        queue.currentIndex = min(max(newIndex, 0), queue.tracks.count - 1)
        mixQueue = queue
    }

    func removeTrack(at index: Int) {
        guard var queue = mixQueue, index >= 0, index < queue.tracks.count else { return }

        let wasPlayingCurrent = index == queue.currentIndex
        queue.tracks.remove(at: index)

        if queue.tracks.isEmpty {
            mixQueue = nil
            playerState = .idle
            soloMode = false
            preSoloTracks = nil
            audioEngine.stop()
            return
        }

        if wasPlayingCurrent {
            queue.currentIndex = min(index, queue.tracks.count - 1)
            if let track = queue.currentTrack {
                do {
                    try loadTrackAndRestore(
                        url: track.url,
                        barTimestamps: track.analysis?.barTimestamps ?? [],
                        analysis: track.analysis
                    )
                    if playerState == .playing || playerState == .paused {
                        playerState = .playing
                        audioEngine.play()
                    }
                } catch {
                    importError = "Failed to load track: \(error.localizedDescription)"
                }
            }
        } else if index < queue.currentIndex {
            queue.currentIndex -= 1
        }

        mixQueue = queue
    }

    /// Drops a song onto the 21:9 stage to arm it as the next transition.
    /// "Prepare to transition" — re-arms + pre-decodes the crossfade to this
    /// song WITHOUT starting it and WITHOUT reordering `mixQueue`: album order
    /// and `currentIndex` are untouched. Shows it in the Next pill. Reuses a
    /// queued entry or builds a `TrackAsset` from disk + cached analysis.
    func prepareTransitionTo(url: URL) {
        guard let queue = mixQueue, let current = queue.currentTrack else { return }
        guard url != current.url else { return }
        let track: TrackAsset = queue.tracks.first(where: { $0.url == url })
            ?? makeTrackAsset(from: url, playlistFolder: playlistFolderURL)
        preparedTransitionTrack = track
        // Picked next song from another album that isn't analyzed: analyze it.
        if track.analysis == nil { analyzeSongIfNeeded(url: track.url) }
        scheduleCrossfadeWarmup()
    }

    /// Re-arms the upcoming transition (e.g. after toggling Beatmatch Only).
    func scheduleCrossfadeWarmupRearm() { scheduleCrossfadeWarmup() }

    /// Track that will play next: a song armed onto the 21:9 stage wins;
    /// otherwise the natural next in queue order. `mixQueue` is never reordered.
    var nextUpTrack: TrackAsset? {
        preparedTransitionTrack ?? mixQueue?.nextTrack
    }

    func jumpToTrack(at index: Int) {
        guard var queue = mixQueue, index >= 0, index < queue.tracks.count else { return }
        guard index != queue.currentIndex else { return }

        queue.currentIndex = index
        mixQueue = queue

        if let track = queue.currentTrack {
            do {
                try loadTrackAndRestore(
                    url: track.url,
                    barTimestamps: track.analysis?.barTimestamps ?? [],
                    analysis: track.analysis
                )
                playerState = .playing
                audioEngine.play()
            } catch {
                importError = "Failed to load track: \(error.localizedDescription)"
            }
        }

        updateNowPlayingInfo()
    }

    /// Tracks in the same album folder as the currently playing track.
    /// Memoized: invalidated by mixQueue/albumPillAlbumDir didSet.
    private var cachedAlbumSongsDir: String?
    private var cachedAlbumSongs: [TrackAsset]?
    var albumSongs: [TrackAsset] {
        guard let dir = albumPillAlbumDir, let queue = mixQueue else { return [] }
        if let cachedDir = cachedAlbumSongsDir, let cached = cachedAlbumSongs,
           cachedDir == dir {
            return cached
        }
        let songs = queue.tracks.filter { $0.url.deletingLastPathComponent().path == dir }
        cachedAlbumSongsDir = dir
        cachedAlbumSongs = songs
        return songs
    }

    /// All albums present in the loaded queue, each with its songs.
    /// Memoized: invalidated by mixQueue didSet. Views like the album pill
    /// and popovers read this on every clock tick — without the cache each
    /// read is an O(N) regroup over the whole playlist.
    private var cachedAlbums: [AlbumGroup]?
    var albums: [AlbumGroup] {
        if let cached = cachedAlbums { return cached }
        guard let queue = mixQueue else { return [] }
        var order: [String] = []
        var groups: [String: [TrackAsset]] = [:]
        for track in queue.tracks {
            let dir = track.url.deletingLastPathComponent().path
            if groups[dir] == nil { order.append(dir) }
            groups[dir, default: []].append(track)
        }
        let built = order.map { dir in
            let songs = groups[dir] ?? []
            let name = songs.first?.albumName ?? URL(fileURLWithPath: dir).lastPathComponent
            return AlbumGroup(name: name, dir: dir, songs: songs)
        }
        cachedAlbums = built
        return built
    }

    /// Solo Mode (S key in Cella): queue isolated to the current track only.
    /// At track end playback stops and the queue clears. Second S restores.
    var soloMode: Bool = false
    private var preSoloTracks: [TrackAsset]?
    private var preSoloIndex: Int = 0

    /// Isolate the current track (enter solo) or restore the stashed queue (exit solo).
    func toggleSolo() {
        guard playerState == .playing || playerState == .paused else { return }
        guard var queue = mixQueue, !queue.isEmpty, let current = queue.currentTrack else { return }
        if !soloMode {
            preSoloTracks = queue.tracks
            preSoloIndex = queue.currentIndex
            queue.tracks = [current]
            queue.currentIndex = 0
            mixQueue = queue
            soloMode = true
            // Play to the true end — no early crossfade trigger.
            audioEngine.playThroughToEnd()
            log("Solo on: \(current.fileName)")
        } else {
            if let saved = preSoloTracks, !saved.isEmpty {
                let url = current.url
                queue.tracks = saved
                queue.currentIndex = saved.firstIndex(where: { $0.url == url }) ?? min(preSoloIndex, saved.count - 1)
                mixQueue = queue
            }
            preSoloTracks = nil
            soloMode = false
            if playerState == .playing {
                audioEngine.resumeAutoCrossfade()
            } else {
                audioEngine.cancelSoloPlayThrough()
            }
            log("Solo off — queue restored")
        }
    }

    /// True when queue filtered to single artist (Cluster Artist play).
    var isArtistMode: Bool { activeArtistFilter != nil }

    /// Flat artist songs in pack order (queue already filtered, same order).
    var artistSongs: [TrackAsset] { mixQueue?.tracks ?? [] }

    /// Exit artist mode: re-import full pack. Auto-called on full pack play,
    /// manual via clear chip in Cella (both, per user choice).
    /// Library-wide (.cluster) mode just clears flag — queue stays, pill returns to album.
    func clearArtistFilter() {
        guard let url = activeArtistPackURL ?? playlistFolderURL else {
            activeArtistFilter = nil
            activeArtistPackURL = nil
            return
        }
        if url.pathExtension.lowercased() == "cluster" {
            activeArtistFilter = nil
            activeArtistPackURL = nil
            syncAlbumPillState()
            return
        }
        let currentURL = mixQueue?.currentTrack?.url
        let startFile = currentURL?.lastPathComponent
        importViaOpenMix(url: url, startFileName: startFile, blend: false, artistFilter: nil)
    }

    /// Library-wide artist play: all songs by artist across all packs, pack order.
    /// Builds TrackAssets with per-file pack context (cue → lrc → filename), no filename collision.
    func playLibraryArtist(_ artist: LibraryArtist, libraryURL: URL) {
        audioEngine.stop()
        cacheTask?.cancel()
        importError = nil
        analysisProgress = 0
        activeArtistFilter = artist.name
        activeArtistPackURL = libraryURL
        playlistFolderURL = libraryURL
        albumPillSourceName = libraryURL.deletingPathExtension().lastPathComponent

        var tracks: [TrackAsset] = []
        for fileURL in artist.trackURLs {
            // Owning pack = nearest parent *.cella, fallback library root
            var packURL = fileURL.deletingLastPathComponent()
            while packURL.pathExtension.lowercased() != "cella" && packURL.path != libraryURL.path && packURL.path != "/" {
                packURL = packURL.deletingLastPathComponent()
            }
            if packURL.pathExtension.lowercased() != "cella" { packURL = libraryURL }
            var t = TrackAsset(url: fileURL)
            // Per-file cue lookup (album folder first, then pack root)
            let albumDir = fileURL.deletingLastPathComponent()
            var foundTitle: String?
            var foundPerformer: String?
            var foundAlbum: String?
            let fm = FileManager.default
            let albumContents = (try? fm.contentsOfDirectory(at: albumDir, includingPropertiesForKeys: nil)) ?? []
            if let cueURL = albumContents.first(where: { $0.pathExtension.lowercased() == "cue" }),
               let sheet = CueParser.load(from: cueURL) {
                if let c = sheet.tracks.first(where: { $0.fileName.lowercased() == fileURL.lastPathComponent.lowercased() }) {
                    if !c.title.isEmpty { foundTitle = c.title }
                    if !c.performer.isEmpty { foundPerformer = c.performer }
                }
                if !sheet.title.isEmpty { foundAlbum = sheet.title }
            }
            if (foundTitle == nil || foundPerformer == nil),
               let packContents = try? fm.contentsOfDirectory(at: packURL, includingPropertiesForKeys: nil),
               let rootCueURL = packContents.first(where: { $0.pathExtension.lowercased() == "cue" }),
               let sheet = CueParser.load(from: rootCueURL),
               let c = sheet.tracks.first(where: { $0.fileName.lowercased() == fileURL.lastPathComponent.lowercased() }) {
                if foundTitle == nil && !c.title.isEmpty { foundTitle = c.title }
                if foundPerformer == nil && !c.performer.isEmpty { foundPerformer = c.performer }
            }
            if let t1 = foundTitle { t.title = t1 }
            if let p1 = foundPerformer { t.artist = p1 }
            if let a1 = foundAlbum { t.albumName = a1 }
            // LRC fallback
            let meta = LrcParser.metadata(for: fileURL, in: packURL)
            if (t.title == nil || t.title!.isEmpty) && !meta.title.isEmpty { t.title = meta.title }
            if (t.artist == nil || t.artist!.isEmpty) && !meta.artist.isEmpty { t.artist = meta.artist }
            if (t.albumName == nil || t.albumName!.isEmpty) && !meta.album.isEmpty { t.albumName = meta.album }
            if t.albumName == nil || t.albumName!.isEmpty {
                t.albumName = albumDir.lastPathComponent
            }
            // Cached library analysis — the crossfade arms off bar grid/analysis;
            // without it every handoff waits for the end of the track.
            if t.analysis == nil, let cached = AnalysisCache.load(for: fileURL) {
                t.analysis = cached
            }
            tracks.append(t)
        }
        guard !tracks.isEmpty else {
            importError = "No tracks found for artist \(artist.name)"
            return
        }
        // Validate playable
        tracks = tracks.filter { (try? AudioHelpers.readAudio(url: $0.url)) != nil }
        guard !tracks.isEmpty else {
            importError = "No playable tracks for \(artist.name)"
            return
        }
        totalTrackCount = tracks.count
        analyzedTrackCount = tracks.filter { $0.analysis != nil }.count
        mixQueue = MixQueue(tracks: tracks, transitions: Array(repeating: nil, count: max(0, tracks.count - 1)), currentIndex: 0)
        do {
            try loadTrackAndRestore(url: tracks[0].url,
                                    barTimestamps: tracks[0].analysis?.barTimestamps ?? [],
                                    analysis: tracks[0].analysis)
            audioEngine.play()
            playerState = .playing
            scheduleCrossfadeWarmup()
            startBackgroundQueueAnalysis()
            log("Playing artist \(artist.name): \(tracks.count) tracks")
        } catch {
            importError = "Failed to play \(artist.name): \(error.localizedDescription)"
        }
    }

    /// Library subset play: same as playLibraryArtist but with explicit URLs
    /// (pack/album/song level from timeline). Preserves pack order of input.
    func playLibraryTrackURLs(_ name: String, urls: [URL], libraryURL: URL, startURL: URL? = nil) {
        guard !urls.isEmpty else { return }
        // Reuse per-file enrichment by faking an Artist
        let fake = Artist(name: name, key: ArtistMatcher.normKey(name), trackCount: urls.count, packCount: 0, albumCount: 0, trackURLs: urls, files: urls.map { $0.lastPathComponent }, coverURL: nil)
        // Temporarily swap to play subset starting at startURL
        let savedFirst = fake.trackURLs
        playLibraryArtist(fake, libraryURL: libraryURL)
        if let s = startURL,
           let idx = mixQueue?.tracks.firstIndex(where: { $0.url == s }) {
            mixQueue?.currentIndex = idx
            if let track = mixQueue?.currentTrack {
                try? loadTrackAndRestore(url: track.url,
                                         barTimestamps: track.analysis?.barTimestamps ?? [],
                                         analysis: track.analysis)
                audioEngine.play()
                playerState = .playing
                scheduleCrossfadeWarmup()
                startBackgroundQueueAnalysis()
            }
        }
        _ = savedFirst
    }

    /// Crossfade from the current track straight to a chosen album song.
    func crossfadeToTrack(at index: Int) {
        guard let queue = mixQueue, index >= 0, index < queue.tracks.count else {
            print("[PlayerViewModel] crossfadeToTrack GUARD FAIL idx=\(index)")
            return
        }
        guard index != queue.currentIndex, let outgoing = queue.currentTrack else {
            print("[PlayerViewModel] crossfadeToTrack SAME/NO-TRACK idx=\(index) current=\(queue.currentIndex)")
            return
        }
        print("[PlayerViewModel] crossfadeToTrack → \(queue.tracks[index].fileName) (idx \(index), current \(queue.currentIndex))")

        let outgoingURL = outgoing.url
        let targetTrack = queue.tracks[index]
        // If the picked next song (even from another album) isn't analyzed,
        // analyze it so the transition can be beat/energy-matched.
        if targetTrack.analysis == nil { analyzeSongIfNeeded(url: targetTrack.url) }
        // Warm the incoming decode during the downbeat hold so lossless/long files
        // never stall the main thread right on the bar-aligned handoff.
        let warmParams = crossfader.computeCrossfadeParams(
            outgoing: outgoing,
            incoming: targetTrack,
            context: .manualSkip
        )
        audioEngine.prepareCrossfadeBuffer(
            incomingURL: targetTrack.url,
            params: warmParams,
            incomingAnalysis: targetTrack.analysis
        )
        // Beat-fit: hold the blend for the next outgoing downbeat so the
        // handoff always lands on a bar line.
        waitForDownbeatThen(outgoing: outgoing) { [weak self] in
            guard let self else { return }
            guard self.playerState == .playing,
                  var queue = self.mixQueue,
                  index >= 0, index < queue.tracks.count,
                  queue.currentTrack?.url == outgoingURL else { return }
            let outgoing = queue.currentTrack!
            let incoming = queue.tracks[index]
            guard index != queue.currentIndex else { return }
            self.playerState = .autoMix

            let params = self.crossfader.computeCrossfadeParams(
                outgoing: outgoing,
                incoming: incoming,
                context: .manualSkip
            )

            print("[PlayerViewModel] CROSSFADE-SRC=crossfadeToTrack style=\(params.style.rawValue) dur=\(String(format: "%.2f", params.duration))s entry=\(String(format: "%.2f", params.vocalConnectionPoint))s out=\(outgoing.fileName) in=\(incoming.fileName)")
            self.announceIntroSkip(params: params)
            self.beginCrossfadeLyrics(for: incoming, entryTime: params.vocalConnectionPoint)
            let started = self.audioEngine.crossfadeToNext(
                outgoingURL: outgoing.url,
                incomingURL: incoming.url,
                crossfader: self.crossfader,
                params: params,
                outgoingAnalysis: outgoing.analysis,
                incomingAnalysis: incoming.analysis
            )
            guard started else {
                print("[PlayerViewModel] crossfadeToTrack ENGINE REFUSED (crossfade in progress?)")
                self.playerState = .playing
                return
            }

            queue.currentIndex = index
            self.mixQueue = queue

            self.pendingSwitchCompletion = { [weak self] in
                if self?.playerState == .autoMix {
                    self?.playerState = .playing
                    self?.loadLyrics(for: self?.mixQueue?.currentTrack?.url ?? incoming.url)
                    self?.scheduleCrossfadeWarmup()
                }
            }
        }
    }

    // MARK: - Album Pill

    /// Observation-based auto-sync: recomputes the pill whenever playback state
    /// or the current track changes, regardless of which view is mounted. This
    /// covers imports that set the track while the Cella tab isn't visible.
    private func registerAlbumPillObservation() {
        withObservationTracking(
            { _ = self.playerState; _ = self.mixQueue?.currentTrack?.url },
            onChange: { [weak self] in
                Task { @MainActor in
                    self?.handleAlbumPillDependencyChange()
                }
            }
        )
    }

    @MainActor
    private func handleAlbumPillDependencyChange() {
        print("[AlbumPill] observation fired: state=\(playerState) track=\(mixQueue?.currentTrack?.fileName ?? "nil") pending=\(albumPillDelayPending)")
        registerAlbumPillObservation()
        syncAlbumPillState()
    }

    func startAlbumPillObservation() {
        registerAlbumPillObservation()
    }

    /// Called when a track is chosen from the Config queue. Hides the album pill
    /// and schedules its reveal 1s later, so it slides in left-to-right once the
    /// user returns to the Cella tab.
    func requestAlbumPillDelayedReveal() {
        albumPillDelayTask?.cancel()
        albumPillDelayPending = true
        withAnimation(.smooth(duration: 0.5)) {
            albumPillVisible = false
        }
        albumPillDelayTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                albumPillDelayPending = false
                albumPillDelayTask = nil
                albumPillRevealTick += 1
                self.syncAlbumPillState()
            }
        }
    }

    /// Recomputes album pill visibility from current playback state.
    /// Hidden while crossfade or no track is loaded.
    func syncAlbumPillState() {
        // A config-queue delayed reveal is in flight — let its tick finish
        // instead of overriding it with an immediate recompute.
        guard albumPillDelayTask == nil else { return }
        guard playerState != .autoMix, let track = mixQueue?.currentTrack else {
            print("[AlbumPill] sync HIDE: state=\(playerState) track=\(mixQueue?.currentTrack?.fileName ?? "nil")")
            withAnimation(.smooth(duration: 0.5)) {
                albumPillVisible = false
            }
            return
        }
        albumPillTitle = track.albumName ?? track.url.deletingLastPathComponent().lastPathComponent
        albumPillCover = Self.albumPillCover(for: track.url.deletingLastPathComponent())
        albumPillHiRes = Self.isAllWavAlbum(for: track.url.deletingLastPathComponent())
        let albumDir = track.url.deletingLastPathComponent().path
        if albumPillAlbumDir != albumDir {
            // New album — reset Hi-So reveal so it waits its 5s again
            albumPillAlbumDir = albumDir
            albumPillHiSoVisible = false
            albumPillHiSoAlbumDir = nil
        }
        print("[AlbumPill] sync SHOW: title=\(albumPillTitle) hiRes=\(albumPillHiRes)")
        withAnimation(.smooth(duration: 0.5)) {
            albumPillVisible = true
        }
    }

    /// Whether every audio file in the album folder is WAV (Hi-Res badge).
    static func isAllWavAlbum(for albumDir: URL) -> Bool {
        let audioExtensions = Set(["mp3", "wav", "m4a", "flac", "aac", "caf", "ogg", "aif"])
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: albumDir, includingPropertiesForKeys: nil
        )) ?? []
        let audioFiles = contents.filter {
            audioExtensions.contains($0.pathExtension.lowercased())
        }
        guard !audioFiles.isEmpty else { return false }
        return audioFiles.allSatisfy { $0.pathExtension.lowercased() == "wav" }
    }

    /// Locates the album folder image (cover.jpg, folder.jpg, or first image).
    static func albumPillCover(for albumDir: URL) -> NSImage? {
        let names = ["cover", "folder", "front", "album", "art", "default", "small"]
        let exts = ["jpg", "jpeg", "png", "webp", "tiff", "bmp"]
        let capNames = names.map { $0.capitalized }

        var candidates: [URL] = []
        for n in names + capNames {
            for e in exts {
                candidates.append(albumDir.appendingPathComponent("\(n).\(e)"))
            }
        }
        for c in candidates where FileManager.default.fileExists(atPath: c.path) {
            if let img = NSImage(contentsOf: c) { return img }
        }

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: albumDir, includingPropertiesForKeys: nil
        ) else { return nil }
        let images = contents.filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        for f in images {
            if let img = NSImage(contentsOf: f) { return img }
        }
        return nil
    }

    // MARK: - Actions

    /// Unthrottled target volume accumulator so 120Hz trackpad deltas never read stale UI state.
    private var targetVolume: Float = 1.0
    private var preMuteVolume: Float = 0.8
    private var pendingScrollVolume: Float?
    private var lastScrollVolumeTime: CFAbsoluteTime = 0
    private var volumeScrollFlushTask: Task<Void, Never>?
    private var volumeSettleTask: Task<Void, Never>?
    private var volumeOverscrollReleaseTask: Task<Void, Never>?

    func setVolume(_ volume: Float) {
        let v = min(1, max(0, volume))
        targetVolume = v
        if v > 0.02 { preMuteVolume = v }
        currentVolume = v
        volumeOverscroll = 0
        volumeInteractionTick += 1
        audioEngine.glideVolume(to: v)
    }

    func setVolumeImmediate(_ volume: Float) {
        let v = min(1, max(0, volume))
        targetVolume = v
        if v > 0.02 { preMuteVolume = v }
        currentVolume = v
        volumeOverscroll = 0
        audioEngine.setVolumeImmediate(v)
    }

    /// Interactive rail drag: silky perceptual audio glide + elastic overscroll when
    /// pulling past 0% or 100%, without the old 2-second ramp lag.
    func setVolumeFromDrag(_ volume: Float, overscroll: CGFloat = 0) {
        let v = min(1, max(0, volume))
        targetVolume = v
        if v > 0.02 { preMuteVolume = v }
        volumeScrollFlushTask?.cancel()
        pendingScrollVolume = nil
        volumeSettleTask?.cancel()
        volumeOverscrollReleaseTask?.cancel()
        isVolumeActivelyAdjusting = true
        currentVolume = v
        volumeOverscroll = max(-1, min(1, overscroll))
        volumeInteractionTick += 1
        audioEngine.glideVolume(to: v)
    }

    func endVolumeDrag() {
        volumeOverscrollReleaseTask?.cancel()
        volumeSettleTask?.cancel()
        volumeOverscroll = 0
        isVolumeActivelyAdjusting = false
    }

    /// Quick mute ↔ restore previous volume (clicking the speaker glyph on the rail).
    func toggleMuteVolume() {
        volumeScrollFlushTask?.cancel()
        pendingScrollVolume = nil
        volumeOverscroll = 0
        if targetVolume > 0.01 {
            preMuteVolume = targetVolume
            targetVolume = 0
            currentVolume = 0
            audioEngine.smoothVolume(to: 0, duration: 0.18)
        } else {
            let restored = max(0.25, preMuteVolume)
            targetVolume = restored
            currentVolume = restored
            audioEngine.smoothVolume(to: restored, duration: 0.22)
        }
        volumeInteractionTick += 1
        scheduleVolumeActiveSettle()
    }

    // MARK: - LRC Editor Auto Fade

    private var editorFadeGen = 0

    /// Set when entering the LRC Editor mid-blend: the fade starts once the
    /// handoff lands (.playing). Cleared on leaving the tab.
    var editorFadePending = false

    /// Fade the engine out, then pause. currentVolume (user level) untouched.
    func fadeOutForEditor(duration: TimeInterval = 1.0) {
        guard playerState == .playing else { return }
        editorFadeGen += 1
        let gen = editorFadeGen
        audioEngine.smoothVolume(to: 0, duration: duration)
        log("Fading out for LRC editor")
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, gen == self.editorFadeGen, self.playerState == .playing else { return }
            self.playerState = .paused
            self.audioEngine.pause()
            self.syncPlaybackTime()
            self.updateNowPlayingInfo()
            self.log("Paused for LRC editor")
        }
    }

    /// Abort a pending fade and restore the user volume level.
    func cancelEditorFade() {
        editorFadeGen += 1
        audioEngine.setVolumeImmediate(currentVolume)
    }

    /// Resume after leaving the editor. Only resumes if still paused —
    /// a manual resume inside (remote/airpods) is left alone.
    func resumeFromEditor() {
        cancelEditorFade()
        guard playerState == .paused, let queue = mixQueue, !queue.isEmpty else { return }
        playerState = .playing
        audioEngine.play()
        syncPlaybackTime()
        updateNowPlayingInfo()
        log("Resumed from LRC editor")
    }

    /// Scroll-driven volume on Tab Cella: differentiates trackpad pixel deltas vs
    /// discrete mouse wheel notches, accumulates without stale-state loss, applies
    /// silky perceptual audio glide, and adds gentle rubber-band bounce at 0% / 100%.
    func adjustVolumeByScroll(deltaY: CGFloat, isPrecise: Bool) {
        let scale: Float = isPrecise ? 0.0022 : 0.045
        let delta = Float(deltaY) * scale
        let rawNext = targetVolume + delta
        let clamped = min(1, max(0, rawNext))
        targetVolume = clamped
        if clamped > 0.02 { preMuteVolume = clamped }

        audioEngine.glideVolume(to: clamped)

        // Elastic rubber-band tension when pushing past 100% or 0%.
        if rawNext > 1.0 {
            let excess = CGFloat(rawNext - 1.0)
            let combined = volumeOverscroll + excess * 2.4
            volumeOverscroll = CGFloat(tanh(Double(max(0, combined))))
            scheduleOverscrollRelease()
        } else if rawNext < 0.0 {
            let excess = CGFloat(-rawNext)
            let combined = (-volumeOverscroll) + excess * 2.4
            volumeOverscroll = -CGFloat(tanh(Double(max(0, combined))))
            scheduleOverscrollRelease()
        } else if abs(volumeOverscroll) > 0.001 {
            volumeOverscroll = 0
            volumeOverscrollReleaseTask?.cancel()
        }

        isVolumeActivelyAdjusting = true
        scheduleVolumeActiveSettle()

        // Coalesce SwiftUI state writes to 60Hz (~16ms) so scrolling stays silky on ProMotion/60Hz.
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastScrollVolumeTime >= 0.016 {
            lastScrollVolumeTime = now
            currentVolume = clamped
            volumeInteractionTick += 1
            pendingScrollVolume = nil
            volumeScrollFlushTask?.cancel()
        } else {
            pendingScrollVolume = clamped
            if volumeScrollFlushTask == nil {
                volumeScrollFlushTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 16_000_000)
                    guard let self else { return }
                    self.volumeScrollFlushTask = nil
                    guard let pending = self.pendingScrollVolume else { return }
                    self.pendingScrollVolume = nil
                    self.lastScrollVolumeTime = CFAbsoluteTimeGetCurrent()
                    self.currentVolume = pending
                    self.volumeInteractionTick += 1
                }
            }
        }
    }

    /// Releases rubber-band overscroll cleanly when scroll gesture or momentum ends.
    func endVolumeScroll() {
        volumeOverscrollReleaseTask?.cancel()
        volumeOverscrollReleaseTask = nil
        if abs(volumeOverscroll) > 0.001 {
            volumeOverscroll = 0
        }
        scheduleVolumeActiveSettle()
    }

    private func scheduleOverscrollRelease() {
        volumeOverscrollReleaseTask?.cancel()
        volumeOverscrollReleaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled, let self else { return }
            self.volumeOverscroll = 0
        }
    }

    private func scheduleVolumeActiveSettle() {
        volumeSettleTask?.cancel()
        volumeSettleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 240_000_000)
            guard !Task.isCancelled, let self else { return }
            self.isVolumeActivelyAdjusting = false
        }
    }

    func setVolumeForScroll(_ volume: Float) {
        let v = min(1, max(0, volume))
        targetVolume = v
        if v > 0.02 { preMuteVolume = v }
        audioEngine.glideVolume(to: v)
        currentVolume = v
        volumeInteractionTick += 1
    }

    func selectPreset(_ preset: OrquestaPreset) {
        currentPreset = preset
        audioEngine.applyProfileEQ(preset)
    }

    /// Re-applies the in-flight EQ without touching the selected preset —
    /// used while dragging a band on the Orquesta custom curve.
    func refreshProfileEQ() {
        audioEngine.applyProfileEQ(currentPreset)
    }

    var surroundMode: SurroundMode = .off

    func applySurround(_ mode: SurroundMode) {
        surroundMode = mode
        audioEngine.setSurroundMode(mode)
    }

    /// Solo a single EQ band (0–9). Pass nil to unsolo. Masking applies on the
    /// next profile application.
    func setSoloBand(_ index: Int?) {
        audioEngine.setSoloBand(index)
        audioEngine.applyProfileEQ(currentPreset)
    }

    private func restoreAudioSettings() {
        let storedPreset = OrquestaPreset.resolve(
            UserDefaults.standard.string(forKey: OrquestaPreset.storageKey)
        )
        currentPreset = storedPreset
        audioEngine.applyProfileEQ(storedPreset)
        if let raw = UserDefaults.standard.string(forKey: SurroundMode.storageKey),
           let stored = SurroundMode(rawValue: raw) {
            applySurround(stored)
        } else {
            audioEngine.setSurroundMode(.off)
        }
    }

    private func loadTrackAndRestore(url: URL, rate: Float = 1.0, barTimestamps: [Double] = [], analysis: TrackAnalysis? = nil) throws {
        try audioEngine.loadTrack(url: url, rate: rate, barTimestamps: barTimestamps, analysis: analysis)
        restoreAudioSettings()
        loadLyrics(for: url)
        scheduleCrossfadeWarmup()
    }

    /// Stages the upcoming track's decode + trim on a background thread ahead
    /// of the automatic transition, so the bar-boundary handoff never blocks
    /// main on a full file decode. Self-validating (queue position + URL
    /// re-checked at fire time); stale timers and slow decodes silently fall
    /// back to the synchronous path with zero behavior change.
    private var crossfadeWarmupTimer: Timer?

    private func scheduleCrossfadeWarmup() {
        crossfadeWarmupTimer?.invalidate()
        guard let queue = mixQueue, queue.count > 1,
              let current = queue.currentTrack, let next = nextUpTrack,
              next.url != current.url else { return }
        // If current or next track is missing valid analysis (e.g. user jumped ahead
        // in a large pack before background analysis reached it), reprioritize now.
        if current.analysis == nil || next.analysis == nil {
            startBackgroundQueueAnalysis()
        }
        // Compute the upcoming transition once, then re-arm the automatic
        // trigger with BOTH the real incoming landing point AND the outgoing
        // track's final lyric timestamp so AutoMix never cuts mid-vocal.
        let currentLyricBounds = lyricBounds(for: current.url)
        let nextLyricBounds = lyricBounds(for: next.url)
        let params = crossfader.computeCrossfadeParams(
            outgoing: current,
            incoming: next,
            incomingFirstLyric: nextLyricBounds.first
        )
        audioEngine.rescheduleForNextTrack(
            nextAnalysis: next.analysis,
            incomingEntryTime: params.vocalConnectionPoint,
            crossfadeDuration: params.duration,
            outgoingLastLyric: currentLyricBounds.last
        )
        // Fire early enough that even a long lossless decode usually lands
        // before the trigger; if trigger is already close, stage immediately.
        let triggerIn = audioEngine.crossfadeTriggerDelay
        if triggerIn <= 10.0 {
            audioEngine.prepareCrossfadeBuffer(
                incomingURL: next.url,
                params: params,
                incomingAnalysis: next.analysis
            )
            return
        }
        let delay = max(1.0, triggerIn - 10.0)
        let currentURL = current.url, nextURL = next.url
        crossfadeWarmupTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self,
                  self.mixQueue?.currentTrack?.url == currentURL,
                  let nxt = self.nextUpTrack, nxt.url == nextURL else { return }
            self.audioEngine.prepareCrossfadeBuffer(
                incomingURL: nxt.url,
                params: params,
                incomingAnalysis: nxt.analysis
            )
        }
    }

    // MARK: - Lyrics

    /// Re-reads the lyric file for the current track from disk. Called when
    /// returning to the Cella tab so freshly saved CLARC timings render
    /// immediately instead of the stale in-memory copy loaded before editing.
    func reloadCurrentLyrics() {
        guard let track = mixQueue?.currentTrack else { return }
        loadLyrics(for: track.url)
    }

    private func loadLyrics(for trackURL: URL) {
        // Resolution token: marks that lyrics were looked up for THIS track
        // (found or not). Views gate "no lyrics" states on it so a fresh
        // track never flashes the centered fallback before lookup lands.
        lyricsResolvedURL = trackURL
        cancelLegacyLrcUpgrade(clearStaged: true)
        guard let folder = playlistFolderURL else {
            currentLyrics = []
            currentLyricsIsClarc = false
            currentLyricsTrackURL = nil
            currentLyricsFileURL = nil
            nextLyrics = []
            return
        }

        let candidates = lyricCandidates(for: trackURL, folder: folder)

        var found = false
        for lyricURL in candidates where FileManager.default.fileExists(atPath: lyricURL.path) {
            currentLyrics = parseLyricFile(at: lyricURL)
            // Source format flag: the '...' gap behavior (recenter, header
            // hide, reveal pulse) is CLARC-only — .lrc renders dots plainly.
            currentLyricsIsClarc = lyricURL.pathExtension.lowercased() == "clarc"
            currentLyricsTrackURL = trackURL
            currentLyricsFileURL = lyricURL
            print("[PlayerViewModel] Loaded lyrics: \(currentLyrics.count) lines from \(lyricURL.lastPathComponent)")
            found = true
            break
        }
        if !found {
            currentLyrics = []
            currentLyricsIsClarc = false
            currentLyricsTrackURL = nil
            currentLyricsFileURL = nil
        } else if !currentLyricsIsClarc {
            scheduleLegacyLrcUpgradeIfNeeded()
        }
        if let nextTrack = mixQueue?.nextTrack {
            let nextCandidates = lyricCandidates(for: nextTrack.url, folder: folder)
            var nextFound = false
            for lyricURL in nextCandidates where FileManager.default.fileExists(atPath: lyricURL.path) {
                nextLyrics = parseLyricFile(at: lyricURL)
                nextFound = true
                break
            }
            if !nextFound { nextLyrics = [] }
        } else {
            nextLyrics = []
        }

    }

    // MARK: - Track Folder Helpers

    /// Owning .cella pack for a track (walks up to nearest *.cella). Falls back to folder.
    private func owningPack(for trackURL: URL, fallback: URL) -> URL {
        var dir = trackURL.deletingLastPathComponent()
        // Check track dir itself (flat pack root is .cella)
        if dir.pathExtension.lowercased() == "cella" { return dir }
        // Walk up max 4 levels (album → pack → library)
        for _ in 0..<4 {
            if dir.pathExtension.lowercased() == "cella" { return dir }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return fallback
    }

    func togglePlayPause() {
        switch playerState {
        case .playing:
            playerState = .paused
            audioEngine.pause()
            syncPlaybackTime()

        case .paused:
            guard let queue = mixQueue, !queue.isEmpty else { return }
            playerState = .playing
            // Self-heal: an editor fade may have left the master down.
            audioEngine.setVolumeImmediate(currentVolume)
            audioEngine.play()
            syncPlaybackTime()

        case .idle:
            guard let queue = mixQueue, !queue.isEmpty,
                  let track = queue.currentTrack else { return }
            playerState = .playing
            do {
                try loadTrackAndRestore(
                    url: track.url,
                    barTimestamps: track.analysis?.barTimestamps ?? [],
                    analysis: track.analysis
                )
            } catch {
                importError = "Failed to start playback: \(error.localizedDescription)"
            }

        default:
            break
        }

        updateNowPlayingInfo()
    }

    func skipForward() {

        // Solo Mode: skipping ends the solo now (stop + clear), never mixes.
        if soloMode {
            finishSolo(endReason: "skipped")
            updateNowPlayingInfo()
            return
        }

        guard let queue = mixQueue, !queue.isEmpty else { return }

        if let outgoingTrack = queue.currentTrack {
            // Warm the incoming decode during the downbeat hold (or lack of
            // one): giant files decode far too slowly to do at handoff.
            if let nextTrack = queue.nextTrack, nextTrack.url != outgoingTrack.url {
                let warmParams = self.crossfader.computeCrossfadeParams(
                    outgoing: outgoingTrack,
                    incoming: nextTrack,
                    context: .manualSkip
                )
                self.audioEngine.prepareCrossfadeBuffer(
                    incomingURL: nextTrack.url,
                    params: warmParams,
                    incomingAnalysis: nextTrack.analysis
                )
            }
            // Responsive beat-fit: hold briefly (1–2 beats, max ~1.5s) then fast-blend.
            waitForDownbeatThen(outgoing: outgoingTrack) { [weak self] in
                guard let self else { return }
                guard self.playerState == .playing,
                      self.mixQueue?.currentTrack?.url == outgoingTrack.url,
                      var queue = self.mixQueue, !queue.isEmpty,
                      let nextTrack = queue.nextTrack,
                      queue.currentTrack?.url == outgoingTrack.url else { return }
                self.playerState = .autoMix

                let params = self.crossfader.computeCrossfadeParams(
                    outgoing: outgoingTrack,
                    incoming: nextTrack,
                    context: .manualSkip
                )

                print("[PlayerViewModel] CROSSFADE-SRC=skipForward style=\(params.style.rawValue) dur=\(String(format: "%.2f", params.duration))s entry=\(String(format: "%.2f", params.vocalConnectionPoint))s out=\(outgoingTrack.fileName) in=\(nextTrack.fileName)")
                self.announceIntroSkip(params: params)
                self.beginCrossfadeLyrics(for: nextTrack, entryTime: params.vocalConnectionPoint)
                let started = self.audioEngine.crossfadeToNext(
                    outgoingURL: outgoingTrack.url,
                    incomingURL: nextTrack.url,
                    crossfader: self.crossfader,
                    params: params,
                    outgoingAnalysis: outgoingTrack.analysis,
                    incomingAnalysis: nextTrack.analysis
                )
                guard started else {
                    self.playerState = .playing
                    return
                }

                queue.advanceToNext()
                self.mixQueue = queue

                self.pendingSwitchCompletion = { [weak self] in
                    if self?.playerState == .autoMix {
                        self?.playerState = .playing
                        // Load lyrics AFTER transition completes
                        self?.loadLyrics(for: self?.mixQueue?.currentTrack?.url ?? nextTrack.url)
                        self?.scheduleCrossfadeWarmup()
                    }
                }
            }
        }

        updateNowPlayingInfo()
    }

    // MARK: - Beat-Fit Downbeat Wait

    /// Holds a manual blend until the outgoing track's next bar line.
    /// Auto (track-end) blends already fire on-grid, so they bypass this.
    private func waitForDownbeatThen(outgoing: TrackAsset, work: @escaping () -> Void) {
        pendingDownbeatTimer?.invalidate()
        pendingDownbeatTimer = nil
        let delay = nextDownbeatDelay(outgoing: outgoing)
        guard delay > 0.15 else {
            work()
            return
        }
        print("[PlayerViewModel] Manual blend holds \(String(format: "%.2f", delay))s for downbeat")
        pendingDownbeatTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.pendingDownbeatTimer = nil
            work()
        }
    }

    private func cancelPendingDownbeat() {
        pendingDownbeatTimer?.invalidate()
        pendingDownbeatTimer = nil
    }

    /// Seconds until a responsive rhythmic cue for manual skip:
    /// prefers the next bar if within `manualSkipMaxWaitSeconds` (1.5s),
    /// otherwise snaps to the next 1–2 beats so manual Next always feels crisp.
    private func nextDownbeatDelay(outgoing: TrackAsset) -> Double {
        guard let analysis = outgoing.analysis else { return 0 }
        let maxWait = AudioConfig.standard.manualSkipMaxWaitSeconds
        // Free-time / ambient tracks don't need a beat wait.
        guard analysis.beatConfidence >= AudioConfig.standard.minBeatConfidenceForSync else {
            return 0
        }
        let now = audioEngine.renderTime
        if let nextBar = analysis.barTimestamps.first(where: { $0 > now + 0.05 }) {
            let barDelay = nextBar - now
            if barDelay <= maxWait {
                return max(0, barDelay)
            }
        }
        // Bar is too far away — land on the next beat instead (typically 0.3–0.7s).
        if let nextBeat = analysis.beatTimestamps.first(where: { $0 > now + 0.05 }) {
            return min(maxWait, max(0, nextBeat - now))
        }
        return 0
    }

    func skipBackward() {

        guard var queue = mixQueue, !queue.isEmpty else { return }

        if audioEngine.currentTime > 3.0 {
            audioEngine.seek(to: 0)
        } else {
            queue.advanceToPrevious()
            mixQueue = queue

            do {
                guard let track = queue.currentTrack else { return }
                try loadTrackAndRestore(
                    url: track.url,
                    barTimestamps: track.analysis?.barTimestamps ?? [],
                    analysis: track.analysis
                )
                if playerState == .playing {
                    audioEngine.play()
                    if soloMode { audioEngine.playThroughToEnd() }
                }
            } catch {
                importError = "Failed to skip: \(error.localizedDescription)"
            }
        }

        updateNowPlayingInfo()
    }

    // MARK: - Import & Analysis

    /// Builds a TrackAsset, attaching title / artist / album name from per-album .cue sheets
    /// when the audio file has a matching entry. Falls back to .lrc metadata tags,
    /// then to filename parsing (cue → lrc → filename).
    private func makeTrackAsset(from url: URL, playlistFolder: URL? = nil) -> TrackAsset {
        var track = TrackAsset(url: url)

        // 1. Try per-album cue metadata
        let fileKey = url.lastPathComponent.lowercased()
        if let cueTrack = cueTracksByFile[fileKey] {
            if !cueTrack.title.isEmpty { track.title = cueTrack.title }
            if !cueTrack.performer.isEmpty { track.artist = cueTrack.performer }
        }
        let albumKey = url.deletingLastPathComponent().lastPathComponent.lowercased()
        let packKey = url.deletingLastPathComponent().path.lowercased()
        if let albumName = cueAlbumNames[albumKey] ?? cueAlbumNames[packKey], !albumName.isEmpty {
            track.albumName = albumName
        }

        // 2. Fall back to .lrc metadata for any still-empty fields
        if let folder = playlistFolder {
            let meta = LrcParser.metadata(for: url, in: folder)
            if !meta.isEmpty {
                if track.title == nil || track.title!.isEmpty { track.title = meta.title }
                if track.artist == nil || track.artist!.isEmpty { track.artist = meta.artist }
                if track.albumName == nil || track.albumName!.isEmpty { track.albumName = meta.album }
            }
        }

        // 3. Attach the cached library analysis if present. The engine's
        //    automatic transition arms itself off barTimestamps/analysis —
        //    without it the trigger is hard-pinned to the end of the track,
        //    no matter how good the energy seams are.
        if track.analysis == nil, let cached = AnalysisCache.load(for: url) {
            track.analysis = cached
        }

        return track
    }

    func importFolder(url: URL) {
        // Only accept .cella folders
        guard url.pathExtension.lowercased() == "cella" else {
            importError = "Not a .cella playlist. Rename folder with .cella extension."
            return
        }

        // Cancel any running background cache task
        cacheTask?.cancel()

        importError = nil
        analysisProgress = 0
        playlistFolderURL = url
        albumPillSourceName = url.deletingPathExtension().lastPathComponent
        soloMode = false
        preSoloTracks = nil
        // Fresh switch: tear down old pack visuals now; correct visuals
        // load with the first track below (loadTrackAndRestore → loadLyrics).

        print("[PlayerViewModel] importFolder called: \(url.path)")

        let audioExtensions = ["mp3", "wav", "m4a", "flac", "aac", "caf", "ogg", "aif"]

        // Move directory listing + validation off main thread.
        // Utility priority: analysis + ordering must never starve the UI
        // or audio threads while a big playlist churns in the background.
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let fileManager = FileManager.default
            let contents = (try? fileManager.contentsOfDirectory(
                at: url, includingPropertiesForKeys: nil
            )) ?? []

            // Collect audio files via per-album .cue sheets (cue → lrc → filename)
            var parsedCueTracks: [String: CueTrack] = [:]
            var parsedCueAlbumNames: [String: String] = [:]
            var parsedCueSheets: [String: CueSheet] = [:]
            var audioFiles: [URL] = []

            let sortedSubfolders = contents.filter { $0.hasDirectoryPath }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

            for subfolder in sortedSubfolders {
                let subContents = (try? fileManager.contentsOfDirectory(at: subfolder, includingPropertiesForKeys: nil)) ?? []
                let subAudioAll = subContents.filter { audioExtensions.contains($0.pathExtension.lowercased()) }
                guard !subAudioAll.isEmpty || subContents.contains(where: { $0.pathExtension.lowercased() == "cue" }) else { continue }
                if let cueURL = subContents.first(where: { $0.pathExtension.lowercased() == "cue" }),
                   let sheet = CueParser.load(from: cueURL) {
                    let keyFolder = subfolder.lastPathComponent.lowercased()
                    let keyPath = subfolder.path.lowercased()
                    parsedCueSheets[keyFolder] = sheet
                    parsedCueSheets[keyPath] = sheet
                    let albumName = sheet.title.isEmpty ? subfolder.lastPathComponent : sheet.title
                    parsedCueAlbumNames[keyFolder] = albumName
                    parsedCueAlbumNames[keyPath] = albumName
                    for track in sheet.tracks {
                        parsedCueTracks[track.fileName.lowercased()] = track
                    }
                    let ordered = sheet.trackOrder(for: subAudioAll)
                    audioFiles.append(contentsOf: ordered)
                } else {
                    let sortedAudio = subAudioAll.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
                    audioFiles.append(contentsOf: sortedAudio)
                }
            }

            // Root-level audio (flat packs like english.cella / nhactre.cella)
            let rootAudioAll = contents.filter { audioExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
            var parsedRootCue: CueSheet?
            if !rootAudioAll.isEmpty {
                if let rootCueURL = contents.first(where: { $0.pathExtension.lowercased() == "cue" }),
                   let sheet = CueParser.load(from: rootCueURL) {
                    parsedRootCue = sheet
                    let albumName = sheet.title.isEmpty ? url.lastPathComponent : sheet.title
                    parsedCueAlbumNames[url.path.lowercased()] = albumName
                    parsedCueAlbumNames[url.lastPathComponent.lowercased()] = albumName
                    for track in sheet.tracks {
                        parsedCueTracks[track.fileName.lowercased()] = track
                    }
                    audioFiles.append(contentsOf: sheet.trackOrder(for: rootAudioAll))
                } else {
                    audioFiles.append(contentsOf: rootAudioAll)
                }
            }

            var parsedAlbumCueArtists: [String: String] = [:]
            for (file, track) in parsedCueTracks {
                parsedAlbumCueArtists[file] = track.performer.lowercased()
                parsedAlbumCueArtists[file.lowercased()] = track.performer.lowercased()
            }
            print("[PlayerViewModel] Per-album cue tracks: \(parsedCueTracks.count), album names: \(parsedCueAlbumNames.count)")
            let parsedCue = parsedRootCue
            let orderedFiles = audioFiles

            print("[PlayerViewModel] Audio files found: \(orderedFiles.count)")

            guard !orderedFiles.isEmpty else {
                await MainActor.run {
                    self.importError = "No audio files found in folder"
                    print("[PlayerViewModel] ERROR: No audio files found")
                }
                return
            }

            // Validate off main thread — reads audio headers, not full files
            // Build TrackAsset using local cue maps (cue → lrc → filename) to avoid MainActor hop
            var validTracks: [TrackAsset] = []
            for rawURL in orderedFiles {
                var track = TrackAsset(url: rawURL)
                let fileKey = rawURL.lastPathComponent.lowercased()
                if let cueTrack = parsedCueTracks[fileKey] {
                    if !cueTrack.title.isEmpty { track.title = cueTrack.title }
                    if !cueTrack.performer.isEmpty { track.artist = cueTrack.performer }
                }
                let albumKey = rawURL.deletingLastPathComponent().lastPathComponent.lowercased()
                let packKey = rawURL.deletingLastPathComponent().path.lowercased()
                if let albumName = parsedCueAlbumNames[albumKey] ?? parsedCueAlbumNames[packKey], !albumName.isEmpty {
                    track.albumName = albumName
                }
                // LRC fallback
                let meta = LrcParser.metadata(for: rawURL, in: url)
                if !meta.isEmpty {
                    if track.title == nil || track.title!.isEmpty { track.title = meta.title }
                    if track.artist == nil || track.artist!.isEmpty { track.artist = meta.artist }
                    if track.albumName == nil || track.albumName!.isEmpty { track.albumName = meta.album }
                }
                do {
                    _ = try AudioHelpers.readAudio(url: track.url)
                    validTracks.append(track)
                } catch {
                    print("[PlayerViewModel] Skipping unplayable: \(track.fileName) — \(error.localizedDescription)")
                }
            }

            guard !validTracks.isEmpty else {
                await MainActor.run {
                    self.importError = "No playable audio files found"
                    print("[PlayerViewModel] ERROR: No playable files after validation")
                }
                return
            }

            let tracks = validTracks

            // Switch back to main actor for state updates and playback
            await MainActor.run {
                self.cueSheet = parsedCue
                self.cueTracksByFile = parsedCueTracks
                self.cueAlbumNames = parsedCueAlbumNames
                self.albumCueArtists = parsedAlbumCueArtists
                self.totalTrackCount = tracks.count
                self.analyzedTrackCount = 0

                print("[PlayerViewModel] Importing \(tracks.count) playable tracks from \(url.lastPathComponent)")

                let tempQueue = MixQueue(
                    tracks: tracks,
                    transitions: [nil] + Array(repeating: nil, count: max(0, tracks.count - 1))
                )
                self.mixQueue = tempQueue

                print("[PlayerViewModel] Queue created, loading first track: \(tracks[0].url.lastPathComponent)")

                do {
                    try self.loadTrackAndRestore(
                        url: tracks[0].url,
                        barTimestamps: tracks[0].analysis?.barTimestamps ?? [],
                        analysis: tracks[0].analysis
                    )
                    self.audioEngine.play()
                    self.playerState = .playing
                    print("[PlayerViewModel] Now playing: \(tracks[0].fileName)")
                } catch {
                    self.importError = "Failed to start playback: \(error.localizedDescription)"
                    self.playerState = .idle
                    print("[PlayerViewModel] ERROR loading track: \(error)")
                    return
                }
            } // MainActor.run

            Task { @MainActor [weak self] in
                guard let self else { return }
                // Prioritize: current track first, next track second, rest after
                var prioritized = tracks
                if let currentURL = self.mixQueue?.currentTrack?.url,
                   let currentIndex = prioritized.firstIndex(where: { $0.url == currentURL }) {
                    let current = prioritized.remove(at: currentIndex)
                    prioritized.insert(current, at: 0)

                    if let nextURL = self.mixQueue?.nextTrack?.url,
                       let nextIndex = prioritized.firstIndex(where: { $0.url == nextURL }) {
                        let next = prioritized.remove(at: nextIndex)
                        prioritized.insert(next, at: 1)
                    }
                }

                if prioritized.count >= 2 {
                    print("[PlayerViewModel] Analysis Task started — \(prioritized[0].fileName) first, then \(prioritized[1].fileName), then \(prioritized.count - 2) more...")
                } else {
                    print("[PlayerViewModel] Analysis Task started — \(prioritized[0].fileName) only")
                }
                do {
                    // Fewer concurrent analyses while playing: each track fans
                    // out into several full-file DSP streams, so 3-way here
                    // saturates cores/memory bandwidth and stutters playback.
                    // Paused/idle keeps the configured throughput.
                    let concurrency = min(
                        self.config.maxConcurrentAnalysis,
                        self.playerState == .playing ? 2 : 3
                    )
                    let analyzedTracks = try await self.trackAnalyzer.analyzeAll(
                        assets: prioritized,
                        maxConcurrent: concurrency
                    ) { [weak self] completed, total, analyzedAsset in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.analyzedTrackCount = completed
                            self.analysisProgress = Double(completed) / Double(total)

                            // Immediately attach analysis for the currently playing track or
                            // its immediate successor so Track 1 → Track 2 gets full AutoMix
                            // within ~1–2s without waiting for the entire pack to finish!
                            if let analysis = analyzedAsset.analysis, var q = self.mixQueue {
                                let isCurrent = q.currentTrack?.url == analyzedAsset.url
                                let isNext = q.nextTrack?.url == analyzedAsset.url
                                if isCurrent || isNext {
                                    if let idx = q.tracks.firstIndex(where: { $0.url == analyzedAsset.url }) {
                                        q.tracks[idx].analysis = analysis
                                        self.mixQueue = q
                                    }
                                    if isCurrent {
                                        self.audioEngine.refreshCurrentTrackAnalysis(analysis)
                                    }
                                    if self.playerState == .playing {
                                        self.scheduleCrossfadeWarmup()
                                    }
                                }
                            }
                        }
                    }

                    // Rebuild the mix queue with energy-matched ordering,
                    // anchored on the track that is playing right now.
                    let optimizedQueue = MixEngine.buildMixQueue(
                        tracks: analyzedTracks,
                        startingWith: self.mixQueue?.currentTrack?.url
                    )

                    // Anchor current track at index 0, reorder rest
                    if let currentTrackURL = self.mixQueue?.currentTrack?.url,
                       let currentIndex = optimizedQueue.tracks.firstIndex(where: { $0.url == currentTrackURL }) {
                        var newQueue = optimizedQueue
                        let currentTrack = newQueue.tracks.remove(at: currentIndex)
                        newQueue.tracks.insert(currentTrack, at: 0)
                        newQueue.currentIndex = 0
                        self.mixQueue = newQueue
                    } else {
                        self.mixQueue = optimizedQueue
                    }

                    self.analysisProgress = 1.0
                    self.analyzedTrackCount = self.totalTrackCount

                    // The library analysis ran AFTER the first track loaded —
                    // the queue was rebuilt, but the engine still holds an
                    // empty bar grid / no analysis for it. Refresh the current
                    // track's data inside the engine, then re-arm the automatic
                    // transition — it armed at load with a nil grid and would
                    // otherwise fire only at the very end of the track forever.
                    if let current = self.mixQueue?.currentTrack, let analysis = current.analysis {
                        self.audioEngine.refreshCurrentTrackAnalysis(analysis)
                    }
                    self.scheduleCrossfadeWarmup()

                    let analyzedCount = analyzedTracks.filter { $0.analysis != nil }.count
                    let currentAnalysis = self.mixQueue?.currentTrack?.analysis
                    print("[PlayerViewModel] Analysis done: \(analyzedCount)/\(analyzedTracks.count) tracks analyzed")
                    print("[PlayerViewModel] Current track analysis: \(currentAnalysis != nil ? "YES" : "NO"), bpm=\(String(describing: currentAnalysis?.bpm))")

                    // Restart animation loop with mood from analyzed track
                    if self.playerState == .playing {
                    }

                } catch {
                    self.importError = "Analysis failed: \(error.localizedDescription)"
                    print("[PlayerViewModel] Analysis FAILED: \(error)")
                }
                print("[PlayerViewModel] Analysis Task finished")
            }

        } // Task.detached
    }

    // MARK: - Blend

    /// Crossfades the still-playing source track straight into the requested
    /// target track (queued by `importViaOpenMix(blend: true)`).
    private func blendIntoRequested() {
        guard blendPending else { return }
        blendPending = false
        guard let source = blendSourceTrack,
              var queue = mixQueue,
              let incoming = queue.currentTrack else {
            // Nothing to blend from — hard-switch into the target.
            if let fallback = mixQueue?.currentTrack {
                try? loadTrackAndRestore(
                    url: fallback.url,
                    barTimestamps: fallback.analysis?.barTimestamps ?? [],
                    analysis: fallback.analysis
                )
                audioEngine.play()
            }
            playerState = .playing
            return
        }
        blendSourceTrack = nil
        let index = queue.currentIndex
        print("[PlayerViewModel] CROSSFADE-SRC=blendIntoRequested out=\(source.fileName) in=\(incoming.fileName) idx=\(index)")

        playerState = .autoMix
        let incomingLyricBounds = lyricBounds(for: incoming.url)
        let params = crossfader.computeCrossfadeParams(
            outgoing: source,
            incoming: incoming,
            incomingFirstLyric: incomingLyricBounds.first
        )
        beginCrossfadeLyrics(for: incoming, entryTime: params.vocalConnectionPoint)
        let started = audioEngine.crossfadeToNext(
            outgoingURL: source.url,
            incomingURL: incoming.url,
            crossfader: crossfader,
            params: params,
            outgoingAnalysis: source.analysis,
            incomingAnalysis: incoming.analysis
        )
        announceIntroSkip(params: params)
        guard started else {
            log("Blend refused by engine — hard switch to \(incoming.fileName)")
            try? loadTrackAndRestore(
                url: incoming.url,
                barTimestamps: incoming.analysis?.barTimestamps ?? [],
                analysis: incoming.analysis
            )
            audioEngine.play()
            playerState = .playing
            return
        }

        queue.currentIndex = index
        mixQueue = queue

        pendingSwitchCompletion = { [weak self] in
            guard let self else { return }
            if self.playerState == .autoMix {
                self.playerState = .playing
                self.log("Now playing: \(incoming.fileName)")
                self.loadLyrics(for: self.mixQueue?.currentTrack?.url ?? incoming.url)
                self.scheduleCrossfadeWarmup()
            }
        }

        updateNowPlayingInfo()
    }

    // MARK: - Track End Handling

    /// Shared solo finish: stop playback and clear the queue.
    private func finishSolo(endReason: String) {
        log("Solo \(endReason) — clearing queue")
        soloMode = false
        preSoloTracks = nil
        mixQueue = nil
        playerState = .idle
        audioEngine.stop()
        updateNowPlayingInfo()
    }

    private func handleTrackEnd() {
        // An auto blend is starting — drop any held manual blend so they
        // can't double-fire into the same handoff.
        cancelPendingDownbeat()

        // Solo Mode first: nothing may crossfade or blend out of a solo track.
        if soloMode {
            let soloName = mixQueue?.currentTrack?.fileName ?? "?"
            log("Track ended: \(soloName)")
            finishSolo(endReason: "ended: \(soloName)")
            return
        }

        // If a blend into an "OpenMix to" target is pending, the old track just
        // ended — crossfade into the requested track now.
        if blendPending {
            blendIntoRequested()
            return
        }

        guard var queue = mixQueue, !queue.isEmpty else {
            print("[PlayerViewModel] handleTrackEnd: no queue or empty")
            return
        }

        // Single-song playlist: play once, then stop. (nextTrack wraps to
        // itself, so without this the song would crossfade into itself forever.)
        if queue.count <= 1 {
            let onlyName = queue.currentTrack?.fileName ?? "?"
            log("Single track ended: \(onlyName) — stopping")
            playerState = .idle
            audioEngine.stop()
            updateNowPlayingInfo()
            return
        }

        let currentName = queue.currentTrack?.fileName ?? "?"
        log("Track ended: \(currentName)")
        print("[PlayerViewModel] CROSSFADE-SRC=handleTrackEnd blendPending=\(blendPending) track=\(currentName)")

        // Crossfade to next track automatically
        if let nextTrack = nextUpTrack,
           let outgoingTrack = queue.currentTrack {
            let nextName = nextTrack.fileName
            log("Crossfading to: \(nextName)")

            playerState = .autoMix

            let nextLyricBounds = lyricBounds(for: nextTrack.url)
            let params = crossfader.computeCrossfadeParams(
                outgoing: outgoingTrack,
                incoming: nextTrack,
                context: .automatic,
                incomingFirstLyric: nextLyricBounds.first
            )
            log("AutoMix [\(params.style.rawValue)] → \(nextName) (\(String(format: "%.1f", params.duration))s, \(params.styleReason))")

            beginCrossfadeLyrics(for: nextTrack, entryTime: params.vocalConnectionPoint)
            let started = audioEngine.crossfadeToNext(
                outgoingURL: outgoingTrack.url,
                incomingURL: nextTrack.url,
                crossfader: crossfader,
                params: params,
                outgoingAnalysis: outgoingTrack.analysis,
                incomingAnalysis: nextTrack.analysis
            )
            announceIntroSkip(params: params)
            guard started else {
                // Engine refused the blend — roll back so the VM never strands in .autoMix.
                playerState = .playing
                return
            }

            // Land on the track actually playing so Cella shows the right song.
            if preparedTransitionTrack != nil,
               let idx = queue.tracks.firstIndex(where: { $0.url == nextTrack.url }) {
                queue.currentIndex = idx
            } else if preparedTransitionTrack != nil,
                      queue.tracks.contains(where: { $0.url == nextTrack.url }) == false {
                // Prepared song isn't in `mixQueue.tracks`: it IS what's playing,
                // so make it current (insert as next) — don't advance to an
                // unrelated song. `mixQueue.tracks` order is otherwise untouched.
                let insertAt = min(queue.currentIndex + 1, queue.tracks.count)
                queue.tracks.insert(nextTrack, at: insertAt)
                queue.currentIndex = insertAt
            } else {
                queue.advanceToNext()
            }
            mixQueue = queue
            preparedTransitionTrack = nil

            pendingSwitchCompletion = { [weak self] in
                if self?.playerState == .autoMix {
                    self?.playerState = .playing
                    self?.log("Now playing: \(nextName)")
                    // Load lyrics AFTER transition completes (actual playing song).
                    self?.loadLyrics(for: nextTrack.url)
                    self?.scheduleCrossfadeWarmup()
                }
            }
        } else {
            // No more tracks — loop back to first
            print("[PlayerViewModel] End of queue — looping to first track")
            queue.currentIndex = 0
            mixQueue = queue

            if let firstTrack = queue.currentTrack {
                do {
                    try loadTrackAndRestore(
                        url: firstTrack.url,
                        barTimestamps: firstTrack.analysis?.barTimestamps ?? [],
                        analysis: firstTrack.analysis
                    )
                    playerState = .playing
                } catch {
                    importError = "Failed to loop: \(error.localizedDescription)"
                }
            }
        }

        updateNowPlayingInfo()
    }

    // MARK: - Now Playing / Control Center Integration

    private func setupRemoteCommandCenter() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.addTarget { [weak self] _ in
            if self?.playerState != .playing {
                self?.togglePlayPause()
            }
            return .success
        }

        commandCenter.pauseCommand.addTarget { [weak self] _ in
            if self?.playerState == .playing {
                self?.togglePlayPause()
            }
            return .success
        }

        commandCenter.nextTrackCommand.addTarget { [weak self] _ in
            self?.skipForward()
            return .success
        }

        commandCenter.previousTrackCommand.addTarget { [weak self] _ in
            self?.skipBackward()
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let queue = mixQueue, let track = queue.currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            return
        }

        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = track.fileName

        if let analysis = track.analysis {
            if let bpm = analysis.bpm {
                nowPlayingInfo[MPMediaItemPropertyBeatsPerMinute] = bpm
            }
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = analysis.duration
        }

        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = audioEngine.isPlaying ? 1.0 : 0.0
        nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = audioEngine.currentTime

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        MPNowPlayingInfoCenter.default().playbackState = (playerState == .playing) ? .playing : .paused
    }

    // MARK: - Import

    func importViaOpenMix(url: URL, startFileName: String? = nil, blend: Bool = false, artistFilter: String? = nil) {
        // Only accept .cella folders
        guard url.pathExtension.lowercased() == "cella" else {
            importError = "Not a .cella playlist. Rename folder with .cella extension."
            return
        }

        // Capture the source track for a smooth blend into the requested song.
        if blend, let source = mixQueue?.currentTrack {
            blendSourceTrack = source
            blendPending = true
        } else {
            blendSourceTrack = nil
            blendPending = false
        }

        // Stop any existing playback and clear old state
        if !blend {
            audioEngine.stop()
        }
        playlistFolderURL = url
        albumPillSourceName = url.deletingPathExtension().lastPathComponent
        if let f = artistFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty {
            activeArtistFilter = f
            activeArtistPackURL = url
        } else {
            activeArtistFilter = nil
            activeArtistPackURL = nil
        }
        soloMode = false
        preSoloTracks = nil
        importError = nil
        analysisProgress = 0
        requestedStartFileName = startFileName

        print("[PlayerViewModel] Import: \(url.path) blend=\(blend) blendPending=\(blendPending) artist=\(activeArtistFilter ?? "nil") thread=\(Thread.isMainThread ? "main" : "bg")")

        // Cancel previous background cache task
        cacheTask?.cancel()

        let audioExtensions = ["mp3", "wav", "m4a", "flac", "aac", "caf", "ogg", "aif"]
        let fileManager = FileManager.default
        let contents = (try? fileManager.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil
        )) ?? []

        // Collect audio files via per-album .cue sheets (cue → lrc → filename)
        cueTracksByFile = [:]
        cueAlbumNames = [:]
        albumCueArtists = [:]
        var audioFiles: [URL] = []
        var cueSheetsByAlbum: [String: CueSheet] = [:]

        let sortedSubfolders = contents.filter { $0.hasDirectoryPath }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }

        for subfolder in sortedSubfolders {
            let subContents = (try? fileManager.contentsOfDirectory(at: subfolder, includingPropertiesForKeys: nil)) ?? []
            let subAudioAll = subContents.filter { audioExtensions.contains($0.pathExtension.lowercased()) }
            guard !subAudioAll.isEmpty || subContents.contains(where: { $0.pathExtension.lowercased() == "cue" }) else { continue }
            if let cueURL = subContents.first(where: { $0.pathExtension.lowercased() == "cue" }),
               let sheet = CueParser.load(from: cueURL) {
                let keyFolder = subfolder.lastPathComponent.lowercased()
                let keyPath = subfolder.path.lowercased()
                cueSheetsByAlbum[keyFolder] = sheet
                cueSheetsByAlbum[keyPath] = sheet
                let albumName = sheet.title.isEmpty ? subfolder.lastPathComponent : sheet.title
                cueAlbumNames[keyFolder] = albumName
                cueAlbumNames[keyPath] = albumName
                cueAlbumNames[subfolder.path.lowercased()] = albumName
                for track in sheet.tracks {
                    cueTracksByFile[track.fileName.lowercased()] = track
                    albumCueArtists[track.fileName.lowercased()] = track.performer.lowercased()
                }
                let ordered = sheet.trackOrder(for: subAudioAll)
                audioFiles.append(contentsOf: ordered)
            } else {
                let sortedAudio = subAudioAll.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
                audioFiles.append(contentsOf: sortedAudio)
            }
        }

        let rootAudioAll = contents.filter { audioExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
        var rootCue: CueSheet?
        if !rootAudioAll.isEmpty {
            if let rootCueURL = contents.first(where: { $0.pathExtension.lowercased() == "cue" }),
               let sheet = CueParser.load(from: rootCueURL) {
                rootCue = sheet
                let albumName = sheet.title.isEmpty ? url.lastPathComponent : sheet.title
                cueAlbumNames[url.path.lowercased()] = albumName
                cueAlbumNames[url.lastPathComponent.lowercased()] = albumName
                for track in sheet.tracks {
                    cueTracksByFile[track.fileName.lowercased()] = track
                    albumCueArtists[track.fileName.lowercased()] = track.performer.lowercased()
                }
                audioFiles.append(contentsOf: sheet.trackOrder(for: rootAudioAll))
            } else {
                audioFiles.append(contentsOf: rootAudioAll)
            }
        }
        cueSheet = rootCue
        print("[PlayerViewModel] Per-album cue tracks: \(cueTracksByFile.count), album names: \(cueAlbumNames.count)")

        // Ordered files already reflect per-album cue ordering
        var orderedFiles = audioFiles

        // Artist filter via unified ArtistMatcher (single source).
        if let filter = artistFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !filter.isEmpty {
            let needle = ArtistMatcher.normKey(filter)
            let allTracks = orderedFiles.map { makeTrackAsset(from: $0, playlistFolder: url) }
            let matched = allTracks.filter { t in
                ArtistMatcher.matches(trackArtist: t.artist, file: t.url.lastPathComponent, needleKey: needle, displayArtist: t.displayArtist, rawArtist: t.artistName)
                || {
                    let fileKey = t.url.lastPathComponent.lowercased()
                    if let cue = cueTracksByFile[fileKey], !cue.performer.isEmpty {
                        return ArtistMatcher.splitNames(trackArtist: cue.performer, file: t.url.lastPathComponent).map { ArtistMatcher.normKey($0) }.contains(needle)
                    }
                    return false
                }()
            }
            if matched.isEmpty {
                importError = "No tracks found for artist \(filter)"
                print("[PlayerViewModel] Artist filter '\(filter)' needle='\(needle)' → 0/\(audioFiles.count) MISS")
                return
            }
            orderedFiles = matched.map { $0.url }
            print("[PlayerViewModel] Artist filter '\(filter)' needle='\(needle)' → \(orderedFiles.count)/\(audioFiles.count)")
        }

        guard orderedFiles.count >= 1 else {
            importError = "Need at least 1 audio file"
            return
        }

        totalTrackCount = orderedFiles.count
        analyzedTrackCount = 0

        let tracks = orderedFiles.map { makeTrackAsset(from: $0, playlistFolder: url) }
        var startIndex = 0
        if let requestedStartFileName {
            // Match by full filename (with extension) or by base name.
            let base = URL(fileURLWithPath: requestedStartFileName)
                .deletingPathExtension().lastPathComponent
            if let match = tracks.firstIndex(where: {
                $0.url.lastPathComponent == requestedStartFileName || $0.fileName == base
            }) {
                startIndex = match
            }
            print("[PlayerViewModel] startFileName='\(requestedStartFileName)' base='\(base)' → startIndex=\(startIndex) of \(tracks.count)")
        }
        requestedStartFileName = nil

        mixQueue = MixQueue(
            tracks: tracks,
            transitions: Array(repeating: nil, count: max(0, tracks.count - 1)),
            currentIndex: startIndex
        )

        // Play first track immediately
        if !blend {
            do {
                try loadTrackAndRestore(
                    url: tracks[startIndex].url,
                    barTimestamps: tracks[startIndex].analysis?.barTimestamps ?? [],
                    analysis: tracks[startIndex].analysis
                )
                audioEngine.play()
                playerState = .playing
                scheduleCrossfadeWarmup()
                print("[PlayerViewModel] Now playing: \(tracks[startIndex].fileName)")
            } catch {
                print("[PlayerViewModel] Failed to start playback: \(error)")
            }
        } else {
            print("[PlayerViewModel] Blend mode: keeping current track, target '\(tracks[startIndex].fileName)' (idx \(startIndex))")
            blendIntoRequested()
        }

        // Immediately analyze any missing or stale-schema tracks in priority order
        // (current track → next track → rest of queue), attaching each result live!
        startBackgroundQueueAnalysis()
    }

    /// Prioritizes analyzing any tracks in `mixQueue` whose `analysis == nil`
    /// (either uncached or invalidated by a newer TrackAnalysis schema version).
    /// Analyzes the currently playing track FIRST, the next track SECOND, then the
    /// rest of the queue in play order — attaching each result live and re-arming
    /// AutoMix immediately instead of waiting for the entire album to finish.
    private func startBackgroundQueueAnalysis() {
        guard let queue = mixQueue, !queue.tracks.isEmpty else {
            cacheTask?.cancel()
            activeAnalysisHeadURL = nil
            return
        }

        let total = queue.tracks.count
        let startIdx = queue.currentIndex

        // Scope analysis by pack type:
        //  • Cella Structured (.cue per-album): only the currently-playing album.
        //  • OpenCella (flat playlist): the entire playlist.
        let packType: CellaPackType = {
            guard let folder = playlistFolderURL else { return .openCella }
            return clusterLibrary?.packs.first(where: { $0.url == folder })?.type ?? .openCella
        }()
        let isStructured = packType == .structured
        let currentAlbumDir = queue.currentTrack?.url.deletingLastPathComponent()
        func inScope(_ track: TrackAsset) -> Bool {
            guard isStructured, let dir = currentAlbumDir else { return true }
            return track.url.deletingLastPathComponent() == dir
        }

        var orderedMissing: [URL] = []
        for offset in 0..<total {
            let idx = (startIdx + offset) % total
            let track = queue.tracks[idx]
            if track.analysis == nil && inScope(track) {
                orderedMissing.append(track.url)
            }
        }
        let scopeLabel = isStructured
            ? "current album\(currentAlbumDir.map { " (\($0.lastPathComponent))" } ?? "")"
            : "entire playlist"
        guard let firstMissing = orderedMissing.first else {
            activeAnalysisHeadURL = nil
            print("[PlayerViewModel] Queue analysis: all \(total) tracks in scope (\(scopeLabel)) already have valid v\(TrackAnalysis.currentSchemaVersion) analysis")
            return
        }

        // If the running task is already analyzing this exact top-priority track, keep it running.
        if let active = activeAnalysisHeadURL, active == firstMissing, cacheTask != nil {
            return
        }

        cacheTask?.cancel()
        activeAnalysisHeadURL = firstMissing
        print("[PlayerViewModel] Background analysis: \(orderedMissing.count)/\(total) tracks in scope (\(scopeLabel)) need v\(TrackAnalysis.currentSchemaVersion) analysis (current & next prioritized, pack=\(packType.label))")
        cacheTask = Task.detached(priority: .userInitiated) { [weak self] in
            let analyzer = TrackAnalyzer()
            var analyzedCount = 0

            for audioURL in orderedMissing {
                if Task.isCancelled { return }
                await MainActor.run { [weak self] in
                    self?.activeAnalysisHeadURL = audioURL
                }
                do {
                    let analysis = try await analyzer.analyze(url: audioURL)
                    analyzedCount += 1
                    print("[PlayerViewModel] Live analysis ready (\(analyzedCount)/\(orderedMissing.count)): \(audioURL.lastPathComponent) bpm=\(String(format: "%.1f", analysis.bpm ?? 0)) conf=\(String(format: "%.2f", analysis.beatConfidence)) bars=\(analysis.barTimestamps.count) leadSil=\(String(format: "%.1f", analysis.leadingSilence))s trail=\(String(format: "%.1f", analysis.trailingSilence))/\(String(format: "%.1f", analysis.duration))s")

                    await MainActor.run { [weak self] in
                        guard let self, var q = self.mixQueue else { return }
                        if let idx = q.tracks.firstIndex(where: { $0.url == audioURL }) {
                            q.tracks[idx].analysis = analysis
                            self.mixQueue = q
                            self.analyzedTrackCount = q.tracks.filter { $0.analysis != nil }.count
                            let isCurrent = q.currentTrack?.url == audioURL
                            let isNext = q.nextTrack?.url == audioURL
                            if isCurrent {
                                self.audioEngine.refreshCurrentTrackAnalysis(analysis)
                            }
                            if (isCurrent || isNext) && self.playerState == .playing {
                                self.scheduleCrossfadeWarmup()
                            }
                        }
                    }

                    // Throttle slightly after the critical first two tracks so CPU stays light.
                    if analyzedCount >= 2 {
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                } catch {
                    print("[PlayerViewModel] Analysis skip \(audioURL.lastPathComponent): \(error.localizedDescription)")
                }
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                // After the current album finishes analyzing, reload cache for
                // Cella players and re-arm transitions between songs in it.
                self.reloadAnalysisCacheAndRearm(scopeURLs: orderedMissing)
                self.activeAnalysisHeadURL = nil
                self.cacheTask = nil
            }
        }
    }

    /// Analyzes a single song if it has no cached analysis (e.g. a next song
    /// picked from another album), then reloads cache for Cella players and
    /// re-arms the crossfade. No-op when already analyzed. `mixQueue` order
    /// is untouched.
    func analyzeSongIfNeeded(url: URL) {
        if let q = mixQueue, let t = q.tracks.first(where: { $0.url == url }),
           let a = t.analysis, a.bpm != nil { return }   // already analyzed
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let analyzer = TrackAnalyzer()
            do {
                let analysis = try await analyzer.analyze(url: url)
                await MainActor.run { [weak self] in
                    guard let self, var q = self.mixQueue else { return }
                    if let idx = q.tracks.firstIndex(where: { $0.url == url }) {
                        q.tracks[idx].analysis = analysis
                        self.mixQueue = q
                        self.analyzedTrackCount = q.tracks.filter { $0.analysis != nil }.count
                    }
                    // Keep the armed "next" snapshot in sync so `nextUpTrack`
                    // reflects analysis for the Ready badge + re-arm.
                    if self.preparedTransitionTrack?.url == url {
                        self.preparedTransitionTrack?.analysis = analysis
                    }
                    if self.playerState == .playing { self.scheduleCrossfadeWarmup() }
                }
            } catch {
                print("[PlayerViewModel] analyzeSongIfNeeded failed \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    /// Re-reads generated `.cellax` cache for `scopeURLs`, refreshes in-memory
    /// analysis + Cella players, then re-arms the crossfade so transitions
    /// between songs in the now-analyzed album are prepared. `mixQueue` order
    /// is untouched.
    func reloadAnalysisCacheAndRearm(scopeURLs: [URL]) {
        guard var q = mixQueue else { return }
        var changed = false
        for url in scopeURLs {
            guard let idx = q.tracks.firstIndex(where: { $0.url == url }),
                  let cached = AnalysisCache.load(for: url) else { continue }
            q.tracks[idx].analysis = cached
            changed = true
        }
        if changed {
            mixQueue = q
            analyzedTrackCount = q.tracks.filter { $0.analysis != nil }.count
        }
        // Reload cache for Cella players.
        if let current = q.currentTrack, let cached = AnalysisCache.load(for: current.url) {
            audioEngine.refreshCurrentTrackAnalysis(cached)
        }
        // Prepare transition between songs in the now-analyzed album.
        if playerState == .playing { scheduleCrossfadeWarmup() }
    }

}