import SwiftUI
import AppKit
import KeyboardCore

/// The menu bar icon: the keyboard symbol and the battery estimate. It is drawn
/// into a template image so the menu bar tints it for light, dark, and selected
/// states. A dimmed keyboard means remapping is off or no keyboard is connected; a
/// dot means remapping is on but not running.
struct MenuBarLabel: View {
    @ObservedObject var model: AppModel
    @AppStorage("menuBarShowsBattery") private var showsBattery = true

    var body: some View {
        let connected = model.automaticDevice != nil
        let percent = showsBattery && connected ? model.batteryPercent : nil
        let alert = connected && model.settings.remappingEnabled && model.helper != nil && !model.capturing
        Image(nsImage: Self.render(dimmed: !connected || !model.settings.remappingEnabled, alert: alert,
                                   charging: percent != nil && model.charging, text: percent.map { "\($0)%" },
                                   description: description(percent: percent, connected: connected, alert: alert)))
    }

    private func description(percent: Int?, connected: Bool, alert: Bool) -> String {
        var parts = ["Pro Type Ultra"]
        if !connected { parts.append("no keyboard connected") }
        if let percent { parts.append("battery about \(percent) percent") }
        parts.append(alert ? "remapping is not running" : model.settings.remappingEnabled ? "remapping on" : "remapping off")
        return parts.joined(separator: ", ")
    }

    @MainActor private static func render(dimmed: Bool, alert: Bool, charging: Bool, text: String?, description: String) -> NSImage {
        let content = HStack(spacing: 3) {
            Image(systemName: "keyboard")
                .font(.system(size: 15, weight: .regular))
                .opacity(dimmed ? 0.45 : 1)
                .overlay(alignment: .topTrailing) {
                    if alert { Circle().frame(width: 5, height: 5).offset(x: 2, y: -1) }
                }
            if charging { Image(systemName: "bolt.fill").font(.system(size: 9, weight: .bold)) }
            if let text { Text(text).font(.system(size: 12, weight: .semibold)).monospacedDigit() }
        }
        .foregroundStyle(.black)
        .padding(.vertical, 1)
        let renderer = ImageRenderer(content: content)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil) ?? NSImage()
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }
}

/// The menu bar window, laid out like Control Center: the keyboard and its battery,
/// tiles for remapping and the profile, then the backlight.
struct MenuBarPanel: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var setup: SetupModel
    let openSettings: () -> Void
    let open: (Page) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            HStack(spacing: 8) {
                RemappingTile()
                ProfileTile()
            }
            BacklightModule()
            status
            Divider().padding(.horizontal, 6).padding(.vertical, 2)
            VStack(spacing: 0) {
                MenuRow(title: "Open Settings…", shortcut: "⌘,", action: openSettings)
                    .keyboardShortcut(",", modifiers: .command)
                MenuRow(title: "Quit Pro Type Ultra", shortcut: "⌘Q") { NSApp.terminate(nil) }
                    .keyboardShortcut("q", modifiers: .command)
                    .help("Remapping keeps running after you quit.")
            }
        }
        .padding(12)
        .frame(width: 320)
        .onAppear { setup.refresh(model: model) }
    }

    private var header: some View {
        HStack(spacing: 12) {
            DeviceTile(size: 44, glow: model.backlightLevel, connected: model.automaticDevice != nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.automaticDevice?.product ?? "No keyboard")
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                if let connection = model.connection {
                    Label(connection.name, systemImage: connection.symbol)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Connect the USB cable or the receiver")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if let percent = model.batteryPercent, model.automaticDevice != nil {
                BatteryRing(percent: percent, charging: model.charging).frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 4)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 7) {
            if model.sleepAfter != nil || model.firmware != nil {
                HStack(spacing: 14) {
                    if let sleep = model.sleepAfter { Label("Sleeps after \(sleep)", systemImage: "moon") }
                    if let firmware = model.firmware { Label("Firmware \(firmware)", systemImage: "cpu") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Circle().fill(serviceHealthy ? Color.green : Color.orange).frame(width: 7, height: 7)
                Text(serviceText).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if !setup.items.isEmpty && !setup.ready {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    Text("Setup isn't finished").font(.caption)
                    Spacer(minLength: 0)
                    Button("Finish Setup…") { open(.setup) }.controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.top, 4)
    }

    private var serviceHealthy: Bool {
        model.helperConnected && (!model.settings.remappingEnabled || model.capturing)
    }
    private var serviceText: String {
        serviceHealthy ? "Background service running" : model.helperStatus
    }
}

/// Fill for Control Center–style modules: lighter than the panel in both appearances.
private extension Color {
    static let moduleFill = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(0.09)
            : NSColor.white.withAlphaComponent(0.62)
    })
}

private struct Module: ViewModifier {
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        content
            .background(Color.moduleFill, in: shape)
            .overlay { shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5) }
    }
}

private extension View {
    func module() -> some View { modifier(Module()) }
}

/// A round symbol, filled with the accent color when its tile is on.
private struct Glyph: View {
    let symbol: String
    var on = false
    var tinted = false
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(on ? Color.white : tinted ? Color.accentColor : Color.primary)
            .frame(width: 32, height: 32)
            .background(on ? Color.accentColor : tinted ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.08), in: Circle())
    }
}

private struct TileText: View {
    let title: String
    let detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

private struct RemappingTile: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Toggle(isOn: $model.settings.remappingEnabled) {
            HStack(spacing: 9) {
                Glyph(symbol: "keyboard", on: model.settings.remappingEnabled)
                TileText(title: "Remapping", detail: detail)
                Spacer(minLength: 0)
            }
        }
        .toggleStyle(TileToggleStyle())
    }
    private var detail: String {
        guard model.settings.remappingEnabled else { return "Off" }
        guard model.capturing else { return "Starting" }
        let count = model.activeProfile.bindings.count
        return "On, \(count) \(count == 1 ? "key" : "keys")"
    }
}

/// The whole tile is the switch, as in Control Center.
private struct TileToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            configuration.label
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .module()
        .accessibilityValue(configuration.isOn ? "On" : "Off")
    }
}

private struct ProfileTile: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Menu {
            Picker("Profile", selection: $model.settings.selectedProfile) {
                ForEach(model.settings.profiles) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Switch Automatically by App", isOn: $model.settings.automaticProfiles)
        } label: {
            HStack(spacing: 9) {
                Glyph(symbol: "square.stack.3d.up.fill", tinted: true)
                TileText(title: model.activeProfile.name, detail: detail)
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .module()
        .accessibilityLabel("Profile, \(model.activeProfile.name)")
    }
    private var detail: String {
        if let app = model.activeProfileTrigger { return "For \(app)" }
        return model.settings.automaticProfiles ? "Other apps" : "Manual"
    }
}

private struct BacklightModule: View {
    @EnvironmentObject var model: AppModel
    /// The slider's own value while it is ahead of the model: during a drag, and
    /// until the coalesced write lands. Otherwise the slider shows the model.
    @State private var leading: Double?
    @State private var dragging = false
    @State private var pending: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Backlight").font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(model.settings.lighting.mode.longName).font(.caption).foregroundStyle(.secondary)
            }
            BrightnessSlider(value: SwiftUI.Binding(get: { leading ?? model.backlightLevel }, set: write), editing: $dragging)
            HStack(spacing: 6) {
                ForEach(LightingSettings.Mode.allCases, id: \.self) { mode in
                    EffectButton(mode: mode, selected: model.settings.lighting.mode == mode) {
                        model.updateLighting { $0.mode = mode }
                    }
                }
            }
            if !model.canConfigure {
                Text("Connect the USB cable or the receiver to change the backlight.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .module()
        .disabled(!model.canConfigure)
        .onChange(of: dragging) { _, now in
            if !now, let leading, Self.raw(leading) == model.settings.lighting.brightness { self.leading = nil }
        }
        // Closing the panel mid-drag can skip the drag's end; show the model next time.
        .onDisappear {
            dragging = false
            leading = nil
        }
    }

    private static func raw(_ level: Double) -> UInt8 { UInt8((min(1, max(0, level)) * 255).rounded()) }

    /// Coalesces a drag into one write per 100 ms, as the Lighting page does.
    private func write(_ value: Double) {
        leading = value
        pending?.cancel()
        let target = Self.raw(value)
        guard target != model.settings.lighting.brightness else { return }
        pending = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            model.setBrightness(target)
            if !dragging { leading = nil }
        }
    }
}

/// A wide Control Center–style slider; the fill stays white like the backlight.
private struct BrightnessSlider: View {
    @SwiftUI.Binding var value: Double
    @SwiftUI.Binding var editing: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1))
                Capsule()
                    .fill(.white)
                    .frame(width: max(30, width * value))
                    .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
                    .shadow(color: Color.backlight.opacity(0.7 * value), radius: 8)
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color(white: 0.45))
                    .padding(.leading, 9)
                Text(value < 0.005 ? "Off" : "\(Int((value * 100).rounded()))%")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(value > 0.85 ? Color(white: 0.3) : .secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 11)
            }
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    editing = true
                    value = min(1, max(0, drag.location.x / width))
                }
                .onEnded { _ in editing = false })
        }
        .frame(height: 28)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityRepresentation {
            Slider(value: $value, in: 0...1) { Text("Brightness") }
        }
    }
}

private struct EffectButton: View {
    let mode: LightingSettings.Mode
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: mode.symbol).font(.system(size: 14))
                Text(mode.displayName).font(.system(size: 11))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? Color.accentColor : Color.primary.opacity(hovering ? 0.12 : 0.06),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedbackStyle())
        .onHover { hovering = $0 }
        .accessibilityLabel(mode.longName)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Dims and shrinks a tile while it is pressed, so a click is visible before the
/// keyboard responds.
private struct PressFeedbackStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1)
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

/// A menu-style row that highlights with the accent color on hover.
private struct MenuRow: View {
    let title: String
    let shortcut: String
    let action: () -> Void
    @State private var hovering = false
    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text(shortcut).foregroundStyle(hovering ? Color.white.opacity(0.8) : Color.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(hovering ? Color.white : Color.primary)
            .background(hovering ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

#if DEBUG
#Preview("Menu, light") {
    MenuBarPanel(openSettings: {}, open: { _ in })
        .environmentObject(AppModel.sample())
        .environmentObject(SetupModel())
        .background(.regularMaterial)
        .preferredColorScheme(.light)
}

#Preview("Menu, dark") {
    MenuBarPanel(openSettings: {}, open: { _ in })
        .environmentObject(AppModel.sample())
        .environmentObject(SetupModel())
        .background(.regularMaterial)
        .preferredColorScheme(.dark)
}

#Preview("Menu, no keyboard") {
    MenuBarPanel(openSettings: {}, open: { _ in })
        .environmentObject(AppModel.sample(connected: false, remapping: false))
        .environmentObject(SetupModel())
        .background(.regularMaterial)
}

#Preview("Menu bar icon states") {
    VStack(alignment: .leading, spacing: 10) {
        MenuBarLabel(model: .sample())
        MenuBarLabel(model: .sample(charging: true))
        MenuBarLabel(model: .sample(remapping: false))
        MenuBarLabel(model: .sample(batteryRaw: 30))
        MenuBarLabel(model: .sample(connected: false))
    }
    .padding()
}
#endif
