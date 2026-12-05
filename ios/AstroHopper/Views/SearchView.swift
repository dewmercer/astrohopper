import SwiftUI

/// Search for an object by name or catalog number and make it the target.
struct SearchView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var searching = true
    @AppStorage("up_now_kind") private var upNowKind = AppModel.UpNowKind.deepSky
    @AppStorage("up_now_order") private var upNowOrder = AppModel.UpNowOrder.brightest

    private var results: [Int] { model.search(query) }

    var body: some View {
        NavigationStack {
            List {
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    upNow
                } else if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(results, id: \.self) { row($0) }
                        .themedRow(theme)
                }
            }
            .themedForm(theme)
            .themedTitle("Find Object", theme)
            .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "M31, NGC 7000, Vega, Jupiter…")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .onSubmit(of: .search) {
                if let first = results.first { select(first) }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                .themedBackground(theme)
            }
        }
    }

    /// Objects inside the altitude limits right now.
    @ViewBuilder
    private var upNow: some View {
        let items = model.upNow(upNowKind, order: upNowOrder)
        Section {
            Picker("Show", selection: $upNowKind) {
                ForEach(AppModel.UpNowKind.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Sort", selection: $upNowOrder) {
                ForEach(AppModel.UpNowOrder.allCases) { Text($0.label).tag($0) }
            }
            if items.isEmpty {
                Text("Nothing in range right now.").foregroundStyle(theme.secondary)
            }
            ForEach(items) { item in
                row(item.index, detail: upNowDetail(item))
            }
        } header: {
            Text("Up Now")
        } footer: {
            Text(upNowFooter)
        }
        .themedRow(theme)
    }

    private func upNowDetail(_ item: AppModel.UpNowItem) -> String {
        var s = "Alt \(Int(item.altitude.rounded()))°"
        if let leaves = item.leaves {
            s += " · until \(leaves.formatted(date: .omitted, time: .shortened))"
        } else {
            s += " · 12+ hours"
        }
        return s
    }

    private var upNowFooter: String {
        let r = model.altitudeRange
        let range = r.lowerBound > 0 || r.upperBound < 90
            ? "between \(Int(r.lowerBound))° and \(Int(r.upperBound))° altitude (Settings › Altitude Limits)"
            : "above the horizon"
        let mags = upNowKind == .planets ? "" : " Down to the map's faintest magnitude setting."
        return "Objects \(range), and how long they stay there.\(mags)"
    }

    private func row(_ index: Int, detail: String? = nil) -> some View {
        let obj = model.catalog[index]
        let limitNote = model.limitNote(index)
        return Button {
            select(index)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: obj.type.symbol)
                    .foregroundStyle(theme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(obj.displayName).foregroundStyle(theme.primary)
                    Text(([obj.summary] + obj.altNames).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(theme.secondary)
                        .lineLimit(1)
                    if let limitNote {
                        Text(limitNote)
                            .font(.caption)
                            .foregroundStyle(theme.secondary)
                    }
                    if let detail {
                        Text(detail)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(theme.secondary)
                    }
                }
                Spacer()
                if model.lastObserved(index) != nil {
                    Image(systemName: "checkmark.seal")
                        .foregroundStyle(theme.secondary)
                        .accessibilityLabel("Observed")
                }
                if index == model.targetIndex {
                    Image(systemName: "checkmark").foregroundStyle(theme.accent)
                }
            }
            .opacity(limitNote != nil ? 0.45 : 1)
        }
        .disabled(limitNote != nil)
    }

    private func select(_ index: Int) {
        guard !model.isOutsideLimits(index) else { return }
        model.selectTarget(index)
        dismiss()
    }
}
