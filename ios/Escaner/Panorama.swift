import SwiftUI
import ARKit
import SceneKit
import ImageIO
import CoreImage
import UIKit
import simd

// MARK: - Almacén de puntos 360°

/// Un punto donde te paraste a tomar el panorama. x,y,z = posición en el mundo de ARKit (metros).
struct PanoSpot: Codable, Identifiable {
    var id: String
    var x: Float, y: Float, z: Float
}

final class PanoStore: ObservableObject {
    private let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    @Published var spots: [PanoSpot] = []

    private var indexURL: URL { dir.appendingPathComponent("panos.json") }
    func imageURL(_ id: String) -> URL { dir.appendingPathComponent("Pano_\(id).jpg") }

    init() {
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([PanoSpot].self, from: data) {
            spots = list.filter { FileManager.default.fileExists(atPath: imageURL($0.id).path) }
        }
    }

    private func saveIndex() {
        if let data = try? JSONEncoder().encode(spots) { try? data.write(to: indexURL) }
    }

    func add(_ spot: PanoSpot, jpeg: Data) {
        try? jpeg.write(to: imageURL(spot.id))
        spots.append(spot)
        saveIndex()
    }

    func removeAll() {
        for s in spots { try? FileManager.default.removeItem(at: imageURL(s.id)) }
        spots = []
        saveIndex()
    }
}

// MARK: - Unión de las fotos en una imagen 360° (equirectangular)

enum PanoBuilder {
    private struct Cam {
        let inv: simd_float4x4          // mundo -> cámara
        let fx: Float, fy: Float, cx: Float, cy: Float
        let w: Int, h: Int
        let gain: Float                 // corrección de exposición
    }

    /// Para cada dirección de la esfera mezcla (con pesos suaves) las fotos que la ven.
    static func build(shots: [Keyframe], progress: @escaping (Double) -> Void) -> UIImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue
        let lumas = shots.map { Baker.meanLuma($0.jpeg) }
        let mean = max(1, lumas.reduce(0, +) / Float(max(1, lumas.count)))

        var cams: [Cam] = []
        var pixs: [[UInt8]] = []
        for (n, k) in shots.enumerated() {
            guard let cg = UIImage(data: k.jpeg)?.cgImage else { continue }
            let w = cg.width, h = cg.height
            var pix = [UInt8](repeating: 0, count: w * h * 4)
            pix.withUnsafeMutableBytes { raw in
                if let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                       bytesPerRow: w * 4, space: cs, bitmapInfo: bitmap) {
                    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            let sx = Float(w) / Float(k.width), sy = Float(h) / Float(k.height)
            let gain = min(1.4, max(0.7, mean / lumas[n]))
            cams.append(Cam(inv: k.transform.inverse, fx: k.fx * sx, fy: k.fy * sy, cx: k.cx * sx, cy: k.cy * sy,
                            w: w, h: h, gain: gain))
            pixs.append(pix)
            progress(0.1 * Double(n + 1) / Double(shots.count))
        }
        guard !cams.isEmpty else { return nil }

        let W = 6144, H = 3072
        var out = [UInt8](repeating: UInt8(min(255, mean * 0.6)), count: W * H * 4)
        for i in stride(from: 3, to: out.count, by: 4) { out[i] = 255 }
        let camsF = cams, pixsF = pixs
        let lock = NSLock()
        let finished = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        finished.pointee = 0
        defer { finished.deallocate() }

        out.withUnsafeMutableBufferPointer { buf in
            let base = buf.baseAddress!
            DispatchQueue.concurrentPerform(iterations: H) { y in
                let lat = Float.pi / 2 - (Float(y) + 0.5) / Float(H) * Float.pi
                let cl = cos(lat), sl = sin(lat)
                for x in 0..<W {
                    let lon = (Float(x) + 0.5) / Float(W) * 2 * Float.pi - Float.pi
                    let d = SIMD4<Float>(cl * sin(lon), sl, -cl * cos(lon), 0)
                    var acc = SIMD3<Float>(0, 0, 0)
                    var wsum: Float = 0
                    for i in 0..<camsF.count {
                        let dc = camsF[i].inv * d
                        let z = -dc.z
                        if z <= 0.05 { continue }
                        let u = camsF[i].fx * dc.x / z + camsF[i].cx
                        let v = camsF[i].cy - camsF[i].fy * dc.y / z
                        let cw = Float(camsF[i].w), ch = Float(camsF[i].h)
                        if u < 2 || v < 2 || u > cw - 3 || v > ch - 3 { continue }
                        // peso: 0 en el borde de la foto, sube suave hacia adentro, y favorece el centro óptico
                        let edge = min(min(u, cw - u) / cw, min(v, ch - v) / ch)
                        let wgt = min(1, edge / 0.1) * z * z * z
                        if wgt <= 0 { continue }
                        let x0 = Int(u), y0 = Int(v)
                        let fx = u - Float(x0), fy = v - Float(y0)
                        let sw = camsF[i].w
                        pixsF[i].withUnsafeBufferPointer { src in
                            for ch3 in 0..<3 {
                                let c00 = Float(src[(y0 * sw + x0) * 4 + ch3])
                                let c10 = Float(src[(y0 * sw + x0 + 1) * 4 + ch3])
                                let c01 = Float(src[((y0 + 1) * sw + x0) * 4 + ch3])
                                let c11 = Float(src[((y0 + 1) * sw + x0 + 1) * 4 + ch3])
                                let top = c00 + (c10 - c00) * fx, bot = c01 + (c11 - c01) * fx
                                acc[ch3] += (top + (bot - top) * fy) * camsF[i].gain * wgt
                            }
                        }
                        wsum += wgt
                    }
                    if wsum > 0 {
                        let o = (y * W + x) * 4
                        base[o] = UInt8(max(0, min(255, acc.x / wsum)))
                        base[o + 1] = UInt8(max(0, min(255, acc.y / wsum)))
                        base[o + 2] = UInt8(max(0, min(255, acc.z / wsum)))
                    }
                }
                lock.lock()
                finished.pointee += 1
                let f = finished.pointee
                lock.unlock()
                if f % 128 == 0 { progress(0.1 + 0.88 * Double(f) / Double(H)) }
            }
        }

        return out.withUnsafeMutableBytes { raw -> UIImage? in
            guard let ctx = CGContext(data: raw.baseAddress, width: W, height: H, bitsPerComponent: 8,
                                      bytesPerRow: W * 4, space: cs, bitmapInfo: bitmap),
                  let cg = ctx.makeImage() else { return nil }
            return UIImage(cgImage: cg)
        }
    }
}

// MARK: - Captura guiada (puntos en pantalla que se ponen verdes)

final class PanoCaptureModel: NSObject, ObservableObject, ARSessionDelegate {
    enum Phase { case idle, capturing, building }

    @Published var phase: Phase = .idle
    @Published var done = 0
    @Published var total = 0
    @Published var progress = 0.0
    @Published var status = "Párate en un lugar, sostén el celular en vertical y pulsa «Empezar punto»."

    weak var store: PanoStore?
    private weak var scnView: ARSCNView?
    private struct Target { let dir: SIMD3<Float>; let node: SCNNode; var done = false }
    private var targets: [Target] = []
    private var shots: [Keyframe] = []
    private var busy = false
    private let queue = DispatchQueue(label: "pano.shots")
    private let ciContext = CIContext()

    func attach(_ v: ARSCNView) {
        scnView = v
        v.session.delegate = self
        v.autoenablesDefaultLighting = false
    }

    /// Sin opciones de reinicio: al volver conserva el mismo mundo, así los puntos siguen alineados.
    func runSession() { scnView?.session.run(ARWorldTrackingConfiguration()) }
    func pauseSession() { scnView?.session.pause() }

    func startSpot() {
        guard let view = scnView, let frame = view.session.currentFrame,
              case .normal = frame.camera.trackingState else {
            status = "Espera un momento a que la cámara se estabilice."
            return
        }
        clearTargets()
        let T = frame.camera.transform
        let cam = SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let f = -SIMD3<Float>(T.columns.2.x, T.columns.2.y, T.columns.2.z)
        let yaw0 = atan2(f.x, -f.z)

        var dirs: [SIMD3<Float>] = []
        for (pitchDeg, count) in [(Float(0), 9), (Float(50), 7), (Float(-50), 7)] {
            let th = pitchDeg * .pi / 180
            for i in 0..<count {
                let psi = yaw0 + 2 * .pi * Float(i) / Float(count)
                dirs.append(SIMD3<Float>(cos(th) * sin(psi), sin(th), -cos(th) * cos(psi)))
            }
        }
        dirs.append(SIMD3<Float>(0, 1, 0))
        dirs.append(SIMD3<Float>(0, -1, 0))

        targets = dirs.map { d in
            let node = SCNNode(geometry: SCNSphere(radius: 0.06))
            node.position = SCNVector3(cam.x + d.x * 1.5, cam.y + d.y * 1.5, cam.z + d.z * 1.5)
            let m = SCNMaterial()
            m.diffuse.contents = UIColor.white.withAlphaComponent(0.85)
            m.lightingModel = .constant
            node.geometry?.firstMaterial = m
            view.scene.rootNode.addChildNode(node)
            return Target(dir: d, node: node)
        }
        shots = []; done = 0; total = targets.count
        phase = .capturing
        status = "Apunta el centro de la pantalla a cada bolita blanca. Quédate en el mismo lugar y gira sobre tus pies."
    }

    private func clearTargets() {
        targets.forEach { $0.node.removeFromParentNode() }
        targets = []
    }

    func cancel() { clearTargets(); phase = .idle; status = "Cancelado." }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard phase == .capturing, !busy, case .normal = frame.camera.trackingState else { return }
        let T = frame.camera.transform
        let f = -SIMD3<Float>(T.columns.2.x, T.columns.2.y, T.columns.2.z)
        var bi = -1
        var bd = cos(Float(10) * .pi / 180)
        for (i, t) in targets.enumerated() where !t.done {
            let d = simd_dot(f, t.dir)
            if d > bd { bd = d; bi = i }
        }
        guard bi >= 0 else { return }

        targets[bi].done = true
        targets[bi].node.geometry?.firstMaterial?.diffuse.contents = UIColor.green.withAlphaComponent(0.9)
        busy = true
        let pb = frame.capturedImage
        let K = frame.camera.intrinsics
        queue.async { [weak self] in
            guard let self else { return }
            let ci = CIImage(cvPixelBuffer: pb)
            let s = min(1, 1600 / ci.extent.width)
            let scaled = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
            let opts: [CIImageRepresentationOption: Any] = [
                CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.85
            ]
            let data = self.ciContext.jpegRepresentation(of: scaled, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: opts)
            DispatchQueue.main.async {
                if let data {
                    self.shots.append(Keyframe(jpeg: data, transform: T,
                                               fx: K[0][0] * Float(s), fy: K[1][1] * Float(s),
                                               cx: K[2][0] * Float(s), cy: K[2][1] * Float(s),
                                               width: Int(scaled.extent.width.rounded()),
                                               height: Int(scaled.extent.height.rounded())))
                }
                self.done += 1
                self.busy = false
                if self.done >= self.total { self.finish() }
            }
        }
    }

    /// Une las fotos (también se puede llamar antes de completar todas las bolitas).
    func finish() {
        guard phase == .capturing else { return }
        guard shots.count >= 8 else { status = "Faltan fotos: toma al menos 8 (llevas \(shots.count))."; return }
        phase = .building; progress = 0
        status = "Uniendo las fotos en un 360°…"
        clearTargets()
        let captured = shots
        DispatchQueue.global(qos: .userInitiated).async {
            let image = PanoBuilder.build(shots: captured) { p in DispatchQueue.main.async { self.progress = p } }
            guard let image, let jpeg = image.jpegData(compressionQuality: 0.85) else {
                DispatchQueue.main.async { self.phase = .idle; self.status = "No se pudo unir el panorama." }
                return
            }
            var sx: Float = 0, sy: Float = 0, sz: Float = 0
            for k in captured { sx += k.transform.columns.3.x; sy += k.transform.columns.3.y; sz += k.transform.columns.3.z }
            let n = Float(captured.count)
            let spot = PanoSpot(id: String(UUID().uuidString.prefix(8)), x: sx / n, y: sy / n, z: sz / n)
            DispatchQueue.main.async {
                self.store?.add(spot, jpeg: jpeg)
                self.phase = .idle
                self.status = "Punto guardado (\(self.store?.spots.count ?? 1)). Camina a otro lugar y pulsa «Empezar punto», o ve a «Ver»."
            }
        }
    }
}

struct PanoCaptureView: View {
    @EnvironmentObject var panos: PanoStore
    @StateObject private var model = PanoCaptureModel()

    var body: some View {
        ZStack(alignment: .bottom) {
            PanoARView(model: model).ignoresSafeArea()
            VStack(spacing: 10) {
                Text(model.status).font(.footnote).multilineTextAlignment(.center).padding(8)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                switch model.phase {
                case .idle:
                    Button("Empezar punto") { model.startSpot() }.buttonStyle(.borderedProminent)
                case .capturing:
                    Text("\(model.done) / \(model.total)").font(.headline).padding(6)
                        .background(.ultraThinMaterial, in: Capsule())
                    HStack {
                        Button("Unir ahora") { model.finish() }.buttonStyle(.borderedProminent).tint(.green)
                        Button("Cancelar") { model.cancel() }.buttonStyle(.bordered)
                    }
                case .building:
                    ProgressView(value: model.progress).frame(width: 220)
                }
            }.padding(.bottom, 80)
        }
        .onAppear { model.store = panos; model.runSession() }
        .onDisappear { if model.phase == .idle { model.pauseSession() } }
    }
}

struct PanoARView: UIViewRepresentable {
    let model: PanoCaptureModel
    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView(frame: .zero)
        model.attach(v)
        return v
    }
    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

// MARK: - Visor 360° con saltos entre puntos (como Street View)

final class PanoViewCoordinator: NSObject {
    let view = SCNView()
    private let scene = SCNScene()
    private let cameraNode = SCNNode()
    private let sphereNode = SCNNode()
    private let hotspots = SCNNode()
    private var yaw: Float = 0, pitch: Float = 0
    private var fov: CGFloat = 90
    private var spots: [PanoSpot] = []
    private var store: PanoStore?
    private var currentID: String?
    private var cache: [String: UIImage] = [:]
    private var switching = false

    override init() {
        super.init()
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.projectionDirection = .horizontal
        cameraNode.camera?.fieldOfView = fov
        cameraNode.camera?.zNear = 0.1
        cameraNode.camera?.zFar = 100
        scene.rootNode.addChildNode(cameraNode)

        sphereNode.geometry = Self.sphere()
        sphereNode.renderingOrder = -10
        scene.rootNode.addChildNode(sphereNode)
        scene.rootNode.addChildNode(hotspots)

        view.scene = scene
        view.pointOfView = cameraNode
        view.backgroundColor = .black
        view.antialiasingMode = .multisampling4X
        view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan(_:))))
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tap(_:))))
    }

    /// Esfera vista desde adentro; cada vértice tiene la misma dirección que usó PanoBuilder.
    private static func sphere(radius: Float = 10, lat: Int = 48, lon: Int = 96) -> SCNGeometry {
        var verts = [SCNVector3](), uvs = [CGPoint](), idx = [UInt32]()
        for i in 0...lat {
            let v = Float(i) / Float(lat)
            let la = Float.pi / 2 - v * Float.pi
            for j in 0...lon {
                let u = Float(j) / Float(lon)
                let lo = u * 2 * Float.pi - Float.pi
                verts.append(SCNVector3(cos(la) * sin(lo) * radius, sin(la) * radius, -cos(la) * cos(lo) * radius))
                uvs.append(CGPoint(x: CGFloat(u), y: CGFloat(v)))
            }
        }
        for i in 0..<lat {
            for j in 0..<lon {
                let a = UInt32(i * (lon + 1) + j), b = a + 1, c = a + UInt32(lon + 1), d = c + 1
                idx.append(contentsOf: [a, c, b, b, c, d])
            }
        }
        let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(textureCoordinates: uvs)],
                              elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.isDoubleSided = true
        m.writesToDepthBuffer = false
        geo.materials = [m]
        return geo
    }

    var onMoveRequest: ((Float) -> Void)?

    func update(spots: [PanoSpot], store: PanoStore) {
        self.store = store
        let changed = spots.map(\.id) != self.spots.map(\.id)
        self.spots = spots
        if changed || currentID == nil || !spots.contains(where: { $0.id == currentID }) {
            if let last = spots.last { show(last.id) }
        }
    }

    private func image(_ id: String) -> UIImage? {
        if let c = cache[id] { return c }
        guard let store, let img = UIImage(contentsOfFile: store.imageURL(id).path) else { return nil }
        cache[id] = img
        return img
    }

    /// Salta a otro punto con un fundido corto (conserva hacia dónde miras).
    private func go(to id: String) {
        guard !switching, id != currentID else { return }
        switching = true
        let fadeOut = SCNAction.fadeOpacity(to: 0.0, duration: 0.12)
        let swap = SCNAction.run { [weak self] _ in DispatchQueue.main.async { self?.show(id) } }
        let fadeIn = SCNAction.fadeOpacity(to: 1.0, duration: 0.2)
        let done = SCNAction.run { [weak self] _ in self?.switching = false }
        sphereNode.runAction(.sequence([fadeOut, swap, fadeIn, done]))
    }

    /// Avanza (+1) o retrocede (-1) al punto más alineado con hacia dónde miras.
    func move(_ sign: Float) {
        guard let id = currentID, let cur = spots.first(where: { $0.id == id }) else { return }
        let hx = -sin(yaw) * sign, hz = -cos(yaw) * sign
        var best: (String, Float)?
        for o in spots where o.id != id {
            let dx = o.x - cur.x, dz = o.z - cur.z
            let dist = hypot(dx, dz)
            if dist < 0.2 || dist > 15 { continue }
            let align = (dx * hx + dz * hz) / dist
            if align < 0.35 { continue }
            let score = align / (1 + 0.15 * dist)
            if best == nil || score > best!.1 { best = (o.id, score) }
        }
        if let b = best { go(to: b.0) }
    }

    private func show(_ id: String) {
        guard let img = image(id), let spot = spots.first(where: { $0.id == id }) else { return }
        currentID = id
        let m = sphereNode.geometry?.firstMaterial
        m?.diffuse.contents = img
        m?.diffuse.mipFilter = .linear

        hotspots.childNodes.forEach { $0.removeFromParentNode() }
        let others = spots.filter { $0.id != id }
            .map { o -> (PanoSpot, Float, Float, Float) in
                let dx = o.x - spot.x, dz = o.z - spot.z
                return (o, dx, dz, hypot(dx, dz))
            }
            .filter { $0.3 > 0.3 && $0.3 < 15 }
        for (o, dx, dz, dist) in others {
            let node = SCNNode(geometry: SCNSphere(radius: 0.4))
            let m = SCNMaterial()
            m.diffuse.contents = UIColor.white.withAlphaComponent(0.8)
            m.lightingModel = .constant
            m.readsFromDepthBuffer = false
            node.geometry?.firstMaterial = m
            node.position = SCNVector3(dx / dist * 3.5, -1.2, dz / dist * 3.5)
            node.name = "hot:\(o.id)"
            node.renderingOrder = 10
            let pulse = SCNAction.sequence([.scale(to: 1.25, duration: 0.7), .scale(to: 1.0, duration: 0.7)])
            node.runAction(.repeatForever(pulse))
            hotspots.addChildNode(node)
        }
    }

    @objc private func pan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: g.view)
        let k = Float(fov) / 90 * 0.005
        yaw += Float(t.x) * k
        pitch = max(-1.5, min(1.5, pitch + Float(t.y) * k))
        g.setTranslation(.zero, in: g.view)
        cameraNode.eulerAngles = SCNVector3(pitch, yaw, 0)
    }

    @objc private func pinch(_ g: UIPinchGestureRecognizer) {
        fov = max(40, min(110, fov / g.scale))
        g.scale = 1
        cameraNode.camera?.fieldOfView = fov
    }

    @objc private func tap(_ g: UITapGestureRecognizer) {
        let hits = view.hitTest(g.location(in: view), options: [SCNHitTestOption.searchMode: SCNHitTestSearchMode.all.rawValue])
        for h in hits {
            var n: SCNNode? = h.node
            while let node = n {
                if let name = node.name, name.hasPrefix("hot:") { go(to: String(name.dropFirst(4))); return }
                n = node.parent
            }
        }
    }
}

/// Puente para que los botones de SwiftUI muevan el visor.
final class PanoNav: ObservableObject {
    var move: (Float) -> Void = { _ in }
}

struct PanoSceneView: UIViewRepresentable {
    @EnvironmentObject var panos: PanoStore
    let nav: PanoNav
    func makeCoordinator() -> PanoViewCoordinator { PanoViewCoordinator() }
    func makeUIView(context: Context) -> SCNView {
        let c = context.coordinator
        nav.move = { [weak c] sign in c?.move(sign) }
        c.update(spots: panos.spots, store: panos)
        return c.view
    }
    func updateUIView(_ uiView: SCNView, context: Context) {
        context.coordinator.update(spots: panos.spots, store: panos)
    }
}

struct PanoViewerScreen: View {
    @EnvironmentObject var panos: PanoStore
    @StateObject private var nav = PanoNav()
    var body: some View {
        if panos.spots.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "globe").font(.largeTitle)
                Text("Aún no hay panoramas.\nEn «Capturar» toma al menos un punto.").multilineTextAlignment(.center)
            }.padding()
        } else {
            ZStack(alignment: .bottom) {
                PanoSceneView(nav: nav).ignoresSafeArea()
                VStack(spacing: 8) {
                    Text("Arrastra para mirar · pellizca para zoom · toca una bolita blanca o usa los botones para moverte")
                        .font(.caption).multilineTextAlignment(.center).padding(8)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    HStack(spacing: 14) {
                        Button { nav.move(-1) } label: { Label("Atrás", systemImage: "arrow.down") }
                        Button { nav.move(1) } label: { Label("Avanzar", systemImage: "arrow.up") }
                    }.buttonStyle(.borderedProminent)
                    Button("Borrar todos los puntos", role: .destructive) { panos.removeAll() }
                        .font(.caption).buttonStyle(.bordered)
                }.padding(.bottom, 80)
            }
        }
    }
}

// MARK: - Pestaña 360°

struct PanoScreen: View {
    enum Mode: String, CaseIterable { case capture = "Capturar", view = "Ver" }
    @State private var mode: Mode = .capture

    var body: some View {
        ZStack(alignment: .top) {
            // Se mantienen ambas pantallas vivas para no perder la sesión de AR al cambiar.
            PanoCaptureView().opacity(mode == .capture ? 1 : 0).allowsHitTesting(mode == .capture)
            PanoViewerScreen().opacity(mode == .view ? 1 : 0).allowsHitTesting(mode == .view)
            Picker("", selection: $mode) {
                ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).frame(width: 220).padding(.top, 8)
        }
    }
}
