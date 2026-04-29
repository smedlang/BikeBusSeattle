import SwiftUI
import MapKit

/// UIKit-backed MapView that renders an itinerary's legs as colored polylines.
/// Uses MKMapView via UIViewRepresentable because SwiftUI's `Map` view doesn't
/// yet expose per-overlay styling in a way that plays well with multiple legs.
struct ItineraryMapView: UIViewRepresentable {
    let itinerary: Itinerary?

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        // Default region: Seattle
        map.setRegion(MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 47.6062, longitude: -122.3321),
            span: MKCoordinateSpan(latitudeDelta: 0.15, longitudeDelta: 0.15)
        ), animated: false)
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        map.removeOverlays(map.overlays)
        map.removeAnnotations(map.annotations.filter { !($0 is MKUserLocation) })

        guard let it = itinerary else { return }

        var allPoints: [CLLocationCoordinate2D] = []
        for leg in it.legs {
            let pts = PolylineDecoder.decode(leg.legGeometry.points)
            guard pts.count >= 2 else { continue }
            allPoints.append(contentsOf: pts)
            let line = LegPolyline(coordinates: pts, count: pts.count)
            line.mode = leg.mode
            map.addOverlay(line)
        }

        // Start + end pins
        if let first = it.legs.first, let last = it.legs.last {
            let start = MKPointAnnotation()
            start.coordinate = first.from.coordinate
            start.title = "Start"
            map.addAnnotation(start)

            let end = MKPointAnnotation()
            end.coordinate = last.to.coordinate
            end.title = "End"
            map.addAnnotation(end)
        }

        if !allPoints.isEmpty {
            let rect = polylineRect(points: allPoints)
            map.setVisibleMapRect(
                rect,
                edgePadding: UIEdgeInsets(top: 60, left: 40, bottom: 280, right: 40),
                animated: true
            )
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, MKMapViewDelegate {
        func mapView(_ map: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? LegPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let r = MKPolylineRenderer(polyline: line)
            switch line.mode {
            case "BICYCLE", "BICYCLE_RENT":
                r.strokeColor = .systemGreen
                r.lineWidth = 5
            case "WALK":
                r.strokeColor = .systemGray
                r.lineWidth = 4
                r.lineDashPattern = [2, 6]
            default: // transit
                r.strokeColor = .systemBlue
                r.lineWidth = 6
            }
            return r
        }
    }

    private func polylineRect(points: [CLLocationCoordinate2D]) -> MKMapRect {
        let mkPoints = points.map { MKMapPoint($0) }
        guard let first = mkPoints.first else { return .world }
        var rect = MKMapRect(origin: first, size: .init(width: 0, height: 0))
        for p in mkPoints.dropFirst() {
            rect = rect.union(MKMapRect(origin: p, size: .init(width: 0, height: 0)))
        }
        return rect
    }
}

/// Subclass so we can attach the mode tag and color the renderer.
final class LegPolyline: MKPolyline {
    var mode: String = "WALK"
}
