import XCTest
@testable import KeyboardCore

final class ShortcutRecorderTests: XCTestCase {
    func testCapsLockRecordsWhetherTurningOnOrOff() {
        var recorder = ShortcutRecorder()
        // Turning Caps Lock on (no active modifier flags reported on keyCode 57)
        XCTAssertEqual(recorder.handleFlagsChanged(keyCode: 57, modifiers: []), .captured([Key(57)]))
        // Turning Caps Lock off (same keyCode 57; must still capture)
        XCTAssertEqual(recorder.handleFlagsChanged(keyCode: 57, modifiers: []), .captured([Key(57)]))
    }

    func testCapturesKeyWithLeftAndRightModifiersDistinctly() {
        var recorder = ShortcutRecorder()
        // Right Command (54) + Left Shift (56) + A (0 -> usage 4)
        XCTAssertEqual(recorder.handleFlagsChanged(keyCode: 54, modifiers: [.command]), .pending)
        XCTAssertEqual(recorder.handleFlagsChanged(keyCode: 56, modifiers: [.command, .shift]), .pending)
        XCTAssertEqual(
            recorder.handleKeyDown(keyCode: 0, modifiers: [.command, .shift]),
            .captured([Key(225), Key(231), Key(4)])
        )
    }

    func testCapturesModifierOnlyChordOnRelease() {
        var recorder = ShortcutRecorder()
        XCTAssertEqual(recorder.handleFlagsChanged(keyCode: 59, modifiers: [.control]), .pending)
        XCTAssertEqual(recorder.handleFlagsChanged(keyCode: 61, modifiers: [.control, .option]), .pending)
        // Releasing one modifier still waits for all to release
        XCTAssertEqual(recorder.handleFlagsChanged(keyCode: 59, modifiers: [.option]), .pending)
        // Releasing the last modifier commits the chord sorted by usage
        XCTAssertEqual(
            recorder.handleFlagsChanged(keyCode: 61, modifiers: []),
            .captured([Key(224), Key(230)])
        )
    }

    func testFallsBackToLeftModifierWhenHeldBeforeRecordingStarted() {
        var recorder = ShortcutRecorder()
        // User was already holding Command before clicking Record, then pressed C (8 -> usage 6)
        XCTAssertEqual(
            recorder.handleKeyDown(keyCode: 8, modifiers: [.command]),
            .captured([Key(227), Key(6)])
        )
    }

    func testUnsupportedKeyResetsRecorderState() {
        var recorder = ShortcutRecorder()
        XCTAssertEqual(recorder.handleFlagsChanged(keyCode: 55, modifiers: [.command]), .pending)
        XCTAssertEqual(recorder.handleKeyDown(keyCode: 0xFFFF, modifiers: [.command]), .unsupportedKey)
        // Subsequent plain key press must not carry over stale Command modifier
        XCTAssertEqual(recorder.handleKeyDown(keyCode: 0, modifiers: []), .captured([Key(4)]))
    }
}
