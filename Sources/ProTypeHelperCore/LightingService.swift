import Foundation
import os
import KeyboardCore
import KeyboardHID

/// Owns the keyboard's control interface inside the helper. Applies the user's
/// backlight choice at boot and on reconnect, animates the single white zone for
/// the software effects, and proxies the app's own reads and writes so nothing
/// interleaves on the wire. Everything runs on one serial queue.
public final class LightingService {
    public typealias TransportFactory = (_ deviceID: String) throws -> (transport: ReportTransport, wireless: Bool)

    private enum WriteOutcome {
        case ok
        case throttled(Double)
        case failed(Double)
    }

    /// What the last frame's write did, for the trace.
    private enum FrameNote: CustomStringConvertible {
        case unchanged
        case throttled(Double)
        case sent(Int, took: Double)
        case failed

        var description: String {
            switch self {
            case .unchanged: "same"
            case .throttled(let wait): "throttled(\(Int(wait * 1000))ms)"
            case .sent(let raw, let took): "SENT \(raw) in \(String(format: "%.1f", took * 1000))ms"
            case .failed: "FAILED"
            }
        }
    }

    private let queue = DispatchQueue(label: "local.protypeultra.lighting", qos: .userInteractive)
    private let transportFactory: TransportFactory
    private let clock: () -> Double
    private let wait: (TimeInterval) -> Void
    private var timer: DispatchSourceTimer?
    private let availability = OSAllocatedUnfairLock(initialState: false)
    private var transport: ReportTransport? { didSet { updateAvailability() } }
    private var session: RazerSession?
    private var deviceID: String? { didSet { updateAvailability() } }
    private var wireless = false
    private var settings = LightingSettings()
    private var applied = false
    private var lastOpenAttempt = -10.0
    private var lastWritten = -1
    private var lastWriteTime = -10.0
    private var lastUnconfirmedWriteTime = -10.0
    private var lastActivity = -1000.0
    private var candleActivity = -1000.0
    private var candlePausedForIdle = false
    private var keysHeld = false
    private var lastTick = 0.0
    private var consecutiveFailures = 0
    // Exposed internally for deterministic unit tests.
    internal private(set) var scheduledDelay: Double?
    // Trace only: when the pending tick should fire, and what the last write did.
    private var tickDeadline: Double?
    private var frameNote = FrameNote.unchanged
    // Animation state, all in perceptual 0…1 space.
    private var level = 1.0
    private var flameWalk = 0.0
    private var flameTarget = 0.0
    private var nextFlameChange = 0.0
    private var phases = (0..<3).map { _ in Double.random(in: 0..<(2 * .pi)) }

    /// Short bursts (reactive rises/fades) and wired animations run at 30 Hz fire-and-forget
    /// so dim fade ends step down one level at a time. Continuous wireless candle cannot run
    /// unacknowledged at 30 Hz: the 2.4 GHz receiver needs ~120 ms per control command, and
    /// sustained fire-and-forget flooding wedges the keyboard until power-cycled. Wireless
    /// candle instead uses confirmed writes paced around 6 Hz with a quiet RF gap between
    /// commands, and pauses once idle so the keyboard can sleep cleanly.
    private static let burstFrameInterval = 1.0 / 30
    internal static let wirelessCandleInterval = 1.0 / 6
    internal static let wirelessCandleMinGap = 0.04
    internal static let wirelessCandleIdleSeconds = 300.0
    private static let wirelessSettleInterval = 0.13
    private static let wiredSettleInterval = 0.08
    /// How long reactive lighting stays full after the last key goes down or up. Longer
    /// than the ordinary gaps between keystrokes, so the light holds steady while you
    /// type and fades only once you pause.
    private static let typingHold = 0.5
    private static let maxTransportFailuresBeforeDrop = 3
    /// The LED driver is roughly linear in power; eyes are not. Fading in this space
    /// keeps the steps even from dim to bright.
    private static let gamma = 2.2

    private var isWirelessCandle: Bool { wireless && settings.mode == .candle }
    private var frameInterval: Double { isWirelessCandle ? Self.wirelessCandleInterval : Self.burstFrameInterval }
    private var now: Double { clock() }

    public init(
        transportFactory: @escaping TransportFactory = { deviceID in
            let transport = try HIDTransport(deviceID: deviceID)
            return (transport, transport.wireless)
        },
        clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime },
        wait: @escaping (TimeInterval) -> Void = Thread.sleep
    ) {
        self.transportFactory = transportFactory
        self.clock = clock
        self.wait = wait
    }

    public func start() {
        queue.async { [self] in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            scheduleTick()
            timer.activate()
        }
    }

    // MARK: Inputs from the rest of the helper (any thread)

    public func setDevice(_ id: String?, wireless: Bool) {
        queue.async { [self] in
            guard id != deviceID || wireless != self.wireless else { return }
            HelperLog.lighting.info("Lighting device changed: \(id ?? "none", privacy: .public) wireless=\(wireless)")
            deviceID = id
            self.wireless = wireless
            resetTransport()
            keysHeld = false
            lastActivity = -1000
            candleActivity = now
            scheduleTick()
        }
    }

    public func update(_ next: LightingSettings) {
        queue.async { [self] in
            guard next != settings else { return }
            HelperLog.lighting.info("Lighting settings mode=\(next.mode.rawValue, privacy: .public) managed=\(next.managed) brightness=\(next.brightness) fade=\(next.fadeSeconds, format: .fixed(precision: 2)) idle=\(next.idleFraction, format: .fixed(precision: 2)) flicker=\(next.flicker, format: .fixed(precision: 2))")
            if next.mode != settings.mode || next.managed != settings.managed ||
                (next.mode == .staticWhite && (next.brightness == 0) != (settings.brightness == 0)) {
                applied = false
            }
            if next.mode == .candle {
                candleActivity = now
                candlePausedForIdle = false
            }
            settings = next
            scheduleTick()
        }
    }

    /// Reactive lighting stays full while you type and fades once no key has gone down
    /// or up for `typingHold`. Wireless candle pauses after idle and wakes on the next key.
    public func keysChanged(anyHeld: Bool) {
        queue.async { [self] in
            let wasHeld = keysHeld
            keysHeld = anyHeld
            lastActivity = now
            candleActivity = now
            guard settings.managed, deviceID != nil else { return }
            switch settings.mode {
            case .reactive:
                let action = reactToKeys(anyHeld: anyHeld, wasHeld: wasHeld)
                HelperLog.trace.debug("key t=\(self.now, format: .fixed(precision: 3)) held=\(anyHeld ? 1 : 0) level=\(self.level, format: .fixed(precision: 3)) written=\(self.lastWritten) sinceWrite=\(self.now - self.lastWriteTime, format: .fixed(precision: 3)) -> \(action, privacy: .public) next=\(self.scheduledDelay ?? -1, format: .fixed(precision: 3))")
            case .candle where wireless:
                if let action = wakeWirelessCandle() {
                    HelperLog.trace.debug("key t=\(self.now, format: .fixed(precision: 3)) candle -> \(action, privacy: .public) next=\(self.scheduledDelay ?? -1, format: .fixed(precision: 3))")
                }
            default:
                break
            }
        }
    }

    private func wakeWirelessCandle() -> String? {
        if candlePausedForIdle || scheduledDelay == nil {
            candlePausedForIdle = false
            lastTick = 0
            scheduleTick(after: frameWait(now) ?? 0)
            return "resume candle"
        }
        if (!applied || consecutiveFailures > 0), (scheduledDelay ?? .infinity) > Self.wirelessCandleMinGap {
            scheduleTick(after: Self.wirelessCandleMinGap)
            return "retry candle"
        }
        return nil
    }

    /// Schedules the frame a key change calls for. Returns what it did, for the trace.
    private func reactToKeys(anyHeld: Bool, wasHeld: Bool) -> String {
        // A mode apply or an error retry is pending. Never cancel it, which would leave
        // the old effect on. A key press shows the keyboard is awake (a sleeping one
        // answers 0x04), so bring the retry forward to the next frame.
        if !applied || consecutiveFailures > 0 {
            if scheduledDelay.map({ $0 > frameInterval }) ?? true {
                scheduleTick(after: frameInterval)
                return "retry next frame"
            }
            return "retry already due"
        }
        let atFull = abs(1.0 - level) < 0.001 && lastWritten == rawBrightness(1.0)
        if anyHeld {
            // Already at full brightness while typing continues: stop waking the timer.
            if atFull {
                scheduledDelay = nil
                tickDeadline = nil
                lastTick = 0
                timer?.schedule(deadline: .distantFuture)
                return "at full, timer off"
            }
            let remaining = max(0, frameInterval - (now - lastWriteTime))
            if scheduledDelay == nil || remaining < (scheduledDelay ?? .infinity) {
                scheduleTick(after: remaining)
                return "rise"
            }
            return "frame already due"
        } else if wasHeld || scheduledDelay == nil {
            if atFull {
                // The fade after the hold starts with a one-frame step, not one spanning it.
                lastTick = 0
                scheduleTick(after: Self.typingHold)
                return "hold"
            } else if scheduledDelay == nil {
                scheduleTick(after: max(0, frameInterval - (now - lastWriteTime)))
                return "resume"
            }
        }
        return "no change"
    }

    public func handleWake() {
        queue.async { [self] in
            HelperLog.lighting.info("System wake: resetting lighting transport")
            resetTransport()
            keysHeld = false
            lastActivity = -1000
            candleActivity = now
            scheduleTick()
        }
    }

    public var available: Bool { availability.withLock { $0 } }

    /// The app's and CLI's own hardware traffic, serialized with the animation.
    public func exchange(_ packet: [UInt8]) throws -> [UInt8] {
        try queue.sync {
            guard let transport = try openIfNeeded() else { throw RazerError.unavailable("No configuration interface. Connect the USB cable or receiver.") }
            // Wait for any recent fire-and-forget SET_REPORT to clear the receiver before
            // starting a synchronous SET_REPORT/GET_REPORT exchange.
            settleUnconfirmedWrite()
            // The animation stood still while this held the queue (about 120 ms per command
            // over the receiver). It resumes a frame later, from where it stopped, rather
            // than writing at once or jumping by the whole stall.
            let started = now
            defer {
                lastWriteTime = now
                lastTick = 0
            }
            let command = packet.count >= 8 ? String(format: "%02X:%02X", packet[6], packet[7]) : "?"
            do {
                let response = try transport.exchange(packet)
                lastUnconfirmedWriteTime = -10
                consecutiveFailures = 0
                let status = response.first ?? 0
                if status != 2 {
                    HelperLog.lighting.warning("Proxied command \(command, privacy: .public) returned status 0x\(String(format: "%02X", status), privacy: .public)")
                }
                HelperLog.trace.debug("proxy t=\(started, format: .fixed(precision: 3)) cmd=\(command, privacy: .public) status=0x\(String(format: "%02X", status), privacy: .public) took=\((self.now - started) * 1000, format: .fixed(precision: 1))ms")
                return response
            } catch {
                HelperLog.trace.debug("proxy t=\(started, format: .fixed(precision: 3)) cmd=\(command, privacy: .public) took=\((self.now - started) * 1000, format: .fixed(precision: 1))ms FAILED")
                _ = handleError(error, context: "proxy exchange")
                throw error
            }
        }
    }

    // MARK: Test helpers

    internal func stepForTesting() -> Double? {
        queue.sync {
            tick()
            return scheduledDelay
        }
    }

    internal func flushForTesting() {
        queue.sync {}
    }

    // MARK: Queue-only

    private func updateAvailability() {
        availability.withLock { $0 = transport != nil || deviceID != nil }
    }

    private func resetTransport() {
        transport = nil
        session = nil
        applied = false
        lastWritten = -1
        lastOpenAttempt = -10
        lastUnconfirmedWriteTime = -10
        candlePausedForIdle = false
        lastTick = 0
        consecutiveFailures = 0
    }

    private func settleUnconfirmedWrite() {
        let window = wireless ? Self.wirelessSettleInterval : Self.wiredSettleInterval
        let elapsed = now - lastUnconfirmedWriteTime
        if elapsed < window {
            wait(window - elapsed)
        }
    }

    private func scheduleTick(after delay: Double = 0) {
        guard settings.managed, deviceID != nil else {
            scheduledDelay = nil
            tickDeadline = nil
            timer?.schedule(deadline: .distantFuture)
            return
        }
        scheduledDelay = delay
        tickDeadline = now + delay
        let leeway: DispatchTimeInterval = delay >= 1 ? .milliseconds(100) : .milliseconds(3)
        timer?.schedule(deadline: .now() + delay, leeway: leeway)
    }

    private func openIfNeeded() throws -> ReportTransport? {
        if let transport { return transport }
        guard let deviceID, now - lastOpenAttempt >= 2 else { return nil }
        lastOpenAttempt = now
        do {
            let opened = try transportFactory(deviceID)
            transport = opened.transport
            session = RazerSession(transport: opened.transport, wireless: opened.wireless, wait: wait)
            applied = false
            lastWritten = -1
            consecutiveFailures = 0
            HelperLog.lighting.info("Opened control interface for \(deviceID, privacy: .public) wireless=\(opened.wireless)")
            return opened.transport
        } catch RazerError.unavailable {
            return nil
        } catch {
            HelperLog.lighting.error("Failed to open control interface for \(deviceID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    private func handleError(_ error: Error, context: String) -> Double {
        if case RazerError.unavailable = error {
            HelperLog.lighting.warning("Lighting \(context, privacy: .public) unavailable: \(error.localizedDescription, privacy: .public)")
            transport = nil
            session = nil
            applied = false
            consecutiveFailures = 0
            return 2.0
        }
        if case RazerError.deviceStatus(0x04) = error, wireless {
            consecutiveFailures += 1
            if consecutiveFailures >= Self.maxTransportFailuresBeforeDrop {
                // The wireless keyboard went to sleep or turned off while the USB receiver
                // stayed attached. Mark mode unapplied so it re-applies cleanly once awake,
                // without tearing down the receiver handle or hammering the RF link.
                applied = false
            }
            let backoff = min(10.0, 1.0 * pow(2.0, Double(min(consecutiveFailures - 1, 4))))
            if consecutiveFailures <= 3 {
                HelperLog.lighting.info("Wireless keyboard unreachable for \(context, privacy: .public) (status 0x04); backing off \(backoff, format: .fixed(precision: 1))s")
            }
            return backoff
        }
        consecutiveFailures += 1
        if consecutiveFailures >= Self.maxTransportFailuresBeforeDrop {
            HelperLog.lighting.error("Lighting \(context, privacy: .public) failed \(self.consecutiveFailures) times (\(error.localizedDescription, privacy: .public)); reopening control interface")
            transport = nil
            session = nil
            applied = false
            consecutiveFailures = 0
            return 2.0
        }
        let backoff = min(2.0, 0.5 * pow(2.0, Double(consecutiveFailures - 1)))
        HelperLog.lighting.warning("Lighting \(context, privacy: .public) error #\(self.consecutiveFailures) (\(error.localizedDescription, privacy: .public)); backing off \(backoff, format: .fixed(precision: 2))s")
        return backoff
    }

    private func tick() {
        // The pending tick is this one. Whatever runs next must be scheduled again;
        // a stale value here made key presses think a tick was already coming.
        scheduledDelay = nil
        let late = tickDeadline.map { now - $0 } ?? 0
        tickDeadline = nil
        guard settings.managed, deviceID != nil else { return }
        guard (try? openIfNeeded()) != nil, let session else {
            scheduleTick(after: 2)
            return
        }
        if !applied {
            if let retryDelay = applyMode(session) {
                scheduleTick(after: retryDelay)
                return
            }
        }
        let now = now
        // Frames are scheduled one interval apart, so a longer gap is a pause (a hold, a
        // proxied read). Resume with about a frame's step rather than jumping ahead.
        let dt = lastTick == 0 ? frameInterval : min(frameInterval * 1.5, now - lastTick)
        defer {
            if settings.mode == .reactive || settings.mode == .candle {
                HelperLog.trace.debug("frame t=\(now, format: .fixed(precision: 3)) \(self.settings.mode.rawValue, privacy: .public) held=\(self.keysHeld ? 1 : 0) sinceKey=\(now - self.lastActivity, format: .fixed(precision: 3)) dt=\(dt, format: .fixed(precision: 3)) late=\(late * 1000, format: .fixed(precision: 1))ms level=\(self.level, format: .fixed(precision: 3)) raw=\(self.rawBrightness(self.level)) \(self.frameNote, privacy: .public) next=\(self.scheduledDelay ?? -1, format: .fixed(precision: 3))")
            }
        }
        switch settings.mode {
        case .reactive:
            // Target: full while typing, then the idle level. The level chases it
            // exponentially: a quick rise, and a fade that takes the same fraction off every
            // frame, so its dim end steps down one level at a time. An eased curve that
            // reached the target on time instead halved the light each frame at the end.
            let target = keysHeld || now - lastActivity < Self.typingHold ? 1.0 : settings.idleFraction
            let settled = abs(target - level) < 0.001
            // Too soon after the last write (a proxied read just used the link): wait
            // without advancing, so the next frame is an ordinary step.
            if !settled, let wait = frameWait(now) {
                frameNote = .throttled(wait)
                scheduleTick(after: wait)
                return
            }
            lastTick = now
            let tau = target > level ? 0.06 : max(0.2, settings.fadeSeconds / 3)
            level = settled ? target : level + (target - level) * (1 - exp(-dt / tau))
            switch write(level, session, now: now) {
            case .ok:
                if !settled {
                    scheduleTick(after: frameInterval)
                } else {
                    // Holding steady, so the next change starts with a one-frame step
                    // rather than one that spans the pause.
                    lastTick = 0
                    if !keysHeld && target != settings.idleFraction {
                        scheduleTick(after: max(0, Self.typingHold - (now - lastActivity)))
                    }
                }
            case .throttled(let delay), .failed(let delay):
                scheduleTick(after: delay)
            }
        case .candle:
            if wireless && !keysHeld && now - candleActivity >= Self.wirelessCandleIdleSeconds {
                lastTick = 0
                if !candlePausedForIdle {
                    candlePausedForIdle = true
                    HelperLog.lighting.info("Pausing wireless candle after \(Int(Self.wirelessCandleIdleSeconds))s idle")
                }
                frameNote = .unchanged
                return
            }
            candlePausedForIdle = false
            if let wait = frameWait(now) {
                frameNote = .throttled(wait)
                scheduleTick(after: wait)
                return
            }
            lastTick = now
            // A flame: three slow waves plus a slowly wandering target. No per-frame noise.
            let t = now
            let waves = 0.5 * sin(2 * .pi * 0.37 * t + phases[0]) + 0.3 * sin(2 * .pi * 0.83 * t + phases[1]) + 0.2 * sin(2 * .pi * 1.31 * t + phases[2])
            if t >= nextFlameChange { flameTarget = Double.random(in: -1...1); nextFlameChange = t + Double.random(in: 1.2...3.0) }
            flameWalk += (flameTarget - flameWalk) * (1 - exp(-dt / 0.9))
            let flame = 0.55 * waves + 0.45 * flameWalk          // −1 … 1
            let depth = settings.flicker * 0.6                    // how far below full it dips
            level = 1 - depth * (0.5 + 0.5 * flame)
            let interval = frameInterval
            switch write(level, session, now: now, confirmed: wireless) {
            case .ok:
                if wireless {
                    let took = max(0, clock() - now)
                    scheduleTick(after: max(Self.wirelessCandleMinGap, interval - took))
                } else {
                    scheduleTick(after: interval)
                }
            case .throttled(let delay), .failed(let delay):
                scheduleTick(after: delay)
            }
        case .staticWhite, .breathing:
            lastTick = now
            if case .failed(let delay) = write(1, session, now: now, confirmed: true) {
                scheduleTick(after: delay)
            }
        }
    }

    private func applyMode(_ session: RazerSession) -> Double? {
        do {
            settleUnconfirmedWrite()
            switch settings.mode {
            case .staticWhite:
                _ = try session.perform(.effect(settings.brightness == 0 ? .off : .staticWhite))
            case .reactive, .candle:
                _ = try session.perform(.effect(.staticWhite))
            case .breathing: _ = try session.perform(.effect(.breathing))
            }
            level = settings.mode == .reactive && !keysHeld && now - lastActivity >= Self.typingHold ? settings.idleFraction : 1
            let initial = rawBrightness(level)
            _ = try session.perform(.brightness(UInt8(initial)))
            lastUnconfirmedWriteTime = -10
            lastWritten = initial
            lastWriteTime = clock()
            lastTick = 0
            flameWalk = 0; flameTarget = 0; nextFlameChange = 0
            consecutiveFailures = 0
            applied = true
            HelperLog.lighting.info("Applied lighting mode=\(self.settings.mode.rawValue, privacy: .public) initial=\(initial)")
            return nil
        } catch {
            return handleError(error, context: "mode apply")
        }
    }

    private func rawBrightness(_ fraction: Double) -> Int {
        let clamped = min(1, max(0, fraction))
        return Int((Double(settings.brightness) * pow(clamped, Self.gamma)).rounded())
    }

    /// How long until a frame may go out, or nil if it may now. Frames stay paced on
    /// the wire, including after a proxied read.
    private func frameWait(_ now: Double) -> Double? {
        let elapsed = now - lastWriteTime
        if isWirelessCandle {
            return elapsed < Self.wirelessCandleMinGap * 0.9 ? max(0.005, Self.wirelessCandleMinGap - elapsed) : nil
        }
        return elapsed < frameInterval * 0.9 ? max(0.005, frameInterval - elapsed) : nil
    }

    private func write(_ fraction: Double, _ session: RazerSession, now: Double, confirmed: Bool = false) -> WriteOutcome {
        let raw = rawBrightness(fraction)
        if raw == lastWritten { frameNote = .unchanged; return .ok }
        if !confirmed || isWirelessCandle, let wait = frameWait(now) {
            frameNote = .throttled(wait)
            return .throttled(wait)
        }
        do {
            let command = RazerCommand.brightness(UInt8(raw))
            if confirmed { settleUnconfirmedWrite() }
            let started = clock()
            if confirmed {
                _ = try session.perform(command)
                lastUnconfirmedWriteTime = -10
            } else {
                try session.send(command)
                lastUnconfirmedWriteTime = clock()
            }
            let finished = clock()
            frameNote = .sent(raw, took: finished - started)
            lastWritten = raw
            lastWriteTime = finished
            consecutiveFailures = 0
            return .ok
        } catch {
            frameNote = .failed
            return .failed(handleError(error, context: "brightness write"))
        }
    }
}
