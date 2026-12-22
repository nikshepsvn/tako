import SwiftUI

/// The sidebar composer's model menu: one CLI's models and effort, or a submenu for each when
/// several take the task.
struct ModelMenu: View {
    @ObservedObject var picker: ModelPicker
    let kinds: [SessionKind]

    private var isDefault: Bool { kinds.allSatisfy { picker.choice($0).isDefault } }

    private var summary: String {
        kinds.count == 1 ? picker.summary(kinds[0]) : kinds.map { "\($0.displayName): \(picker.summary($0))" }.joined(separator: ", ")
    }

    var body: some View {
        Menu {
            if kinds.count == 1 {
                ModelMenuItems(picker: picker, kind: kinds[0])
            } else {
                ForEach(kinds) { kind in
                    Menu(kind.displayName) { ModelMenuItems(picker: picker, kind: kind) }
                }
            }
        } label: {
            if kinds.count == 1, !isDefault {
                Text(picker.summary(kinds[0])).foregroundStyle(Tone.text).lineLimit(1)
            } else {
                Image(systemName: "cpu").foregroundStyle(isDefault ? Tone.faint : Tone.text)
            }
        }
        .tint(isDefault ? Tone.faint : Tone.text)
        .fixedSize()
        .help("Model: " + summary)
        .accessibilityLabel("Model: " + summary)
    }
}

/// The New Terminal sheet's model field.
struct ModelField: View {
    @ObservedObject var picker: ModelPicker
    let kind: SessionKind

    var body: some View {
        Menu(picker.summary(kind)) { ModelMenuItems(picker: picker, kind: kind) }
            .help("The model and effort this agent starts on")
            .accessibilityLabel("Model: " + picker.summary(kind))
    }
}

private struct ModelMenuItems: View {
    @ObservedObject var picker: ModelPicker
    let kind: SessionKind

    var body: some View {
        let choice = picker.choice(kind)
        let catalog = picker.catalogs[kind]
        let listed = catalog?.listed ?? []
        item(picker.defaultModelTitle(kind), chosen: choice.model == nil) { picker.chooseModel(nil, for: kind) }
        Divider()
        if catalog == nil { Text("Reading \(kind.displayName)'s models…") }
        if let problem = catalog?.problem { Text(problem) }
        ForEach(listed) { model in
            item(model.title, chosen: choice.model == model.name) { picker.chooseModel(model.name, for: kind) }
        }
        if let name = choice.model, !listed.contains(where: { $0.name == name }) {
            item(picker.modelTitle(kind), chosen: true) {}
        }
        Button("Other Model…") {
            if let name = Self.askName(kind) { picker.chooseModel(name, for: kind) }
        }
        effort(choice.effort)
    }

    @ViewBuilder private func effort(_ chosen: ReasoningEffort?) -> some View {
        let levels = picker.efforts(kind)
        if !levels.isEmpty || chosen != nil {
            Divider()
            Menu("Effort: " + (chosen?.title ?? picker.defaultEffortTitle(kind))) {
                item(picker.defaultEffortTitle(kind), chosen: chosen == nil) { picker.chooseEffort(nil, for: kind) }
                Divider()
                ForEach(levels) { level in
                    item(level.title, chosen: chosen == level) { picker.chooseEffort(level, for: kind) }
                }
                if let chosen, !levels.contains(chosen) { item(chosen.title, chosen: true) {} }
            }
        }
    }

    @ViewBuilder private func item(_ title: String, chosen: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if chosen { Label(title, systemImage: "checkmark") } else { Text(title) }
        }
    }

    /// A model the list doesn't have. The CLI is the judge of the name; Tako refuses only what a
    /// shell could read as something else.
    @MainActor private static func askName(_ kind: SessionKind) -> String? {
        let field = NSTextField(string: "")
        field.frame = NSRect(x: 0, y: 0, width: Size.picker, height: 24)
        var why = "The name as \(kind.displayName) takes it."
        while true {
            let alert = NSAlert()
            alert.messageText = "Which model?"
            alert.informativeText = why
            alert.accessoryView = field
            alert.addButton(withTitle: "Use Model")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            if let name = AgentOptions.validModel(field.stringValue) { return name }
            why = "A model name has only letters, digits and - _ . : / [ ]"
        }
    }
}
