import Foundation
import Darwin
import KeyboardCore

/// A framed local protocol with a size limit and a monotonic receive deadline.
public enum LocalConnection {
    public static let path = "/var/run/protype-ultra.sock"
    private static let maxFrameSize = 4_000_000
    public static func address() -> sockaddr_un {
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of:&addr.sun_path) { dest in
            for (i,b) in (path.utf8 + [0]).enumerated() { dest[i] = b }
        }
        return addr
    }
    public static func configure(_ fd:Int32) {
        var noSigPipe:Int32 = 1
        setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&noSigPipe,socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec:2,tv_usec:0)
        setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size))
    }
    public static func send<T:Encodable>(_ value:T, fd:Int32) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= maxFrameSize else { throw RazerError.transport("Helper message too large") }
        var length = UInt32(data.count).bigEndian
        var packet = Data(bytes:&length,count:4); packet.append(data)
        try packet.withUnsafeBytes { raw in
            var offset=0
            while offset < raw.count {
                let sent = Darwin.send(fd,raw.baseAddress!.advanced(by:offset),raw.count-offset,0)
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw RazerError.transport("Helper connection closed") }
                offset += sent
            }
        }
    }
    private static func read(_ count: Int, fd: Int32, deadline: DispatchTime) throws -> Data {
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: min(count, 64 * 1024))
        while data.count < count {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw RazerError.transport("Helper frame timed out") }
            let milliseconds = (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000
            var source = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let available = poll(&source, 1, Int32(milliseconds))
            if available < 0 && errno == EINTR { continue }
            guard available > 0, DispatchTime.now() < deadline else {
                throw RazerError.transport("Helper connection closed or timed out")
            }
            let requested = min(chunk.count, count - data.count)
            let received = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, requested, MSG_DONTWAIT) }
            if received < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard received > 0 else { throw RazerError.transport("Helper connection closed") }
            data.append(contentsOf: chunk.prefix(received))
        }
        return data
    }

    public static func receive<T: Decodable>(_ type: T.Type, fd: Int32) throws -> T {
        let deadline = DispatchTime.now() + .milliseconds(2500)
        let header = try read(4, fd: fd, deadline: deadline)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length > 0 && length <= maxFrameSize else { throw RazerError.transport("Invalid helper frame") }
        let body = try read(length, fd: fd, deadline: deadline)
        return try JSONDecoder().decode(type, from: body)
    }
}

public final class HelperClient: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var fd:Int32 = -1
    public init() {}
    deinit { disconnect() }
    public func disconnect() { lock.lock(); defer { lock.unlock() }; if fd >= 0 { Darwin.close(fd); fd = -1 } }
    public func exchange(_ request:HelperRequest) throws -> HelperReply {
        lock.lock(); defer { lock.unlock() }
        do {
            if fd < 0 {
                fd = socket(AF_UNIX,SOCK_STREAM,0)
                guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                    throw RazerError.transport("Cannot create helper connection")
                }
                LocalConnection.configure(fd)
                var addr=LocalConnection.address()
                let result=withUnsafePointer(to:&addr) { $0.withMemoryRebound(to:sockaddr.self,capacity:1) { connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size)) } }
                guard result == 0 else { throw RazerError.unavailable("Input helper is not installed or running. See Setup.") }
                var uid:uid_t=0; var gid:gid_t=0
                guard getpeereid(fd,&uid,&gid) == 0, uid == 0 else { throw RazerError.transport("Helper is not owned by root") }
            }
            try LocalConnection.send(request,fd:fd)
            let reply = try LocalConnection.receive(HelperReply.self,fd:fd)
            if let error = reply.error { throw RazerError.unavailable(error) }
            // The server closes status-only connections after the first reply.
            if request.kind == .status { disconnect() }
            return reply
        } catch { disconnect(); throw error }
    }
}
