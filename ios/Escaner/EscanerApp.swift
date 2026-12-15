import SwiftUI

@main
struct EscanerApp: App {
    @StateObject private var store = HouseStore()
    @StateObject private var panos = PanoStore()
    var body: some Scene {
        WindowGroup {
            TabView(selection: $store.tab) {
                PanoScreen().tag(3).tabItem { Label("360°", systemImage: "globe") }
                CaptureScreen().tag(0).tabItem { Label("Capturar", systemImage: "camera.viewfinder") }
                ScanScreen().tag(1).tabItem { Label("Planos", systemImage: "square.split.bottomrightquarter") }
                WalkScreen().tag(2).tabItem { Label("Recorrer", systemImage: "figure.walk") }
            }
            .environmentObject(store)
            .environmentObject(panos)
        }
    }
}

/// Guarda/lee los modelos de la casa en Documents:
///  - Real_0.usdz  -> captura fotorrealista (pestaña Capturar)
///  - Casa_N.usdz  -> habitaciones de RoomPlan (pestaña Planos)
/// El recorrido usa la captura real si existe; si no, los planos.
final class HouseStore: ObservableObject {
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    @Published var urls: [URL] = []
    @Published var version = 0        // sube cada vez que se guarda un modelo nuevo
    @Published var tab = 0            // pestaña seleccionada
    var hasModel: Bool { !urls.isEmpty }

    init() { refresh() }

    func url(_ i: Int) -> URL { dir.appendingPathComponent("Casa_\(i).usdz") }
    var realURL: URL { dir.appendingPathComponent("Real_0.usdz") }

    private func files(_ prefix: String) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "usdz" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    func clear(prefix: String = "Casa_") { files(prefix).forEach { try? FileManager.default.removeItem(at: $0) } }
    func refresh() {
        let real = files("Real_")
        urls = real.isEmpty ? files("Casa_") : real
    }
    func didSave() { refresh(); version += 1 }
}
