import Foundation
import Darwin
import KeyboardCore
import KeyboardHID
import ProTypeHelperCore

guard geteuid() == 0 else { fputs("Run this helper through its launch daemon (register it from the app).\n", stderr); exit(1) }
signal(SIGPIPE, SIG_IGN)
let service = InputService()
do { try service.start() } catch { fputs("\(error)\n", stderr); exit(1) }

let listener = socket(AF_UNIX, SOCK_STREAM, 0)
guard listener >= 0, fcntl(listener, F_SETFD, FD_CLOEXEC) == 0 else { exit(1) }
unlink(LocalConnection.path)
var address = LocalConnection.address()
let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
guard bound == 0, chmod(LocalConnection.path, 0o666) == 0, listen(listener, 32) == 0 else { exit(1) }

// Status readers and authenticated controllers have independent capacity. A
// candidate never occupies a controller slot while its identity is checked.
let verificationSlots = DispatchSemaphore(value: 8)
let controllerSlots = DispatchSemaphore(value: 8)
let statusSlots = DispatchSemaphore(value: 4)

@Sendable func answer(_ request: HelperRequest, uid: uid_t, role: PeerIdentity.Role?) throws -> HelperReply {
    if request.kind == .status { return DispatchQueue.main.sync { service.reply() } }
    if request.kind == .hardware {
        let authorized = try HelperPolicy.authorize(
            request,
            uid: uid,
            consoleUID: InputService.consoleUID(),
            role: role,
            allowCLIConfiguration: false
        )
        var reply = HelperReply(status: service.status)
        reply.packet = try service.lighting.exchange(authorized.packet!)
        return reply
    }
    return try DispatchQueue.main.sync {
        let authorized = try HelperPolicy.authorize(
            request,
            uid: uid,
            consoleUID: InputService.consoleUID(),
            role: role,
            allowCLIConfiguration: service.configuration.settings.allowCLIConfiguration
        )
        return try service.handle(authorized)
    }
}

@Sendable func serve(_ client: Int32, uid: uid_t, role: PeerIdentity.Role?, slots: DispatchSemaphore) {
    defer { close(client); slots.signal() }
    do {
        repeat {
            let request = try LocalConnection.receive(HelperRequest.self, fd: client)
            let reply: HelperReply
            do { reply = try answer(request, uid: uid, role: role) }
            catch {
                var refused = HelperReply(status: service.status)
                refused.error = error.localizedDescription
                reply = refused
            }
            try LocalConnection.send(reply, fd: client)
        } while HelperPolicy.shouldKeepConnectionOpen(role: role, uid: uid, consoleUID: InputService.consoleUID())
    } catch { /* Invalid or closed connection. No input data is logged. */ }
}

DispatchQueue.global(qos: .userInitiated).async {
    while true {
        let client = accept(listener, nil, nil)
        if client < 0 { continue }
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard fcntl(client, F_SETFD, FD_CLOEXEC) == 0, getpeereid(client, &uid, &gid) == 0 else {
            close(client)
            continue
        }
        LocalConnection.configure(client)
        let peerUID = uid
        if InputService.consoleUID() != peerUID {
            guard statusSlots.wait(timeout: .now()) == .success else { close(client); continue }
            DispatchQueue.global(qos: .utility).async {
                serve(client, uid: peerUID, role: nil, slots: statusSlots)
            }
        } else {
            guard verificationSlots.wait(timeout: .now()) == .success else { close(client); continue }
            DispatchQueue.global(qos: .userInitiated).async {
                let role = PeerIdentity.role(fd: client)
                verificationSlots.signal()
                let slots = role == nil ? statusSlots : controllerSlots
                guard slots.wait(timeout: .now()) == .success else { close(client); return }
                serve(client, uid: peerUID, role: role, slots: slots)
            }
        }
    }
}

// Event callbacks handle keystrokes immediately. This timer advances macros,
// expires the app session, and discovers the keyboard. It runs every 5 ms only
// while a macro plays or a pointer binding is held, otherwise every 100 ms.
let timer = DispatchSource.makeTimerSource(queue: .main)
var fastTimer = false
func setTimerSpeed(fast: Bool) {
    guard fast != fastTimer else { return }
    fastTimer = fast
    timer.schedule(deadline: .now(), repeating: fast ? .milliseconds(5) : .milliseconds(100), leeway: fast ? .milliseconds(1) : .milliseconds(10))
}
timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
timer.setEventHandler {
    service.tick()
    setTimerSpeed(fast: service.needsFastTick)
}
service.wake = { setTimerSpeed(fast: true) }
timer.resume()

signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
let shutdown = { service.shutdown(); close(listener); unlink(LocalConnection.path); exit(0) }
termination.setEventHandler(handler: shutdown); interrupt.setEventHandler(handler: shutdown)
termination.resume(); interrupt.resume()
RunLoop.main.run()
