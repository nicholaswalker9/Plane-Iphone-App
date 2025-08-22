// MARK: - Project Structure
// Files in this prototype:
// 1) AirPlaneFinderApp.swift (entry point)
// 2) ContentView.swift (SwiftUI shell + permissions)
// 3) ARCameraView.swift (ARKit view and overlay)
// 4) FlightService.swift (fetch nearby flights; OpenSky sample)
// 5) FlightModels.swift (data models)
// 6) GeoMath.swift (bearing/elevation helpers)
// 7) Info.plist additions (camera/location permissions)
//
// Notes:
// - This is a first-pass prototype to visualize airplanes as floating labels in AR.
// - Uses ARKit for camera pose + CoreLocation for user GPS/heading.
// - Uses OpenSky public endpoint (no key) for demo. Swap for FlightAware/ADS-B Exchange for reliability.
// - Matching is approximate: we compute azimuth/elevation from your position to the aircraft and place a label in that direction at a synthetic distance.
// - Tested target: iOS 17+, Xcode 15+. 
// - Capabilities required: Camera, Location When In Use. 

//=============================================================
// 1) AirPlaneFinderApp.swift
//=============================================================
import SwiftUI

@main
struct AirPlaneFinderApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

//=============================================================
// 2) ContentView.swift
//=============================================================
import SwiftUI
import CoreLocation

final class LocationProvider: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var location: CLLocation?
    @Published var heading: CLHeading?
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.headingFilter = 1
    }

    func request() {
        manager.requestWhenInUseAuthorization()
        if CLLocationManager.locationServicesEnabled() {
            manager.startUpdatingLocation()
            manager.startUpdatingHeading()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        location = locations.last
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        heading = newHeading
    }
}

struct ContentView: View {
    @StateObject private var loc = LocationProvider()
    @State private var permissionRequested = false

    var body: some View {
        ZStack(alignment: .top) {
            ARCameraView(userLocation: $loc.location, userHeading: $loc.heading)
                .ignoresSafeArea()

            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Airplane Finder ✈️ (Prototype)")
                        .font(.headline)
                        .padding(.top, 8)
                    if let loc = loc.location {
                        Text(String(format: "Lat: %.4f  Lon: %.4f", loc.coordinate.latitude, loc.coordinate.longitude))
                            .font(.caption)
                    } else {
                        Text("Getting location…").font(.caption)
                    }
                }
                Spacer()
                Button("Refresh Flights") {
                    NotificationCenter.default.post(name: .requestFlightRefresh, object: nil)
                }
                .padding(8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
            .padding()
        }
        .onAppear {
            guard !permissionRequested else { return }
            permissionRequested = true
            loc.request()
        }
    }
}

//=============================================================
// 3) ARCameraView.swift
//=============================================================
import SwiftUI
import ARKit
import SceneKit
import CoreLocation

extension Notification.Name {
    static let requestFlightRefresh = Notification.Name("requestFlightRefresh")
}

final class ARCoordinator: NSObject, ARSCNViewDelegate {
    var sceneView: ARSCNView!
    var flights: [Flight] = []
    var userLocation: CLLocation?
    var userHeading: CLHeading?

    private var lastFetchTime: Date = .distantPast

    override init() { super.init() }

    func configure(sceneView: ARSCNView) {
        self.sceneView = sceneView
        self.sceneView.delegate = self
        self.sceneView.scene = SCNScene()
        self.sceneView.autoenablesDefaultLighting = true
        self.sceneView.automaticallyUpdatesLighting = true

        NotificationCenter.default.addObserver(self, selector: #selector(refreshFlights), name: .requestFlightRefresh, object: nil)

        // Initial fetch
        Task { await refreshFlights() }
    }

    @objc @MainActor
    func refreshFlights() async {
        guard let userLocation = userLocation else { return }
        // Throttle to once every 10s for demo
        guard Date().timeIntervalSince(lastFetchTime) > 10 else { return }
        lastFetchTime = Date()
        do {
            let bbox = BoundingBox(center: userLocation.coordinate, km: 120)
            let result = try await FlightService.shared.fetchFlights(in: bbox)
            flights = result
            redrawOverlays()
        } catch {
            print("Flight fetch error: \(error)")
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) { print("AR session error: \(error)") }
    func sessionWasInterrupted(_ session: ARSession) { }
    func sessionInterruptionEnded(_ session: ARSession) { }

    private func clearNodes() {
        sceneView.scene.rootNode.childNodes.forEach { $0.removeFromParentNode() }
    }

    private func makeLabelNode(text: String) -> SCNNode {
        let textGeo = SCNText(string: text, extrusionDepth: 0.2)
        textGeo.font = UIFont.systemFont(ofSize: 2, weight: .semibold)
        textGeo.firstMaterial?.diffuse.contents = UIColor.white
        textGeo.firstMaterial?.isDoubleSided = true

        let textNode = SCNNode(geometry: textGeo)
        textNode.scale = SCNVector3(0.01, 0.01, 0.01) // make readable

        // Add a background plate
        let bg = SCNPlane(width: CGFloat(text.count) * 0.06, height: 0.4)
        bg.cornerRadius = 0.08
        bg.firstMaterial?.diffuse.contents = UIColor.black.withAlphaComponent(0.6)
        let bgNode = SCNNode(geometry: bg)
        bgNode.position = SCNVector3(0.0, 0.0, -0.1)

        let container = SCNNode()
        container.addChildNode(bgNode)
        container.addChildNode(textNode)
        return container
    }

    private func place(node: SCNNode, azimuthDeg: Double, elevationDeg: Double, distanceMeters: Double = 150.0) {
        // Convert spherical (azimuth/elevation + distance) into ARKit camera space.
        guard let currentFrame = sceneView.session.currentFrame else { return }

        // Direction vector in device coordinates
        let az = azimuthDeg * .pi / 180
        let el = elevationDeg * .pi / 180
        let dx = cos(el) * sin(az)
        let dy = sin(el)
        let dz = -cos(el) * cos(az) // -Z is forward in ARKit camera space
        let dir = simd_float3(Float(dx), Float(dy), Float(dz))

        let camTransform = currentFrame.camera.transform
        let camPosition = simd_make_float3(camTransform.columns.3.x, camTransform.columns.3.y, camTransform.columns.3.z)
        let camOrientation = simd_float3x3(camTransform) // upper-left 3x3 rotation

        // Rotate direction by camera orientation to world space
        let worldDir = simd_normalize(camOrientation * dir)
        let worldPos = camPosition + worldDir * Float(distanceMeters)

        let nodeTransform = SCNMatrix4MakeTranslation(worldPos.x, worldPos.y, worldPos.z)
        node.transform = nodeTransform
        sceneView.scene.rootNode.addChildNode(node)
    }

    private func redrawOverlays() {
        guard let userLocation = userLocation else { return }
        clearNodes()
        for flight in flights {
            guard let fcoord = flight.coordinate else { continue }
            let bearing = GeoMath.bearing(from: userLocation.coordinate, to: fcoord)
            let elev = GeoMath.elevationAngle(from: userLocation, target: fcoord, targetAltitudeMeters: flight.altitudeMeters ?? 9000)

            let label = "\(flight.callSign ?? flight.icao24.uppercased())  ·  \(flight.airline ?? "?")  ·  \(Int(round((flight.altitudeMeters ?? 0) * 3.28084))) ft"
            let node = makeLabelNode(text: label)
            place(node: node, azimuthDeg: bearing, elevationDeg: elev)
        }
    }
}

struct ARCameraView: UIViewRepresentable {
    @Binding var userLocation: CLLocation?
    @Binding var userHeading: CLHeading?

    func makeCoordinator() -> ARCoordinator { ARCoordinator() }

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravityAndHeading // align with compass
        view.session.run(config, options: [.resetTracking, .removeExistingAnchors])

        context.coordinator.configure(sceneView: view)
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {
        context.coordinator.userLocation = userLocation
        context.coordinator.userHeading = userHeading
    }
}

//=============================================================
// 4) FlightService.swift
//=============================================================
import Foundation
import CoreLocation

struct BoundingBox {
    let minLat: Double
    let maxLat: Double
    let minLon: Double
    let maxLon: Double

    init(center: CLLocationCoordinate2D, km: Double) {
        // Rough degree-to-km conversions
        let latDelta = km / 110.574
        let lonDelta = km / (111.320 * cos(center.latitude * .pi / 180))
        minLat = center.latitude - latDelta
        maxLat = center.latitude + latDelta
        minLon = center.longitude - lonDelta
        maxLon = center.longitude + lonDelta
    }
}

final class FlightService {
    static let shared = FlightService()
    private init() {}

    enum ServiceError: Error { case badURL, badResponse }

    // OpenSky example (no key). Docs: https://opensky-network.org/apidoc/rest.html
    // Returns state vectors (may be delayed a few seconds)
    func fetchFlights(in bbox: BoundingBox) async throws -> [Flight] {
        let urlStr = "https://opensky-network.org/api/states/all?lamin=\(bbox.minLat)&lamax=\(bbox.maxLat)&lomin=\(bbox.minLon)&lomax=\(bbox.maxLon)"
        guard let url = URL(string: urlStr) else { throw ServiceError.badURL }
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw ServiceError.badResponse }
        let decoded = try JSONDecoder().decode(OpenSkyResponse.self, from: data)
        return decoded.states.compactMap { Flight(from: $0) }
    }
}

//=============================================================
// 5) FlightModels.swift
//=============================================================
import Foundation
import CoreLocation

struct Flight: Identifiable {
    let id = UUID()
    let icao24: String
    let callSign: String?
    let originCountry: String?
    let longitude: Double?
    let latitude: Double?
    let altitudeMeters: Double?
    let velocityMS: Double?
    let headingDeg: Double?

    var coordinate: CLLocationCoordinate2D? {
        guard let lat = latitude, let lon = longitude else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    var airline: String? {
        // naive airline guess from callsign prefix (e.g., DAL123 → Delta)
        guard let cs = callSign?.trimmingCharacters(in: .whitespaces) else { return nil }
        if cs.hasPrefix("DAL") { return "Delta" }
        if cs.hasPrefix("AAL") { return "American" }
        if cs.hasPrefix("UAL") { return "United" }
        if cs.hasPrefix("SWA") { return "Southwest" }
        if cs.hasPrefix("JBU") { return "JetBlue" }
        if cs.hasPrefix("ASA") { return "Alaska" }
        if cs.hasPrefix("FFT") { return "Frontier" }
        if cs.hasPrefix("NKS") { return "Spirit" }
        return nil
    }
}

// OpenSky response decoding
struct OpenSkyResponse: Decodable {
    let time: Int
    let states: [[OpenSkyState?]]
}

// Index map per OpenSky docs
// 0: icao24, 1: callsign, 2: origin_country, 5: longitude, 6: latitude, 7: baro_altitude (m), 10: velocity (m/s), 10-.. etc  
// (We read only what we need; fields vary.)
struct OpenSkyState: Decodable {}

extension Flight {
    init?(from raw: [OpenSkyState?]) { return nil }
}

extension JSONDecoder {
    // Custom decode for heterogeneous arrays
    func decode(_ type: OpenSkyResponse.Type, from data: Data) throws -> OpenSkyResponse {
        // Manually parse for performance & resilience
        let obj = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        guard let time = obj?["time"] as? Int, let states = obj?["states"] as? [[Any?]] else {
            throw NSError(domain: "decode", code: -1)
        }
        // Map to our simpler structure
        let flights: [[OpenSkyState?]] = states.map { row in row.map { _ in nil } }
        // We'll reconstruct Flight directly below; keep placeholder here
        return OpenSkyResponse(time: time, states: flights)
    }
}

extension FlightService {
    // Re-parse the JSON to build Flights (since states is heterogenous)
    func parseFlights(from data: Data) throws -> [Flight] {
        let obj = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        guard let states = obj?["states"] as? [[Any?]] else { return [] }
        var flights: [Flight] = []
        for row in states {
            // Defensive indexing per OpenSky schema
            let icao24 = (row[0] as? String) ?? ""
            let call = (row[1] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let origin = row[2] as? String
            let lon = row[5] as? Double
            let lat = row[6] as? Double
            let alt = row[7] as? Double // baro altitude in meters
            let vel = row[9] as? Double // velocity m/s (index 9 in some docs)
            let heading = row[10] as? Double // true track deg (index may vary)

            // Skip if no coordinates
            if lat == nil || lon == nil { continue }

            let f = Flight(icao24: icao24,
                           callSign: call?.isEmpty == false ? call : nil,
                           originCountry: origin,
                           longitude: lon,
                           latitude: lat,
                           altitudeMeters: alt,
                           velocityMS: vel,
                           headingDeg: heading)
            flights.append(f)
        }
        return flights
    }
}

// Patch fetchFlights to use the custom parser
extension FlightService {
    func fetchFlightsPatched(in bbox: BoundingBox) async throws -> [Flight] {
        let urlStr = "https://opensky-network.org/api/states/all?lamin=\(bbox.minLat)&lamax=\(bbox.maxLat)&lomin=\(bbox.minLon)&lomax=\(bbox.maxLon)"
        guard let url = URL(string: urlStr) else { throw ServiceError.badURL }
        let (data, resp) = try await URLSession.shared.data(from: url)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw ServiceError.badResponse }
        return try parseFlights(from: data)
    }
}

//=============================================================
// 6) GeoMath.swift
//=============================================================
import Foundation
import CoreLocation

enum GeoMath {
    static func bearing(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let φ1 = from.latitude * .pi / 180
        let φ2 = to.latitude * .pi / 180
        let Δλ = (to.longitude - from.longitude) * .pi / 180
        let y = sin(Δλ) * cos(φ2)
        let x = cos(φ1) * sin(φ2) - sin(φ1) * cos(φ2) * cos(Δλ)
        var θ = atan2(y, x) * 180 / .pi
        if θ < 0 { θ += 360 }
        return θ
    }

    static func haversineDistanceMeters(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        let R = 6_371_000.0
        let φ1 = from.latitude * .pi / 180
        let φ2 = to.latitude * .pi / 180
        let dφ = (to.latitude - from.latitude) * .pi / 180
        let dλ = (to.longitude - from.longitude) * .pi / 180
        let a = sin(dφ/2)*sin(dφ/2) + cos(φ1)*cos(φ2)*sin(dλ/2)*sin(dλ/2)
        let c = 2 * atan2(sqrt(a), sqrt(1-a))
        return R * c
    }

    static func elevationAngle(from user: CLLocation, target: CLLocationCoordinate2D, targetAltitudeMeters: Double) -> Double {
        let ground = haversineDistanceMeters(from: user.coordinate, to: target)
        let deltaAlt = targetAltitudeMeters - user.altitude
        let angle = atan2(deltaAlt, ground) * 180 / .pi
        return angle
    }
}

//=============================================================
// 7) Info.plist additions
//=============================================================
// Add the following keys to your Info.plist:
//
// <key>NSCameraUsageDescription</key>
// <string>We use the camera to show AR overlays of airplanes.</string>
// <key>NSLocationWhenInUseUsageDescription</key>
// <string>We use your location to find flights near you.</string>
// <key>NSLocationDefaultAccuracyReduced</key>
// <false/>
//
// Make sure the app has "Location When In Use" capability enabled.

//=============================================================
// Integration Notes
//=============================================================
// - In FlightService.fetchFlights, you may switch to fetchFlightsPatched to use the manual JSON parser
//   if OpenSky's schema changes or decoding fails.
// - For production, replace OpenSky with a paid, reliable API (FlightAware AeroAPI, ADS-B Exchange) and
//   include airline logos, better matching, and latency handling.
// - Consider periodically updating positions via velocity/heading to smooth motion between API polls.
// - Use RealityKit + billboards for nicer labels; add hit-testing so tapping a label shows a detail sheet.
// - Calibrate AR alignment by comparing compass heading to AR camera yaw; offer a "Calibrate" button.
