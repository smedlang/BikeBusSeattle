import SwiftUI
import MapKit
import CoreLocation

// MARK: - Bike-lane scoring
//
// OTP doesn't expose per-edge bike-infrastructure tags in its plan response,
// so we approximate by matching the per-step `streetName` against a list of
// known bike facilities. The score is the fraction of total bike-leg
// distance that lands on a matched street, in [0, 1].
//
// This is a name-based heuristic, not a routing-graph query. It will miss
// streets that have bike lanes but no "trail/cycletrack/path" hint in the
// name and aren't on the curated list (e.g., a recently-protected stretch
// of Eastlake that just shows up as "Eastlake Ave E" in OSM). The curated
// set covers the major Seattle protected corridors and dedicated paths;
// edits welcome as the network expands.

/// Total bike-leg distance and the portion of it on known bike
/// infrastructure, summed across every bike leg in the itinerary. Returns
/// (0, 0) for itineraries with no bike legs.
fileprivate func bikeLaneDistances(_ it: Itinerary) -> (onLane: Double, total: Double) {
    var total: Double = 0
    var onLane: Double = 0
    for leg in it.legs where leg.mode == "BICYCLE" || leg.mode == "BICYCLE_RENT" {
        guard let steps = leg.steps else { continue }
        for step in steps {
            total += step.distance
            if isBikeInfrastructure(step.streetName) {
                onLane += step.distance
            }
        }
    }
    return (onLane, total)
}

/// Fraction of the bike legs on known bike infrastructure, in [0, 1].
/// 0 if there are no bike legs (or no steps).
fileprivate func bikeLaneFraction(_ it: Itinerary) -> Double {
    let (onLane, total) = bikeLaneDistances(it)
    return total > 0 ? onLane / total : 0
}

/// Coarse "how bike-friendly is this route" bucket used as the primary
/// sort key. We bucket instead of sorting on the raw fraction so a route
/// with 78% bike infra always beats one with 41%, even if the 41% one is
/// a couple minutes faster — the user explicitly asked for bike-lane
/// preference to be paramount. Within a bucket, time wins.
fileprivate func bikeLaneBucket(_ fraction: Double) -> Int {
    if fraction >= 0.75 { return 3 }
    if fraction >= 0.50 { return 2 }
    if fraction >= 0.25 { return 1 }
    return 0
}

/// Returns true when a step's street name strongly suggests it's on
/// dedicated bike infrastructure. Two paths to true: substring match on
/// generic bike-infra keywords (catches unlisted trails, greenways, paths
/// in OSM), or exact match against the curated Seattle list below.
fileprivate func isBikeInfrastructure(_ streetName: String?) -> Bool {
    guard let raw = streetName else { return false }
    let n = raw.lowercased()
    if n.contains("trail")       { return true }
    if n.contains("cycletrack")  { return true }
    if n.contains("cycle track") { return true }
    if n.contains("bike path")   { return true }
    if n.contains("greenway")    { return true }
    // "path" alone is too greedy — matches "pathway", street names like
    // "Sandy Beach Path" rarely. We allow it because most "Path" entries
    // in Seattle OSM are bike/ped paths, but exclude the false-positive
    // "pathway" since it's a generic English word and shows up sometimes.
    if n.contains("path") && !n.contains("pathway") { return true }
    return seattleBikeCorridors.contains(n)
}

/// Curated list of Seattle-area streets / facilities with significant
/// protected bike infrastructure. Names are lowercased and stored exactly
/// as OTP/OSM emits them; trailing directionals (E / N / NE / etc.) are
/// part of the name. Matching is exact-equals against the lowercased
/// streetName, not substring, so "2nd Ave" won't accidentally match
/// "NW 102nd Ave".
fileprivate let seattleBikeCorridors: Set<String> = [
    // Multi-use trails (effectively cycleways end-to-end)
    "burke-gilman trail",
    "burke gilman trail",
    "elliott bay trail",
    "westlake cycletrack",
    "westlake cycle track",
    "mountains to sound greenway",
    "interurban trail",
    "interurban trail north",
    "interurban trail south",
    "chief sealth trail",
    "i-90 trail",
    "ship canal trail",
    "alaskan way trail",
    "duwamish trail",
    "soundview trail",
    "centennial trail",
    "sammamish river trail",
    "cedar river trail",
    "missing link",
    // Downtown / First Hill / Capitol Hill protected lanes. These streets
    // also carry car traffic, so the name alone doesn't reveal the bike
    // lane — they're hardcoded here on the strength of SDOT signage.
    "2nd ave",
    "4th ave",
    "7th ave",
    "pike st",
    "pine st",
    "broadway",
    "broadway e",
    "12th ave",
    "12th ave e",
    "dexter ave n",
    "roosevelt way",
    "roosevelt way ne",
    // Neighborhood greenways / arterials with bike facilities
    "linden ave n",
    "fremont ave n",
    "8th ave nw",
    "17th ave nw",
    "39th ave ne",
    "ravenna ave ne",
    "lake washington blvd",
    "lake washington blvd e",
    "lake washington blvd s",
    "beacon ave s",
    "phinney ave n",
    "stone way n",
    "wallingford ave n",
    // Eastside
    "bellevue-redmond rd",
    "northrup way",
    "lakeview dr",
]

struct ContentView: View {
    @StateObject private var location = LocationManager()

    @State private var fromQuery = ""
    @State private var toQuery   = ""
    @State private var fromCoord: CLLocationCoordinate2D?
    @State private var toCoord:   CLLocationCoordinate2D?

    @State private var mode: TripMode = .bikeTransit
    @State private var itineraries: [Itinerary] = []
    @State private var selectedItinerary: Itinerary?
    @State private var isLoading = false
    @State private var errorMessage: String?

    /// Full itinerary lists for every mode, cached so switching modes in the
    /// bottom bar doesn't require a re-fetch. Populated by `planTrip()` which
    /// fires all three queries in parallel.
    @State private var modeItineraries: [TripMode: [Itinerary]] = [:]

    /// Which field is currently presenting the place-search sheet (nil = none).
    enum SearchTarget: Identifiable { case from, to; var id: Int { hashValue } }
    @State private var searchTarget: SearchTarget?

    /// Departure/arrival target for the trip.
    @State private var when: TimeTarget = .leaveNow
    @State private var showTimePicker = false

    /// Routing preference (fastest vs. less biking/walking vs. safer bike).
    @State private var preference: RoutePreference = .fastest
    @State private var showPrefs = false

    /// Itinerary currently shown in the detail sheet (nil = none).
    @State private var detailItinerary: Itinerary?

    var body: some View {
        ZStack {
            ItineraryMapView(itinerary: selectedItinerary)
                .ignoresSafeArea()

            // Top: just the search bar and any loading/error hint.
            VStack(spacing: 8) {
                searchCard
                if isLoading {
                    ProgressView().padding(8)
                } else if let err = errorMessage {
                    Text(err).font(.caption).foregroundColor(.red).padding(6)
                }
            }
            .padding(.horizontal)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            // Bottom stack: time/preferences chips sit above one unified panel
            // that houses the mode bar and the itinerary list together, so the
            // mode pills read as a header on top of the list rather than a
            // floating row above it.
            if !modeItineraries.isEmpty {
                VStack(spacing: 8) {
                    timeRow
                    bottomPanel
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .onAppear {
            location.requestWhenInUse()
            location.requestOneShotLocation()
            // Default From to the user's current location. If they want to
            // change it they can tap the From row inside the search sheet.
            if fromQuery.isEmpty { fromQuery = "Your location" }
        }
        .onChange(of: location.lastLocation?.coordinate.latitude) { _, _ in
            // Bind the live GPS fix to the "Your location" default as soon
            // as CoreLocation delivers one.
            if fromQuery == "Your location", let c = location.lastLocation?.coordinate {
                fromCoord = c
            }
        }
        .sheet(isPresented: $showTimePicker) {
            TimeTargetSheet(target: $when) {
                if fromCoord != nil && toCoord != nil { planTrip() }
            }
            .presentationDetents([.height(340), .medium])
        }
        .sheet(isPresented: $showPrefs) {
            PreferencesSheet(preference: $preference) {
                if fromCoord != nil && toCoord != nil { planTrip() }
            }
            .presentationDetents([.height(320), .medium])
        }
        .sheet(item: $detailItinerary) { it in
            ItineraryDetailView(itinerary: it, mode: mode, preference: preference)
                .presentationDetents([.height(260), .medium, .large])
                .presentationDragIndicator(.visible)
                // Keep the map pannable/zoomable while the sheet is at the
                // small detent. Once the user drags it up to medium or large,
                // the sheet becomes modal and the map dims as normal.
                .presentationBackgroundInteraction(.enabled(upThrough: .height(260)))
                .interactiveDismissDisabled(false)
        }
        .sheet(item: $searchTarget) { target in
            PlaceSearchSheet(
                initialField: target == .from ? .from : .to,
                fromQuery: $fromQuery,
                fromCoord: $fromCoord,
                toQuery:   $toQuery,
                toCoord:   $toCoord,
                lastLocation: location.lastLocation,
                onCommit: {
                    if fromCoord != nil && toCoord != nil { planTrip() }
                }
            )
        }
    }

    // MARK: - Subviews

    /// Two-row search card: From on top, To below, with a swap button on the
    /// right that flips the two endpoints. The From row is pre-filled with
    /// "Your location" on first launch; tapping either row opens the
    /// place-search sheet focused on that field.
    private var searchCard: some View {
        HStack(spacing: 8) {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 8))
                        .foregroundColor(.green)
                        .frame(width: 14)
                    placeRow(
                        text: fromQuery.isEmpty ? "Choose start" : fromQuery,
                        isPlaceholder: fromQuery.isEmpty
                    ) {
                        searchTarget = .from
                    }
                }
                HStack(spacing: 8) {
                    Image(systemName: "mappin.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                        .frame(width: 14)
                    placeRow(
                        text: toQuery.isEmpty ? "Where to?" : toQuery,
                        isPlaceholder: toQuery.isEmpty
                    ) {
                        searchTarget = .to
                    }
                }
            }
            Button(action: swapEndpoints) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .padding(8)
                    .background(Color(.tertiarySystemBackground), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(fromQuery.isEmpty && toQuery.isEmpty)
            .opacity((fromQuery.isEmpty && toQuery.isEmpty) ? 0.4 : 1)
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    /// Exchange From and To (both display string and resolved coordinate) and
    /// re-plan if both endpoints are set. Reaches into `planTrip()` instead of
    /// just clearing results so the user gets the swapped route immediately.
    private func swapEndpoints() {
        let savedQuery = fromQuery
        let savedCoord = fromCoord
        fromQuery = toQuery
        fromCoord = toCoord
        toQuery = savedQuery
        toCoord = savedCoord
        if fromCoord != nil && toCoord != nil {
            planTrip()
        }
    }

    /// Tappable "text field" that opens the place-search sheet.
    private func placeRow(text: String, isPlaceholder: Bool, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            Text(text)
                .foregroundColor(isPlaceholder ? .secondary : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(8)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
    }

    /// Horizontal bar of three mode pills — Bike only, Bike + Transit, Transit
    /// only — that sits as the header row of the bottom panel, visually fused
    /// with the itinerary list below.
    private var modeBar: some View {
        HStack(spacing: 6) {
            modePill(.bikeOnly)
            modePill(.bikeTransit)
            modePill(.transitOnly)
        }
    }

    /// Single pill inside the mode bar. Shows the mode's icons and either the
    /// fastest duration (when itineraries are available for that mode) or a
    /// "—" dash when that mode has no results yet. Content uses a small font
    /// and a single-line layout so the icon(s) + duration always fit together.
    private func modePill(_ m: TripMode) -> some View {
        let isActive = (m == mode)
        let fastest = modeItineraries[m]?.map(\.duration).min()
        return Button {
            if mode != m {
                mode = m
                updateCurrentItineraries()
            }
        } label: {
            HStack(spacing: 4) {
                modeIcons(for: m)
                Text(durationLabel(for: fastest))
                    .bold()
            }
            .font(.caption)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .foregroundColor(isActive ? .white : .primary)
            .background {
                if isActive {
                    Capsule().fill(Color.accentColor)
                } else {
                    Capsule().fill(Color(.tertiarySystemBackground))
                }
            }
            .overlay(
                Capsule().strokeBorder(
                    isActive ? Color.clear : Color.secondary.opacity(0.2),
                    lineWidth: 0.5
                )
            )
        }
        .buttonStyle(.plain)
        .disabled(fastest == nil)
        .opacity(fastest == nil ? 0.55 : 1)
    }

    /// SF Symbol(s) for a given mode. Bike + Transit shows two icons side by
    /// side so the "multimodal" nature is obvious at a glance.
    @ViewBuilder
    private func modeIcons(for m: TripMode) -> some View {
        switch m {
        case .bikeOnly:
            Image(systemName: "bicycle")
        case .bikeTransit:
            HStack(spacing: 1) {
                Image(systemName: "bicycle")
                Image(systemName: "tram.fill")
            }
        case .transitOnly:
            Image(systemName: "tram.fill")
        }
    }

    /// Unified container that holds the mode bar and itinerary list in a
    /// single rounded card with a divider between them, so the mode pills
    /// read as a header on top of the list rather than a floating row above.
    private var bottomPanel: some View {
        VStack(spacing: 0) {
            modeBar
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            if !itineraries.isEmpty {
                Divider()
                VStack(spacing: 0) {
                    ForEach(Array(itineraries.enumerated()), id: \.element.id) { idx, it in
                        ItineraryRow(
                            itinerary: it,
                            isSelected: selectedItinerary?.id == it.id
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedItinerary = it
                            detailItinerary = it
                        }
                        if idx < itineraries.count - 1 {
                            Divider().padding(.leading, 12)
                        }
                    }
                }
            }
        }
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(Color.secondary.opacity(0.15), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
    }

    /// Format a total-seconds duration as "12 min" or "1 h 5 min" / "2 h".
    /// Returns "—" for a nil duration so the pill renders a visible but
    /// de-emphasized placeholder while that mode's query is still in flight.
    private func durationLabel(for seconds: Int?) -> String {
        guard let s = seconds else { return "—" }
        let minutes = Int((Double(s) / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        let h = minutes / 60
        let m = minutes % 60
        return m == 0 ? "\(h) h" : "\(h) h \(m) min"
    }

    /// Chip that shows the current depart/arrive target and opens the picker.
    private var timeRow: some View {
        HStack(spacing: 8) {
            Button {
                showTimePicker = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: when.arriveBy ? "flag.checkered" : "clock")
                    Text(when.chipLabel).font(.subheadline).bold()
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)

            // Preferences chip — bike-only mode runs both .faster and
            // .lessEffort queries automatically and surfaces a "Flatter"
            // alternative only when one exists, so there's no preference
            // to set here. The chip is hidden in that mode to make that
            // explicit.
            if mode != .bikeOnly {
                Button {
                    showPrefs = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: prefIcon)
                        Text(preference.rawValue).font(.caption).bold()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer()

            if case .leaveNow = when {
                EmptyView()
            } else {
                Button {
                    when = .leaveNow
                    if fromCoord != nil && toCoord != nil { planTrip() }
                } label: {
                    Text("Now").font(.caption).bold()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var prefIcon: String {
        switch preference {
        case .fastest:    return "hare"
        case .lessActive: return "figure.seated.side"
        }
    }

    // MARK: - Filtering

    /// Drop pure-walk / pure-bike alternatives for transit-involving modes,
    /// keeping input order. OTP sometimes returns a walk-only itinerary in
    /// the transit-only response (fallback when no transit works); we hide
    /// those unless they're the only option available.
    ///
    /// Input order is preserved on purpose — for bike-involving modes the
    /// caller has already re-ranked by (duration + climb penalty), so we
    /// don't want to stomp that with a duration-only re-sort here.
    static func filterForMode(_ its: [Itinerary], mode: TripMode) -> [Itinerary] {
        guard mode == .bikeTransit || mode == .transitOnly else {
            return its
        }
        let withTransit = its.filter { it in
            it.legs.contains(where: { $0.isTransit })
        }
        return withTransit.isEmpty ? its : withTransit
    }

    /// Collapse itineraries that use the same boarding stations, regardless
    /// of which route is caught there. If three itineraries all start by
    /// walking to Westlake Station — one on the 1-Line, one on the 2-Line,
    /// one on the E Line — they're all "walk to Westlake" from the user's
    /// perspective, so we show only the first (fastest). Trips that board
    /// at a genuinely different station stay as separate options.
    /// Walk/bike-only trips are never deduped against each other.
    static func dedupeByTransitStops(_ its: [Itinerary]) -> [Itinerary] {
        var seen = Set<String>()
        var result: [Itinerary] = []
        for (i, it) in its.enumerated() {
            // Key = ordered list of boarding-stop names (no route info)
            let stops = it.legs
                .filter { $0.isTransit }
                .map { normalizeStop($0.from.name) }
            let key = stops.isEmpty ? "none-\(i)" : stops.joined(separator: "|")
            if !seen.contains(key) {
                seen.insert(key)
                result.append(it)
            }
        }
        return result
    }

    /// Stop names from GTFS can vary ("Westlake Station", "Westlake Sta",
    /// "Westlake Sta - Bay 1"). Normalize to improve dedup accuracy.
    private static func normalizeStop(_ name: String) -> String {
        let lowered = name.lowercased()
        // Drop bay/platform suffixes so "Westlake Sta - Bay 1" and
        // "Westlake Sta - Bay 3" collapse to the same station.
        let trimmed = lowered
            .replacingOccurrences(of: #"\s*-\s*bay\s*\d+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s*platform\s*\d+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "station", with: "sta")
            .trimmingCharacters(in: .whitespaces)
        return trimmed
    }

    // MARK: - Actions

    /// Plan trips for all three modes in parallel and cache each result in
    /// `modeItineraries`. The visible list (`itineraries`) is derived from
    /// whichever mode is currently active — switching pills in `modeBar` just
    /// re-reads the cache instead of re-hitting the network.
    private func planTrip() {
        guard let f = fromCoord, let t = toCoord else { return }
        isLoading = true
        errorMessage = nil

        // Snapshot the current plan inputs so late-returning parallel queries
        // can be ignored if the user has already changed destination or time.
        let startedWhen = when
        let startedPref = preference
        let startedFrom = f
        let startedTo = t

        Task {
            async let bt = Self.safePlan(
                from: startedFrom, to: startedTo,
                mode: .bikeTransit, when: startedWhen, preference: startedPref
            )
            // Bike-only fires three flavors in parallel — faster (time-
            // priority), less-effort (slope-priority), safer (safety-
            // priority). The user doesn't pick a flavor; we merge afterwards
            // and dedupe routes that converge to the same path, so on
            // single-corridor trips you see one option and on trips with
            // multiple viable bike paths you see all of them.
            async let boFaster = Self.safePlan(
                from: startedFrom, to: startedTo,
                mode: .bikeOnly, when: startedWhen, preference: startedPref,
                bikePreference: .faster
            )
            async let boFlat = Self.safePlan(
                from: startedFrom, to: startedTo,
                mode: .bikeOnly, when: startedWhen, preference: startedPref,
                bikePreference: .lessEffort
            )
            async let boSafer = Self.safePlan(
                from: startedFrom, to: startedTo,
                mode: .bikeOnly, when: startedWhen, preference: startedPref,
                bikePreference: .safer
            )
            async let to = Self.safePlan(
                from: startedFrom, to: startedTo,
                mode: .transitOnly, when: startedWhen, preference: startedPref
            )

            let (btRes, fastRes, flatRes, saferRes, toRes) =
                await (bt, boFaster, boFlat, boSafer, to)

            // Merge the three bike-only candidate sets. See `mergeBikeOnly`
            // for the dedup rules — it removes routes that converge to the
            // same path across flavors but keeps everything else, so the
            // user sees as many distinct alternatives as actually exist.
            let boRes = await Self.mergeBikeOnly(flavorSets: [
                (.faster,     fastRes  ?? []),
                (.lessEffort, flatRes  ?? []),
                (.safer,      saferRes ?? []),
            ])

            // Client-side elevation-aware re-rank for modes with bike legs.
            // This is a safety net: even if OTP's graph wasn't built with
            // elevation data (so `slopeFactor` was a no-op server-side), we
            // still push steep itineraries down the list here, and favor
            // options that route to flatter / downhill transit stops.
            async let btRanked: [Itinerary]? = {
                guard let r = btRes else { return nil }
                return await ElevationService.reRankByClimb(r)
            }()
            async let boRanked: [Itinerary]? = {
                guard !boRes.isEmpty else { return nil }
                return await ElevationService.reRankByClimb(boRes)
            }()
            let (btFinal, boFinal) = await (btRanked, boRanked)

            // Only apply results if the inputs haven't changed underneath us.
            await MainActor.run {
                guard
                    self.fromCoord?.latitude == startedFrom.latitude,
                    self.fromCoord?.longitude == startedFrom.longitude,
                    self.toCoord?.latitude == startedTo.latitude,
                    self.toCoord?.longitude == startedTo.longitude
                else { return }

                var dict: [TripMode: [Itinerary]] = [:]
                if let r = btFinal { dict[.bikeTransit] = Self.dedupeByTransitStops(Self.filterForMode(r, mode: .bikeTransit)) }
                if let r = boFinal { dict[.bikeOnly]    = Self.dedupeByTransitStops(Self.filterForMode(r, mode: .bikeOnly)) }
                // Transit-only has no bike legs, so no elevation re-rank is
                // needed — sort purely by duration.
                if let r = toRes {
                    let sorted = r.sorted { $0.duration < $1.duration }
                    dict[.transitOnly] = Self.dedupeByTransitStops(Self.filterForMode(sorted, mode: .transitOnly))
                }

                self.modeItineraries = dict
                self.updateCurrentItineraries()

                if dict.isEmpty {
                    self.errorMessage = "No routes found."
                }
                self.isLoading = false
            }
        }
    }

    /// Non-throwing wrapper around `RoutingClient.plan` so `async let` can run
    /// all three mode queries without `try await`. Returns `nil` when the
    /// query errors out — that mode's pill will show "—" instead.
    /// `bikePreference` is only consulted for bike-only mode.
    private static func safePlan(
        from f: CLLocationCoordinate2D,
        to t: CLLocationCoordinate2D,
        mode: TripMode,
        when: TimeTarget,
        preference: RoutePreference,
        bikePreference: BikePreference = .faster
    ) async -> [Itinerary]? {
        do {
            return try await RoutingClient.plan(
                from: f, to: t, mode: mode, when: when,
                preference: preference, bikePreference: bikePreference
            )
        } catch {
            return nil
        }
    }

    /// Merge the bike-only candidate sets that came back from each
    /// `BikePreference` query (`.faster`, `.lessEffort`, `.safer`). The
    /// goal is to surface every meaningfully distinct alternative without
    /// rendering near-duplicates that just differ in OTP cost-rounding.
    ///
    /// Two itineraries are treated as the same route — and the second one
    /// dropped — when their duration, total bike-leg climb, AND total bike
    /// distance all match within tolerance. That triple has to converge for
    /// a true duplicate; if any one of them differs meaningfully (a flatter
    /// detour, a longer protected-lane corridor, a faster direct shot)
    /// both routes survive and the user sees them as separate options.
    ///
    /// Iteration order is the order of the `flavorSets` argument, which is
    /// also the priority for keeping the flavor tag: a route that appears
    /// first under `.faster` keeps its `.faster` tag (no badge), while a
    /// route that only shows up under `.lessEffort` or `.safer` keeps that
    /// tag and gets the corresponding badge in the UI.
    ///
    /// Climb is fetched via `ElevationService.profile`, which memoizes per
    /// encoded polyline — second-time-around merges of the same trip are
    /// essentially free.
    private static func mergeBikeOnly(
        flavorSets: [(BikePreference, [Itinerary])]
    ) async -> [Itinerary] {
        let all = flavorSets.flatMap { $0.1 }
        if all.isEmpty { return [] }

        // Dedup tolerances. Tight enough that genuinely distinct corridors
        // (different streets, even similar ride length) both survive;
        // loose enough that the same corridor priced two ways under
        // different triangles collapses to one row.
        let durTolSec = 60                     // ±1 minute
        let climbTolMeters: Double = 10        // ±33 ft
        let distTolMiles: Double = 0.1         // ±~160 m

        // Compute total bike-leg climb for every candidate, in parallel.
        var climbById: [String: Double] = [:]
        await withTaskGroup(of: (String, Double).self) { group in
            for it in all {
                group.addTask {
                    var c: Double = 0
                    for leg in it.legs where leg.mode == "BICYCLE" || leg.mode == "BICYCLE_RENT" {
                        if let p = try? await ElevationService.profile(forEncoded: leg.legGeometry.points) {
                            c += p.climbMeters
                        }
                    }
                    return (it.id, c)
                }
            }
            for await (id, c) in group { climbById[id] = c }
        }

        var unique: [Itinerary] = []
        for (_, set) in flavorSets {
            for it in set {
                let c = climbById[it.id] ?? 0
                let isDup = unique.contains { other in
                    let oc = climbById[other.id] ?? 0
                    return abs(other.duration - it.duration) <= durTolSec
                        && abs(oc - c) <= climbTolMeters
                        && abs(other.bikeMiles - it.bikeMiles) <= distTolMiles
                }
                if !isDup {
                    unique.append(it)
                }
            }
        }
        return unique
    }

    /// Pull itineraries for the currently-selected mode out of the cache and
    /// assign them to the visible list. Called on mode switch and after each
    /// successful `planTrip()`.
    private func updateCurrentItineraries() {
        let its = modeItineraries[mode] ?? []
        itineraries = its
        // Keep the currently-selected itinerary if it still exists in the
        // new list; otherwise snap to the fastest option for this mode.
        let keepCurrent = selectedItinerary.map { cur in
            its.contains(where: { $0.id == cur.id })
        } ?? false
        if !keepCurrent {
            selectedItinerary = its.first
        }
    }

}

// MARK: - Itinerary card

/// Full-width row for one itinerary. Shows a compact, left-to-right sequence
/// of the legs — bike → transit line → bike, etc. — with duration or line
/// name inside each chip.
struct ItineraryRow: View {
    let itinerary: Itinerary
    let isSelected: Bool

    /// Total climb across all bike legs in this itinerary, in feet. Populated
    /// asynchronously by the `.task` below — `nil` while in flight or before
    /// the row first appears, so the bike-summary line renders miles only and
    /// adds the climb in once the value lands.
    @State private var totalClimbFeet: Int?

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            // Left: total time as a single bold focal point. For trips under
            // an hour we show "23" big + "min" caption; for trips ≥ 60 min we
            // show "1h" big + "5 min" caption (or just "1h" if the remainder
            // is zero). Monospaced digits keep adjacent rows aligned.
            VStack(alignment: .leading, spacing: -2) {
                Text(durationPrimary)
                    .font(.title).bold()
                    .monospacedDigit()
                if !durationSecondary.isEmpty {
                    Text(durationSecondary)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .frame(minWidth: 50, alignment: .leading)

            // Right: stacked lines — depart → arrive clock times, the leg
            // chip sequence, an optional bike summary (miles + climb), and
            // (for transit trips) the absolute boarding time + stop name.
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(itinerary.timeRange)
                        .font(.subheadline).bold()
                    // Bike-only alternative tags. `.faster` is the implicit
                    // default and gets no badge — the badge only appears when
                    // a route survives the merge as a *distinct* alternative
                    // because of its slope or safety priority.
                    if itinerary.bikeFlavor == .lessEffort {
                        flavorBadge("Flatter", icon: "leaf.fill", color: .green)
                    } else if itinerary.bikeFlavor == .safer {
                        flavorBadge("Safer", icon: "shield.lefthalf.filled", color: .blue)
                    }
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(visibleLegs.enumerated()), id: \.offset) { idx, leg in
                            chip(for: leg)
                            if idx < visibleLegs.count - 1 {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

                if itinerary.bikeMiles > 0 {
                    Text(bikeSummary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if let transit = firstTransitLeg {
                    Text("\(clockTime(for: transit)) from \(transit.from.name)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Subtle tint on the selected row — no per-row card, so it sits
        // inside the shared list container as one item among many.
        .background(isSelected ? Color.accentColor.opacity(0.10) : Color.clear)
        // Pull total climb across all bike legs. Each profile() call hits
        // ElevationCache before the network, so this is free on the second
        // appearance of the same itinerary (e.g., after a mode-pill toggle).
        .task(id: itinerary.id) {
            guard itinerary.bikeMiles > 0, totalClimbFeet == nil else { return }
            var meters: Double = 0
            for leg in itinerary.legs where leg.mode == "BICYCLE" || leg.mode == "BICYCLE_RENT" {
                if let p = try? await ElevationService.profile(forEncoded: leg.legGeometry.points) {
                    meters += p.climbMeters
                }
            }
            totalClimbFeet = Int((meters * 3.28084).rounded())
        }
    }

    /// Big-number portion of the duration display.
    /// "23" for trips < 60 min, "1h" / "2h" for longer trips.
    private var durationPrimary: String {
        let total = itinerary.durationMinutes
        if total < 60 { return "\(total)" }
        return "\(total / 60)h"
    }

    /// Caption portion of the duration display.
    /// "min" for short trips, "5 min" for hour+ trips with a remainder, ""
    /// when the duration is an exact number of hours (caller hides the line).
    private var durationSecondary: String {
        let total = itinerary.durationMinutes
        if total < 60 { return "min" }
        let m = total % 60
        return m == 0 ? "" : "\(m) min"
    }

    /// Small color-coded capsule used to tag bike-only alternatives that
    /// emerged from a non-default `BikePreference` (i.e., flatter or safer
    /// detours that survived the merge as distinct routes).
    private func flavorBadge(_ text: String, icon: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9))
            Text(text)
                .font(.caption2).bold()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundColor(color)
        .background(color.opacity(0.15), in: Capsule())
    }

    /// "5.2 mi" while elevation is still loading, "5.2 mi · ↗ 240 ft" once
    /// the climb has been computed. Hidden entirely when the itinerary has
    /// no bike legs. Miles use 1 decimal under 10 mi, 0 decimals above.
    private var bikeSummary: String {
        let miles = itinerary.bikeMiles
        let milesStr = miles < 10
            ? String(format: "%.1f mi", miles)
            : String(format: "%.0f mi", miles)
        if let feet = totalClimbFeet, feet > 0 {
            return "\(milesStr) · ↗ \(feet) ft"
        }
        return milesStr
    }

    /// First transit leg in the itinerary (used for the boarding-time line).
    private var firstTransitLeg: Leg? {
        itinerary.legs.first(where: { $0.isTransit })
    }

    /// "11:47 PM" — hour+minute boarding time for a transit leg.
    private func clockTime(for leg: Leg) -> String {
        let depart = Date(timeIntervalSince1970: TimeInterval(leg.startTime) / 1000)
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f.string(from: depart)
    }

    /// Drop sub-minute legs (OTP sometimes emits a 20-second walk-to-bus-stop
    /// leg that just clutters the sequence).
    private var visibleLegs: [Leg] {
        itinerary.legs.filter { $0.durationMinutes >= 1 }
    }

    /// One chip per leg. For bike/walk it shows a duration ("8 min"). For
    /// transit it shows the line's short name ("1 Line", "E Line", "40").
    /// Uses a caption font so three chips + chevrons fit comfortably beside
    /// the prominent minutes label on the left.
    private func chip(for leg: Leg) -> some View {
        HStack(spacing: 4) {
            Image(systemName: iconName(for: leg.mode))
                .font(.caption2)
            Text(chipLabel(for: leg))
                .font(.caption).bold()
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .foregroundColor(tint(for: leg))
        .background(tint(for: leg).opacity(0.15), in: Capsule())
    }

    private func chipLabel(for leg: Leg) -> String {
        switch leg.mode {
        case "BICYCLE", "BICYCLE_RENT", "WALK":
            return "\(leg.durationMinutes) min"
        default:
            // Transit — prefer route short name ("1 Line"), fall back to long name.
            if let s = leg.route?.shortName, !s.isEmpty { return s }
            if let l = leg.route?.longName,  !l.isEmpty { return l }
            return leg.mode.capitalized
        }
    }

    private func iconName(for mode: String) -> String {
        switch mode {
        case "BICYCLE", "BICYCLE_RENT": return "bicycle"
        case "WALK":                    return "figure.walk"
        case "BUS":                     return "bus.fill"
        case "RAIL", "TRAM", "SUBWAY":  return "tram.fill"
        case "FERRY":                   return "ferry.fill"
        default:                        return "arrow.right"
        }
    }

    private func tint(for leg: Leg) -> Color {
        switch leg.mode {
        case "BICYCLE", "BICYCLE_RENT": return .green
        case "WALK":                    return .gray
        case "BUS":                     return .blue
        case "RAIL", "TRAM", "SUBWAY":  return .purple
        case "FERRY":                   return .teal
        default:                        return .primary
        }
    }

}

// MARK: - Time target sheet

/// Sheet that lets the user pick between "Leave now", "Depart at", "Arrive by"
/// and choose a specific time.
struct TimeTargetSheet: View {
    @Binding var target: TimeTarget
    /// Called with the final target after the user taps Done.
    var onCommit: () -> Void

    @Environment(\.dismiss) private var dismiss

    enum Kind: String, CaseIterable, Identifiable {
        case now = "Leave now"
        case depart = "Depart at"
        case arrive = "Arrive by"
        var id: String { rawValue }
    }

    @State private var kind: Kind = .now
    @State private var date: Date = Date()

    var body: some View {
        NavigationStack {
            Form {
                Picker("", selection: $kind) {
                    ForEach(Kind.allCases) { k in Text(k.rawValue).tag(k) }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 12, leading: 12, bottom: 12, trailing: 12))

                if kind != .now {
                    DatePicker(
                        kind == .depart ? "Depart at" : "Arrive by",
                        selection: $date,
                        displayedComponents: [.date, .hourAndMinute]
                    )
                    .datePickerStyle(.compact)
                }
            }
            .navigationTitle("When")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        switch kind {
                        case .now:    target = .leaveNow
                        case .depart: target = .leaveAt(date)
                        case .arrive: target = .arriveBy(date)
                        }
                        dismiss()
                        onCommit()
                    }
                }
            }
            .onAppear {
                // Seed the picker from the existing target.
                switch target {
                case .leaveNow:
                    kind = .now
                    date = Date()
                case .leaveAt(let d):
                    kind = .depart
                    date = d
                case .arriveBy(let d):
                    kind = .arrive
                    date = d
                }
            }
        }
    }
}

// MARK: - Itinerary detail

/// Full turn-by-turn breakdown for a single itinerary.
/// Shown when the user taps one of the cards in the carousel.
struct ItineraryDetailView: View {
    let itinerary: Itinerary
    let mode: TripMode
    let preference: RoutePreference
    @Environment(\.dismiss) private var dismiss
    @State private var showNavigation = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    goButton
                    Divider()
                    ForEach(Array(itinerary.legs.enumerated()), id: \.offset) { idx, leg in
                        LegDetailRow(leg: leg)
                        if idx < itinerary.legs.count - 1 {
                            Divider().padding(.leading, 36)
                        }
                    }
                    Divider()
                    arriveFooter
                }
                .padding()
            }
            .navigationTitle("Trip details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fullScreenCover(isPresented: $showNavigation) {
                TripNavigationView(itinerary: itinerary, mode: mode, preference: preference)
            }
        }
    }

    private var goButton: some View {
        Button {
            showNavigation = true
        } label: {
            HStack {
                Image(systemName: "location.north.line.fill")
                Text("GO").bold()
            }
            .font(.title3)
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(itinerary.formattedDuration)
                .font(.largeTitle).bold()
            Text(itinerary.timeRange)
                .font(.subheadline).foregroundColor(.secondary)
            Text(itinerary.summary)
                .font(.caption).foregroundColor(.secondary)
        }
    }

    private var arriveFooter: some View {
        HStack(spacing: 10) {
            Image(systemName: "flag.checkered")
                .foregroundColor(.secondary)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text("Arrive \(itinerary.legs.last?.to.name ?? "")")
                    .font(.subheadline).bold()
                Text(formattedArrivalTime)
                    .font(.caption).foregroundColor(.secondary)
            }
            Spacer()
        }
    }

    private var formattedArrivalTime: String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f.string(from: itinerary.endDate)
    }
}

/// Single leg row in the detail view.
private struct LegDetailRow: View {
    let leg: Leg
    @State private var elevation: ElevationProfile?
    @State private var elevLoading: Bool = false

    private var isBike: Bool {
        leg.mode == "BICYCLE" || leg.mode == "BICYCLE_RENT"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconName)
                .font(.title3)
                .foregroundColor(tint)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.subheadline).bold()
                    if leg.isTransit {
                        RealtimeBadge(status: leg.realtimeStatus)
                    }
                    if isBike, let e = elevation {
                        HillBadge(profile: e)
                    }
                    Spacer()
                }

                if leg.isTransit {
                    // Board / ride / alight block
                    Label {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Board at \(leg.startTimeString)").bold()
                            Text(leg.from.name).foregroundColor(.secondary)
                        }
                    } icon: {
                        Image(systemName: "circle.fill")
                            .font(.caption2).foregroundColor(tint)
                    }
                    .font(.caption)

                    Text("Ride \(leg.durationMinutes) min")
                        .font(.caption).foregroundColor(.secondary)
                        .padding(.leading, 18)

                    Label {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("Get off at \(leg.endTimeString)").bold()
                            Text(leg.to.name).foregroundColor(.secondary)
                        }
                    } icon: {
                        Image(systemName: "mappin.circle.fill")
                            .font(.caption2).foregroundColor(tint)
                    }
                    .font(.caption)
                } else {
                    // Walk / bike block
                    HStack(spacing: 6) {
                        Text("\(leg.durationMinutes) min")
                        if let d = leg.distanceString {
                            Text("·")
                            Text(d)
                        }
                        Text("·")
                        Text("\(leg.startTimeString) → \(leg.endTimeString)")
                    }
                    .font(.caption).foregroundColor(.secondary)

                    if !leg.from.name.isEmpty {
                        Text("From \(leg.from.name)")
                            .font(.caption2).foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    if !leg.to.name.isEmpty {
                        Text("To \(leg.to.name)")
                            .font(.caption2).foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    // Hill profile for bike legs only (walk legs are usually
                    // short enough that elevation isn't interesting).
                    if isBike {
                        if let e = elevation {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(e.summaryLine)
                                    .font(.caption).foregroundColor(.secondary)
                                ElevationSparkline(samples: e.samples)
                                    .frame(height: 36)
                            }
                            .padding(.top, 2)
                        } else if elevLoading {
                            Text("Loading elevation…")
                                .font(.caption2).foregroundColor(.secondary)
                                .padding(.top, 2)
                        }
                    }
                }
            }
            Spacer()
        }
        .task {
            guard isBike, elevation == nil, !elevLoading else { return }
            elevLoading = true
            defer { elevLoading = false }
            do {
                elevation = try await ElevationService.profile(forEncoded: leg.legGeometry.points)
            } catch {
                // Leave elevation nil — the chip/summary just won't render.
            }
        }
    }

    private var title: String {
        switch leg.mode {
        case "WALK": return "Walk"
        case "BICYCLE", "BICYCLE_RENT": return "Bike"
        default: return leg.displayName
        }
    }

    private var iconName: String {
        switch leg.mode {
        case "BICYCLE", "BICYCLE_RENT": return "bicycle"
        case "WALK":                    return "figure.walk"
        case "BUS":                     return "bus.fill"
        case "RAIL", "TRAM", "SUBWAY":  return "tram.fill"
        case "FERRY":                   return "ferry.fill"
        default:                        return "arrow.right"
        }
    }

    private var tint: Color {
        switch leg.mode {
        case "BICYCLE", "BICYCLE_RENT": return .green
        case "WALK":                    return .secondary
        case "BUS":                     return .blue
        case "RAIL", "TRAM", "SUBWAY":  return .purple
        case "FERRY":                   return .teal
        default:                        return .primary
        }
    }
}

// MARK: - Preferences sheet

/// Sheet where the user picks how OTP should weight its options:
/// pure speed, less biking/walking, or safer bike routing.
struct PreferencesSheet: View {
    @Binding var preference: RoutePreference
    var onCommit: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Route preference") {
                    ForEach(RoutePreference.allCases) { p in
                        HStack {
                            Image(systemName: icon(for: p))
                                .foregroundColor(.accentColor)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.rawValue).font(.body).bold()
                                Text(blurb(for: p))
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            Spacer()
                            if preference == p {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { preference = p }
                    }
                }
            }
            .navigationTitle("Preferences")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                        onCommit()
                    }
                }
            }
        }
    }

    private func icon(for p: RoutePreference) -> String {
        switch p {
        case .fastest:    return "hare"
        case .lessActive: return "figure.seated.side"
        }
    }

    private func blurb(for p: RoutePreference) -> String {
        switch p {
        case .fastest:
            return "Minimum total travel time. Bike legs still prefer protected lanes."
        case .lessActive:
            return "Use transit more, bike or walk less even if it takes longer."
        }
    }
}

// MARK: - Realtime badge

/// Small pill shown next to a transit leg's title. Encodes whether the
/// departure/arrival is live, and if so, how far off schedule it's running.
struct RealtimeBadge: View {
    let status: RealTimeStatus

    var body: some View {
        switch status {
        case .unknown:   EmptyView()
        case .scheduled:
            badge(text: "Scheduled", color: .gray, dot: false)
        case .onTime:
            badge(text: "On time", color: .green, dot: true)
        case .late(let m):
            badge(text: "\(m) min late", color: .orange, dot: true)
        case .early(let m):
            badge(text: "\(m) min early", color: .blue, dot: true)
        case .canceled:
            badge(text: "Canceled", color: .red, dot: false)
        }
    }

    @ViewBuilder
    private func badge(text: String, color: Color, dot: Bool) -> some View {
        HStack(spacing: 4) {
            if dot {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
            }
            Text(text)
                .font(.caption2).bold()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundColor(color)
        .background(color.opacity(0.15), in: Capsule())
    }
}

// MARK: - Hill badge + sparkline

/// Small "↗ 240 ft" pill shown next to a bike leg's title. Color-coded by
/// how hard the climbing is — green for flat, orange for hilly, red for steep.
struct HillBadge: View {
    let profile: ElevationProfile

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "mountain.2.fill")
                .font(.system(size: 9))
            Text(profile.chipLabel)
                .font(.caption2).bold()
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundColor(color)
        .background(color.opacity(0.15), in: Capsule())
    }

    private var color: Color {
        switch profile.difficulty {
        case .flat:    return .green
        case .rolling: return .blue
        case .hilly:   return .orange
        case .steep:   return .red
        }
    }
}

/// Line-chart of elevation along the leg. Values are normalized to the
/// sample min/max so you see the *shape* of the hills, not absolute altitude.
struct ElevationSparkline: View {
    let samples: [Double]

    var body: some View {
        GeometryReader { geo in
            if samples.count < 2 {
                EmptyView()
            } else {
                let lo = samples.min() ?? 0
                let hi = samples.max() ?? 1
                let range = max(hi - lo, 1)   // avoid divide-by-zero on flat legs
                let w = geo.size.width
                let h = geo.size.height
                let step = w / CGFloat(samples.count - 1)

                ZStack {
                    // Filled area under the curve
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: h))
                        for (i, v) in samples.enumerated() {
                            let x = CGFloat(i) * step
                            let y = h - CGFloat((v - lo) / range) * h
                            p.addLine(to: CGPoint(x: x, y: y))
                        }
                        p.addLine(to: CGPoint(x: w, y: h))
                        p.closeSubpath()
                    }
                    .fill(Color.green.opacity(0.18))

                    // Stroke on top
                    Path { p in
                        for (i, v) in samples.enumerated() {
                            let x = CGFloat(i) * step
                            let y = h - CGFloat((v - lo) / range) * h
                            if i == 0 {
                                p.move(to: CGPoint(x: x, y: y))
                            } else {
                                p.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                    }
                    .stroke(Color.green, lineWidth: 1.5)
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
