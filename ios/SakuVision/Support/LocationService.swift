import CoreLocation
import MapKit

/// Where Brandon is, for the voice Claude's `location` tool (build 22). Only used when the
/// server asks (a question that needs it), like the look tool. GPS + Apple's reverse geocoder
/// and MapKit (free, no key); his position goes to the SakuVision server, Claude and Apple only.
@MainActor
final class LocationService: NSObject, CLLocationManagerDelegate {
  static let shared = LocationService()

  var onLog: ((String) -> Void)?
  private let manager = CLLocationManager()
  private var waiters: [CheckedContinuation<CLLocation?, Never>] = []
  private var askedAlways = false

  override init() {
    super.init()
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyBest
  }

  /// Ask once (dialog only shows with the app on screen). After "While Using", iOS later
  /// offers "Change to Always Allow" so it also works with the phone locked.
  func requestAuthorizationIfNeeded() {
    switch manager.authorizationStatus {
    case .notDetermined:
      manager.requestWhenInUseAuthorization()
    case .authorizedWhenInUse where !askedAlways:
      askedAlways = true
      manager.requestAlwaysAuthorization()
    default:
      break
    }
  }

  private var statusText: String {
    switch manager.authorizationStatus {
    case .notDetermined: return "location permission not asked yet (it is asked when the app is on screen)"
    case .denied: return "location permission is off for SakuVision (iPhone Settings > SakuVision > Location)"
    case .restricted: return "location is restricted on this iPhone"
    case .authorizedWhenInUse: return "allowed while using the app"
    case .authorizedAlways: return "allowed always"
    @unknown default: return "unknown"
    }
  }

  /// A fix no older than 30 s (or a fresh one, max 10 s wait).
  private func currentLocation() async -> CLLocation? {
    if let l = manager.location, -l.timestamp.timeIntervalSinceNow < 30, l.horizontalAccuracy >= 0,
      l.horizontalAccuracy < 100
    {
      return l
    }
    return await withCheckedContinuation { (c: CheckedContinuation<CLLocation?, Never>) in
      waiters.append(c)
      if waiters.count == 1 { manager.requestLocation() }
      DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
        guard let self, !self.waiters.isEmpty else { return }
        self.finish(self.manager.location)
      }
    }
  }

  private func finish(_ l: CLLocation?) {
    let w = waiters
    waiters.removeAll()
    for c in w { c.resume(returning: l) }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    let l = locations.last
    Task { @MainActor in self.finish(l) }
  }

  nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    Task { @MainActor in
      self.onLog?("location error: \(error.localizedDescription)")
      self.finish(manager.location)
    }
  }

  nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    let s = manager.authorizationStatus
    Task { @MainActor in
      self.onLog?("location permission: \(s.rawValue) (\(self.statusText))")
      if s == .authorizedWhenInUse { self.requestAuthorizationIfNeeded() }
    }
  }

  // MARK: - Server requests

  /// Answers a server "phoneRequest" (kind where / nearby / route).
  func handle(_ m: [String: Any]) async -> [String: Any] {
    let kind = (m["kind"] as? String) ?? "where"
    let st = manager.authorizationStatus
    guard st == .authorizedWhenInUse || st == .authorizedAlways else {
      if st == .notDetermined { requestAuthorizationIfNeeded() }
      return ["ok": false, "error": statusText]
    }
    guard let loc = await currentLocation() else {
      return ["ok": false, "error": "no GPS fix (\(statusText))"]
    }
    switch kind {
    case "nearby":
      return await nearby(loc, query: (m["query"] as? String) ?? "", radius: (m["radius"] as? Double) ?? 2000)
    case "route":
      return await route(loc, destination: (m["destination"] as? String) ?? "", mode: (m["mode"] as? String) ?? "walk")
    default:
      return await whereAmI(loc, geocode: (m["geocode"] as? Bool) ?? true)
    }
  }

  private func whereAmI(_ loc: CLLocation, geocode: Bool) async -> [String: Any] {
    var r: [String: Any] = [
      "ok": true,
      "lat": (loc.coordinate.latitude * 1e6).rounded() / 1e6,
      "lon": (loc.coordinate.longitude * 1e6).rounded() / 1e6,
      "accuracyMeters": Int(loc.horizontalAccuracy.rounded()),
      "ageSeconds": Int(-loc.timestamp.timeIntervalSinceNow),
    ]
    if loc.speed >= 0 { r["speedMph"] = (loc.speed * 2.237 * 10).rounded() / 10 }
    if loc.course >= 0 {
      r["headingDegrees"] = Int(loc.course)
      r["heading"] = LocationService.compass(loc.course)
    }
    if geocode, let p = try? await CLGeocoder().reverseGeocodeLocation(loc).first {
      var a: [String: Any] = [:]
      a["name"] = p.name
      a["street"] = [p.subThoroughfare, p.thoroughfare].compactMap { $0 }.joined(separator: " ")
      a["neighborhood"] = p.subLocality
      a["city"] = p.locality
      a["county"] = p.subAdministrativeArea
      a["state"] = p.administrativeArea
      a["postalCode"] = p.postalCode
      a["country"] = p.country
      if let poi = p.areasOfInterest, !poi.isEmpty { a["areasOfInterest"] = poi }
      r["address"] = a.compactMapValues { v -> Any? in
        if let s = v as? String { return s.isEmpty ? nil : s }
        return v
      }
    }
    return r
  }

  private func nearby(_ loc: CLLocation, query: String, radius: Double) async -> [String: Any] {
    guard !query.isEmpty else { return ["ok": false, "error": "nearby needs a query"] }
    let radius = min(max(radius, 200), 50_000)
    let req = MKLocalSearch.Request()
    req.naturalLanguageQuery = query
    req.region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: radius * 2, longitudinalMeters: radius * 2)
    req.resultTypes = [.pointOfInterest, .address]
    do {
      let res = try await MKLocalSearch(request: req).start()
      let places = res.mapItems.compactMap { item -> (Double, [String: Any])? in
        guard let c = item.placemark.location else { return nil }
        let d = c.distance(from: loc)
        var p: [String: Any] = ["name": item.name ?? "?", "distanceMiles": (d / 1609.34 * 100).rounded() / 100,
                                "distanceMeters": Int(d), "direction": LocationService.compass(LocationService.bearing(loc, c))]
        if let t = item.placemark.title { p["address"] = t }
        if let cat = item.pointOfInterestCategory { p["category"] = cat.rawValue.replacingOccurrences(of: "MKPOICategory", with: "") }
        if let ph = item.phoneNumber { p["phone"] = ph }
        if let u = item.url { p["website"] = u.absoluteString }
        return (d, p)
      }
      .sorted { $0.0 < $1.0 }
      .prefix(8)
      .map { $0.1 }
      return ["ok": true, "query": query, "count": places.count, "places": Array(places),
              "note": "Apple Maps results; no opening hours here (web search by name + city)."]
    } catch {
      return ["ok": false, "error": "Apple Maps search failed: \(error.localizedDescription)"]
    }
  }

  private func route(_ loc: CLLocation, destination: String, mode: String) async -> [String: Any] {
    guard !destination.isEmpty else { return ["ok": false, "error": "route needs a destination"] }
    let req = MKLocalSearch.Request()
    req.naturalLanguageQuery = destination
    req.region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: 80_000, longitudinalMeters: 80_000)
    let dest: MKMapItem
    do {
      guard let first = try await MKLocalSearch(request: req).start().mapItems.first else {
        return ["ok": false, "error": "Apple Maps found no place called \(destination)"]
      }
      dest = first
    } catch {
      return ["ok": false, "error": "Apple Maps search failed: \(error.localizedDescription)"]
    }
    let d = MKDirections.Request()
    d.source = MKMapItem(placemark: MKPlacemark(coordinate: loc.coordinate))
    d.destination = dest
    d.transportType = mode == "drive" ? .automobile : mode == "transit" ? .transit : .walking
    var r: [String: Any] = ["ok": true, "destination": dest.name ?? destination, "mode": mode]
    if let t = dest.placemark.title { r["address"] = t }
    if let ph = dest.phoneNumber { r["phone"] = ph }
    if let c = dest.placemark.location {
      r["straightLineMiles"] = (c.distance(from: loc) / 1609.34 * 100).rounded() / 100
    }
    do {
      let eta = try await MKDirections(request: d).calculateETA()
      r["minutes"] = Int((eta.expectedTravelTime / 60).rounded())
      r["miles"] = (eta.distance / 1609.34 * 10).rounded() / 10
      let f = DateFormatter()
      f.timeStyle = .short
      r["arrivalLocalTime"] = f.string(from: eta.expectedArrivalDate)
    } catch {
      r["etaError"] = "no \(mode) travel time from Apple Maps: \(error.localizedDescription)"
    }
    return r
  }

  static func compass(_ deg: Double) -> String {
    let names = ["north", "northeast", "east", "southeast", "south", "southwest", "west", "northwest"]
    return names[Int(((deg.truncatingRemainder(dividingBy: 360) + 360 + 22.5) / 45).rounded(.down)) % 8]
  }

  static func bearing(_ a: CLLocation, _ b: CLLocation) -> Double {
    let la1 = a.coordinate.latitude * .pi / 180, la2 = b.coordinate.latitude * .pi / 180
    let dl = (b.coordinate.longitude - a.coordinate.longitude) * .pi / 180
    let y = sin(dl) * cos(la2)
    let x = cos(la1) * sin(la2) - sin(la1) * cos(la2) * cos(dl)
    return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
  }
}
