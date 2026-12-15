import SwiftUI

@main
struct EscanerApp: App {
    @StateObject private var store = HouseStore()
    var body: some Scene {
        WindowGroup {
            TabView {
                ScanScreen().tabItem { Label("Escanear", systemImage: "camera.viewfinder") }
                WalkScreen().tabItem { Label("Recorrer", systemImage: "figure.walk") }
            }
            .environmentObject(store)
        }
    }
}

/// Guarda/lee el modelo USDZ de la casa en Documents.
final class HouseStore: ObservableObject {
    let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Casa.usdz")
    @Published var hasModel: Bool
    @Published var version = 0   // sube cada vez que se guarda un modelo nuevo

    init() { hasModel = FileManager.default.fileExists(atPath: url.path) }

    func didSave() { hasModel = true; version += 1 }
}
