# PugetRoute — Architecture & Implementation

This document explains how PugetRoute is designed and how it works end to end. It is meant for a new contributor who has read the README and now wants to understand the system well enough to make changes confidently. Read this top to bottom once; after that, each section is self-contained.

## 1. What the app is

PugetRoute is a multimodal trip planner for the Puget Sound region. The user enters a destination, picks a mode preference (Bike + Transit, Bike only, Transit only), and gets back a small set of ranked itineraries that can mix walking, personal-bike legs, bikeshare legs, buses, light rail, streetcar, and commuter rail in a single trip.

The product hypothesis is that bike + transit is a meaningfully different routing problem from "bike directions" or "transit directions" stitched together client-side: the optimal trip often involves biking to a non-obvious stop, taking transit a few stops, and biking again on the other end. Solving that as one problem requires a router that understands all the modes simultaneously. We use OpenTripPlanner 2 for exactly this reason.

## 2. System overview

There are two halves: a self-hosted **OpenTripPlanner 2 backend** that owns the routing graph and answers trip queries, and a **SwiftUI iOS client** that handles search, planning UI, map rendering, and elevation-aware re-ranking.

```
                        +----------------------------+
                        |  iOS app (PugetRoute)      |
                        |  - SwiftUI views           |
                        |  - MKMapView (UIKit bridge)|
                        |  - CoreLocation            |
                        |  - URLSession + GraphQL    |
                        +-------------+--------------+
                                      |
                          GraphQL POST /otp/routers/default/index/graphql
                                      |
                                      v
                        +----------------------------+
                        |  OpenTripPlanner 2 (Docker)|
                        |  - 4 GB JVM, port 8080     |
                        |  - In-memory routing graph |
                        |  - GTFS-RT updaters        |
                        |  - GBFS bikeshare updater  |
                        +-------------+--------------+
                                      |
        +-----------------+-----------+----+-------------------+
        |                 |                |                   |
        v                 v                v                   v
   GTFS bundle       OSM PBF (WA)    Elevation (DEM)     Real-time feeds
   (Sound Transit    (waterways,     (GeoTIFF for        (KCM S3 GTFS-RT,
    consolidated)     trails, hills)  hill costs)         Lime GBFS)
```

The iOS app does **not** talk to GTFS, OSM, or GBFS directly. Everything goes through OTP, which is the single source of truth for "what trips are possible right now."

## 3. Backend (`otp-setup/`)

### 3.1 Runtime

OTP 2 runs as a single Docker container via Docker Compose. The image is `opentripplanner/opentripplanner:latest`, the heap is pinned to 4 GB (`JAVA_TOOL_OPTIONS=-Xmx4g`), and port 8080 is exposed to the host. The compose file mounts `./data` into `/var/opentripplanner` so the container sees the GTFS zip, OSM PBF, elevation GeoTIFF, and the cached graph as if they were local.

The container has two modes. A cold start runs `docker compose run --rm otp --build --save`, which reads the raw inputs from `./data`, builds the in-memory routing graph, and serializes it to `graph.obj` (3–8 minutes depending on whether the elevation cache is warm). A warm start is just `docker compose up -d`, which loads the pre-built `graph.obj` in roughly 30 seconds and starts serving. We always rebuild after fetching new GTFS so the graph reflects current schedules.

### 3.2 Data inputs

Three static inputs feed the graph build:

The **OSM extract** is a Washington-state PBF file. OTP uses it for the street and trail network (the substrate for every walking and biking leg) and to attach transit stops to the right walkable edge.

The **transit data** is the Sound Transit consolidated GTFS bundle (`soundtransit.zip`). This single feed contains King County Metro, Community Transit, Pierce Transit, Sound Transit (Link, Sounder, ST Express), Seattle Streetcar, and Swift BRT. Using one feed instead of stitching together half a dozen agency feeds is a deliberate choice: it eliminates a class of mismatched stop-ID and transfer-table bugs.

The **elevation data** is a Seattle-area DEM as a GeoTIFF. OTP samples it during graph build to compute slope penalties for bike edges, which is what makes the bike router prefer the Westlake bike path over going up Queen Anne. Resampling is expensive, so the result is cached in `./cache/cached_elevations.obj` and reused on subsequent builds. `fetchElevationUS` is set to `false` in `build-config.json` because we provide our own DEM; we don't want OTP downloading USGS tiles at build time.

`fetch-data.sh` downloads all three (~500 MB total) into `./data/`. It is also the script you point a weekly cron at to keep transit data fresh; the included template runs every Monday at 4am and restarts OTP after rebuilding.

### 3.3 Build config

`build-config.json` is short and intentional. The notable fields:

```json
{
  "osmDefaults":   { "timeZone": "America/Los_Angeles" },
  "transitFeeds":  [{ "type": "gtfs", "feedId": "puget", "source": "soundtransit.zip" }],
  "osm":           [{ "source": "washington.osm.pbf" }],
  "dem":           [{ "source": "seattle_elevation.tif" }],
  "fetchElevationUS": false,
  "includeEllipsoidToGeoidDifference": false
}
```

The `feedId: "puget"` is significant — it must match the `feedId` referenced by the GTFS-Realtime updaters in `router-config.json`, otherwise real-time updates silently fail to bind to scheduled trips.

### 3.4 Router config

`router-config.json` controls runtime behavior: routing defaults, slack times, and the live updaters.

The routing defaults are tuned for Seattle: walk speed 1.3 m/s (≈3 mph, a bit conservative), bike speed 4.3 m/s (≈9.6 mph), bike safety factor 1.4 (penalize unsafe edges 40% above their length), transfer slack 2 minutes, board slack 2 minutes, alight slack 30 seconds. `numItineraries: 5` caps how many alternatives OTP returns per query.

Real-time data comes from three GTFS-Realtime feeds published by King County Metro on S3, all polled at the `feedId` `"puget"`:

- **Trip updates** (`tripupdates.pb`) — schedule deviations, every 30 seconds.
- **Vehicle positions** (`vehiclepositions.pb`) — current bus/train locations, every 30 seconds.
- **Service alerts** (`alerts.pb`) — disruptions and reroutes, every 60 seconds.

Bikeshare is wired up via a vehicle-rental updater pointed at Lime's Seattle GBFS discovery URL (`https://data.lime.bike/api/partners/v2/gbfs/seattle/gbfs.json`), polled every 60 seconds. The current production failure mode is that this endpoint is gated and requires partner credentials; until those are in place, OTP logs `Could not fetch GBFS data for ...` and silently omits bikeshare from itineraries. The fix is either credentials (passed via per-feed HTTP headers in `router-config.json`) or swapping in a public feed like Veo's.

### 3.5 Endpoints the client uses

The iOS client touches only two endpoints in practice:

- `GET  /otp/actuators/health` — liveness probe.
- `POST /otp/routers/default/index/graphql` — the routing query.

Everything else (`/otp/routers/default` for metadata, the legacy REST plan endpoint, the index pages) is available but unused by the app.

## 4. iOS client (`ios/PugetRoute`)

### 4.1 Project shape

The Xcode project is generated from `project.yml` using **XcodeGen**, so `PugetRoute.xcodeproj` is gitignored and reproducible from the YAML. The app is **SwiftUI**, Swift 5.9, iOS 17 minimum, iPhone-only, portrait-only. Bundle ID is `com.bikebusseattle.app`.

The source tree is small and flat. The notable files:

- `PugetRouteApp.swift` — `@main` entry, hosts a single `ContentView`.
- `ContentView.swift` — top-level orchestration: search card, map, mode pills, itinerary carousel, modal sheets.
- `MapView.swift` — UIKit `MKMapView` wrapped for SwiftUI.
- `RoutingClient.swift` — GraphQL client for OTP.
- `Models.swift` — Codable structs mirroring OTP's GraphQL response.
- `LocationManager.swift` — CoreLocation wrapper.
- `PlaceSearchManager.swift` — wraps `MKLocalSearchCompleter`, biased to the Puget Sound region.
- `PolylineDecoder.swift` — decodes Google-format encoded polylines (precision 5).
- `ElevationService.swift` — fetches Open-Meteo elevation profiles for bike legs.

There are no unit tests in the MVP; `PolylineDecoder` and a mocked `RoutingClient` (via `URLProtocol`) are the obvious first targets when tests are added.

### 4.2 Talking to OTP

`RoutingClient` posts a single GraphQL query to OTP's index endpoint with about two dozen variables: from/to coordinates, mode list, date and time, `arriveBy` flag, walk and bike reluctance, the bike triangle weights (safety/slope/time), and the result count. The response shape is `{ data: { plan: { itineraries: [...] } } }`.

`URLSession.shared` is used directly with `async`/`await` — no Alamofire, no custom networking layer. The `baseURL` is `https://seattlebikebus-otp.com`, fronted by Cloudflare Tunnel: `cloudflared` runs on the Mac that hosts OTP, terminates TLS at Cloudflare's edge, and forwards to the local OTP container on `localhost:8080`. The hostname is stable across tunnel and Mac restarts, so the iOS client never needs a rebuild for backend reachability changes. For local dev without the tunnel, point `baseURL` at `http://localhost:8080` (and add an ATS exception in `project.yml`'s Info plist for the LAN-device case).

There is no retry logic. There is an in-memory response cache (`ItineraryCache`, an actor in `ItineraryCache.swift`) sitting in front of `RoutingClient.plan`. The key is `(originCoordRounded, destCoordRounded, mode, preference, timeKind, timeBucket)` — coordinates rounded to 4 decimals (~11m, looser than typical GPS jitter), time bucketed to 60-second resolution, and `timeKind` distinguishing leave-now / leave-at / arrive-by so a "leave at 5pm" query doesn't collide with "arrive by 5pm". Entries expire after 60 seconds; the cache is bounded to 50 entries with LRU eviction. Failures and empty results are deliberately not cached. The cache catches the common case of a user nudging the time picker or toggling preferences and reverting — those previously fired three fresh queries; now they hit cache instantly.

### 4.3 Models

`Models.swift` mirrors OTP's GraphQL response one-to-one. The hierarchy is `PlanResponse` → `PlanData` → `Plan` → `[Itinerary]`, where each `Itinerary` carries duration, walk distance, start/end times (epoch ms), and an array of `Leg`s.

A `Leg` is the workhorse type. It has a `mode` (`BICYCLE`, `BUS`, `RAIL`, `WALK`, `TRAM`, etc.), start/end times, distance, an optional `realtimeState` (`SCHEDULED`, `UPDATED`, `CANCELED`, `ADDED`, `MODIFIED`), `arrivalDelay` and `departureDelay` in seconds, `from`/`to` `Place` objects, an encoded polyline string, and — for transit legs — `routeShortName`, `routeLongName`, and `headsign`. For walk and bike legs OTP also returns turn-by-turn `WalkStep`s with relative directions (`LEFT`, `RIGHT`, `HARD_LEFT`, `UTURN`, `CIRCLE`, `ELEVATOR`) and street names. The model parses these but the UI currently only uses them in the detail sheet; live turn-by-turn would need a Mapbox Navigation SDK integration.

Computed properties on `Itinerary` (`formattedDuration`, `summary`, `bikeMinutes`, `bikeMiles`, `timeRange`) keep the views thin: views never recompute these themselves.

### 4.4 Map rendering

The map is `MapView.swift`, a `UIViewRepresentable` wrapping `MKMapView`. We use UIKit instead of SwiftUI's native `Map` because we need per-overlay styling — bike legs draw as 5pt green polylines, transit legs as 6pt blue, walk legs as 4pt dashed gray. SwiftUI's `Map` doesn't expose enough overlay control yet.

Polylines come straight from OTP's `legGeometry.points` (Google-encoded, precision 5) and are decoded by `PolylineDecoder`. Start and end pins are dropped as standard `MKPointAnnotation`s. After drawing, the map fits its viewport to the union of all leg bounds with asymmetric padding (60pt top, 40pt sides, 280pt bottom) to leave room for the search and itinerary cards.

### 4.5 Trip-planning UI flow

The flow from tap to itinerary is:

1. **Origin** defaults to the user's current location via `LocationManager` (CoreLocation, "when in use" authorization, 100m accuracy for planning, switches to "best" for live tracking later).
2. **Destination** is entered through `PlaceSearchManager`, which wraps `MKLocalSearchCompleter` biased to a Puget Sound bounding region so suggestions stay local.
3. **Mode + time** — the user picks one of three mode pills (Bike+Transit / Bike only / Transit only) and optionally a time (Leave now / Depart at / Arrive by) and preferences.
4. **Plan** — `ContentView` fires three parallel GraphQL queries through `RoutingClient`, one per mode. Each returns asynchronously and updates that mode's pill with the fastest duration (or "—" if it failed).
5. **Render** — the selected mode's first itinerary is drawn on the map; the carousel below shows the alternatives.
6. **Detail** — tapping a card opens a sheet with leg-by-leg breakdown, real-time badges, and the elevation sparkline.

Running all three modes in parallel rather than only the active one is a deliberate UX choice: users want to glance at the pills and see "transit is 8 min faster than bike+transit right now" without re-querying.

### 4.6 Bike-specific design

Two pieces of bike-aware logic live in the client.

**Bike triangle weights** — OTP exposes a `TRIANGLE` optimizer with three normalized weights: safety, slope, and time. We send different blends per UX preset. "Fastest" sends 30% safety / 50% slope / 20% time. "Less Active" pushes slope harder: 25% safety / 65% slope / 10% time. The slope weight is high in both because Seattle's terrain dominates the perceived difficulty of a route.

**Elevation-aware re-ranking** — even with slope weights, OTP's hill cost can underweight short brutal grades. After OTP returns, `ElevationService` fetches a sampled elevation profile for each bike leg from Open-Meteo (no auth, free tier sufficient). The pipeline is: arc-length resample so samples are uniformly spaced in meters (OTP polylines densify at turns), one pass of a 3-point centered moving average to suppress ±1–2 m DEM quantization noise, then a 1 m noise floor on the climb/descent accumulator, and finally a max-grade computation over a rolling ~80 m window so a single noisy sample can't spike the result. Profiles are cached in-memory in an actor-isolated `ElevationCache` keyed on the encoded polyline string, so repeated planning of the same trip within a session doesn't re-hit the network. The cache does not currently persist across app launches.

Itineraries are then re-ranked by `cost = duration + max(0, climbMeters - 20) × 15` — a 20-meter dead zone ignores trivial climbs, and beyond that each meter of climb costs 15 seconds. The detail view shows the smoothed elevation sparkline plus a categorical hill badge (flat / rolling / hilly / steep, color-coded).

This re-ranking happens entirely client-side. It would arguably belong in the OTP cost function, but doing it in the client lets us iterate on the formula without rebuilding the graph and lets us swap in a different elevation provider easily.

## 5. The request lifecycle

To make the moving parts concrete, here's what happens when the user taps "Plan" with origin = sculpture park, destination = Capitol Hill Station, mode = Bike + Transit:

1. `ContentView` resolves the destination's coordinates from `PlaceSearchManager`, reads current location from `LocationManager`, and reads the user's time preference (default: now).
2. It calls `RoutingClient.plan(...)` three times in parallel, once per mode pill. The Bike + Transit call sends `modes = [BICYCLE, TRANSIT]` plus the active triangle weights.
3. `RoutingClient` builds a GraphQL POST to `https://seattlebikebus-otp.com/otp/routers/default/index/graphql` with the query string and variables, sets `Content-Type: application/json`, and awaits the response.
4. OTP's routing engine searches the in-memory graph using a multimodal A\*-like search across street and transit edges. It applies real-time updates from the GTFS-RT feeds (so a delayed bus shifts the itinerary), considers GBFS bikeshare if the feed is healthy, and returns up to 5 itineraries.
5. The client decodes the response into `[Itinerary]`, and for any itinerary with a bike leg, calls `ElevationService` to fetch and analyze the elevation profile. Itineraries are sorted by the elevation-adjusted cost.
6. The mode pill updates with the new fastest duration. If this is the active mode, `MapView` redraws polylines (decoded from each leg's `legGeometry.points`), drops start/end pins, and fits the viewport.
7. The user taps the top card; a sheet slides up with leg-by-leg breakdown, real-time delay badges where present, and the elevation sparkline.

Steps 2–5 typically complete in 400–900 ms on a warm graph over a stable network. The elevation fetch is the longest single hop (~200 ms) and is parallelized across legs.

## 6. Real-time behavior

The router polls KCM's GTFS-RT feeds every 30 seconds (60 for alerts) and applies updates to the live graph. Trip-update messages shift scheduled times, vehicle positions feed any "where's my bus" features (currently the data is ingested but not surfaced prominently), and service-alert messages can disrupt itineraries.

In the response, real-time-updated legs carry `realtimeState: "UPDATED"` and non-zero `arrivalDelay` / `departureDelay` fields. The detail view renders a small "live" badge and the delay in minutes. The mode-pill summary uses the real-time-adjusted total duration, so the user is always seeing live ETAs without needing to know real-time exists.

## 7. Operations

A typical update cadence:

- **Weekly** (cron template included in `fetch-data.sh`): refresh GTFS bundle, OSM extract, and elevation DEM if changed; rebuild the graph; restart OTP. Total downtime ≈ 5 minutes.
- **On schedule changes** (service shake-ups, special events): rebuild manually with the current GTFS.
- **Continuous**: real-time updaters poll on their own schedules; nothing operator-visible unless a feed goes down (watch for repeated `Could not fetch ...` warnings in the OTP logs).

Health is checked at `/otp/actuators/health`. A simple uptime monitor pointed there is enough for the MVP.

## 8. Security and deployment notes

The current setup is for development. Production needs:

- **TLS** in front of OTP. Caddy or Traefik as a reverse proxy will handle Let's Encrypt automatically.
- **A real domain** instead of an ngrok tunnel; the iOS app's `RoutingClient.baseURL` is the only thing that changes.
- **API authentication** if you intend to expose OTP to the public internet (OTP itself has none — protect it at the proxy).
- **Resource limits** in the compose file (CPU/memory caps) so a runaway query doesn't OOM the host.
- **Lime GBFS credentials** if bikeshare is a launch requirement; otherwise swap to a public operator.

## 9. What's intentionally not built yet

A handful of things are scoped out of the MVP and worth knowing about so you don't rebuild them by accident:

- **Turn-by-turn navigation.** Models parse `WalkStep`s but the UI doesn't drive the user through them step by step. Live navigation would require Mapbox Navigation SDK or an equivalent.
- **Accounts, history, saved trips.** No backend user model exists.
- **Server-side caching.** Every request hits OTP. An LRU in front of the GraphQL endpoint would help if traffic grows.
- **Push notifications for alerts.** The GTFS-RT alerts feed is ingested but never reaches the user proactively.
- **Android.** The iOS app is the only client.

## 10. Glossary

- **OTP** — OpenTripPlanner, the routing engine.
- **GTFS** — General Transit Feed Specification, the static schedule format.
- **GTFS-RT** — GTFS Realtime, the protobuf-based live updates format.
- **GBFS** — General Bikeshare Feed Specification, the bikeshare equivalent of GTFS.
- **OSM** — OpenStreetMap, the source of the street and trail network.
- **DEM** — Digital Elevation Model, the raster file we use for hill costs.
- **Triangle weights** — OTP's three normalized bike-routing weights: safety, slope, time.
- **XcodeGen** — Tool that generates `.xcodeproj` files from a YAML spec.
