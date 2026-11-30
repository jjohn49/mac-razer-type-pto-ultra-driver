import SwiftUI
import AppKit
import KeyboardCore

struct KeyPicker: View {
    let title: String
    @SwiftUI.Binding var key: Key

    var body: some View {
        Picker(title, selection: $key) {
            if KeyCatalog.labels[key] == nil { Text(key.label).tag(key) }
            ForEach(KeyCatalog.all) { Text($0.label).tag($0) }
        }
    }
}

struct KeyboardView: View {
    @EnvironmentObject var model: AppModel
    @State private var draft = KeyboardCore.Binding(source: Key(4))
    @State private var editing = false
    @State private var editingProfileID: UUID?
    @State private var layer = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Toggle("Edit alternate layer", isOn: $layer)
                ScrollView(.horizontal) {
                    ZStack(alignment: .topLeading) {
                        ForEach(Self.layout) { cap in
                            Button { edit(cap.key) } label: {
                                Text(cap.title)
                                    .font(.system(size: 10, weight: .medium))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .background(isMapped(cap.key) ? Color.accentColor.opacity(0.22) : Color(nsColor: .controlBackgroundColor))
                                    .clipShape(RoundedRectangle(cornerRadius: 5))
                                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary) }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(cap.key.label)
                            .accessibilityLabel(cap.key.label)
                            .frame(width: cap.width * 34 - 3, height: cap.height * 34 - 3)
                            .offset(x: cap.x * 34, y: cap.y * 34)
                        }
                    }
                    .frame(width: 23.25 * 34, height: 6.25 * 34, alignment: .topLeading)
                }
                HStack {
                    Button("Add any key binding") { edit(Key(4)) }
                    Button("Apply Mac layout preset") { applyMacPreset() }
                    Menu("Caps Lock") {
                        Button("Map to Escape") { applyPreset([(57, 41)]) }
                        Button("Map to Control") { applyPreset([(57, 224)]) }
                    }
                }
                Picker("Layer trigger", selection: SwiftUI.Binding(get: { model.profile.layerKey }, set: { key in
                    var profile = model.profile
                    profile.layerKey = key
                    model.updateProfile(profile)
                })) {
                    Text("None").tag(Key?.none)
                    ForEach(KeyCatalog.all.filter { $0.page == 7 }) { Text($0.label).tag(Optional($0)) }
                }
                Text("Physical Fn is firmware-controlled. Use another key for the alternate layer.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(model.profile.bindings) { binding in
                    HStack {
                        Text("\(binding.source.label)\(binding.alternate ? " (alternate)" : "") → \(description(binding))")
                        Spacer()
                        Button("Edit") { edit(binding) }
                        Button("Remove") {
                            var profile = model.profile
                            profile.bindings.removeAll { $0.id == binding.id }
                            model.updateProfile(profile)
                        }
                    }
                }
                Text("Control + Option + Escape on the Razer always releases the keyboard.").font(.caption)
            }
        }
        .sheet(isPresented: $editing) {
            BindingEditor(draft: $draft, profileID: editingProfileID) { candidate in
                guard var profile = model.settings.profiles.first(where: { $0.id == editingProfileID }) else { return false }
                profile.bindings.removeAll { $0.id == candidate.id || ($0.source == candidate.source && $0.alternate == candidate.alternate) }
                profile.bindings.append(candidate)
                try model.applyProfileEdit(profile)
                return true
            }
            .environmentObject(model)
        }
    }

    private func isMapped(_ key: Key) -> Bool {
        model.profile.bindings.contains { $0.source == key && $0.alternate == layer }
    }

    private func edit(_ key: Key) {
        var binding = model.profile.bindings.first { $0.source == key && $0.alternate == layer } ??
            KeyboardCore.Binding(source: key, keys: [key])
        binding.alternate = layer
        edit(binding)
    }

    private func edit(_ binding: KeyboardCore.Binding) {
        editingProfileID = model.profile.id
        draft = binding
        editing = true
    }

    private func applyMacPreset() {
        applyPreset([(226, 227), (227, 226), (230, 231), (231, 230)])
    }

    private func applyPreset(_ assignments: [(UInt32, UInt32)]) {
        var profile = model.profile
        let sources = Set(assignments.map { Key($0.0) })
        profile.bindings.removeAll { !$0.alternate && sources.contains($0.source) }
        profile.bindings += assignments.map { KeyboardCore.Binding(source: Key($0.0), keys: [Key($0.1)]) }
        model.updateProfile(profile)
    }

    private func description(_ binding: KeyboardCore.Binding) -> String {
        switch binding.kind {
        case .keys: return binding.keys.map(\.label).joined(separator: " + ")
        case .text: return "Insert text"
        case .launch: return URL(fileURLWithPath: binding.text).lastPathComponent
        case .macro: return model.profile.macros.first { $0.id == binding.macroID }?.name ?? "Missing macro"
        case .pointer: return "Pointer / scroll"
        case .switchProfile: return model.settings.profiles.first { $0.id == binding.targetProfileID }?.name ?? "Next profile"
        case .disabled: return "Disabled"
        }
    }

    private struct Keycap: Identifiable {
        let key: Key
        let title: String
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let height: CGFloat
        var id: Key { key }
    }

    private static let layout: [Keycap] = {
        var keys: [Keycap] = []
        func add(_ code: UInt32, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 1, _ height: CGFloat = 1, _ title: String? = nil) {
            let key = Key(code)
            keys.append(Keycap(key: key, title: title ?? key.label, x: x, y: y, width: width, height: height))
        }
        func row(_ codes: [UInt32], from x: CGFloat, at y: CGFloat) {
            for (index, code) in codes.enumerated() { add(code, x + CGFloat(index), y) }
        }

        add(41, 0, 0, 1, 1, "Esc")
        row([58, 59, 60, 61], from: 2, at: 0)
        row([62, 63, 64, 65], from: 6.5, at: 0)
        row([66, 67, 68, 69], from: 11, at: 0)
        add(70, 15.5, 0, 1, 1, "PrtSc"); add(71, 16.5, 0, 1, 1, "ScrLk"); add(72, 17.5, 0)

        row([53, 30, 31, 32, 33, 34, 35, 36, 37, 38, 39, 45, 46], from: 0, at: 1.25)
        add(42, 13, 1.25, 2)
        add(43, 0, 2.25, 1.5)
        row([20, 26, 8, 21, 23, 28, 24, 12, 18, 19, 47, 48], from: 1.5, at: 2.25)
        add(49, 13.5, 2.25, 1.5)
        add(57, 0, 3.25, 1.75)
        row([4, 22, 7, 9, 10, 11, 13, 14, 15, 51, 52], from: 1.75, at: 3.25)
        add(40, 12.75, 3.25, 2.25)
        add(225, 0, 4.25, 2.25, 1, "Shift")
        row([29, 27, 6, 25, 5, 17, 16, 54, 55, 56], from: 2.25, at: 4.25)
        add(229, 12.25, 4.25, 2.75, 1, "Shift")
        for (index, code) in [UInt32(224), 227, 226].enumerated() {
            add(code, CGFloat(index) * 1.25, 5.25, 1.25, 1, ["Ctrl", "Cmd", "Opt"][index])
        }
        add(44, 3.75, 5.25, 6.25)
        for (index, code) in [UInt32(230), 231, 101, 228].enumerated() {
            add(code, 10 + CGFloat(index) * 1.25, 5.25, 1.25, 1, ["Opt", "Cmd", "Menu", "Ctrl"][index])
        }

        add(73, 15.5, 1.25, 1, 1, "Ins"); add(74, 16.5, 1.25); add(75, 17.5, 1.25, 1, 1, "PgUp")
        add(76, 15.5, 2.25, 1, 1, "Del"); add(77, 16.5, 2.25); add(78, 17.5, 2.25, 1, 1, "PgDn")
        add(82, 16.5, 4.25, 1, 1, "↑")
        add(80, 15.5, 5.25, 1, 1, "←"); add(81, 16.5, 5.25, 1, 1, "↓"); add(79, 17.5, 5.25, 1, 1, "→")

        add(83, 19, 1.25, 1, 1, "Num")
        add(84, 20, 1.25, 1, 1, "/"); add(85, 21, 1.25, 1, 1, "*"); add(86, 22, 1.25, 1, 1, "−")
        for number in 1...9 {
            add(UInt32(88 + number), 19 + CGFloat((number - 1) % 3), 4.25 - CGFloat((number - 1) / 3), 1, 1, "\(number)")
        }
        add(87, 22, 2.25, 1, 2, "+")
        add(88, 22, 4.25, 1, 2, "Enter")
        add(98, 19, 5.25, 2, 1, "0")
        add(99, 21, 5.25, 1, 1, ".")
        return keys
    }()
}

struct BindingEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @SwiftUI.Binding var draft: KeyboardCore.Binding
    let profileID: UUID?
    let save: (KeyboardCore.Binding) throws -> Bool

    private struct OutputKey: Identifiable {
        let id = UUID()
        var key: Key
    }

    @State private var outputKeys: [OutputKey]
    @State private var monitor: Any?
    @State private var recorder = ShortcutRecorder()
    @State private var editorMessage = ""

    init(draft: SwiftUI.Binding<KeyboardCore.Binding>, profileID: UUID?, save: @escaping (KeyboardCore.Binding) throws -> Bool) {
        _draft = draft
        self.profileID = profileID
        self.save = save
        _outputKeys = State(initialValue: draft.wrappedValue.keys.map { OutputKey(key: $0) })
    }

    var body: some View {
        Form {
            Text("Key assignment").font(.title2)
            KeyPicker(title: "Input", key: $draft.source)
            Toggle("Alternate layer", isOn: $draft.alternate)
            Picker("Action", selection: $draft.kind) {
                ForEach(ActionKind.allCases, id: \.self) { kind in
                    Text(kind == .switchProfile ? "Switch profile" : kind.rawValue.capitalized).tag(kind)
                }
            }
            switch draft.kind {
            case .keys:
                ForEach(outputKeys) { item in
                    HStack {
                        KeyPicker(title: "Output", key: keyBinding(for: item))
                        Button("Remove") { outputKeys.removeAll { $0.id == item.id } }
                    }
                }
                Button("Add output key / modifier") { outputKeys.append(OutputKey(key: Key(4))) }
                    .disabled(outputKeys.count >= 16)
                if monitor != nil {
                    Button("Cancel shortcut recording", action: stopRecording)
                    Text("Press the shortcut now.").foregroundStyle(.secondary)
                } else {
                    Button("Record shortcut…", action: startRecording)
                }
            case .text:
                TextEditor(text: $draft.text).frame(height: 120)
            case .launch:
                TextField("Absolute .app path", text: $draft.text)
                Button("Choose application") {
                    let panel = NSOpenPanel()
                    panel.directoryURL = URL(fileURLWithPath: "/Applications")
                    panel.allowedContentTypes = [.application]
                    if panel.runModal() == .OK { draft.text = panel.url?.path ?? "" }
                }
            case .macro:
                Picker("Macro", selection: $draft.macroID) {
                    Text("Choose").tag(UUID?.none)
                    ForEach(model.settings.profiles.first { $0.id == profileID }?.macros ?? []) { Text($0.name).tag(Optional($0.id)) }
                }
            case .pointer:
                Stepper("Horizontal movement: \(draft.dx)", value: $draft.dx, in: -127...127)
                Stepper("Vertical movement: \(draft.dy)", value: $draft.dy, in: -127...127)
                Stepper("Vertical scroll: \(draft.scroll)", value: $draft.scroll, in: -127...127)
                Stepper("Horizontal scroll: \(draft.hscroll)", value: $draft.hscroll, in: -127...127)
            case .switchProfile:
                Picker("Profile", selection: $draft.targetProfileID) {
                    Text("Next profile").tag(UUID?.none)
                    ForEach(model.settings.profiles) { Text($0.name).tag(Optional($0.id)) }
                }
            case .disabled:
                Text("This key produces no output.")
            }
            if !editorMessage.isEmpty { Text(editorMessage).foregroundStyle(.red) }
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Save", action: saveDraft).keyboardShortcut(.defaultAction).disabled(monitor != nil)
            }
        }
        .padding(24)
        .frame(width: 550)
        .onDisappear(perform: stopRecording)
        .onChange(of: draft.kind) { _, _ in stopRecording() }
    }

    private func keyBinding(for item: OutputKey) -> SwiftUI.Binding<Key> {
        SwiftUI.Binding(
            get: { outputKeys.first { $0.id == item.id }?.key ?? item.key },
            set: { key in
                if let index = outputKeys.firstIndex(where: { $0.id == item.id }) { outputKeys[index].key = key }
            }
        )
    }

    private func saveDraft() {
        var candidate = draft
        candidate.keys = outputKeys.map(\.key)
        do {
            if try save(candidate) { dismiss() }
            else { editorMessage = "The profile was deleted." }
        } catch { editorMessage = error.localizedDescription }
    }

    private func startRecording() {
        recorder.reset()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            record(event)
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func record(_ event: NSEvent) {
        let modifiers = Self.shortcutModifiers(from: event.modifierFlags)
        let result: ShortcutCaptureResult
        if event.type == .flagsChanged {
            result = recorder.handleFlagsChanged(keyCode: event.keyCode, modifiers: modifiers)
        } else {
            result = recorder.handleKeyDown(keyCode: event.keyCode, modifiers: modifiers)
        }
        switch result {
        case .pending:
            break
        case .captured(let keys):
            finishRecording(keys)
        case .unsupportedKey:
            editorMessage = "That key is unavailable for shortcut recording. Choose it from the Output menu."
            stopRecording()
        }
    }

    private static func shortcutModifiers(from flags: NSEvent.ModifierFlags) -> ShortcutModifiers {
        var result: ShortcutModifiers = []
        if flags.contains(.control) { result.insert(.control) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.command) { result.insert(.command) }
        return result
    }

    private func finishRecording(_ keys: [Key]) {
        outputKeys = keys.map { OutputKey(key: $0) }
        editorMessage = ""
        stopRecording()
    }
}
