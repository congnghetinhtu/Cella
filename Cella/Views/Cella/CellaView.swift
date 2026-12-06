//
//  CellaView.swift
//  Cella
//
//  Main layout for the Cella tab — emotion screen + player indicator.
//

import SwiftUI
import UniformTypeIdentifiers

struct CellaView: View {
    var viewModel: PlayerViewModel
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 8)

            screenStage

            HStack(spacing: 14) {
                // Beatmatch Only pill — before the playing pill, shown when active.
                if viewModel.beatmatchOnly {
                    BeatmatchOnlyPill()
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                NowPlayingBar(viewModel: viewModel, selectedTab: .constant(.cella))
                AlbumPill(viewModel: viewModel)
                // Next Up appears when the Album pill is toggled open.
                if viewModel.albumPickerVisible {
                    NextUpPill(viewModel: viewModel)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.3), value: viewModel.albumPickerVisible)
            .animation(.smooth(duration: 0.3), value: viewModel.beatmatchOnly)

            // Fixed bottom slot beneath the playing bar so appearing/dismissing
            // the LRC → Clarc pill never shifts NowPlayingBar or the 21:9 screen.
            ZStack(alignment: .top) {
                if let pending = viewModel.pendingLrcConversion {
                    LrcToClarcConfirmPill(
                        pending: pending,
                        queueCount: viewModel.pendingLrcConversions.count,
                        onConfirm: {
                            withAnimation(.snappy) {
                                viewModel.confirmPendingLrcConversion()
                            }
                        },
                        onCancel: {
                            withAnimation(.snappy) {
                                viewModel.cancelPendingLrcConversion()
                            }
                        }
                    )
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .top).combined(with: .opacity).combined(with: .scale(scale: 0.94)),
                            removal: .opacity.combined(with: .scale(scale: 0.96))
                        )
                    )
                }
            }
            .frame(height: 54, alignment: .top)
            .animation(.spring(response: 0.36, dampingFraction: 0.82), value: viewModel.pendingLrcConversion?.id)
        }
        .onDrop(of: [.fileURL], isTargeted: .constant(false)) { providers in
            // Lyric files route to the same handler the app-wide drop zone
            // uses — this deeper target must not swallow them (returning
            // true consumes the drop).
            let group = DispatchGroup()
            var lrcs: [URL] = []
            for provider in providers {
                group.enter()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    defer { group.leave() }
                    guard let url = url as? URL else { return }
                    if PlayerViewModel.droppedLrcExtensions.contains(url.pathExtension.lowercased()) {
                        lrcs.append(url)
                    }
                }
            }
            group.notify(queue: .main) {
                if !lrcs.isEmpty {
                    viewModel.handleDroppedLrcs(lrcs)
                }
            }
            return true
        }
    }

    // MARK: - Screen stage

    private var screenStage: some View {
        GeometryReader { geo in
            // Center the screen vertically — GeometryReader pins content
            // top-leading, which left a dead gap above the pills.
            screenPage
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .padding(.horizontal, 80)
    }

    private var screenPage: some View {
        CellaScreenView(
            viewModel: viewModel
        )
        .overlay {
            ZStack(alignment: .trailing) {
                Color.clear
                    .allowsHitTesting(false)
                RightVolumeRail(viewModel: viewModel)
                    .padding(.trailing, 20)
            }
        }
    }

}

// MARK: - Beatmatch Only Pill

/// Shown before the playing pill when Beatmatch Only is active
/// (hold B 3s; tap B again to turn off). Only Beatmatch Blend transitions.
private struct BeatmatchOnlyPill: View {
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
            Text("Beatmatch Only")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .frame(height: 30)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(
            Capsule().fill(
                LinearGradient(
                    colors: [theme.dotActive, theme.haloSecondary],
                    startPoint: .leading, endPoint: .trailing
                )
            )
        )
        .aeroGloss(radius: 999, opacity: 0.12)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.3), lineWidth: 1))
        .shadow(color: theme.dotActive.opacity(0.5), radius: 6)
        .contentShape(Capsule())
    }
}

// MARK: - Next Up Pill

/// Shows which song will play next — a song armed onto the 21:9 stage wins,
/// otherwise the natural next in queue order. Never reorders the album.
private struct NextUpPill: View {
    var viewModel: PlayerViewModel
    @Environment(\.theme) private var theme

    private var next: TrackAsset? { viewModel.nextUpTrack }

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 5)
                    .fill(theme.dotInactiveDeep)
                Image(systemName: "arrow.right.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.dotActive)
            }
            .frame(width: 26, height: 26)

            VStack(alignment: .leading, spacing: 1) {
                Text("Next")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                Text(next?.trackTitle ?? "—")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 160, alignment: .leading)
                if let next, !next.displayArtist.isEmpty {
                    Text(next.displayArtist)
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(theme.dotActive.opacity(0.8))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 160, alignment: .leading)
                }
            }
            // Ready badge: only for the single upcoming song, once it's analyzed.
            if next?.analysis != nil { readyBadge }
        }
        .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
        .frame(height: 36)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Capsule().fill(.white.opacity(0.16)))
        .aeroGloss(radius: 999, opacity: 0.08)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1))
        .contentShape(Capsule())
    }

    /// "Ready" badge — upcoming song has cached analysis ready for transition matching.
    private var readyBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 7, weight: .bold))
            Text("Ready").font(.system(size: 8, weight: .bold, design: .monospaced))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Capsule().fill(theme.dotActive.opacity(0.85)))
    }
}

// MARK: - Right Volume Rail (mirrors the left status dots)

// Thin full-height level bar mirroring the left dots column (lyric pill 42
// + 3×15 dots + 3×12 gaps = 123pt). Crystal-clear transparent glass tube that
// organically blooms wider while scrolling/dragging, stretches elastically at
// 0% / 100%, shows live % + adaptive speaker icon, and glides out smoothly.
private let statusRailHeight: CGFloat = 123

private struct RightVolumeRail: View {
    var viewModel: PlayerViewModel
    @Environment(\.theme) private var theme
    @State private var visible = false
    @State private var isHovering = false
    @State private var isDragging = false
    @State private var hoveringSpeaker = false
    @State private var hideTask: Task<Void, Never>?

    private var volume: Float { viewModel.currentVolume }
    private var overscroll: CGFloat { viewModel.volumeOverscroll }
    private var isActivelyAdjusting: Bool { isDragging || viewModel.isVolumeActivelyAdjusting }
    private var isShown: Bool { visible || isHovering || isDragging }

    private var railWidth: CGFloat {
        isActivelyAdjusting ? 9 : (isHovering ? 7.5 : 6)
    }

    private var speakerSymbol: String {
        if volume < 0.01 { return "speaker.slash.fill" }
        if volume < 0.35 { return "speaker.wave.1.fill" }
        if volume < 0.72 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private func wakeRail(autoHideAfter seconds: Double = 1.6) {
        if !visible {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                visible = true
            }
        }
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !isDragging && !isHovering else { return }
                withAnimation(.easeOut(duration: 0.45)) {
                    visible = false
                }
            }
        }
    }

    var body: some View {
        let stretch = abs(overscroll)
        let scaleY = 1.0 + stretch * 0.055
        let scaleX = 1.0 - stretch * 0.055
        let anchor: UnitPoint = overscroll >= 0 ? .bottom : .top
        let fillHeight = max(0, statusRailHeight * CGFloat(volume))

        VStack(spacing: 8) {
            // Subtle numeric percentage readout — rides gently with upward elastic stretch.
            Text("\(Int((volume * 100).rounded()))")
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(volume < 0.01 ? theme.textSecondary : theme.textPrimary)
                .contentTransition(.numericText())
                .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                .opacity(isShown ? (isActivelyAdjusting || isHovering ? 0.92 : 0.65) : 0)
                .offset(y: overscroll > 0 ? -overscroll * 5.0 : 0)
                .animation(.interactiveSpring(response: 0.16, dampingFraction: 0.88), value: volume)
                .animation(.spring(response: 0.30, dampingFraction: 0.58), value: overscroll)

            // Crystal-clear transparent glass tube with liquid aurora column.
            ZStack(alignment: .bottom) {
                // Transparent Metro Glass backing (matching NowPlayingBar & AlbumPill).
                Capsule()
                    .fill(.white.opacity(isActivelyAdjusting ? 0.20 : 0.14))
                    .frame(width: railWidth, height: statusRailHeight)

                // Liquid aurora fill clipped strictly inside the glass capsule.
                ZStack(alignment: .top) {
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [theme.haloPrimary, theme.haloSecondary, theme.dotActive],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                    // Subtle bright meniscus highlight on the top surface of the liquid.
                    LinearGradient(
                        colors: [.white.opacity(volume > 0.02 ? 0.55 : 0), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 6)
                }
                .frame(width: railWidth, height: fillHeight)
                .frame(width: railWidth, height: statusRailHeight, alignment: .bottom)
                .clipShape(Capsule())

                // Subtle vertical glass sheen + transparent crisp rim.
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.white.opacity(0.28), .white.opacity(0.02)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: railWidth, height: statusRailHeight)
                    .allowsHitTesting(false)

                Capsule()
                    .strokeBorder(.white.opacity(isActivelyAdjusting ? 0.36 : 0.22), lineWidth: 1)
                    .frame(width: railWidth, height: statusRailHeight)
                    .allowsHitTesting(false)
            }
            .shadow(
                color: theme.dotActive.opacity(volume > 0.01 ? (isActivelyAdjusting ? 0.55 : 0.35) : 0),
                radius: isActivelyAdjusting ? 10 : 6
            )
            .shadow(color: .black.opacity(0.32), radius: 3, y: 1)
            .scaleEffect(x: scaleX, y: scaleY, anchor: anchor)
            .offset(y: -overscroll * 2.5)
            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: isActivelyAdjusting)
            .animation(.spring(response: 0.28, dampingFraction: 0.72), value: isHovering)
            .animation(.interactiveSpring(response: 0.13, dampingFraction: 0.86), value: volume)
            .animation(.spring(response: 0.30, dampingFraction: 0.58), value: overscroll)
            .frame(width: 28, height: statusRailHeight)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isDragging = true
                        hideTask?.cancel()
                        let raw = 1.0 - Double(value.location.y / statusRailHeight)
                        let clamped = Float(max(0.0, min(1.0, raw)))
                        let dragOverscroll: CGFloat
                        if raw > 1.0 {
                            dragOverscroll = CGFloat(tanh((raw - 1.0) * 2.5))
                        } else if raw < 0.0 {
                            dragOverscroll = -CGFloat(tanh((-raw) * 2.5))
                        } else {
                            dragOverscroll = 0
                        }
                        viewModel.setVolumeFromDrag(clamped, overscroll: dragOverscroll)
                    }
                    .onEnded { _ in
                        isDragging = false
                        viewModel.endVolumeDrag()
                        wakeRail(autoHideAfter: 1.4)
                    }
            )

            // Adaptive speaker glyph — tap to quick mute / restore.
            Button {
                viewModel.toggleMuteVolume()
                wakeRail(autoHideAfter: 1.6)
            } label: {
                Image(systemName: speakerSymbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(
                        volume < 0.01
                            ? theme.textSecondary
                            : (hoveringSpeaker ? .white : theme.textPrimary.opacity(0.9))
                    )
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 22, height: 18)
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .scaleEffect(hoveringSpeaker ? 1.12 : 1.0)
                    .animation(.snappy(duration: 0.16), value: hoveringSpeaker)
            }
            .buttonStyle(.plain)
            .disabled(!isShown)
            .offset(y: overscroll < 0 ? -overscroll * 5.0 : 0)
            .animation(.spring(response: 0.30, dampingFraction: 0.58), value: overscroll)
            .onHover { hoveringSpeaker = $0 }
            .help(volume < 0.01 ? "Unmute" : "Mute")
        }
        .frame(width: 30)
        .opacity(isShown ? 1 : 0)
        .offset(x: isShown ? 0 : 10)
        .scaleEffect(isShown ? 1.0 : 0.92, anchor: .trailing)
        .animation(
            isShown
                ? .spring(response: 0.34, dampingFraction: 0.82)
                : .easeOut(duration: 0.42),
            value: isShown
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovering = hovering
            if hovering {
                hideTask?.cancel()
                visible = true
            } else if visible && !isDragging {
                wakeRail(autoHideAfter: 1.0)
            }
        }
        .onChange(of: viewModel.volumeInteractionTick) {
            wakeRail(autoHideAfter: 1.6)
        }
        .onChange(of: volume) {
            wakeRail(autoHideAfter: 1.6)
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
        }
        .help("Volume \(Int((volume * 100).rounded()))% — drag, scroll on screen, or click speaker to mute")
    }
}

// MARK: - Left Status Dots (top→down: lyric tick, LRC light, +3 spare)

/// Dot 1 flashes once per lyric line. Dot 2 shows LRC status
/// (green = lyric file, yellow = loading, red = none).
/// Dots 3–5 reserved (quality) — dim for now.
private struct LeftStatusDots: View {
    var viewModel: PlayerViewModel
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lyricFlash = false
    @State private var flashGen = 0

    private var isMixing: Bool { viewModel.playerState == .autoMix }

    private enum LrcState {
        case none, loading, ok, missing
    }

    private var lyricIndex: Int {
        // Pin to -1 unless the loaded lyrics belong to the current track.
        // During autoMix the queue already points at the incoming song while
        // currentLyrics still holds the outgoing lines — indexing those
        // against the new clock flashes (and sticks) the tick on landing.
        guard let trackURL = viewModel.mixQueue?.currentTrack?.url,
              viewModel.currentLyricsTrackURL == trackURL else { return -1 }
        let lyrics = viewModel.currentLyrics
        guard !lyrics.isEmpty else { return -1 }
        for i in stride(from: lyrics.count - 1, through: 0, by: -1) {
            if viewModel.currentTime >= lyrics[i].time - 0.1 { return i }
        }
        return -1
    }

    /// True when the current line is real lyric text (not a "..." gap).
    private var currentLineIsReal: Bool {
        let lyrics = viewModel.currentLyrics
        guard lyricIndex >= 0, lyricIndex < lyrics.count else { return false }
        return !lyrics[lyricIndex].text.isLyricPlaceholder
    }

    private static let noLrcRed = Color(red: 1.0, green: 0.36, blue: 0.36)

    /// True when the current track has no lyric file at all
    /// (distinct from an instrumental "..." gap inside an existing file).
    private var trackHasNoLrc: Bool {
        guard let track = viewModel.mixQueue?.currentTrack else { return false }
        return !viewModel.hasLyric(for: track)
    }

    private var lrcState: LrcState {
        guard let track = viewModel.mixQueue?.currentTrack else { return .none }
        if viewModel.isTransitioning { return .loading }
        return viewModel.hasLyric(for: track) ? .ok : .missing
    }

    private var lrcColor: Color {
        switch lrcState {
        case .none: return theme.textSecondary.opacity(0.3)
        case .loading: return Color(red: 0.98, green: 0.80, blue: 0.08)
        case .ok: return Color(red: 0.29, green: 0.85, blue: 0.38)
        case .missing: return Color(red: 1.0, green: 0.36, blue: 0.36)
        }
    }

    private var lrcTip: String {
        switch lrcState {
        case .none: return "LRC: no track"
        case .loading: return "LRC: loading"
        case .ok: return "LRC: lyric file found"
        case .missing: return "LRC: no lyric file"
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            // Rows 1–2 merged — lyric tick pill.
            // Mixing: aurora multicolor drift loop until landing (snaps back).
            // Idle: flash on each line, half-glow baseline while real lyric active.
            if isMixing {
                TimelineView(.animation) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    let drift = reduceMotion ? 0 : sin(t * 2 * .pi * 0.5)
                    let stops = theme.trailPalette + [theme.trailPalette.first ?? theme.dotActive]
                    Capsule()
                        .fill(.clear)
                        .frame(width: 15, height: 42)
                        .overlay(
                            LinearGradient(colors: stops, startPoint: .top, endPoint: .bottom)
                                .frame(width: 15, height: 84)
                                .offset(y: drift * 21)
                                .mask(Capsule().frame(width: 15, height: 42))
                        )
                        .overlay(
                            Capsule()
                                .stroke(.white.opacity(0.35), lineWidth: 1)
                        )
                        .shadow(color: theme.dotActive.opacity(0.55 + 0.25 * drift), radius: 7)
                        .help("Mixing — aurora until landing")
                }
            } else {
                Capsule()
                    .fill(
                        lyricFlash ? theme.dotActive
                        : currentLineIsReal ? theme.dotActive.opacity(0.5)
                        : trackHasNoLrc ? Self.noLrcRed
                        : theme.textSecondary.opacity(0.3)
                    )
                    .frame(width: 15, height: 42)
                    .shadow(
                        color: lyricFlash ? theme.dotActive.opacity(0.8)
                        : trackHasNoLrc ? Self.noLrcRed.opacity(0.55)
                        : theme.dotActive.opacity(currentLineIsReal ? 0.4 : 0),
                        radius: lyricFlash ? 6 : (trackHasNoLrc ? 5 : 4)
                    )
                    .animation(.lyricsSpring, value: lyricFlash)
                    .animation(.smooth(duration: 0.4), value: currentLineIsReal)
                    .animation(.smooth(duration: 0.3), value: trackHasNoLrc)
                    .help(
                        trackHasNoLrc ? "No lyric file for this track"
                        : "Lyric tick — flashes each line, glows on lyric"
                    )
            }
            // Row 3 — LRC status light (moved down)
            Circle()
                .fill(lrcColor)
                .frame(width: 15, height: 15)
                .shadow(color: lrcColor.opacity(0.6), radius: 5)
                .animation(.smooth(duration: 0.3), value: viewModel.mixQueue?.currentTrack?.url)
                .help(lrcTip)
            // Rows 4–5 — spare (quality), dim placeholders
            ForEach(0..<2, id: \.self) { _ in
                Circle()
                    .fill(theme.textSecondary.opacity(0.22))
                    .frame(width: 15, height: 15)
            }
        }
        .onChange(of: lyricIndex) { _, new in
            // Never flash mid-mix (the aurora owns the pill), and never
            // leave a stale flash behind when the index parks at -1 on a
            // track hop — otherwise the tick sticks fully lit on the next song.
            guard !isMixing else {
                flashGen += 1
                if lyricFlash {
                    withAnimation(.lyricsSpring) { lyricFlash = false }
                }
                return
            }
            guard new >= 0 else {
                flashGen += 1
                if lyricFlash {
                    withAnimation(.lyricsSpring) { lyricFlash = false }
                }
                return
            }
            flashGen += 1
            let gen = flashGen
            // Hold + release follow the lyric scroll spring settle (~0.7s).
            withAnimation(.lyricsSpring) { lyricFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                if gen == flashGen {
                    withAnimation(.lyricsSpring) { lyricFlash = false }
                }
            }
        }
        .onChange(of: viewModel.mixQueue?.currentTrack?.url) { _, _ in
            // Track hop: drop any in-flight flash so the next song starts clean.
            flashGen += 1
            if lyricFlash {
                withAnimation(.lyricsSpring) { lyricFlash = false }
            }
        }
        .onChange(of: isMixing) { _, mixing in
            // Mix start: the aurora replaces the pill — clear the tick so it
            // can't carry a stale flash into the landing.
            if mixing {
                flashGen += 1
                if lyricFlash {
                    withAnimation(.lyricsSpring) { lyricFlash = false }
                }
            }
        }
    }
}

// MARK: - LRC → Clarc Confirmation Pill (transparent sibling of AlbumPill & NowPlayingBar)

/// Crystal-clear Metro Glass pill styled identically to `AlbumPill` & `NowPlayingBar`
/// (transparent `.white.opacity(0.16)` + `.aeroGloss` — no opaque blur). Shown below
/// `NowPlayingBar` immediately on a `.lrc` drop (lyrics stay hidden until confirmed),
/// or after 5 seconds when playing a song already backed by a legacy `.lrc` file.
struct LrcToClarcConfirmPill: View {
    let pending: PlayerViewModel.PendingLrcConversion
    var queueCount: Int = 1
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.theme) private var theme
    @State private var hoveringReturn = false
    @State private var hoveringCancel = false
    @State private var gradientAngle: Double = 0
    @State private var gradientTimer: Timer?

    var body: some View {
        HStack(spacing: 8) {
            // Left 26×26 icon tile — exact sibling of AlbumPill's cover tile.
            ZStack {
                RoundedRectangle(cornerRadius: 5)
                    .fill(theme.dotInactiveDeep)
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.dotActive.opacity(0.95))
            }
            .frame(width: 26, height: 26)

            // Compact stacked metadata — exact typography of AlbumPill.
            VStack(alignment: .leading, spacing: 1) {
                Text(pending.isUpgrade ? "Upgrade LRC → Clarc" : "Convert LRC → Clarc")
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)

                HStack(spacing: 5) {
                    Text(pending.sourceURL.lastPathComponent)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 175, alignment: .leading)

                    if queueCount > 1 {
                        Text("1/\(queueCount)")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.dotActive.opacity(0.85))
                    }
                }
            }

            // Luminous Clarc Return badge — mirrors AlbumPill's Hi-So & NowPlayingBar's Clarc Lyric badge.
            Button(action: onConfirm) {
                HStack(spacing: 4) {
                    Image(systemName: "return")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                    Text("Return")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.28), radius: 1, y: 0.5)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [theme.haloPrimary, theme.haloSecondary, theme.haloAccent],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .overlay(
                            Rectangle()
                                .fill(
                                    AngularGradient(
                                        colors: [
                                            .clear, .clear,
                                            .white.opacity(0.28),
                                            .clear, .clear,
                                            .white.opacity(0.18),
                                            .clear, .clear
                                        ],
                                        center: .center,
                                        angle: .degrees(gradientAngle)
                                    )
                                )
                                .blendMode(.overlay)
                        )
                        .overlay(
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [.white.opacity(0.32), .white.opacity(0.02)],
                                        startPoint: .top,
                                        endPoint: .center
                                    )
                                )
                                .allowsHitTesting(false)
                        )
                )
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(hoveringReturn ? 0.55 : 0.35), lineWidth: 1))
                .shadow(color: theme.haloPrimary.opacity(hoveringReturn ? 0.65 : 0.5), radius: hoveringReturn ? 8 : 6)
                .scaleEffect(hoveringReturn ? 1.03 : 1.0)
                .animation(.snappy(duration: 0.16), value: hoveringReturn)
            }
            .buttonStyle(.plain)
            .onHover { hoveringReturn = $0 }
            .help(pending.isUpgrade
                ? "Press Return (Enter) to upgrade this .lrc to Clarc"
                : "Press Return (Enter) to convert this .lrc to Clarc")

            // Subtle dismiss icon — exact sibling of AlbumPill's clear button.
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(hoveringCancel ? theme.textPrimary : theme.textSecondary)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringCancel = $0 }
            .help("Dismiss (Esc)")
        }
        .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
        .frame(height: 36)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Capsule().fill(.white.opacity(0.16)))
        .aeroGloss(radius: 999, opacity: 0.08)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1))
        .contentShape(Capsule())
        .onAppear {
            guard gradientTimer == nil else { return }
            gradientTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                withAnimation(.linear(duration: 0.05)) {
                    gradientAngle += 2.5
                }
            }
        }
        .onDisappear {
            gradientTimer?.invalidate()
            gradientTimer = nil
        }
    }
}
