import XCTest
@testable import KeyboardHID

final class HardwareSnapshotTests: XCTestCase {
    func testMergingBatteryUpdatePreservesStaticFieldsAndClearsResolvedErrors() {
        var existing = HardwareSnapshot()
        existing.readings = [
            "Firmware": "1.0",
            "Mode": "Normal",
            "Brightness (raw)": "166",
            "Battery (raw, unvalidated)": "200",
            "Charging": "No",
            "Idle seconds": "900"
        ]
        existing.errors = [
            "Battery (raw, unvalidated)": "Timed out",
            "Idle seconds": "Busy"
        ]

        var update = HardwareSnapshot()
        update.readings = [
            "Battery (raw, unvalidated)": "255",
            "Charging": "Yes"
        ]

        let merged = existing.merging(update)
        XCTAssertEqual(merged.readings["Firmware"], "1.0")
        XCTAssertEqual(merged.readings["Mode"], "Normal")
        XCTAssertEqual(merged.readings["Brightness (raw)"], "166")
        XCTAssertEqual(merged.readings["Idle seconds"], "900")
        XCTAssertEqual(merged.readings["Battery (raw, unvalidated)"], "255")
        XCTAssertEqual(merged.readings["Charging"], "Yes")
        XCTAssertNil(merged.errors["Battery (raw, unvalidated)"], "Resolved reading should clear stale error")
        XCTAssertEqual(merged.errors["Idle seconds"], "Busy", "Unrelated errors should remain intact")
    }
}
