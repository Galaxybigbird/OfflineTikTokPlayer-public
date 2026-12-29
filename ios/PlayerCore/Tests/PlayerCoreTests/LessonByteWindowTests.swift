import Foundation
import XCTest
@testable import PlayerCore

final class LessonByteWindowTests: XCTestCase {
    func testPartialNetworkResponsesResumeAtTheFirstMissingByte() {
        let page = LessonByteWindow.pageSize
        var window = LessonByteWindow(limit: 2)
        XCTAssertFalse(window.append(Data([1]), at: -1))
        XCTAssertFalse(window.append(Data([1]), at: Int64.max))
        XCTAssertFalse(window.append(Data([2]), at: 1), "No holes inside a page")
        XCTAssertTrue(window.append(Data([1]), at: 0))
        XCTAssertFalse(window.append(Data([3]), at: 0), "Do not overwrite a prior response")
        XCTAssertTrue(window.append(Data([2, 3]), at: 1))
        XCTAssertEqual(window.read(from: 0, to: 20), Data([1, 2, 3]))
        XCTAssertEqual(window.missingRange(page: 0, through: page, size: page, occupied: []), 3..<page)
        window.append(Data([9]), at: page)
        window.append(Data([8]), at: 2 * page)
        window.trim(protecting: [0])
        XCTAssertEqual(window.read(from: 0, to: 3), Data([1, 2, 3]))
        XCTAssertNil(window.read(from: page, to: page + 1))
    }

    func testFetchesOnlyMissingContiguousRanges() {
        let perPage = LessonByteWindow.pageSize
        let size = perPage * 40 + 53
        var contiguous = LessonByteWindow(limit: 8)
        let block = Data(repeating: 7, count: Int(perPage) + 23)
        contiguous.append(block, at: 0)
        XCTAssertEqual(contiguous.read(from: perPage, to: 2 * perPage)?.count, 23)
        XCTAssertEqual(contiguous.missingRange(page: perPage, through: size, size: size, occupied: []),
            (perPage + 23)..<(perPage + 2 * 1_024 * 1_024))
        XCTAssertEqual(contiguous.missingRange(page: perPage, through: size, size: size,
            occupied: [(4 * perPage)..<(6 * perPage)]), (perPage + 23)..<(4 * perPage))
        XCTAssertNil(contiguous.missingRange(page: 5 * perPage, through: size, size: size,
            occupied: [(4 * perPage)..<(6 * perPage)]))
        contiguous.append(Data([1, 2, 3]), at: 3 * perPage)
        XCTAssertEqual(contiguous.missingRange(page: perPage, through: size, size: size, occupied: []),
            (perPage + 23)..<(3 * perPage), "Never request bytes across a retained page")
        XCTAssertEqual(contiguous.missingRange(page: 40 * perPage, through: size, size: size, occupied: []),
            (40 * perPage)..<size)
    }

    func testRejectsIgnoredOrMismatchedHTTPRanges() {
        let perPage = LessonByteWindow.pageSize
        let size = perPage * 40 + 53
        XCTAssertTrue(LessonByteWindow.matches(range: 0..<perPage, size: size, status: 206,
            header: "bytes 0-\(perPage - 1)/\(size)"))
        XCTAssertFalse(LessonByteWindow.matches(range: 0..<perPage, size: size, status: 200, header: nil))
        XCTAssertFalse(LessonByteWindow.matches(range: 0..<perPage, size: size, status: 206,
            header: "bytes 1-\(perPage)/\(size)"))
        XCTAssertFalse(LessonByteWindow.matches(range: 0..<perPage, size: size, status: 206,
            header: "bytes 0-\(perPage - 1)/\(size + 1)"))
    }

    func testRewindUpdatesRecencyAndKeepsMemoryBounded() {
        let perPage = LessonByteWindow.pageSize
        let size = perPage * 40 + 53
        var window = LessonByteWindow(limit: 3)
        for page in 0..<40 {
            let start = Int64(page) * perPage
            window.append(Data(repeating: UInt8(page), count: Int(perPage)), at: start)
            window.trim(protecting: [])
            XCTAssertLessThanOrEqual(window.byteCount, 3 * Int(perPage))
        }
        XCTAssertNil(window.read(from: 0, to: 7))
        XCTAssertEqual(window.read(from: 37 * perPage + 2, to: 37 * perPage + 5), Data([37, 37, 37]))
        window.append(Data(repeating: 40, count: 53), at: 40 * perPage)
        window.trim(protecting: [])
        XCTAssertNil(window.read(from: 38 * perPage, to: 39 * perPage), "Keep the page recently read on rewind")
        XCTAssertEqual(window.read(from: size - 2, to: size), Data([40, 40]))
        window.limit = 1
        window.trim(protecting: [])
        XCTAssertEqual(window.byteCount, 53)
    }
}
