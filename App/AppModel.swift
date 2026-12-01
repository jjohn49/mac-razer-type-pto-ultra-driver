import SwiftUI
import AppKit
import Combine
import ApplicationServices
import ServiceManagement
import KeyboardCore
import KeyboardHID

@MainActor final class AppModel: ObservableObject {
    @Published var settings = Settings()
    @Published var devices: [DeviceInfo] = []
    @Published var snapshot = HardwareSnapshot()
    @Published var snapshotDate: Date?
    @Published var helper: HelperReply?
    @Published var helperError: String?
    @Published var recording = false
    @Published var message = ""
    @Published var busy = false
    @Published var recordedSteps: [MacroStep] = []
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// True once the helper has answered (or refused) the first status request.
    @Published var initialSyncDone = false
    /// A settings page the menu bar asked the window to show.
    @Published var requestedPage: Page?

    private var recordingHeld = Set<Key>()
    private var lastRecordedTime: Double?
    private let hardwareQueue = DispatchQueue(label: "local.protypeultra.hardware")
    private let textQueue = DispatchQueue(label: "local.protypeultra.text", qos: .userInitiated)
    private let helperQueue = DispatchQueue(label: "local.protypeultra.helper")
    private let client = HelperClient()
    private var pollInFlight = false
    private var activationPollPending = false
    private var timer: Timer?
    private var pushWork: DispatchWorkItem?
    private var loadFailed = false
    private var lastHelperDeviceID: String?
    private var lastDeviceRefresh = -5.0
    private var hardwareDeviceID: String?
    private var lastHardwareAttempt: Double?
    private var hardwareReadPending = false
    private var pushPending = false
    /// The last push did not reach the helper; it is sent again once the helper answers.
    private var pushFailed = false
    private var lastPushCompleted = -10.0
    private var lastSyncedConfiguration: HelperConfiguration?
    private var subscriptions = Set<AnyCancellable>()

    #if DEBUG
    /// Sample state for SwiftUI previews. Never loads or saves settings, never talks
    /// to the background service, and starts no timers.
    init(preview settings: KeyboardCore.Settings, snapshot: HardwareSnapshot, devices: [DeviceInfo], helper: HelperReply?) {
        loadFailed = true
        self.settings = settings
        self.snapshot = snapshot
        self.devices = devices
        self.helper = helper
        snapshotDate = Date()
        initialSyncDone = true
    }
    #endif

    init() {
        do { settings = try ProfileStore.load() } catch { loadFailed = true; message = "Cannot load settings: \(error.localizedDescription). Import a valid backup before saving." }
        refreshDevices()
        initialSync()
        // Saves and pushes whatever changes the settings, including the menu bar
        // toggle while the window is closed. Debounced so typing in a field does
        // not write a file per keystroke.
        $settings.dropFirst().removeDuplicates().debounce(for: .milliseconds(150), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.save() }.store(in: &subscriptions)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pollSession()
                if !self.helperConnected && ProcessInfo.processInfo.systemUptime - self.lastDeviceRefresh >= 5 {
                    self.refreshDevices()
                } else {
                    self.refreshHardwareIfDue()
                }
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshDevices(forceHardware: true)
                    self.pollSession(immediate: true)
                }
            }.store(in: &subscriptions)
        workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.pollSession(immediate: true) } }
            .store(in: &subscriptions)
    }

    // MARK: Derived state

    var profileIndex: Int { settings.profiles.firstIndex { $0.id == settings.selectedProfile } ?? 0 }
    var profile: Profile { settings.profiles[profileIndex] }
    var activeProfileName: String {
        if let name = helper?.activeProfileName, !name.isEmpty { return name }
        return settings.activeProfile(applicationID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier).name
    }
    /// The keyboard the helper would pick, or has picked.
    var automaticDevice: DeviceInfo? { HIDDevices.preferred(devices, override: settings.selectedDevice) }
    var deviceLabel: String { helper?.deviceLabel ?? automaticDevice?.label ?? "No keyboard connected" }
    var canConfigure: Bool { automaticDevice?.hasControlInterface == true }
    var capturing: Bool { helper?.capturing ?? false }
    var helperStatus: String { helperError ?? helper?.status ?? "Connecting to the background service" }
    var helperConnected: Bool { helper != nil && helperError == nil }

    // MARK: Settings persistence and push

    func save() {
        guard !loadFailed else { return }
        do {
            try ProfileStore.save(settings)
            if configuration != lastSyncedConfiguration { schedulePush() }
        } catch { message = error.localizedDescription }
    }
    private var configuration: HelperConfiguration {
        HelperConfiguration(enabled: settings.remappingEnabled, deviceID: settings.selectedDevice, settings: settings)
    }
    private func schedulePush() {
        pushPending = true
        pushWork?.cancel()
        let work = DispatchWorkItem { [weak self] in Task { @MainActor in self?.pushConfiguration() } }
        pushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
    func pushConfiguration() {
        guard !loadFailed else { return }
        do { try settings.validate() }
        catch {
            pushPending = false
            message = error.localizedDescription
            return
        }
        let sent = configuration
        let request = HelperRequest.configure(sent)
        pushPending = true
        helperQueue.async { [weak self, client] in
            let result = Result { try client.exchange(request) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pushPending = false
                self.lastPushCompleted = ProcessInfo.processInfo.systemUptime
                if case .success = result {
                    self.lastSyncedConfiguration = sent
                    self.pushFailed = false
                } else {
                    self.pushFailed = true
                }
                self.absorb(result)
            }
        }
    }
    /// On launch the helper's "enabled" wins (it may have been turned off by the
    /// emergency chord while the app was closed); then our settings are pushed.
    private func initialSync() {
        helperQueue.async { [weak self, client] in
            let result = Result { try client.exchange(.status) }
            DispatchQueue.main.async {
                guard let self else { return }
                if case .success(let reply) = result, !self.loadFailed {
                    let original = self.settings
                    self.reflectHelperSelection(reply)
                    if self.settings.remappingEnabled != reply.enabled { self.settings.remappingEnabled = reply.enabled }
                    if self.settings != original { try? ProfileStore.save(self.settings) }
                }
                self.absorb(result)
                self.initialSyncDone = true
                self.pushConfiguration()
            }
        }
    }

    // MARK: Session poll

    func pollSession(immediate: Bool = false) {
        if pollInFlight {
            if immediate { activationPollPending = true }
            return
        }
        pollInFlight = true
        let request = HelperRequest.session(frontmostApplication: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, recording: recording)
        helperQueue.async { [weak self, client] in
            let result = Result { try client.exchange(request) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollInFlight = false
                defer {
                    if self.activationPollPending {
                        self.activationPollPending = false
                        self.pollSession()
                    }
                }
                self.absorb(result)
                if case .success(let reply) = result {
                    if self.settings.remappingEnabled { for action in reply.actions { self.perform(action) } }
                    if self.recording { self.collect(reply.recorded) }
                    // The helper owns "enabled" (emergency chord, CLI). Reflect it unless we
                    // are in the middle of pushing our own change.
                    let settled = !self.pushPending && ProcessInfo.processInfo.systemUptime - self.lastPushCompleted > 1.5
                    if settled && !self.loadFailed {
                        if reply.enabled != self.settings.remappingEnabled,
                           self.settings.remappingEnabled == self.lastSyncedConfiguration?.enabled {
                            self.lastSyncedConfiguration?.enabled = reply.enabled
                            self.lastSyncedConfiguration?.settings.remappingEnabled = reply.enabled
                            self.settings.remappingEnabled = reply.enabled
                        }
                        if self.settings.selectedProfile == self.lastSyncedConfiguration?.settings.selectedProfile {
                            self.reflectHelperSelection(reply)
                        }
                    }
                }
            }
        }
    }
    private func reflectHelperSelection(_ reply: HelperReply) {
        guard let id = reply.selectedProfileID, id != settings.selectedProfile,
              settings.profiles.contains(where: { $0.id == id }) else { return }
        lastSyncedConfiguration?.settings.selectedProfile = id
        settings.selectedProfile = id
    }

    private func absorb(_ result: Result<HelperReply, Error>) {
        // Assign only on change: every assignment re-renders every view watching the
        // model, and this runs twice a second whether or not anything changed.
        switch result {
        case .success(let reply):
            let connected = !helperConnected
            if helper != reply { helper = reply }
            if helperError != nil { helperError = nil }
            if connected || reply.deviceID != lastHelperDeviceID {
                lastHardwareAttempt = nil
                lastHelperDeviceID = reply.deviceID
                refreshDevices()
            }
            // A change made while the helper was unreachable would otherwise wait for
            // the next edit, and clicking the same choice again changes nothing.
            if pushFailed && !pushPending && initialSyncDone
                && ProcessInfo.processInfo.systemUptime - lastPushCompleted > 2 {
                pushConfiguration()
            }
        case .failure(let error):
            let text = error.localizedDescription
            if helper != nil { helper = nil }
            if helperError != text { helperError = text }
        }
    }

    // MARK: Devices and hardware

    func refreshDevices(forceHardware: Bool = false) {
        lastDeviceRefresh = ProcessInfo.processInfo.systemUptime
        let next = HIDDevices.list()
        if devices != next { devices = next }
        refreshHardwareIfDue(force: forceHardware)
    }

    private func refreshHardwareIfDue(force: Bool = false) {
        let id = automaticDevice.flatMap { $0.hasControlInterface ? $0.id : nil }
        if hardwareDeviceID != id {
            hardwareDeviceID = id
            snapshot = HardwareSnapshot()
            snapshotDate = nil
            lastHardwareAttempt = nil
        }
        guard let id, helper?.hardwareAvailable == true || HIDDevices.permissionGranted() else { return }
        if force {
            readHardware()
            return
        }
        let idle = max(0, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown))
        let kind = HardwarePollPolicy.nextPoll(
            now: ProcessInfo.processInfo.systemUptime,
            lastAttempt: lastHardwareAttempt,
            hasSnapshot: snapshotDate != nil,
            wireless: HIDDevices.isReceiver(deviceID: id),
            idleSeconds: idle,
            busy: busy,
            force: false
        )
        switch kind {
        case .none: break
        case .full: readHardware()
        case .batteryOnly: readHardware(batteryOnly: true)
        }
    }

    /// Reads over the control interface, which the helper never seizes, so
    /// remapping continues meanwhile.
    func readHardware(batteryOnly: Bool = false) {
        guard !busy else {
            if !batteryOnly { hardwareReadPending = true }
            return
        }
        busy = true
        lastHardwareAttempt = ProcessInfo.processInfo.systemUptime
        let id = automaticDevice?.id
        hardwareQueue.async { [weak self] in
            let result = Result {
                batteryOnly ? try Hardware.readBattery(deviceID: id) : try Hardware.read(deviceID: id)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                defer { self.finishHardwareOperation() }
                guard id == self.automaticDevice?.id else { return }
                switch result {
                case .success(let partial):
                    self.snapshot = batteryOnly ? self.snapshot.merging(partial) : partial
                    self.snapshotDate = Date()
                    // Until the user touches lighting, mirror the keyboard's own brightness.
                    if !batteryOnly, !self.settings.lighting.managed, let raw = partial.readings["Brightness (raw)"], let value = UInt8(raw) { self.settings.lighting.brightness = value }
                case .failure(let error):
                    if !batteryOnly { self.message = error.localizedDescription }
                }
            }
        }
    }
    /// Lighting changes from any screen. Touching lighting hands it to the background
    /// service, which keeps it from then on.
    func updateLighting(_ change: (inout LightingSettings) -> Void) {
        var next = settings.lighting
        change(&next)
        next.managed = true
        settings.lighting = next
        // The keyboard should answer a click at once, so lighting skips the settings
        // debounce, which exists so typing in a field does not save per keystroke.
        if initialSyncDone && !loadFailed && configuration != lastSyncedConfiguration {
            pushWork?.cancel()
            pushConfiguration()
        }
    }

    /// Without the background service nothing else writes brightness, so send it directly.
    func setBrightness(_ value: UInt8) {
        updateLighting { $0.brightness = value }
        if !helperConnected { apply(.brightness(value)) }
    }

    private var pendingCommand: RazerCommand?
    /// Writes one setting. Calls while a write is in flight are coalesced: only the
    /// latest value is sent afterwards, so a dragged slider does not queue up.
    func apply(_ command: RazerCommand) {
        guard !busy else { pendingCommand = command; return }; busy = true
        let id = automaticDevice?.id
        hardwareQueue.async { [weak self] in
            let result = Result { _ = try Hardware.session(deviceID: id).perform(command) }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success: self.finishHardwareOperation(readBack: true)
                case .failure(let error):
                    self.message = error.localizedDescription
                    self.finishHardwareOperation()
                }
            }
        }
    }

    private func finishHardwareOperation(readBack: Bool = false) {
        busy = false
        hardwareReadPending = hardwareReadPending || readBack
        if let next = pendingCommand {
            pendingCommand = nil
            apply(next)
        } else if hardwareReadPending {
            hardwareReadPending = false
            readHardware()
        }
    }

    // MARK: User-session actions

    func perform(_ action: UserAction) {
        switch action.kind {
        case .launch:
            guard Profile.isApplicationPath(action.value),
                  Bundle(url: URL(fileURLWithPath: action.value))?.bundleIdentifier != nil else { message = "Launch action skipped: not an application bundle."; return }
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: action.value), configuration: .init()) { _, error in
                if let error { DispatchQueue.main.async { self.message = error.localizedDescription } }
            }
        case .text:
            guard AXIsProcessTrusted() else { message = "Text insertion requires Accessibility permission in Setup."; return }
            guard action.value.utf8.count <= 32_768 else { return }
            let text = action.value
            textQueue.async { Self.postText(text) }
        default: break
        }
    }

    private nonisolated static func postText(_ text: String) {
        func post(key: CGKeyCode, units: [UInt16] = []) {
            for isDown in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: isDown)
                units.withUnsafeBufferPointer { buffer in
                    if let base = buffer.baseAddress, !buffer.isEmpty {
                        event?.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: base)
                    }
                }
                event?.flags = []
                event?.post(tap: .cghidEventTap)
            }
            usleep(2_000)
        }

        var units: [UInt16] = []
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\t" {
                if !units.isEmpty { post(key: 0, units: units); units.removeAll(keepingCapacity: true) }
                post(key: scalar == "\n" ? 0x24 : 0x30)
            } else {
                let next = String(scalar).utf16
                if units.count + next.count > 20 { post(key: 0, units: units); units.removeAll(keepingCapacity: true) }
                units.append(contentsOf: next)
            }
        }
        if !units.isEmpty { post(key: 0, units: units) }
    }

    // MARK: Profile editing

    func addProfile(duplicating: Bool = false) {
        guard settings.profiles.count < 100 else { message = "You can save up to 100 profiles."; return }
        var added = duplicating ? profile : Profile()
        added.id = UUID()
        added.applicationIDs = []
        if duplicating {
            var name = String(added.name.prefix(95))
            while name.utf8.count > 195 { name.removeLast() }
            added.name = name.trimmingCharacters(in: .whitespacesAndNewlines) + " copy"
        } else { added.name = "New profile" }
        var next = settings
        next.profiles.append(added)
        next.selectedProfile = added.id
        _ = replaceSettings(next)
    }

    func deleteProfile() {
        let removed = profile.id
        var next = settings
        next.profiles.removeAll { $0.id == removed }
        guard let fallback = next.profiles.first else { return }
        next.selectedProfile = fallback.id
        // A deleted target becomes the existing "next profile" action.
        for index in next.profiles.indices {
            next.profiles[index].bindings = next.profiles[index].bindings.map { binding in
                guard binding.targetProfileID == removed else { return binding }
                var binding = binding
                binding.targetProfileID = nil
                return binding
            }
        }
        _ = replaceSettings(next)
    }

    @discardableResult
    func updateProfile(_ updated: Profile) -> Bool {
        do { try applyProfileEdit(updated); return true }
        catch { message = error.localizedDescription; return false }
    }

    func applyProfileEdit(_ updated: Profile) throws {
        guard let index = settings.profiles.firstIndex(where: { $0.id == updated.id }) else {
            throw ProfileError.invalid("The profile was deleted.")
        }
        var next = settings
        next.profiles[index] = updated
        try next.validate()
        settings = next
    }

    private func replaceSettings(_ next: KeyboardCore.Settings) -> Bool {
        do {
            try next.validate()
            settings = next
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    // MARK: Macro recording

    func beginRecording() {
        recordedSteps = []; recordingHeld = []; lastRecordedTime = nil; recording = true
        if !settings.remappingEnabled { settings.remappingEnabled = true }
    }
    private func collect(_ events: [RecordedInput]) {
        for event in events {
            guard recordedSteps.count < 4000 else { message = "Recording limit reached"; finishRecording(); return }
            if event.down { guard recordingHeld.insert(event.key).inserted else { continue } }
            else { guard recordingHeld.remove(event.key) != nil else { continue } }
            let delay = lastRecordedTime.map { max(0, min(60_000, Int((event.time - $0) * 1000))) } ?? 0
            recordedSteps.append(.init(key: event.key, down: event.down, delayMS: delay)); lastRecordedTime = event.time
        }
    }
    func finishRecording() {
        recording = false
        for key in recordingHeld { recordedSteps.append(.init(key: key, down: false)) }
        recordingHeld = []
        guard !recordedSteps.isEmpty else { return }
        var macro = Macro(); macro.name = "Recorded macro"; macro.steps = recordedSteps
        var profile = profile
        profile.macros.append(macro)
        updateProfile(profile)
    }

    // MARK: Import, export, diagnostics, login item

    func importSettings() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            var imported = try ProfileStore.decode(Data(contentsOf: url))
            guard confirmImportedActions(imported) else { return }
            imported.remappingEnabled = loadFailed ? helper?.enabled ?? false : settings.remappingEnabled
            imported.allowCLIConfiguration = settings.allowCLIConfiguration
            loadFailed = false; settings = imported; save(); refreshDevices()
        } catch { message = error.localizedDescription }
    }
    private func confirmImportedActions(_ imported: KeyboardCore.Settings) -> Bool {
        let bindings = imported.profiles.flatMap(\.bindings)
        let launches = bindings.filter { $0.kind == .launch }
        let texts = bindings.filter { $0.kind == .text }.count
        let macros = bindings.filter { $0.kind == .macro }.count
        guard !launches.isEmpty || texts > 0 || macros > 0 else { return true }

        let targets = Set(launches.map(\.text)).sorted()
        let preview = targets.prefix(8).map { path in
            path.count > 160 ? String(path.prefix(159)) + "…" : path
        }.joined(separator: "\n")
        let remaining = targets.count > 8 ? "\n… and \(targets.count - 8) more" : ""
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Import settings with keyboard actions?"
        alert.informativeText = "These bindings replace your current settings: \(launches.count) launch, \(texts) text, and \(macros) macro." +
            (targets.isEmpty ? "" : "\n\nApplications:\n" + preview + remaining)
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Import")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func exportSettings() {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "ProTypeUltra-profiles.json"; panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try ProfileStore.save(settings, to: url) } catch { message = error.localizedDescription }
    }
    func exportDiagnostics(setup: [SetupItem]) {
        let panel = NSSavePanel(); panel.nameFieldStringValue = "ProTypeUltra-diagnostics.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let checklist = setup.map { "\($0.done ? "[x]" : "[ ]") \($0.title): \($0.detail)" }.joined(separator: "\n")
        let report = """
        ProTypeUltra \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?") (helper protocol \(helperProtocolVersion))
        OS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        App location: \(Bundle.main.bundlePath)
        Helper: \(helperStatus) (version \(helper?.helperVersion ?? "none"))
        Devices: \(devices.map(\.label).joined(separator: ", "))
        Selected: \(settings.selectedDevice ?? "automatic") → \(deviceLabel)
        Hardware: \(snapshot.readings)
        Errors: \(snapshot.errors)
        Setup:
        \(checklist)
        No keystrokes, macros, or profile contents are included.
        """
        do { try report.write(to: url, atomically: true, encoding: .utf8) } catch { message = error.localizedDescription }
    }
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch { message = error.localizedDescription }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
}
