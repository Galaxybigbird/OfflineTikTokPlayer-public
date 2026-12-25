import SwiftUI
import PlayerCore

struct ElevitalityView: View {
    @Environment(AppModel.self) private var app
    @State private var query = ""

    var body: some View {
        @Bindable var app = app
        let sections = app.library.catalog.elevitalitySections
        let filtered = sections.filter { query.isEmpty || $0.name.localizedStandardContains(query) }
        NavigationStack(path: $app.elevitalityPath) {
            List {
                if sections.isEmpty {
                    Section {
                        if app.library.isRefreshing {
                            ProgressView("Checking OneDrive…").frame(maxWidth: .infinity)
                        } else {
                            ContentUnavailableView {
                                Label("Master Your Mind", systemImage: "books.vertical.fill")
                            } description: {
                                Text("Sync the course in the Windows helper, then pull down here to load your sections.")
                            } actions: {
                                if app.account.hasSavedConnection {
                                    Button("Check OneDrive") { Task { await app.library.refresh() } }
                                } else {
                                    Button("Connect OneDrive") { app.sheet = .settings }
                                }
                            }
                        }
                    }.listRowBackground(Color.clear)
                } else {
                    Section {
                        ForEach(filtered) { section in
                            NavigationLink(value: section.id) {
                                CourseSectionLabel(section: section)
                            }
                            .accessibilityIdentifier("elevitality.section." + section.id)
                        }
                        if filtered.isEmpty {
                            ContentUnavailableView.search(text: query)
                        }
                    } header: {
                        Text("Master Your Mind · \(sections.count) sections")
                    }
                    if query.isEmpty { CourseSaveAll() }
                }
                Section {
                    Link(destination: Elevitality.course) {
                        Label("Open course on Elevitality", systemImage: "arrow.up.right.square")
                    }
                } footer: {
                    Text("Lessons without a download open on Elevitality. Sign in there if asked.")
                }
                if let message = app.library.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Elevitality")
            .searchable(text: $query, prompt: "Find a section")
            .navigationDestination(for: String.self) { id in
                if let section = app.library.catalog.elevitalitySections.first(where: { $0.id == id }) {
                    CourseLessons(section: section)
                } else {
                    ContentUnavailableView("Section unavailable", systemImage: "books.vertical")
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    AudioModeButton(identifier: "elevitality.audioOnly")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { app.sheet = .settings } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .refreshable { await app.library.refresh() }
        }
    }
}

private struct CourseSectionLabel: View {
    let section: PlaylistRecord
    @Environment(AppModel.self) private var app

    var body: some View {
        let saved = section.itemIDs.count(where: app.downloads.readyIDs.contains)
        HStack(spacing: 12) {
            Image(systemName: saved > 0 ? "checkmark.circle.fill" : "book.closed.fill")
                .font(.title3).foregroundStyle(.cyan)
                .frame(width: 44, height: 48)
                .background(Color.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(section.name).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Text(saved > 0 ? "\(section.itemIDs.count) lessons · \(saved) saved" : "\(section.itemIDs.count) lessons")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
    }
}

private struct CourseSaveAll: View {
    @Environment(AppModel.self) private var app
    @State private var confirming = false

    var body: some View {
        let items = app.library.catalog.elevitalityDownloads(excluding: app.downloads.readyIDs)
        if !items.isEmpty {
            Section {
                Button { confirming = true } label: {
                    Label("Save all available videos", systemImage: "arrow.down.circle")
                }
                .confirmationDialog("Save \(items.count) videos on this iPhone?", isPresented: $confirming,
                                    titleVisibility: .visible) {
                    Button("Save offline") { app.saveCourseVideos(items) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    let bytes = DownloadRecord.estimatedBytes(items.compactMap(\.asset), verifiedHashes: [])
                    Text("Up to \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) of iPhone storage.")
                }
            }
        }
    }
}

private struct CourseLessons: View {
    let section: PlaylistRecord
    @Environment(AppModel.self) private var app
    @State private var query = ""
    @State private var selecting = false
    @State private var selected = Set<String>()

    var body: some View {
        let catalog = app.library.catalog
        let lessons = catalog.search(query, within: section.itemIDs)
        let eligible = catalog.elevitalityDownloads(sectionID: section.id, excluding: app.downloads.readyIDs)
        let available = Set(eligible.map(\.id))
        let chosen = eligible.filter { selected.contains($0.id) }
        List {
            if selecting {
                Section {
                    Button(selected.isSuperset(of: available) ? "Deselect all" : "Select all available") {
                        selected = selected.isSuperset(of: available) ? [] : available
                    }
                    Button {
                        app.saveCourseVideos(chosen)
                        selected.removeAll()
                        selecting = false
                    } label: {
                        Label("Save \(chosen.count) offline", systemImage: "arrow.down.circle.fill")
                    }
                    .disabled(chosen.isEmpty)
                    .accessibilityIdentifier("elevitality.saveSelected")
                }
            }
            Section {
                ForEach(lessons) { item in
                    CourseLessonRow(item: item, section: section, selecting: selecting,
                                    eligible: available.contains(item.id), selected: $selected)
                }
                if lessons.isEmpty { ContentUnavailableView.search(text: query) }
            } header: {
                Text("\(lessons.count) lessons")
            } footer: {
                Text("Web lessons open in your browser and need an internet connection.")
            }
        }
        .navigationTitle(section.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Find a date or lesson")
        .refreshable { await app.library.refresh() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                AudioModeButton(identifier: "lesson.audioOnly", compact: true)
            }
            if !eligible.isEmpty || selecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle()
                        selected.removeAll()
                    }.accessibilityIdentifier("elevitality.select")
                }
            }
        }
    }
}

private struct CourseLessonRow: View {
    let item: MediaRecord
    let section: PlaylistRecord
    let selecting: Bool
    let eligible: Bool
    @Binding var selected: Set<String>
    @Environment(AppModel.self) private var app
    @Environment(\.openURL) private var openURL

    private var saved: Bool { app.downloads.readyIDs.contains(item.id) }
    private var playable: Bool { saved || (item.status == .ready && item.asset != nil) }
    private var status: String {
        if saved { return "Saved offline" }
        if playable { return "Play · OneDrive" }
        return item.status == .pending ? "Open on Elevitality · Not synced" : "Open on Elevitality · Web only"
    }

    var body: some View {
        HStack(spacing: 10) {
            Button(action: activate) {
                HStack(spacing: 12) {
                    if selecting {
                        Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(eligible ? Color.cyan : Color.secondary)
                            .font(.title2)
                    } else if item.artwork != nil {
                        MediaThumbnail(item: item).frame(width: 64, height: 42).clipShape(.rect(cornerRadius: 7))
                    } else {
                        Image(systemName: playable ? "play.fill" : "arrow.up.right.square")
                            .foregroundStyle(.cyan).frame(width: 34, height: 44)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if let date = item.lessonDate {
                            Text(verbatim: date).font(.subheadline.weight(.semibold)).monospacedDigit()
                        }
                        Text(item.lessonHeading).font(item.lessonDate == nil ? .subheadline.weight(.semibold) : .caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(status).font(.caption2).foregroundStyle(saved ? Color.cyan : Color.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 5).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(selecting && !eligible)
            .accessibilityIdentifier("elevitality.lesson." + item.id)
            .accessibilityAddTraits(selected.contains(item.id) ? .isSelected : [])
            if !selecting, eligible {
                if let record = app.downloads.records[item.id],
                   [.queued, .resolving, .downloading, .verifying].contains(record.state) {
                    ProgressView(value: record.progress).frame(width: 42)
                } else {
                    Button { app.saveCourseVideos([item]) } label: {
                        Image(systemName: "arrow.down.circle").font(.title3).frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless).accessibilityLabel("Save \(item.title) offline")
                }
            }
        }
        .contextMenu {
            if let url = item.elevitalityLink {
                Link("Open on Elevitality", destination: url)
            }
            if saved {
                Button("Remove offline copy", systemImage: "trash", role: .destructive) { app.downloads.remove(item.id) }
            }
        }
    }

    private func activate() {
        if selecting {
            if !selected.insert(item.id).inserted { selected.remove(item.id) }
            return
        }
        guard saved || app.network.isConnected else {
            app.alert = "Connect to the internet to open this lesson."
            return
        }
        if playable {
            app.playback.start(playlistIDs: [section.id], at: item.id)
            if !app.playback.isAudioOnly { app.tab = .player }
        } else if let url = item.elevitalityLink {
            openURL(url)
        }
    }
}

private extension AppModel {
    func saveCourseVideos(_ items: [MediaRecord]) {
        downloads.enqueue(items)
        if let message = downloads.message { alert = message }
    }
}
