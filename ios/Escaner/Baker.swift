import ARKit
import SceneKit
import UIKit
import simd

/// Foto clave tomada durante la captura (JPEG + pose de la cámara + intrínsecos).
struct Keyframe {
    let jpeg: Data
    let transform: simd_float4x4          // cámara -> mundo
    let fx: Float, fy: Float, cx: Float, cy: Float   // en píxeles de la imagen guardada
    let width: Int, height: Int
}

/// Malla en coordenadas de mundo, un triángulo = 3 vértices consecutivos (sin compartir).
struct RawMesh {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var triangleCount: Int { positions.count / 3 }
}

enum Baker {

    // MARK: - Malla del LiDAR

    static func extractMesh(_ anchors: [ARMeshAnchor]) -> RawMesh {
        var mesh = RawMesh()
        for anchor in anchors {
            let g = anchor.geometry
            let T = anchor.transform
            let vs = g.vertices, ns = g.normals, fs = g.faces

            func vec(_ s: ARGeometrySource, _ i: Int) -> SIMD3<Float> {
                let p = s.buffer.contents().advanced(by: s.offset + s.stride * i).assumingMemoryBound(to: Float.self)
                return SIMD3<Float>(p[0], p[1], p[2])
            }
            func world(_ p: SIMD3<Float>) -> SIMD3<Float> {
                let w = T * SIMD4<Float>(p.x, p.y, p.z, 1); return SIMD3<Float>(w.x, w.y, w.z)
            }
            func dir(_ n: SIMD3<Float>) -> SIMD3<Float> {
                let w = T * SIMD4<Float>(n.x, n.y, n.z, 0); return SIMD3<Float>(w.x, w.y, w.z)
            }

            let ip = fs.buffer.contents()
            for t in 0..<fs.count {
                func index(_ k: Int) -> Int {
                    Int(ip.advanced(by: (t * 3 + k) * fs.bytesPerIndex).assumingMemoryBound(to: UInt32.self).pointee)
                }
                let i0 = index(0), i1 = index(1), i2 = index(2)
                let a = world(vec(vs, i0)), b = world(vec(vs, i1)), c = world(vec(vs, i2))
                if simd_length(simd_cross(b - a, c - a)) < 1e-6 { continue }
                mesh.positions.append(contentsOf: [a, b, c])
                mesh.normals.append(contentsOf: [dir(vec(ns, i0)), dir(vec(ns, i1)), dir(vec(ns, i2))])
            }
        }
        return mesh
    }

    // MARK: - Horneado de textura

    private struct KF {
        let inv: simd_float4x4
        let pos: SIMD3<Float>
        let fx: Float, fy: Float, cx: Float, cy: Float, w: Float, h: Float
    }

    /// Para cada triángulo elige la mejor foto y copia sus colores a un atlas de textura.
    /// Devuelve un nodo con la malla texturizada (y un nodo "inicio" donde empezó la captura).
    static func bake(mesh: RawMesh, keyframes: [Keyframe], start: SIMD3<Float>,
                     progress: @escaping (Double) -> Void) -> SCNNode? {
        var n = mesh.triangleCount
        guard n > 0, !keyframes.isEmpty else { return nil }

        // Tamaño del parche (P x P texels por triángulo) según cuántos triángulos haya.
        let W = 4096
        var P = 8
        while P > 3 {
            if (W / P) * (W / P) >= n { break }
            P -= (P > 4 ? 2 : 1)
        }
        let cpr = W / P                         // celdas por fila
        if n > cpr * cpr { n = cpr * cpr }
        let H = ((n + cpr - 1) / cpr) * P

        let kfs: [KF] = keyframes.map { k in
            let c = k.transform.columns.3
            return KF(inv: k.transform.inverse, pos: SIMD3<Float>(c.x, c.y, c.z),
                      fx: k.fx, fy: k.fy, cx: k.cx, cy: k.cy, w: Float(k.width), h: Float(k.height))
        }
        let K = kfs.count
        let positions = mesh.positions, normals = mesh.normals

        // 1) mejor foto por triángulo
        var assign = [Int16](repeating: -1, count: n)
        assign.withUnsafeMutableBufferPointer { out in
            let outBase = out.baseAddress!
            let chunk = 2000
            let chunks = (n + chunk - 1) / chunk
            DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                for t in (ci * chunk)..<min(n, (ci + 1) * chunk) {
                    let a = positions[3 * t], b = positions[3 * t + 1], c = positions[3 * t + 2]
                    let cen = (a + b + c) / 3
                    var nrm = normals[3 * t] + normals[3 * t + 1] + normals[3 * t + 2]
                    if simd_length(nrm) < 1e-6 { nrm = simd_cross(b - a, c - a) }
                    let nl = simd_length(nrm)
                    if nl < 1e-9 { continue }
                    nrm /= nl
                    var best = -1
                    var bestScore: Float = 0
                    for k in 0..<K {
                        let kf = kfs[k]
                        let pc = kf.inv * SIMD4<Float>(cen.x, cen.y, cen.z, 1)
                        let z = -pc.z
                        if z < 0.15 || z > 8 { continue }
                        let u = kf.fx * pc.x / z + kf.cx
                        let v = kf.cy - kf.fy * pc.y / z
                        if u < 16 || u > kf.w - 16 || v < 16 || v > kf.h - 16 { continue }
                        let toCam = simd_normalize(kf.pos - cen)
                        let cosA = abs(simd_dot(nrm, toCam))
                        if cosA < 0.15 { continue }
                        let rx = abs(u / kf.w - 0.5) * 2, ry = abs(v / kf.h - 0.5) * 2
                        let score = cosA / (0.5 + z * 0.35) * (1 - 0.5 * max(rx, ry))
                        if score > bestScore { bestScore = score; best = k }
                    }
                    outBase[t] = Int16(best)
                }
            }
        }
        progress(0.25)

        var buckets = [[Int32]](repeating: [], count: K)
        for t in 0..<n { let k = Int(assign[t]); if k >= 0 { buckets[k].append(Int32(t)) } }

        // 2) llenar el atlas foto por foto
        var atlas = [UInt8](repeating: 90, count: W * H * 4)
        for i in stride(from: 3, to: atlas.count, by: 4) { atlas[i] = 255 }
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmap = CGImageAlphaInfo.premultipliedLast.rawValue

        for k in 0..<K {
            let bucket = buckets[k]
            if !bucket.isEmpty, let cg = UIImage(data: keyframes[k].jpeg)?.cgImage {
                let iw = cg.width, ih = cg.height
                var pix = [UInt8](repeating: 0, count: iw * ih * 4)
                pix.withUnsafeMutableBytes { raw in
                    if let ctx = CGContext(data: raw.baseAddress, width: iw, height: ih, bitsPerComponent: 8,
                                           bytesPerRow: iw * 4, space: cs, bitmapInfo: bitmap) {
                        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: iw, height: ih))
                    }
                }
                let kf = kfs[k]
                let sx = Float(iw) / kf.w, sy = Float(ih) / kf.h
                let maxX = Float(iw) - 1.001, maxY = Float(ih) - 1.001

                pix.withUnsafeBufferPointer { src in
                    atlas.withUnsafeMutableBufferPointer { dst in
                        let dstBase = dst.baseAddress!
                        let chunk = 500
                        let chunks = (bucket.count + chunk - 1) / chunk
                        DispatchQueue.concurrentPerform(iterations: chunks) { ci in
                            for bi in (ci * chunk)..<min(bucket.count, (ci + 1) * chunk) {
                                let t = Int(bucket[bi])
                                let a = positions[3 * t], b = positions[3 * t + 1], c = positions[3 * t + 2]
                                let ox = (t % cpr) * P, oy = (t / cpr) * P
                                for j in 0..<P {
                                    for i in 0..<P {
                                        var u = Float(i) / Float(P - 1), v = Float(j) / Float(P - 1)
                                        if u + v > 1 { let s = u + v; u /= s; v /= s }
                                        let p = a + u * (b - a) + v * (c - a)
                                        let pc = kf.inv * SIMD4<Float>(p.x, p.y, p.z, 1)
                                        let z = max(-pc.z, 0.05)
                                        let px = min(max((kf.fx * pc.x / z + kf.cx) * sx, 0), maxX)
                                        let py = min(max((kf.cy - kf.fy * pc.y / z) * sy, 0), maxY)
                                        let x0 = Int(px), y0 = Int(py)
                                        let fx = px - Float(x0), fy = py - Float(y0)
                                        let o = ((oy + j) * W + (ox + i)) * 4
                                        for ch in 0..<3 {
                                            let c00 = Float(src[(y0 * iw + x0) * 4 + ch])
                                            let c10 = Float(src[(y0 * iw + x0 + 1) * 4 + ch])
                                            let c01 = Float(src[((y0 + 1) * iw + x0) * 4 + ch])
                                            let c11 = Float(src[((y0 + 1) * iw + x0 + 1) * 4 + ch])
                                            let top = c00 + (c10 - c00) * fx
                                            let bot = c01 + (c11 - c01) * fx
                                            dstBase[o + ch] = UInt8(max(0, min(255, top + (bot - top) * fy)))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            progress(0.25 + 0.6 * Double(k + 1) / Double(K))
        }

        // 3) imagen del atlas
        let image: UIImage? = atlas.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: W, height: H, bitsPerComponent: 8,
                                      bytesPerRow: W * 4, space: cs, bitmapInfo: bitmap),
                  let cg = ctx.makeImage() else { return nil }
            return UIImage(cgImage: cg)
        }
        guard let image else { return nil }

        // 4) geometría con UVs (cada triángulo apunta a su celda del atlas)
        var verts = [SCNVector3](); verts.reserveCapacity(3 * n)
        var uvs = [CGPoint](); uvs.reserveCapacity(3 * n)
        let fw = Float(W), fh = Float(H), pf = Float(P)
        for t in 0..<n {
            for q in 0..<3 { let p = positions[3 * t + q]; verts.append(SCNVector3(p.x, p.y, p.z)) }
            let ox = Float((t % cpr) * P), oy = Float((t / cpr) * P)
            uvs.append(CGPoint(x: CGFloat((ox + 0.5) / fw),      y: CGFloat(1 - (oy + 0.5) / fh)))
            uvs.append(CGPoint(x: CGFloat((ox + pf - 0.5) / fw), y: CGFloat(1 - (oy + 0.5) / fh)))
            uvs.append(CGPoint(x: CGFloat((ox + 0.5) / fw),      y: CGFloat(1 - (oy + pf - 0.5) / fh)))
        }
        let geo = SCNGeometry(
            sources: [SCNGeometrySource(vertices: verts), SCNGeometrySource(textureCoordinates: uvs)],
            elements: [SCNGeometryElement(indices: Array(0..<UInt32(3 * n)), primitiveType: .triangles)])
        let mat = SCNMaterial()
        mat.diffuse.contents = image
        mat.lightingModel = .constant
        mat.isDoubleSided = true
        geo.materials = [mat]

        let root = SCNNode()
        root.name = "casa"
        root.addChildNode(SCNNode(geometry: geo))
        let startNode = SCNNode()
        startNode.name = "inicio"
        startNode.position = SCNVector3(start.x, start.y, start.z)
        root.addChildNode(startNode)
        progress(1.0)
        return root
    }
}
