import XCTest
@testable import PlayerCore

final class ElevitalityTests: XCTestCase {
    private func lesson(_ id: String, title: String = "A lesson", ready: Bool = false) -> MediaRecord {
        let asset = AssetReference(driveID: "drive", itemID: id, fileName: "video.mp4", byteSize: 100,
                                   sha256: String(repeating: "a", count: 64), contentType: "video/mp4")
        return MediaRecord(id: "elevitality:lesson:" + id, title: title, creator: "Series",
            sourceURL: Elevitality.course.absoluteString + "/categories/100/posts/" + id,
            status: ready ? .ready : .unavailable, asset: ready ? asset : nil)
    }

    private func outline(_ items: [MediaRecord], library: String = "lib") throws -> LibraryCatalog {
        try LibraryCatalog(libraryID: library, media: items,
            playlists: [.init(id: "elevitality:section:100", name: "Series", itemIDs: items.map(\.id)),
                        .init(id: "elevitality:section:101", name: "Series", itemIDs: items.prefix(1).map(\.id))])
    }

    func testOrderedCourseDoesNotChangeTikTokQueuesOrOverwritePhoneImports() throws {
        let a = lesson("101", ready: true), b = lesson("102"), c = lesson("103", ready: true)
        let base = try LibraryCatalog(libraryID: "lib", media: [
            .init(id: "tk", title: "Clip", status: .ready, asset: a.asset),
            .init(id: "local:phone", title: "My clip")],
            playlists: [.init(id: "tiktok", name: "Series", itemIDs: ["tk"])])
        let course = try outline([c,b,a])
        let combined = try base.replacingElevitality(with: course).replacingElevitality(with: course)
        XCTAssertEqual(combined.libraryVideoCount, 2)
        XCTAssertEqual(combined.elevitalitySections, course.playlists)
        XCTAssertEqual(combined.queue(playlistIDs: [], localIDs: ["local:phone"]), ["tk", "local:phone"])
        XCTAssertEqual(combined.queue(playlistIDs: [course.playlists[0].id]), [c.id, a.id])
        XCTAssertEqual(combined.queue(playlistIDs: [course.playlists[0].id], localIDs: [a.id], offlineOnly: true), [a.id])
        XCTAssertEqual(combined.elevitalityDownloads().map(\.id), [c.id, a.id])
        XCTAssertEqual(combined.elevitalityDownloads(selection: [a.id, b.id, "tk"]).map(\.id), [a.id])
        XCTAssertEqual(combined.elevitalityDownloads(sectionID: course.playlists[1].id, excluding: [c.id]).count, 0)
        XCTAssertEqual(combined.elevitalityDownloads(selection: []).count, 0)
        XCTAssertEqual(try combined.elevitalitySnapshot().media, course.media)
        XCTAssertEqual(try LibraryCatalog.decode(JSONEncoder().encode(combined)).elevitalitySections, course.playlists)
    }

    func testDownloadsKeepOtherSavedLessonsInSectionOrder() throws {
        let a = lesson("101", ready: true), b = lesson("102", ready: true)
        let c = lesson("103", ready: true), d = lesson("104", ready: true)
        let course = try LibraryCatalog(libraryID: "lib", media: [a,b,c,d], playlists: [
            .init(id: "elevitality:section:1", name: "One", itemIDs: [c.id,b.id,a.id]),
            .init(id: "elevitality:section:2", name: "Two", itemIDs: [d.id])])
        XCTAssertEqual(course.savedLessonQueue(containing: a.id, saved: [a.id,c.id,d.id]), [c.id,a.id])
        XCTAssertEqual(course.savedLessonQueue(containing: d.id, saved: [a.id,c.id,d.id]), [d.id])
        XCTAssertEqual(course.savedLessonQueue(containing: b.id, saved: [a.id,c.id,d.id]), [c.id,b.id,a.id])
    }

    func testDatesAtEitherEndAndUndatedTitlesArePreserved() {
        for name in ["New series | 2026-03-04", "2026-03-04 - New series", "New series - 2026-03-04"] {
            let entry = lesson("101", title: name)
            XCTAssertEqual(entry.lessonDate, "2026-03-04")
            XCTAssertEqual(entry.lessonHeading, "New series")
        }
        XCTAssertNil(lesson("101").lessonDate)
        XCTAssertEqual(lesson("101").lessonHeading, "A lesson")
    }

    func testOnlyMatchingLessonRecordingsUseMeasuredIntroTimesAndRetainThemOffline() throws {
        var item = lesson("201", ready: true)
        item.duration = 120
        let sha = try XCTUnwrap(item.asset?.sha256)
        XCTAssertEqual(item.lessonStart, 0)
        item.lessonIntro = LessonIntro(sourceSHA256: sha, endSeconds: 43.125)
        let restored = try LibraryCatalog.decode(JSONEncoder().encode(outline([item])))
        XCTAssertEqual(restored.media.first?.lessonStart, 43.125)
        var regular = MediaRecord(id: "tk", title: "Video", duration: 120, status: .ready, asset: item.asset)
        regular.lessonIntro = item.lessonIntro
        XCTAssertEqual(regular.lessonStart, 0)
        for value in [Double.nan, .infinity, -1, 0, 119.5, 121] {
            item.lessonIntro = LessonIntro(sourceSHA256: sha, endSeconds: value)
            XCTAssertEqual(item.lessonStart, 0)
        }
        item.lessonIntro = LessonIntro(sourceSHA256: String(repeating: "b", count: 64), endSeconds: 20)
        XCTAssertEqual(item.lessonStart, 0)
    }

    func testTimedSeeksUseTheVisibleClockAndNeverChangeLesson() {
        let timeline = PlaybackRange(start: 44, duration: 124)
        XCTAssertEqual(timeline.duration, 80)
        XCTAssertEqual(timeline.elapsed(at: 49), 5)
        XCTAssertEqual(timeline.sourceTime(for: 0), 44)
        XCTAssertEqual(timeline.sourceTime(for: 30), 74)
        XCTAssertEqual(timeline.sourceTime(for: 99), 124)
        XCTAssertEqual(timeline.skipping(forward: true, from: 55), 65)
        XCTAssertEqual(timeline.skipping(forward: false, from: 55), 45)
        XCTAssertEqual(timeline.skipping(forward: false, from: 45), 44)
        XCTAssertEqual(timeline.skipping(forward: true, from: 122), 124)
        XCTAssertEqual(PlaybackRange(start: 0, duration: 30).skipping(forward: true, from: 10), 20)
    }

    func testRejectsForeignLibrariesCredentialsMismatchedLinksAndNonCourseRows() throws {
        let base = try LibraryCatalog(libraryID: "lib", media: [], playlists: [])
        let item = lesson("101")
        XCTAssertEqual(item.elevitalityLink?.absoluteString, item.sourceURL)
        XCTAssertThrowsError(try base.replacingElevitality(with: outline([item], library: "another")))
        XCTAssertThrowsError(try base.replacingElevitality(with: outline([.init(id: "music", title: "Clip")])))
        for bad in [item.sourceURL + "?token=private", item.sourceURL + "#fragment",
                    item.sourceURL + "2", item.sourceURL.replacingOccurrences(of: "/100/", with: "/../"),
                    item.sourceURL.replacingOccurrences(of: "www.", with: "user@www."),
                    item.sourceURL.replacingOccurrences(of: "elevitality.com", with: "elevitality.com.example.org")] {
            var other = item
            other.sourceURL = bad
            XCTAssertNil(other.elevitalityLink)
            XCTAssertThrowsError(try base.replacingElevitality(with: outline([other])))
        }
    }
}
