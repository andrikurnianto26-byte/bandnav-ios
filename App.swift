import SwiftUI
import MapKit
import CoreLocation
import UserNotifications
import UIKit

@main
struct BandNavApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class NavManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var status = "Menunggu lokasi..."
    @Published var instruction = "-"
    @Published var destination = ""

    private let locationManager = CLLocationManager()
    private var currentLocation: CLLocation?
    private var steps: [MKRoute.Step] = []
    private var stepIndex = 0
    private var navigating = false

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 10
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.requestAlwaysAuthorization()
        locationManager.startUpdatingLocation()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        currentLocation = loc
        if !navigating {
            status = "Lokasi OK, masukkan tujuan"
        }
        checkStepProgress(location: loc)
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

        if input.contains("http") {
            resolveGoogleMapsLink(input)
        } else if let coord = parseCoordinate(from: input) {
            calculateRoute(to: coord, name: "Tujuan")
        } else {
            searchPlace(name: input)
        }
    }

    func stopNavigation() {
        navigating = false
        steps = []
        stepIndex = 0
        instruction = "-"
        status = "Lokasi OK, masukkan tujuan"
    }

    private func resolveGoogleMapsLink(_ link: String) {
        guard let url = URL(string: link) else {
            status = "Link tidak valid"
            return
        }
        Task {
            do {
                let (_, response) = try await URLSession.shared.data(from: url)
                let finalURL = response.url?.absoluteString ?? link
                await MainActor.run {
                    if let coord = self.parseCoordinate(from: finalURL) {
                        self.calculateRoute(to: coord, name: "Tujuan dari GMaps")
                    } else if let name = self.extractQueryName(from: finalURL) {
                        self.searchPlace(name: name)
                    } else {
                        self.status = "Koordinat tidak ketemu di link itu"
                    }
                }
            } catch {
                await MainActor.run {
                    self.status = "Gagal buka link: \(error.localizedDescription)"
                }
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
               let lat = Double(decoded[latRange]),
               let lng = Double(decoded[lngRange]),
               abs(lat) <= 90, abs(lng) <= 180 {
                return CLLocationCoordinate2D(latitude: lat, longitude: lng)
            }
        }
        return nil
    }

    private func extractQueryName(from text: String) -> String? {
        guard let components = URLComponents(string: text),
              let item = components.queryItems?.first(where: { ["q", "query", "destination"].contains($0.name) }),
              let value = item.value, !value.isEmpty else { return nil }
        return value
    }

    private func searchPlace(name: String) {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = name
        if let loc = currentLocation {
            request.region = MKCoordinateRegion(center: loc.coordinate,
                                                latitudinalMeters: 50000,
                                                longitudinalMeters: 50000)
        }
        MKLocalSearch(request: request).start { [weak self] response, _ in
            guard let self else { return }
            guard let item = response?.mapItems.first else {
                self.status = "Alamat tidak ditemukan, coba tempel link GMaps"
                return
            }
            self.calculateRoute(to: item.placemark.coordinate, name: item.name ?? name)
        }
    }

    private func calculateRoute(to coordinate: CLLocationCoordinate2D, name: String) {
        guard let loc = currentLocation else { return }
        let source = MKMapItem(placemark: MKPlacemark(coordinate: loc.coordinate))
        let dest = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        dest.name = name

        let request = MKDirections.Request()
        request.source = source
        request.destination = dest
        request.transportType = .automobile

        MKDirections(request: request).calculate { [weak self] response, error in
            guard let self else { return }
            guard let route = response?.routes.first else {
                self.status = "Rute gagal: \(error?.localizedDescription ?? "tidak diketahui")"
                return
            }
            self.steps = route.steps.filter { !$0.instructions.isEmpty }
            self.stepIndex = 0
            self.navigating = true
            self.status = "Navigasi jalan: \(name)"
            self.showCurrentStep()
        }
    }

    private func checkStepProgress(location: CLLocation) {
        guard navigating, stepIndex < steps.count else { return }
        let stepCoord = steps[stepIndex].polyline.coordinate
        let stepLoc = CLLocation(latitude: stepCoord.latitude, longitude: stepCoord.longitude)
        if location.distance(from: stepLoc) < 30, stepIndex + 1 < steps.count {
            stepIndex += 1
            showCurrentStep()
        }
    }

    private func showCurrentStep() {
        guard stepIndex < steps.count else {
            instruction = "Sampai tujuan"
            sendNotification("Sampai tujuan")
            return
        }
        instruction = steps[stepIndex].instructions
        sendNotification(instruction)
    }

    private func sendNotification(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = "BandNav"
        content.body = text
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content,
                                            trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

struct ContentView: View {
    @StateObject private var nav = NavManager()

    var body: some View {
        VStack(spacing: 16) {
            Text("BandNav").font(.largeTitle).bold()
            Text(nav.status).multilineTextAlignment(.center)
            Text(nav.instruction)
                .font(.title3).bold()
                .multilineTextAlignment(.center)

            TextField("Nama tempat / tempel link GMaps", text: $nav.destination)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()

            HStack {
                Button("Tempel") { nav.pasteFromClipboard() }
                    .buttonStyle(.bordered)
                Button("Mulai Navigasi") { nav.startNavigation() }
                    .buttonStyle(.borderedProminent)
                Button("Berhenti") { nav.stopNavigation() }
                    .buttonStyle(.bordered)
            }
            Spacer()
        }
        .padding()
    }
}
