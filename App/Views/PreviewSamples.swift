#if DEBUG
import SwiftUI
import KeyboardCore
import KeyboardHID

/// Lived-in sample state for previews: a "Coding" profile for Xcode with the Mac
/// layout preset and a few personal bindings, on the HyperSpeed receiver.
extension AppModel {
    @MainActor static func sample(batteryRaw: Int? = 184, charging: Bool = false, connected: Bool = true,
                                  remapping: Bool = true, bindings: Bool = true) -> AppModel {
        var settings = KeyboardCore.Settings()
        var coding = Profile()
        coding.name = "Coding"
        coding.applicationIDs = ["com.apple.dt.Xcode", "com.apple.Terminal", "com.panic.Nova"]
        var writing = Profile()
        writing.name = "Writing"
        writing.applicationIDs = ["com.apple.iWork.Pages"]
        var build = Macro()
        build.name = "Build & run"
        coding.macros = [build]
        if bindings {
            func keys(_ from: UInt32, _ to: UInt32) -> KeyboardCore.Binding { KeyboardCore.Binding(source: Key(from), keys: [Key(to)]) }
            var macro = KeyboardCore.Binding(source: Key(62)); macro.kind = .macro; macro.macroID = build.id
            var text = KeyboardCore.Binding(source: Key(63)); text.kind = .text; text.text = "Standup notes"
            var launch = KeyboardCore.Binding(source: Key(101)); launch.kind = .launch; launch.text = "/System/Applications/Utilities/Terminal.app"
            var swap = KeyboardCore.Binding(source: Key(72)); swap.kind = .switchProfile; swap.targetProfileID = writing.id
            coding.bindings = [keys(57, 41), keys(226, 227), keys(227, 226), keys(230, 231), macro, text, launch, swap]
        }
        settings.profiles = [Profile(), coding, writing]
        settings.selectedProfile = coding.id
        settings.remappingEnabled = remapping
        settings.lighting.mode = .reactive
        settings.lighting.brightness = 181
        settings.lighting.managed = true

        var snapshot = HardwareSnapshot()
        if connected {
            if let batteryRaw { snapshot.readings["Battery (raw, unvalidated)"] = "\(batteryRaw)" }
            snapshot.readings["Charging"] = charging ? "Yes" : "No"
            snapshot.readings["Brightness (raw)"] = "181"
            snapshot.readings["Idle seconds"] = "300"
            snapshot.readings["Firmware"] = "1.02"
            snapshot.readings["Mode"] = "Normal"
        }
        let device = try? JSONDecoder().decode(DeviceInfo.self, from: Data("""
            {"id":"635:USB:1","product":"Razer Pro Type Ultra","productID":635,"transport":"USB","interfaces":3,"hasControlInterface":true}
            """.utf8))

        var helper = HelperReply(status: remapping ? "Remapping Razer Pro Type Ultra" : "Remapping is off")
        helper.enabled = remapping
        helper.capturing = remapping && connected
        helper.virtualReady = true
        helper.accessibilityTrusted = true
        helper.activeProfileName = "Coding"
        helper.selectedProfileID = coding.id
        return AppModel(preview: settings, snapshot: snapshot, devices: connected ? device.map { [$0] } ?? [] : [], helper: helper)
    }
}
#endif
