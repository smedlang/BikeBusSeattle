import SwiftUI
import MapKit
import CoreLocation

/// Modal sheet that owns both the From and To fields for a route.
///
/// The main screen only shows "Where to?" — tapping it opens this sheet
/// with the From row pre-filled as "Your location" and the To row as the
/// active text field. The user can tap the From row to search for a
/// different start point, or tap the location button to snap it back to
/// their current GPS fix.
///
/// The sheet commits (dismisses + plans the trip) as soon as both
/// From and To have resolved coordinates.
struct PlaceSearchSheet: View {
    enum ActiveField { case from, to }

    let initialField: ActiveField
    @Binding var fromQuery: String
    @Binding var fromCoord: CLLocationCoordinate2D?
    @Binding var toQuery:   String
    @Binding var toCoord:   CLLocationCoordinate2D?
    let lastLocation: CLLocation?
    /// Called once both From and To have coordinates. The caller typically
    /// kicks off `planTrip()` here.
    var onCommit: () -> Void

    @StateObject private var manager = PlaceSearchManager()
    @State private var active: ActiveField
    @State private var query: String = ""
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(
        initialField: ActiveField,
        fromQuery: Binding<String>,
        fromCoord: Binding<CLLocationCoordinate2D?>,
        toQuery:   Binding<String>,
        toCoord:   Binding<CLLocationCoordinate2D?>,
        lastLocation: CLLocation?,
        onCommit: @escaping () -> Void
    ) {
        self.initialField  = initialField
        self._fromQuery    = fromQuery
        self._fromCoord    = fromCoord
        self._toQuery      = toQuery
        self._toCoord      = toCoord
        self.lastLocation  = lastLocation
        self.onCommit      = onCommit
        self._active       = State(initialValue: initialField)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Both fields always visible at the top of the sheet.
                VStack(spacing: 8) {
                    fieldRow(
                        field: .from,
                        icon: "circle",
                        iconColor: .green,
                        text: fromQuery,
                        placeholder: "Your location"
                    )
                    fieldRow(
                        field: .to,
                        icon: "mappin",
                        iconColor: .red,
                        text: toQuery,
                        placeholder: "Where to?"
                    )
                }
                .padding()
                .background(Color(.secondarySystemBackground))

                List {
                    if query.isEmpty {
                        Section {
                            Text("Try \"University of Washington\", \"Pike Place Market\", or \"500 Pine St Seattle\".")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    } else if manager.suggestions.isEmpty && !manager.isSearching {
                        Section {
                            Text("No matches.").foregroundColor(.secondary)
                        }
                    } else {
                        ForEach(manager.suggestions, id: \.self) { s in
                            Button {
                                pick(s)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.title)
                                        .font(.body)
                                        .foregroundColor(.primary)
                                    if !s.subtitle.isEmpty {
                                        Text(s.subtitle)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
            .navigationTitle(active == .from ? "From" : "Where to?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.large])
    }

    // MARK: - Field row

    @ViewBuilder
    private func fieldRow(
        field: ActiveField,
        icon: String,
        iconColor: Color,
        text: String,
        placeholder: String
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundColor(iconColor)

            if active == field {
                // Active field is the live search text field.
                TextField(placeholder, text: $query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.words)
                    .focused($focused)
                    .onChange(of: query) { _, new in manager.search(new) }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    }
                }
            } else {
                // Inactive field shows the committed value (or placeholder)
                // and swaps to become the active one when tapped.
                Button {
                    switchTo(field)
                } label: {
                    Text(text.isEmpty ? placeholder : text)
                        .foregroundColor(text.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
            }

            // Quick "snap From to current location" shortcut.
            if field == .from {
                Button {
                    snapFromToCurrentLocation()
                } label: {
                    Image(systemName: "location.fill")
                        .foregroundColor(.accentColor)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(active == field ? Color(.systemBackground) : Color(.tertiarySystemBackground))
        .cornerRadius(10)
    }

    // MARK: - Actions

    private func switchTo(_ field: ActiveField) {
        active = field
        query = ""
        manager.search("")
        focused = true
    }

    private func snapFromToCurrentLocation() {
        guard let loc = lastLocation else { return }
        fromCoord = loc.coordinate
        fromQuery = "Your location"
        // If To is still empty, move focus there so the user can keep
        // typing without an extra tap.
        if toCoord == nil {
            switchTo(.to)
        } else {
            commit()
        }
    }

    private func pick(_ s: MKLocalSearchCompletion) {
        Task {
            if let (name, coord) = await manager.resolve(s) {
                await MainActor.run {
                    switch active {
                    case .from:
                        fromQuery = name
                        fromCoord = coord
                        if toCoord == nil {
                            switchTo(.to)
                        } else {
                            commit()
                        }
                    case .to:
                        toQuery = name
                        toCoord = coord
                        if fromCoord == nil {
                            switchTo(.from)
                        } else {
                            commit()
                        }
                    }
                }
            }
        }
    }

    private func commit() {
        dismiss()
        onCommit()
    }
}
