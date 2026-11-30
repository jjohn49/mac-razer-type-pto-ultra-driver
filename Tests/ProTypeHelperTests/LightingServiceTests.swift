import Foundation
import XCTest
@testable import KeyboardCore
@testable import ProTypeHelperCore

private final class RecordingTransport: ReportTransport {
    var exchanged: [[UInt8]] = []
    var sent: [[UInt8]] = []

    func exchange(_ request: [UInt8]) throws -> [UInt8] {
        exchanged.append(request)
        var reply = request
        reply[0] = 2 // OK status
        reply[88] = RazerCommand.checksum(reply)
        return reply
    }

    func send(_ request: [UInt8]) throws {
        sent.append(request)
    }
}

final class LightingServiceTests: XCTestCase {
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

        // Release and advance past 120ms hold tail + fade until settled; timer must stop.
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

    func testWirelessPacesAnimationsAt15HzAndWakeReapplies() {
        var now = 10.0
        var openCount = 0
        let transport = RecordingTransport()
        let service = LightingService(
            transportFactory: { _ in
                openCount += 1
                return (transport, true)
            },
            clock: { now }
        )
        service.setDevice("635:USB:2", wireless: true)
        var settings = LightingSettings()
        settings.managed = true
        settings.mode = .candle
        settings.brightness = 200
        service.update(settings)
        service.flushForTesting()

        let wirelessDelay = service.stepForTesting()
        XCTAssertNotNil(wirelessDelay)
        XCTAssertEqual(wirelessDelay ?? 0, 1.0 / 15.0, accuracy: 0.001)
        XCTAssertEqual(openCount, 1)

        // System wake drops transport and forces re-open + re-apply of mode & brightness.
        transport.exchanged.removeAll()
        service.handleWake()
        service.flushForTesting()
        now += 0.1
        _ = service.stepForTesting()
        XCTAssertEqual(openCount, 2)
        XCTAssertEqual(transport.exchanged.count, 2)
    }
}
