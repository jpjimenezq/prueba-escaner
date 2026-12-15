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
        if let error {
            status = "No se pudo escanear (\(error.localizedDescription)). Mueve el teléfono despacio, con buena luz y sin tapar la cámara; intenta de nuevo."
            return
        }
        rooms.append(room)
        status = "Habitaciones escaneadas: \(rooms.count). Escanea otra o guarda la casa."
    }

    func saveHouse(store: HouseStore) async -> Bool {
        guard !rooms.isEmpty else { return false }
        isSaving = true; defer { isSaving = false }
        store.clear()
        do {
            // Con varias habitaciones intentamos unirlas en una sola estructura.
            if rooms.count > 1,
               let structure = try? await StructureBuilder(options: [.beautifyObjects]).capturedStructure(from: rooms) {
                try structure.export(to: store.url(0), exportOptions: .parametric)
                status = "Casa unida y guardada. Ve a la pestaña «Recorrer»."
            } else {
                // Una sola habitación, o la unión falló: se guarda cada una por separado.
                for (i, room) in rooms.enumerated() {
                    try room.export(to: store.url(i), exportOptions: .parametric)
                }
                status = rooms.count > 1
                    ? "No se pudieron unir; guardé \(rooms.count) habitaciones por separado. Ve a «Recorrer»."
                    : "Habitación guardada. Ve a la pestaña «Recorrer»."
            }
            return true
        } catch {
            status = "No se pudo guardar: \(error.localizedDescription)"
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
                                    Task { if await model.saveHouse(store: store) { store.didSave() } }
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
