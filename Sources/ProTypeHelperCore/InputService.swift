import Foundation
import Darwin
import IOKit.hid
import IOKit.pwr_mgt
import os
import SystemConfiguration
import ApplicationServices
import KeyboardCore
import KeyboardHID

/// Owns capture and remapping on the main run loop. Socket workers can read
/// the locked status and route hardware commands to the lighting service.
public final class InputService {
    // Persistent state
    public private(set) var configuration = HelperConfiguration(enabled: false, deviceID: nil, settings: Settings())
    // Session state (lives only while the user's app keeps polling)
    private var frontmostApplication: String?
    private var manualProfileOverride = false
    private var sessionSeen = -1.0
    private var recording = false
    private var pendingActions = PendingActions()
    private var recorded: [RecordedInput] = []
    // Capture state
    private var engine = MappingEngine()
    private var devices: [IOHIDDevice] = []
    private var keysByInterface: [UInt64: Set<Key>] = [:]
    private var deviceLabel: String?
    private var captureDenied = false
    private var lastDiscovery = -10.0
    private var emergency = false
    private let statusLock = OSAllocatedUnfairLock(initialState: "Starting")
    public private(set) var status: String {
        get { statusLock.withLock { $0 } }
        set { statusLock.withLock { $0 = newValue } }
    }
    /// Backlight owner and hardware proxy.
    public let lighting = LightingService()
    /// With remapping off, reactive lighting still needs to know when a key goes
    /// down. These are non-exclusive opens that report activity only; keystrokes
    /// pass through macOS untouched and nothing about them is kept.
    private var watchers: [IOHIDDevice] = []
    private var watchHeld = Set<UInt32>()
    private var watchedDeviceID: String?
    private var lastWatchDiscovery = -10.0
    private var lastDeviceScan = -10.0
    private var lightingDeviceID: String?
    private var lightingDeviceLabel: String?
    private var powerPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var powerConnection: io_connect_t = 0
    // Virtual output bridge
    public private(set) var ready = false
    private var output: Process?
    private var outputWriter: OutputPipeWriter?
    private var outputReplies: FileHandle?
    private var replyBuffer = ""
    private var respawnDelay = 0.5
    private var outputStarted = 0.0
    private var shuttingDown = false

    public static let sessionLifetime = 2.5
    public var capturing: Bool { !devices.isEmpty }
    /// Active macros and held pointer bindings require the 5 ms tick.
    public var needsFastTick: Bool { capturing && engine.playing }
    /// Speeds up the timer as soon as input starts playback.
    public var wake: (() -> Void)?
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private var sessionAlive: Bool { now - sessionSeen < Self.sessionLifetime }

    public init() {}

    // MARK: Lifecycle

    public func start() throws {
        configuration = ConfigurationStore.load()
        HelperLog.service.info("Helper starting: remappingEnabled=\(self.configuration.enabled) peerVerification=\(PeerIdentity.enforced)")
        lighting.update(configuration.settings.lighting)
        lighting.start()
        emit(engine.setProfile(desiredProfile()))
        status = configuration.enabled ? "Waiting for virtual output" : "Remapping is off"
        try startOutput()
        requestPermissions()
        observePower()
    }

    private func startOutput() throws {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let path = executable.deletingLastPathComponent().appendingPathComponent("protype-output")
        guard PeerIdentity.verifyStaticBinary(at: path, identifier: PeerIdentity.Role.output.rawValue) else {
            HelperLog.output.error("Virtual output failed binary verification at \(path.path, privacy: .public)")
            throw RazerError.unavailable("Virtual output failed binary verification")
        }

        let process = Process()
        let input = Pipe()
        let replies = Pipe()
        let fd = input.fileHandleForWriting.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw RazerError.transport("Cannot configure virtual output pipe")
        }
        process.executableURL = path
        process.standardInput = input
        process.standardOutput = replies
        process.standardError = FileHandle.standardError
        process.terminationHandler = { [weak self] terminated in
            DispatchQueue.main.async {
                guard let self, self.output === terminated else { return }
                self.outputExited()
            }
        }
        try process.run()
        output = process
        outputWriter = OutputPipeWriter(fileHandle: input.fileHandleForWriting, queue: .main) { [weak self] reason in
            self?.failOutput(reason)
        }
        outputReplies = replies.fileHandleForReading
        outputStarted = now
        replyBuffer = ""
        replies.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async {
                guard let self, self.outputReplies === handle else { return }
                self.handleOutputReply(data)
            }
        }
    }

    private func handleOutputReply(_ data: Data) {
        replyBuffer += String(decoding: data, as: UTF8.self)
        while let newline = replyBuffer.firstIndex(of: "\n") {
            let line = String(replyBuffer[..<newline])
            replyBuffer.removeSubrange(...newline)
            if line == "READY", outputWriter?.isOpen == true {
                HelperLog.output.info("Virtual output bridge reported READY")
                ready = true
                if !capturing { status = configuration.enabled ? "Virtual output ready" : "Remapping is off" }
            } else if outputWriter?.isOpen == true {
                HelperLog.output.warning("Virtual output bridge reported: \(line, privacy: .public)")
                ready = false
                stop(line)
            }
        }
        if replyBuffer.utf8.count > 1024 { failOutput("Invalid virtual output reply") }
    }

    private func outputExited() {
        if now - outputStarted >= 30 { respawnDelay = 0.5 }
        HelperLog.output.warning("Virtual output bridge exited; scheduling respawn in \(self.respawnDelay, format: .fixed(precision: 1))s")
        output = nil
        outputReplies?.readabilityHandler = nil
        outputReplies = nil
        let hadWriter = outputWriter != nil
        closeOutputInput()
        if hadWriter { stop("Virtual output stopped") }
        scheduleRespawn()
    }

    private func scheduleRespawn() {
        guard !shuttingDown else { return }
        let delay = respawnDelay
        respawnDelay = min(10, delay * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.shuttingDown, self.output == nil else { return }
            do { try self.startOutput() }
            catch {
                HelperLog.output.error("Virtual output respawn failed: \(error.localizedDescription, privacy: .public)")
                self.status = error.localizedDescription
                self.scheduleRespawn()
            }
        }
    }

    // IOMessage.h defines these with C macros that Swift cannot import.
    private enum PowerMessage: UInt32 {
        case canSleep = 0xE0000270
        case willSleep = 0xE0000280
        case didWake = 0xE0000300
    }

    private func observePower() {
        powerConnection = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &powerPort, { context, _, message, argument in
            guard let context else { return }
            let service = Unmanaged<InputService>.fromOpaque(context).takeUnretainedValue()
            switch PowerMessage(rawValue: message) {
            case .canSleep, .willSleep:
                IOAllowPowerChange(service.powerConnection, Int(bitPattern: argument))
            case .didWake:
                HelperLog.service.info("System wake received; resetting HID watchers and lighting")
                service.lastDeviceScan = -10
                service.lastWatchDiscovery = -10
                service.lastDiscovery = -10
                service.emit(service.engine.reset())
                service.keysByInterface.removeAll()
                // Reopen the reactive-lighting watchers rather than trusting handles from
                // before sleep; the next update finds the keyboard again.
                service.closeActivityWatch()
                service.lighting.handleWake()
            default:
                break
            }
        }, &powerNotifier)
        if let powerPort, let source = IONotificationPortGetRunLoopSource(powerPort) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source.takeUnretainedValue(), .defaultMode)
        }
    }

    /// Registers the helper in System Settings so the user can allow it. Input
    /// Monitoring stopped listing daemons on macOS 26.1; Accessibility still does,
    /// and on those systems an Accessibility grant also covers keyboard capture.
    private func requestPermissions() {
        HIDDevices.requestPermission()
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    public func shutdown() {
        shuttingDown = true
        stop("Helper stopped")
        closeOutputInput()
        closeActivityWatch()
        if let powerPort {
            if let source = IONotificationPortGetRunLoopSource(powerPort) {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source.takeUnretainedValue(), .defaultMode)
            }
            IODeregisterForSystemPower(&powerNotifier)
            IONotificationPortDestroy(powerPort)
            self.powerPort = nil
        }
        if powerConnection != 0 { IOServiceClose(powerConnection) }
    }

    // MARK: Requests

    public func reply() -> HelperReply {
        var reply = HelperReply(status: status)
        reply.capturing = capturing; reply.virtualReady = ready
        reply.enabled = configuration.enabled; reply.captureDenied = captureDenied
        reply.accessibilityTrusted = AXIsProcessTrusted()
        reply.peerVerification = PeerIdentity.enforced
        reply.deviceLabel = deviceLabel ?? lightingDeviceLabel
        reply.deviceID = lightingDeviceID
        reply.hardwareAvailable = lighting.available
        reply.activeProfileName = engine.profile.name
        reply.selectedProfileID = configuration.settings.selectedProfile
        reply.sessionConnected = sessionAlive
        return reply
    }

    public func handle(_ request: HelperRequest) throws -> HelperReply {
        switch request.kind {
        case .status:
            return reply()
        case .configure:
            guard let next = request.configuration else { throw RazerError.invalidRequest }
            try next.validate()
            try ConfigurationStore.save(next)
            apply(next)
            return reply()
        case .session:
            sessionSeen = now
            if frontmostApplication != request.frontmostApplication { manualProfileOverride = false }
            frontmostApplication = request.frontmostApplication
            if request.recording != recording { setRecording(request.recording) }
            applyProfileIfChanged()
            var reply = reply()
            reply.actions = pendingActions.drain(now: now)
            reply.recorded = recorded; recorded = []
            return reply
        case .hardware:
            throw RazerError.invalidRequest // served off the main queue in main.swift
        }
    }

    private func apply(_ next: HelperConfiguration) {
        let previous = configuration
        configuration = next
        if next.settings.selectedProfile != previous.settings.selectedProfile { manualProfileOverride = false }
        if next.enabled && !previous.enabled { emergency = false }
        if next.deviceID != previous.deviceID || !next.enabled { stop(next.enabled ? "Applying configuration" : "Remapping is off") }
        if !next.enabled { lastDiscovery = -10 }
        if next.deviceID != previous.deviceID { lastDeviceScan = -10 }
        lighting.update(next.settings.lighting)
        applyProfileIfChanged()
    }

    private func desiredProfile() -> Profile {
        configuration.settings.activeProfile(applicationID: sessionAlive && !manualProfileOverride ? frontmostApplication : nil)
    }

    private func applyProfileIfChanged() {
        let wanted = desiredProfile()
        guard wanted != engine.profile else { return }
        emit(engine.setProfile(wanted))
    }

    private func setRecording(_ value: Bool) {
        emit(engine.reset()); keysByInterface = [:]; recorded = []; recording = value
    }

    // MARK: Capture

    public func tick() {
        let now = now
        if !sessionAlive && (recording || frontmostApplication != nil) {
            // The app went away: back to the selected profile, no recording.
            if recording { setRecording(false) }
            frontmostApplication = nil
            applyProfileIfChanged()
        }
        pendingActions.expire(now: now)
        // The backlight is managed whether or not remapping is on, so the lighting
        // service learns about the keyboard independently of capture.
        if now - lastDeviceScan > 2 {
            lastDeviceScan = now
            let chosen = HIDDevices.preferred(HIDDevices.list(), override: configuration.deviceID)
            if chosen?.id != lightingDeviceID {
                lightingDeviceID = chosen?.id
                lightingDeviceLabel = chosen?.label
                lighting.setDevice(chosen?.id, wireless: chosen.map { HIDDevices.isReceiver(deviceID: $0.id) } ?? false)
            }
        }
        updateActivityWatch()
        guard configuration.enabled, !emergency else { if capturing { stop("Remapping is off") }; return }
        guard ready else { if capturing { stop("Virtual output unavailable") }; return }
        if !capturing && now - lastDiscovery > (captureDenied ? 5 : 1) { lastDiscovery = now; capture() }
        if capturing && !recording { emit(engine.tick(now: now)) }
    }

    private func updateActivityWatch() {
        let awaitingCapture = configuration.enabled && !emergency && ready && !captureDenied
        let mode = configuration.settings.lighting.mode
        let needsActivity = mode == .reactive || (mode == .candle && lightingDeviceID.map(HIDDevices.isReceiver) == true)
        let wanted = configuration.settings.lighting.managed && needsActivity && !capturing && !awaitingCapture
        let target = wanted ? lightingDeviceID : nil
        guard target != watchedDeviceID || (target != nil && watchers.isEmpty && now - lastWatchDiscovery > 5) else { return }
        closeActivityWatch()
        watchedDeviceID = target
        guard let target else { return }
        lastWatchDiscovery = now
        let interfaces = HIDDevices.inputInterfaces(for: target)
        defer { HelperLog.lighting.info("Lighting key watch on \(target, privacy: .public): opened \(self.watchers.count) of \(interfaces.count) input interfaces") }
        for d in interfaces where IOHIDDeviceOpen(d, 0) == kIOReturnSuccess {
            watchers.append(d)
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDDeviceRegisterInputValueCallback(d, { context, _, _, value in
                guard let context else { return }
                Unmanaged<InputService>.fromOpaque(context).takeUnretainedValue().watchedInput(value)
            }, context)
            IOHIDDeviceRegisterRemovalCallback(d, { context, _, _ in
                guard let context else { return }
                let service = Unmanaged<InputService>.fromOpaque(context).takeUnretainedValue()
                service.closeActivityWatch()
                service.lastWatchDiscovery = -10
                service.lastDeviceScan = -10
            }, context)
            IOHIDDeviceScheduleWithRunLoop(d, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
    }

    private func closeActivityWatch() {
        for device in watchers {
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(device, 0)
        }
        watchers.removeAll()
        watchedDeviceID = nil
        if !watchHeld.isEmpty { watchHeld.removeAll(); lighting.keysChanged(anyHeld: false) }
    }

    /// Reactive lighting with remapping off: track held keys (in memory only) so the
    /// backlight stays up while one is held.
    private func watchedInput(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let page = IOHIDElementGetUsagePage(element), usage = IOHIDElementGetUsage(element)
        guard (page == 7 && (4...231).contains(usage)) || (page == 12 && (1...0x3FF).contains(usage)) else { return }
        let id = page << 16 | usage
        let changed = IOHIDValueGetIntegerValue(value) != 0 ? watchHeld.insert(id).inserted : watchHeld.remove(id) != nil
        if changed { lighting.keysChanged(anyHeld: !watchHeld.isEmpty) }
    }

    private func capture() {
        guard let chosen = HIDDevices.preferred(HIDDevices.list(), override: configuration.deviceID) else { status = "Waiting for the keyboard"; deviceLabel = nil; return }
        let interfaces = HIDDevices.inputInterfaces(for: chosen.id)
        guard !interfaces.isEmpty else { status = "No input interface on \(chosen.label)"; return }
        for d in interfaces {
            let opened = IOHIDDeviceOpen(d, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            guard opened == kIOReturnSuccess else {
                HelperLog.service.error("Capture open failed on \(chosen.id, privacy: .public): 0x\(String(format: "%08X", opened), privacy: .public)")
                if opened == kIOReturnNotPermitted { captureDenied = true; requestPermissions() }
                stop(opened == kIOReturnNotPermitted ? "Allow Pro Type Ultra Helper in System Settings → Privacy & Security → Accessibility" : String(format: "Cannot capture the keyboard (0x%08X)", opened))
                return
            }
            devices.append(d)
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDDeviceRegisterInputValueCallback(d, { context, result, _, value in
                guard let context else { return }
                let service = Unmanaged<InputService>.fromOpaque(context).takeUnretainedValue()
                guard result == kIOReturnSuccess else {
                    HelperLog.service.error("Input callback error: 0x\(String(format: "%08X", result), privacy: .public)")
                    service.stop("Input device error")
                    return
                }
                service.inputValue(value)
            }, context)
            IOHIDDeviceRegisterRemovalCallback(d, { context, _, _ in
                if let context {
                    HelperLog.service.info("Captured keyboard removed")
                    Unmanaged<InputService>.fromOpaque(context).takeUnretainedValue().stop("Keyboard disconnected")
                }
            }, context)
            IOHIDDeviceScheduleWithRunLoop(d, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
        captureDenied = false
        closeActivityWatch()
        deviceLabel = chosen.label
        status = "Active on \(chosen.label)"
        HelperLog.service.info("Capture active on \(chosen.id, privacy: .public) (\(self.devices.count) interfaces)")
    }

    private func stop(_ reason: String) {
        if capturing { HelperLog.service.info("Stopping capture: \(reason, privacy: .public)") }
        let releases = engine.reset()
        emit(releases)
        if capturing || !releases.isEmpty { write("R") }
        for d in devices {
            IOHIDDeviceUnscheduleFromRunLoop(d, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(d, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        }
        if keysByInterface.values.contains(where: { !$0.isEmpty }) { lighting.keysChanged(anyHeld: false) }
        devices = []; keysByInterface = [:]; deviceLabel = nil; status = reason
    }

    private func inputValue(_ value: IOHIDValue) {
        guard ready, capturing else { return }
        let element = IOHIDValueGetElement(value)
        let key = Key(IOHIDElementGetUsage(element), page: IOHIDElementGetUsagePage(element))
        guard (try? Profile.validate(key)) != nil else { return }
        let n = IOHIDValueGetIntegerValue(value)
        let d = IOHIDElementGetDevice(element)
        var id: UInt64 = 0; IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(d), &id)
        let before = Set(keysByInterface.values.flatMap { $0 })
        if n != 0 { keysByInterface[id, default: []].insert(key) } else { keysByInterface[id, default: []].remove(key) }
        let after = Set(keysByInterface.values.flatMap { $0 })
        guard before.contains(key) != after.contains(key) else { return }
        let down = after.contains(key)
        lighting.keysChanged(anyHeld: !after.isEmpty)
        if down && key == Key(41) && !after.isDisjoint(with: [Key(224), Key(228)]) && !after.isDisjoint(with: [Key(226), Key(230)]) {
            emergencyStop(); return
        }
        let now = now
        if recording {
            if recorded.count < 4096 { recorded.append(.init(key: key, down: down, time: now)) }
            return // Recording is explicit; test keys do not type into the active app.
        }
        emit(engine.handle(key, down: down, now: now))
        if engine.playing { wake?() }
    }

    /// Control + Option + Escape on the Razer. Persists "off" so the keyboard
    /// stays released across helper restarts until the user turns it back on.
    private func emergencyStop() {
        emergency = true
        configuration.enabled = false
        try? ConfigurationStore.save(configuration)
        stop("Emergency stop. Turn remapping on again in the app.")
    }

    // MARK: Output

    private func write(_ line: String) {
        outputWriter?.write(line)
    }

    private func closeOutputInput() {
        ready = false
        let writer = outputWriter
        outputWriter = nil
        writer?.close()
    }

    private func failOutput(_ reason: String) {
        closeOutputInput()
        stop(reason)
        // EOF makes the bridge release its virtual keys before it exits.
    }

    private func emit(_ values: [Output]) {
        for value in values {
            switch value {
            case .key(let key, let down): write("K \(key.page) \(key.usage) \(down ? 1 : 0)")
            case .pointer(let x, let y, let scroll, let horizontal): write("P \(x) \(y) \(scroll) \(horizontal)")
            case .userAction(let kind, let text): pendingActions.append(.init(kind: kind, value: text), now: now)
            case .switchProfile(let target): switchProfile(to: target)
            }
        }
    }

    private func switchProfile(to target: UUID?) {
        var next = configuration
        let settings = next.settings
        let current = settings.profiles.firstIndex { $0.id == engine.profile.id } ?? 0
        next.settings.selectedProfile = target ?? settings.profiles[(current + 1) % settings.profiles.count].id
        do {
            if next != configuration { try ConfigurationStore.save(next) }
            configuration = next
            manualProfileOverride = true
            applyProfileIfChanged()
        } catch {
            status = "Cannot switch profile: \(error.localizedDescription)"
        }
    }

    public static func consoleUID() -> uid_t? {
        var uid: uid_t = 0; var gid: gid_t = 0
        let user = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) as String?
        return HelperPolicy.resolveConsoleUID(user: user, uid: uid)
    }
}
