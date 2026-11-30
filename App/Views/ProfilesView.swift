import SwiftUI
import AppKit
import KeyboardCore

struct ProfilesView: View {
    @EnvironmentObject var model: AppModel
    @State private var nameDraft = ""
    @State private var bundleID = ""
    @FocusState private var nameFocused: Bool

    private var nameError: String? { Profile.nameValidationError(nameDraft) }

    var body: some View {
        Form {
            Section("Profile") {
                TextField("Profile name", text: $nameDraft)
                    .focused($nameFocused)
                    .onSubmit(commitOrRevertName)
                if let nameError {
                    Text(nameError).font(.caption).foregroundStyle(.red)
                }
                Toggle("Switch automatically by application", isOn: $model.settings.automaticProfiles)
                LabeledContent("Active profile", value: model.activeProfileName)
                HStack {
                    Button("New profile") { model.addProfile() }
                    Button("Duplicate") { model.addProfile(duplicating: true) }
                    Button("Delete profile", role: .destructive) { model.deleteProfile() }
                        .disabled(model.settings.profiles.count == 1)
                }
            }
            Section("Assigned applications") {
                ForEach(Set(model.profile.applicationIDs).sorted(), id: \.self) { id in
                    HStack {
                        Text(id)
                        Spacer()
                        Button("Remove", role: .destructive) {
                            var profile = model.profile
                            profile.applicationIDs.removeAll { $0 == id }
                            model.updateProfile(profile)
                        }
                        .accessibilityLabel("Remove \(id)")
                    }
                }
                Button("Add Application…", action: chooseApplication)
                HStack {
                    TextField("Bundle identifier", text: $bundleID)
                        .onSubmit { addManualID() }
                    Button("Add", action: addManualID)
                        .disabled(bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            Section {
                HStack {
                    Button("Import profiles") { model.importSettings() }
                    Button("Export profiles") { model.exportSettings() }
                }
            } footer: {
                Text("Remapping, macros, and profile switch bindings work while the app is closed. Switching by application requires the app to be running.")
            }
        }
        .formStyle(.grouped)
        .onAppear { nameDraft = model.profile.name }
        .onChange(of: model.profile.id) { _, _ in nameDraft = model.profile.name }
        .onChange(of: model.profile.name) { _, next in
            if !nameFocused && nameDraft != next { nameDraft = next }
        }
        .onChange(of: nameDraft) { _, next in
            guard nameError == nil, next != model.profile.name else { return }
            if let index = model.settings.profiles.firstIndex(where: { $0.id == model.profile.id }) {
                model.settings.profiles[index].name = next
            }
        }
        .onChange(of: nameFocused) { _, focused in
            if !focused { commitOrRevertName() }
        }
    }

    private func commitOrRevertName() {
        if nameError != nil {
            nameDraft = model.profile.name
        } else if nameDraft != model.profile.name,
                  let index = model.settings.profiles.firstIndex(where: { $0.id == model.profile.id }) {
            model.settings.profiles[index].name = nameDraft
        }
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let id = Bundle(url: url)?.bundleIdentifier else {
            model.message = "That application has no bundle identifier."
            return
        }
        _ = add(id)
    }

    private func addManualID() {
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty, add(id) { bundleID = "" }
    }

    private func add(_ id: String) -> Bool {
        var profile = model.profile
        guard !profile.applicationIDs.contains(id) else {
            model.message = "\(id) is already assigned to this profile."
            return false
        }
        profile.applicationIDs.append(id)
        return model.updateProfile(profile)
    }
}
