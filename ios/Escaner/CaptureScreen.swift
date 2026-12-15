import SwiftUI
import ARKit
import SceneKit
import ImageIO
import CoreImage

/// Captura "literal": ARKit (LiDAR) arma la malla mientras se guardan fotos clave de la cámara;
/// al terminar, los colores de las fotos se hornean sobre la malla y se guarda un USDZ texturizado.
final class CaptureModel: NSObject, ObservableObject, ARSessionDelegate, ARSCNViewDelegate {
    enum Phase { case idle, scanning, baking, done }

    @Published var phase: Phase = .idle
    @Published var status = "Pulsa «Empezar» y camina despacio por la habitación."
    @Published var keyframeCount = 0
    @Published var meshCount = 0
    @Published var progress = 0.0

    private weak var scnView: ARSCNView?
    private var keyframes: [Keyframe] = []
    private var lastPose: simd_float4x4?
    private var busy = false
    private var frameTick = 0
    private let queue = DispatchQueue(label: "keyframes")
    private let ciContext = CIContext()
    private let maxKeyframes = 300

    var isSupported: Bool { ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) }

    func attach(_ view: ARSCNView) {
        scnView = view
        view.delegate = self
        view.session.delegate = self
        view.automaticallyUpdatesLighting = false
    }

    private func config() -> ARWorldTrackingConfiguration {
        let c = ARWorldTrackingConfiguration()
        c.sceneReconstruction = .mesh
        return c
    }

    func runSession() {
        guard isSupported else { return }
        scnView?.session.run(config())
    }

    func pauseIfIdle() { if phase == .idle || phase == .done { scnView?.session.pause() } }

    func startScanning() {
        keyframes = []; lastPose = nil; keyframeCount = 0
        scnView?.session.run(config(), options: [.resetTracking, .removeExistingAnchors])
        phase = .scanning
        status = "Grabando… camina despacio y apunta a paredes, techo, piso y muebles."
    }

    func reset() { phase = .idle; status = "Listo para una nueva captura."; progress = 0; runSession() }

    // MARK: - fotos clave

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        frameTick += 1
        if frameTick % 20 == 0 {
            let n = frame.anchors.filter { $0 is ARMeshAnchor }.count
            DispatchQueue.main.async { self.meshCount = n }
        }
        guard phase == .scanning, !busy, keyframes.count < maxKeyframes,
              case .normal = frame.camera.trackingState else { return }

        let T = frame.camera.transform
        if let last = lastPose {
            let d = simd_distance(SIMD3(T.columns.3.x, T.columns.3.y, T.columns.3.z),
                                  SIMD3(last.columns.3.x, last.columns.3.y, last.columns.3.z))
            let f1 = SIMD3(T.columns.2.x, T.columns.2.y, T.columns.2.z)
            let f0 = SIMD3(last.columns.2.x, last.columns.2.y, last.columns.2.z)
            let angle = acos(max(-1, min(1, simd_dot(f1, f0))))
            if d < 0.15 && angle < 0.14 { return }     // ~0.15 m o ~8°
        }
        lastPose = T
        busy = true
        let pb = frame.capturedImage
        let K = frame.camera.intrinsics
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.busy = false }
            let ci = CIImage(cvPixelBuffer: pb)
            let s = min(1, 1600 / ci.extent.width)
            let scaled = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let opts: [CIImageRepresentationOption: Any] = [
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.8
            ]
            guard let data = self.ciContext.jpegRepresentation(
                of: scaled, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: opts) else { return }
            let kf = Keyframe(jpeg: data, transform: T,
                              fx: K[0][0] * Float(s), fy: K[1][1] * Float(s),
                              cx: K[2][0] * Float(s), cy: K[2][1] * Float(s),
                              width: Int(scaled.extent.width.rounded()), height: Int(scaled.extent.height.rounded()))
            DispatchQueue.main.async {
                self.keyframes.append(kf)
                self.keyframeCount = self.keyframes.count
            }
        }
    }

    // MARK: - malla en pantalla (vista previa en líneas)

    private static func wire(_ g: ARMeshGeometry) -> SCNGeometry {
        let vs = g.vertices
        let src = SCNGeometrySource(buffer: vs.buffer, vertexFormat: vs.format, semantic: .vertex,
                                    vertexCount: vs.count, dataOffset: vs.offset, dataStride: vs.stride)
        let f = g.faces
        let data = Data(bytesNoCopy: f.buffer.contents(), count: f.buffer.length, deallocator: .none)
        let el = SCNGeometryElement(data: data, primitiveType: .triangles, primitiveCount: f.count,
                                    bytesPerIndex: f.bytesPerIndex)
        let geo = SCNGeometry(sources: [src], elements: [el])
        let m = SCNMaterial()
        m.fillMode = .lines
        m.diffuse.contents = UIColor.cyan.withAlphaComponent(0.55)
        m.lightingModel = .constant
        geo.materials = [m]
        return geo
    }

    func renderer(_ renderer: SCNSceneRenderer, nodeFor anchor: ARAnchor) -> SCNNode? {
        guard let a = anchor as? ARMeshAnchor else { return nil }
        return SCNNode(geometry: Self.wire(a.geometry))
    }

    func renderer(_ renderer: SCNSceneRenderer, didUpdate node: SCNNode, for anchor: ARAnchor) {
        if let a = anchor as? ARMeshAnchor { node.geometry = Self.wire(a.geometry) }
    }

    // MARK: - terminar y hornear

    func finish(store: HouseStore) {
        guard let view = scnView, let frame = view.session.currentFrame else { return }
        let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        guard !anchors.isEmpty, keyframes.count >= 8 else {
            status = "Muy poco material (\(keyframes.count) fotos). Sigue grabando un poco más."
            return
        }
        let kfs = keyframes
        let t0 = kfs[0].transform.columns.3
        let start = SIMD3<Float>(t0.x, t0.y, t0.z)
        phase = .baking; progress = 0
        status = "Procesando… no cierres la app."
        view.session.pause()

        DispatchQueue.global(qos: .userInitiated).async {
            let raw = Baker.extractMesh(anchors)
            let node = Baker.bake(mesh: raw, keyframes: kfs, start: start) { p in
                DispatchQueue.main.async { self.progress = p }
            }
            guard let node else {
                DispatchQueue.main.async { self.phase = .idle; self.status = "No se pudo procesar la captura." }
                return
            }
            let scene = SCNScene()
            scene.rootNode.addChildNode(node)
            store.clear(prefix: "Real_")
            let url = store.realURL
            try? FileManager.default.removeItem(at: url)
            let ok = scene.write(to: url, options: nil, delegate: nil, progressHandler: nil)
            DispatchQueue.main.async {
                if ok {
                    store.didSave()
                    self.phase = .done
                    self.status = "Listo: \(raw.triangleCount) triángulos con \(kfs.count) fotos."
                } else {
                    self.phase = .idle
                    self.status = "No se pudo guardar el modelo."
                }
            }
        }
    }
}

struct CaptureScreen: View {
    @EnvironmentObject var store: HouseStore
    @StateObject private var model = CaptureModel()

    var body: some View {
        if !model.isSupported {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                Text("Este iPhone no tiene LiDAR (se necesita un modelo Pro).").multilineTextAlignment(.center)
            }.padding()
        } else {
            ZStack(alignment: .bottom) {
                ARRepresentable(model: model).ignoresSafeArea()
                VStack(spacing: 10) {
                    Text(model.status).font(.footnote).multilineTextAlignment(.center).padding(8)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    if model.phase == .scanning {
                        Text("Fotos: \(model.keyframeCount)   ·   Malla: \(model.meshCount)")
                            .font(.caption).padding(6)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    switch model.phase {
                    case .idle:
                        Button("Empezar captura") { model.startScanning() }
                            .buttonStyle(.borderedProminent)
                    case .scanning:
                        Button("Terminar y procesar") { model.finish(store: store) }
                            .buttonStyle(.borderedProminent).tint(.green)
                    case .baking:
                        ProgressView(value: model.progress).frame(width: 220)
                    case .done:
                        HStack {
                            Button("Ver recorrido") { store.tab = 2 }.buttonStyle(.borderedProminent).tint(.orange)
                            Button("Nueva captura") { model.reset() }.buttonStyle(.bordered)
                        }
                    }
                }.padding(.bottom, 24)
            }
            .onAppear { model.runSession() }
            .onDisappear { model.pauseIfIdle() }
        }
    }
}

struct ARRepresentable: UIViewRepresentable {
    let model: CaptureModel
    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView(frame: .zero)
        model.attach(v)
        return v
    }
    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}
