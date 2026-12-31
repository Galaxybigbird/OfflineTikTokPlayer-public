import XCTest
import AVFoundation
import MediaPlayer
import UIKit
import PlayerCore
@testable import OfflineTikTokPlayer

@MainActor
final class PhonePlaybackReliabilityTests: XCTestCase {
    private func playLessonWithNetworkFault(_ fault: HTTPPlaybackFixtureServer.RangeFault,
                                            repeated: Bool = false) async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let source = try XCTUnwrap(fixture.savedURLs[fixture.aID])
        let hash = try AppFiles.hash(source)
        let server = try HTTPPlaybackFixtureServer(files: ["/practice.mp4": try Data(contentsOf: source)],
                                                   rangeFaults: repeated ? [fault, fault] : [fault])
        let base = try await server.start()
        // Close an unanswered socket before the test owner joins the asset
        // preparation task. A timeout in one case must not poison the next.
        defer { server.stop() }
        let asset = AssetReference(driveID: "fixture", itemID: "sample", fileName: "practice.mp4",
            byteSize: hash.size, sha256: hash.sha256, contentType: "video/mp4")
        var lesson = MediaRecord(id: "elevitality:lesson:75", title: "Practice",
                                 duration: 30, status: .ready, asset: asset)
        lesson.lessonIntro = LessonIntro(sourceSHA256: hash.sha256, endSeconds: 4.25)
        try fixture.library.install(LibraryCatalog(libraryID: "local:practice", media: [lesson],
            playlists: [PlaylistRecord(id: fixture.playlist, name: "Practice", itemIDs: [lesson.id])]))
        let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("stream"), byteLimit: 1) { _ in
            throw CatalogError.invalid("No complete lesson downloads")
        }
        var refreshes = 0
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, mediaCache: cache,
            resolveRemote: { base.appendingPathComponent($0.fileName) },
            refreshRemote: { refreshes += 1; return base.appendingPathComponent($0.fileName) }))
        defer { service.pause() }
        service.setAudioOnly(false)
        service.setRepeatMode(.one)
        service.skipLessonIntros = true
        service.speakerSound = false
        try await until { fixture.downloads.network.isConnected }
        let started = CACurrentMediaTime()
        service.start(playlistIDs: [fixture.playlist], at: lesson.id)
        defer {
            let counts = server.snapshot()
            print("LESSON_RESUME \(fault) elapsedMs=\(Int((CACurrentMediaTime()-started)*1000)) refreshes=\(refreshes) ranges=\(counts.starts)")
        }
        try await until {
            service.player.timeControlStatus == .playing &&
                (service.player.currentItem?.currentTime().seconds ?? 0) > 4.45
        }
        let counts = server.snapshot()
        XCTAssertEqual(counts.failedRanges, repeated ? 2 : 1)
        let stream = service.player.currentItem.flatMap { LessonStream.attached(to: $0.asset) }
        if repeated {
            XCTAssertEqual(refreshes, 1, "Bound the retry and fall back to a fresh direct link")
            XCTAssertNil(stream)
        } else {
            XCTAssertEqual(refreshes, 0, "A single dropped range must not tear down and reopen a playable lesson")
            XCTAssertNotNil(stream)
        }
        XCTAssertEqual(service.queue.currentID, lesson.id)
        XCTAssertNil(service.message)
        if case .disconnect(let count) = fault {
            let first = try XCTUnwrap(counts.starts.first)
            XCTAssertTrue(counts.starts.contains(first + count), "Resume at the first missing byte, including inside a page")
        }
    }

    func testLessonResumesInterruptedRangeWithoutReopening() async throws {
        try await playLessonWithNetworkFault(.disconnect(after: 1))
    }

    func testLessonRetriesTemporaryServiceFailureWithoutReopening() async throws {
        try await playLessonWithNetworkFault(.unavailable)
    }

    func testPersistentLessonFailureFallsBackAfterBoundedRetry() async throws {
        try await playLessonWithNetworkFault(.unavailable, repeated: true)
    }

    func testUnansweredLessonRangeRecoversBeforePlayerWatchdog() async throws {
        try await playLessonWithNetworkFault(.unanswered)
    }

    func testMidPlaybackDisconnectKeepsLessonPictureClockAndPlayerItem() async throws {
        try await exerciseMidPlaybackCut(silent: false)
    }

    func testMidPlaybackSilentConnectionResumesPictureWithoutUserInput() async throws {
        try await exerciseMidPlaybackCut(silent: true)
    }

    func testMidPlaybackProgressExtendsTheIdleDeadline() async throws {
        try await exerciseMidPlaybackCut(silent: true, paced: true)
    }

    private func exerciseMidPlaybackCut(silent: Bool, paced: Bool = false) async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "test-motion-1080", withExtension: "mp4"))
        let hash = try AppFiles.hash(source)
        let server = try HTTPPlaybackFixtureServer(files: ["/motion.mp4": try Data(contentsOf: source)],
            rangeFaults: [.disconnect(after: 16384)], holdCutIn: 1_048_576..<3_670_016)
        let base = try await server.start()
        defer { server.stop() }
        let asset = AssetReference(driveID: "fixture", itemID: "motion", fileName: "motion.mp4",
            byteSize: hash.size, sha256: hash.sha256, contentType: "video/mp4")
        let duration = try await AVURLAsset(url: source).load(.duration)
        let lesson = MediaRecord(id: "elevitality:lesson:77", title: "Practice",
                                 duration: duration.seconds, status: .ready, asset: asset)
        try fixture.library.install(LibraryCatalog(libraryID: "local:practice", media: [lesson],
            playlists: [PlaylistRecord(id: fixture.playlist, name: "Practice", itemIDs: [lesson.id])]))
        let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("stream"), byteLimit: 1) { _ in
            throw CatalogError.invalid("A stream must not require a complete download")
        }
        var refreshes = 0
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, mediaCache: cache,
            resolveRemote: { base.appendingPathComponent($0.fileName) },
            refreshRemote: { refreshes += 1; return base.appendingPathComponent($0.fileName) }))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let oldKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene), host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        service.surface.frame = host.view.bounds
        host.view.addSubview(service.surface)
        host.view.layoutIfNeeded()
        defer { service.pause(); window.isHidden = true; window.rootViewController = nil; oldKey?.makeKey() }
        var longestGap = 0.0
        defer {
            let counts = server.snapshot()
            print("LESSON_RESUME midplay silent=\(silent) paced=\(paced) gapMs=\(Int(longestGap * 1000)) retryMs=\(Int((counts.retryDelay ?? -1) * 1000)) cut=\(counts.cutOffset ?? -1) refreshes=\(refreshes) ranges=\(counts.starts)")
        }
        service.setAudioOnly(false)
        service.setRepeatMode(.one)
        service.speakerSound = false
        try await until { fixture.downloads.network.isConnected }
        service.start(playlistIDs: [fixture.playlist], at: lesson.id)
        try await until { service.player.timeControlStatus == .playing &&
            (service.debugDisplayedVideoPositionSeconds ?? 0) > 0.12 && server.snapshot().cutOffset != nil }
        let active = try XCTUnwrap(service.player.currentItem)
        let cut = try XCTUnwrap(server.snapshot().cutOffset)
        var lastFrame = service.debugDisplayedVideoPositionSeconds ?? 0
        var lastChange = CACurrentMediaTime()
        server.releaseCut(leaveSocketOpen: silent, pacePrefix: paced)
        try await until {
            let now = CACurrentMediaTime()
            let frame = service.debugDisplayedVideoPositionSeconds ?? 0
            longestGap = max(longestGap, now - lastChange)
            if frame > lastFrame { lastFrame = frame; lastChange = now }
            return service.player.timeControlStatus == .playing && frame > 4.1
        }
        XCTAssertEqual(server.snapshot().stalled, silent ? 1 : 0)
        if silent {
            let delay = try XCTUnwrap(server.snapshot().retryDelay, "The full prefix must arrive before retry")
            XCTAssertLessThan(delay, 1.65, "Restart an interrupted transfer before the slow initial request deadline")
        }
        XCTAssertLessThan(longestGap, 2.5, "A single silent response must not freeze playback until the source watchdog")
        XCTAssertTrue(server.snapshot().starts.contains(cut), "Continue after the last byte received from the original request")
        XCTAssertTrue(service.player.currentItem === active, "A brief outage should not replace the playing decoder")
        XCTAssertGreaterThan(active.currentTime().seconds, 4)
        XCTAssertEqual(service.queue.currentID, lesson.id)
        XCTAssertEqual(refreshes, 0)
    }

    func testBufferedLessonQuicklyResumesSystemPauseButHonorsUserAndInterruption() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = try await courseService(fixture)
        defer { service.pause() }
        let item = try XCTUnwrap(service.player.currentItem)
        let before = item.currentTime().seconds
        let start = CACurrentMediaTime()
        service.player.pause() // AVPlayer stopped, without a user pause command.
        try await until { service.player.timeControlStatus == .playing && item.currentTime().seconds > before + 0.1 }
        let delay = CACurrentMediaTime() - start
        print("LESSON_RESUME bufferedMs=\(Int(delay * 1000))")
        XCTAssertLessThan(delay, 0.9, "Buffered lessons should not wait on an audio-session restart")
        XCTAssertTrue(service.player.currentItem === item)
        service.player.pause()
        try await Task.sleep(for: .milliseconds(90))
        service.pause()
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertEqual(service.player.rate, 0)
        service.play()
        try await until { service.player.timeControlStatus == .playing }
        service.handleInterruption(began: true)
        try await Task.sleep(for: .milliseconds(480))
        service.handleInterruption(began: false, shouldResume: false)
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(service.player.rate, 0)
        XCTAssertFalse(service.wantsToPlay)
    }

    /// Exercise actual range requests, the visible video surface and the default repeat mode.
    /// Delay URL resolution so a cold handoff cannot pass as a prepared one.
    func testHTTPRepeatedLessonSeeksAndReusesThePreparedNextLesson() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        var files: [String: Data] = [:], lessons: [MediaRecord] = []
        for (index, sourceID) in fixture.ids.enumerated() {
            let source = try XCTUnwrap(fixture.savedURLs[sourceID])
            let name = "practice\(index).mp4", hash = try AppFiles.hash(source)
            files["/" + name] = try Data(contentsOf: source)
            let asset = AssetReference(driveID: "fixture", itemID: sourceID, fileName: name,
                byteSize: hash.size, sha256: hash.sha256, contentType: "video/mp4")
            var lesson = MediaRecord(id: "elevitality:lesson:\(index + 1)", title: "Practice \(index)",
                duration: 30, status: .ready, asset: asset)
            lesson.lessonIntro = LessonIntro(sourceSHA256: asset.sha256, endSeconds: index == 0 ? 4.25 : 7.5)
            lessons.append(lesson)
        }
        try fixture.library.install(LibraryCatalog(libraryID: "local:practice", media: lessons,
            playlists: [PlaylistRecord(id: fixture.playlist, name: "Practice", itemIDs: lessons.map(\.id))]))
        let server = try HTTPPlaybackFixtureServer(files: files)
        let base = try await server.start()
        addTeardownBlock { server.stop() }
        let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("stream"), byteLimit: 1) { _ in
            throw CatalogError.invalid("Playback must not wait on a complete download")
        }
        let buffer = PlaybackBuffer()
        var nextResolutions = 0
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, buffer: buffer,
            mediaCache: cache, resolveRemote: { asset in
                if asset.fileName == "practice1.mp4" { nextResolutions += 1 }
                try await Task.sleep(for: .milliseconds(400))
                return base.appendingPathComponent(asset.fileName)
            }))
        service.setAudioOnly(false)
        service.skipLessonIntros = true
        service.setRepeatMode(.one)
        service.speakerSound = false
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let oldKey = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene), host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        service.surface.frame = host.view.bounds
        host.view.addSubview(service.surface)
        host.view.layoutIfNeeded()
        defer { service.pause(); window.isHidden = true; window.rootViewController = nil; oldKey?.makeKey() }
        try await until { fixture.downloads.network.isConnected }
        service.start(playlistIDs: [fixture.playlist], at: lessons[0].id)
        try await until { service.isVideoReady && (service.debugDisplayedVideoPositionSeconds ?? 0) > 4.25 }
        try await until { buffer.nextMediaID != nil }
        let first = try XCTUnwrap(service.player.currentItem)
        let staged = try XCTUnwrap(service.player.items().dropFirst().first)
        let stream = try XCTUnwrap(LessonStream.attached(to: first.asset))
        XCTAssertNotNil(LessonStream.attached(to: staged.asset))
        XCTAssertGreaterThanOrEqual(first.preferredForwardBufferDuration, 20)
        XCTAssertEqual(buffer.nextMediaID, lessons[1].id, "Repeat-one must leave the explicit next lesson ready")
        XCTAssertEqual(service.player.actionAtItemEnd, .pause)
        for forward in [true, false] {
            let target = service.playbackRange.skipping(forward: forward, from: service.clock.position)
            let started = CACurrentMediaTime()
            service.skip(forward: forward)
            XCTAssertEqual(service.clock.position, target, accuracy: 0.05)
            try await until {
                guard let picture = service.debugDisplayedVideoPositionSeconds else { return false }
                return abs(picture - target) < 0.65 && abs(first.currentTime().seconds - target) < 0.65
                    && service.player.timeControlStatus == .playing
            }
            print("LESSON_LATENCY forward=\(forward) pictureMs=\(Int((CACurrentMediaTime() - started) * 1000))")
            XCTAssertTrue(service.player.currentItem === first)
        }
        service.pause()
        var seeks = 0
        service.onPlaybackEvent = { if $0.name == "lessonSeekIssued" { seeks += 1 } }
        for offset in 1...20 { service.seekElapsed(Double(offset)) }
        XCTAssertEqual(service.clock.position, 24.25, accuracy: 0.01)
        try await until { abs(first.currentTime().seconds - 24.25) < 0.1 }
        XCTAssertTrue((1...2).contains(seeks), "Keep only the in-flight seek and the latest target, got \(seeks)")
        try await until { abs((service.debugDisplayedVideoPositionSeconds ?? 0) - 24.25) < 0.15 }
        service.onPlaybackEvent = nil
        // Re-open the same compressed media in a fresh decoder to ensure
        // AVPlayer's own decoded frames cannot hide a second network read.
        let reads = try XCTUnwrap(server.snapshot().rangesByPath["/practice0.mp4"])
        let secondView = stream.makeAsset()
        let duration = try await secondView.load(.duration)
        XCTAssertEqual(duration.seconds, 30, accuracy: 0.1)
        XCTAssertEqual(server.snapshot().rangesByPath["/practice0.mp4"], reads, "Re-reading the lesson header must hit the in-memory window")
        let retainedBytes = await stream.debugRetainedBytes()
        XCTAssertGreaterThan(retainedBytes, 0)
        XCTAssertLessThanOrEqual(retainedBytes, 16 * 1_024 * 1_024)
        XCTAssertFalse(service.wantsToPlay)
        service.play()
        try await until { service.player.timeControlStatus == .playing }
        var repeatedActivations = 0
        service.onPlaybackEvent = { if $0.name == "activationRequested" { repeatedActivations += 1 } }
        XCTAssertEqual(nextResolutions, 1, "Resolve the next URL once before navigation")
        let started = CACurrentMediaTime()
        service.next()
        XCTAssertTrue(service.player.currentItem === staged, "Next should adopt the actual warmed item synchronously")
        try await until { service.isVideoReady && (service.debugDisplayedVideoPositionSeconds ?? 0) >= 7.45 &&
            service.player.timeControlStatus == .playing }
        print("LESSON_LATENCY nextPictureMs=\(Int((CACurrentMediaTime() - started) * 1000)) nextResolutions=\(nextResolutions)")
        XCTAssertEqual(service.queue.currentID, lessons[1].id)
        XCTAssertEqual(nextResolutions, 1, "No fresh URL negotiation on Next")
        XCTAssertEqual(repeatedActivations, 0, "A playing lesson already owns the audio session")
        XCTAssertGreaterThan(server.snapshot().ranges, 0)
        XCTAssertLessThan(try XCTUnwrap(service.player.currentItem).currentTime().seconds, 9)
    }

    func testMultiPageLessonRewindServesFreshDecoderFromMemory() async throws {
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "test-motion-1080", withExtension: "mp4"))
        let bytes = try Data(contentsOf: source)
        XCTAssertGreaterThan(Int64(bytes.count), 6 * LessonByteWindow.pageSize)
        let server = try HTTPPlaybackFixtureServer(files: ["/motion.mp4": bytes])
        let base = try await server.start()
        defer { server.stop() }
        let stream = LessonStream(url: base.appendingPathComponent("motion.mp4"), size: Int64(bytes.count))
        XCTAssertTrue(LessonStream.resolve(url: base.appendingPathComponent("motion.mp4"),
            size: Int64(bytes.count), preparing: stream) === stream)
        XCTAssertFalse(LessonStream.resolve(url: base.appendingPathComponent("changed.mp4"),
            size: Int64(bytes.count), preparing: stream) === stream)
        XCTAssertFalse(LessonStream.resolve(url: base.appendingPathComponent("motion.mp4"),
            size: Int64(bytes.count + 1), preparing: stream) === stream)
        stream.setWindow(active: true)
        func decode(_ position: Double) async throws {
            let reader = AVAssetImageGenerator(asset: stream.makeAsset())
            reader.requestedTimeToleranceBefore = .zero
            reader.requestedTimeToleranceAfter = .zero
            let frame = try await reader.image(at: CMTime(seconds: position, preferredTimescale: 600))
            XCTAssertEqual(frame.actualTime.seconds, position, accuracy: 0.05)
        }
        try await decode(1.25)
        try await decode(4.5)
        let cold = server.snapshot().ranges
        XCTAssertGreaterThan(cold, 1)
        try await decode(1.25)
        let warm = server.snapshot().ranges
        XCTAssertEqual(warm, cold, "Decoded frames cannot be reused across these independent generators")
        print("LESSON_LATENCY multiPageReads=\(cold) additionalReadsOnRewind=\(warm - cold)")
        stream.setWindow(active: false, conservingMemory: true)
        let trimmed = await stream.debugRetainedBytes()
        XCTAssertLessThanOrEqual(trimmed, 1_024 * 1_024)
    }

    func testLessonRangeFailureFallsBackToDirectPlaybackAtTheIntro() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let source = try XCTUnwrap(fixture.savedURLs[fixture.aID])
        let hash = try AppFiles.hash(source)
        let server = try HTTPPlaybackFixtureServer(files: ["/practice.mp4": try Data(contentsOf: source)])
        let base = try await server.start()
        addTeardownBlock { server.stop() }
        // The server reports a different total. Never combine these ranges.
        let asset = AssetReference(driveID: "fixture", itemID: "test", fileName: "practice.mp4",
            byteSize: hash.size + 1, sha256: hash.sha256, contentType: "video/mp4")
        var lesson = MediaRecord(id: "elevitality:lesson:99", title: "Practice",
            duration: 30, status: .ready, asset: asset)
        lesson.lessonIntro = LessonIntro(sourceSHA256: hash.sha256, endSeconds: 4.25)
        try fixture.library.install(LibraryCatalog(libraryID: "local:practice", media: [lesson],
            playlists: [PlaylistRecord(id: fixture.playlist, name: "Practice", itemIDs: [lesson.id])]))
        let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("stream"), byteLimit: 1) { _ in
            throw CatalogError.invalid("No full-file cache")
        }
        var refreshes = 0
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, mediaCache: cache,
            resolveRemote: { base.appendingPathComponent($0.fileName) },
            refreshRemote: { refreshes += 1; return base.appendingPathComponent($0.fileName) }))
        defer { service.pause() }
        service.setAudioOnly(true)
        service.skipLessonIntros = true
        try await until { fixture.downloads.network.isConnected }
        service.start(playlistIDs: [fixture.playlist], at: lesson.id)
        try await until { service.player.timeControlStatus == .playing &&
            (service.player.currentItem?.currentTime().seconds ?? 0) >= 4.25 }
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(service.queue.currentID, lesson.id)
        let item = try XCTUnwrap(service.player.currentItem)
        XCTAssertNil(LessonStream.attached(to: item.asset))
        XCTAssertEqual((item.asset as? AVURLAsset)?.url.host, "localhost")
    }

    func testLessonScrubPreviewsWhileHeldAndCommitsOnlyTheFinalTarget() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = try await courseService(fixture)
        defer { service.pause() }
        let movie = try XCTUnwrap(service.player.currentItem)
        let id = try XCTUnwrap(service.queue.currentID)
        XCTAssertTrue((movie.asset as? AVURLAsset)?.url.isFileURL == true)
        service.setAudioOnly(false)
        try await until { service.player.rate > 0 }
        for offset in 1...120 {
            service.previewLessonSeekElapsed(Double(offset) / 10, mediaID: id)
        }
        try await until { abs(movie.currentTime().seconds - 16.25) < 0.6 }
        XCTAssertTrue(service.wantsToPlay)
        XCTAssertEqual(service.player.rate, 0, "No snippets of audio during a drag")
        service.seekElapsed(17.5)
        try await until { abs(movie.currentTime().seconds - 21.75) < 0.3 && service.player.rate == 1 }
        service.pause()
        service.previewLessonSeekElapsed(22, mediaID: id)
        service.seekElapsed(1.25)
        try await until { abs(movie.currentTime().seconds - 5.5) < 0.1 }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(movie.currentTime().seconds, 5.5, accuracy: 0.1, "Delayed previews must not override release")
        XCTAssertEqual(service.player.rate, 0)
        service.previewLessonSeekElapsed(18, mediaID: id)
        service.next(autoplay: false)
        try await until { !service.isLoading && service.player.currentItem !== movie }
        service.previewLessonSeekElapsed(9, mediaID: id)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try XCTUnwrap(service.player.currentItem).currentTime().seconds, 0, accuracy: 0.1)
        XCTAssertFalse(service.wantsToPlay)
    }

    /// Exercise the same public catalog wire format and saved-media lookup as the app.
    private func courseService(_ fixture: SelectionVideoFixture, stream: Bool = false) async throws -> PlaybackService {
        var lessons: [MediaRecord] = []
        for (index, sourceID) in fixture.ids.enumerated() {
            let id = "elevitality:lesson:\(index + 1)"
            let url = try XCTUnwrap(fixture.savedURLs[sourceID])
            let (_, asset) = try await fixture.downloads.importLocal(url, mediaID: id)
            let item = MediaRecord(id: id, title: "Practice \(index + 1)", creator: "Teacher",
                sourceURL: Elevitality.course.absoluteString + "/categories/1/posts/\(index + 1)",
                duration: 30, status: .ready, asset: asset)
            var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
            if index == 0 { wire["lessonIntro"] = ["sourceSHA256": asset.sha256, "endSeconds": 4.25] }
            lessons.append(try JSONDecoder().decode(MediaRecord.self, from: JSONSerialization.data(withJSONObject: wire)))
        }
        try fixture.library.install(LibraryCatalog(libraryID: "local:practice", media: lessons, playlists: [
            PlaylistRecord(id: fixture.playlist, name: "Practice", itemIDs: lessons.map(\.id))
        ]))
        let service: PlaybackService
        if stream {
            let url = try XCTUnwrap(fixture.savedURLs[fixture.aID])
            for lesson in lessons { fixture.downloads.remove(lesson.id) }
            let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("uncached"), byteLimit: 1) { _ in
                throw CatalogError.invalid("No full-file cache")
            }
            service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
                cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, mediaCache: cache,
                resolveRemote: { _ in url }))
        } else {
            service = fixture.service()
        }
        service.setRepeatMode(.one)
        service.setAudioOnly(true)
        service.start(playlistIDs: [fixture.playlist], at: lessons[0].id)
        try await until { !service.isLoading && service.clock.position > 0.08 &&
            service.player.rate > 0 && (service.player.currentItem?.currentTime().seconds ?? 0) >= 4.2 }
        XCTAssertFalse(service.player.isMuted)
        XCTAssertFalse(service.audioEngineRunning, "Lesson playback must have only one audio clock")
        return service
    }

    func testStreamedLessonUsesTrimOnStartAndRepeatAndSupportsFullRecording() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = try await courseService(fixture, stream: true)
        defer { service.pause(); service.skipLessonIntros = true }
        let movie = try XCTUnwrap(service.player.currentItem)
        XCTAssertGreaterThanOrEqual(movie.currentTime().seconds, 4.2)
        service.setAudioOnly(false)
        try await until { service.player.rate > 0 }
        let hold = try XCTUnwrap(service.beginFastForward(for: "elevitality:lesson:1"))
        XCTAssertEqual(service.player.rate, 2)
        service.setAudioOnly(true)
        service.endFastForward(hold)
        XCTAssertEqual(service.player.rate, 1)
        service.seek(29.55)
        try await until { service.clock.position >= 4.2 && service.clock.position < 7 && service.player.rate > 0 }
        XCTAssertEqual(service.queue.currentID, "elevitality:lesson:1")
        service.pause()
        service.skipLessonIntros = false
        service.seekElapsed(0)
        try await until { (service.player.currentItem?.currentTime().seconds ?? 100) < 0.1 }
        XCTAssertFalse(service.wantsToPlay)
        service.skipLessonIntros = true
        try await until { abs((service.player.currentItem?.currentTime().seconds ?? 0) - 4.25) < 0.1 }
        XCTAssertFalse(service.wantsToPlay)
    }

    func testDownloadedLessonRepeatsAtMeasuredStartAndAudioSkipsStayOnCurrentTrack() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = try await courseService(fixture)
        defer { service.pause() }
        service.seek(29.55)
        let movie = try XCTUnwrap(service.player.currentItem)
        XCTAssertTrue((movie.asset as? AVURLAsset)?.url.isFileURL == true)
        try await until { service.clock.position >= 4.2 && service.clock.position < 7 &&
            movie.currentTime().seconds >= 4.2 && movie.currentTime().seconds < 7 && service.player.rate > 0 }
        XCTAssertTrue(service.player.currentItem === movie)
        service.pause()
        let before = service.clock.position
        service.skip(forward: true)
        XCTAssertEqual(service.clock.position, before + 10, accuracy: 0.1)
        service.skip(forward: false)
        XCTAssertEqual(service.clock.position, before, accuracy: 0.1)
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertEqual(service.queue.currentID, "elevitality:lesson:1")

        // A background course refresh can arrive after the listener chose a
        // downloaded lesson. Apply its timing without restarting paused audio.
        let catalog = fixture.library.catalog
        var refreshed = catalog.media
        refreshed[0].lessonIntro = LessonIntro(sourceSHA256: try XCTUnwrap(refreshed[0].asset?.sha256), endSeconds: 9)
        try fixture.library.install(LibraryCatalog(libraryID: catalog.libraryID, media: refreshed, playlists: catalog.playlists))
        service.catalogDidUpdate()
        XCTAssertEqual(service.clock.position, 9, accuracy: 0.1)
        XCTAssertFalse(service.wantsToPlay)
        service.seekElapsed(3)
        service.catalogDidUpdate()
        XCTAssertEqual(service.clock.position, 12, accuracy: 0.1)
    }

    func testAudioModeClaimsNowPlayingAndAdvertisesLessonTransport() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = try await courseService(fixture)
        defer { service.pause() }
        let session = AVAudioSession.sharedInstance()
        XCTAssertEqual(session.category, .playback)
        XCTAssertFalse(session.categoryOptions.contains(.mixWithOthers))
        let commands = MPRemoteCommandCenter.shared()
        XCTAssertTrue(commands.skipBackwardCommand.isEnabled && commands.skipForwardCommand.isEnabled)
        XCTAssertEqual(commands.skipBackwardCommand.preferredIntervals.first?.intValue, 10)
        XCTAssertEqual(commands.skipForwardCommand.preferredIntervals.first?.intValue, 10)
        XCTAssertTrue(commands.previousTrackCommand.isEnabled && commands.nextTrackCommand.isEnabled)
        XCTAssertTrue(commands.changePlaybackPositionCommand.isEnabled)
        service.pause()
        let info = try XCTUnwrap(MPNowPlayingInfoCenter.default().nowPlayingInfo)
        XCTAssertEqual(info[MPMediaItemPropertyTitle] as? String, "Practice 1")
        XCTAssertEqual(info[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertEqual(try XCTUnwrap(info[MPMediaItemPropertyPlaybackDuration] as? Double), 25.75, accuracy: 0.2)
    }

    func testLessonPiPSeeksTenSecondsAndPreservesPauseAndIntro() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = try await courseService(fixture)
        service.pause()
        let first = service.queue.currentID, start = service.clock.position
        XCTAssertGreaterThanOrEqual(start, 4.2)
        var completions = 0
        service.handlePiPSkip(10) { completions += 1 }
        try await until { completions == 1 }
        XCTAssertEqual(service.queue.currentID, first)
        XCTAssertEqual(service.clock.position, start + 10, accuracy: 0.2)
        service.handlePiPSkip(-10) { completions += 1 }
        try await until { completions == 2 }
        XCTAssertEqual(service.clock.position, start, accuracy: 0.2)
        service.handlePiPSkip(-10) { completions += 1 }
        try await until { completions == 3 }
        XCTAssertEqual(service.clock.position, 4.25, accuracy: 0.1)
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertEqual(service.queue.currentID, first)
        service.next()
        try await until { !service.isLoading && service.clock.position > 0.05 }
        XCTAssertEqual(service.queue.currentID, "elevitality:lesson:2")
        XCTAssertLessThan(service.clock.position, 2, "A lesson with a different opening must start intact")
        service.previous()
        try await until { !service.isLoading && service.clock.position > 0.05 }
        XCTAssertEqual(service.queue.currentID, first)
        XCTAssertGreaterThanOrEqual(service.clock.position, 4.2)
        service.pause()
    }

    func testHoldChangesActualMovieRateAndCannotLeakToPauseOrNextClip() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = fixture.service()
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { !service.isLoading && service.player.rate > 0 && service.clock.position > 0.3 }
        let movie = try XCTUnwrap(service.player.currentItem)
        let first = try XCTUnwrap(service.beginFastForward(for: fixture.aID))
        try await until { service.player.rate == 2 && service.player.timeControlStatus == .playing }
        XCTAssertFalse(service.player.isMuted)
        let start = movie.currentTime().seconds, wall = CACurrentMediaTime()
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertGreaterThan((movie.currentTime().seconds - start) / (CACurrentMediaTime() - wall), 1.55)
        service.endFastForward(first)
        XCTAssertEqual(service.player.rate, 1)
        XCTAssertTrue(service.player.currentItem === movie)
        let second = try XCTUnwrap(service.beginFastForward(for: fixture.aID))
        service.endFastForward(first)
        XCTAssertEqual(service.player.rate, 2, "An old gesture cannot release the new hold")
        service.pause()
        service.endFastForward(second)
        XCTAssertFalse(service.isFastForwarding)
        XCTAssertEqual(service.player.rate, 0)
        XCTAssertNil(service.beginFastForward(for: fixture.aID))
        service.play()
        try await until { service.player.rate == 1 }
        let third = try XCTUnwrap(service.beginFastForward(for: fixture.aID))
        service.next()
        try await until { !service.isLoading && service.player.rate > 0 && service.clock.position > 0.2 }
        service.endFastForward(third)
        XCTAssertEqual(service.queue.currentID, fixture.bID)
        XCTAssertFalse(service.isFastForwarding)
        XCTAssertLessThan(service.player.rate, 1.25)
        service.pause()
    }

    func testRegularSkipNavigatesButDoubleTapSeeksInPlace() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = fixture.service()
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { !service.isLoading && service.clock.position > 0.1 }
        service.pause()
        let before = service.clock.position
        service.seekTenSeconds(forward: true)
        XCTAssertEqual(service.clock.position, before + 10, accuracy: 0.1)
        XCTAssertEqual(service.queue.currentID, fixture.aID)
        service.setAudioOnly(true)
        service.skip(forward: true)
        try await until { service.queue.currentID == fixture.bID && !service.isLoading }
        service.skip(forward: false)
        try await until { service.queue.currentID == fixture.aID && !service.isLoading }
        XCTAssertFalse(service.wantsToPlay)
    }

    func testNativePlayableSavedVideoSurvivesPCMPreparationRejection() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        var attempts = 0
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {},
            preparePCM: { _, _, _, _ in attempts += 1; throw ContinuousPCMDecoder.Failure.unsupportedPCM }))
        service.speakerSound = false
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { service.player.currentItem?.status == .readyToPlay && service.player.rate > 0 && service.clock.position > 0.1 }
        XCTAssertEqual(service.queue.currentID, fixture.aID)
        XCTAssertNil(service.message)
        XCTAssertFalse(service.player.isMuted)
        XCTAssertFalse(service.audioEngineRunning)
        XCTAssertEqual(attempts, 1)
        service.pause()
    }

    func testNaturalSuccessorFailureBeforeAdoptionRecoversThatVideoAtItsOwnPosition() async throws {
        let fixture = try await SelectionVideoFixture(test: self, shortLoopFixture: true)
        defer { fixture.remove() }
        let audio = ContinuousAudioPlayer()
        let service = fixture.service(continuousAudio: audio)
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { service.audioSnapshot.frame > 2400 && audio.entry(for: fixture.bID) != nil }
        let a = try XCTUnwrap(audio.entry(for: fixture.aID))
        let b = try XCTUnwrap(audio.entry(for: fixture.bID))
        service.shouldDebugDeferAudioVisit = { _ in true }
        audio.suspend(); audio.graph.engine.stop()
        try audio.graph.engine.enableManualRenderingMode(.offline, format: audio.graph.format, maximumFrameCount: 32)
        audio.follow(from: fixture.aID, to: fixture.bID)
        XCTAssertTrue(audio.select(id: fixture.aID, position: Double(a.frames - 1) / 48_000))
        try audio.setPlaying(true)
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.graph.format, frameCapacity: 32))
        XCTAssertEqual(try audio.graph.engine.renderOffline(3, to: output), .success)
        XCTAssertEqual(audio.snapshot.token, b.token)
        XCTAssertEqual(service.queue.currentID, fixture.aID, "Hold the service before adoption")
        service.handleDecodeFailure(token: b.token)
        XCTAssertEqual(service.queue.currentID, fixture.bID, "Recover the failed rendered successor, never preceding A")
        XCTAssertLessThan(service.clock.position, 0.1)
        XCTAssertEqual(try audio.graph.engine.renderOffline(1, to: output), .success)
        audio.graph.engine.stop(); audio.graph.engine.disableManualRenderingMode()
        service.shouldDebugDeferAudioVisit = nil
        try await until { service.player.currentItem?.status == .readyToPlay && service.player.rate > 0 }
        XCTAssertFalse(service.player.isMuted)
        XCTAssertEqual(service.previousID, fixture.aID)
        XCTAssertNil(service.message)
        service.pause()
    }

    func testKnownNativeSourceCannotBePreparedAgainByRepeatOneWarmup() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let audio = ContinuousAudioPlayer()
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, continuousAudio: audio,
            preparePCM: { _, _, _, _ in throw ContinuousPCMDecoder.Failure.unsupportedPCM }))
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { service.player.rate > 0 && service.clock.position > 0.1 }
        service.cycleRepeat(); service.cycleRepeat()
        try await until { audio.entry(for: fixture.bID) != nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(audio.entry(for: fixture.aID), "Repeat-one must not re-admit a rejected PCM source")
        XCTAssertFalse(service.player.isMuted)
        XCTAssertEqual(service.queue.repeatMode, .one)
        service.pause()
    }

    func testPauseDuringPCMRejectionSurvivesNativeRecovery() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        var entered = false, released = false
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {},
            preparePCM: { _, _, _, _ in
                entered = true
                while !released { try await Task.sleep(for: .milliseconds(5)) }
                throw ContinuousPCMDecoder.Failure.unsupportedPCM
            }))
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { entered }
        service.pause(); released = true
        try await until { service.player.currentItem?.status == .readyToPlay }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(service.queue.currentID, fixture.aID)
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertEqual(service.player.rate, 0)
        XCTAssertFalse(service.audioEngineRunning)
        XCTAssertNil(service.message)
    }

    func testPiPSkipNavigatesHistoryAndOverridesRepeatOneWithoutTenSecondSeek() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = fixture.service()
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { service.audioSnapshot.frame > 2400 && !service.isLoading }
        service.cycleRepeat(); service.cycleRepeat()
        XCTAssertEqual(service.queue.repeatMode, .one)
        var completions = 0
        service.handlePiPSkip(10) { completions += 1 }
        try await until { service.queue.currentID == fixture.bID && !service.isLoading && completions == 1 }
        XCTAssertLessThan(service.clock.position, 2)
        service.handlePiPSkip(-10) { completions += 1 }
        try await until { service.queue.currentID == fixture.aID && !service.isLoading && completions == 2 }
        XCTAssertLessThan(service.clock.position, 2)
        XCTAssertEqual(service.queue.repeatMode, .one)
        service.pause()
    }

    func testPiPSkipKeepsPausedStateAndAlwaysCompletesAtQueueEdges() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = fixture.service()
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { service.audioSnapshot.frame > 2400 && !service.isLoading }
        service.pause()
        var completions = 0
        service.handlePiPSkip(10) { completions += 1 }
        try await until { service.queue.currentID == fixture.bID && completions == 1 }
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertEqual(service.player.rate, 0)
        service.handlePiPSkip(10) { completions += 1 }
        service.handlePiPSkip(0) { completions += 1 }
        service.handlePiPSkip(.nan) { completions += 1 }
        try await until { completions == 4 }
        XCTAssertEqual(service.queue.currentID, fixture.bID)
        XCTAssertFalse(service.wantsToPlay)
    }

    func testColdRemoteResolutionFailureRefreshesOnceAndPlaysChosenVideo() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let source = try XCTUnwrap(fixture.savedURLs[fixture.aID])
        let hash = try AppFiles.hash(source)
        let original = fixture.temporary.appendingPathComponent("cold-resolution-original.mp4")
        try FileManager.default.copyItem(at: source, to: original)
        fixture.downloads.remove(fixture.aID)
        let asset = AssetReference(driveID: "synthetic", itemID: fixture.aID, fileName: "original.mp4",
            byteSize: hash.size, sha256: hash.sha256, contentType: "video/mp4")
        try fixture.library.install(LibraryCatalog(libraryID: "local:cold-resolution", media: [
            MediaRecord(id: fixture.aID, title: "Synthetic cold resolution", duration: 30, status: .ready, asset: asset)
        ], playlists: [PlaylistRecord(id: fixture.playlist, name: "Synthetic", itemIDs: [fixture.aID])]))
        let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("no-cold-cache"), byteLimit: 1) { _ in
            throw CatalogError.invalid("Whole-file warming is optional")
        }
        var ordinary = 0, refreshed = 0
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, mediaCache: cache,
            resolveRemote: { _ in
                ordinary += 1
                if ordinary == 1 { throw URLError(.networkConnectionLost) }
                return original
            },
            refreshRemote: { _ in refreshed += 1; return original }))
        service.setAudioOnly(false)
        service.speakerSound = false
        service.automaticPiP = false
        try await until { fixture.downloads.network.isConnected }
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        // A returned bad URL already has coverage below. This error happens before
        // an AVPlayerItem exists, so recovery must also cover cold source resolution.
        try await until {
            service.message != nil || (service.player.currentItem?.status == .readyToPlay
                && service.player.rate > 0 && service.clock.position > 0.1)
        }
        XCTAssertEqual(service.queue.currentID, fixture.aID)
        XCTAssertEqual(ordinary, 1)
        XCTAssertEqual(refreshed, 1, "A cold transient failure must request one fresh source URL")
        XCTAssertNil(service.message, "Recoverable source resolution must not raise a preparation alert")
        XCTAssertEqual(service.player.currentItem?.status, .readyToPlay)
        XCTAssertGreaterThan(service.player.rate, 0)
        XCTAssertGreaterThan(service.clock.position, 0.1)
        XCTAssertTrue(service.wantsToPlay)
        service.pause()
    }

    func testColdRemoteResolutionRetriesOnlyOnceForTransientErrorsAndNeverForPermanentErrors() async throws {
        let cases: [(name: String, error: Error, expectedFresh: Int)] = [
            ("transient exhausted", URLError(.networkConnectionLost), 1),
            ("permanent", AppError.message("Synthetic permanent source failure"), 0)
        ]
        for control in cases {
            let fixture = try await SelectionVideoFixture(test: self)
            defer { fixture.remove() }
            let source = try XCTUnwrap(fixture.savedURLs[fixture.aID])
            let hash = try AppFiles.hash(source)
            fixture.downloads.remove(fixture.aID)
            let asset = AssetReference(driveID: "synthetic", itemID: fixture.aID, fileName: "original.mp4",
                byteSize: hash.size, sha256: hash.sha256, contentType: "video/mp4")
            try fixture.library.install(LibraryCatalog(libraryID: "local:cold-resolution-control", media: [
                MediaRecord(id: fixture.aID, title: "Synthetic cold failure", duration: 30, status: .ready, asset: asset)
            ], playlists: [PlaylistRecord(id: fixture.playlist, name: "Synthetic", itemIDs: [fixture.aID])]))
            let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("no-control-cache"), byteLimit: 1) { _ in
                throw CatalogError.invalid("Whole-file warming is optional")
            }
            var ordinary = 0, refreshed = 0
            let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
                cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, mediaCache: cache,
                resolveRemote: { _ in ordinary += 1; throw control.error },
                refreshRemote: { _ in refreshed += 1; throw URLError(.networkConnectionLost) }))
            try await until { fixture.downloads.network.isConnected }
            service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
            try await until { !service.isLoading && service.message != nil }
            XCTAssertEqual(service.queue.currentID, fixture.aID, control.name)
            XCTAssertEqual(ordinary, 1, control.name)
            XCTAssertEqual(refreshed, control.expectedFresh, control.name)
            XCTAssertFalse(service.wantsToPlay, control.name)
            XCTAssertFalse(service.audioEngineRunning, control.name)
            XCTAssertNil(service.player.currentItem, control.name)
            XCTAssertNotNil(service.message, control.name)
            try await fixture.close()
        }
    }

    func testPendingColdRemoteRefreshHonorsPause() async throws {
        try await assertPendingColdRemoteRefresh(supersedesSelection: false)
    }

    func testPendingColdRemoteRefreshCannotReplaceSupersedingSelection() async throws {
        try await assertPendingColdRemoteRefresh(supersedesSelection: true)
    }

    private func assertPendingColdRemoteRefresh(supersedesSelection: Bool) async throws {
        print("ColdSourceIntentControl schema=1 replacement=\(supersedesSelection) phase=1")
        let fixture = try await SelectionVideoFixture(test: self)
        defer {
            print("ColdSourceIntentControl schema=1 replacement=\(supersedesSelection) phase=6")
            fixture.remove()
        }
        print("ColdSourceIntentControl schema=1 replacement=\(supersedesSelection) phase=2")
        let source = try XCTUnwrap(fixture.savedURLs[fixture.aID])
        let savedB = try XCTUnwrap(fixture.savedURLs[fixture.bID])
        let savedBAsset = try XCTUnwrap(fixture.downloads.records[fixture.bID]?.asset)
        let hash = try AppFiles.hash(source)
        let original = fixture.temporary.appendingPathComponent("pending-refresh-original.mp4")
        try FileManager.default.copyItem(at: source, to: original)
        fixture.downloads.remove(fixture.aID)
        let asset = AssetReference(driveID: "synthetic", itemID: fixture.aID, fileName: "original.mp4",
            byteSize: hash.size, sha256: hash.sha256, contentType: "video/mp4")
        let replacementPlaylist = fixture.playlist + "-replacement"
        try fixture.library.install(LibraryCatalog(libraryID: "local:pending-cold-resolution", media: [
            MediaRecord(id: fixture.aID, title: "Synthetic pending refresh", duration: 30, status: .ready, asset: asset),
            MediaRecord(id: fixture.bID, title: "Synthetic Saved replacement", duration: 30,
                status: .ready, asset: savedBAsset)
        ], playlists: [
            PlaylistRecord(id: fixture.playlist, name: "Pending", itemIDs: [fixture.aID]),
            PlaylistRecord(id: replacementPlaylist, name: "Replacement", itemIDs: [fixture.bID])
        ]))
        let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("no-pending-cache"), byteLimit: 1) { _ in
            throw CatalogError.invalid("Whole-file warming is optional")
        }
        var ordinary = 0, refreshed = 0, freshReturned = false
        var pending: CheckedContinuation<URL, Error>?
        defer { pending?.resume(throwing: CancellationError()) }
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, mediaCache: cache,
            resolveRemote: { _ in ordinary += 1; throw URLError(.networkConnectionLost) },
            refreshRemote: { _ in
                refreshed += 1
                // Deliberately return late even if the requesting task is cancelled.
                let url: URL = try await withCheckedThrowingContinuation { pending = $0 }
                freshReturned = true
                return url
            }))
        service.setAudioOnly(false)
        service.speakerSound = false
        service.automaticPiP = false
        service.isInteractingWithFeed = true
        try await until { fixture.downloads.network.isConnected }
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { pending != nil || service.message != nil }
        guard pending != nil else {
            XCTFail("The transient failure must reach the held fresh resolution")
            throw CatalogError.invalid("Fresh source resolution was never requested")
        }
        print("ColdSourceIntentControl schema=1 replacement=\(supersedesSelection) phase=3")
        XCTAssertNil(service.message)
        if supersedesSelection {
            service.start(playlistIDs: [replacementPlaylist], at: fixture.bID)
        } else {
            service.pause()
        }
        let release = try XCTUnwrap(pending)
        pending = nil
        release.resume(returning: original)
        print("ColdSourceIntentControl schema=1 replacement=\(supersedesSelection) phase=4")
        try await until {
            freshReturned && service.player.currentItem?.status == .readyToPlay
                && (supersedesSelection ? service.audioSnapshot.frame > 2_400 : !service.isLoading)
        }
        XCTAssertEqual(ordinary, 1)
        XCTAssertEqual(refreshed, 1)
        XCTAssertNil(service.message)
        if supersedesSelection {
            XCTAssertEqual(service.queue.currentID, fixture.bID)
            XCTAssertEqual((service.player.currentItem?.asset as? AVURLAsset)?.url, savedB)
            XCTAssertTrue(service.wantsToPlay)
            XCTAssertTrue(service.audioEngineRunning)
            XCTAssertGreaterThan(service.audioSnapshot.frame, 2_400)
        } else {
            XCTAssertEqual(service.queue.currentID, fixture.aID)
            XCTAssertFalse(service.wantsToPlay)
            XCTAssertFalse(service.audioEngineRunning)
            XCTAssertEqual(service.player.rate, 0)
        }
        print("ColdSourceIntentControl schema=1 replacement=\(supersedesSelection) phase=5")
    }

    func testFailedRemoteItemUsesFreshResolverOnceAndKeepsChosenVideo() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let source = try XCTUnwrap(fixture.savedURLs[fixture.aID])
        let hash = try AppFiles.hash(source)
        let invalid = fixture.temporary.appendingPathComponent("expired-link-response.mp4")
        try Data("Synthetic expired-link response".utf8).write(to: invalid)
        let asset = AssetReference(driveID: "synthetic", itemID: fixture.aID, fileName: "original.mp4",
            byteSize: hash.size, sha256: hash.sha256, contentType: "video/mp4")
        // Keep a valid standalone file while removing the fixture's Saved record.
        let original = fixture.temporary.appendingPathComponent("valid-original.mp4")
        try FileManager.default.copyItem(at: source, to: original)
        fixture.downloads.remove(fixture.aID)
        try fixture.library.install(LibraryCatalog(libraryID: "local:expired-link", media: [
            MediaRecord(id: fixture.aID, title: "Synthetic expired link", duration: 30, status: .ready, asset: asset)
        ], playlists: [PlaylistRecord(id: fixture.playlist, name: "Synthetic", itemIDs: [fixture.aID])]))
        let cache = try PlaybackMediaCache(directory: fixture.temporary.appendingPathComponent("no-cache"), byteLimit: 1) { _ in
            throw CatalogError.invalid("Whole-file warming is optional")
        }
        var ordinary = 0, refreshed = 0
        let service = fixture.own(PlaybackService(library: fixture.library, downloads: fixture.downloads,
            cloud: fixture.cloud, bookmarkURL: fixture.bookmark, activateSession: {}, mediaCache: cache,
            resolveRemote: { _ in ordinary += 1; return invalid },
            refreshRemote: { _ in refreshed += 1; return original }))
        try await until { fixture.downloads.network.isConnected }
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { refreshed == 1 && service.player.rate > 0 && service.clock.position > 0.1 }
        XCTAssertEqual(service.queue.currentID, fixture.aID)
        XCTAssertEqual(ordinary, 1)
        XCTAssertEqual(refreshed, 1)
        XCTAssertNil(service.message)
        service.pause()
    }

    func testStoppedEstablishedVideoRecoversWhilePCMContinues() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let audio = ContinuousAudioPlayer()
        let service = fixture.service(continuousAudio: audio)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.frame = scene.coordinateSpace.bounds
        window.windowLevel = .alert + 1
        window.rootViewController = host
        window.makeKeyAndVisible()
        service.surface.frame = host.view.bounds
        service.surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.addSubview(service.surface)
        host.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until {
            service.isVideoReady && service.submittedVideoFrameCount >= 3
                && service.audioSnapshot.frame > 12_000 && service.debugDisplayedVideoPositionSeconds != nil
        }
        let before = service.audioSnapshot
        let control = audio.playbackControlRevision
        let graph = audio.graph
        let item = try XCTUnwrap(service.player.currentItem)
        let originalOutput = try XCTUnwrap(item.outputs.first)
        let displayedPosition = try XCTUnwrap(service.debugDisplayedVideoPositionSeconds)
        // Reproduce a video-only stop after startup has already shown moving frames.
        // Audio remains on the real production PCM engine throughout this test.
        service.player.pause()
        let stoppedFrames = service.submittedVideoFrameCount
        defer {
            print("EstablishedVideoRecovery videoFrames=\(service.submittedVideoFrameCount - stoppedFrames) lastVideoPTS=\(service.videoFramePositionSeconds ?? -1) nativePosition=\(service.player.currentTime().seconds) audioFrames=\(service.audioSnapshot.frame - before.frame) outputReplaced=\(item.outputs.first !== originalOutput)")
            service.pause()
        }
        try await until {
            service.submittedVideoFrameCount >= stoppedFrames + 4 && item.outputs.first !== originalOutput
                && (service.debugDisplayedVideoPositionSeconds ?? 0) > displayedPosition + 0.25
        }
        let after = service.audioSnapshot
        XCTAssertEqual(service.queue.currentID, fixture.aID)
        XCTAssertEqual(after.token, before.token)
        XCTAssertEqual(after.visit, before.visit)
        XCTAssertEqual(after.selectionVersion, before.selectionVersion)
        XCTAssertEqual(after.underrunFrames, before.underrunFrames)
        XCTAssertTrue(audio.graph === graph)
        XCTAssertEqual(audio.playbackControlRevision, control, "Video recovery must not stop or restart the audio graph")
        XCTAssertTrue(service.player.currentItem === item)
        XCTAssertEqual(item.outputs.count, 1)
        XCTAssertGreaterThan(after.frame, before.frame + 12_000)
        XCTAssertTrue(service.wantsToPlay)
        XCTAssertTrue(service.audioEngineRunning)
        XCTAssertNil(service.message)
    }


    func testStoppedInitialVideoClockRecoversWithoutSkippingTheSelection() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let service = fixture.service()
        service.isInteractingWithFeed = true
        var stoppedInitialStart = false
        service.onDebugVideoRateHandoff = { [weak service] event in
            if event.cause == .initialReady && !stoppedInitialStart {
                stoppedInitialStart = true
                service?.player.pause()
            }
        }
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { stoppedInitialStart && service.audioSnapshot.frame > 12_000 }
        try await until {
            service.isVideoReady && service.player.rate > 0 && service.submittedVideoFrameCount >= 4
                && (service.videoFramePositionSeconds ?? 0) > 0.25
        }
        XCTAssertEqual(service.queue.currentID, fixture.aID)
        XCTAssertTrue(service.wantsToPlay)
        XCTAssertTrue(service.audioEngineRunning)
        XCTAssertNil(service.message)
        service.onDebugVideoRateHandoff = nil
        service.pause()
    }

    func testUnexpectedAudioEngineStopRecoversSameClipAndRespectsPause() async throws {
        let fixture = try await SelectionVideoFixture(test: self)
        defer { fixture.remove() }
        let audio = ContinuousAudioPlayer()
        let service = fixture.service(continuousAudio: audio)
        service.isInteractingWithFeed = true
        service.start(playlistIDs: [fixture.playlist], at: fixture.aID)
        try await until { service.audioSnapshot.frame > 12_000 && service.isVideoReady }
        let before = service.audioSnapshot
        audio.graph.engine.stop()
        XCTAssertFalse(service.audioEngineRunning)
        try await until { service.audioEngineRunning && service.audioSnapshot.frame > before.frame + 12_000 }
        XCTAssertEqual(service.audioSnapshot.token, before.token)
        XCTAssertEqual(service.audioSnapshot.visit, before.visit)
        XCTAssertEqual(service.queue.currentID, fixture.aID)
        XCTAssertTrue(service.wantsToPlay)
        XCTAssertNil(service.message)
        audio.graph.engine.stop()
        service.pause()
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertFalse(service.wantsToPlay)
        XCTAssertFalse(service.audioEngineRunning, "Recovery must never override explicit Pause")
    }


    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "Phone playback ownership/recovery condition did not finish")
        if !condition() { throw CatalogError.invalid("Synthetic phone playback regression timed out") }
    }
}
