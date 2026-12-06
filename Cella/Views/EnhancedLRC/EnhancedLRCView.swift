import SwiftUI
import AppKit
import AVFoundation
import Carbon.HIToolbox
import UniformTypeIdentifiers

struct EnhancedLRCView: View {
    @ObservedObject var viewModel: EnhancedLRCViewModel
    @Binding var pendingAudioURL: URL?
    @Binding var hasAudio: Bool
    /// Cella player — source of the currently playing / paused song.
    var cellaPlayer: PlayerViewModel?
    @Environment(\.theme) private var theme
    @State private var keyMonitor: Any?
    @State private var isLoading = false
    // First-visit format guide: auto-opens once per install (clarcGuideSeen);
    // clarcGuideUp gates the keyboard monitor while the overlay is up.
    @AppStorage("clarcGuideSeen") private var clarcGuideSeen = false
    @State private var clarcGuideUp = false
    @State private var showBulkPaste = false
    @State private var bulkText = ""
    @State private var showingMetaEditor = false
    @State private var lastListInteraction = Date.distantPast
    @State private var programmaticScroll = false
    @State private var scrollGen = 0
    @State private var autoGuideTask: Task<Void, Never>?
    @State private var editingLineID: UUID?

    private let sectionPadding = EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
    private let contentPadding: CGFloat = 12

    var body: some View {
        VStack(spacing: 8) {
            headerBar

            if let err = viewModel.loadError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.45))
                    Text(err)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.16)))
                .background(RoundedRectangle(cornerRadius: 10).fill(.ultraThinMaterial))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.red.opacity(0.35), lineWidth: 1))
            }

            if viewModel.currentTrackURL != nil {
                playbackControls
            }

            if !viewModel.metadata.isEmpty && viewModel.currentTrackURL != nil {
                metadataBar
                if showingMetaEditor {
                    ClarcMetaEditPanel(
                        baseName: viewModel.currentTrackURL.map { $0.deletingPathExtension().lastPathComponent } ?? "",
                        initialTitle: viewModel.metadata.title,
                        initialArtists: ArtistMatcher.splitRaw(viewModel.metadata.artist),
                        initialWriter: viewModel.metadata.author,
                        initialAlbum: viewModel.metadata.album,
                        initialDuration: viewModel.metadata.length,
                        onApply: { title, artists, writer, album, duration in
                            viewModel.applyMetadataAdjustment(
                                title: title, artists: artists,
                                writer: writer, album: album, duration: duration)
                            withAnimation(.snappy) { showingMetaEditor = false }
                        },
                        onCancel: { withAnimation(.snappy) { showingMetaEditor = false } })
                    .id(viewModel.currentTrackURL)
                }
            }

            if viewModel.isRecording && !viewModel.lines.isEmpty {
                recordingTeleprompter
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            if isLoading {
                loadingState
            } else if viewModel.lines.isEmpty && viewModel.currentTrackURL == nil {
                emptyState
            } else if viewModel.lines.isEmpty {
                noLyricsState
            } else {
                linesList
            }

            bottomBar
        }
        .animation(.snappy, value: viewModel.isRecording)
        .padding(.horizontal, CardStyle.horizontalPadding)
        .padding(.vertical, CardStyle.verticalPadding)
        .onAppear {
            installKeyMonitor()
            hasAudio = viewModel.currentTrackURL != nil
            maybeAutoShowClarcGuide()
        }
        .onDisappear {
            autoGuideTask?.cancel()
            autoGuideTask = nil
            editingLineID = nil
            removeKeyMonitor()
        }
        .onChange(of: pendingAudioURL?.path, initial: true) { _, newPath in
            guard let newPath, pendingAudioURL != nil else { return }
            let url = URL(fileURLWithPath: newPath)
            pendingAudioURL = nil
            Task {
                isLoading = true
                await viewModel.loadAudio(from: url)
                isLoading = false
            }
        }
        .onChange(of: viewModel.currentTrackURL) { _, url in
            hasAudio = url != nil
            showingMetaEditor = false
            editingLineID = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .clarcGuideRequest)) { note in
            clarcGuideUp = note.object as? Bool ?? false
        }
        .sheet(item: $viewModel.pendingConversion) { pending in
            ClarcConversionSheet(
                pending: pending,
                onConfirm: { title, artists, writer, album, duration in
                    viewModel.confirmClarcConversion(
                        title: title, artists: artists,
                        writer: writer, album: album, duration: duration)
                },
                onCancel: { viewModel.cancelClarcConversion() })
        }
    }

    // MARK: - Keyboard Monitor (exact Carbon keyCodes)

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak viewModel] event in
            guard let viewModel, viewModel.currentTrackURL != nil else { return event }
            if clarcGuideUp || showBulkPaste || showingMetaEditor || editingLineID != nil { return event }
            if viewModel.pendingConversion != nil || NSApp.modalWindow != nil || event.window?.isSheet == true { return event }
            if NSApp.keyWindow?.firstResponder is NSTextView { return event }
            if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
                return event
            }

            let code = Int(event.keyCode)

            // R — Toggle Recording (no key repeat)
            if code == kVK_ANSI_R {
                if !event.isARepeat {
                    viewModel.toggleRecording()
                }
                return nil
            }

            // Space — Play / Pause (no key repeat)
            if code == kVK_Space {
                if !event.isARepeat {
                    viewModel.togglePlayback()
                }
                return nil
            }

            // While recording: M / Return stamps, Backspace re-dos previous line, Up/Down nudges cursor
            if viewModel.isRecording {
                if code == kVK_ANSI_M || code == kVK_Return {
                    if !event.isARepeat {
                        viewModel.recordLine(eventTime: event.timestamp)
                    }
                    return nil
                }
                if code == kVK_Delete {
                    if !event.isARepeat {
                        viewModel.stepRecordingBack()
                    }
                    return nil
                }
                if code == kVK_UpArrow {
                    viewModel.moveRecordingCursor(delta: -1)
                    return nil
                }
                if code == kVK_DownArrow {
                    viewModel.moveRecordingCursor(delta: 1)
                    return nil
                }
            }

            // Left / Right arrows — quick ±2s seek for precision auditioning
            if code == kVK_LeftArrow {
                viewModel.seek(to: max(0, viewModel.liveAudibleTime() - 2.0))
                return nil
            }
            if code == kVK_RightArrow {
                viewModel.seek(to: min(viewModel.duration, viewModel.liveAudibleTime() + 2.0))
                return nil
            }

            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
    }

    // MARK: - Format Guide

    private func maybeAutoShowClarcGuide() {
        guard !clarcGuideSeen else { return }
        autoGuideTask?.cancel()
        autoGuideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, !clarcGuideSeen else { return }
            requestClarcGuide()
        }
    }

    private func requestClarcGuide() {
        clarcGuideSeen = true
        clarcGuideUp = true
        NotificationCenter.default.post(name: .clarcGuideRequest, object: true)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button {
                openFilePicker()
            } label: {
                Label("Open Audio", systemImage: "doc.badge.plus")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroButtonStyle(prominent: true))

            // Add the song currently playing / paused in the Cella tab.
            if currentCellaSongURL != nil {
                Button {
                    addCurrentCellaSong()
                } label: {
                    Label("Add Current Song", systemImage: "music.note")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(AeroButtonStyle(prominent: false))
                .help("Add the song currently playing or paused in the Cella tab")
            }

            if !viewModel.trackName.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    Text(viewModel.trackName)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if viewModel.currentTrackURL != nil && viewModel.loadError == nil {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(theme.dotActive)
                                .frame(width: 5, height: 5)
                            Text("Hardware-synced with Cella")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(theme.textSecondary.opacity(0.8))
                                .lineLimit(1)
                        }
                    }
                }
            }

            Spacer()

            if viewModel.isRecording {
                HStack(spacing: 5) {
                    RecordingPulseDot()
                    Text("REC  \(min(viewModel.recordingCursorIndex + 1, max(1, viewModel.lines.count)))/\(viewModel.lines.count)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color.red.opacity(0.12))
                .clipShape(Capsule())
            }

            Button {
                viewModel.toggleRecording()
            } label: {
                Label(
                    viewModel.isRecording ? "Stop (R)" : "Record (R)",
                    systemImage: viewModel.isRecording ? "stop.circle.fill" : "record.circle"
                )
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroRecordButtonStyle(recording: viewModel.isRecording))
            .disabled(viewModel.currentTrackURL == nil || viewModel.lines.isEmpty)
            .help("Press R to start/stop live tap-timing · M or Return stamps each line")

            Button {
                viewModel.saveLrc()
            } label: {
                HStack(spacing: 4) {
                    Label("Save", systemImage: "square.and.arrow.down")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if viewModel.hasUnsavedChanges {
                        Circle()
                            .fill(theme.dotActive)
                            .frame(width: 5, height: 5)
                    }
                }
            }
            .buttonStyle(AeroButtonStyle())
            .disabled(viewModel.currentTrackURL == nil)

            Button {
                _ = viewModel.exportLyrics()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroButtonStyle())
            .disabled(viewModel.currentTrackURL == nil)

            if viewModel.currentTrackURL != nil {
                Button {
                    showingMetaEditor = false
                    editingLineID = nil
                    viewModel.closeEditor()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Close editor")
            }
        }
        .padding(sectionPadding)
    }

    // MARK: - Playback & Sync Controls

    private var playbackControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    Button {
                        viewModel.seek(to: max(0, viewModel.liveAudibleTime() - 5))
                    } label: {
                        Image(systemName: "gobackward.5")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(theme.textPrimary)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Back 5s (← for -2s)")

                    Button {
                        viewModel.togglePlayback()
                    } label: {
                        Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(theme.textPrimary)
                            .frame(width: 34, height: 34)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Play / Pause (Space)")

                    Button {
                        viewModel.seek(to: min(viewModel.duration, viewModel.liveAudibleTime() + 5))
                    } label: {
                        Image(systemName: "goforward.5")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(theme.textPrimary)
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Forward 5s (→ for +2s)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Precision centisecond live clock (isolated observer — zero list re-renders!)
                ClarcPreciseClockText(clock: viewModel.clock)
                    .fixedSize()

                // Tap-reaction offset & batch shift tools
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Text("TAP OFFSET")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.textSecondary.opacity(0.75))
                        Button {
                            viewModel.recordingOffsetMs = max(-300, viewModel.recordingOffsetMs - 25)
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(theme.textPrimary)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(theme.textSecondary.opacity(0.14)))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        Button {
                            viewModel.recordingOffsetMs = 0
                        } label: {
                            Text(String(format: "%+.0fms", viewModel.recordingOffsetMs))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(abs(viewModel.recordingOffsetMs) > 0.5 ? theme.dotActive : theme.textSecondary)
                                .frame(minWidth: 46)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Click to reset tap offset to 0ms (negative stamps earlier to compensate finger lag)")
                        Button {
                            viewModel.recordingOffsetMs = min(300, viewModel.recordingOffsetMs + 25)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(theme.textPrimary)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(theme.textSecondary.opacity(0.14)))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(theme.textSecondary.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))

                    HStack(spacing: 4) {
                        Text("ALL")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.textSecondary.opacity(0.75))
                        Button {
                            viewModel.shiftAllTimestamps(by: -0.05)
                        } label: {
                            Text("-50ms")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.textPrimary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(theme.textSecondary.opacity(0.14)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Shift all timed lines 50ms earlier")

                        Button {
                            viewModel.shiftAllTimestamps(by: 0.05)
                        } label: {
                            Text("+50ms")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(theme.textPrimary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(theme.textSecondary.opacity(0.14)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Shift all timed lines 50ms later")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(theme.textSecondary.opacity(0.08)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 1))
                }
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }

            ClarcScrubBar(
                clock: viewModel.clock,
                duration: viewModel.duration,
                disabled: viewModel.currentTrackURL == nil,
                compact: false,
                onSeek: { viewModel.seek(to: $0) }
            )

            HStack(spacing: 6) {
                Text("Speed")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textSecondary)
                    .frame(width: 38, alignment: .trailing)

                ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5], id: \.self) { speed in
                    Button {
                        viewModel.setSpeed(speed)
                    } label: {
                        Text(speed == 1.0 ? "1x" : String(format: "%.2gx", speed))
                            .font(.system(size: 10, weight: viewModel.playbackSpeed == speed ? .semibold : .medium, design: .monospaced))
                            .foregroundStyle(viewModel.playbackSpeed == speed ? .white : theme.textSecondary)
                            .frame(minWidth: 32)
                            .padding(.vertical, 3)
                            .background(
                                viewModel.playbackSpeed == speed
                                    ? theme.dotActive.opacity(0.9)
                                    : theme.textSecondary.opacity(0.08)
                            )
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Text("Space: Play · R: Rec · M / ⏎: Stamp · ⌫: Redo")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(theme.textSecondary.opacity(0.65))
            }
        }
        .padding(CardStyle.padding)
        .aeroCard(radius: CardStyle.radius, wash: 0.08)
        .clipShape(RoundedRectangle(cornerRadius: CardStyle.radius))
        .overlay(
            RoundedRectangle(cornerRadius: CardStyle.radius)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        )
    }

    // MARK: - Live Recording Teleprompter

    private var recordingTeleprompter: some View {
        let cursor = viewModel.recordingCursorIndex
        let prevLine = (cursor > 0 && cursor - 1 < viewModel.lines.count) ? viewModel.lines[cursor - 1] : nil
        let curLine = (cursor >= 0 && cursor < viewModel.lines.count) ? viewModel.lines[cursor] : nil
        let nextLine = (cursor + 1 >= 0 && cursor + 1 < viewModel.lines.count) ? viewModel.lines[cursor + 1] : nil

        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                if let prev = prevLine {
                    HStack(spacing: 6) {
                        Text(prev.timestampString)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(theme.textSecondary.opacity(0.75))
                        Text(prev.text.isEmpty ? "—" : prev.text)
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textSecondary.opacity(0.75))
                            .lineLimit(1)
                    }
                }

                HStack(spacing: 8) {
                    Text("STAMP [M]")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.red.opacity(0.85)))

                    Text(curLine.map { $0.text.isEmpty ? "—" : $0.text } ?? "Done — press R to finish")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                }

                if let nxt = nextLine {
                    HStack(spacing: 6) {
                        Text("NEXT")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.textSecondary.opacity(0.55))
                        Text(nxt.text.isEmpty ? "—" : nxt.text)
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.textSecondary.opacity(0.65))
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Button {
                    viewModel.stepRecordingBack()
                } label: {
                    Label("Redo (⌫)", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(AeroButtonStyle())
                .disabled(cursor <= 0)

                Button {
                    viewModel.recordLine()
                } label: {
                    Label("Stamp (M)", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(AeroRecordButtonStyle(recording: true))
                .disabled(curLine == nil)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.08))
        .background(.ultraThinMaterial.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.red.opacity(0.28), lineWidth: 1)
        )
    }

    // MARK: - Metadata Bar

    private var metadataBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if !viewModel.metadata.title.isEmpty {
                        metaTag(icon: "music.note", label: viewModel.metadata.title)
                    }
                    if !viewModel.metadata.artist.isEmpty {
                        metaTag(icon: "person.fill", label: viewModel.metadata.artist)
                    }
                    if !viewModel.metadata.album.isEmpty {
                        metaTag(icon: "square.stack", label: viewModel.metadata.album)
                    }
                    if !viewModel.metadata.author.isEmpty {
                        metaTag(icon: "pencil", label: viewModel.metadata.author)
                    }
                    if !viewModel.metadata.length.isEmpty {
                        metaTag(icon: "clock", label: viewModel.metadata.length)
                    }
                }
                .padding(.leading, 14)
                .padding(.trailing, 4)
                .padding(.vertical, 8)
            }

            Button {
                withAnimation(.snappy) { showingMetaEditor.toggle() }
            } label: {
                Image(systemName: showingMetaEditor ? "xmark" : "slider.horizontal.3")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.dotActive)
                    .padding(8)
                    .background(Capsule().fill(.ultraThinMaterial))
                    .background(Capsule().fill(theme.screenBackground.opacity(0.85)))
                    .clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .padding(.trailing, 10)
            .help("Adjust metadata (title, artists, writer, album, duration)")
        }
        .background(theme.screenBackground.opacity(0.55))
        .background(.ultraThinMaterial)
        .aeroGloss(radius: 12, opacity: 0.10)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.white.opacity(0.13), lineWidth: 1)
        )
    }

    private func metaTag(icon: String, label: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(theme.dotActive)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textSecondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(theme.textSecondary.opacity(0.08))
        .background(Capsule().fill(.ultraThinMaterial.opacity(0.5)))
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }

    // MARK: - States

    private var loadingState: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .progressViewStyle(.circular)
                .tint(theme.dotActive)
            Text("Loading audio...")
                .font(.system(size: 13))
                .foregroundStyle(theme.textSecondary)
            Spacer()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Spacer()
            RoundedRectangle(cornerRadius: 12)
                .fill(
                    LinearGradient(
                        colors: [theme.haloPrimary, theme.haloSecondary],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 64, height: 64)
                .overlay(
                    Image(systemName: "doc.text")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                )
                .shadow(color: theme.haloPrimary.opacity(0.35), radius: 8, y: 2)
            Text("Clarc Editor")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(theme.textPrimary)
            Text("Open an audio file to time lyrics with sample-accurate Cella sync —\nor drop an .lrc anywhere to convert it into .clarc.")
                .font(.system(size: 13))
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
            Button {
                openFilePicker()
            } label: {
                Label("Open Audio", systemImage: "doc.badge.plus")
                    .font(.system(size: 14, weight: .medium))
            }
            .buttonStyle(AeroButtonStyle(prominent: true))
            Spacer()
        }
    }

    private var noLyricsState: some View {
        VStack(spacing: 16) {
            Spacer()
            RoundedRectangle(cornerRadius: 12)
                .fill(
                    LinearGradient(
                        colors: [theme.haloPrimary, theme.haloSecondary],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 64, height: 64)
                .overlay(
                    Image(systemName: "text.badge.plus")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                )
                .shadow(color: theme.haloPrimary.opacity(0.35), radius: 8, y: 2)
            Text("No Lyrics Found")
                .font(.system(size: 18, weight: .semibold, design: .rounded))
                .foregroundStyle(theme.textPrimary)
            Text("No .clarc/.lrc file found for this track.\nPaste lines or tap 'Add Line' below, then press R + M to time.")
                .font(.system(size: 13))
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
    }

    // MARK: - Lines List

    private func editRow(_ index: Int, _ line: EditableLrcLine) -> some View {
        LrcLineRow(
            line: line,
            index: index,
            isCurrent: !viewModel.isRecording && index == viewModel.currentLineIndex,
            isRecordingTarget: viewModel.isRecording && index == viewModel.recordingCursorIndex,
            vocalistNames: viewModel.vocalistNames,
            onPlayFromHere: {
                viewModel.playFromLine(at: index)
            },
            onStartRecordingHere: {
                viewModel.startRecording(from: index)
            },
            onNudge: { delta in
                viewModel.nudgeLineTime(at: index, delta: delta)
            },
            onVocalistTap: { artistNumber, command, shift in
                viewModel.setVocalist(
                    lineIndex: index,
                    artistNumber: artistNumber,
                    command: command,
                    shift: shift)
            },
            onHarmonyToggle: { isHarmony in
                viewModel.setHarmony(lineIndex: index, isHarmony: isHarmony)
            },
            onTimestampTap: {
                viewModel.setTimestampForLine(at: index)
            },
            onDuplicate: {
                viewModel.duplicateLine(at: index)
            },
            onDuoDrop: {
                viewModel.applyDuoMarker(at: index)
            },
            onTextChange: { text in
                viewModel.updateLineText(at: index, text: text)
            },
            onEditingChange: { active in
                if active {
                    editingLineID = line.id
                } else if editingLineID == line.id {
                    editingLineID = nil
                }
            },
            onFinishEditing: {
                viewModel.finishEditingLine(at: index)
            },
            onDelete: {
                if editingLineID == line.id { editingLineID = nil }
                viewModel.removeLine(at: index)
            }
        )
    }

    private var linesList: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(Array(viewModel.lines.enumerated()), id: \.element.id) { index, line in
                    editRow(index, line)
                        .id(line.id)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 0, leading: contentPadding, bottom: 0, trailing: contentPadding))
                }
                .onMove { source, destination in
                    viewModel.moveLine(from: source, to: destination)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(theme.screenBackground.opacity(0.45))
            )
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(.ultraThinMaterial)
            )
            .aeroGloss(radius: 14, opacity: 0.10)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(.white.opacity(0.13), lineWidth: 1)
            )
            .onChange(of: viewModel.isRecording) { _, recording in
                guard recording else { return }
                let cursor = viewModel.recordingCursorIndex
                guard cursor >= 0, cursor < viewModel.lines.count else { return }
                scrollProgrammatically(proxy: proxy, to: viewModel.lines[cursor].id, duration: 0.22)
            }
            .onChange(of: viewModel.recordingCursorIndex) { _, newCursor in
                guard viewModel.isRecording, newCursor >= 0, newCursor < viewModel.lines.count else { return }
                scrollProgrammatically(proxy: proxy, to: viewModel.lines[newCursor].id, duration: 0.22)
            }
            .onChange(of: viewModel.currentLineIndex) { _, newIndex in
                guard !viewModel.isRecording else { return }
                guard Date().timeIntervalSince(lastListInteraction) > 6 else { return }
                if newIndex >= 0, newIndex < viewModel.lines.count {
                    scrollProgrammatically(proxy: proxy, to: viewModel.lines[newIndex].id, duration: 0.25)
                }
            }
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y }) { _, _ in
                if !programmaticScroll {
                    lastListInteraction = Date()
                }
            }
        }
    }

    private func scrollProgrammatically(proxy: ScrollViewProxy, to id: UUID, duration: TimeInterval) {
        scrollGen &+= 1
        let gen = scrollGen
        programmaticScroll = true
        withAnimation(.easeInOut(duration: duration)) {
            proxy.scrollTo(id, anchor: .center)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.1) {
            if scrollGen == gen {
                programmaticScroll = false
            }
        }
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.addLine()
            } label: {
                Label("Add Line", systemImage: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroButtonStyle())

            Button {
                bulkText = ""
                showBulkPaste = true
            } label: {
                Label("Paste Lines", systemImage: "doc.on.clipboard")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroButtonStyle())
            .help("Paste many lines — each gets [00:00.00]")
            .sheet(isPresented: $showBulkPaste) {
                bulkPasteSheet
            }

            HStack(spacing: 4) {
                Image(systemName: "person.2.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text("DUO")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
            }
            .foregroundStyle(theme.dotActive)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(theme.dotActive.opacity(0.14)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1))
            .fixedSize(horizontal: true, vertical: false)
            .draggable(EnhancedLRCViewModel.duoDragPayload)
            .help("Drag onto a lyric line to split it into a [DUO] duo row")

            Button {
                viewModel.previewFromTop()
            } label: {
                Label("Preview", systemImage: "play.circle")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroButtonStyle(prominent: true))
            .disabled(viewModel.currentTrackURL == nil || viewModel.lines.isEmpty)
            .help("Play from top to verify live sync")

            Button {
                viewModel.sortLinesByTime()
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroButtonStyle())
            .disabled(viewModel.lines.count < 2)
            .help("Sort lyric rows by timestamp")

            Spacer()

            Text("\(viewModel.lineCount) lines")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            Button {
                viewModel.undo()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroButtonStyle())
            .disabled(!viewModel.canUndo)

            Button {
                requestClarcGuide()
            } label: {
                Label("How to Clarc?", systemImage: "questionmark.circle")
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(AeroButtonStyle())
        }
        .padding(sectionPadding)
        .background(theme.screenBackground.opacity(0.55))
        .background(.ultraThinMaterial)
        .aeroGloss(radius: 14, opacity: 0.12)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(.white.opacity(0.13), lineWidth: 1)
        )
    }

    // MARK: - Bulk Paste Sheet

    private var bulkLineCount: Int {
        bulkText.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .count
    }

    private var bulkPasteSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Paste Lyrics")
                        .font(.system(size: 16, weight: .bold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                    Text("One line per row · [mm:ss.xx] kept, plain lines get [00:00.00]")
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textSecondary)
                }
                Spacer()
                Button {
                    viewModel.togglePlayback()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 14))
                        ClarcCompactClockText(clock: viewModel.clock)
                    }
                    .foregroundStyle(theme.dotActive)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(theme.dotActive.opacity(0.12)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(viewModel.currentTrackURL == nil)
                .opacity(viewModel.currentTrackURL == nil ? 0.4 : 1.0)
            }
            ClarcScrubBar(
                clock: viewModel.clock,
                duration: viewModel.duration,
                disabled: viewModel.currentTrackURL == nil,
                compact: true,
                onSeek: { viewModel.seek(to: $0) }
            )
            TextEditor(text: $bulkText)
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(theme.textPrimary)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(theme.textSecondary.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.12), lineWidth: 1))
                .frame(minHeight: 260)
            HStack {
                Text("\(bulkLineCount) lines")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                Spacer()
                Button("Cancel") { showBulkPaste = false }
                    .buttonStyle(AeroButtonStyle())
                Button("Add \(bulkLineCount) lines") {
                    let texts = bulkText.components(separatedBy: .newlines)
                    viewModel.appendLines(texts)
                    bulkText = ""
                    showBulkPaste = false
                }
                .buttonStyle(AeroButtonStyle(prominent: true))
                .disabled(bulkLineCount == 0)
            }
        }
        .padding(20)
        .frame(width: 520, height: 440)
        .background(theme.screenBackground.opacity(0.85))
        .background(.ultraThinMaterial)
        .aeroGloss(radius: 18, opacity: 0.10)
    }

    // MARK: - Helpers

    /// Currently playing or paused song in the Cella tab, if any.
    private var currentCellaSongURL: URL? {
        guard let player = cellaPlayer, let track = player.mixQueue?.currentTrack else { return nil }
        // Only when actually playing or paused (not idle / not a fresh load).
        guard player.playerState == .playing || player.playerState == .paused || player.playerState == .autoMix else { return nil }
        return track.url
    }

    /// Loads the Cella tab's currently playing / paused song into the lyric studio.
    private func addCurrentCellaSong() {
        guard let url = currentCellaSongURL else { return }
        Task {
            await viewModel.loadAudio(from: url)
            hasAudio = viewModel.currentTrackURL != nil
        }
    }

    private func openFilePicker() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.mp3, .wav, .aiff]
            + ["flac", "m4a", "caf", "ogg", "aac", "lrc", "clarc"].compactMap { UTType(filenameExtension: $0) }
        panel.treatsFilePackagesAsDirectories = true
        if let libPath = UserDefaults.standard.string(forKey: "clusterLibraryPath"),
           FileManager.default.fileExists(atPath: libPath) {
            panel.directoryURL = URL(fileURLWithPath: libPath)
        }
        panel.prompt = "Open Audio File"
        panel.message = "Select an audio file (or .lrc/.clarc) to edit lyrics"

        guard panel.runModal() == .OK, let picked = panel.url else { return }
        let audioURL = resolveAudioURL(from: picked)
        if let audioURL {
            Task {
                isLoading = true
                await viewModel.loadAudio(from: audioURL)
                isLoading = false
            }
        } else {
            if picked.pathExtension.lowercased() == "clarc" {
                viewModel.adoptClarcFile(picked)
            } else if picked.pathExtension.lowercased() == "lrc" {
                viewModel.beginClarcConversion(from: picked)
            }
        }
    }

    private func resolveAudioURL(from url: URL) -> URL? {
        let ext = url.pathExtension.lowercased()
        guard ext == "lrc" || ext == "clarc" else { return url }
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let audioExts = ["mp3", "wav", "m4a", "flac", "aac", "caf", "ogg", "aif"]
        for searchDir in [dir, dir.deletingLastPathComponent()] {
            let contents = (try? FileManager.default.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: nil)) ?? []
            if let found = contents.first(where: {
                $0.deletingPathExtension().lastPathComponent == base
                    && audioExts.contains($0.pathExtension.lowercased())
            }) {
                return found
            }
        }
        return nil
    }
}

// MARK: - Isolated High-Frequency Clock Subviews (Zero Full-List Redraws)

private struct ClarcPreciseClockText: View {
    @ObservedObject var clock: ClarcPlaybackClock
    @Environment(\.theme) private var theme

    var body: some View {
        let totalCs = Int((max(0, clock.currentTime) * 100.0).rounded())
        let m = totalCs / 6000
        let s = (totalCs / 100) % 60
        let cs = totalCs % 100
        Text(String(format: "%02d:%02d.%02d", m, s, cs))
            .font(.system(size: 16, weight: .semibold, design: .monospaced))
            .foregroundStyle(theme.textPrimary)
            .monospacedDigit()
    }
}

private struct ClarcCompactClockText: View {
    @ObservedObject var clock: ClarcPlaybackClock

    var body: some View {
        let safe = max(0, clock.currentTime)
        Text(String(format: "%d:%02d", Int(safe) / 60, Int(safe) % 60))
            .font(.system(size: 11, design: .monospaced))
            .monospacedDigit()
    }
}

/// Scrub bar observing only `ClarcPlaybackClock`. Previews thumb locally while
/// dragging and commits a single clean `onSeek` on release (or click) so
/// `AVAudioPlayerNode` is never stopped/restarted 60×/sec during scrub.
private struct ClarcScrubBar: View {
    @ObservedObject var clock: ClarcPlaybackClock
    let duration: TimeInterval
    let disabled: Bool
    let compact: Bool
    let onSeek: (TimeInterval) -> Void

    @Environment(\.theme) private var theme
    @State private var dragPosition: TimeInterval?

    private var displayedTime: TimeInterval {
        min(dragPosition ?? clock.currentTime, max(duration, 1))
    }

    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            Text(formatClock(displayedTime))
                .font(.system(size: compact ? 10 : 11, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
                .monospacedDigit()
                .frame(width: compact ? 34 : 38, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { displayedTime },
                    set: { newVal in
                        dragPosition = newVal
                    }
                ),
                in: 0...max(duration, 1),
                onEditingChanged: { editing in
                    if !editing, let target = dragPosition {
                        dragPosition = nil
                        onSeek(target)
                    }
                }
            )
            .tint(theme.dotActive)
            .disabled(disabled)

            Text(formatClock(duration))
                .font(.system(size: compact ? 10 : 11, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
                .monospacedDigit()
                .frame(width: compact ? 34 : 38, alignment: .leading)
        }
    }

    private func formatClock(_ t: TimeInterval) -> String {
        let safe = max(0, t)
        return String(format: "%d:%02d", Int(safe) / 60, Int(safe) % 60)
    }
}

// MARK: - Recording Pulse Dot

private struct RecordingPulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Circle()
            .fill(Color.red)
            .frame(width: 6, height: 6)
            .overlay(
                Circle()
                    .fill(Color.red.opacity(0.55))
                    .frame(width: 6, height: 6)
                    .scaleEffect(pulsing ? 2.2 : 1.0)
                    .opacity(pulsing ? 0 : 0.75)
            )
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: 1.0).repeatForever(autoreverses: false)) {
                    pulsing = true
                }
            }
            .onDisappear {
                pulsing = false
            }
    }
}

// MARK: - Conversion Confirm Sheet

private struct ClarcArtistEntry: Identifiable {
    let id = UUID()
    var name: String
}

private struct ClarcConversionSheet: View {
    let pending: EnhancedLRCViewModel.PendingClarcConversion
    let onConfirm: (_ title: String, _ artists: [String], _ writer: String, _ album: String, _ duration: String) -> Void
    let onCancel: () -> Void

    @Environment(\.theme) private var theme
    @State private var title = ""
    @State private var artists: [ClarcArtistEntry] = []
    @State private var writer = ""
    @State private var album = ""
    @State private var duration = ""

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath.doc")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(theme.dotActive)
                    Text("Convert to Clarc")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                }
                Text("\(pending.sourceURL.lastPathComponent) → \(base + ".clarc")")
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            VStack(spacing: 10) {
                clarcField("TITLE", text: $title, placeholder: "Song title", theme: theme)
                HStack(spacing: 10) {
                    clarcField("WRITER", text: $writer, placeholder: "Songwriter", theme: theme)
                    clarcField("ALBUM", text: $album, placeholder: "Album", theme: theme)
                    clarcField("DURATION", text: $duration, placeholder: "mm:ss", theme: theme)
                }
                clarcArtistRows(artists: $artists, theme: theme)
            }
            .padding(.horizontal, 2)

            if !pending.hadMeta {
                Text("Source had no header tags — lines only.")
                    .font(.system(size: 10))
                    .foregroundStyle(theme.textSecondary)
            }

            HStack(spacing: 10) {
                Button {
                    onCancel()
                } label: {
                    Text("Cancel")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AeroButtonStyle())

                Button {
                    onConfirm(title, artists.map(\.name), writer, album, duration)
                } label: {
                    Label("Convert", systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(AeroButtonStyle(prominent: true))
            }
        }
        .padding(18)
        .frame(width: 480)
        .background(theme.screenBackground.opacity(0.92))
        .background(.ultraThinMaterial)
        .aeroGloss(radius: 18, opacity: 0.12)
        .onAppear {
            title = pending.title
            let sourceArtists = pending.artists.isEmpty ? [""] : pending.artists
            artists = sourceArtists.map { ClarcArtistEntry(name: $0) }
            writer = pending.writer
            album = pending.album
            duration = pending.duration
        }
        .onChange(of: pending.duration) { _, newVal in
            if duration.isEmpty && !newVal.isEmpty {
                duration = newVal
            }
        }
    }

    private var base: String {
        pending.sourceURL.deletingPathExtension().lastPathComponent
    }
}

// MARK: - Shared Field Builders

private func clarcField(
    _ label: String,
    text: Binding<String>,
    placeholder: String,
    theme: Theme
) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(label)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(theme.textSecondary.opacity(0.8))
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 13, design: .rounded))
            .foregroundStyle(theme.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(theme.textSecondary.opacity(0.08))
            .background(Capsule().fill(.ultraThinMaterial.opacity(0.5)))
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
    }
}

private func clarcArtistRows(artists: Binding<[ClarcArtistEntry]>, theme: Theme) -> some View {
    let positions = Dictionary(uniqueKeysWithValues: artists.wrappedValue.enumerated().map { ($1.id, $0 + 1) })
    let listContent = VStack(alignment: .leading, spacing: 6) {
        ForEach(artists) { $entry in
            let rowNumber = positions[entry.id] ?? 1
            HStack(spacing: 8) {
                Text("artist.\(rowNumber)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(theme.dotActive)
                    .frame(width: 56, alignment: .trailing)
                TextField("Artist \(rowNumber)", text: $entry.name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .rounded))
                    .foregroundStyle(theme.textPrimary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(theme.textSecondary.opacity(0.08))
                    .background(Capsule().fill(.ultraThinMaterial.opacity(0.5)))
                    .clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                Button {
                    let targetID = entry.id
                    if artists.wrappedValue.count <= 1 {
                        if !artists.wrappedValue.isEmpty {
                            artists.wrappedValue[0].name = ""
                        }
                        return
                    }
                    artists.wrappedValue.removeAll { $0.id == targetID }
                } label: {
                    Image(systemName: "minus.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help("Remove artist")
            }
        }
    }

    return VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
            Text("ARTISTS")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(theme.textSecondary.opacity(0.8))
            Text("(one per artist.N row)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(theme.textSecondary.opacity(0.5))
        }
        if artists.wrappedValue.count > 3 {
            ScrollView {
                listContent
            }
            .frame(maxHeight: 132)
        } else {
            listContent
        }
        Button {
            artists.wrappedValue.append(ClarcArtistEntry(name: ""))
        } label: {
            Label("Add artist", systemImage: "plus.circle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.dotActive)
        }
        .buttonStyle(.plain)
        .padding(.leading, 64)
    }
}

// MARK: - Metadata Adjustment Panel

private struct ClarcMetaEditPanel: View {
    let baseName: String
    let initialTitle: String
    let initialArtists: [String]
    let initialWriter: String
    let initialAlbum: String
    let initialDuration: String
    let onApply: (_ title: String, _ artists: [String], _ writer: String, _ album: String, _ duration: String) -> Void
    let onCancel: () -> Void

    @Environment(\.theme) private var theme
    @State private var title = ""
    @State private var artists: [ClarcArtistEntry] = []
    @State private var writer = ""
    @State private var album = ""
    @State private var duration = ""

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.dotActive)
                    Text("Adjust Metadata")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(theme.textPrimary)
                        .fixedSize()
                    Text("\(baseName).clarc")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(theme.textSecondary.opacity(0.7))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                clarcField("TITLE", text: $title, placeholder: "Song title", theme: theme)
                clarcArtistRows(artists: $artists, theme: theme)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 10) {
                clarcField("WRITER", text: $writer, placeholder: "Songwriter", theme: theme)
                clarcField("ALBUM", text: $album, placeholder: "Album name", theme: theme)
                clarcField("DURATION", text: $duration, placeholder: "mm:ss", theme: theme)
                HStack(spacing: 8) {
                    Button {
                        onCancel()
                    } label: {
                        Text("Cancel")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AeroButtonStyle())

                    Button {
                        onApply(title, artists.map(\.name), writer, album, duration)
                    } label: {
                        Label("Apply", systemImage: "checkmark")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AeroButtonStyle(prominent: true))
                }
                Text("Apply marks unsaved — Save writes the .clarc")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(theme.textSecondary.opacity(0.6))
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
            }
            .frame(width: 260)
        }
        .padding(14)
        .background(theme.screenBackground.opacity(0.55))
        .background(.ultraThinMaterial)
        .aeroGloss(radius: 12, opacity: 0.10)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.white.opacity(0.13), lineWidth: 1)
        )
        .onAppear {
            title = initialTitle
            let sourceArtists = initialArtists.isEmpty ? [""] : initialArtists
            artists = sourceArtists.map { ClarcArtistEntry(name: $0) }
            writer = initialWriter
            album = initialAlbum
            duration = initialDuration
        }
    }
}

// MARK: - Line Row

struct LrcLineRow: View {
    let line: EditableLrcLine
    let index: Int
    let isCurrent: Bool
    let isRecordingTarget: Bool
    let vocalistNames: [String]
    let onPlayFromHere: () -> Void
    let onStartRecordingHere: () -> Void
    let onNudge: (TimeInterval) -> Void
    let onVocalistTap: (Int, Bool, Bool) -> Void
    let onHarmonyToggle: (Bool) -> Void
    let onTimestampTap: () -> Void
    let onDuplicate: () -> Void
    let onDuoDrop: () -> Void
    let onTextChange: (String) -> Void
    let onEditingChange: (Bool) -> Void
    let onFinishEditing: () -> Void
    let onDelete: () -> Void

    @Environment(\.theme) private var theme
    @State private var editText: String = ""
    @State private var isEditing = false
    @State private var isHovering = false
    @State private var lastTapTime: CFTimeInterval = 0
    @State private var duoTargeted = false
    @State private var didCancelEdit = false
    @State private var hoveringCancelButton = false
    @FocusState private var fieldFocused: Bool

    private func beginEditing() {
        editText = line.rawEditText
        didCancelEdit = false
        hoveringCancelButton = false
        isEditing = true
        onEditingChange(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
            if isEditing {
                fieldFocused = true
            }
        }
    }

    private func commitEditing() {
        guard isEditing else { return }
        let trimmed = editText
        isEditing = false
        fieldFocused = false
        onEditingChange(false)
        if !didCancelEdit && trimmed != line.rawEditText {
            onTextChange(trimmed)
        } else {
            onFinishEditing()
        }
        didCancelEdit = false
    }

    private func cancelEditing() {
        didCancelEdit = true
        isEditing = false
        fieldFocused = false
        hoveringCancelButton = false
        onEditingChange(false)
        onFinishEditing()
    }

    private func handleRowTextClick() {
        let now = CACurrentMediaTime()
        let isSystemDouble = (NSApp.currentEvent?.clickCount ?? 1) >= 2
        if isSystemDouble || (now - lastTapTime) <= 0.42 {
            lastTapTime = 0
            beginEditing()
        } else {
            lastTapTime = now
        }
    }

    private var timestampForeground: Color {
        if isRecordingTarget || isCurrent { return .white }
        return theme.dotActive
    }

    private var timestampFill: Color {
        if isRecordingTarget { return Color.red.opacity(0.65) }
        if isCurrent { return theme.dotActive.opacity(0.38) }
        return theme.textSecondary.opacity(0.1)
    }

    private var timestampShadow: Color {
        if isRecordingTarget { return Color.red.opacity(0.45) }
        if isCurrent { return theme.dotActive.opacity(0.35) }
        return .clear
    }

    private var timestampLabel: some View {
        Text(line.timestampString)
            .font(.system(size: 12, weight: isCurrent || isRecordingTarget ? .semibold : .regular, design: .monospaced))
            .foregroundStyle(timestampForeground)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(timestampFill))
            .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1))
            .shadow(color: timestampShadow, radius: 4)
    }

    private var lineText: Text {
        if line.text.isEmpty {
            return Text("—").foregroundStyle(theme.textSecondary.opacity(0.5))
        }
        guard line.isDuo, !(line.duoLead.isEmpty && line.duoTail.isEmpty) else {
            return Text(line.text).foregroundStyle(theme.textPrimary)
        }
        var result = Text("")
        var hasLead = false
        if !line.duoLead.isEmpty {
            result = Text(line.duoLead).foregroundStyle(theme.textPrimary)
            hasLead = true
        }
        if !line.duoLead.isEmpty && !line.duoTail.isEmpty {
            result = result + Text("  ▸  ").foregroundStyle(theme.textSecondary.opacity(0.55))
        }
        if !line.duoTail.isEmpty {
            let tail = Text(line.duoTail).foregroundStyle(theme.textPrimary)
            result = hasLead ? result + tail : tail
        }
        return result
    }

    private var duoBadge: some View {
        Text("DUO")
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(theme.dotActive)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(Capsule().fill(theme.dotActive.opacity(0.14)))
            .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1))
            .help("DUO split — lead ▸ tail")
    }

    private func vocalistChip(_ artistNumber: Int, artistName: String) -> some View {
        let marked = line.vocalists.contains(artistNumber)
        return Text("v\(artistNumber)")
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(marked ? Color.white : theme.textSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(Capsule().fill(marked ? theme.dotActive : theme.textSecondary.opacity(0.08)))
            .overlay(Capsule().strokeBorder(.white.opacity(marked ? 0.3 : 0.14), lineWidth: 1))
            .contentShape(Rectangle())
            .onTapGesture { chipPlainTapped(artistNumber) }
            .simultaneousGesture(
                TapGesture().modifiers(.command).onEnded {
                    guard !(NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false) else { return }
                    onVocalistTap(artistNumber, true, false)
                }
            )
            .simultaneousGesture(
                TapGesture().modifiers(.shift).onEnded {
                    onVocalistTap(artistNumber, false, true)
                }
            )
            .help("\(artistName) [v\(artistNumber)] — click: single · ⌘click: multi · ⇧click: range")
    }

    private func chipPlainTapped(_ artistNumber: Int) {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.ModifierFlags()
        guard flags.intersection([.command, .shift]).isEmpty else { return }
        onVocalistTap(artistNumber, false, false)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("\(index + 1)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 24, alignment: .trailing)

            Button {
                onPlayFromHere()
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 8.5))
                    .foregroundStyle(theme.textSecondary.opacity(0.75))
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(theme.textSecondary.opacity(0.09)))
            }
            .buttonStyle(.plain)
            .help("Play audio from this timestamp")

            Button {
                onTimestampTap()
            } label: {
                timestampLabel
            }
            .buttonStyle(.plain)
            .help("Click to stamp current live audio time onto this line")

            if !line.isHarmony, vocalistNames.count >= 2 {
                HStack(spacing: 3) {
                    ForEach(Array(vocalistNames.enumerated()), id: \.offset) { vIndex, name in
                        vocalistChip(vIndex + 1, artistName: name)
                    }
                }
            }

            if line.isHarmony {
                Text("har")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(theme.textSecondary.opacity(0.10)))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 1))
                    .help("Harmony backing part — right-click to convert to lyric")
            }

            if line.isDuo {
                duoBadge
            }

            if isEditing {
                HStack(spacing: 6) {
                    TextField("Enter lyrics… (use [DUO] to split)", text: $editText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .foregroundStyle(theme.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(theme.screenBackground.opacity(0.75))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .strokeBorder(theme.dotActive.opacity(0.65), lineWidth: 1.2)
                        )
                        .focused($fieldFocused)
                        .onSubmit {
                            commitEditing()
                        }
                        .onExitCommand {
                            cancelEditing()
                        }
                        .onChange(of: fieldFocused) { wasFocused, nowFocused in
                            if wasFocused && !nowFocused && isEditing {
                                DispatchQueue.main.async {
                                    if isEditing && !didCancelEdit && !fieldFocused && !hoveringCancelButton {
                                        commitEditing()
                                    }
                                }
                            }
                        }

                    Button {
                        commitEditing()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(theme.dotActive))
                    }
                    .buttonStyle(.plain)
                    .help("Save line (Return)")

                    Button {
                        cancelEditing()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(theme.textSecondary)
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(theme.textSecondary.opacity(0.15)))
                    }
                    .buttonStyle(.plain)
                    .onHover { hoveringCancelButton = $0 }
                    .help("Cancel edit (Esc)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                // Full-width hit target via plain Button so macOS List(.onMove)
                // never swallows clicks; double-clicking anywhere along the row
                // opens inline editing immediately.
                Button {
                    handleRowTextClick()
                } label: {
                    lineText
                        .font(.system(size: 14))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Double-click anywhere on the text to edit")
            }

            if !isEditing {
                if isCurrent || isRecordingTarget {
                    Circle()
                        .fill(isRecordingTarget ? Color.red : theme.dotActive)
                        .frame(width: 6, height: 6)
                        .transition(.scale.combined(with: .opacity))
                }

                Button {
                    beginEditing()
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.textPrimary.opacity(isHovering ? 0.9 : 0.45))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(theme.textSecondary.opacity(isHovering ? 0.16 : 0.07)))
                        .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Edit lyric text")
            }

            Button {
                onDelete()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11))
                    .foregroundStyle(.red.opacity(0.8))
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(Color.red.opacity(0.1)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .animation(.snappy, value: isCurrent || isRecordingTarget)
        .onHover { isHovering = $0 }
        .onAppear {
            if line.isEditing && !isEditing {
                beginEditing()
            }
        }
        .onDisappear {
            if isEditing {
                onEditingChange(false)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(
                    isRecordingTarget
                        ? Color.red.opacity(0.14)
                        : isCurrent
                            ? theme.dotActive.opacity(0.14)
                            : theme.textSecondary.opacity(0.04)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    duoTargeted
                        ? theme.dotActive.opacity(0.55)
                        : isRecordingTarget
                            ? Color.red.opacity(0.45)
                            : isCurrent
                                ? theme.dotActive.opacity(0.32)
                                : .white.opacity(0.08),
                    lineWidth: 1
                )
        )
        .dropDestination(for: String.self) { payload, _ in
            guard payload.contains(EnhancedLRCViewModel.duoDragPayload) else { return false }
            onDuoDrop()
            return true
        } isTargeted: { duoTargeted = $0 }
        .listRowBackground(Color.clear)
        .contextMenu {
            Button {
                beginEditing()
            } label: {
                Label("Edit Lyrics", systemImage: "pencil")
            }
            Divider()
            Button {
                onStartRecordingHere()
            } label: {
                Label("Start Recording From Here", systemImage: "record.circle")
            }
            Button {
                onPlayFromHere()
            } label: {
                Label("Play From Here", systemImage: "play.fill")
            }
            Divider()
            Button {
                onNudge(-0.05)
            } label: {
                Label("Nudge Earlier (-50ms)", systemImage: "gobackward")
            }
            Button {
                onNudge(0.05)
            } label: {
                Label("Nudge Later (+50ms)", systemImage: "goforward")
            }
            Divider()
            Button {
                onHarmonyToggle(!line.isHarmony)
            } label: {
                Label(
                    line.isHarmony ? "Convert to Lyric" : "Convert to Harmony  [har]",
                    systemImage: line.isHarmony ? "text.line.first.and.line.last" : "music.note")
            }
            if line.isDuo {
                Button {
                    onTextChange(line.text)
                } label: {
                    Label("Remove [DUO] Split", systemImage: "arrow.merge")
                }
            }
            Divider()
            Button {
                onDuplicate()
            } label: {
                Label("Clone Line", systemImage: "plus.rectangle.on.rectangle")
            }
            Divider()
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("Delete Line", systemImage: "trash")
            }
        }
    }
}

#Preview {
    EnhancedLRCView(viewModel: EnhancedLRCViewModel(), pendingAudioURL: .constant(nil), hasAudio: .constant(false))
}
