import SwiftUI
import AppKit
import ServiceManagement
import KeyboardCore
import KeyboardHID

/// Remembers how the app was started. Launched by macOS at login it stays in the
/// menu bar; opened by the user it behaves like a normal app with a window.
enum LaunchContext {
    static var launchedAtLogin = false
    static var showWindow: (() -> Void)?
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--unregister") {
            Daemons.unregisterAll()
            exit(0)
        }
        if CommandLine.arguments.contains("--restart-services") {
            let problems = Daemons.restartAll()
            problems.forEach { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
            exit(problems.isEmpty ? 0 : 1)
        }
        let event = NSAppleEventManager.shared().currentAppleEvent
        let launchedAtLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == keyAELaunchedAsLogInItem
        LaunchContext.launchedAtLogin = launchedAtLogin
        if launchedAtLogin { NSApp.setActivationPolicy(.accessory) }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard LaunchContext.launchedAtLogin else { return }
        DispatchQueue.main.async { NSApp.windows.filter { $0.title == "Pro Type Ultra" }.forEach { $0.close() } }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.setActivationPolicy(.regular)
        guard !flag, let show = LaunchContext.showWindow else { return true }
        show(); return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main struct ProTypeUltraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @StateObject private var setup = SetupModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let _ = (LaunchContext.showWindow = showWindow)
        Window("Pro Type Ultra", id: "main") {
            MainView().environmentObject(model).environmentObject(setup).frame(minWidth: 900, minHeight: 620)
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
                    guard let window = note.object as? NSWindow, window.title == "Pro Type Ultra" else { return }
                    if model.launchAtLogin { DispatchQueue.main.async { NSApp.setActivationPolicy(.accessory) } }
                }
        }
        .defaultLaunchBehavior(LaunchContext.launchedAtLogin ? .suppressed : .presented)
        .windowResizability(.contentMinSize)

        MenuBarExtra {
            MenuBarPanel(openSettings: showWindow) { page in
                model.requestedPage = page
                showWindow()
            }
            .environmentObject(model)
            .environmentObject(setup)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)
    }

    private func showWindow() {
        NSApp.setActivationPolicy(.regular)
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}

enum Page: String, CaseIterable, Identifiable {
    case overview = "Overview", keyboard = "Keyboard", macros = "Macros", profiles = "Profiles", lighting = "Lighting & Power", setup = "Setup"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .keyboard: return "keyboard"
        case .macros: return "record.circle"
        case .profiles: return "person.2"
        case .lighting: return "lightbulb"
        case .setup: return "checklist"
        }
    }
}

struct MainView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var setup: SetupModel
    @State private var page: Page? = .overview
    @State private var routed = false
    var body: some View {
        NavigationSplitView {
            List(Page.allCases, id: \.self, selection: $page) { page in
                Label(page.rawValue, systemImage: page.icon)
                    .badge(page == .setup && !setup.ready ? Text("!") : nil)
            }
            .navigationTitle("Pro Type Ultra")
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
            .safeAreaInset(edge: .top) { SidebarDeviceHeader() }
            .safeAreaInset(edge: .bottom) { SidebarRemappingCard() }
        } detail: {
            let current = page ?? .overview
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    Text(current.rawValue).font(.title2.weight(.bold))
                    Spacer()
                    if current != .setup {
                        if !setup.ready { Button("Finish Setup", systemImage: "exclamationmark.circle") { page = .setup } }
                        // Pages edit this profile; the helper may be using another one for the app in front.
                        Picker("Profile", selection: $model.settings.selectedProfile) {
                            ForEach(model.settings.profiles) { Text($0.name).tag($0.id) }
                        }
                        .fixedSize()
                    }
                }
                switch current {
                case .overview: OverviewView(page: $page)
                case .keyboard: KeyboardView()
                case .macros: MacrosView()
                case .profiles: ProfilesView()
                case .lighting: LightingView()
                case .setup: SetupView()
                }
            }.padding(20)
        }
        .task {
            setup.refresh(model: model)
            // The menu bar may have filled the checklist before this window existed.
            routeToSetupIfUnfinished()
        }
        .onReceive(Timer.publish(every: 4, on: .main, in: .common).autoconnect()) { _ in setup.refresh(model: model) }
        .onChange(of: setup.items.isEmpty) { _, _ in routeToSetupIfUnfinished() }
        // The menu bar asks for a page (for example Setup) before showing the window.
        .onAppear(perform: takeRequestedPage)
        .onChange(of: model.requestedPage) { _, _ in takeRequestedPage() }
        .alert("Pro Type Ultra", isPresented: Binding(get: { !model.message.isEmpty }, set: { if !$0 { model.message = "" } })) {
            Button("OK") { model.message = "" }
        } message: { Text(model.message) }
    }

    /// The first checklist result decides the landing page: unfinished setup opens
    /// Setup, unless a page was asked for.
    private func routeToSetupIfUnfinished() {
        guard !setup.items.isEmpty, !routed else { return }
        routed = true
        if !setup.ready { page = .setup }
    }

    private func takeRequestedPage() {
        guard let requested = model.requestedPage else { return }
        model.requestedPage = nil
        routed = true
        page = requested
    }
}

/// The keyboard at the top of the sidebar, so it stays in view on every page.
private struct SidebarDeviceHeader: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 9) {
            DeviceTile(size: 32, glow: model.backlightLevel, connected: model.automaticDevice != nil)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.automaticDevice?.product ?? "No keyboard")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if let percent = model.batteryPercent, model.automaticDevice != nil {
                        Circle().fill(percent <= 20 ? Color.orange : Color.green).frame(width: 6, height: 6)
                        Text("\(percent)%, \(model.connection?.short ?? "")")
                    } else {
                        Text(model.connection?.name ?? "Not connected")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 10)
    }
}

/// The remapping switch, kept in view on every page.
private struct SidebarRemappingCard: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Remapping").font(.headline)
                Spacer()
                Toggle("Remapping", isOn: $model.settings.remappingEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
            }
            Label(status, systemImage: model.remappingActive ? "checkmark.circle.fill" : "pause.circle")
                .font(.caption)
                .foregroundStyle(model.remappingActive ? Color.green : Color.secondary)
            Text("Keeps running after you quit")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .padding(10)
    }
    private var status: String {
        model.settings.remappingEnabled ? (model.capturing ? "Active in \(model.activeProfile.name)" : "Not active") : "Off"
    }
}
