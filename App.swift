import SwiftUI
import MapKit
import CoreLocation
import UserNotifications
import UIKit

@main
struct BandNavApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

final class NavManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var status = "Menunggu lokasi..."
    @Published var instruction = "Siap jalan?"
    @Published var destination = ""
    @Published var distanceText = ""
    @Published var etaText = "--:--"
    @Published var remainingText = "- km"
    @Published var speedText = "0"
    @Published var isNavigating = false
        @Published var isMotorMode = true
    @Published var routePolyline: MKPolyline?
    @Published var destinationCoordinate: CLLocationCoordinate2D?
    private var destinationName = "Tujuan"
    private var offRouteCount = 0
    private var lastReroute = Date.distantPast
    private var isRerouting = false

    private let locationManager = CLLocationManager()
    private var currentLocation: CLLocation?
    private var steps: [MKRoute.Step] = []
    private var stepIndex = 0
    private var totalDistance: Double = 0
    private var totalTime: Double = 0
    private var notifiedThresholds: Set<Int> = []

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.requestAlwaysAuthorization()
        locationManager.startUpdatingLocation()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        currentLocation = loc
        speedText = "\(max(0, Int(loc.speed * 3.6)))"
        if !isNavigating { status = "Lokasi OK, masukkan tujuan" }
        updateProgress(location: loc)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        status = "GPS error: \(error.localizedDescription)"
    }

    func pasteFromClipboard() {
        if let text = UIPasteboard.general.string {
            destination = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func startNavigation() {
        let input = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { status = "Isi tujuan dulu"; return }
        guard currentLocation != nil else { status = "Lokasi belum dapat"; return }
        status = "Mencari tujuan..."
        if input.contains("http") { resolveGoogleMapsLink(input) }
        else if let coord = parseCoordinate(from: input) { calculateRoute(to: coord, name: "Tujuan") }
        else { searchPlace(name: input) }
    }

    func stopNavigation() {
        isNavigating = false
        steps = []; stepIndex = 0
        instruction = "Siap jalan?"
        distanceText = ""; etaText = "--:--"; remainingText = "- km"
                routePolyline = nil; destinationCoordinate = nil
        status = "Lokasi OK, masukkan tujuan"
    }

    private func resolveGoogleMapsLink(_ link: String) {
        guard let url = URL(string: link) else { status = "Link tidak valid"; return }
        Task {
            do {
                let (_, response) = try await URLSession.shared.data(from: url)
                let finalURL = response.url?.absoluteString ?? link
                await MainActor.run {
                    if let coord = self.parseCoordinate(from: finalURL) {
                        self.calculateRoute(to: coord, name: "Tujuan dari GMaps")
                    } else if let name = self.extractQueryName(from: finalURL) {
                        self.searchPlace(name: name)
                    } else { self.status = "Koordinat tidak ketemu di link itu" }
                }
            } catch {
                await MainActor.run { self.status = "Gagal buka link: \(error.localizedDescription)" }
            }
        }
    }

    private func parseCoordinate(from text: String) -> CLLocationCoordinate2D? {
        let decoded = text.removingPercentEncoding ?? text
        let patterns = [
            "!3d(-?[0-9]+\\.[0-9]+)!4d(-?[0-9]+\\.[0-9]+)",
            "@(-?[0-9]+\\.[0-9]+),(-?[0-9]+\\.[0-9]+)",
            "[?&](?:q|query|destination|daddr)=(-?[0-9]+\\.[0-9]+),(-?[0-9]+\\.[0-9]+)",
            "^\\s*(-?[0-9]+\\.[0-9]+)\\s*,\\s*(-?[0-9]+\\.[0-9]+)\\s*$"
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(decoded.startIndex..., in: decoded)
            if let match = regex.firstMatch(in: decoded, range: range),
               let latRange = Range(match.range(at: 1), in: decoded),
               let lngRange = Range(match.range(at: 2), in: decoded),
               let lat = Double(decoded[latRange]), let lng = Double(decoded[lngRange]),
               abs(lat) <= 90, abs(lng) <= 180 {
                return CLLocationCoordinate2D(latitude: lat, longitude: lng)
            }
        }
        return nil
    }

    private func extractQueryName(from text: String) -> String? {
        guard let c = URLComponents(string: text),
              let item = c.queryItems?.first(where: { ["q","query","destination"].contains($0.name) }),
              let v = item.value, !v.isEmpty else { return nil }
        return v
    }

    private func searchPlace(name: String) {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = name
        if let loc = currentLocation {
            request.region = MKCoordinateRegion(center: loc.coordinate, latitudinalMeters: 50000, longitudinalMeters: 50000)
        }
        MKLocalSearch(request: request).start { [weak self] response, _ in
            guard let self else { return }
            guard let item = response?.mapItems.first else {
                self.status = "Alamat tidak ditemukan, coba tempel link GMaps"; return
            }
            self.calculateRoute(to: item.placemark.coordinate, name: item.name ?? name)
        }
    }

    private func calculateRoute(to coordinate: CLLocationCoordinate2D, name: String) {
        guard let loc = currentLocation else { return }
                destinationCoordinate = coordinate
        destinationName = name
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: loc.coordinate))
        let dest = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        dest.name = name
        request.destination = dest
        request.transportType = .automobile
                if isMotorMode, #available(iOS 16.0, *) {
            request.tollPreference = .avoid
            request.highwayPreference = .avoid
        }
        MKDirections(request: request).calculate { [weak self] response, error in
            guard let self else { return }
            guard let route = response?.routes.first else {
                                self.isRerouting = false
                self.status = "Rute gagal: \(error?.localizedDescription ?? "tidak diketahui")"; return
            }
            self.steps = route.steps.filter { !$0.instructions.isEmpty }
            self.stepIndex = 0
            self.totalDistance = route.distance
            self.totalTime = route.expectedTravelTime
                                                              self.routePolyline = route.polyline
            self.offRouteCount = 0
            self.isRerouting = false
            self.isNavigating = true
            self.status = "Navigasi jalan: \(name)"
            self.showCurrentStep()
            if let loc = self.currentLocation { self.updateProgress(location: loc) }
        }
    }
    
    private func reroute() {
        guard let dest = destinationCoordinate, !isRerouting else { return }
        guard Date().timeIntervalSince(lastReroute) > 20 else { return }
        lastReroute = Date(); isRerouting = true; offRouteCount = 0
        status = "Keluar rute, mencari rute baru..."
        sendNotification(title: "↪️ Rute ulang", body: "Kamu keluar jalur, rute baru dihitung")
        calculateRoute(to: dest, name: destinationName)
    }

    private func distanceToCurrentStep(location: CLLocation) -> Double {
        guard stepIndex < steps.count else { return 0 }
        let line = steps[stepIndex].polyline
        var best = Double.greatestFiniteMagnitude
        let points = line.points()
        for i in 0..<line.pointCount {
            let c = points[i].coordinate
            best = min(best, location.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude)))
        }
        return best
    }

    private func endCoordinate(of step: MKRoute.Step) -> CLLocationCoordinate2D {
        let line = step.polyline
        guard line.pointCount > 0 else { return line.coordinate }
        return line.points()[line.pointCount - 1].coordinate
    }

    private func updateProgress(location: CLLocation) {
        guard isNavigating, stepIndex < steps.count else { return }
        let end = endCoordinate(of: steps[stepIndex])
        let distToTurn = location.distance(from: CLLocation(latitude: end.latitude, longitude: end.longitude))

        if distToTurn < 25, stepIndex + 1 < steps.count {
            stepIndex += 1
            showCurrentStep()
            return
        }
                if location.horizontalAccuracy >= 0, location.horizontalAccuracy < 40 {
            if distanceToCurrentStep(location: location) > 70 {
                offRouteCount += 1
                if offRouteCount >= 3 { reroute(); return }
            } else { offRouteCount = 0 }
        }

        for threshold in [200, 100, 50] {
            if distToTurn <= Double(threshold), !notifiedThresholds.contains(threshold) {
                notifiedThresholds.insert(threshold)
                sendNotification(title: "\(arrow(for: instruction)) \(threshold) m lagi", body: instruction)
                break
            }
        }

        distanceText = formatDistance(distToTurn)
        let restSteps = steps.dropFirst(stepIndex + 1).reduce(0) { $0 + $1.distance }
        let remaining = distToTurn + restSteps
        remainingText = formatDistance(remaining)
        if totalDistance > 0 {
            let eta = Date().addingTimeInterval(totalTime * remaining / totalDistance)
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            etaText = f.string(from: eta)
        }
    }

    private func formatDistance(_ d: Double) -> String {
        d >= 1000 ? String(format: "%.1f km", d / 1000) : "\(Int(d)) m"
    }

    private func showCurrentStep() {
        guard stepIndex < steps.count else {
            instruction = "Sampai tujuan"; distanceText = ""
            sendNotification(title: "🏁 Sampai tujuan", body: "Kamu sudah sampai"); return
        }
        instruction = steps[stepIndex].instructions
        distanceText = formatDistance(steps[stepIndex].distance)
        notifiedThresholds = Set([200, 100, 50].filter { Double($0) >= steps[stepIndex].distance })
        sendNotification(title: "\(arrow(for: instruction)) \(distanceText) lagi", body: instruction, delay: 5)
    }

    private func arrow(for text: String) -> String {
        let t = text.lowercased()
        if t.contains("putar balik") || t.contains("u-turn") { return "↩️" }
        if t.contains("bundaran") || t.contains("roundabout") { return "🔄" }
        if t.contains("sedikit") && t.contains("kanan") { return "↗️" }
        if t.contains("sedikit") && t.contains("kiri") { return "↖️" }
        if t.contains("kanan") || t.contains("right") { return "➡️" }
        if t.contains("kiri") || t.contains("left") { return "⬅️" }
        if t.contains("sampai") || t.contains("tujuan") { return "🏁" }
        return "⬆️"
    }

    private func sendNotification(title: String, body: String, delay: TimeInterval = 0) {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body; content.sound = .default
        let trigger = delay > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false) : nil
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: trigger))
    }
}

struct ContentView: View {
    @StateObject private var nav = NavManager()

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.05, green: 0.08, blue: 0.16),
                                    Color(red: 0.02, green: 0.25, blue: 0.22)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()
                        ScrollView { VStack(spacing: 18) {
                HStack(spacing: 10) {
                    Image(systemName: "location.north.circle.fill").font(.system(size: 34)).foregroundColor(.green)
                    Text("BandNav").font(.system(size: 34, weight: .bold)).foregroundColor(.white)
                    Spacer()
                }
                HStack(spacing: 6) {
                    Circle().fill(nav.isNavigating ? Color.green : Color.orange).frame(width: 9, height: 9)
                    Text(nav.status).font(.subheadline).foregroundColor(.white.opacity(0.85)).lineLimit(2)
                    Spacer()
                }
                                RouteMapView(polyline: nav.routePolyline, destination: nav.destinationCoordinate)
                    .frame(height: 220).cornerRadius(24)
                VStack(spacing: 10) {
                    Image(systemName: nav.isNavigating ? "arrow.triangle.turn.up.right.diamond.fill" : "map.fill")
                        .font(.system(size: 44)).foregroundColor(.green)
                    if !nav.distanceText.isEmpty {
                        Text(nav.distanceText).font(.system(size: 42, weight: .bold)).foregroundColor(.white)
                    }
                    Text(nav.instruction).font(.title3.bold()).foregroundColor(.white).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(24)
                .background(Color.white.opacity(0.10)).cornerRadius(24)

                HStack {
                    stat(label: "ETA", value: nav.etaText)
                    Divider().frame(height: 36).background(Color.white.opacity(0.3))
                    stat(label: "Sisa jarak", value: nav.remainingText)
                    Divider().frame(height: 36).background(Color.white.opacity(0.3))
                    stat(label: "km/jam", value: nav.speedText)
                }
                .padding(16).background(Color.white.opacity(0.10)).cornerRadius(20)

                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundColor(.white.opacity(0.6))
                    TextField("Nama tempat / tempel link GMaps", text: $nav.destination)
                        .foregroundColor(.white).autocorrectionDisabled().textInputAutocapitalization(.never)
                    Button { nav.pasteFromClipboard() } label: {
                        Image(systemName: "doc.on.clipboard.fill").foregroundColor(.green)
                    }
                }
                .padding(16).background(Color.white.opacity(0.12)).cornerRadius(16)
                                Toggle(isOn: $nav.isMotorMode) {
                    Label("Mode Motor (hindari tol)", systemImage: "motorcycle.fill").foregroundColor(.white)
                }.tint(.green).padding(16).background(Color.white.opacity(0.12)).cornerRadius(16)

                Text("Tips: cari di Google Maps > Bagikan > Salin link > pencet ikon tempel")
                    .font(.caption).foregroundColor(.white.opacity(0.6)).multilineTextAlignment(.center)

                if nav.isNavigating {
                    Button { nav.stopNavigation() } label: {
                        Label("Berhenti", systemImage: "stop.circle.fill").font(.headline)
                            .frame(maxWidth: .infinity).padding(18)
                            .background(Color.red).foregroundColor(.white).cornerRadius(18)
                    }
                } else {
                    Button { nav.startNavigation() } label: {
                        Label("Mulai Navigasi", systemImage: "play.circle.fill").font(.headline)
                            .frame(maxWidth: .infinity).padding(18)
                            .background(Color.green).foregroundColor(.black).cornerRadius(18)
                    }
                }
                Spacer()
                        }.padding(20) }
        }.preferredColorScheme(.dark)
    }

    private func stat(label: String, value: String) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.title3.bold()).foregroundColor(.white)
            Text(label).font(.caption).foregroundColor(.white.opacity(0.65))
        }.frame(maxWidth: .infinity)
    }
}

struct RouteMapView: UIViewRepresentable {
    var polyline: MKPolyline?
    var destination: CLLocationCoordinate2D?
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        map.userTrackingMode = .follow
        return map
    }
    func updateUIView(_ map: MKMapView, context: Context) {
        if map.overlays.compactMap({ $0 as? MKPolyline }).first !== polyline {
            map.removeOverlays(map.overlays)
            if let polyline { map.addOverlay(polyline) }
        }
        let pins = map.annotations.compactMap { $0 as? MKPointAnnotation }
        if pins.first?.coordinate.latitude != destination?.latitude {
            map.removeAnnotations(pins)
            if let destination {
                let pin = MKPointAnnotation()
                pin.coordinate = destination
                map.addAnnotation(pin)
            }
        }
    }
    final class Coordinator: NSObject, MKMapViewDelegate {
        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let line = overlay as? MKPolyline else { return MKOverlayRenderer(overlay: overlay) }
            let r = MKPolylineRenderer(polyline: line)
            r.strokeColor = .systemGreen
            r.lineWidth = 6
            return r
        }
    }
}
