import XCTest
@testable import KeyboardCore

final class HardwarePollPolicyTests: XCTestCase {
    func testInitialOrForcedPollRequestsFullReadImmediately() {
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 10,
                lastAttempt: nil,
                hasSnapshot: false,
                wireless: true,
                idleSeconds: 0,
                busy: false,
                force: false
            ),
            .full
        )
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 15,
                lastAttempt: 10,
                hasSnapshot: true,
                wireless: true,
                idleSeconds: 0,
                busy: false,
                force: true
            ),
            .full
        )
    }

    func testBackgroundPollUsesLongerWirelessIntervalAndDefersWhileTyping() {
        // Before 600s on wireless, do not poll.
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 599,
                lastAttempt: 0,
                hasSnapshot: true,
                wireless: true,
                idleSeconds: 30,
                busy: false,
                force: false
            ),
            .none
        )

        // Due at 600s on wireless, but user just typed (< 5s idle) -> defer.
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 605,
                lastAttempt: 0,
                hasSnapshot: true,
                wireless: true,
                idleSeconds: 2.0,
                busy: false,
                force: false
            ),
            .none
        )

        // Due and idle >= 5s -> lightweight battery-only poll.
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 605,
                lastAttempt: 0,
                hasSnapshot: true,
                wireless: true,
                idleSeconds: 5.0,
                busy: false,
                force: false
            ),
            .batteryOnly
        )

        // Wired uses 300s interval and also respects idle & busy guards.
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 300,
                lastAttempt: 0,
                hasSnapshot: true,
                wireless: false,
                idleSeconds: 10.0,
                busy: false,
                force: false
            ),
            .batteryOnly
        )
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 300,
                lastAttempt: 0,
                hasSnapshot: true,
                wireless: false,
                idleSeconds: 10.0,
                busy: true,
                force: false
            ),
            .none
        )
    }

    func testRetryAfterFailedInitialReadUsesFullReadAfterCooldown() {
        // Initial read attempted at t=100 but failed (hasSnapshot == false):
        // do not retry every 0.5s; wait for retry cooldown, then request .full.
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 130,
                lastAttempt: 100,
                hasSnapshot: false,
                wireless: true,
                idleSeconds: 20,
                busy: false,
                force: false
            ),
            .none
        )
        XCTAssertEqual(
            HardwarePollPolicy.nextPoll(
                now: 700,
                lastAttempt: 100,
                hasSnapshot: false,
                wireless: true,
                idleSeconds: 20,
                busy: false,
                force: false
            ),
            .full
        )
    }
}
