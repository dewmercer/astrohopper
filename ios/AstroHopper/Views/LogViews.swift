import SwiftUI

/// Adds or edits one observing log entry.
struct LogEntryEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State var entry: LogEntry
    let isNew: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Object", value: entry.name)
                    DatePicker("Time", selection: $entry.date)
                    LabeledContent("Eyepiece") {
                        TextField("25 mm, 48×", text: $entry.eyepiece)
                            .multilineTextAlignment(.trailing)
                    }
                }
                .themedRow(theme)
                Section("Notes") {
                    TextField("What did you see?", text: $entry.note, axis: .vertical)
                        .lineLimit(3...8)
                }
                .themedRow(theme)
            }
            .themedForm(theme)
            .themedTitle(isNew ? "Log Observation" : "Observation", theme)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                .themedBackground(theme)
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if isNew { model.log.add(entry) } else { model.log.update(entry) }
                        dismiss()
                    }
                }
                .themedBackground(theme)
            }
        }
    }
}

/// Settings › Observing Log: everything observed, newest first.
struct ObservingLogView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var editing: LogEntry?

    var body: some View {
        let entries = model.log.sorted
        List {
            if entries.isEmpty {
                ContentUnavailableView("Nothing Logged Yet", systemImage: "checkmark.seal",
                                       description: Text("Tap Observed on the target card to log an object."))
                    .listRowBackground(Color.clear)
            }
            ForEach(entries) { e in
                Button {
                    editing = e
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(e.name).foregroundStyle(theme.primary)
                        Text(([e.date.formatted(date: .abbreviated, time: .shortened)] + (e.eyepiece.isEmpty ? [] : [e.eyepiece]))
                                .joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(theme.secondary)
                        if !e.note.isEmpty {
                            Text(e.note).font(.footnote).foregroundStyle(theme.primary).lineLimit(3)
                        }
                    }
                }
            }
            .onDelete { offsets in
                model.log.delete(Set(offsets.map { entries[$0].id }))
            }
            .themedRow(theme)
        }
        .themedForm(theme)
        .themedTitle("Observing Log", theme)
        .toolbar {
            if !entries.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    // shared only where the user sends it
                    ShareLink(item: model.log.text, subject: Text("AstroHopper Observing Log"))
                }
                .themedBackground(theme)
            }
        }
        .sheet(item: $editing) { e in
            LogEntryEditor(entry: e, isNew: false).themed(theme)
        }
    }
}
