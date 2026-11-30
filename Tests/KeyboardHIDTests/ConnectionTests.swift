import XCTest
import Darwin
import KeyboardCore
@testable import KeyboardHID

final class ConnectionTests:XCTestCase {
    func pair() throws -> [Int32] {
        var descriptors:[Int32]=[0,0]
        guard socketpair(AF_UNIX,SOCK_STREAM,0,&descriptors) == 0 else { throw RazerError.transport("socketpair") }
        descriptors.forEach(LocalConnection.configure)
        return descriptors
    }
    func testFramedProfileRoundTrip() throws {
        let fd=try pair(); defer { fd.forEach { close($0) } }
        let configuration=HelperConfiguration(enabled:false,deviceID:"example",settings:Settings())
        try LocalConnection.send(HelperRequest.configure(configuration),fd:fd[0])
        let received=try LocalConnection.receive(HelperRequest.self,fd:fd[1])
        XCTAssertEqual(received.kind,.configure)
        XCTAssertEqual(received.configuration,configuration)
    }
    func testRejectsOversizedFrameBeforeAllocatingBody() throws {
        let fd=try pair(); defer { fd.forEach { close($0) } }
        var header=UInt32(4_000_001).bigEndian
        _=withUnsafeBytes(of:&header) { Darwin.send(fd[0],$0.baseAddress,4,0) }
        XCTAssertThrowsError(try LocalConnection.receive(HelperRequest.self,fd:fd[1]))
    }
    func testClosedPeerDoesNotSignalOrHang() throws {
        let fd=try pair(); close(fd[0]); defer { close(fd[1]) }
        XCTAssertThrowsError(try LocalConnection.receive(HelperReply.self,fd:fd[1]))
        XCTAssertThrowsError(try LocalConnection.send(HelperReply(status:"test"),fd:fd[1]))
    }
    func testInvalidJSONFailsClosed() throws {
        let fd=try pair(); defer { fd.forEach { close($0) } }
        let bytes:[UInt8]=[0,0,0,1,0x7B]
        _=bytes.withUnsafeBytes { Darwin.send(fd[0],$0.baseAddress,$0.count,0) }
        XCTAssertThrowsError(try LocalConnection.receive(HelperRequest.self,fd:fd[1]))
    }

    func testReceivesMultiChunkFrame() throws {
        let fd = try pair()
        defer { fd.forEach { close($0) } }
        let message = String(repeating: "chunked input ", count: 20_000)
        let sent = expectation(description: "Frame sent")
        DispatchQueue.global().async {
            defer { sent.fulfill() }
            do { try LocalConnection.send(message, fd: fd[0]) }
            catch { XCTFail(error.localizedDescription) }
        }
        XCTAssertEqual(try LocalConnection.receive(String.self, fd: fd[1]), message)
        wait(for: [sent], timeout: 3)
    }

    func testDeadlineAppliesToAllPartsOfFrame() throws {
        let fd = try pair()
        defer { fd.forEach { close($0) } }
        // Each piece arrives before the per-recv timeout, but the whole frame takes 3 s.
        let finished = expectation(description: "Writer finished")
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            let chunks: [[UInt8]] = [[0, 0], [0, 2], [0x22], [0x22]]
            for (index, bytes) in chunks.enumerated() {
                if index > 0 { Thread.sleep(forTimeInterval: 1) }
                _ = bytes.withUnsafeBytes { Darwin.send(fd[0], $0.baseAddress, $0.count, 0) }
            }
        }
        let start = DispatchTime.now()
        XCTAssertThrowsError(try LocalConnection.receive(String.self, fd: fd[1]))
        XCTAssertLessThan(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds, 2_950_000_000)
        wait(for: [finished], timeout: 2)
    }

    func testEmptyAndTruncatedFramesAreRejected() throws {
        for bytes: [UInt8] in [[0, 0, 0, 0], [0, 0], [0, 0, 0, 2, 0x22]] {
            let fd = try pair()
            defer { fd.forEach { close($0) } }
            _ = bytes.withUnsafeBytes { Darwin.send(fd[0], $0.baseAddress, $0.count, 0) }
            shutdown(fd[0], SHUT_WR)
            XCTAssertThrowsError(try LocalConnection.receive(String.self, fd: fd[1]))
        }
    }
}
