import SwiftUI
import SceneKit

/// Entrada compartida entre SwiftUI (joystick / botones) y el render loop de SceneKit.
final class WalkInput {
    var move = CGVector.zero      // dx = derecha, dy = adelante  (-1...1)
    var lookDelta = CGSize.zero   // puntos arrastrados desde el último frame
    var vertical: Float = 0       // -1 baja, +1 sube
    var speed: Float = 1.8        // m/s
    var collisions = false        // las mallas escaneadas son ruidosas: por defecto se atraviesa todo
    var resetRequested = false
}

struct WalkScreen: View {
    @EnvironmentObject var store: HouseStore
    // @State: conserva la MISMA instancia entre redibujados (con `let` se creaba una nueva y el joystick dejaba de llegar al visor).
    @State private var input = WalkInput()
    @State private var fov = 100.0        // grados; más alto = cámara más alejada
    @State private var speed = 1.8
    @State private var collide = false

    var body: some View {
        if !store.hasModel {
            VStack(spacing: 10) {
                Image(systemName: "house").font(.largeTitle)
                Text("Aún no hay casa escaneada.\nEscanea y guarda al menos una habitación.")
                    .multilineTextAlignment(.center)
            }.padding()
        } else {
            ZStack {
                WalkRepresentable(urls: store.urls, version: store.version, input: input, fov: fov).ignoresSafeArea()

                // Joystick abajo a la izquierda
                Joystick(input: input)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, 30).padding(.bottom, 90)

                // Panel abajo a la derecha
                VStack(alignment: .leading, spacing: 6) {
                    Text("Cámara  (cerca ↔ lejos)").font(.caption2)
                    Slider(value: $fov, in: 60...130)
                    Text("Velocidad").font(.caption2)
                    Slider(value: $speed, in: 0.4...5).onChange(of: speed) { _, v in input.speed = Float(v) }
                    Toggle("Colisiones", isOn: $collide).font(.caption2)
                        .onChange(of: collide) { _, v in input.collisions = v }
                    HStack(spacing: 8) {
                        holdButton("arrow.down") { input.vertical = $0 ? -1 : 0 }
                        holdButton("arrow.up") { input.vertical = $0 ? 1 : 0 }
                        Button("Inicio") { input.resetRequested = true }
                            .font(.caption).buttonStyle(.bordered).tint(.white)
                    }
                }
                .foregroundStyle(.white)
                .padding(10).frame(width: 170)
                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(.trailing, 14).padding(.bottom, 90)
            }
        }
    }

    /// Botón que actúa mientras se mantiene pulsado.
    private func holdButton(_ icon: String, _ action: @escaping (Bool) -> Void) -> some View {
        Image(systemName: icon)
            .frame(width: 44, height: 34)
            .background(.white.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
            .onLongPressGesture(minimumDuration: 0, maximumDistance: 60, perform: {}, onPressingChanged: action)
    }
}

struct Joystick: View {
    let input: WalkInput
    @State private var knob = CGSize.zero
    private let radius: CGFloat = 60

    var body: some View {
        ZStack {
            Circle().fill(.white.opacity(0.18)).overlay(Circle().stroke(.white.opacity(0.4), lineWidth: 2))
            Circle().fill(.white.opacity(0.75)).frame(width: 46, height: 46).offset(knob)
        }
        .frame(width: radius * 2, height: radius * 2)
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in
                var d = CGSize(width: v.translation.width, height: v.translation.height)
                let len = hypot(d.width, d.height)
                if len > radius { d = CGSize(width: d.width * radius / len, height: d.height * radius / len) }
                knob = d
                input.move = CGVector(dx: d.width / radius, dy: -d.height / radius)
            }
            .onEnded { _ in knob = .zero; input.move = .zero })
    }
}

struct WalkRepresentable: UIViewRepresentable {
    let urls: [URL]
    let version: Int
    let input: WalkInput
    let fov: Double

    func makeCoordinator() -> WalkCoordinator { WalkCoordinator(input: input) }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.autoenablesDefaultLighting = true
        view.isPlaying = true                       // render continuo para el loop de movimiento
        view.delegate = context.coordinator
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(WalkCoordinator.pan(_:)))
        view.addGestureRecognizer(pan)
        context.coordinator.fov = fov
        context.coordinator.load(urls: urls, into: view)
        context.coordinator.loadedVersion = version
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.input = input
        if context.coordinator.fov != fov { context.coordinator.fov = fov }
        if context.coordinator.loadedVersion != version {
            context.coordinator.load(urls: urls, into: view)
            context.coordinator.loadedVersion = version
        }
    }
}

final class WalkCoordinator: NSObject, SCNSceneRendererDelegate {
    var input: WalkInput
    var loadedVersion = 0
    /// Campo de visión horizontal en grados. Más alto = cámara "más alejada" (gran angular).
    var fov: Double = 100 { didSet { cameraNode.camera?.fieldOfView = CGFloat(fov) } }
    private var scene: SCNScene?
    private let cameraNode = SCNNode()
    private var yaw: Float = 0, pitch: Float = 0
    private var floorY: Float = 0
    private var startPosition = SCNVector3Zero
    private var lastTime: TimeInterval = 0
    private let eyeHeight: Float = 1.6, radius: Float = 0.3

    init(input: WalkInput) { self.input = input }

    func load(urls: [URL], into view: SCNView) {
        // Junta todas las habitaciones guardadas en una sola escena.
        let scene = SCNScene()
        for url in urls {
            guard let part = try? SCNScene(url: url, options: nil) else { continue }
            for child in Array(part.rootNode.childNodes) { scene.rootNode.addChildNode(child) }
        }
        guard !scene.rootNode.childNodes.isEmpty else { return }

        // Capturas texturizadas: sin iluminación (se ven tal cual la foto). Y punto de inicio guardado.
        var startPos: SCNVector3?
        scene.rootNode.enumerateHierarchy { node, _ in
            if node.name == "inicio" { startPos = node.worldPosition }
            for m in node.geometry?.materials ?? [] {
                let c = m.diffuse.contents
                if c is UIImage || c is URL || c is String {
                    m.lightingModel = .constant
                    m.isDoubleSided = true
                    // El atlas tiene parches diminutos: sin mipmaps para que no se mezclen los colores.
                    m.diffuse.mipFilter = .none
                    m.diffuse.minificationFilter = .linear
                    m.diffuse.magnificationFilter = .linear
                }
            }
        }
        cameraNode.removeFromParentNode()
        cameraNode.camera = SCNCamera()
        cameraNode.camera?.projectionDirection = .horizontal
        cameraNode.camera?.fieldOfView = CGFloat(fov)
        cameraNode.camera?.zNear = 0.05
        scene.rootNode.addChildNode(cameraNode)

        // Empezamos donde empezó la captura (o en el centro de la casa), a la altura de los ojos.
        let (mn, mx) = scene.rootNode.boundingBox
        if let s = startPos {
            floorY = s.y - 1.4                      // el teléfono iba a ~1.4 m del piso
            startPosition = s
        } else {
            floorY = mn.y
            startPosition = SCNVector3((mn.x + mx.x) / 2, floorY + eyeHeight, (mn.z + mx.z) / 2)
        }
        cameraNode.position = startPosition
        yaw = 0; pitch = 0
        self.scene = scene
        view.scene = scene
        view.pointOfView = cameraNode
    }

    @objc func pan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: g.view)
        input.lookDelta.width += t.x; input.lookDelta.height += t.y
        g.setTranslation(.zero, in: g.view)
    }

    // Colisión (opcional): rayo horizontal a varias alturas contra la geometría.
    private func blocked(dx: Float, dz: Float) -> Bool {
        guard let root = scene?.rootNode else { return false }
        let len = hypot(dx, dz); if len == 0 { return false }
        let p = cameraNode.position
        let ux = dx / len, uz = dz / len
        for h: Float in [0.3, 1.0, 1.5] {
            let from = SCNVector3(p.x, floorY + h, p.z)
            let to = SCNVector3(p.x + ux * (len + radius), floorY + h, p.z + uz * (len + radius))
            let hits = root.hitTestWithSegment(from: from, to: to, options: [
                SCNHitTestOption.backFaceCulling.rawValue: false,
                SCNHitTestOption.ignoreHiddenNodes.rawValue: true,
            ])
            if !hits.isEmpty { return true }
        }
        return false
    }

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        let dt = lastTime == 0 ? 0 : Float(min(time - lastTime, 0.05)); lastTime = time

        if input.resetRequested {
            input.resetRequested = false
            cameraNode.position = startPosition
            yaw = 0; pitch = 0
        }

        yaw -= Float(input.lookDelta.width) * 0.005
        pitch = max(-1.4, min(1.4, pitch - Float(input.lookDelta.height) * 0.005))
        input.lookDelta = .zero
        cameraNode.eulerAngles = SCNVector3(pitch, yaw, 0)

        let speed = input.speed
        // Subir/bajar (solo sin colisiones)
        if input.vertical != 0 && !input.collisions {
            cameraNode.position.y += input.vertical * speed * 0.6 * dt
        }

        let f = Float(input.move.dy), r = Float(input.move.dx)
        guard f != 0 || r != 0 else { return }
        let dx = (-sin(yaw) * f + cos(yaw) * r) * speed * dt
        let dz = (-cos(yaw) * f - sin(yaw) * r) * speed * dt
        if input.collisions {
            if !blocked(dx: dx, dz: 0) { cameraNode.position.x += dx }
            if !blocked(dx: 0, dz: dz) { cameraNode.position.z += dz }
        } else {
            cameraNode.position.x += dx
            cameraNode.position.z += dz
        }
    }
}
