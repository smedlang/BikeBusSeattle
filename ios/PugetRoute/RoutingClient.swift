import Foundation
import CoreLocation

/// Thin GraphQL client for OpenTripPlanner 2.
enum RoutingClient {

    // OTP backend. The current public endpoint is fronted by Cloudflare
    // Tunnel: cloudflared runs on the Mac that hosts OTP, terminates TLS at
    // Cloudflare's edge, and proxies through to the local OTP container at
    // localhost:8080. The hostname is stable across tunnel/Mac restarts, so
    // this URL doesn't need to change when the dev machine reboots.
    //
    // For local dev without the tunnel:
    //   Simulator + OTP on same Mac: http://localhost:8080
    //   Real device on same Wi-Fi:   http://192.168.x.x:8080  (needs ATS exception)
    static let baseURL = URL(string: "https://seattlebikebus-otp.com")!

    static var graphQLEndpoint: URL {
        baseURL.appendingPathComponent("otp/routers/default/index/graphql")
    }

    enum RoutingError: Error, LocalizedError {
        case http(Int)
        case empty
        case decode(Error)

        var errorDescription: String? {
            switch self {
            case .http(let c): return "Backend returned HTTP \(c)"
            case .empty:       return "No routes found"
            case .decode(let e): return "Couldn't parse response: \(e.localizedDescription)"
            }
        }
    }

    static func plan(
        from: CLLocationCoordinate2D,
        to: CLLocationCoordinate2D,
        mode: TripMode,
        when: TimeTarget = .leaveNow,
        preference: RoutePreference = .fastest,
        bikePreference: BikePreference = .faster
    ) async throws -> [Itinerary] {

        // Consult the in-memory cache before hitting the network. Same trip
        // re-planned within the same minute (e.g., user nudges the time
        // picker and reverts, or toggles preferences and reverts) returns
        // instantly. See ItineraryCache for key shape and TTL.
        let cacheKey = ItineraryCache.Key(
            from: from, to: to, mode: mode, when: when,
            preference: preference, bikePreference: bikePreference
        )
        if let cached = await ItineraryCache.shared.get(cacheKey) {
            return cached
        }

        // Pick the routing knobs based on which mode this is. Bike-only is
        // governed entirely by `bikePreference` — its triangle controls the
        // slope ↔ time tradeoff, and the multimodal walk/bike reluctances
        // aren't meaningful when there's no transit on the table. Multimodal
        // modes use the user-facing `preference` as before.
        let walkRel: Double
        let bikeRel: Double
        let optimize: String
        let triangle: [String: Double]
        switch mode {
        case .bikeOnly:
            walkRel  = bikePreference.walkReluctance
            bikeRel  = bikePreference.bikeReluctance
            optimize = bikePreference.bikeOptimize
            triangle = bikePreference.bikeTriangle
        case .bikeTransit, .transitOnly:
            walkRel  = preference.walkReluctance
            bikeRel  = preference.bikeReluctance
            optimize = preference.bikeOptimize
            triangle = preference.bikeTriangle
        }

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = TimeZone(identifier: "America/Los_Angeles")
        let tf = DateFormatter()
        tf.dateFormat = "HH:mm"
        tf.timeZone = df.timeZone

        let referenceDate = when.date

        let query = """
        query Plan(
          $fromLat: Float!, $fromLon: Float!,
          $toLat: Float!,   $toLon: Float!,
          $modes: [TransportMode!]!,
          $date: String!, $time: String!,
          $arriveBy: Boolean!,
          $walkReluctance: Float!,
          $bikeReluctance: Float!,
          $bikeOptimize: OptimizeType!,
          $triangle: InputTriangle
        ) {
          plan(
            from: { lat: $fromLat, lon: $fromLon }
            to:   { lat: $toLat,   lon: $toLon }
            transportModes: $modes
            date: $date
            time: $time
            arriveBy: $arriveBy
            walkReluctance: $walkReluctance
            bikeReluctance: $bikeReluctance
            optimize: $bikeOptimize
            triangle: $triangle
            numItineraries: 6
          ) {
            itineraries {
              duration
              walkDistance
              startTime
              endTime
              legs {
                mode
                startTime
                endTime
                distance
                realTime
                realtimeState
                arrivalDelay
                departureDelay
                from { name lat lon }
                to   { name lat lon }
                legGeometry { points }
                route { shortName longName }
                headsign
                steps {
                  distance
                  relativeDirection
                  absoluteDirection
                  streetName
                  lat
                  lon
                }
              }
            }
          }
        }
        """

        let body: [String: Any] = [
            "query": query,
            "variables": [
                "fromLat":  from.latitude, "fromLon": from.longitude,
                "toLat":    to.latitude,   "toLon":   to.longitude,
                "modes":    mode.otpTransportModes,
                "date":     df.string(from: referenceDate),
                "time":     tf.string(from: referenceDate),
                "arriveBy": when.arriveBy,
                "walkReluctance": walkRel,
                "bikeReluctance": bikeRel,
                "bikeOptimize":   optimize,
                // Triangle weights must sum to 1.0. Slope is weighted heavily
                // so OTP avoids steep blocks when a flatter alternative exists —
                // especially important for bike-to-transit legs where a hill is
                // rarely worth catching one bus earlier.
                "triangle":       triangle,
            ]
        ]

        var req = URLRequest(url: graphQLEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)

        if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw RoutingError.http(http.statusCode)
        }

        do {
            let decoded = try JSONDecoder().decode(PlanResponse.self, from: data)
            var its = decoded.data?.plan.itineraries ?? []
            if its.isEmpty { throw RoutingError.empty }
            // Tag bike-only results with the flavor of the query that produced
            // them. The UI uses this to badge "less effort" alternatives that
            // survive the climb-reduction filter in `planTrip()`.
            if mode == .bikeOnly {
                its = its.map {
                    var copy = $0
                    copy.bikeFlavor = bikePreference
                    return copy
                }
            }
            // Cache successful, non-empty responses only. We deliberately
            // don't cache failures or empty results — we'd rather retry on
            // the next call than memoize a transient backend hiccup.
            await ItineraryCache.shared.set(cacheKey, its)
            return its
        } catch let e as RoutingError {
            throw e
        } catch {
            throw RoutingError.decode(error)
        }
    }
}
