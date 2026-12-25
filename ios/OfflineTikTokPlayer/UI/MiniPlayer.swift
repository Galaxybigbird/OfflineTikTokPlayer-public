import SwiftUI
import AVKit
import PlayerCore

struct AudioModeButton: View {
    @Environment(AppModel.self) private var app
    let identifier: String
    var compact = false

    var body: some View {
        let enabled = app.playback.isAudioOnly
        Button { app.playback.setAudioOnly(!enabled) } label: {
            HStack(spacing: 5) {
                Image(systemName: "headphones")
                if !compact { Text(enabled ? "Audio On" : "Audio") }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(enabled ? Color.cyan : Color.primary)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Audio only, \(enabled ? "On" : "Off")")
        .accessibilityIdentifier(identifier)
    }
}

struct MiniPlayer: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if app.playback.isAudioOnly {
            if let item = app.playback.current {
                AudioControls(item: item, playback: app.playback) {
                    app.playback.setAudioOnly(false)
                    app.tab = .player
                }
            } else {
                Label("Choose a lesson or video to start listening.", systemImage: "headphones")
                    .font(.footnote).foregroundStyle(.secondary).padding(.vertical, 12)
            }
        } else if let item = app.playback.current {
            HStack(spacing: 12) {
                Button { app.playback.setAudioOnly(false); app.tab = .player } label: {
                    HStack {
                        MediaThumbnail(item: item).frame(width: 45, height: 48).clipShape(.rect(cornerRadius: 6))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text(item.creator).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.plain).accessibilityLabel("Open current video")
                Button { app.playback.toggle() } label: {
                    Image(systemName: app.playback.wantsToPlay ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(app.playback.wantsToPlay ? "Pause" : "Play")
                Button { app.playback.next() } label: { Image(systemName: "forward.end.fill").frame(width: 44, height: 44) }.accessibilityLabel("Next video")
            }.padding(.horizontal, 12).padding(.vertical, 7).foregroundStyle(.white).background(Color(white: 0.10))
        }
    }
}

private struct AudioControls: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let item: MediaRecord
    let playback: PlaybackService
    let openVideo: () -> Void

    var body: some View {
        Group {
            if verticalSizeClass == .compact {
                HStack(spacing: 18) {
                    VStack(spacing: 2) { identity; timeline }
                    transport.frame(maxWidth: 310)
                }
            } else {
                VStack(spacing: 5) { identity; timeline; transport }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .foregroundStyle(.white)
        .background(Color(white: 0.105), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .padding(.horizontal, 10).padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var identity: some View {
        HStack(spacing: 10) {
            if item.isElevitalityLesson && item.artwork == nil {
                Image(systemName: "books.vertical.fill").font(.title2).foregroundStyle(.cyan)
                    .frame(width: 46, height: 46).background(.cyan.opacity(0.14), in: .rect(cornerRadius: 10))
                    .accessibilityHidden(true)
            } else {
                MediaThumbnail(item: item).frame(width: 46, height: 46).clipShape(.rect(cornerRadius: 10))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    .accessibilityIdentifier("audio.title")
                Text(item.creator.isEmpty ? "Offline Player" : item.creator)
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            AudioRoutePicker().frame(width: 44, height: 44)
            Button(action: openVideo) {
                Image(systemName: "play.rectangle").font(.title3).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain).accessibilityLabel("Open current video").accessibilityIdentifier("audio.video")
        }
    }

    private var timeline: some View {
        SeekBar(playback: playback, mediaID: item.id, showRemaining: true).id(item.id)
    }

    private var transport: some View {
        HStack(spacing: 0) {
            control("previous", "Previous video", "backward.end.fill") { playback.previous() }
            if item.isElevitalityLesson {
                control("rewind", "Rewind 10 seconds", "gobackward.10", size: 25) { playback.skip(forward: false) }
                    .disabled(playback.isLoading || playback.clock.duration <= 0)
            }
            control("playPause", playback.wantsToPlay ? "Pause" : "Play",
                    playback.wantsToPlay ? "pause.fill" : "play.fill", size: 31) { playback.toggle() }
            if item.isElevitalityLesson {
                control("forward", "Skip forward 10 seconds", "goforward.10", size: 25) { playback.skip(forward: true) }
                    .disabled(playback.isLoading || playback.clock.duration <= 0)
            }
            control("next", "Next video", "forward.end.fill") { playback.next() }
        }
        .buttonStyle(.plain)
    }

    private func control(_ id: String, _ label: String, _ symbol: String, size: CGFloat = 19,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .semibold))
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label).accessibilityIdentifier("audio." + id)
    }
}

private struct AudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .lightGray
        picker.activeTintColor = .systemCyan
        return picker
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
