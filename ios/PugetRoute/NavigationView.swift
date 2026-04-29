import SwiftUI
import MapKit
import CoreLocation

/// Full-screen turn-by-turn navigation for a chosen itinerary.
///
/// Walk / bike legs get step-by-step directions that advance automatically as
/// the user gets within ~20m of the next step. Transit legs show a boarding /
/// alighting card; the user taps "I'm off" or it auto-advances once the
/// scheduled end time passes.
///
/// Off-route detection: while on a walk/bike leg, if the user is more than
/// ~60m from the leg polyline for several seconds, we call OTP again with the
/// same mode + preference and replace the remaining itinerary with a fresh
/// plan from the current GPS fix to the original destination.
struct TripNavigationView: View {
    // Passed in from ItineraryDetailView
    private let initialItinerary: Itinerary
    private let mode: TripMode
    private let preference: RoutePreference

    @Environment(\.dismiss) private var dismiss
    @StateObject private var location = LocationManager()

    /// Mutable so auto-reroute can replace it mid-trip.
    @State private var itinerary: Itinerary
    @State private var currentLegIndex: Int = 0
    @State private var currentStepIndex: Int = 0
    @State private var now: Date = Date()

    /// Consecutive ticks (~1s each) the user has been > offRouteThreshold m
    /// from the active leg polyline. We wait a few ticks before triggering
    /// a reroute to avoid GPS jitter.
    @State private var offRouteStreak: Int = 0
    @State private var isRerouting: Bool = false
    @State private var rerouteCount: Int = 0
    @State private var lastRerouteAt: Date? = nil

    private let offRouteThresholdMeters: Double = 60
    private let offRouteStreakToReroute: Int = 6      // ≈6 sec of drift
    private let minSecondsBetweenReroutes: Double = 15

    private let ticker = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    init(itinerary: Itinerary, mode: TripMode, preference: RoutePreference) {
        self.initialItinerary = itinerary
        self.mode = mode
        self.preference = preference
        self._itinerary = State(initialValue: itinerary)
    }

    /// The final destination — the last leg's endpoint. Used to replan on
    /// off-route. Captured from the current itinerary; stays consistent across
    /// reroutes because we always replan to this coordinate.
    private var finalDestination: CLLocationCoordinate2D {
        itinerary.legs.last?.to.coordinate ?? CLLocationCoordinate2D(latitude: 0, longitude: 0)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            NavigationMapView(
                itinerary: itinerary,
                userLocation: location.lastLocation,
                heading: location.heading,
                currentLegIndex: currentLegIndex
            )
            .ignoresSafeArea()

            VStack(spacing: 10) {
                rerouteBanner
                instructionBanner
                Spacer()
                bottomCard
            }
            .padding()
        }
        .onAppear {
            location.requestWhenInUse()
            location.startLiveUpdates()
        }
        .onDisappear {
            location.stopLiveUpdates()
        }
        .onReceive(ticker) { t in
            now = t
            tryAutoAdvance()
            tryReroute()
        }
    }

    // MARK: - Current references

    private var currentLeg: Leg? {
        guard itinerary.legs.indices.contains(currentLegIndex) else { return nil }
        return itinerary.legs[currentLegIndex]
    }

    private var currentStep: WalkStep? {
        guard let leg = currentLeg,
              let steps = leg.steps,
              steps.indices.contains(currentStepIndex) else { return nil }
        return steps[currentStepIndex]
    }

    /// Where the next maneuver happens. For walk/bike, it's the next step's
    /// location; for the last step or transit legs, it's the leg's end.
    private var nextManeuverCoord: CLLocationCoordinate2D? {
        guard let leg = currentLeg else { return nil }
        if let steps = leg.steps, steps.indices.contains(currentStepIndex + 1) {
            return steps[currentStepIndex + 1].coordinate
        }
        return leg.to.coordinate
    }

    private var distanceToNextManeuver: CLLocationDistance? {
        guard let user = location.lastLocation, let target = nextManeuverCoord else { return nil }
        return user.distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude))
    }

    // MARK: - Reroute banner

    @ViewBuilder
    private var rerouteBanner: some View {
        if isRerouting {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("Rerouting…")
                    .font(.subheadline).bold()
                    .foregroundColor(.white)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Color.orange, in: RoundedRectangle(cornerRadius: 10))
            .shadow(radius: 2)
            .transition(.opacity)
        }
    }

    // MARK: - Banner (next instruction)

    @ViewBuilder
    private var instructionBanner: some View {
        if let leg = currentLeg {
            if leg.isTransit {
                transitBanner(leg: leg)
            } else {
                walkBikeBanner(leg: leg)
            }
        } else {
            arrivedBanner
        }
    }

    private func walkBikeBanner(leg: Leg) -> some View {
        HStack(spacing: 14) {
            Image(systemName: currentStep?.icon ?? (leg.mode == "BICYCLE" ? "bicycle" : "figure.walk"))
                .font(.largeTitle).bold()
                .foregroundColor(.white)
                .frame(width: 56)
            VStack(alignment: .leading, spacing: 2) {
                Text(currentStep?.instruction ?? (leg.mode == "BICYCLE" ? "Start biking" : "Start walking"))
                    .font(.title3).bold()
                    .foregroundColor(.white)
                    .lineLimit(2)
                if let d = distanceToNextManeuver {
                    Text(formatMeters(d)).font(.subheadline).foregroundColor(.white.opacity(0.85))
                }
                // If next leg is transit, hint at boarding so the user knows
                // where this walk/bike is taking them.
                if let next = nextTransitLeg {
                    Text("Then board \(next.displayName) at \(next.from.name)")
                        .font(.caption).foregroundColor(.white.opacity(0.8))
                        .lineLimit(2)
                }
            }
            Spacer()
        }
        .padding(14)
        .background(Color.blue, in: RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 4)
    }

    /// Transit banner: top row = board info, bottom row = alight info.
    /// The user wants to know both *where to catch it* and *where to get off*.
    private func transitBanner(leg: Leg) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // --- Board row ---
            HStack(spacing: 14) {
                Image(systemName: transitIcon(leg.mode))
                    .font(.largeTitle).bold()
                    .foregroundColor(.white)
                    .frame(width: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Board \(leg.displayName)")
                        .font(.headline).bold().foregroundColor(.white)
                        .lineLimit(2)
                    Text("at \(leg.from.name)")
                        .font(.caption).foregroundColor(.white.opacity(0.85))
                        .lineLimit(2)
                    Text(boardCountdown(leg: leg))
                        .font(.subheadline).bold().foregroundColor(.white)
                }
                Spacer()
            }

            Divider().background(Color.white.opacity(0.35))

            // --- Alight row ---
            HStack(spacing: 14) {
                Image(systemName: "figure.walk.arrival")
                    .font(.title2).bold()
                    .foregroundColor(.white)
                    .frame(width: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Get off at")
                        .font(.caption).foregroundColor(.white.opacity(0.85))
                    Text(leg.to.name)
                        .font(.headline).bold().foregroundColor(.white)
                        .lineLimit(2)
                    Text("arriving \(leg.endTimeString)")
                        .font(.caption).foregroundColor(.white.opacity(0.85))
                }
                Spacer()
            }
        }
        .padding(14)
        .background(Color.purple, in: RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 4)
    }

    private var arrivedBanner: some View {
        HStack {
            Image(systemName: "flag.checkered").font(.largeTitle).foregroundColor(.white)
            Text("You've arrived").font(.title2).bold().foregroundColor(.white)
            Spacer()
        }
        .padding(14)
        .background(Color.green, in: RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 4)
    }

    /// Next transit leg after the current one (if any), so walk/bike banners
    /// can hint at what's coming up.
    private var nextTransitLeg: Leg? {
        let after = currentLegIndex + 1
        guard itinerary.legs.indices.contains(after) else { return nil }
        return itinerary.legs[after..<itinerary.legs.count].first(where: { $0.isTransit })
    }

    // MARK: - Bottom card

    private var bottomCard: some View {
        VStack(spacing: 8) {
            HStack {
                Label(remainingTimeString, systemImage: "clock")
                    .font(.subheadline).bold()
                Spacer()
                Text("Arriving \(arrivalTimeString)")
                    .font(.subheadline).foregroundColor(.secondary)
            }

            if let leg = currentLeg {
                HStack(spacing: 8) {
                    Image(systemName: iconName(for: leg.mode))
                        .foregroundColor(.secondary)
                    Text(leg.displayName)
                        .font(.caption).bold()
                        .lineLimit(1)
                    Spacer()
                    if let steps = leg.steps, steps.count > 1 {
                        Text("Step \(min(currentStepIndex + 1, steps.count)) / \(steps.count)")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }

            // No manual "advance" button — navigation auto-advances as the
            // user walks/bikes into each maneuver, and when transit legs
            // reach their scheduled end time. The user only needs End and
            // an optional manual Reroute.
            HStack(spacing: 10) {
                Button {
                    dismiss()
                } label: {
                    Text("End")
                        .font(.subheadline).bold()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color(.systemGray5), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    manualReroute()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                        Text("Reroute")
                    }
                    .font(.subheadline).bold()
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.accentColor, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isRerouting)
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(radius: 4)
    }

    // MARK: - Advance logic (auto only — no user-facing button)

    private func advance() {
        guard let leg = currentLeg else { return }
        if !leg.isTransit,
           let steps = leg.steps,
           currentStepIndex + 1 < steps.count {
            currentStepIndex += 1
            return
        }
        // Advance to next leg
        currentStepIndex = 0
        currentLegIndex += 1
        offRouteStreak = 0
    }

    /// Auto-advance if the user is close enough to the next maneuver, or if
    /// a transit leg's scheduled end has passed.
    private func tryAutoAdvance() {
        guard let leg = currentLeg else { return }
        if leg.isTransit {
            if now.timeIntervalSince1970 * 1000 > Double(leg.endTime) {
                advance()
            }
            return
        }
        // Walk / bike: advance when close to next maneuver point
        guard let d = distanceToNextManeuver else { return }
        if d < 20 {
            advance()
        }
    }

    // MARK: - Off-route detection

    /// Distance from the user to the nearest point on the active leg's
    /// polyline, in meters. Uses proper point-to-segment distance (not just
    /// vertex-to-vertex) since OTP sometimes thins out straight stretches.
    private func distanceToActiveLeg(from user: CLLocation) -> CLLocationDistance? {
        guard let leg = currentLeg else { return nil }
        let pts = PolylineDecoder.decode(leg.legGeometry.points)
        return Self.distanceToPolyline(user.coordinate, polyline: pts)
    }

    private func tryReroute() {
        guard !isRerouting else { return }
        guard let leg = currentLeg, !leg.isTransit else {
            offRouteStreak = 0
            return
        }
        guard let user = location.lastLocation else { return }
        // Require decent GPS accuracy — a ±100m fix will falsely trigger
        // off-route every time.
        guard user.horizontalAccuracy > 0, user.horizontalAccuracy < 35 else { return }
        // Debounce repeated reroutes
        if let last = lastRerouteAt, Date().timeIntervalSince(last) < minSecondsBetweenReroutes {
            return
        }

        guard let d = distanceToActiveLeg(from: user) else { return }
        if d > offRouteThresholdMeters {
            offRouteStreak += 1
            if offRouteStreak >= offRouteStreakToReroute {
                performReroute(from: user.coordinate)
            }
        } else {
            offRouteStreak = 0
        }
    }

    private func manualReroute() {
        guard !isRerouting, let user = location.lastLocation else { return }
        performReroute(from: user.coordinate)
    }

    private func performReroute(from origin: CLLocationCoordinate2D) {
        isRerouting = true
        lastRerouteAt = Date()
        let dest = finalDestination
        let modeSnap = mode
        let prefSnap = preference
        Task {
            do {
                let its = try await RoutingClient.plan(
                    from: origin,
                    to: dest,
                    mode: modeSnap,
                    when: .leaveNow,
                    preference: prefSnap
                )
                await MainActor.run {
                    if let best = its.first {
                        self.itinerary = best
                        self.currentLegIndex = 0
                        self.currentStepIndex = 0
                        self.rerouteCount += 1
                    }
                    self.offRouteStreak = 0
                    self.isRerouting = false
                }
            } catch {
                await MainActor.run {
                    self.offRouteStreak = 0
                    self.isRerouting = false
                }
            }
        }
    }

    // MARK: - Formatting

    private var remainingTimeString: String {
        let remaining = max(0, Int(Double(itinerary.endTime) / 1000 - now.timeIntervalSince1970))
        let m = remaining / 60
        if m < 60 { return "\(m) min left" }
        return "\(m / 60) h \(m % 60) min left"
    }

    private var arrivalTimeString: String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f.string(from: itinerary.endDate)
    }

    private func boardCountdown(leg: Leg) -> String {
        let secs = Int(Double(leg.startTime) / 1000 - now.timeIntervalSince1970)
        if secs <= 0 { return "Boarding now" }
        if secs < 60 { return "in \(secs) sec" }
        return "in \(secs / 60) min"
    }

    private func formatMeters(_ m: Double) -> String {
        let feet = m * 3.28084
        if feet < 300 { return "\(Int((feet / 10).rounded()) * 10) ft" }
        let miles = m / 1609.34
        return miles < 0.1 ? String(format: "%.2f mi", miles) : String(format: "%.1f mi", miles)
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

    private func transitIcon(_ mode: String) -> String {
        switch mode {
        case "BUS":                    return "bus.fill"
        case "RAIL", "TRAM", "SUBWAY": return "tram.fill"
        case "FERRY":                  return "ferry.fill"
        default:                       return "tram.fill"
        }
    }

    // MARK: - Geometry helpers (point-to-polyline distance)

    /// Min distance from `p` to any segment of `polyline`, in meters.
    /// Uses a local flat-earth projection, which is accurate to within a few
    /// cm for segments of the length OTP produces (well under 1 km).
    static func distanceToPolyline(
        _ p: CLLocationCoordinate2D,
        polyline: [CLLocationCoordinate2D]
    ) -> CLLocationDistance {
        guard !polyline.isEmpty else { return .infinity }
        if polyline.count == 1 {
            return CLLocation(latitude: p.latitude, longitude: p.longitude)
                .distance(from: CLLocation(latitude: polyline[0].latitude, longitude: polyline[0].longitude))
        }
        var minD: CLLocationDistance = .infinity
        for i in 0..<(polyline.count - 1) {
            let d = distanceToSegment(p: p, a: polyline[i], b: polyline[i + 1])
            if d < minD { minD = d }
        }
        return minD
    }

    /// Point-to-segment distance in meters, using a local equirectangular
    /// projection around the segment midpoint.
    static func distanceToSegment(
        p: CLLocationCoordinate2D,
        a: CLLocationCoordinate2D,
        b: CLLocationCoordinate2D
    ) -> CLLocationDistance {
        let metersPerDegLat = 111_320.0
        let refLat = (a.latitude + b.latitude) / 2 * .pi / 180
        let metersPerDegLon = metersPerDegLat * cos(refLat)

        let ax = 0.0, ay = 0.0
        let bx = (b.longitude - a.longitude) * metersPerDegLon
        let by = (b.latitude  - a.latitude)  * metersPerDegLat
        let px = (p.longitude - a.longitude) * metersPerDegLon
        let py = (p.latitude  - a.latitude)  * metersPerDegLat

        let dx = bx - ax
        let dy = by - ay
        let len2 = dx * dx + dy * dy
        if len2 < 1e-6 {
            return hypot(px - ax, py - ay)
        }
        var t = ((px - ax) * dx + (py - ay) * dy) / len2
        t = max(0, min(1, t))
        let cx = ax + t * dx
        let cy = ay + t * dy
        return hypot(px - cx, py - cy)
    }
}

// MARK: - Navigation-specific map

/// MapView that tracks the user, highlights the active leg, and dims the rest.
struct NavigationMapView: UIViewRepresentable {
    let itinerary: Itinerary
    let userLocation: CLLocation?
    let heading: CLHeading?
    let currentLegIndex: Int

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        map.userTrackingMode = .followWithHeading
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        map.removeOverlays(map.overlays)
        for (idx, leg) in itinerary.legs.enumerated() {
            let pts = PolylineDecoder.decode(leg.legGeometry.points)
            guard pts.count >= 2 else { continue }
            let line = LegPolyline(coordinates: pts, count: pts.count)
            line.mode = leg.mode
            line.isActive = (idx == currentLegIndex)
            line.isPast = (idx < currentLegIndex)
            map.addOverlay(line)
        }
        if let loc = userLocation {
            map.setCamera(MKMapCamera(
                lookingAtCenter: loc.coordinate,
                fromDistance: 500,
                pitch: 45,
                heading: heading?.trueHeading ?? loc.course
            ), animated: true)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, MKMapViewDelegate {
        func mapView(_ map: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? LegPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let r = MKPolylineRenderer(polyline: line)
            let base: UIColor
            switch line.mode {
            case "BICYCLE", "BICYCLE_RENT": base = .systemGreen
            case "WALK":                    base = .systemGray
            default:                        base = .systemBlue
            }
            if line.isPast {
                r.strokeColor = base.withAlphaComponent(0.25)
                r.lineWidth = 3
            } else if line.isActive {
                r.strokeColor = base
                r.lineWidth = 7
            } else {
                r.strokeColor = base.withAlphaComponent(0.5)
                r.lineWidth = 5
            }
            if line.mode == "WALK" { r.lineDashPattern = [2, 6] }
            return r
        }
    }
}

/// Re-use the LegPolyline from MapView.swift but add two more flags for
/// active / past state during navigation.
extension LegPolyline {
    private static var activeKey: UInt8 = 0
    private static var pastKey: UInt8 = 0

    var isActive: Bool {
        get { (objc_getAssociatedObject(self, &Self.activeKey) as? Bool) ?? false }
        set { objc_setAssociatedObject(self, &Self.activeKey, newValue, .OBJC_ASSOCIATION_RETAIN) }
    }
    var isPast: Bool {
        get { (objc_getAssociatedObject(self, &Self.pastKey) as? Bool) ?? false }
        set { objc_setAssociatedObject(self, &Self.pastKey, newValue, .OBJC_ASSOCIATION_RETAIN) }
    }
}
