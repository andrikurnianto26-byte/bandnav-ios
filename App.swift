import SwiftUI
import UserNotifications
import CoreLocation
import MapKit

@main
struct BandNavApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

class Nav: NSObject, ObservableObject, CLLocationManagerDelegate {
    let mgr = CLLocationManager()
    @Published var status = "Mencari lokasi..."
    @Published var instruction = "-"
    @Published var navigating = false
    var here: CLLocation?
    var ends: [CLLocationCoordinate2D] = []
    var texts: [String] = []
    var idx = 0
    var warned = false

    override init() {
        super.init()
        mgr.delegate = self
        mgr.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        mgr.distanceFilter = 10
        mgr.activityType = .automotiveNavigation
        mgr.pausesLocationUpdatesAutomatically = false
        mgr.requestAlwaysAuthorization()
        mgr.startUpdatingLocation()
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let loc = locs.last else { return }
        here = loc
        if !navigating { status = "Lokasi OK, masukkan tujuan" }
        check(loc)
    }

    func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        let t = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: t))
    }

    func start(to query: String) {
        guard let here = here else { status = "Lokasi belum dapat"; return }
        status = "Mencari \(query)..."
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = query
        req.region = MKCoordinateRegion(center: here.coordinate,
            latitudinalMeters: 50000, longitudinalMeters: 50000)
        MKLocalSearch(request: req).start { res, _ in
            guard let item = res?.mapItems.first else {
                DispatchQueue.main.async { self.status = "Tujuan tidak ketemu" }; return
            }
            let dir = MKDirections.Request()
            dir.source = MKMapItem(placemark: MKPlacemark(coordinate: here.coordinate))
            dir.destination = item
            dir.transportType = .automobile
            MKDirections(request: dir).calculate { resp, _ in
                DispatchQueue.main.async {
                    guard let route = resp?.routes.first else {
                        self.status = "Rute tidak ketemu"; return
                    }
                    let steps = route.steps.filter { !$0.instructions.isEmpty }
                    self.texts = steps.map { $0.instructions }
                    self.ends = steps.map {
                        $0.polyline.points()[$0.polyline.pointCount - 1].coordinate
                    }
                    self.idx = 0; self.warned = false; self.navigating = true
                    self.mgr.allowsBackgroundLocationUpdates = true
                    self.instruction = self.texts.first ?? "-"
                    self.status = "Navigasi jalan: \(item.name ?? query)"
                    self.notify("BandNav", "Mulai: \(self.instruction)")
                }
            }
        }
    }

    func check(_ loc: CLLocation) {
        guard navigating, idx < ends.count else { return }
        let target = CLLocation(latitude: ends[idx].latitude, longitude: ends[idx].longitude)
        let d = loc.distance(from: target)
        let next = idx + 1 < texts.count ? texts[idx + 1] : "Sudah sampai tujuan"
        instruction = "\(Int(d)) m lagi: \(next)"
        if d < 300 && !warned {
            warned = true
            notify("BandNav", "300 m lagi, \(next)")
        }
        if d < 60 {
            notify("BandNav", "Sekarang, \(next)")
            idx += 1; warned = false
            if idx >= ends.count {
                navigating = false
                status = "Sampai tujuan"
                notify("BandNav", "Sudah sampai tujuan")
            }
        }
    }

    func stop() {
        navigating = false
        mgr.allowsBackgroundLocationUpdates = false
        status = "Navigasi berhenti"
        instruction = "-"
    }
}

struct ContentView: View {
    @StateObject var nav = Nav()
    @State var dest = ""
    var body: some View {
        VStack(spacing: 16) {
            Text("BandNav").font(.largeTitle).bold()
            Text(nav.status).multilineTextAlignment(.center)
            Text(nav.instruction).font(.headline)
                .multilineTextAlignment(.center)
            TextField("Tujuan, misal: Alun-alun Bandung", text: $dest)
                .textFieldStyle(.roundedBorder)
            Button("Mulai Navigasi") { nav.start(to: dest) }
                .buttonStyle(.borderedProminent)
                .disabled(dest.isEmpty)
            if nav.navigating {
                Button("Berhenti") { nav.stop() }
                    .buttonStyle(.bordered)
            }
            Divider()
            Button("Tes Belok Kanan 300 m") {
                nav.notify("BandNav", "300 m lagi belok kanan")
            }
            Button("Tes Belok Kiri 100 m") {
                nav.notify("BandNav", "100 m lagi belok kiri")
            }
            Button("Tes Lurus") {
                nav.notify("BandNav", "Lurus terus")
            }
        }
        .padding()
        .onAppear {
            UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        }
    }
}
