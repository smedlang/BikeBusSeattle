import Foundation
import CoreLocation

/// Wrapper around CLLocationManager for both one-shot lookups (start-of-trip
/// "Current location" pin) and continuous navigation-mode tracking.
@MainActor
final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    @Published var lastLocation: CLLocation?
    @Published var heading: CLHeading?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    /// True while `startLiveUpdates()` is active (i.e. the user is in
    /// navigation mode and we want fresh fixes a few times a second).
    @Published private(set) var isTracking = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func requestWhenInUse() {
        manager.requestWhenInUseAuthorization()
    }

    func requestOneShotLocation() {
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.requestLocation()
    }

    /// Begin continuous high-accuracy updates for navigation.
    func startLiveUpdates() {
        guard !isTracking else { return }
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5          // meters
        manager.activityType = .otherNavigation
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            manager.startUpdatingHeading()
        }
        isTracking = true
    }

    /// Stop continuous updates when navigation ends.
    func stopLiveUpdates() {
        guard isTracking else { return }
        manager.stopUpdatingLocation()
        manager.stopUpdatingHeading()
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        isTracking = false
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        let status = m.authorizationStatus
        Task { @MainActor in
            self.authorizationStatus = status
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                m.requestLocation()
            }
        }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in self.lastLocation = loc }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        Task { @MainActor in self.heading = newHeading }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        // Silent for MVP; surface to UI later.
        print("Location error: \(error)")
    }
}
