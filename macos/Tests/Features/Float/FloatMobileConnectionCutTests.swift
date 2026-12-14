import Foundation
import XCTest
@testable import Ghostty

/// Cutting a phone whose socket stopped reading must not wait for the stuck write (the main thread cuts).
final class FloatMobileConnectionCutTests: XCTestCase {
    func testCutAfterCloseLeavesAReusedDescriptorAlone() throws {
        var original: [Int32] = [-1, -1]
        let originalResult = socketpair(AF_UNIX, SOCK_STREAM, 0, &original)
        XCTAssertEqual(originalResult, 0)
        guard originalResult == 0 else { return }
        defer { close(original[0]); close(original[1]) }
        var pair: [Int32] = [-1, -1]
        let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
        XCTAssertEqual(result, 0)
        guard result == 0 else { return }
        defer { close(pair[0]); close(pair[1]) }
        let fd = fcntl(original[0], F_DUPFD, 64)
        XCTAssertGreaterThanOrEqual(fd, 64)
        guard fd >= 64 else { return }
        let connection = FloatMobileConnection(fd: fd, address: "100.64.0.9")
        XCTAssertNil(connection.deviceID)
        connection.attach(device: "test-device")
        XCTAssertEqual(connection.deviceID, "test-device")
        connection.close()

        let reused = fcntl(pair[0], F_DUPFD, fd)
        defer { if reused >= 0 { close(reused) } }
        try XCTSkipUnless(reused == fd, "Another thread acquired the descriptor")
        var on: Int32 = 1
        XCTAssertEqual(setsockopt(pair[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)), 0)
        connection.cut()
        XCTAssertTrue(connection.isCut)
        var byte: UInt8 = 42
        XCTAssertEqual(send(pair[1], &byte, 1, MSG_DONTWAIT), 1)
        byte = 0
        XCTAssertEqual(recv(reused, &byte, 1, MSG_DONTWAIT), 1)
        XCTAssertEqual(byte, 42)
    }

    func testCutDoesNotWaitForAStuckWriteAndTheWriteStops() throws {
        var pair: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        defer { close(pair[0]); close(pair[1]) }
        var on: Int32 = 1
        setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(pair[0], F_SETFL, fcntl(pair[0], F_GETFL) | O_NONBLOCK)
        let connection = FloatMobileConnection(fd: pair[0], address: "100.64.0.9")

        // The peer never reads: the write fills the socket buffer and waits for its deadline.
        let started = DispatchSemaphore(value: 0)
        let finished = expectation(description: "write returned")
        var wrote: Bool?
        DispatchQueue.global().async {
            started.signal()
            wrote = connection.write(Data(count: 8 << 20), timeout: 4)
            finished.fulfill()
        }
        started.wait()
        Thread.sleep(forTimeInterval: 0.3)

        let begin = Date()
        connection.cut()
        let took = Date().timeIntervalSince(begin)
        XCTAssertLessThan(took, 1, "cut() waited \(took)s for the writer's lock")
        XCTAssertTrue(connection.isCut)

        wait(for: [finished], timeout: 2)
        XCTAssertEqual(wrote, false, "a cut connection never reports a full write")
        XCTAssertFalse(connection.write(Data([1])), "no write after cut")
    }
}
