import SwiftUI
import KeyboardCore

/// The landing page: the keyboard as it is right now, then what it is set to do.
struct OverviewView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var setup: SetupModel
    @SwiftUI.Binding var page: Page?

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                hero
                stats
                HStack(alignment: .top, spacing: 12) {
                    profileCard
                    remapsCard
                }
            }
        }
    }

    // MARK: Hero

    private var hero: some View {
        let connected = model.automaticDevice != nil
        return HStack(alignment: .bottom, spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.automaticDevice?.product ?? "No keyboard")
                    .font(.system(size: 21, weight: .bold))
                    .lineLimit(2)
                if let connection = model.connection {
                    Label("Connected by \(connection.name)", systemImage: connection.symbol)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Connect the USB cable or the receiver.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 16)
                if let percent = model.batteryPercent, connected {
                    HStack(alignment: .firstTextBaseline, spacing: 1) {
                        Text("\(percent)").font(.system(size: 40, weight: .bold)).monospacedDigit()
                        Text("%").font(.system(size: 18, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    Label(model.charging ? "Charging" : "Estimated battery", systemImage: model.charging ? "bolt.fill" : "battery.75percent")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("Estimated from the keyboard's raw battery reading")
                }
            }
            .frame(width: 150, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            KeyboardIllustration(remapped: remappedKeys, backlight: model.backlightLevel, connected: connected)
                .frame(maxWidth: .infinity)
        }
        .padding(18)
        .frame(height: 232)
        .background {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            ZStack {
                shape.fill(LinearGradient(colors: [Color(white: 0.16), Color(white: 0.06)], startPoint: .top, endPoint: .bottom))
                shape.fill(RadialGradient(colors: [Color.accentColor.opacity(0.26), .clear], center: .bottomTrailing, startRadius: 0, endRadius: 420))
                shape.fill(RadialGradient(colors: [Color.backlight.opacity(0.08 * model.backlightLevel), .clear], center: .bottom, startRadius: 0, endRadius: 260))
                shape.strokeBorder(.white.opacity(0.08), lineWidth: 0.5)
            }
        }
        // The hero shows the physical keyboard, which is black in either appearance.
        .environment(\.colorScheme, .dark)
    }

    private var remappedKeys: Set<Key> {
        Set(model.activeProfile.bindings.filter { !$0.alternate }.map(\.source))
    }

    // MARK: Stats

    private var stats: some View {
        let profile = model.activeProfile
        return HStack(spacing: 10) {
            Stat(title: "Backlight", symbol: "sun.max", value: model.backlightText,
                 detail: model.settings.lighting.brightness == 0 ? nil : model.settings.lighting.mode.displayName)
            Stat(title: "Sleeps after", symbol: "moon", value: model.sleepAfter ?? "—")
            Stat(title: "Remapped keys", symbol: "keyboard", value: "\(profile.bindings.count)", detail: "in \(profile.name)")
            Stat(title: "Firmware", symbol: "cpu", value: model.firmware ?? "—")
        }
    }

    // MARK: Cards

    private var profileCard: some View {
        let profile = model.activeProfile
        let apps = Array(Set(profile.applicationIDs)).sorted()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Active profile").font(.headline)
                Spacer()
                Button("Edit Profiles") { page = .profiles }.buttonStyle(.link).font(.caption)
            }
            Text(profile.name).font(.title3.weight(.semibold)).lineLimit(1)
            if !apps.isEmpty && model.settings.automaticProfiles {
                HStack(spacing: 6) {
                    ForEach(apps.prefix(3), id: \.self) { AppChip(bundleID: $0) }
                    if apps.count > 3 { Text("+\(apps.count - 3)").font(.caption).foregroundStyle(.secondary) }
                }
            }
            Text(profileExplanation(hasApps: !apps.isEmpty))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider().padding(.vertical, 2)
            setupStatus
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .card()
    }

    private func profileExplanation(hasApps: Bool) -> String {
        if !model.settings.automaticProfiles { return "Switching by app is off, so this profile is used everywhere." }
        if hasApps { return "Switches in when one of these apps is in front." }
        return "Used whenever the app in front has no profile of its own."
    }

    @ViewBuilder private var setupStatus: some View {
        if setup.items.isEmpty {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text("Checking setup…").font(.caption).foregroundStyle(.secondary)
            }
        } else if setup.ready {
            Label("Setup complete", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.multicolor)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                Text(setup.summary).font(.caption).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Finish Setup") { page = .setup }.controlSize(.small)
            }
        }
    }

    private var remapsCard: some View {
        let profile = model.activeProfile
        let bindings = profile.bindings
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Remapped in \(profile.name)").font(.headline).lineLimit(1)
                Spacer()
                if !bindings.isEmpty {
                    Button(bindings.count > 5 ? "Show All \(bindings.count)" : "Edit") { page = .keyboard }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            if bindings.isEmpty {
                Text("No keys are remapped in this profile.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Remap a Key") { page = .keyboard }
            } else {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 7) {
                    ForEach(bindings.prefix(5)) { binding in
                        GridRow {
                            KeyChip(text: binding.source.label + (binding.alternate ? " (layer)" : ""))
                            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                            KeyChip(text: model.summary(of: binding, in: profile), accent: true)
                            Text(binding.kind.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .card()
    }
}

private struct Stat: View {
    let title: String
    let symbol: String
    let value: String
    var detail: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: symbol).foregroundStyle(Color.accentColor)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(size: 17, weight: .semibold)).monospacedDigit().lineLimit(1)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .combine)
    }
}

#if DEBUG
#Preview("Overview, light") {
    OverviewView(page: .constant(.overview))
        .environmentObject(AppModel.sample())
        .environmentObject(SetupModel())
        .padding(20)
        .frame(width: 680, height: 560)
        .preferredColorScheme(.light)
}

#Preview("Overview, dark") {
    OverviewView(page: .constant(.overview))
        .environmentObject(AppModel.sample())
        .environmentObject(SetupModel())
        .padding(20)
        .frame(width: 680, height: 560)
        .preferredColorScheme(.dark)
}

#Preview("Overview, empty profile") {
    OverviewView(page: .constant(.overview))
        .environmentObject(AppModel.sample(bindings: false))
        .environmentObject(SetupModel())
        .padding(20)
        .frame(width: 680, height: 560)
}

#Preview("Settings window") {
    MainView()
        .environmentObject(AppModel.sample())
        .environmentObject(SetupModel())
        .frame(width: 900, height: 620)
}
#endif
