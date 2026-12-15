import SwiftUI
import RoomPlan

/// Estado del escaneo. Cada habitación se escanea por separado y al final
/// se unen todas en una sola estructura (casa completa).
@MainActor
final class ScanModel: ObservableObject {
    @Published var isScanning = false
    @Published var rooms: [CapturedRoom] = []
    @Published var status = "Pulsa «Escanear habitación» y camina despacio apuntando a paredes y muebles."
    @Published var isSaving = false
    weak var controller: ScanViewController?

    func start() { status = "Escaneando… recorre la habitación."; isScanning = true; controller?.start() }
    func finishRoom() { status = "Procesando habitación…"; controller?.stop() }

    func roomDone(_ room: CapturedRoom, error: Error?) {
        isScanning = false
        if let error { status = "Error: \(error.localizedDescription)"; return }
        rooms.append(room)
        status = "Habitaciones escaneadas: \(rooms.count). Escanea otra o guarda la casa."
    }

    func saveHouse(to url: URL) async -> Bool {
        guard !rooms.isEmpty else { return false }
        isSaving = true; defer { isSaving = false }
        do {
            let builder = StructureBuilder(options: [.beautifyObjects])
            let structure = try await builder.capturedStructure(from: rooms)
            try? FileManager.default.removeItem(at: url)
            try structure.export(to: url, exportOptions: .parametric)
            status = "Casa guardada. Ve a la pestaña «Recorrer»."
            return true
        } catch {
            status = "No se pudo unir/guardar: \(error.localizedDescription)"
            return false
        }
    }

    func reset() { rooms = []; status = "Listo para empezar de nuevo." }
}

struct ScanScreen: View {
    @EnvironmentObject var store: HouseStore
    @StateObject private var model = ScanModel()

    var body: some View {
        if !RoomCaptureSession.isSupported {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                Text("Este dispositivo no tiene LiDAR / no soporta RoomPlan.\nNecesitas un iPhone Pro (12 Pro o posterior).")
                    .multilineTextAlignment(.center)
            }.padding()
        } else {
            ZStack(alignment: .bottom) {
                ScanRepresentable(model: model).ignoresSafeArea()
                VStack(spacing: 10) {
                    Text(model.status).font(.footnote).padding(8)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    HStack {
                        if model.isScanning {
                            Button("Terminar habitación") { model.finishRoom() }
                                .buttonStyle(.borderedProminent).tint(.green)
                        } else {
                            Button("Escanear habitación") { model.start() }
                                .buttonStyle(.borderedProminent)
                            if !model.rooms.isEmpty {
                                Button(model.isSaving ? "Guardando…" : "Guardar casa (\(model.rooms.count))") {
                                    Task { if await model.saveHouse(to: store.url) { store.didSave() } }
                                }
                                .buttonStyle(.borderedProminent).tint(.orange).disabled(model.isSaving)
                                Button("Borrar", role: .destructive) { model.reset() }.buttonStyle(.bordered)
                            }
                        }
                    }
                }.padding(.bottom, 24)
            }
        }
    }
}

// MARK: - RoomCaptureView dentro de SwiftUI

struct ScanRepresentable: UIViewControllerRepresentable {
    let model: ScanModel
    func makeUIViewController(context: Context) -> ScanViewController {
        let vc = ScanViewController(); vc.model = model; model.controller = vc; return vc
    }
    func updateUIViewController(_ vc: ScanViewController, context: Context) {}
}

final class ScanViewController: UIViewController, RoomCaptureViewDelegate {
    weak var model: ScanModel?
    private var captureView: RoomCaptureView!

    override func viewDidLoad() {
        super.viewDidLoad()
        captureView = RoomCaptureView(frame: view.bounds)
        captureView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        captureView.delegate = self
        view.addSubview(captureView)
    }

    func start() { captureView.captureSession.run(configuration: RoomCaptureSession.Configuration()) }
    // pauseARSession: false mantiene el mapa del mundo para alinear habitaciones entre sí
    func stop() { captureView.captureSession.stop(pauseARSession: false) }

    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool { true }
    func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
        Task { @MainActor in model?.roomDone(processedResult, error: error) }
    }
}
