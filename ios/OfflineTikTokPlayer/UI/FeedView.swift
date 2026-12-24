import SwiftUI
import UIKit
import PlayerCore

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
    let onLongPress: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        let clearDisplay = app.isClearDisplay
        ZStack {
            // Keep image state and UIKit host identity through forward/backward handoffs.
            FeedVideoSurface(surface: app.playback.surface, isActive: isActive,
                isReady: app.playback.isVideoReady || app.playback.hasRetainedVideoFrame) {
                MediaThumbnail(item: item, backdrop: .black, maxPixelSize: 720)
            }
            Color.clear.contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.45, maximumDistance: 12) {
                    if isActive { onLongPress() }
                }
                .onTapGesture { if isActive { app.playback.toggle() } }
            if !clearDisplay {
                LinearGradient(colors: [.black.opacity(0.5), .clear, .clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if isActive, app.playback.isLoading { ProgressView().tint(.white).scaleEffect(1.3).allowsHitTesting(false) }
            else if isActive, !app.playback.wantsToPlay {
                Image(systemName: "play.fill").font(.system(size: 66)).foregroundStyle(.white.opacity(0.75)).allowsHitTesting(false)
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
                            Button { app.sheet = .settings } label: { Image(systemName: "gearshape").frame(width: 44, height: 44) }
                                .accessibilityLabel("Settings")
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

struct SeekBar: View {
    let playback: PlaybackService
    let mediaID: String
    @State private var scrub = PlaybackScrub()
    private var displayedPosition: Double { min(max(0, scrub.position ?? playback.clock.position), max(1, playback.clock.duration)) }
    var body: some View {
        VStack(spacing: 0) {
            Slider(value: Binding(get: { displayedPosition }, set: { scrub.update($0, mediaID: mediaID) }),
                   in: 0...max(1, playback.clock.duration)) { editing in
                if editing { scrub.begin(mediaID: mediaID, position: playback.clock.position) }
                else if let value = scrub.finish(mediaID: playback.queue.currentID ?? ""), playback.queue.currentID == mediaID {
                    playback.seek(value)
                }
            }.tint(.white).disabled(playback.isLoading || playback.clock.duration <= 0).accessibilityLabel("Playback position")
                .accessibilityAdjustableAction { direction in
                    guard playback.queue.currentID == mediaID else { return }
                    switch direction {
                    case .increment: playback.seek(playback.clock.position + 5)
                    case .decrement: playback.seek(playback.clock.position - 5)
                    @unknown default: break
                    }
                }
            HStack {
                Text(time(displayedPosition)).accessibilityIdentifier("playback.elapsed")
                Spacer()
                Text(time(playback.clock.duration))
            }.font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.8))
        }
        .onChange(of: playback.isLoading) { _, loading in if loading { scrub = PlaybackScrub() } }
        .onChange(of: playback.queue.currentID) { _, _ in scrub = PlaybackScrub() }
    }
    private func time(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? min(max(0, seconds), Double(Int.max / 2)) : 0
        let value = Int(clamped)
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}
