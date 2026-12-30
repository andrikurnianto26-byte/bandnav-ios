import SwiftUI
import UserNotifications

@main
struct BandNavApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @State private var status = "Belum dites"

    var body: some View {
        VStack(spacing: 24) {
            Text("BandNav Tes")
                .font(.largeTitle).bold()
            Text(status)
                .foregroundColor(.gray)
            Button("➡️ Tes Belok Kanan 300 m") {
                kirim(judul: "➡️ 300 m", isi: "BELOK KANAN · Jl. Merdeka")
            }
            Button("⬅️ Tes Belok Kiri 100 m") {
                kirim(judul: "⬅️ 100 m", isi: "BELOK KIRI · Jl. Sudirman")
            }
            Button("⬆️ Tes Lurus 500 m") {
                kirim(judul: "⬆️ 500 m", isi: "LURUS · Jl. Asia Afrika")
            }
            Text("Tekan tombol, langsung kunci layar iPhone. Notif muncul 10 detik kemudian, cek di Band.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
        }
        .padding()
        .onAppear {
            UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound]) { ok, _ in
                    DispatchQueue.main.async {
                        status = ok ? "Izin notif OK, siap tes" : "Izin notif ditolak"
                    }
                }
        }
    }

    func kirim(judul: String, isi: String) {
        let c = UNMutableNotificationContent()
        c.title = judul
        c.body = isi
        c.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 10, repeats: false)
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: trigger)
        UNUserNotificationCenter.current().add(req)
        status = "Notif dikirim, kunci layar sekarang"
    }
}
