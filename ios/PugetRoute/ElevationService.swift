import Foundation
import CoreLocation

/// Terrain / hill info for a single leg. Computed from elevation samples
/// taken along the leg's polyline.
struct ElevationProfile: Equatable {
    /// Smoothed elevation at each sample point, in meters, in order along the
    /// polyline. Already passed through a 3-point moving average so the
    /// sparkline renders cleanly.
    let samples: [Double]
    /// Sum of all positive elevation deltas (post-smoothing, post-threshold)
    /// between consecutive samples.
    let climbMeters: Double
    /// Sum of all *negative* deltas (returned as a positive number).
    let descentMeters: Double
    /// Max absolute grade observed over a rolling ~80m window along the
    /// route. Using a window instead of point-to-point keeps a single SRTM
    /// quantization step from blowing the grade up to 10%+.
    let maxGradePercent: Double

    var climbFeet:   Int { Int((climbMeters   * 3.28084).rounded()) }
    var descentFeet: Int { Int((descentMeters * 3.28084).rounded()) }

    /// Compact one-line summary: "↗ 240 ft · ↘ 180 ft · max 8% grade".
    var summaryLine: String {
        String(format: "↗ %d ft · ↘ %d ft · max %.0f%% grade",
               climbFeet, descentFeet, maxGradePercent)
    }

    /// Even shorter chip label for cards: "↗ 240 ft".
    var chipLabel: String {
        "↗ \(climbFeet) ft"
    }

    /// Rough qualitative tag. Useful for color-coding or sorting by difficulty.
    enum Difficulty { case flat, rolling, hilly, steep }
    var difficulty: Difficulty {
        if maxGradePercent >= 10 || climbFeet >= 600 { return .steep }
        if maxGradePercent >= 6  || climbFeet >= 300 { return .hilly }
        if maxGradePercent >= 3  || climbFeet >= 100 { return .rolling }
        return .flat
    }
}

/// Fetches elevation data from Open-Meteo's free elevation API (no auth,
/// backed by the Copernicus 30m DEM).
///
/// The pipeline is: arc-length resample → fetch → smooth → compute climb /
/// descent / grade. Each stage addresses a specific source of error:
///
/// - Arc-length resampling produces uniformly-spaced ground samples; OTP's
///   encoded polylines cluster points at turns, so naive index sampling
///   would oversample intersections and undersample long straights.
/// - A 3-point moving average kills the ±1-2 m quantization noise that
///   would otherwise accumulate into tens of feet of fake climb on flat
///   rides.
/// - A minimum-delta threshold on climb/descent (1.0 m) further suppresses
///   sub-meter jiggle that survives smoothing.
/// - Grade is computed over a rolling ~80 m window rather than between
///   adjacent samples, so a single noisy sample can't spike the max.
enum ElevationService {

    /// Max number of sample points per API call. Open-Meteo caps at 100.
    private static let maxSamples = 60

    /// Target ground spacing between samples. ~50 m is roughly twice the
    /// DEM cell size, which is the sweet spot between resolution and
    /// noise — any tighter and we just oversample a single grid cell.
    private static let targetSpacingMeters: Double = 50

    /// Climb/descent deltas smaller than this (in meters) are treated as
    /// DEM noise and discarded.
    private static let climbNoiseFloorMeters: Double = 1.0

    /// Rolling-window length used for max-grade estimation.
    private static let gradeWindowMeters: Double = 80

    /// Flip this on in a Debug build to dump intermediate elevation data to
    /// the console for field verification.
    private static let debugLogging: Bool = false

    /// Re-rank a list of itineraries by a cost that combines trip duration
    /// with the total climb across all bike legs. Use this at planning time
    /// as a safety net: even if the OTP graph was built without elevation
    /// data (so `optimize: TRIANGLE` + `slopeFactor` is a no-op server-side),
    /// the app still prefers flatter options — including ones that route to
    /// a stop a few blocks further away but downhill from the steep one.
    ///
    /// Cost model: effective seconds = duration + max(0, climbM - 20) * 15.
    /// The 20 m dead zone keeps trivial climbs (~65 ft) from shuffling the
    /// order; beyond that, each extra meter of climb is worth ~15 s of flat
    /// time, roughly matching OTP's internal slope cost.
    static func reRankByClimb(_ its: [Itinerary]) async -> [Itinerary] {
        guard its.count > 1 else { return its }

        // Fire elevation fetches concurrently for every bike leg. The
        // profile() call is cached by encoded polyline, so this is a no-op
        // the second time a user hits plan for the same from/to pair.
        var climbByItinerary: [String: Double] = [:]
        await withTaskGroup(of: (String, Double).self) { group in
            for it in its {
                group.addTask {
                    var climb: Double = 0
                    for leg in it.legs where Self.isBike(leg.mode) {
                        if let p = try? await profile(forEncoded: leg.legGeometry.points) {
                            climb += p.climbMeters
                        }
                    }
                    return (it.id, climb)
                }
            }
            for await (id, climb) in group {
                climbByItinerary[id] = climb
            }
        }

        return its.sorted { a, b in
            let ca = climbByItinerary[a.id] ?? 0
            let cb = climbByItinerary[b.id] ?? 0
            let pa = Double(a.duration) + max(0, ca - 20) * 15
            let pb = Double(b.duration) + max(0, cb - 20) * 15
            return pa < pb
        }
    }

    private static func isBike(_ mode: String) -> Bool {
        mode == "BICYCLE" || mode == "BICYCLE_RENT"
    }

    /// Fetch a profile keyed by the encoded polyline string. Cached in memory
    /// so re-opening the same detail view doesn't re-hit the network.
    static func profile(forEncoded polyline: String) async throws -> ElevationProfile {
        if let cached = await ElevationCache.shared.get(polyline) {
            return cached
        }
        let coords = PolylineDecoder.decode(polyline)
        let profile = try await compute(for: coords)
        await ElevationCache.shared.set(polyline, profile)
        return profile
    }

    /// Fetch + compute without caching. Exposed for tests / ad-hoc use.
    static func compute(for coords: [CLLocationCoordinate2D]) async throws -> ElevationProfile {
        // Resample the polyline so samples are uniformly spaced in *meters*,
        // not in polyline-index. This is the single biggest accuracy win —
        // OTP polylines densify at turns and stretch at straights, so
        // index-based sampling produces clustered hills where there aren't
        // any and flat regions where there are.
        let sampled = resampleByArcLength(coords, spacingMeters: targetSpacingMeters, maxSamples: maxSamples)
        guard sampled.count >= 2 else {
            return ElevationProfile(samples: [], climbMeters: 0, descentMeters: 0, maxGradePercent: 0)
        }

        let raw = try await fetchElevations(sampled)
        guard raw.count == sampled.count else {
            return ElevationProfile(samples: raw, climbMeters: 0, descentMeters: 0, maxGradePercent: 0)
        }

        // 3-point centered moving average — one pass is enough to knock down
        // the ±1-2m SRTM quantization jitter without flattening real hills.
        let elev = smooth(raw)

        // Cumulative climb / descent with a noise floor. Without the floor,
        // flat rides accumulate tens of feet of fake climb from DEM jitter.
        var climb: Double = 0
        var descent: Double = 0
        for i in 1..<elev.count {
            let dE = elev[i] - elev[i - 1]
            if abs(dE) < climbNoiseFloorMeters { continue }
            if dE > 0 { climb += dE } else { descent -= dE }
        }

        // Max grade over a rolling ~80m window. For each starting sample we
        // extend forward until the cumulative horizontal distance crosses
        // the window length, then compute |Δelevation / Δdistance|. This
        // smooths out single-sample spikes while still catching real short
        // climbs (Seattle blocks tend to be 80–100m, so one block's worth
        // of hill still shows up clearly).
        let distances = segmentDistances(sampled)
        var maxGrade: Double = 0
        for i in 0..<elev.count - 1 {
            var acc = 0.0
            var j = i
            while j < elev.count - 1, acc < gradeWindowMeters {
                acc += distances[j]
                j += 1
            }
            if acc < gradeWindowMeters * 0.5 { continue }  // too close to end
            let dE = elev[j] - elev[i]
            let grade = abs(dE) / acc * 100
            if grade > maxGrade { maxGrade = grade }
        }

        if debugLogging {
            let total = distances.reduce(0, +)
            print("""
                [Elevation] samples=\(elev.count) length=\(Int(total))m \
                climb=\(Int(climb))m descent=\(Int(descent))m maxGrade=\(String(format: "%.1f", maxGrade))%
                raw: \(raw.map { Int($0) })
                smoothed: \(elev.map { Int($0) })
                """)
        }

        return ElevationProfile(
            samples: elev,
            climbMeters: climb,
            descentMeters: descent,
            maxGradePercent: maxGrade
        )
    }

    // MARK: - Resampling

    /// Resample a polyline so the returned points are uniformly spaced along
    /// the route at approximately `spacingMeters` apart. Always preserves
    /// the first and last points. Caps output length at `maxSamples`.
    private static func resampleByArcLength(
        _ coords: [CLLocationCoordinate2D],
        spacingMeters: Double,
        maxSamples: Int
    ) -> [CLLocationCoordinate2D] {
        guard coords.count >= 2 else { return coords }

        let segs = segmentDistances(coords)
        let total = segs.reduce(0, +)
        guard total > 0 else { return [coords[0]] }

        // Prefix sums of segment lengths. `prefix[i]` = cumulative distance
        // from coords[0] to coords[i]. Size is coords.count.
        var prefix: [Double] = [0]
        prefix.reserveCapacity(coords.count)
        for s in segs { prefix.append(prefix.last! + s) }

        // Target sample count: one per `spacingMeters`, bounded by maxSamples.
        let target = max(2, min(maxSamples, Int((total / spacingMeters).rounded(.up)) + 1))
        let step = total / Double(target - 1)

        var out: [CLLocationCoordinate2D] = [coords[0]]
        out.reserveCapacity(target)

        // For each interior sample i (1..<target-1), find the segment it
        // falls on via the prefix table and linearly interpolate.
        var segIdx = 0
        for i in 1..<(target - 1) {
            let targetDist = Double(i) * step
            while segIdx < segs.count - 1, prefix[segIdx + 1] < targetDist {
                segIdx += 1
            }
            let segLen = segs[segIdx]
            let t = segLen > 0 ? (targetDist - prefix[segIdx]) / segLen : 0
            let a = coords[segIdx]
            let b = coords[segIdx + 1]
            out.append(CLLocationCoordinate2D(
                latitude:  a.latitude  + (b.latitude  - a.latitude)  * t,
                longitude: a.longitude + (b.longitude - a.longitude) * t
            ))
        }

        out.append(coords[coords.count - 1])
        return out
    }

    /// Distance (meters) of each segment between adjacent coords. Length is
    /// `coords.count - 1`.
    private static func segmentDistances(_ coords: [CLLocationCoordinate2D]) -> [Double] {
        guard coords.count >= 2 else { return [] }
        var out: [Double] = []
        out.reserveCapacity(coords.count - 1)
        for i in 1..<coords.count {
            let a = CLLocation(latitude: coords[i - 1].latitude, longitude: coords[i - 1].longitude)
            let b = CLLocation(latitude: coords[i].latitude,     longitude: coords[i].longitude)
            out.append(a.distance(from: b))
        }
        return out
    }

    // MARK: - Smoothing

    /// 3-point centered moving average. Endpoints use the 2-point average
    /// of themselves and their single neighbor, so array length is preserved.
    private static func smooth(_ xs: [Double]) -> [Double] {
        guard xs.count >= 3 else { return xs }
        var out = Array(repeating: 0.0, count: xs.count)
        out[0] = (xs[0] + xs[1]) / 2
        out[xs.count - 1] = (xs[xs.count - 1] + xs[xs.count - 2]) / 2
        for i in 1..<xs.count - 1 {
            out[i] = (xs[i - 1] + xs[i] + xs[i + 1]) / 3
        }
        return out
    }

    // MARK: - Network

    private static func fetchElevations(_ coords: [CLLocationCoordinate2D]) async throws -> [Double] {
        let lats = coords.map { String(format: "%.5f", $0.latitude)  }.joined(separator: ",")
        let lons = coords.map { String(format: "%.5f", $0.longitude) }.joined(separator: ",")
        var comps = URLComponents(string: "https://api.open-meteo.com/v1/elevation")!
        comps.queryItems = [
            URLQueryItem(name: "latitude",  value: lats),
            URLQueryItem(name: "longitude", value: lons),
        ]
        guard let url = comps.url else { return [] }

        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        let (data, resp) = try await URLSession.shared.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        struct Resp: Decodable { let elevation: [Double] }
        let decoded = try JSONDecoder().decode(Resp.self, from: data)
        return decoded.elevation
    }
}

/// Actor-backed in-memory cache so concurrent fetches for the same polyline
/// don't each hit the network. Key is the encoded polyline string — it's
/// stable for a given leg, so cache hits line up with what the UI asks for.
actor ElevationCache {
    static let shared = ElevationCache()
    private var cache: [String: ElevationProfile] = [:]

    func get(_ key: String) -> ElevationProfile? { cache[key] }
    func set(_ key: String, _ value: ElevationProfile) { cache[key] = value }
}
