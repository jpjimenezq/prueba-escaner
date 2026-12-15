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
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    @Published var urls: [URL] = []   // Casa_0.usdz, Casa_1.usdz, …
    @Published var version = 0        // sube cada vez que se guarda un modelo nuevo
    var hasModel: Bool { !urls.isEmpty }

    init() { refresh() }

    func url(_ i: Int) -> URL { dir.appendingPathComponent("Casa_\(i).usdz") }

    private func files() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("Casa_") && $0.pathExtension == "usdz" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    func clear() { files().forEach { try? FileManager.default.removeItem(at: $0) } }
    func refresh() { urls = files() }
    func didSave() { refresh(); version += 1 }
}
