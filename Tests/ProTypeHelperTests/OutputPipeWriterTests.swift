import Darwin
import Foundation
import XCTest
@testable import ProTypeHelperCore

final class OutputPipeWriterTests: XCTestCase {
    private func makeNonBlockingPipe() throws -> (read: FileHandle, write: FileHandle) {
        let pipe = Pipe()
        let fd = pipe.fileHandleForWriting.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        XCTAssertGreaterThanOrEqual(flags, 0)
        XCTAssertEqual(fcntl(fd, F_SETFL, flags | O_NONBLOCK), 0)
        return (pipe.fileHandleForReading, pipe.fileHandleForWriting)
    }

    func testDeliversOrderedLinesAndClosesFDOnCancel() throws {
        let (reader, writerHandle) = try makeNonBlockingPipe()
        defer { try? reader.close() }
        let queue = DispatchQueue(label: "test.output.writer")
        let closed = expectation(description: "Writer closed via cancel handler")
        let writer = OutputPipeWriter(fileHandle: writerHandle, queue: queue) { reason in
            XCTFail("Unexpected failure: \(reason)")
        }

        var received = Data()
        let eof = expectation(description: "Reader reached EOF")
        DispatchQueue.global().async {
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                received.append(chunk)
            }
            eof.fulfill()
        }

        queue.sync {
            writer.write("K 7 4 1")
            writer.write("K 7 4 0")
            writer.write("P 1 -2 3 -4")
            writer.write("R")
        }

        // Wait until buffered writes drain, then close and confirm EOF.
        let drained = expectation(description: "Buffer drained")
        queue.asyncAfter(deadline: .now() + 0.05) {
            XCTAssertFalse(writer.hasPendingOutput)
            writer.close { closed.fulfill() }
            drained.fulfill()
        }
        wait(for: [drained, closed, eof], timeout: 3)
        XCTAssertEqual(String(decoding: received, as: UTF8.self), "K 7 4 1\nK 7 4 0\nP 1 -2 3 -4\nR\n")
    }

    func testBuffersUnderBackpressureAndClosesSafelyWhileWriteSourceActive() throws {
        let (reader, writerHandle) = try makeNonBlockingPipe()
        defer { try? reader.close() }
        let queue = DispatchQueue(label: "test.output.backpressure")
        let writer = OutputPipeWriter(fileHandle: writerHandle, queue: queue, bufferLimit: 512 * 1024) { reason in
            XCTFail("Unexpected failure: \(reason)")
        }

        // Fill the OS pipe buffer without reading so writeSource stays active under EAGAIN.
        let payload = String(repeating: "A", count: 1024)
        queue.sync {
            for _ in 0..<200 {
                writer.write(payload)
            }
        }
        let stillPending = expectation(description: "Checked pending state")
        queue.asyncAfter(deadline: .now() + 0.05) {
            XCTAssertTrue(writer.hasPendingOutput, "Pipe should be backpressured when nobody is reading")
            stillPending.fulfill()
        }
        wait(for: [stillPending], timeout: 2)

        // Closing while writeSource is active must run through the cancel handler and deliver EOF once drained.
        let closed = expectation(description: "Cancel handler closed fd")
        let eof = expectation(description: "Reader saw EOF after cancel close")
        queue.sync {
            writer.close { closed.fulfill() }
        }
        XCTAssertFalse(writer.isOpen)
        DispatchQueue.global().async {
            while !reader.availableData.isEmpty {}
            eof.fulfill()
        }
        wait(for: [closed, eof], timeout: 3)
    }

    func testOverflowTriggersFailureCallback() throws {
        let (reader, writerHandle) = try makeNonBlockingPipe()
        defer { try? reader.close() }
        let queue = DispatchQueue(label: "test.output.overflow")
        let failed = expectation(description: "Overflow callback fired")
        var failureReason: String?
        let writer = OutputPipeWriter(fileHandle: writerHandle, queue: queue, bufferLimit: 32) { reason in
            failureReason = reason
            failed.fulfill()
        }

        queue.sync {
            writer.write(String(repeating: "X", count: 64))
        }
        wait(for: [failed], timeout: 2)
        XCTAssertEqual(failureReason, "Virtual output buffer overflow")
        let closed = expectation(description: "Closed")
        queue.sync { writer.close { closed.fulfill() } }
        wait(for: [closed], timeout: 2)
    }
}
