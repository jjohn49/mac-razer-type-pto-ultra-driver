import SwiftUI
import AppKit
import KeyboardCore
import KeyboardHID

/// How the keyboard is connected, in words a person would use.
struct Connection {
    let name: String
    let short: String
    let symbol: String
    init(_ device: DeviceInfo) {
        // The receiver also reports a USB transport, so the product ID decides.
        if device.productID == 0x027B {
            name = "HyperSpeed receiver"; short = "receiver"; symbol = "dot.radiowaves.left.and.right"
        } else if device.transport.lowercased().contains("bluetooth") {
            name = "Bluetooth"; short = "Bluetooth"; symbol = "dot.radiowaves.right"
        } else {
            name = "USB cable"; short = "USB"; symbol = "cable.connector"
        }
    }
}

/// Display values shared by the menu bar and the Overview page.
extension AppModel {
    /// The keyboard reports battery as a raw 0–255 value that has not been checked
    /// against real charge, so wherever this is shown it is called an estimate.
    var batteryPercent: Int? {
        guard let raw = snapshot.readings["Battery (raw, unvalidated)"].flatMap({ Int($0) }) else { return nil }
        return min(100, max(0, Int((Double(raw) * 100 / 255).rounded())))
    }
    var charging: Bool { snapshot.readings["Charging"] == "Yes" }
    var firmware: String? { snapshot.readings["Firmware"] }
    var sleepAfter: String? {
        guard let raw = snapshot.readings["Idle seconds"], let seconds = Int(raw), seconds > 0 else { return nil }
        return seconds % 60 == 0 ? "\(seconds / 60) min" : "\(seconds / 60) min \(seconds % 60) s"
    }
    var connection: Connection? { automaticDevice.map(Connection.init) }
    var remappingActive: Bool { settings.remappingEnabled && capturing }
    /// Backlight level as 0–1, from the setting the background service keeps.
    var backlightLevel: Double { Double(settings.lighting.brightness) / 255 }
    var backlightText: String {
        settings.lighting.brightness == 0 ? "Off" : "\(Int((backlightLevel * 100).rounded()))%"
    }

    /// The profile in effect right now.
    var activeProfile: Profile {
        if let name = helper?.activeProfileName, !name.isEmpty,
           let match = settings.profiles.first(where: { $0.name == name }) { return match }
        return settings.activeProfile(applicationID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }
    /// The app that switched the active profile in, if one did.
    var activeProfileTrigger: String? {
        guard settings.automaticProfiles, let app = NSWorkspace.shared.frontmostApplication,
              let id = app.bundleIdentifier, activeProfile.applicationIDs.contains(id) else { return nil }
        return app.localizedName
    }

    func summary(of binding: KeyboardCore.Binding, in profile: Profile? = nil) -> String {
        let profile = profile ?? self.profile
        switch binding.kind {
        case .keys: return binding.keys.map(\.label).joined(separator: " + ")
        case .text: return "Insert text"
        case .launch: return URL(fileURLWithPath: binding.text).deletingPathExtension().lastPathComponent
        case .macro: return profile.macros.first { $0.id == binding.macroID }?.name ?? "Missing macro"
        case .pointer: return "Pointer / scroll"
        case .switchProfile: return settings.profiles.first { $0.id == binding.targetProfileID }?.name ?? "Next profile"
        case .disabled: return "Disabled"
        }
    }
}

extension ActionKind {
    var displayName: String {
        switch self {
        case .keys: return "Keys"
        case .disabled: return "Off"
        case .text: return "Text"
        case .launch: return "App"
        case .macro: return "Macro"
        case .pointer: return "Pointer"
        case .switchProfile: return "Profile"
        }
    }
}

extension LightingSettings.Mode {
    var displayName: String {
        switch self {
        case .staticWhite: return "Static"
        case .breathing: return "Breathe"
        case .reactive: return "Reactive"
        case .candle: return "Candle"
        }
    }
    var longName: String { self == .reactive ? "Reactive typing" : self == .staticWhite ? "Static white" : displayName }
    var symbol: String {
        switch self {
        case .staticWhite: return "lightbulb.fill"
        case .breathing: return "waveform.path"
        case .reactive: return "bolt.fill"
        case .candle: return "flame.fill"
        }
    }
}

/// The keyboard's backlight is a single warm-white zone; this is its color.
extension Color {
    static let backlight = Color(red: 1, green: 0.965, blue: 0.9)
}

/// A dark, key-shaped tile with the keyboard symbol lit at the backlight level.
struct DeviceTile: View {
    var size: CGFloat = 44
    var glow: Double = 1
    var connected = true
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
        shape
            .fill(LinearGradient(colors: [Color(white: 0.21), Color(white: 0.07)], startPoint: .top, endPoint: .bottom))
            .overlay {
                Image(systemName: "keyboard")
                    .font(.system(size: size * 0.48, weight: .medium))
                    .foregroundStyle(Color.backlight.opacity(connected ? 0.5 + 0.5 * glow : 0.3))
                    .shadow(color: Color.backlight.opacity(connected ? 0.9 * glow : 0), radius: size * 0.09)
            }
            .overlay { shape.strokeBorder(.white.opacity(0.1), lineWidth: 0.5) }
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(0.18), radius: 3, y: 1.5)
            .accessibilityHidden(true)
    }
}

/// Battery estimate as a ring, colored like the system battery indicator.
struct BatteryRing: View {
    let percent: Int
    var charging = false
    var lineWidth: CGFloat = 4.5
    private var color: Color { percent <= 10 ? .red : percent <= 20 ? .orange : .green }
    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(percent) / 100)
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            HStack(spacing: 0) {
                if charging { Image(systemName: "bolt.fill").font(.system(size: 8, weight: .bold)) }
                Text("\(percent)%").font(.system(size: 11, weight: .semibold)).monospacedDigit()
            }
        }
        .help("Estimated from the keyboard's raw battery reading")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery about \(percent) percent\(charging ? ", charging" : "")")
    }
}

/// The physical keyboard drawn with its legends lit at the backlight level.
/// Remapped keys are tinted with the system accent color.
struct KeyboardIllustration: View {
    var remapped: Set<Key> = []
    var backlight: Double = 1
    var connected = true
    var body: some View {
        Canvas { context, size in
            let unit = size.width / 23.25
            let gap = unit * 0.1
            let level = connected ? 0.3 + 0.7 * backlight : 0.15
            func frame(_ cap: KeyboardView.Keycap) -> CGRect {
                CGRect(x: cap.x * unit + gap / 2, y: cap.y * unit + gap / 2, width: cap.width * unit - gap, height: cap.height * unit - gap)
            }
            for cap in KeyboardView.layout {
                let path = Path(roundedRect: frame(cap), cornerRadius: unit * 0.14, style: .continuous)
                if remapped.contains(cap.key) {
                    context.fill(path, with: .color(Color.accentColor.opacity(0.32)))
                    context.stroke(path, with: .color(Color.accentColor), lineWidth: 1)
                } else {
                    context.fill(path, with: .color(Color(white: 0.17)))
                    context.stroke(path, with: .color(Color.backlight.opacity(0.06 + 0.16 * level)), lineWidth: 0.6)
                }
            }
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: Color.backlight.opacity(connected ? 0.85 * backlight : 0), radius: unit * 0.12))
                for cap in KeyboardView.layout {
                    let rect = frame(cap)
                    let text = Text(cap.title)
                        .font(.system(size: unit * (cap.title.count > 3 ? 0.19 : 0.24), weight: .medium))
                        .foregroundStyle(remapped.contains(cap.key) ? Color.white : Color.backlight.opacity(level))
                    layer.draw(text, at: CGPoint(x: rect.minX + unit * 0.12, y: rect.minY + unit * 0.07), anchor: .topLeading)
                }
            }
        }
        .aspectRatio(23.25 / 6.25, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel(remapped.isEmpty ? "Keyboard" : "Keyboard with \(remapped.count) remapped keys")
    }
}

/// Card background that follows light and dark mode.
struct CardBackground: ViewModifier {
    var radius: CGFloat = 14
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay { shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5) }
    }
}

extension View {
    func card(radius: CGFloat = 14) -> some View { modifier(CardBackground(radius: radius)) }
}

/// A keycap-like label for a key or what it does.
struct KeyChip: View {
    let text: String
    var accent = false
    var body: some View {
        Text(text)
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .foregroundStyle(accent ? Color.accentColor : Color.primary)
            .background(accent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

/// An app's icon and name, looked up from its bundle identifier.
struct AppChip: View {
    let bundleID: String
    var body: some View {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        HStack(spacing: 5) {
            if let url {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 16, height: 16)
            } else {
                Image(systemName: "app.dashed").frame(width: 16, height: 16).foregroundStyle(.secondary)
            }
            Text(url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? bundleID)
                .lineLimit(1)
        }
        .font(.caption)
        .padding(.vertical, 3)
        .padding(.leading, 4)
        .padding(.trailing, 7)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .help(bundleID)
    }
}
