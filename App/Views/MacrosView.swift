import SwiftUI
import KeyboardCore

struct MacrosView: View {
    @EnvironmentObject var model: AppModel
    @State private var draft = Macro()
    @State private var editing = false
    @State private var profileID: UUID?
    @State private var editorMessage = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Macros").font(.title2)
            Text("Recording captures only this keyboard and temporarily suppresses typing. Stop recording with the mouse. Assign a saved macro on the Keyboard page.")
                .foregroundStyle(.secondary)
            HStack {
                Button(model.recording ? "Stop and save recording" : "Record keyboard / buttons") {
                    if model.recording { model.finishRecording() } else { model.beginRecording() }
                }
                .disabled(!model.helperConnected && !model.recording)
                Button("Create manually") {
                    var macro = Macro()
                    macro.steps = [.init(key: Key(4), down: true), .init(key: Key(4), down: false, delayMS: 50)]
                    edit(macro)
                }
                Text("\(model.recordedSteps.count) recorded steps")
            }
            List(model.profile.macros) { macro in
                HStack {
                    Text(macro.name)
                    Text("\(macro.steps.count) steps · \(macro.mode.rawValue)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Edit") { edit(macro) }
                    Button("Delete", role: .destructive) {
                        var profile = model.profile
                        profile.bindings.removeAll { $0.kind == .macro && $0.macroID == macro.id }
                        profile.macros.removeAll { $0.id == macro.id }
                        model.updateProfile(profile)
                    }
                }
            }
        }
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading) {
                TextField("Name", text: $draft.name)
                Picker("Playback", selection: $draft.mode) {
                    ForEach(MacroMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if draft.mode == .counted {
                    Stepper("Repeat \(draft.repetitions) times", value: $draft.repetitions, in: 1...1000)
                }
                List {
                    ForEach(draft.steps) { step in
                        let binding = stepBinding(for: step)
                        HStack {
                            TextField("Delay ms", value: binding.delayMS, format: .number).frame(width: 90)
                            KeyPicker(title: "Key", key: binding.key)
                            Toggle("Down", isOn: binding.down)
                            Button("↑") { move(step.id, by: -1) }
                                .accessibilityLabel("Move step up")
                                .disabled(draft.steps.first?.id == step.id)
                            Button("↓") { move(step.id, by: 1) }
                                .accessibilityLabel("Move step down")
                                .disabled(draft.steps.last?.id == step.id)
                            Button("Duplicate") { duplicate(step.id) }
                                .disabled(draft.steps.count >= 4096)
                            Button("Delete") { draft.steps.removeAll { $0.id == step.id } }
                        }.buttonStyle(.borderless)
                    }
                }
                HStack {
                    Button("Add key press/release") {
                        draft.steps += [.init(key: Key(4), down: true), .init(key: Key(4), down: false, delayMS: 50)]
                    }.disabled(draft.steps.count > 4094)
                    Spacer()
                    Menu("Delays") {
                        Button("Normalize delays (20 ms)") { setDelays(20) }
                        Button("Clear delays") { setDelays(0) }
                    }
                }
                if !editorMessage.isEmpty { Text(editorMessage).foregroundStyle(.red) }
                HStack {
                    Button("Cancel") { editing = false }
                    Spacer()
                    Button("Save", action: saveDraft).keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 740, height: 480)
        }
    }

    private func edit(_ macro: Macro) {
        profileID = model.profile.id
        draft = macro
        var seen = Set<UUID>()
        for index in draft.steps.indices {
            if !seen.insert(draft.steps[index].id).inserted { draft.steps[index].id = UUID() }
        }
        editorMessage = ""
        editing = true
    }

    private func saveDraft() {
        guard var profile = model.settings.profiles.first(where: { $0.id == profileID }) else {
            editorMessage = "The profile was deleted."
            return
        }
        if let index = profile.macros.firstIndex(where: { $0.id == draft.id }) {
            profile.macros[index] = draft
        } else {
            profile.macros.append(draft)
        }
        do {
            try model.applyProfileEdit(profile)
            editing = false
        } catch { editorMessage = error.localizedDescription }
    }

    private func stepBinding(for step: MacroStep) -> SwiftUI.Binding<MacroStep> {
        SwiftUI.Binding(
            get: { draft.steps.first { $0.id == step.id } ?? step },
            set: { updated in
                if let index = draft.steps.firstIndex(where: { $0.id == step.id }) { draft.steps[index] = updated }
            }
        )
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = draft.steps.firstIndex(where: { $0.id == id }),
              draft.steps.indices.contains(index + offset) else { return }
        draft.steps.swapAt(index, index + offset)
    }

    private func duplicate(_ id: UUID) {
        guard let index = draft.steps.firstIndex(where: { $0.id == id }), draft.steps.count < 4096 else { return }
        let step = draft.steps[index]
        draft.steps.insert(.init(key: step.key, down: step.down, delayMS: step.delayMS), at: index + 1)
    }

    private func setDelays(_ delay: Int) {
        for index in draft.steps.indices { draft.steps[index].delayMS = delay }
    }
}
