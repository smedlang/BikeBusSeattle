import Foundation
import CoreLocation

// MARK: - Trip mode (what the user picks in the UI)

enum TripMode: String, CaseIterable, Identifiable {
    case bikeTransit = "Bike + Transit"
    case bikeOnly    = "Bike only"
    case transitOnly = "Transit only"

    var id: String { rawValue }

    /// OTP2 GraphQL `transportModes` argument.
    var otpTransportModes: [[String: String]] {
        switch self {
        case .bikeTransit: return [["mode": "BICYCLE"], ["mode": "TRANSIT"]]
        case .bikeOnly:    return [["mode": "BICYCLE"]]
        case .transitOnly: return [["mode": "WALK"], ["mode": "TRANSIT"]]
        }
    }
}

// MARK: - Route preference

/// How the user wants OTP to weight its options. Maps to OTP's
/// `walkReluctance` / `bikeReluctance` parameters. Bike routing always uses
/// the `TRIANGLE` optimizer with a high `slopeFactor` — Seattle has plenty
/// of 10%+ blocks, and we never want to send a rider up one of them to
/// catch a bus if a gentler path exists.
enum RoutePreference: String, CaseIterable, Identifiable {
    case fastest      = "Fastest"
    case lessActive   = "Less biking/walking"

    var id: String { rawValue }

    /// Multiplier applied to the cost of walking. Higher = avoid walks.
    /// OTP's default is 2.0.
    var walkReluctance: Double {
        switch self {
        case .fastest:     return 2.0
        case .lessActive:  return 8.0
        }
    }

    /// Multiplier applied to the cost of biking. Higher = avoid bike legs.
    var bikeReluctance: Double {
        switch self {
        case .fastest:     return 2.0
        case .lessActive:  return 8.0
        }
    }

    /// OTP2's bike optimizer. We always send `TRIANGLE` so we can supply
    /// explicit safety / slope / time weights via `bikeTriangle`.
    var bikeOptimize: String { "TRIANGLE" }

    /// Triangle weights (must sum to 1.0) that drive OTP's bike cost model.
    /// Slope is intentionally the heaviest component — avoiding a steep
    /// climb is almost always worth a few extra blocks of flatter riding,
    /// especially when the rider is heading *to* transit with gear.
    /// Safety stays meaningful so we still prefer protected lanes when the
    /// terrain is similar. Time is kept low since raw minute savings over
    /// a hill are rarely worth the hill.
    var bikeTriangle: [String: Double] {
        switch self {
        case .fastest:
            return ["safetyFactor": 0.3,  "slopeFactor": 0.5,  "timeFactor": 0.2]
        case .lessActive:
            // "Less active" riders care even more about avoiding climbs.
            return ["safetyFactor": 0.25, "slopeFactor": 0.65, "timeFactor": 0.1]
        }
    }
}

// MARK: - Bike-only preference

/// How OTP should weight a bike-only trip. Independent of `RoutePreference`,
/// which governs walk / bike / transit tradeoffs for multimodal trips — for
/// a pure-bike route the only meaningful knob is the slope ↔ time balance
/// inside the OTP triangle. Splitting this out from `RoutePreference` lets
/// the user pick "Less biking/walking" for transit trips without that
/// implicitly making bike-only routes flatter (and longer) too.
enum BikePreference: String, CaseIterable, Identifiable {
    case faster      = "Faster"
    case lessEffort  = "Less effort"
    case safer       = "Safer"

    var id: String { rawValue }

    /// Always TRIANGLE so we control the safety / slope / time weights.
    var bikeOptimize: String { "TRIANGLE" }

    /// Triangle weights (must sum to 1.0). The three flavors are deliberately
    /// pulled toward different corners of the triangle so OTP's bike router
    /// actually returns distinct paths when alternatives exist:
    ///
    /// - `.faster`     — time wins. Short, direct routes even if they're a
    ///                    little hilly or use a busier street.
    /// - `.lessEffort` — slope wins. Flattest plausible path even if it's
    ///                    longer; happily takes a detour to skip a hill.
    /// - `.safer`      — safety wins. Prefers protected lanes / quiet
    ///                    streets, willing to add distance to find them.
    ///
    /// Three queries with these weights, fired in parallel and merged with
    /// metric-level dedup, surface 1–3 distinct corridor choices in most of
    /// Seattle. Flat / single-corridor trips collapse back to one option.
    var bikeTriangle: [String: Double] {
        switch self {
        case .faster:
            return ["safetyFactor": 0.3, "slopeFactor": 0.2, "timeFactor": 0.5]
        case .lessEffort:
            return ["safetyFactor": 0.2, "slopeFactor": 0.7, "timeFactor": 0.1]
        case .safer:
            return ["safetyFactor": 0.6, "slopeFactor": 0.3, "timeFactor": 0.1]
        }
    }

    /// Bike-only trips still pick up brief walk-the-bike segments at the
    /// start/end. We hold both reluctances at OTP defaults so they don't
    /// dominate the cost — the triangle is what does the real work here.
    var walkReluctance: Double { 2.0 }
    var bikeReluctance: Double { 2.0 }
}

// MARK: - When the user wants to travel

/// How the user wants us to interpret the selected `Date`.
/// - `leaveNow`: ignore the date, use "now" on every query
/// - `leaveAt`:  plan a trip that *departs* at the given time
/// - `arriveBy`: plan a trip that *arrives* by the given time
enum TimeTarget: Hashable {
    case leaveNow
    case leaveAt(Date)
    case arriveBy(Date)

    /// What OTP's `arriveBy` argument should be.
    var arriveBy: Bool {
        if case .arriveBy = self { return true }
        return false
    }

    /// The reference date to send to OTP. `.leaveNow` resolves to "now".
    var date: Date {
        switch self {
        case .leaveNow:         return Date()
        case .leaveAt(let d):   return d
        case .arriveBy(let d):  return d
        }
    }

    /// Short chip label.
    var chipLabel: String {
        switch self {
        case .leaveNow:        return "Leave now"
        case .leaveAt(let d):  return "Depart " + Self.timeFmt.string(from: d)
        case .arriveBy(let d): return "Arrive by " + Self.timeFmt.string(from: d)
        }
    }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f
    }()
}

// MARK: - Response types (mirror OTP2's plan() GraphQL schema)

struct PlanResponse: Decodable {
    let data: PlanData?
    struct PlanData: Decodable { let plan: Plan }
    struct Plan: Decodable { let itineraries: [Itinerary] }
}

struct Itinerary: Decodable, Identifiable {
    // OTP doesn't return an id; we synthesise one. Flavor is folded into the
    // id so a faster + less-effort pair with otherwise-identical timestamps
    // and leg counts (rare but possible) don't collapse into one row.
    var id: String {
        let flavor = bikeFlavor.map { "-\($0.rawValue)" } ?? ""
        return "\(startTime)-\(endTime)-\(legs.count)\(flavor)"
    }
    let duration: Int          // seconds
    let walkDistance: Double   // meters
    let startTime: Int64       // epoch millis
    let endTime: Int64
    let legs: [Leg]

    /// Set client-side by `RoutingClient.plan` for bike-only queries to mark
    /// which `BikePreference` this itinerary was computed under. Nil for
    /// multimodal itineraries (and any bike-only itinerary from a call site
    /// that doesn't tag — e.g. tests). Used by the UI to badge the "less
    /// effort" alternative when it survives the climb-reduction filter.
    var bikeFlavor: BikePreference? = nil

    /// Custom keys so the auto-synthesized Decodable init only decodes what
    /// OTP returns; `bikeFlavor` keeps its default of nil and is set by
    /// the planner after decode.
    private enum CodingKeys: String, CodingKey {
        case duration, walkDistance, startTime, endTime, legs
    }
}

struct Leg: Decodable, Identifiable {
    var id: String { "\(startTime)-\(mode)" }
    let mode: String           // "BICYCLE", "BUS", "RAIL", "WALK", ...
    let startTime: Int64
    let endTime: Int64
    let distance: Double
    let realTime: Bool?
    let realtimeState: String?   // SCHEDULED, UPDATED, CANCELED, ADDED, MODIFIED
    let arrivalDelay: Int?       // seconds (positive = late, negative = early)
    let departureDelay: Int?     // seconds
    let from: Place
    let to: Place
    let legGeometry: Geometry
    let route: RouteInfo?
    let headsign: String?
    let steps: [WalkStep]?
}

/// Real-time status of a transit leg, rolled up into a single tag we can render.
enum RealTimeStatus {
    case unknown          // no RT at all (walk/bike, or feed unavailable)
    case scheduled        // RT feed active but no update for this trip
    case onTime           // live + within ±60s of schedule
    case late(Int)        // live, running late by N minutes
    case early(Int)       // live, running early by N minutes
    case canceled
}

/// Turn-by-turn step within a walk or bike leg.
struct WalkStep: Decodable {
    let distance: Double            // meters
    let relativeDirection: String?  // LEFT, RIGHT, CONTINUE, HARD_LEFT, ...
    let absoluteDirection: String?  // NORTH, EAST, ...
    let streetName: String?
    let lat: Double
    let lon: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    /// Human-readable instruction, e.g. "Turn right onto Pine St".
    var instruction: String {
        let verb: String
        switch relativeDirection ?? "CONTINUE" {
        case "LEFT":        verb = "Turn left"
        case "RIGHT":       verb = "Turn right"
        case "HARD_LEFT":   verb = "Sharp left"
        case "HARD_RIGHT":  verb = "Sharp right"
        case "SLIGHTLY_LEFT":  verb = "Bear left"
        case "SLIGHTLY_RIGHT": verb = "Bear right"
        case "UTURN_LEFT", "UTURN_RIGHT": verb = "Make a U-turn"
        case "DEPART":      verb = "Head out"
        case "CONTINUE":    verb = "Continue"
        case "CIRCLE_CLOCKWISE", "CIRCLE_COUNTERCLOCKWISE": verb = "Take the roundabout"
        case "ELEVATOR":    verb = "Take the elevator"
        default:            verb = "Continue"
        }
        if let street = streetName, !street.isEmpty, street != "road" {
            return verb == "Continue" ? "Continue on \(street)" : "\(verb) onto \(street)"
        }
        return verb
    }

    /// SF Symbol name to represent the turn.
    var icon: String {
        switch relativeDirection ?? "CONTINUE" {
        case "LEFT":        return "arrow.turn.up.left"
        case "RIGHT":       return "arrow.turn.up.right"
        case "HARD_LEFT":   return "arrow.uturn.left"
        case "HARD_RIGHT":  return "arrow.uturn.right"
        case "SLIGHTLY_LEFT":  return "arrow.up.left"
        case "SLIGHTLY_RIGHT": return "arrow.up.right"
        case "UTURN_LEFT", "UTURN_RIGHT": return "arrow.uturn.up"
        case "CIRCLE_CLOCKWISE", "CIRCLE_COUNTERCLOCKWISE": return "arrow.triangle.2.circlepath"
        case "ELEVATOR":    return "arrow.up.and.down"
        default:            return "arrow.up"
        }
    }
}

struct Place: Decodable {
    let name: String
    let lat: Double
    let lon: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }
}

struct Geometry: Decodable {
    /// Encoded polyline, Google format, precision 5.
    let points: String
}

struct RouteInfo: Decodable {
    let shortName: String?
    let longName: String?
}

// MARK: - Convenience

extension Itinerary {
    var durationMinutes: Int { duration / 60 }

    /// "24 min" if under an hour, "1 h 12 min" otherwise.
    var formattedDuration: String {
        let total = durationMinutes
        if total < 60 { return "\(total) min" }
        let h = total / 60
        let m = total % 60
        return m == 0 ? "\(h) h" : "\(h) h \(m) min"
    }

    var summary: String {
        let transitCount = legs.filter { $0.isTransit }.count
        var parts: [String] = []
        if bikeMinutes > 0 { parts.append("\(bikeMinutes) min bike") }
        if transitCount > 0 { parts.append("\(transitCount) transit") }
        return parts.joined(separator: " • ")
    }

    /// Total time spent biking across all legs (in whole minutes).
    var bikeMinutes: Int {
        legs.filter { $0.mode == "BICYCLE" || $0.mode == "BICYCLE_RENT" }
            .reduce(0) { $0 + Int(($1.endTime - $1.startTime) / 60_000) }
    }

    /// Total biking distance across all legs, in miles.
    var bikeMiles: Double {
        legs.filter { $0.mode == "BICYCLE" || $0.mode == "BICYCLE_RENT" }
            .reduce(0) { $0 + $1.distance } / 1609.34
    }

    var startDate: Date { Date(timeIntervalSince1970: TimeInterval(startTime) / 1000) }
    var endDate:   Date { Date(timeIntervalSince1970: TimeInterval(endTime)   / 1000) }

    /// "3:45 PM → 4:30 PM"
    var timeRange: String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return "\(f.string(from: startDate)) → \(f.string(from: endDate))"
    }
}

extension Leg {
    var isTransit: Bool {
        !["WALK", "BICYCLE", "BICYCLE_RENT"].contains(mode)
    }

    var displayName: String {
        if let r = route?.shortName ?? route?.longName, !r.isEmpty {
            return headsign.map { "\(r) → \($0)" } ?? r
        }
        return mode.capitalized
    }

    var startDate: Date { Date(timeIntervalSince1970: TimeInterval(startTime) / 1000) }
    var endDate:   Date { Date(timeIntervalSince1970: TimeInterval(endTime)   / 1000) }

    /// "4:54 PM" — hour+minute only.
    var startTimeString: String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f.string(from: startDate)
    }

    /// Boarding line for a transit leg, e.g.
    /// "4:54 PM from Denny Way & Queen Anne Ave N".
    /// Returns nil for walk/bike legs.
    var boardingLine: String? {
        guard isTransit else { return nil }
        return "\(startTimeString) from \(from.name)"
    }

    /// Secondary line for a walk/bike leg, formatted to match the transit
    /// boarding line: "4:22 PM · 8 min · 1.3 mi". Returns nil for transit.
    var activityLine: String? {
        guard !isTransit else { return nil }
        var parts: [String] = [startTimeString, "\(durationMinutes) min"]
        if let d = distanceString { parts.append(d) }
        return parts.joined(separator: " · ")
    }

    /// "h:mm a" formatted arrival time for this leg.
    var endTimeString: String {
        let f = DateFormatter()
        f.dateFormat = "h:mm a"
        return f.string(from: endDate)
    }

    /// Integer-minute duration of this leg.
    var durationMinutes: Int {
        max(1, Int((endTime - startTime) / 60_000))
    }

    /// Short distance string, e.g. "0.3 mi" or "1.2 mi". Hidden for < 50 m.
    var distanceString: String? {
        let miles = distance / 1609.34
        if miles < 0.03 { return nil }
        return miles < 0.1
            ? String(format: "%.2f mi", miles)
            : String(format: "%.1f mi", miles)
    }

    /// Rolled-up realtime status for this leg.
    var realtimeStatus: RealTimeStatus {
        guard isTransit else { return .unknown }
        if realtimeState == "CANCELED" { return .canceled }

        // Prefer the larger-magnitude of arrival vs departure delay so the
        // user sees whichever is more impactful.
        let candidates: [Int] = [arrivalDelay, departureDelay].compactMap { $0 }
        let delaySec: Int? = candidates.max(by: { abs($0) < abs($1) })

        guard realTime == true || realtimeState == "UPDATED" else {
            return .scheduled
        }
        let secs = delaySec ?? 0
        if abs(secs) < 60 { return .onTime }
        let mins = Int((Double(abs(secs)) / 60.0).rounded())
        return secs > 0 ? .late(mins) : .early(mins)
    }
}
