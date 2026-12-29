import AVFoundation
import XCTest

final class PlayerShellTests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor
    func testCourseSectionsAndOfflineSelectionKeepWebLessonsOutOfDownloads() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let fixture = #"""
        {"schemaVersion":1,"libraryId":"test","updatedAt":"2026-01-15T00:00:00Z","media":[
        {"id":"elevitality:lesson:42","title":"Sample talk | 2026-01-15","creator":"Example series","sourceURL":"https://www.elevitality.com/products/elevitality-master-your-mind/categories/12/posts/42","duration":50,"kind":"video","status":"ready","asset":{"driveId":"fixture","itemId":"video","fileName":"video.mp4","byteSize":20,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","contentType":"video/mp4"}},
        {"id":"elevitality:lesson:43","title":"Online session","creator":"Example series","sourceURL":"https://www.elevitality.com/products/elevitality-master-your-mind/categories/12/posts/43","duration":0,"kind":"video","status":"unavailable"}],
        "playlists":[{"id":"elevitality:section:12","name":"Example series","itemIds":["elevitality:lesson:42","elevitality:lesson:43"]}]}
        """#
        app.launchEnvironment["COURSE_TEST_CATALOG"] = Data(fixture.utf8).base64EncodedString()
        app.launch()
        let tab = app.buttons["tab.elevitality"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        tab.tap()
        let section = app.descendants(matching: .any)["elevitality.section.elevitality:section:12"].firstMatch
        XCTAssertTrue(section.waitForExistence(timeout: 8))
        section.tap()
        let ready = app.buttons["elevitality.lesson.elevitality:lesson:42"]
        let online = app.buttons["elevitality.lesson.elevitality:lesson:43"]
        XCTAssertTrue(ready.waitForExistence(timeout: 8))
        XCTAssertTrue(ready.label.contains("2026-01-15"))
        XCTAssertTrue(online.isEnabled)
        app.buttons["elevitality.select"].tap()
        let save = app.buttons["elevitality.saveSelected"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        XCTAssertFalse(online.isEnabled)
        ready.tap()
        XCTAssertTrue(save.isEnabled)
        XCTAssertTrue(save.label.contains("1"))
        app.buttons["elevitality.select"].tap()
        app.buttons["tab.downloads"].tap()
        tab.tap()
        XCTAssertTrue(online.waitForExistence(timeout: 5))
        XCTAssertTrue(online.isEnabled)
    }

    @MainActor
    func testColdLaunchClearsSelectionAndBackgroundReturnKeepsIt() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let id = UUID().uuidString
        let title = "Session test " + id
        app.launchEnvironment["SESSION_TEST_MOVIE_ID"] = id
        let movie = try await sessionMovie(title: title)
        app.launchEnvironment["SESSION_TEST_MOVIE_DATA"] = movie.base64EncodedString()
        app.launch()
        // Opening Player explicitly selects video even if a prior run used Audio only.
        app.buttons["tab.player"].tap()
        app.buttons["tab.downloads"].tap()
        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 15))
        saved.tap()
        let slider = app.sliders["Playback position"]
        let elapsed = app.staticTexts["playback.elapsed"]
        XCTAssertTrue(elapsed.waitForExistence(timeout: 10))
        let initialSeconds = try XCTUnwrap(playbackSeconds(elapsed.label))
        let minimumPlayingSeconds = max(13, initialSeconds + 2)
        let advancing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let seconds = self.playbackSeconds(elapsed.label) else { return false }
            return seconds >= minimumPlayingSeconds
        }, object: nil)
        await fulfillment(of: [advancing], timeout: 18)
        let playingSeconds = try XCTUnwrap(playbackSeconds(elapsed.label))
        XCTAssertGreaterThanOrEqual(playingSeconds, minimumPlayingSeconds, "The imported movie must actually play before testing its session.")
        app.buttons["tab.library"].tap()
        let pause = app.buttons["Pause"]
        XCTAssertTrue(pause.waitForExistence(timeout: 10))
        pause.tap()
        XCTAssertTrue(app.buttons["Play"].waitForExistence(timeout: 5))
        app.buttons["Open current video"].tap()
        XCTAssertTrue(elapsed.waitForExistence(timeout: 10))
        let pausedSeconds = try XCTUnwrap(playbackSeconds(elapsed.label))
        XCTAssertGreaterThanOrEqual(pausedSeconds, playingSeconds)
        XCTAssertLessThan(pausedSeconds, 30, "The app must pause mid-clip before going Home.")
        let pausedThumb = slider.normalizedSliderPosition

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended)
        // A running playhead would advance by at least two displayed seconds here.
        try await Task.sleep(for: .seconds(2))
        app.activate()
        XCTAssertTrue(elapsed.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[title].exists)
        let returnedSeconds = try XCTUnwrap(playbackSeconds(elapsed.label))
        print("SESSION_PLAYHEAD first=\(initialSeconds) playing=\(playingSeconds) paused=\(pausedSeconds) foreground=\(returnedSeconds)")
        XCTAssertEqual(returnedSeconds, pausedSeconds, "The same clip must stay paused at the same elapsed time across Home.")
        XCTAssertEqual(slider.normalizedSliderPosition, pausedThumb, accuracy: 0.01,
                       "Returning to a paused clip must preserve its playhead within the slider's resolution.")

        app.terminate()
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
        app.launchEnvironment.removeValue(forKey: "SESSION_TEST_MOVIE_ID")
        app.launchEnvironment.removeValue(forKey: "SESSION_TEST_MOVIE_DATA")
        app.launch()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Open current video"].exists)
        app.buttons["tab.player"].tap()
        XCTAssertTrue(app.buttons["Open Library"].waitForExistence(timeout: 10), "A new process must have no selected clip.")
        app.buttons["tab.downloads"].tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "The offline copy must outlive the playback session.")
    }

    @MainActor
    func testClearDisplayHidesOverlayAndTabBarAndExitsCleanly() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let id = UUID().uuidString
        let title = "Session test " + id
        app.launchEnvironment["SESSION_TEST_MOVIE_ID"] = id
        let movie = try await sessionMovie(title: title)
        app.launchEnvironment["SESSION_TEST_MOVIE_DATA"] = movie.base64EncodedString()
        app.launch()

        app.buttons["tab.player"].tap()
        app.buttons["tab.downloads"].tap()
        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 15))
        saved.tap()

        let clearButton = app.buttons["player.clearDisplay"]
        let exitButton = app.buttons["player.exitClearDisplay"]
        let slider = app.sliders["Playback position"]
        let libraryTab = app.buttons["tab.library"]
        let loopOneButton = app.buttons["Loop one"]
        XCTAssertTrue(clearButton.waitForExistence(timeout: 10))
        XCTAssertTrue(slider.exists)
        XCTAssertTrue(libraryTab.exists)
        XCTAssertTrue(loopOneButton.waitForExistence(timeout: 5), "Playback must default to Loop one unless switched off")

        // 1-tap switches Loop one off; cycling twice returns to Loop one.
        loopOneButton.tap()
        XCTAssertTrue(app.buttons["Loop off"].waitForExistence(timeout: 5), "One tap from default Loop one must switch looping off")
        app.buttons["Loop off"].tap()
        XCTAssertTrue(app.buttons["Loop all"].waitForExistence(timeout: 5))
        app.buttons["Loop all"].tap()
        XCTAssertTrue(loopOneButton.waitForExistence(timeout: 5))

        // 1-tap top bar entry into Clear display hides overlay controls and bottom tab bar.
        clearButton.tap()
        XCTAssertTrue(exitButton.waitForExistence(timeout: 5), "Exit clear display button must appear")
        let overlayHidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: slider)
        let tabBarHidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: libraryTab)
        XCTAssertEqual(XCTWaiter.wait(for: [overlayHidden, tabBarHidden], timeout: 5), .completed,
                       "Clear display must hide both player overlays and the bottom tab bar")

        // 1-tap Exit button restores overlays and the bottom tab bar.
        exitButton.tap()
        XCTAssertTrue(slider.waitForExistence(timeout: 5), "Exiting clear display must restore playback controls")
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 5), "Exiting clear display must restore the tab bar")
        XCTAssertTrue(clearButton.waitForExistence(timeout: 5))

        // Holding now changes speed. The explicit options button keeps the full menu reachable.
        let video = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        video.press(forDuration: 0.8)
        XCTAssertFalse(app.buttons["Picture in Picture"].exists)
        XCTAssertFalse(app.staticTexts["player.fastForward"].exists)
        app.buttons["player.options"].tap()
        XCTAssertTrue(app.buttons["Picture in Picture"].waitForExistence(timeout: 5),
                      "The video options sheet must stay available")
        let sheetClear = app.sheets.buttons["Clear display"].firstMatch
        if sheetClear.exists {
            sheetClear.tap()
        } else {
            let dialogClear = app.buttons.matching(
                NSPredicate(format: "label == 'Clear display' AND identifier != 'player.clearDisplay'")
            ).firstMatch
            XCTAssertTrue(dialogClear.waitForExistence(timeout: 3), "Video options must include Clear display")
            dialogClear.tap()
        }
        XCTAssertTrue(exitButton.waitForExistence(timeout: 5), "Selecting Clear display from video options must enter clear display")
        let tabBarHiddenAgain = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: libraryTab)
        XCTAssertEqual(XCTWaiter.wait(for: [tabBarHiddenAgain], timeout: 5), .completed)
        exitButton.tap()
        XCTAssertTrue(libraryTab.waitForExistence(timeout: 5))
    }

    @MainActor
    private func launchPausedLesson() async throws -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        let fixture = #"""
        {"schemaVersion":1,"libraryId":"practice","updatedAt":"2026-01-15T00:00:00Z","media":[
        {"id":"elevitality:lesson:5551","title":"Practice A","creator":"Teacher","sourceURL":"https://www.elevitality.com/products/elevitality-master-your-mind/categories/55/posts/5551","duration":30,"kind":"video","status":"pending"},
        {"id":"elevitality:lesson:5552","title":"Practice B","creator":"Teacher","sourceURL":"https://www.elevitality.com/products/elevitality-master-your-mind/categories/55/posts/5552","duration":30,"kind":"video","status":"pending"}],
        "playlists":[{"id":"elevitality:section:55","name":"Practice series","itemIds":["elevitality:lesson:5551","elevitality:lesson:5552"]}]}
        """#
        app.launchEnvironment["COURSE_TEST_CATALOG"] = Data(fixture.utf8).base64EncodedString()
        app.launchEnvironment["SESSION_TEST_MOVIE_ID"] = UUID().uuidString
        app.launchEnvironment["SESSION_TEST_MOVIE_DATA"] = try await sessionMovie(title: "Practice").base64EncodedString()
        app.launch()
        app.buttons["tab.player"].tap()
        app.buttons["tab.elevitality"].tap()
        let audio = app.buttons["elevitality.audioOnly"]
        XCTAssertTrue(audio.waitForExistence(timeout: 8))
        audio.tap()
        let row = app.descendants(matching: .any)["elevitality.section.elevitality:section:55"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        let lesson = app.buttons["elevitality.lesson.elevitality:lesson:5551"]
        XCTAssertTrue(lesson.waitForExistence(timeout: 8))
        lesson.tap()
        let playPause = app.buttons["audio.playPause"]
        XCTAssertTrue(playPause.waitForExistence(timeout: 8))
        XCTAssertTrue(app.sliders["Playback position"].waitForExistence(timeout: 8))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: app.buttons["audio.forward"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed)
        playPause.tap()
        XCTAssertEqual(playPause.label, "Play")
        return app
    }

    @MainActor
    private func expectLessonTime(_ elapsed: XCUIElement, _ expected: Int,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let condition = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard elapsed.exists, let value = self.playbackSeconds(elapsed.label) else { return false }
            return abs(value - expected) <= 1
        }, object: nil)
        let result = XCTWaiter.wait(for: [condition], timeout: 6)
        XCTAssertEqual(result, .completed, "Expected \(expected)s, got \(elapsed.exists ? elapsed.label : "no timestamp")",
                       file: file, line: line)
    }

    @MainActor
    func testRepeatedLessonDragsLandOnReleaseAndStayPaused() async throws {
        let app = try await launchPausedLesson()
        let elapsed = app.staticTexts["playback.elapsed"]
        let slider = app.sliders["Playback position"]
        func drag(_ start: CGFloat, _ end: CGFloat, to expected: Int,
                  file: StaticString = #filePath, line: UInt = #line) {
            let finger = slider.coordinate(withNormalizedOffset: CGVector(dx: start, dy: 0.5))
            let destination = slider.coordinate(withNormalizedOffset: CGVector(dx: end, dy: 0.5))
            finger.press(forDuration: 0.05, thenDragTo: destination)
            expectLessonTime(elapsed, expected, file: file, line: line)
            let landed = app.sliders["Playback position"].firstMatch.normalizedSliderPosition
            print("LESSON_DRAG from=\(start) to=\(end) landed=\(landed) elapsed=\(elapsed.label)")
            XCTAssertEqual(Double(landed), Double(end), accuracy: 0.02, file: file, line: line)
        }
        slider.adjust(toNormalizedSliderPosition: 0.5)
        expectLessonTime(elapsed, 15)
        drag(0.5, 0.2, to: 6)
        drag(0.2, 0.8, to: 24)
        XCTAssertEqual(app.buttons["audio.playPause"].label, "Play")
        app.buttons["audio.video"].tap()
        XCTAssertTrue(app.buttons["player.clearDisplay"].waitForExistence(timeout: 8))
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        expectLessonTime(elapsed, 24)
        drag(0.8, 0.3, to: 9)
        drag(0.3, 0.7, to: 21)
        drag(0.7, 0.2, to: 6)
        XCTAssertTrue(app.images["player.paused"].exists)
        app.buttons["player.audioOnly"].tap()
        XCTAssertTrue(app.buttons["audio.rewind"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons["audio.playPause"].label, "Play")
        expectLessonTime(elapsed, 6)
    }

    @MainActor
    func testAudioControlsAndDoubleTapsOnSavedLessons() async throws {
        let app = try await launchPausedLesson()
        let elapsed = app.staticTexts["playback.elapsed"]
        let playPause = app.buttons["audio.playPause"]
        func expectTime(_ expected: Int, file: StaticString = #filePath, line: UInt = #line) {
            expectLessonTime(elapsed, expected, file: file, line: line)
        }
        let before = try XCTUnwrap(playbackSeconds(elapsed.label))
        app.buttons["audio.forward"].tap()
        expectTime(before + 10)
        app.buttons["audio.rewind"].tap()
        expectTime(before)
        let audioSlider = app.sliders["Playback position"]
        audioSlider.adjust(toNormalizedSliderPosition: 0.5)
        expectTime(15)
        app.buttons["audio.rewind"].tap()
        expectTime(5)
        XCTAssertEqual(playPause.label, "Play")
        app.buttons["audio.next"].tap()
        XCTAssertTrue(app.staticTexts["audio.title"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["audio.title"].label, "Practice B")
        app.buttons["audio.previous"].tap()
        XCTAssertEqual(app.staticTexts["audio.title"].label, "Practice A")
        if playPause.label == "Pause" { playPause.tap() }
        app.buttons["audio.video"].tap()
        XCTAssertTrue(app.buttons["player.clearDisplay"].waitForExistence(timeout: 8))
        let videoSlider = app.sliders["Playback position"]
        XCTAssertTrue(videoSlider.waitForExistence(timeout: 5))
        videoSlider.adjust(toNormalizedSliderPosition: 0.5)
        expectTime(15)
        let center = videoSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let left = videoSlider.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5))
        center.press(forDuration: 0.05, thenDragTo: left)
        expectTime(6)
        XCTAssertTrue(app.images["player.paused"].exists, "Dragging the video scrubber should preserve Pause")
        let origin = try XCTUnwrap(playbackSeconds(elapsed.label))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.42)).doubleTap()
        expectTime(origin + 10)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.42)).doubleTap()
        expectTime(origin)
        XCTAssertTrue(app.images["player.paused"].exists, "Neither double tap should toggle playback")

        // Exercise the recognizer itself, including release. Measure actual
        // progress against wall time so slow UI clients cannot simulate 2×.
        let surface = app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.42))
        surface.tap()
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.playbackSeconds(elapsed.label).map { $0 > origin } ?? false
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 7), .completed)
        let start = ProcessInfo.processInfo.systemUptime
        let from = try XCTUnwrap(playbackSeconds(elapsed.label))
        surface.press(forDuration: 4.5)
        let advanced = try XCTUnwrap(playbackSeconds(elapsed.label)) - from
        let held = ProcessInfo.processInfo.systemUptime - start
        XCTAssertGreaterThan(Double(advanced), held + 1, "A sustained press must advance faster than normal")
        XCTAssertFalse(app.staticTexts["player.fastForward"].exists)
        surface.tap()
        XCTAssertTrue(app.images["player.paused"].waitForExistence(timeout: 5))
        app.buttons["player.audioOnly"].tap()
        XCTAssertTrue(app.buttons["audio.rewind"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons["audio.playPause"].label, "Play")
    }

    private func playbackSeconds(_ label: String) -> Int? {
        let parts = label.split(separator: ":")
        guard parts.count == 2, let minutes = Int(parts[0]), let seconds = Int(parts[1]),
              minutes >= 0, (0..<60).contains(seconds) else { return nil }
        return minutes * 60 + seconds
    }

    @MainActor
    private func sessionMovie(title: String) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        // The importer deduplicates file hashes. Give each test's asset its own metadata.
        let identity = AVMutableMetadataItem()
        identity.identifier = .commonIdentifierTitle
        identity.value = title as NSString
        writer.metadata = [identity]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 32, AVVideoHeightKey: 32
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 32, 32, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        let frame = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(frame, [])
        if let base = CVPixelBufferGetBaseAddress(frame) { memset(base, 0x80, CVPixelBufferGetDataSize(frame)) }
        CVPixelBufferUnlockBaseAddress(frame, [])
        let deadline = Date().addingTimeInterval(5)
        for index in 0..<120 {
            while !input.isReadyForMoreMediaData && writer.status == .writing && Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            XCTAssertTrue(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(index), timescale: 4)))
        }
        writer.endSession(atSourceTime: CMTime(value: 30, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, writer.error?.localizedDescription ?? "")
        return try Data(contentsOf: url)
    }

    #endif

    func testPersonalPlaylistPersistsAndActivityHasSeparateDestinations() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["tab.library"].tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 10))
        let newPlaylist = app.buttons["New playlist"]
        if !newPlaylist.isHittable { app.swipeUp() }
        XCTAssertTrue(newPlaylist.isHittable)
        newPlaylist.tap()
        let name = app.textFields["Playlist name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        let title = "Test mix \(UUID().uuidString.prefix(6))"
        name.typeText(title)
        app.buttons["Create playlist"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5))

        app.terminate()
        app.launch()
        app.buttons["tab.library"].tap()
        for destination in ["History", "Liked", title] {
            let row = app.staticTexts[destination]
            if !row.isHittable { app.swipeUp() }
            XCTAssertTrue(row.isHittable, "Missing Library row \(destination)")
            row.tap()
            let nav = app.navigationBars[destination]
            XCTAssertTrue(nav.waitForExistence(timeout: 5))
            nav.buttons["Library"].tap()
        }
    }

    func testLibraryAndPlaybackSettingsAreReachable() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["tab.library"].tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 5))
        // The native borderless List button exposes its rendered label; wrappers
        // can carry a different accessibility identifier from that actual button.
        let audioOnly = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Audio only'")).firstMatch
        XCTAssertTrue(audioOnly.waitForExistence(timeout: 5))
        if audioOnly.label == "Audio only, On" {
            audioOnly.tap()
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Audio only, Off'"), object: audioOnly)], timeout: 5), .completed)
        }
        audioOnly.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Audio only, On'"), object: audioOnly)], timeout: 5), .completed)
        let audioProof = XCTAttachment(screenshot: app.screenshot())
        audioProof.name = "Library Audio only switch"; audioProof.lifetime = .keepAlways
        add(audioProof)
        app.buttons["tab.player"].tap()
        app.buttons["tab.library"].tap()
        XCTAssertEqual(audioOnly.label, "Audio only, Off", "Opening Player explicitly restores video")
        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.switches["Wi-Fi only"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["Automatic Picture in Picture"].exists)
        app.buttons["Done"].tap()

        // The underlying tab exists while the sheet is dismissing, but cannot be tapped yet.
        let settingsDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: app.navigationBars["Settings"])
        XCTAssertEqual(XCTWaiter.wait(for: [settingsDismissed], timeout: 10), .completed,
                       "Settings must dismiss before navigating to Downloads")
        let downloadsTab = app.buttons["tab.downloads"]
        XCTAssertTrue(downloadsTab.waitForExistence(timeout: 10))
        // Require the real action and its destination. The failed run's movie
        // shows Settings already gone while a separate KVC predicate timed out.
        downloadsTab.tap()
        let reachedDownloads = app.navigationBars["Downloads"].waitForExistence(timeout: 10)
        if !reachedDownloads {
            print("DownloadsNavigationFailure " + app.debugDescription)
            let failure = XCTAttachment(screenshot: app.screenshot())
            failure.name = "After actual Downloads tap"; failure.lifetime = .keepAlways
            add(failure)
        }
        XCTAssertTrue(reachedDownloads, "A real Downloads tap must open its screen after Settings closes")
        XCTAssertTrue(app.buttons["Shuffle downloaded videos"].waitForExistence(timeout: 10))
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Native downloads screen"; proof.lifetime = .keepAlways
        add(proof)
    }
}
