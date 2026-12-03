import CoreLocation

/// Where photos are taken, for their location tag. It follows iOS's settings for Clicky (Settings › Privacy & Security ›
/// Location Services › Clicky), like the Camera app: iOS asks once; Never leaves photos untagged; without Precise
/// Location iOS gives only an approximate place. Updates run only while the camera does.
final class PhotoLocation: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let lock = NSLock()
    private var latest: CLLocation?
    private var running = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    /// On the main queue, while the camera runs (iOS asks the first time).
    func start() {
        running = true
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways: manager.startUpdatingLocation()
        default: break
        }
    }

    func stop() {
        running = false
        manager.stopUpdatingLocation()
    }

    /// Where a photo taken now is: nil when location is off for Clicky, or there's no fix from the last minute.
    var current: CLLocation? {
        lock.lock(); defer { lock.unlock() }
        guard let l = latest, -l.timestamp.timeIntervalSinceNow < 60 else { return nil }
        return l
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        switch m.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            if running { m.startUpdatingLocation() }
        default:
            m.stopUpdatingLocation()
            lock.lock(); latest = nil; lock.unlock()
        }
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last, l.horizontalAccuracy >= 0 else { return }
        lock.lock(); latest = l; lock.unlock()
    }

    func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {}
}
