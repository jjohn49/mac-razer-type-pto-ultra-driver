import Foundation
import XCTest
@testable import KeyboardCore
@testable import ProTypeHelperCore

private final class RecordingTransport: ReportTransport {
    var exchanged: [[UInt8]] = []
    var sent: [[UInt8]] = []
    var failSendError: Error?
    var failExchangeError: Error?
    var replyStatus: UInt8 = 2
    /// Runs inside each exchange, for example to let a fake clock advance by its duration.
    var onExchange: (() -> Void)?

    func exchange(_ request: [UInt8]) throws -> [UInt8] {
        onExchange?()
        if let failExchangeError { throw failExchangeError }
        exchanged.append(request)
        var reply = request
        reply[0] = replyStatus
        reply[88] = RazerCommand.checksum(reply)
        return reply
    }

    func send(_ request: [UInt8]) throws {
        if let failSendError { throw failSendError }
        sent.append(request)
    }
}

/// For tests that run the real timer: writes arrive on the lighting queue while the
/// test thread reads.
private final class LockedRecordingTransport: ReportTransport {
    private let lock = NSLock()
    private var exchangedPackets: [[UInt8]] = []
    private var sentPackets: [[UInt8]] = []
    var exchanged: [[UInt8]] { lock.withLock { exchangedPackets } }
    var sent: [[UInt8]] { lock.withLock { sentPackets } }

    func exchange(_ request: [UInt8]) throws -> [UInt8] {
        lock.withLock { exchangedPackets.append(request) }
        var reply = request
        reply[0] = 2
        reply[88] = RazerCommand.checksum(reply)
        return reply
    }

    func send(_ request: [UInt8]) throws {
        lock.withLock { sentPackets.append(request) }
    }
}

private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.02)
    }
    return condition()
}

final class LightingServiceTests: XCTestCase {
    /// Runs the real timer, which calls `tick` directly. Switching to reactive settles at
    /// the idle level with nothing left to animate; a key press must still wake it.
    func testReactiveKeyPressWakesTheRealTimerAfterSettlingAtIdle() {
        let transport = LockedRecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, false) })
        service.start()
        service.setDevice("631:USB:1", wireless: false)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 255
        settings.idleFraction = 0
        settings.fadeSeconds = 0.6
        service.update(settings)

        XCTAssertTrue(waitUntil { transport.exchanged.count >= 2 }, "The timer should apply reactive mode")
        Thread.sleep(forTimeInterval: 0.2)
        let before = transport.sent.count

        service.keysChanged(anyHeld: true)
        XCTAssertTrue(waitUntil(timeout: 1) { transport.sent.count > before },
                      "A key press after settling must start the ramp to full brightness")
    }

    /// While typing at full brightness the timer sleeps between frames. The fade that
    /// follows must start with a one-frame step, not one that spans the whole pause.
    func testFadeAfterTypingAtFullStartsWithAOneFrameStep() {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, true) }, clock: { now })
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 142
        settings.idleFraction = 0
        settings.fadeSeconds = 1
        service.update(settings)
        service.flushForTesting()
        _ = service.stepForTesting()

        // Rise toward full, running each frame when the timer would. A second key goes
        // down between frames; once the light reads full, that key puts the timer to sleep.
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        var delay = service.stepForTesting()
        var asleep = false
        for _ in 0..<30 {
            guard let wait = delay else { break }
            now += min(0.01, wait)
            service.keysChanged(anyHeld: true)
            service.flushForTesting()
            guard let pending = service.scheduledDelay else { asleep = true; break }
            now += pending
            delay = service.stepForTesting()
        }
        XCTAssertTrue(asleep, "A key press at full brightness should put the timer to sleep")
        XCTAssertEqual(transport.sent.last?[10], 142)

        // Keep typing at full; the timer never fires between these keys.
        for _ in 0..<3 {
            now += 0.1
            service.keysChanged(anyHeld: false)
            service.flushForTesting()
            now += 0.1
            service.keysChanged(anyHeld: true)
            service.flushForTesting()
        }
        now += 0.1
        service.keysChanged(anyHeld: false)
        service.flushForTesting()

        // Stop typing; run the timer until the fade writes its first step. A real timer
        // fires just after its deadline, never on it.
        delay = service.scheduledDelay
        var firstStep: Int?
        for _ in 0..<10 {
            guard let wait = delay else { break }
            now += wait + 0.001
            delay = service.stepForTesting()
            if let value = transport.sent.last.map({ Int($0[10]) }), value < 142 { firstStep = value; break }
        }
        // One 30 Hz frame of a 1 s fade lands near 114; a step spanning the pause lands lower
        // (102 at the most a frame may cover, 27 for a quarter second).
        XCTAssertGreaterThanOrEqual(firstStep ?? 0, 110, "The fade's first step should cover one frame, not the pause")
    }

    /// Seen on hardware as 151 → 29 in one frame. The light reads full a frame before the
    /// rise settles; a key released in that frame starts the hold, and the first fade step
    /// after it spanned a quarter second instead of one frame.
    func testFadeAfterAHoldStartedBeforeTheRiseSettledStartsWithOneFrame() {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, true) }, clock: { now })
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 151
        settings.idleFraction = 0
        settings.fadeSeconds = 1
        service.update(settings)
        service.flushForTesting()
        _ = service.stepForTesting()

        // Rise until full goes out, then one more frame: the light reads full but the
        // rise has not settled, so a frame is still pending.
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        var delay = service.stepForTesting()
        for _ in 0..<20 where transport.sent.last?[10] != 151 {
            guard let wait = delay else { break }
            now += wait + 0.001
            delay = service.stepForTesting()
        }
        XCTAssertEqual(transport.sent.last?[10], 151)
        now += (delay ?? 0) + 0.001
        delay = service.stepForTesting()
        XCTAssertNotNil(delay, "The rise should still be settling")

        now += 0.01
        service.keysChanged(anyHeld: false)
        service.flushForTesting()
        XCTAssertEqual(service.scheduledDelay ?? -1, 0.5, accuracy: 0.01, "Releasing at full should start the hold")
        now += 0.501
        _ = service.stepForTesting()
        let first = Int(transport.sent.last?[10] ?? 0)
        // One 30 Hz frame lands near 121; a quarter second landed on 29.
        XCTAssertGreaterThanOrEqual(first, 115, "The first fade step should cover one frame, not a quarter second")
    }

    /// The dim end of a fade is where steps show, because each one is a large share of
    /// the light that is left. Before the security rework the fade took the same fraction
    /// off every frame at 30 Hz and ended one level at a time. An eased curve at 15 Hz
    /// ended 21 → 11 → 5 → 2 → 0 and looked jittery. Timers here fire 4 ms late, as the
    /// trace showed on hardware.
    func testReactiveFadeEndsOneLevelAtATime() {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, true) }, clock: { now })
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 151
        settings.idleFraction = 0
        settings.fadeSeconds = 1
        service.update(settings)
        service.flushForTesting()
        _ = service.stepForTesting()

        // Rise to full and settle, then release.
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        var delay = service.stepForTesting()
        while let wait = delay {
            now += wait + 0.004
            delay = service.stepForTesting()
        }
        XCTAssertEqual(transport.sent.last?[10], 151)
        service.keysChanged(anyHeld: false)
        service.flushForTesting()
        delay = service.scheduledDelay

        // Run every frame until the fade settles.
        var raws: [Int] = []
        for _ in 0..<200 {
            guard let wait = delay else { break }
            now += wait + 0.004
            let count = transport.sent.count
            delay = service.stepForTesting()
            if transport.sent.count > count, let raw = transport.sent.last.map({ Int($0[10]) }) { raws.append(raw) }
        }
        XCTAssertNil(delay, "The fade should settle")
        XCTAssertEqual(raws.last, 0, "The fade should land exactly on off")
        XCTAssertTrue(zip(raws, raws.dropFirst()).allSatisfy { $0 > $1 }, "Every write should be dimmer than the last: \(raws)")
        // Below 21 no step may take more than about a quarter of what is left; the last few
        // go one level at a time.
        for (a, b) in zip(raws, raws.dropFirst()) where a <= 21 {
            XCTAssertLessThanOrEqual(a - b, max(1, Int((Double(a) * 0.3).rounded(.up))), "Fade ends in big steps: \(raws)")
        }
        XCTAssertTrue(raws.contains(2) && raws.contains(1), "The fade should pass through 2 and 1 on its way off: \(raws)")
    }

    /// Ordinary typing leaves gaps of a few tenths of a second between keys. The
    /// backlight must hold steady through them instead of dipping after every key.
    func testTypingWithOrdinaryGapsKeepsTheBacklightSteady() {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, true) }, clock: { now })
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 142
        settings.idleFraction = 0
        settings.fadeSeconds = 1
        service.update(settings)
        service.flushForTesting()
        _ = service.stepForTesting()

        func run(for seconds: Double) {
            let end = now + seconds
            while now < end {
                now += 1.0 / 30
                _ = service.stepForTesting()
            }
        }
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        run(for: 0.6)
        XCTAssertEqual(transport.sent.last?[10], 142)

        let start = transport.sent.count
        for _ in 0..<12 {
            service.keysChanged(anyHeld: false)
            service.flushForTesting()
            run(for: 0.3)
            service.keysChanged(anyHeld: true)
            service.flushForTesting()
            run(for: 0.09)
        }
        let dips = transport.sent[start...].map { Int($0[10]) }.filter { $0 < 142 }
        XCTAssertTrue(dips.isEmpty, "Typing with 0.3 s gaps dimmed the backlight to \(dips)")
    }

    /// A mode switch that hits an error (a sleeping keyboard answers 0x04) retries after a
    /// back-off. A key press must not cancel that retry, which would leave the old effect
    /// on. It brings the retry forward instead, since the keyboard is evidently awake.
    func testKeyPressBringsAPendingModeRetryForward() throws {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, true) }, clock: { now })
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .staticWhite
        settings.brightness = 151
        service.update(settings)
        service.flushForTesting()
        XCTAssertNil(service.stepForTesting(), "Static white should apply at full and stop")

        transport.failExchangeError = RazerError.transport("HID operation failed: 0xE00002D6")
        settings.mode = .reactive
        service.update(settings)
        service.flushForTesting()
        now += 0.01
        XCTAssertEqual(service.stepForTesting() ?? 0, 0.5, accuracy: 0.001, "A failed apply should back off")

        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        let retry = try XCTUnwrap(service.scheduledDelay, "The retry must stay scheduled")
        XCTAssertEqual(retry, 1.0 / 30, accuracy: 0.001, "A key press should bring the retry to the next frame")

        transport.failExchangeError = nil
        now += retry + 0.001
        _ = service.stepForTesting()
        let applied = transport.exchanged.suffix(2).map { Array($0[6...10]) }
        XCTAssertEqual(applied, [[0x0F, 0x02, 1, 5, 1], [0x0F, 0x04, 1, 5, 151]],
                       "Reactive should apply, at full for the held key, once the keyboard answers")
    }

    /// The app's hardware reads share the lighting queue and hold it about 120 ms each
    /// over the receiver. The fade must pick up a frame after them: no write the
    /// instant a read returns, and no step that spans the whole stall.
    func testProxiedReadsPauseTheFadeInsteadOfJumpingIt() throws {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, true) }, clock: { now })
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 142
        settings.idleFraction = 0
        settings.fadeSeconds = 1
        service.update(settings)
        service.flushForTesting()
        _ = service.stepForTesting()

        // Rise to full, release, and let the hold run out so the fade writes its first step.
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        var delay = service.stepForTesting()
        while let wait = delay {
            now += wait + 0.001
            delay = service.stepForTesting()
        }
        XCTAssertEqual(transport.sent.last?[10], 142)
        service.keysChanged(anyHeld: false)
        service.flushForTesting()
        now += (service.scheduledDelay ?? 0) + 0.001
        _ = service.stepForTesting()
        let before = Int(try XCTUnwrap(transport.sent.last)[10])
        XCTAssertLessThan(before, 142, "The fade should have started")

        // A full hardware read from the app: six exchanges, 120 ms each.
        transport.onExchange = { now += 0.12 }
        for _ in 0..<6 { _ = try service.exchange(RazerCommand.firmware.packet(transaction: 0x1F)) }
        transport.onExchange = nil

        let sentAfterRead = transport.sent.count
        delay = service.stepForTesting()
        XCTAssertEqual(transport.sent.count, sentAfterRead, "No brightness write the instant a read returns")
        now += (delay ?? 0) + 0.001
        _ = service.stepForTesting()
        let after = Int(try XCTUnwrap(transport.sent.last)[10])
        // One 30 Hz frame keeps about 80%; a step spanning the stall keeps about 19%.
        XCTAssertGreaterThan(Double(after) / Double(before), 0.75, "Fade jumped from \(before) to \(after) across the read")
    }

    func testStaticZeroBrightnessSendsOffEffectAndReappliesStaticWhenRaised() {
        let now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(
            transportFactory: { _ in (transport, false) },
            clock: { now }
        )
        service.setDevice("631:USB:1", wireless: false)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .staticWhite
        settings.brightness = 0
        service.update(settings)
        service.flushForTesting()

        XCTAssertTrue(service.available)
        let delay = service.stepForTesting()
        XCTAssertNil(delay, "Static white should not keep ticking once applied")
        XCTAssertEqual(transport.exchanged.count, 2)
        // First command: effect .off (0x0F/0x02 with effect byte 0)
        XCTAssertEqual(Array(transport.exchanged[0][6...10]), [0x0F, 0x02, 1, 5, 0])
        // Second command: brightness 0
        XCTAssertEqual(Array(transport.exchanged[1][6...10]), [0x0F, 0x04, 1, 5, 0])

        // Raising brightness from 0 -> 128 must re-apply .staticWhite effect before brightness.
        transport.exchanged.removeAll()
        settings.brightness = 128
        service.update(settings)
        service.flushForTesting()
        XCTAssertNil(service.stepForTesting())
        XCTAssertEqual(transport.exchanged.count, 2)
        XCTAssertEqual(Array(transport.exchanged[0][6...10]), [0x0F, 0x02, 1, 5, 1])
        XCTAssertEqual(Array(transport.exchanged[1][6...10]), [0x0F, 0x04, 1, 5, 128])
    }

    func testReactiveHoldsBrightThenFadesAndStopsTickingWhenSettled() {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(
            transportFactory: { _ in (transport, false) },
            clock: { now }
        )
        service.setDevice("631:USB:1", wireless: false)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 255
        settings.idleFraction = 0.0
        settings.fadeSeconds = 0.6
        service.update(settings)
        service.flushForTesting()

        // Initial apply starts settled at idleFraction (0), so no continuous ticks needed.
        XCTAssertNil(service.stepForTesting())
        XCTAssertEqual(transport.exchanged.last?[10], 0)

        // Pressing a key ramps up at 30 Hz wired interval.
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        now += 0.04
        let wiredDelay = service.stepForTesting()
        XCTAssertNotNil(wiredDelay)
        XCTAssertEqual(wiredDelay ?? 0, 1.0 / 30.0, accuracy: 0.001)
        XCTAssertFalse(transport.sent.isEmpty)

        // Release and advance past the typing hold and the fade until settled; timer must stop.
        service.keysChanged(anyHeld: false)
        service.flushForTesting()
        var settled = false
        for _ in 0..<200 {
            now += 0.05
            if service.stepForTesting() == nil {
                settled = true
                break
            }
        }
        XCTAssertTrue(settled, "Reactive mode should stop scheduling ticks once settled at idleFraction")
        XCTAssertEqual(transport.sent.last?[10], 0)
    }

    func testWirelessCandleUsesConfirmedWritesWithQuietGapAndWakeReapplies() throws {
        var now = 10.0
        var openCount = 0
        let transport = RecordingTransport()
        transport.onExchange = { now += 0.12 }
        let service = LightingService(
            transportFactory: { _ in
                openCount += 1
                return (transport, true)
            },
            clock: { now },
            wait: { now += $0 }
        )
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .candle
        settings.brightness = 200
        service.update(settings)
        service.flushForTesting()

        // First tick applies mode + initial brightness and waits the quiet gap before animating.
        let postApplyDelay = try XCTUnwrap(service.stepForTesting())
        XCTAssertEqual(postApplyDelay, LightingService.wirelessCandleMinGap, accuracy: 0.001)
        XCTAssertEqual(openCount, 1)
        XCTAssertTrue(transport.sent.isEmpty, "Wireless candle must not use unacknowledged fire-and-forget writes")

        // Next frame runs a 120 ms confirmed exchange and leaves >= 40 ms quiet gap (~6 Hz total).
        now += postApplyDelay + 0.001
        let frameStart = now
        let nextDelay = try XCTUnwrap(service.stepForTesting())
        XCTAssertGreaterThanOrEqual(nextDelay, LightingService.wirelessCandleMinGap - 0.001)
        XCTAssertEqual((now - frameStart) + nextDelay, LightingService.wirelessCandleInterval, accuracy: 0.002)
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertGreaterThanOrEqual(transport.exchanged.count, 3)

        // System wake drops transport and forces re-open + re-apply of mode & brightness.
        transport.exchanged.removeAll()
        service.handleWake()
        service.flushForTesting()
        now += 0.1
        _ = service.stepForTesting()
        XCTAssertEqual(openCount, 2)
        XCTAssertEqual(transport.exchanged.count, 2)
    }

    func testWiredCandleStaysAt30HzFireAndForget() throws {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(
            transportFactory: { _ in (transport, false) },
            clock: { now },
            wait: { now += $0 }
        )
        service.setDevice("631:USB:1", wireless: false)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .candle
        settings.brightness = 200
        service.update(settings)
        service.flushForTesting()

        let delay = try XCTUnwrap(service.stepForTesting())
        XCTAssertEqual(delay, 1.0 / 30.0, accuracy: 0.001)
        now += delay + 0.001
        _ = service.stepForTesting()
        XCTAssertFalse(transport.sent.isEmpty, "Wired candle should stay fire-and-forget at 30 Hz")
    }

    /// Skipping small steps suits a reactive fade but makes a flame lurch: over the
    /// receiver, candle must still send every change, however small.
    func testWirelessCandleSendsSmallSteps() {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, true) }, clock: { now }, wait: { now += $0 })
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .candle
        settings.brightness = 200
        settings.flicker = 0.35
        service.update(settings)
        service.flushForTesting()

        for _ in 0..<180 {
            _ = service.stepForTesting()
            now += LightingService.wirelessCandleInterval
        }
        let values = transport.exchanged.filter { $0[6] == 0x0F && $0[7] == 0x04 }.map { Int($0[10]) }
        let smallSteps = zip(values, values.dropFirst()).filter { (1..<4).contains(abs($1 - $0)) }
        XCTAssertFalse(smallSteps.isEmpty, "Candle over the receiver should not drop changes smaller than 4")
    }

    func testWirelessCandlePausesWhenIdleAndWakesOnKeyPress() throws {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(transportFactory: { _ in (transport, true) }, clock: { now }, wait: { now += $0 })
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .candle
        settings.brightness = 180
        service.update(settings)
        service.flushForTesting()

        // Apply and run one animated frame.
        let postApply = try XCTUnwrap(service.stepForTesting())
        now += postApply + 0.001
        XCTAssertNotNil(service.stepForTesting())

        // Advance past the idle timeout with no keys pressed: timer stops and no more packets go out.
        now += LightingService.wirelessCandleIdleSeconds + 1
        let countBeforeIdle = transport.exchanged.count
        XCTAssertNil(service.stepForTesting(), "Wireless candle must stop ticking once idle")
        XCTAssertEqual(transport.exchanged.count, countBeforeIdle)

        // Pressing a key wakes the candle immediately.
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        XCTAssertNotNil(service.scheduledDelay, "A key press must resume paused wireless candle")
        now += (service.scheduledDelay ?? 0) + 0.001
        XCTAssertNotNil(service.stepForTesting())
    }

    func testWirelessSleepStatus04BacksOffWithoutReopeningReceiverAndWakesOnKeyPress() throws {
        var now = 10.0
        var openCount = 0
        let transport = RecordingTransport()
        let service = LightingService(
            transportFactory: { _ in
                openCount += 1
                return (transport, true)
            },
            clock: { now },
            wait: { now += $0 }
        )
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .candle
        settings.brightness = 180
        service.update(settings)
        service.flushForTesting()

        let postApply = try XCTUnwrap(service.stepForTesting())
        XCTAssertEqual(openCount, 1)

        // Keyboard enters sleep (answers status 0x04 while the USB dongle remains attached).
        transport.replyStatus = 0x04
        now += postApply + 0.001
        let b1 = try XCTUnwrap(service.stepForTesting())
        XCTAssertEqual(b1, 1.0, accuracy: 0.001)
        now += b1 + 0.001
        let b2 = try XCTUnwrap(service.stepForTesting())
        XCTAssertEqual(b2, 2.0, accuracy: 0.001)
        now += b2 + 0.001
        let b3 = try XCTUnwrap(service.stepForTesting())
        XCTAssertEqual(b3, 4.0, accuracy: 0.001)
        XCTAssertEqual(openCount, 1, "Status 0x04 should not tear down and reopen the USB receiver")

        // User presses a key: retry is pulled forward immediately, and mode re-applies cleanly once awake.
        transport.replyStatus = 2
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        let wakeRetry = try XCTUnwrap(service.scheduledDelay)
        XCTAssertEqual(wakeRetry, LightingService.wirelessCandleMinGap, accuracy: 0.001)

        transport.exchanged.removeAll()
        now += wakeRetry + 0.001
        _ = service.stepForTesting()
        XCTAssertEqual(openCount, 1)
        let applied = transport.exchanged.prefix(2).map { Array($0[6...10]) }
        XCTAssertEqual(applied, [[0x0F, 0x02, 1, 5, 1], [0x0F, 0x04, 1, 5, 180]])
    }

    func testExchangeWaitsSettleWindowAfterUnconfirmedWirelessWrite() throws {
        var now = 10.0
        var waits: [TimeInterval] = []
        let transport = RecordingTransport()
        let service = LightingService(
            transportFactory: { _ in (transport, true) },
            clock: { now },
            wait: { duration in
                waits.append(duration)
                now += duration
            }
        )
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 180
        settings.idleFraction = 0
        service.update(settings)
        service.flushForTesting()
        _ = service.stepForTesting()

        // Trigger one fire-and-forget reactive brightness write.
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        now += 0.04
        _ = service.stepForTesting()
        XCTAssertFalse(transport.sent.isEmpty)

        // Immediately proxy a battery read 10 ms later: must wait the remaining settle window.
        now += 0.01
        waits.removeAll()
        _ = try service.exchange(RazerCommand.battery.packet(transaction: 0x9F))
        XCTAssertEqual(waits.count, 1)
        XCTAssertEqual(waits[0], 0.12, accuracy: 0.002)

        // A second immediate proxied read needs no extra settle wait.
        waits.removeAll()
        _ = try service.exchange(RazerCommand.charging.packet(transaction: 0x9F))
        XCTAssertTrue(waits.isEmpty)
    }

    func testWirelessReactiveSleepsAtFullAndLandsOnExactEndpoints() {
        var now = 10.0
        let transport = RecordingTransport()
        let service = LightingService(
            transportFactory: { _ in (transport, true) },
            clock: { now },
            wait: { now += $0 }
        )
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .reactive
        settings.brightness = 166
        settings.idleFraction = 0.0
        settings.fadeSeconds = 1.0
        service.update(settings)
        service.flushForTesting()

        XCTAssertNil(service.stepForTesting())
        XCTAssertEqual(transport.exchanged.last?[10], 0)

        // Hold key until settled at full brightness.
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        for _ in 0..<20 {
            now += 0.125
            if service.stepForTesting() == nil { break }
        }
        XCTAssertEqual(transport.sent.last?[10], 166)

        // While already at full brightness, pressing additional keys should not arm immediate ticks or send packets.
        let countAtFull = transport.sent.count
        service.keysChanged(anyHeld: true)
        service.flushForTesting()
        XCTAssertNil(service.scheduledDelay)
        XCTAssertEqual(transport.sent.count, countAtFull)

        // Release and step through the fade until it settles on exactly 0.
        service.keysChanged(anyHeld: false)
        service.flushForTesting()
        XCTAssertEqual(service.scheduledDelay ?? -1, 0.5, accuracy: 0.01)

        var fadeValues: [UInt8] = [166]
        var settled = false
        for _ in 0..<80 {
            now += 0.125
            let nextDelay = service.stepForTesting()
            if let last = transport.sent.last?[10], last != fadeValues.last {
                fadeValues.append(last)
            }
            if nextDelay == nil {
                settled = true
                break
            }
        }
        XCTAssertTrue(settled, "Wireless reactive fade should settle cleanly")
        XCTAssertEqual(fadeValues.last, 0, "Fade must land on exact idle brightness 0")
        XCTAssertLessThanOrEqual(fadeValues.count, 20, "One write per frame at most over the receiver")
    }

    func testTransportErrorsBackOffAndReopenAfterRepeatedFailures() {
        var now = 10.0
        var openCount = 0
        let transport = RecordingTransport()
        let service = LightingService(
            transportFactory: { _ in
                openCount += 1
                return (transport, true)
            },
            clock: { now },
            wait: { now += $0 }
        )
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .candle
        settings.brightness = 200
        service.update(settings)
        service.flushForTesting()

        // Initial apply succeeds.
        _ = service.stepForTesting()
        XCTAssertEqual(openCount, 1)

        // Simulate transient USB/HID transport error on confirmed animation writes.
        transport.failExchangeError = RazerError.transport("HID operation failed: 0xE00002D6")
        now += 0.2
        let firstBackoff = service.stepForTesting() ?? 0
        XCTAssertGreaterThanOrEqual(firstBackoff, 0.5, "Transient transport error must back off beyond frameInterval")

        now += firstBackoff
        let secondBackoff = service.stepForTesting() ?? 0
        XCTAssertGreaterThanOrEqual(secondBackoff, firstBackoff, "Repeated transport errors should back off further")

        // Third consecutive transport error drops the session so the next attempt reopens it.
        now += secondBackoff
        let thirdBackoff = service.stepForTesting() ?? 0
        XCTAssertGreaterThanOrEqual(thirdBackoff, 2.0)

        // Recover: clearing the error reopens the transport cleanly and resumes wireless candle pacing.
        transport.failExchangeError = nil
        now += thirdBackoff + 0.1
        let recoveredDelay = service.stepForTesting()
        XCTAssertEqual(openCount, 2)
        XCTAssertEqual(recoveredDelay ?? 0, LightingService.wirelessCandleMinGap, accuracy: 0.001)
    }
}
