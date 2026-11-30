import Foundation
import XCTest
@testable import KeyboardCore

final class ProfileTests:XCTestCase {
    func testRoundTripAndUnknownVersion() throws {
        let settings=Settings()
        XCTAssertEqual(try ProfileStore.decode(JSONEncoder().encode(settings)),settings)
        var future=settings; future.version=2
        XCTAssertThrowsError(try ProfileStore.decode(JSONEncoder().encode(future)))
    }
    func testRejectsDanglingMacroAndDuplicateBindings() {
        var p=Profile(); var b=Binding(source:Key(4)); b.kind = .macro; b.macroID=UUID(); p.bindings=[b]
        XCTAssertThrowsError(try p.validate())
        p.bindings=[Binding(source:Key(4)),Binding(source:Key(4))]
        XCTAssertThrowsError(try p.validate())
    }
    func testRejectsUnbalancedMacroAndOverflowValues() {
        var p=Profile(); var m=Macro(); m.steps=[.init(key:Key(4),down:true)]; p.macros=[m]
        XCTAssertThrowsError(try p.validate())
        p.macros=[]; var b=Binding(source:Key(4)); b.dx=Int.min; p.bindings=[b]
        XCTAssertThrowsError(try p.validate())
    }
    func testAutomaticProfileFallsBackToManualSelection() {
        var s=Settings(); var p=Profile(); p.name="Editor"; p.applicationIDs=["com.example.editor"]; s.profiles.append(p)
        XCTAssertEqual(s.activeProfile(applicationID:"com.example.editor").id,p.id)
        XCTAssertEqual(s.activeProfile(applicationID:"another").id,s.selectedProfile)
        s.automaticProfiles=false
        XCTAssertEqual(s.activeProfile(applicationID:"com.example.editor").id,s.selectedProfile)
    }

    func testUTF8Limits() throws {
        var profile = Profile()
        profile.name = String(repeating: "é", count: 100)
        profile.applicationIDs = [String(repeating: "é", count: 127) + "a"]
        var macro = Macro()
        macro.name = String(repeating: "é", count: 100)
        macro.steps = [.init(key: Key(4), down: true), .init(key: Key(4), down: false)]
        profile.macros = [macro]
        var binding = Binding(source: Key(4))
        binding.kind = .text
        binding.text = String(repeating: "😀", count: 8192)
        profile.bindings = [binding]
        XCTAssertNoThrow(try profile.validate())

        var invalid = profile
        invalid.name = String(repeating: "😀", count: 51)
        XCTAssertThrowsError(try invalid.validate())
        invalid = profile
        invalid.applicationIDs[0] += "a"
        XCTAssertThrowsError(try invalid.validate())
        invalid = profile
        invalid.macros[0].name += "é"
        XCTAssertThrowsError(try invalid.validate())
        invalid = profile
        invalid.bindings[0].text += "a"
        XCTAssertThrowsError(try invalid.validate())
    }

    func testLaunchPathsMustBeNormalized() {
        var profile = Profile()
        var binding = Binding(source: Key(4))
        binding.kind = .launch
        binding.text = "/Applications/Example & Co.app"
        profile.bindings = [binding]
        XCTAssertNoThrow(try profile.validate())
        for path in ["Applications/Example.app", "/Applications/../Example.app", "/./Example.app",
                     "/Applications//Example.app", "//Example.app", "/Applications/Example.app/", "/My\0App.app"] {
            profile.bindings[0].text = path
            XCTAssertThrowsError(try profile.validate(), path.debugDescription)
        }
    }

    func testLegacySettingsAndConfigurationDecodeWithSafeDefaults() throws {
        var settings = Settings()
        settings.allowCLIConfiguration = true
        var binding = Binding(source: Key(4))
        binding.hscroll = -100
        binding.targetProfileID = settings.selectedProfile
        settings.profiles[0].bindings = [binding]
        let encoded = try JSONEncoder().encode(settings)
        XCTAssertEqual(try ProfileStore.decode(encoded), settings)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "allowCLIConfiguration")
        var profiles = try XCTUnwrap(legacy["profiles"] as? [[String: Any]])
        var bindings = try XCTUnwrap(profiles[0]["bindings"] as? [[String: Any]])
        bindings[0].removeValue(forKey: "hscroll")
        bindings[0].removeValue(forKey: "targetProfileID")
        profiles[0]["bindings"] = bindings
        legacy["profiles"] = profiles

        XCTAssertFalse(Settings().allowCLIConfiguration)
        let decoded = try ProfileStore.decode(JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(decoded.allowCLIConfiguration)
        XCTAssertEqual(decoded.profiles[0].bindings[0].hscroll, 0)
        XCTAssertNil(decoded.profiles[0].bindings[0].targetProfileID)
        let configuration = try JSONDecoder().decode(
            HelperConfiguration.self,
            from: JSONSerialization.data(withJSONObject: ["version": 1, "enabled": false, "settings": legacy])
        )
        XCTAssertEqual(configuration.settings, decoded)
    }

    func testHorizontalScrollingAndProfileTargets() {
        var settings = Settings()
        var binding = Binding(source: Key(4))
        binding.kind = .pointer
        settings.profiles[0].bindings = [binding]
        for scroll in [-127, 0, 127] {
            settings.profiles[0].bindings[0].hscroll = scroll
            XCTAssertNoThrow(try settings.validate())
        }
        for scroll in [-128, 128] {
            settings.profiles[0].bindings[0].hscroll = scroll
            XCTAssertThrowsError(try settings.validate())
        }
        settings.profiles[0].bindings[0].hscroll = 0
        settings.profiles[0].bindings[0].kind = .switchProfile
        XCTAssertNoThrow(try settings.validate())
        settings.profiles[0].bindings[0].targetProfileID = UUID()
        XCTAssertThrowsError(try settings.validate())
        let target = Profile()
        settings.profiles.append(target)
        settings.profiles[0].bindings[0].targetProfileID = target.id
        XCTAssertNoThrow(try settings.validate())
    }

    func testProfileNameValidationErrorBoundaries() {
        XCTAssertNotNil(Profile.nameValidationError(""))
        XCTAssertNil(Profile.nameValidationError("Default"))
        XCTAssertNil(Profile.nameValidationError(String(repeating: "a", count: 100)))
        XCTAssertNotNil(Profile.nameValidationError(String(repeating: "a", count: 101)))
        XCTAssertNil(Profile.nameValidationError(String(repeating: "é", count: 100)))
        XCTAssertNotNil(Profile.nameValidationError(String(repeating: "😀", count: 51)))
    }

    func testProfileStoreAtomicallyReplacesExistingFileWithPrivatePermissions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("settings.json")
        try Data("old settings".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let old = try FileHandle(forReadingFrom: file)
        defer { try? old.close() }
        let settings = Settings()
        try ProfileStore.save(settings, to: file)
        XCTAssertEqual(try old.readToEnd(), Data("old settings".utf8))
        XCTAssertEqual(try ProfileStore.load(from: file), settings)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["settings.json"])
    }
}
