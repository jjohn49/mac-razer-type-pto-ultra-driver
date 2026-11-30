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

    private let queue = DispatchQueue(label: "local.protypeultra.lighting", qos: .userInteractive)
    private let transportFactory: TransportFactory
    private let clock: () -> Double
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
    private var lastActivity = -1000.0
    private var keysHeld = false
    private var lastTick = 0.0
    private var consecutiveFailures = 0
    // Exposed internally for deterministic unit tests.
    internal private(set) var scheduledDelay: Double?
    // Animation state, all in perceptual 0…1 space.
    private var level = 1.0
    private var flameWalk = 0.0
    private var flameTarget = 0.0
    private var nextFlameChange = 0.0
    private var phases = (0..<3).map { _ in Double.random(in: 0..<(2 * .pi)) }

    /// The HyperSpeed 2.4 GHz receiver needs ~120 ms per control command, so pace
    /// wireless animations at 8 Hz (125 ms) to avoid saturating the RF link.
    private var frameInterval: Double { wireless ? 1.0 / 8 : 1.0 / 30 }
    /// Coalesce tiny intermediate brightness steps on wireless while always hitting exact endpoints.
    private static let wirelessMinStep = 4
    private static let maxTransportFailuresBeforeDrop = 3
    /// The LED driver is roughly linear in power; eyes are not. Fading in this space
    /// keeps the steps even from dim to bright.
    private static let gamma = 2.2

    private var now: Double { clock() }

    public init(
        transportFactory: @escaping TransportFactory = { deviceID in
            let transport = try HIDTransport(deviceID: deviceID)
            return (transport, transport.wireless)
        },
        clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.transportFactory = transportFactory
        self.clock = clock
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
            scheduleTick()
        }
    }

    public func update(_ next: LightingSettings) {
        queue.async { [self] in
            guard next != settings else { return }
            if next.mode != settings.mode || next.managed != settings.managed ||
                (next.mode == .staticWhite && (next.brightness == 0) != (settings.brightness == 0)) {
                applied = false
            }
            settings = next
            scheduleTick()
        }
    }

    /// Reactive lighting stays full while a key is held and fades after the last release.
    public func keysChanged(anyHeld: Bool) {
        queue.async { [self] in
            let wasHeld = keysHeld
            keysHeld = anyHeld
            lastActivity = now
            guard settings.mode == .reactive, settings.managed, deviceID != nil else { return }
            let atFull = abs(1.0 - level) < 0.001 && lastWritten == rawBrightness(1.0)
            if anyHeld {
                // Already at full brightness while typing continues: stop waking the timer.
                if atFull {
                    scheduledDelay = nil
                    timer?.schedule(deadline: .distantFuture)
                    return
                }
                let remaining = max(0, frameInterval - (now - lastWriteTime))
                if scheduledDelay == nil || remaining < (scheduledDelay ?? .infinity) {
                    scheduleTick(after: remaining)
                }
            } else if wasHeld || scheduledDelay == nil {
                if atFull {
                    scheduleTick(after: 0.12)
                } else if scheduledDelay == nil {
                    scheduleTick(after: max(0, frameInterval - (now - lastWriteTime)))
                }
            }
        }
    }

    public func handleWake() {
        queue.async { [self] in
            HelperLog.lighting.info("System wake: resetting lighting transport")
            resetTransport()
            keysHeld = false
            lastActivity = -1000
            scheduleTick()
        }
    }

    public var available: Bool { availability.withLock { $0 } }

    /// The app's and CLI's own hardware traffic, serialized with the animation.
    public func exchange(_ packet: [UInt8]) throws -> [UInt8] {
        try queue.sync {
            guard let transport = try openIfNeeded() else { throw RazerError.unavailable("No configuration interface. Connect the USB cable or receiver.") }
            do {
                let response = try transport.exchange(packet)
                consecutiveFailures = 0
                return response
            } catch {
                _ = handleError(error, context: "proxy exchange")
                throw error
            }
        }
    }

    // MARK: Test helpers

    internal func stepForTesting() -> Double? {
        queue.sync {
            scheduledDelay = nil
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
        lastTick = 0
        consecutiveFailures = 0
    }

    private func scheduleTick(after delay: Double = 0) {
        guard settings.managed, deviceID != nil else {
            scheduledDelay = nil
            timer?.schedule(deadline: .distantFuture)
            return
        }
        scheduledDelay = delay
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
            session = RazerSession(transport: opened.transport, wireless: opened.wireless)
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
        let dt = lastTick == 0 ? frameInterval : min(0.25, now - lastTick)
        lastTick = now
        switch settings.mode {
        case .reactive:
            // Target: full while a key is held and for a moment after, then the idle level. The level
            // chases the target exponentially: a quick rise, then a long settle with no
            // corner at the end.
            let target = keysHeld || now - lastActivity < 0.12 ? 1.0 : settings.idleFraction
            let tau = target > level ? 0.06 : max(0.2, settings.fadeSeconds / 3)
            let settled = abs(target - level) < 0.001
            level = settled ? target : level + (target - level) * (1 - exp(-dt / tau))
            switch write(level, session, now: now, exact: settled) {
            case .ok:
                if !settled {
                    scheduleTick(after: frameInterval)
                } else if !keysHeld && target != settings.idleFraction {
                    scheduleTick(after: max(0, 0.12 - (now - lastActivity)))
                } else {
                    lastTick = 0
                }
            case .throttled(let delay), .failed(let delay):
                scheduleTick(after: delay)
            }
        case .candle:
            // A flame: three slow waves plus a slowly wandering target. No per-frame noise.
            let t = now
            let waves = 0.5 * sin(2 * .pi * 0.37 * t + phases[0]) + 0.3 * sin(2 * .pi * 0.83 * t + phases[1]) + 0.2 * sin(2 * .pi * 1.31 * t + phases[2])
            if t >= nextFlameChange { flameTarget = Double.random(in: -1...1); nextFlameChange = t + Double.random(in: 1.2...3.0) }
            flameWalk += (flameTarget - flameWalk) * (1 - exp(-dt / 0.9))
            let flame = 0.55 * waves + 0.45 * flameWalk          // −1 … 1
            let depth = settings.flicker * 0.6                    // how far below full it dips
            level = 1 - depth * (0.5 + 0.5 * flame)
            switch write(level, session, now: now) {
            case .ok:
                scheduleTick(after: frameInterval)
            case .throttled(let delay), .failed(let delay):
                scheduleTick(after: delay)
            }
        case .staticWhite, .breathing:
            if case .failed(let delay) = write(1, session, now: now, confirmed: true, exact: true) {
                scheduleTick(after: delay)
            }
        }
    }

    private func applyMode(_ session: RazerSession) -> Double? {
        do {
            switch settings.mode {
            case .staticWhite:
                _ = try session.perform(.effect(settings.brightness == 0 ? .off : .staticWhite))
            case .reactive, .candle:
                _ = try session.perform(.effect(.staticWhite))
            case .breathing: _ = try session.perform(.effect(.breathing))
            }
            level = settings.mode == .reactive && !keysHeld && now - lastActivity >= 0.12 ? settings.idleFraction : 1
            let initial = rawBrightness(level)
            _ = try session.perform(.brightness(UInt8(initial)))
            lastWritten = initial
            lastWriteTime = now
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

    private func write(_ fraction: Double, _ session: RazerSession, now: Double, confirmed: Bool = false, exact: Bool = false) -> WriteOutcome {
        let raw = rawBrightness(fraction)
        if raw == lastWritten { return .ok }
        if wireless && !confirmed && !exact && raw != 0 && raw != Int(settings.brightness) && abs(raw - lastWritten) < Self.wirelessMinStep {
            return .ok
        }
        let elapsed = now - lastWriteTime
        guard confirmed || elapsed >= frameInterval * 0.9 else {
            return .throttled(max(0.005, frameInterval - elapsed))
        }
        do {
            let command = RazerCommand.brightness(UInt8(raw))
            if confirmed { _ = try session.perform(command) }
            else { try session.send(command) }
            lastWritten = raw
            lastWriteTime = now
            consecutiveFailures = 0
            return .ok
        } catch {
            return .failed(handleError(error, context: "brightness write"))
        }
    }
}
