import SwiftUI
import UIKit
import PlayerCore
#if DEBUG
import OSLog
#endif

struct FeedView: View {
    @Environment(AppModel.self) private var app
    @State private var menuItem: MediaRecord?

    var body: some View {
        let model = app
        let playback = model.playback
        let media = model.library.catalog.mediaByID
        Group {
            if app.playback.current == nil {
                ContentUnavailableView {
                    Label("Your music. Your order.", systemImage: "play.rectangle.on.rectangle")
                } description: {
                    Text("Choose a playlist in Library, then play or shuffle. Swipe up for the next video and down to go back.")
                } actions: {
                    Button { app.tab = .library } label: {
                        Text("Open Library").font(.subheadline.weight(.bold)).foregroundStyle(.black)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(Color.cyan, in: Capsule())
                    }.buttonStyle(.plain)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                FeedPager(window: playback.feedWindow,
                          forwardEnvironment: false,
                          didSettle: { window, landedID in
                              let direction = window.settledDirection(at: landedID, currentWindow: playback.feedWindow)
                              playback.feedDidSettle(direction: direction)
                              return playback.feedWindow
                          },
                          interactionChanged: { playback.isInteractingWithFeed = $0 }) { page in
                    if let item = media[page.mediaID] {
                        FeedPage(item: item, isActive: page == playback.feedWindow.current) {
                            presentVideoMenu(for: item)
                        }
                        .environment(model)
                        .preferredColorScheme(.dark)
                        .tint(.cyan)
                    }
                }
            }
        }
        .background(.black)
        .overlay(alignment: .bottomTrailing) {
            if app.isClearDisplayActive {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        app.setClearDisplay(false)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "eye")
                            .font(.system(size: 15, weight: .semibold))
                        Text("Exit")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.48), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Exit clear display")
                .accessibilityIdentifier("player.exitClearDisplay")
                .padding(.trailing, 16)
                .padding(.bottom, 16)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: app.isClearDisplayActive)
        .confirmationDialog(
            "Video options",
            isPresented: Binding(get: { menuItem != nil }, set: { if !$0 { menuItem = nil } }),
            titleVisibility: .hidden
        ) {
            if let item = menuItem {
                Button(app.isClearDisplay ? "Exit clear display" : "Clear display") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        app.setClearDisplay(!app.isClearDisplay)
                    }
                }
                Button(app.playback.queue.repeatMode == .one ? "Turn off loop" : "Loop current video") {
                    app.playback.setRepeatMode(app.playback.queue.repeatMode == .one ? .off : .one)
                }
                let liked = app.personal.likedIDs.contains(item.id)
                Button(liked ? "Unlike" : "Like") {
                    guard app.playback.queue.currentID == item.id else { return }
                    app.personal.toggleLike(item.id)
                }
                Button("Add to playlist") {
                    guard app.playback.queue.currentID == item.id else { return }
                    let targetID = item.id
                    app.setClearDisplay(false)
                    DispatchQueue.main.async {
                        app.sheet = .playlistsForVideo(targetID)
                    }
                }
                Button("Picture in Picture") {
                    app.playback.startPiP()
                }
                Button("Settings") {
                    DispatchQueue.main.async { app.sheet = .settings }
                }
                if !app.downloads.readyIDs.contains(item.id) {
                    Button("Save offline") {
                        app.downloads.enqueue([item])
                        if let message = app.downloads.message { app.alert = message }
                    }
                }
                Button("Cancel", role: .cancel) { }
            }
        }
        .onChange(of: app.playback.current == nil) { _, empty in
            if empty {
                app.setClearDisplay(false)
                menuItem = nil
            }
        }
        .onDisappear { app.playback.isInteractingWithFeed = false }
    }

    private func presentVideoMenu(for item: MediaRecord) {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        menuItem = item
    }
}

private struct FeedPage: View {
    let item: MediaRecord
    let isActive: Bool
    let showOptions: () -> Void
    @State private var seekFeedback: SeekFeedback?
    @Environment(AppModel.self) private var app

    var body: some View {
        let clearDisplay = app.isClearDisplay
        ZStack {
            // Keep image state and UIKit host identity through forward/backward handoffs.
            FeedVideoSurface(surface: app.playback.surface, isActive: isActive,
                isReady: app.playback.isVideoReady || app.playback.hasRetainedVideoFrame) {
                MediaThumbnail(item: item, backdrop: .black, maxPixelSize: 720)
            }
            if isActive {
                PlaybackTouches(playback: app.playback, mediaID: item.id) { forward in
                    seekFeedback = SeekFeedback(forward: forward)
                }
                .accessibilityHidden(true)
            }
            if !clearDisplay {
                LinearGradient(colors: [.black.opacity(0.5), .clear, .clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if isActive, app.playback.isLoading { ProgressView().tint(.white).scaleEffect(1.3).allowsHitTesting(false) }
            else if isActive, !app.playback.wantsToPlay {
                Image(systemName: "play.fill").font(.system(size: 66)).foregroundStyle(.white.opacity(0.75)).allowsHitTesting(false)
                    .accessibilityLabel("Paused").accessibilityIdentifier("player.paused")
            }
            if !clearDisplay {
                VStack {
                    HStack {
                        Button { app.tab = item.isElevitalityLesson ? .elevitality : .library } label: {
                            Image(systemName: "chevron.left").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(item.isElevitalityLesson ? "Open Elevitality" : "Open library")
                        Spacer(minLength: 8)
                        if isActive {
                            Menu {
                                let imported = app.personal.orderedPlaylists(app.library.catalog.playlists.filter { !$0.isElevitalitySection })
                                if !imported.isEmpty {
                                    Section("Playlists") {
                                        ForEach(imported) { playlist in
                                            let selected = app.playback.activeSource == .imported(playlist.id)
                                            Button {
                                                app.personal.recordPlayedPlaylist(playlist.id)
                                                app.playback.start(playlistIDs: [playlist.id],
                                                                   shuffle: app.playback.queue.isShuffled,
                                                                   source: .imported(playlist.id))
                                            } label: {
                                                Label(playlist.name, systemImage: selected ? "checkmark" : "music.note.list")
                                            }
                                        }
                                    }
                                }
                                if !app.personal.playlists.isEmpty {
                                    Section("My playlists") {
                                        ForEach(app.personal.playlists) { playlist in
                                            let selected = app.playback.activeSource == .personal(playlist.id)
                                            Button {
                                                app.playback.start(playlistIDs: [],
                                                                   shuffle: app.playback.queue.isShuffled,
                                                                   within: playlist.itemIDs,
                                                                   source: .personal(playlist.id))
                                            } label: {
                                                Label(playlist.name, systemImage: selected ? "checkmark" : "bookmark")
                                            }
                                        }
                                    }
                                }
                                Section {
                                    Button {
                                        app.playback.start(playlistIDs: [], shuffle: app.playback.queue.isShuffled, source: .all)
                                    } label: {
                                        Label("All videos", systemImage: app.playback.activeSource == .all ? "checkmark" : "rectangle.stack")
                                    }
                                    if app.personal.hasHistory {
                                        Button {
                                            app.playback.start(playlistIDs: [], shuffle: app.playback.queue.isShuffled,
                                                               within: app.personal.history, source: .history)
                                        } label: {
                                            Label("History", systemImage: app.playback.activeSource == .history ? "checkmark" : "clock.arrow.circlepath")
                                        }
                                    }
                                    if app.personal.hasLiked {
                                        Button {
                                            app.playback.start(playlistIDs: [], shuffle: app.playback.queue.isShuffled,
                                                               within: app.personal.liked, source: .liked)
                                        } label: {
                                            Label("Liked", systemImage: app.playback.activeSource == .liked ? "checkmark" : "heart.fill")
                                        }
                                    }
                                    if !app.downloads.readyIDs.isEmpty {
                                        Button {
                                            app.playback.start(playlistIDs: [], shuffle: app.playback.queue.isShuffled,
                                                               offlineOnly: true, source: .downloads)
                                        } label: {
                                            Label("Downloads", systemImage: app.playback.activeSource == .downloads ? "checkmark" : "arrow.down.circle")
                                        }
                                    }
                                }
                            } label: {
                                sourceBadge
                            }
                            .accessibilityLabel("Switch playlist, currently \(activeSourceTitle)")
                        } else {
                            sourceBadge
                        }
                        Spacer(minLength: 8)
                        HStack(spacing: 0) {
                            AudioModeButton(identifier: "player.audioOnly", compact: true)
                                .disabled(!isActive)
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    app.setClearDisplay(true)
                                }
                            } label: {
                                Image(systemName: "eye.slash").frame(width: 44, height: 44)
                            }
                            .accessibilityLabel("Clear display")
                            .accessibilityIdentifier("player.clearDisplay")
                            .disabled(!isActive)
                            Button(action: showOptions) { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                                .accessibilityLabel("Video options")
                                .accessibilityIdentifier("player.options")
                                .disabled(!isActive)
                        }
                    }
                    Spacer()
                    HStack(alignment: .bottom, spacing: 16) {
                        VStack(alignment: .leading, spacing: 10) {
                            if !item.creator.isEmpty { Text("@" + item.creator.trimmingCharacters(in: CharacterSet(charactersIn: "@"))).font(.headline) }
                            Text(item.title).font(.subheadline).lineLimit(4)
                            HStack(spacing: 6) {
                                Image(systemName: isActive && app.playback.hasAudioTrack == false ? "speaker.slash" : "music.note")
                                Text(isActive && app.playback.hasAudioTrack == false ? "No audio in this archived post" :
                                    (app.downloads.readyIDs.contains(item.id) ? "Saved on your iPhone" : "From your private library"))
                            }.font(.caption).foregroundStyle(.white.opacity(0.85))
                            if let url = item.tiktokPostURL {
                                Link(destination: url) {
                                    Label("Open in TikTok", systemImage: "arrow.up.right.square")
                                        .font(.caption.weight(.semibold))
                                        .frame(minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.7), radius: 3)
                                .disabled(!isActive)
                                .accessibilityHidden(!isActive)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        VStack(spacing: 18) {
                            let liked = app.personal.likedIDs.contains(item.id)
                            let bookmarked = app.personal.bookmarkedIDs.contains(item.id)
                            action(liked ? "Liked" : "Like", icon: liked ? "heart.fill" : "heart", active: liked,
                                   accessibilityTitle: liked ? "Unlike video" : "Like video") {
                                guard app.playback.queue.currentID == item.id else { return }
                                app.personal.toggleLike(item.id)
                            }
                            action("Playlist", icon: bookmarked ? "bookmark.fill" : "bookmark", active: bookmarked,
                                   accessibilityTitle: "Add to playlist") {
                                guard app.playback.queue.currentID == item.id else { return }
                                app.sheet = .playlistsForVideo(item.id)
                            }
                            action("Shuffle", icon: "shuffle", active: app.playback.queue.isShuffled) { app.playback.setShuffle(!app.playback.queue.isShuffled) }
                            action(repeatLabel, icon: app.playback.queue.repeatMode == .one ? "repeat.1" : "repeat", active: app.playback.queue.repeatMode != .off) { app.playback.cycleRepeat() }
                            action(app.downloads.readyIDs.contains(item.id) ? "Saved" : "Save", icon: app.downloads.readyIDs.contains(item.id) ? "checkmark.circle.fill" : "arrow.down.circle") {
                                app.downloads.enqueue([item])
                                if let message = app.downloads.message { app.alert = message }
                            }
                            action("PiP", icon: "pip.enter") { app.playback.startPiP() }
                        }.disabled(!isActive)
                    }.padding(.horizontal, 18).padding(.bottom, 12)
                    if isActive { SeekBar(playback: app.playback, mediaID: item.id).id(item.id).padding(.horizontal, 12).padding(.bottom, 6) }
                }
                .transition(.opacity)
            }
            if isActive, app.playback.isFastForwarding {
                Text("2×").font(.headline.monospacedDigit())
                    .padding(.horizontal, 17).padding(.vertical, 8)
                    .background(.black.opacity(0.72), in: Capsule())
                    .accessibilityIdentifier("player.fastForward")
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 70)
                    .allowsHitTesting(false)
            } else if isActive, let feedback = seekFeedback {
                Image(systemName: feedback.forward ? "goforward.10" : "gobackward.10")
                    .font(.system(size: 32, weight: .medium))
                    .frame(width: 72, height: 72).background(.black.opacity(0.60), in: Circle())
                    .frame(maxWidth: .infinity, alignment: feedback.forward ? .trailing : .leading)
                    .padding(.horizontal, 68).allowsHitTesting(false)
                    .task(id: feedback.id) {
                        do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                        if seekFeedback?.id == feedback.id { seekFeedback = nil }
                    }
            }
        }
        .foregroundStyle(.white)
        .animation(.easeInOut(duration: 0.2), value: clearDisplay)
    }

    private var sourceBadge: some View {
        HStack(spacing: 5) {
            Text(activeSourceTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.8))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.black.opacity(0.42), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
    }

    private var activeSourceTitle: String {
        switch app.playback.activeSource {
        case .all:
            return "All videos"
        case .imported(let id):
            return app.library.catalog.playlists.first(where: { $0.id == id })?.name ?? "Playlist"
        case .multiple(let ids):
            return "\(ids.count) playlists"
        case .personal(let id):
            return app.personal.playlists.first(where: { $0.id == id })?.name ?? "My playlist"
        case .history:
            return "History"
        case .liked:
            return "Liked"
        case .downloads:
            return "Downloads"
        }
    }

    private var repeatLabel: String {
        switch app.playback.queue.repeatMode { case .off: return "Loop off"; case .all: return "Loop all"; case .one: return "Loop one" }
    }
    private func action(_ label: String, icon: String, active: Bool = false,
                        accessibilityTitle: String? = nil, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 27, weight: .semibold)).frame(width: 44, height: 36)
                Text(label).font(.caption2.weight(.semibold))
            }.foregroundStyle(active ? .cyan : .white).shadow(color: .black.opacity(0.7), radius: 3)
        }.buttonStyle(.plain).accessibilityLabel(accessibilityTitle ?? label).accessibilityAddTraits(active ? .isSelected : [])
    }
}

private struct SeekFeedback: Identifiable {
    let id = UUID()
    let forward: Bool
}

/// Let the scrolling parent win vertical drags. The single tap must wait for
/// the double tap, and a hold must always release its own rate change.
private struct PlaybackTouches: UIViewRepresentable {
    let playback: PlaybackService
    let mediaID: String
    let onSeek: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let coordinator = context.coordinator
        let tap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.singleTap))
        let doubleTap = UITapGestureRecognizer(target: coordinator, action: #selector(Coordinator.doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let hold = UILongPressGestureRecognizer(target: coordinator, action: #selector(Coordinator.hold(_:)))
        hold.minimumPressDuration = 0.35
        hold.allowableMovement = 14
        tap.require(toFail: doubleTap)
        tap.require(toFail: hold)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(doubleTap)
        view.addGestureRecognizer(hold)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        if context.coordinator.owner.mediaID != mediaID { context.coordinator.releaseHold() }
        context.coordinator.owner = self
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) { coordinator.releaseHold() }

    @MainActor final class Coordinator: NSObject {
        var owner: PlaybackTouches
        private var holdToken: UUID?
        init(_ owner: PlaybackTouches) { self.owner = owner }

        @objc func singleTap() {
            guard owner.playback.queue.currentID == owner.mediaID else { return }
            owner.playback.toggle()
        }
        @objc func doubleTap(_ sender: UITapGestureRecognizer) {
            guard let view = sender.view, owner.playback.queue.currentID == owner.mediaID,
                  !owner.playback.isLoading, owner.playback.clock.duration > 0 else { return }
            let forward = sender.location(in: view).x >= view.bounds.midX
            owner.playback.seekTenSeconds(forward: forward)
            owner.onSeek(forward)
        }
        @objc func hold(_ sender: UILongPressGestureRecognizer) {
            switch sender.state {
            case .began:
                holdToken = owner.playback.beginFastForward(for: owner.mediaID)
            case .ended, .cancelled, .failed:
                releaseHold()
            default: break
            }
        }
        func releaseHold() {
            if let token = holdToken { owner.playback.endFastForward(token) }
            holdToken = nil
        }
    }
}

/// Keep the thumb under direct touch control. A SwiftUI binding can still have
/// the previous sample when the editing-ended callback arrives.
private struct LessonPositionSlider: UIViewRepresentable {
    let fraction: Double
    let enabled: Bool
    let move: (Double, Bool) -> Void
    let step: (Double) -> Void

    // Keep UIKit's slider appearance and accessibility. Use one plain control
    // for touches so UISlider's thumb inset and pan recognizer cannot apply
    // a second offset or send valueChanged after the finger lifts.
    final class Indicator: UISlider {
        var step: ((Double) -> Void)?

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
        override func accessibilityIncrement() { if isEnabled { step?(5) } }
        override func accessibilityDecrement() { if isEnabled { step?(-5) } }
    }

    final class Control: UIControl {
        let indicator = Indicator(frame: .zero)
        var move: ((Double, Bool) -> Void)?
        private var anchor: (finger: Double, position: Double)?
        var dragging: Bool { anchor != nil }

        override func layoutSubviews() {
            super.layoutSubviews()
            indicator.frame = bounds
        }

        private func fraction(at touch: UITouch) -> Double {
            let x = (touch.location(in: self).x - bounds.minX) / max(1, bounds.width)
            let f = Double(min(1, max(0, x)))
            return effectiveUserInterfaceLayoutDirection == .rightToLeft ? 1 - f : f
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard isEnabled else { return false }
            let x = fraction(at: touch)
            // Grabbing the thumb off-center must not move a long lesson by
            // minutes. A touch elsewhere on the track seeks there directly.
            let track = indicator.trackRect(forBounds: indicator.bounds)
            let thumb = indicator.thumbRect(forBounds: indicator.bounds, trackRect: track, value: indicator.value)
            let onThumb = (thumb.minX...thumb.maxX).contains(touch.location(in: indicator).x)
            anchor = (x, onThumb ? Double(indicator.value) : x)
            indicator.isHighlighted = true
            update(at: touch, final: false)
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            update(at: touch, final: false)
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            update(at: touch, final: true)
        }

        override func cancelTracking(with event: UIEvent?) {
            update(at: nil, final: true)
        }

        private func update(at touch: UITouch?, final: Bool) {
            guard let anchor else { return }
            var target = Double(indicator.value)
            if let touch {
                let x = fraction(at: touch)
                // Keep a stationary grab still. Fade any initial thumb offset
                // out over a short drag so longer drags map to the whole track.
                let span = min(0.20, x < anchor.finger ? anchor.finger : 1 - anchor.finger)
                let weight = span > 0 ? max(0, 1 - abs(x - anchor.finger) / span) : 0
                target = min(1, max(0, x + (anchor.position - anchor.finger) * weight))
            }
            indicator.value = Float(target)
            if final {
                #if DEBUG
                if ProcessInfo.processInfo.environment["COURSE_TEST_CATALOG"] != nil {
                    let end = touch.map { fraction(at: $0) } ?? -1
                    Logger(subsystem: "OfflinePlayer.UIFixture", category: "LessonDrag")
                        .notice("LESSON_TOUCH from=\(anchor.finger, privacy: .public) end=\(end, privacy: .public) target=\(target, privacy: .public)")
                }
                #endif
                self.anchor = nil
                indicator.isHighlighted = false
            }
            move?(target, final)
        }
    }

    func makeUIView(context: Context) -> Control {
        let control = Control(frame: .zero)
        control.isAccessibilityElement = false
        let slider = control.indicator
        slider.isAccessibilityElement = true
        slider.accessibilityLabel = "Playback position"
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = .white.withAlphaComponent(0.3)
        control.addSubview(slider)
        return control
    }

    func updateUIView(_ control: Control, context: Context) {
        control.move = enabled ? move : nil
        control.indicator.step = enabled ? step : nil
        control.isEnabled = enabled
        control.indicator.isEnabled = enabled
        if !control.dragging { control.indicator.value = Float(fraction) }
    }

    static func dismantleUIView(_ control: Control, coordinator: ()) {
        control.move = nil
        control.indicator.step = nil
    }
}

struct SeekBar: View {
    let playback: PlaybackService
    let mediaID: String
    var showRemaining = false
    @State private var scrub = PlaybackScrub()
    private var elapsed: Double { playback.playbackRange.elapsed(at: playback.clock.position) }
    private var duration: Double { playback.playbackRange.duration }
    private var displayedPosition: Double { min(max(0, scrub.position ?? elapsed), max(1, duration)) }
    var body: some View {
        VStack(spacing: 0) {
            if mediaID.hasPrefix(Elevitality.lessonPrefix) {
                LessonPositionSlider(fraction: duration > 0 ? displayedPosition / duration : 0,
                                     enabled: !playback.isLoading && duration > 0,
                                     move: { fraction, final in
                    guard playback.queue.currentID == mediaID, !playback.isLoading else { return }
                    let seconds = fraction * duration
                    if final {
                        resetScrub()
                        playback.seekElapsed(seconds)
                    } else {
                        scrub.update(seconds, mediaID: mediaID)
                        playback.previewLessonSeekElapsed(seconds, mediaID: mediaID)
                    }
                }, step: { delta in
                    guard playback.queue.currentID == mediaID else { return }
                    playback.seekElapsed(elapsed + delta)
                }).frame(maxWidth: .infinity).frame(height: 40)
            } else {
                Slider(value: Binding(get: { displayedPosition }, set: { scrub.update($0, mediaID: mediaID) }),
                       in: 0...max(1, duration)) { editing in
                    if editing { scrub.begin(mediaID: mediaID, position: elapsed) }
                    else if let value = scrub.finish(mediaID: playback.queue.currentID ?? ""), playback.queue.currentID == mediaID {
                        playback.seekElapsed(value)
                    }
                }.tint(.white).disabled(playback.isLoading || duration <= 0).accessibilityLabel("Playback position")
                    .accessibilityAdjustableAction { direction in
                        guard playback.queue.currentID == mediaID else { return }
                        switch direction {
                        case .increment: playback.seekElapsed(elapsed + 5)
                        case .decrement: playback.seekElapsed(elapsed - 5)
                        @unknown default: break
                        }
                    }
            }
            HStack {
                Text(time(displayedPosition)).accessibilityIdentifier("playback.elapsed")
                Spacer()
                Text(showRemaining ? "−" + time(duration - displayedPosition) : time(duration))
            }.font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
        }
        .onChange(of: playback.isLoading) { _, loading in if loading { resetScrub() } }
        .onChange(of: playback.queue.currentID) { _, _ in resetScrub() }
        .onDisappear {
            if scrub.position != nil { playback.finishLessonPreview(for: mediaID) }
            resetScrub()
        }
    }
    private func resetScrub() {
        scrub = PlaybackScrub()
    }
    private func time(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? min(max(0, seconds), Double(Int.max / 2)) : 0
        let value = Int(clamped)
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}
