import CoreGraphics
import Foundation
import ImageIO
import Render3D
import Retopo
import Vision
import simd

/// Which loops CharacterLoops looks for.
public struct LoopOptions: Sendable, Equatable, Codable {
    public var face = true              // eyes (inner + outer ring each), mouth (inner + outer), nose-to-mouth folds
    public var body = true              // neck, shoulders, elbows, knees
    public var limbRings = 3            // rings at each elbow and knee (1 = just the joint, 3 = joint ± a little)
    /// Writes the renders with the landmarks drawn, and a render with the loops, here (nil = no debug images).
    public var debugDirectory: URL? = nil
    public init() {}
}

/// What CharacterLoops found.
public struct FoundLoops: Sendable, Equatable {
    public var guides = GuideCurves()               // labelled: "eye.left.inner", "mouth.outer", "fold.right", "neck", "elbow.left.0" …
    public var landmarks: [String: SIMD3<Float>] = [:]   // cold, for reports: 3D landmark points by Vision name
    public var faceFound = false
    public var bodyFound = false
    public var views = 0                            // renders made
    public var seconds = 0.0
    public init() {}
}

/// Automatic character loops: renders the model, finds face and body landmarks with Apple Vision, carries them back
/// onto the surface and turns them into guide loops for the remesh.
public enum CharacterLoops {
    static let imageSize = 1024
    static let fieldOfView: Float = 20
    static let minConfidence: Float = 0.3

    /// Face landmark outlines in pixels of the view they were found in (origin top-left, y down).
    struct FaceLandmarks {
        var leftEye: [SIMD2<Float>] = [], rightEye: [SIMD2<Float>] = []
        var outerLips: [SIMD2<Float>] = [], nose: [SIMD2<Float>] = [], contour: [SIMD2<Float>] = []
        var box = CGRect.zero      // pixels, origin top-left
        var all: [SIMD2<Float>] { leftEye + rightEye + outerLips + nose + contour }
    }

    /// One render and what Vision saw in it.
    struct View {
        var camera: Camera3D
        var image: CGImage
        var face: FaceLandmarks?
        var joints: [String: SIMD2<Float>] = [:]     // pixels
    }

    /// Finds the loops on a `.glb`/`.gltf`. Throws when the model can't be loaded or rendered; finding nothing is not
    /// an error (empty guides, faceFound and bodyFound false).
    public static func find(model url: URL, options: LoopOptions = .init()) throws -> FoundLoops {
        let clock = ContinuousClock()
        let started = clock.now
        var out = FoundLoops()
        let asset = try GLTFLoader.load(contentsOf: url)
        guard !asset.bounds.isEmpty else { throw RetopoError("The model has no geometry.") }
        guard let device = RenderDevice.shared else { throw RetopoError("No Metal device to render the model with.") }
        let gpu = try GPUModel(asset, device: device)
        let renderer = try OffscreenRenderer(device: device)

        var positions = [Float](); positions.reserveCapacity(asset.mesh.positions.count * 3)
        for p in asset.mesh.positions { positions.append(p.x); positions.append(p.y); positions.append(p.z) }
        let triangles = asset.mesh.indices.map { Int32(bitPattern: $0) }
        let index = SurfaceIndex(positions: positions, triangles: triangles)
        let bounds = asset.bounds
        let diagonal = simd_length(bounds.max - bounds.min)
        guard options.face || options.body else { return out }

        var settings = RenderSettings()
        settings.background = .color(SIMD4(0.2, 0.2, 0.2, 1))
        func render(_ camera: Camera3D) throws -> CGImage {
            out.views += 1
            let raw = try renderer.render(gpu, camera: camera, width: imageSize, height: imageSize, settings: settings)
            return opaque(raw)
        }
        let debugDir = options.debugDirectory
        if let debugDir { try? FileManager.default.createDirectory(at: debugDir, withIntermediateDirectories: true) }
        func debug(_ view: View) {
            guard let debugDir else { return }
            writePNG(drawPoints(on: view.image, view: view), to: debugDir.appendingPathComponent("view-\(out.views).png"))
        }

        // 1. The first view in which Vision finds a face or a body.
        let directions: [SIMD3<Float>] = [SIMD3(0, 0, 1), SIMD3(0, 0, -1), SIMD3(1, 0, 0), SIMD3(-1, 0, 0)]
        var found: (view: View, direction: SIMD3<Float>)?
        for dir in directions {
            let camera = framing(bounds, direction: dir)
            var view = View(camera: camera, image: try render(camera))
            if options.face { view.face = detectFace(view.image) }
            if options.body { view.joints = detectJoints(view.image) }
            debug(view)
            if view.face != nil || view.joints.count >= 3 { found = (view, dir); break }
        }
        guard let found else {
            out.seconds = seconds(clock.now - started)
            return out
        }
        let base = found.view

        var faceCamera: Camera3D?
        var faceLandmarks: FaceLandmarks?
        // 2. Face loops, from a second view framed on the face when it can be had.
        if options.face, let face = base.face {
            var camera = base.camera, landmarks = face
            let c = SIMD2<Float>(Float(face.box.midX), Float(face.box.midY))
            let r = ray(camera: base.camera, pixel: c, width: imageSize, height: imageSize)
            if let t = index.allHits(origin: r.origin, direction: r.direction, maxHits: 1).first {
                let side = Float(max(face.box.width, face.box.height)) * 1.8
                let distance = t * side / Float(imageSize)
                let target = r.origin + r.direction * t
                let look = simd_normalize(base.camera.target - base.camera.position)
                let faceCamera = Camera3D(position: target - look * distance, target: target, fieldOfView: fieldOfView,
                                          near: distance * 0.1, far: distance + diagonal)
                var faceView = View(camera: faceCamera, image: try render(faceCamera))
                faceView.face = detectFace(faceView.image)
                debug(faceView)
                if let precise = faceView.face { camera = faceCamera; landmarks = precise }
            }
            let (curves, points) = faceLoops(landmarks, camera: camera, index: index)
            faceCamera = camera
            faceLandmarks = landmarks
            out.guides.append(contentsOf: curves)
            out.landmarks.merge(points) { $1 }
            out.faceFound = !curves.isEmpty
        }

        // 3. Body rings, from the first view's pose.
        if options.body {
            let welded = weld(positions: positions, triangles: triangles)
            if base.joints.count >= 3 {
                let (curves, points) = bodyRings(base, index: index, positions: positions, welded: welded,
                                                 diagonal: diagonal, limbRings: options.limbRings)
                out.guides.append(contentsOf: curves)
                out.landmarks.merge(points) { $1 }
                out.bodyFound = !curves.isEmpty
            }
            // No neck ring from the pose: hang one under the chin.
            if !out.guides.labels.contains("neck"), let face = faceLandmarks, let cam = faceCamera,
               let loop = neckFromFace(face, camera: cam, index: index, positions: positions, welded: welded,
                                       diagonal: diagonal) {
                out.guides.append(resampleClosed(loop, count: 24), closed: true, label: "neck")
                out.bodyFound = true
            }
        }

        // 4. The loops drawn on a render, for checking by eye.
        if let debugDir, !out.guides.isEmpty {
            var markers = [Marker3D]()
            let toCamera = simd_normalize(base.camera.position - base.camera.target)
            for c in 0..<out.guides.count {
                let colour = palette[c % palette.count]
                for i in out.guides.range(c) {
                    markers.append(Marker3D(position: out.guides.point(i), normal: toCamera, color: colour))
                }
            }
            out.views += 1
            if let raw = try? renderer.render(gpu, camera: base.camera, width: imageSize, height: imageSize,
                                              settings: settings, markers: markers) {
                writePNG(opaque(raw), to: debugDir.appendingPathComponent("loops.png"))
            }
            if let cam = faceCamera {
                out.views += 1
                let radius = simd_length(cam.target - cam.position) * 0.006
                if let raw = try? renderer.render(gpu, camera: cam, width: imageSize, height: imageSize,
                                                  settings: settings, markers: markers, markerRadius: radius) {
                    writePNG(opaque(raw), to: debugDir.appendingPathComponent("loops-face.png"))
                }
            }
        }
        out.seconds = seconds(clock.now - started)
        return out
    }

    static let palette: [SIMD4<Float>] = [
        SIMD4(1, 0.1, 0.1, 1), SIMD4(0.1, 0.8, 0.2, 1), SIMD4(0.2, 0.4, 1, 1), SIMD4(1, 0.8, 0, 1),
        SIMD4(1, 0.2, 0.9, 1), SIMD4(0, 0.9, 0.9, 1), SIMD4(1, 0.5, 0, 1),
    ]

    static func seconds(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) * 1e-18
    }

    // MARK: cameras

    /// A camera looking at the bounds' centre along −`direction` from the far side of `direction`, near enough that the
    /// bounds fill about 90 % of the frame.
    static func framing(_ bounds: Bounds3D, direction: SIMD3<Float>) -> Camera3D {
        let centre = bounds.center
        let f = -direction
        let up = SIMD3<Float>(0, 1, 0)
        let s = simd_normalize(simd_cross(f, up)), u = simd_cross(s, f)
        var halfSide: Float = 0, halfDepth: Float = 0
        for k in 0..<8 {
            let corner = SIMD3(k & 1 == 0 ? bounds.min.x : bounds.max.x, k & 2 == 0 ? bounds.min.y : bounds.max.y,
                               k & 4 == 0 ? bounds.min.z : bounds.max.z) - centre
            halfSide = max(halfSide, abs(simd_dot(corner, s)), abs(simd_dot(corner, u)))
            halfDepth = max(halfDepth, abs(simd_dot(corner, f)))
        }
        let distance = halfSide / 0.9 / tan(fieldOfView * .pi / 360) + halfDepth
        let radius = bounds.radius
        return Camera3D(position: centre + direction * distance, target: centre, up: up, fieldOfView: fieldOfView,
                        near: max(distance - radius * 2, distance * 0.01), far: distance + radius * 2)
    }

    // MARK: Vision

    /// The image over mid-grey, opaque, in sRGB, so Vision never sees alpha.
    static func opaque(_ image: CGImage) -> CGImage {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// Joint pixels (origin top-left) of the first body Vision finds, confident ones only.
    static func detectJoints(_ image: CGImage) -> [String: SIMD2<Float>] {
        let request = VNDetectHumanBodyPoseRequest()
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil,
              let obs = request.results?.first, let all = try? obs.recognizedPoints(.all) else { return [:] }
        let names: [(String, VNHumanBodyPoseObservation.JointName)] = [
            ("neck", .neck), ("nose", .nose), ("root", .root),
            ("shoulder.left", .leftShoulder), ("shoulder.right", .rightShoulder),
            ("elbow.left", .leftElbow), ("elbow.right", .rightElbow),
            ("wrist.left", .leftWrist), ("wrist.right", .rightWrist),
            ("hip.left", .leftHip), ("hip.right", .rightHip),
            ("knee.left", .leftKnee), ("knee.right", .rightKnee),
            ("ankle.left", .leftAnkle), ("ankle.right", .rightAnkle),
        ]
        var out = [String: SIMD2<Float>]()
        let w = Float(image.width), h = Float(image.height)
        for (name, joint) in names {
            guard let p = all[joint], p.confidence >= minConfidence else { continue }
            // Vision: normalised, origin bottom-left. Pixels: origin top-left.
            out[name] = SIMD2(Float(p.location.x) * w, (1 - Float(p.location.y)) * h)
        }
        return out
    }

    /// The largest face's landmark outlines in pixels (origin top-left); nil when there is no face with landmarks.
    static func detectFace(_ image: CGImage) -> FaceLandmarks? {
        let request = VNDetectFaceLandmarksRequest()
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil,
              let faces = request.results, !faces.isEmpty else { return nil }
        let obs = faces.max { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }!
        guard let lm = obs.landmarks else { return nil }
        let size = CGSize(width: image.width, height: image.height)
        let h = Float(image.height)
        func pixels(_ r: VNFaceLandmarkRegion2D?) -> [SIMD2<Float>] {
            // pointsInImage: image pixels with the origin at the bottom-left → flip y
            (r?.pointsInImage(imageSize: size) ?? []).map { SIMD2(Float($0.x), h - Float($0.y)) }
        }
        var face = FaceLandmarks()
        face.leftEye = pixels(lm.leftEye); face.rightEye = pixels(lm.rightEye)
        face.outerLips = pixels(lm.outerLips); face.nose = pixels(lm.nose); face.contour = pixels(lm.faceContour)
        let b = obs.boundingBox
        face.box = CGRect(x: b.minX * size.width, y: (1 - b.maxY) * size.height,
                          width: b.width * size.width, height: b.height * size.height)
        guard !face.all.isEmpty else { return nil }
        return face
    }

    // MARK: face loops

    /// Eye, mouth and fold guides from the landmark outlines of the view `camera` made, plus the 3D landmark points.
    static func faceLoops(_ face: FaceLandmarks, camera: Camera3D, index: SurfaceIndex)
        -> (GuideCurves, [String: SIMD3<Float>]) {
        var curves = GuideCurves()
        var landmarks = [String: SIMD3<Float>]()
        let n = imageSize
        func surface(_ p: SIMD2<Float>) -> SIMD3<Float>? {
            let r = ray(camera: camera, pixel: p, width: n, height: n)
            return index.allHits(origin: r.origin, direction: r.direction, maxHits: 1).first.map { r.origin + r.direction * $0 }
        }
        func add(_ contour: [SIMD2<Float>], scale: Float, count: Int, label: String) {
            if let loop = scaledLoop(contour: contour, scale: scale, count: count, camera: camera, width: n, height: n,
                                     index: index) { curves.append(loop, closed: true, label: label) }
        }
        func addEllipse(_ e: (SIMD2<Float>, Float, Float, Int), label: String) {
            if let loop = ellipseLoop(centre: e.0, halfWidth: e.1, halfHeight: e.2, count: e.3, camera: camera,
                                      width: n, height: n, index: index) { curves.append(loop, closed: true, label: label) }
        }
        func eyeOuter(_ contour: [SIMD2<Float>]) -> (SIMD2<Float>, Float, Float, Int) {
            let w = contour.map(\.x).max()! - contour.map(\.x).min()!
            return (centroid(contour), 0.85 * w, 0.6 * w, 32)
        }
        if face.leftEye.count >= 3 {
            add(face.leftEye, scale: 1.35, count: 24, label: "eye.left.inner")
            addEllipse(eyeOuter(face.leftEye), label: "eye.left.outer")
            if let p = surface(centroid(face.leftEye)) { landmarks["eye.left"] = p }
        }
        if face.rightEye.count >= 3 {
            add(face.rightEye, scale: 1.35, count: 24, label: "eye.right.inner")
            addEllipse(eyeOuter(face.rightEye), label: "eye.right.outer")
            if let p = surface(centroid(face.rightEye)) { landmarks["eye.right"] = p }
        }
        if face.outerLips.count >= 3 {
            add(face.outerLips, scale: 1.15, count: 32, label: "mouth.inner")
            let lipMinX = face.outerLips.map(\.x).min()!, lipMaxX = face.outerLips.map(\.x).max()!
            let w = lipMaxX - lipMinX, c = centroid(face.outerLips)
            var halfH = 0.55 * w
            if let lowest = face.nose.map(\.y).max() { halfH = min(halfH, 0.85 * abs(c.y - lowest)) }
            addEllipse((c, 0.8 * w, halfH, 32), label: "mouth.outer")
            if let p = surface(centroid(face.outerLips)) { landmarks["mouth"] = p }
        }
        if face.outerLips.count >= 3, face.nose.count >= 2 {
            // Vision's left eye marks which image side is "left".
            let leftIsMinX = face.leftEye.isEmpty || face.rightEye.isEmpty
                || centroid(face.leftEye).x <= centroid(face.rightEye).x
            let lipMin = face.outerLips.map(\.x).min()!, lipMax = face.outerLips.map(\.x).max()!
            let width = lipMax - lipMin
            for side in 0..<2 {   // 0 = image-left (min x), 1 = image-right
                let minSide = side == 0
                let ala = (minSide ? face.nose.min { $0.x < $1.x } : face.nose.max { $0.x < $1.x })!
                let corner = (minSide ? face.outerLips.min { $0.x < $1.x } : face.outerLips.max { $0.x < $1.x })!
                let out = SIMD2<Float>(minSide ? -1 : 1, 0)
                let start = ala + out * (0.1 * width)
                let cornerOut = corner + out * (0.35 * width)
                let end = SIMD2<Float>(cornerOut.x, centroid(face.outerLips).y + 0.5 * width)
                let px = resampleOpen([start, cornerOut, end], count: 12)
                guard let run = longestRun(px, camera: camera, width: n, height: n, index: index, minFraction: 0.6)
                else { continue }
                let cast = (points: run, missed: 0)
                let isLeft = minSide == leftIsMinX
                curves.append(cast.points, closed: false, label: isLeft ? "fold.left" : "fold.right")
            }
        }
        return (curves, landmarks)
    }

    // MARK: body rings

    /// A neck ring from the face view: the chin's inside centre moved down 0.15 face heights, cut by a horizontal plane.
    static func neckFromFace(_ face: FaceLandmarks, camera: Camera3D, index: SurfaceIndex, positions: [Float],
                             welded: [Int32], diagonal: Float) -> [SIMD3<Float>]? {
        guard let chin = face.contour.max(by: { $0.y < $1.y }) else { return nil }
        let r = ray(camera: camera, pixel: chin, width: imageSize, height: imageSize)
        let hits = index.allHits(origin: r.origin, direction: r.direction, maxHits: 8)
        guard let first = hits.first, let last = hits.last else { return nil }
        // front of the chin to the far side of what the ray crosses: the middle of the head/neck depth
        let t = hits.count >= 2 ? (first + last) / 2 : first + 0.05 * diagonal
        let worldPerPixel = 2 * first * tan(camera.fieldOfView * .pi / 360) / Float(imageSize)
        let centre = r.origin + r.direction * t
            - SIMD3<Float>(0, 1, 0) * (0.15 * Float(face.box.height) * worldPerPixel)
        let normal = SIMD3<Float>(0, 1, 0)
        // a neck is about 2.5–3 face widths around: skip hair strands and other small cuts, and loops off the face's
        // centre line
        let faceWidth = Float(face.box.width) * worldPerPixel
        let loops = section(positions: positions, triangles: welded, point: centre, normal: normal)
            .filter { loop in
                guard loop.count >= 8 else { return false }
                let per = perimeter(loop)
                guard per <= 0.35 * diagonal && per >= 1.5 * faceWidth else { return false }
                var lo = Float.infinity, hi = -Float.infinity
                for p in loop { lo = min(lo, p.x); hi = max(hi, p.x) }
                return lo < centre.x && centre.x < hi
            }
        if let loop = ringAround(loops, centre: centre, normal: normal) { return loop }
        // none encloses the point: the smallest loop whose centre lies within 0.6 face widths of it (in the plane)
        let reach = 0.6 * Float(face.box.width) * worldPerPixel
        var best: [SIMD3<Float>]?
        var bestArea = Float.infinity
        for loop in loops {
            var c = SIMD3<Float>.zero
            for p in loop { c += p }
            c /= Float(loop.count)
            guard simd_length(SIMD2(c.x - centre.x, c.z - centre.z)) <= reach else { continue }
            var area: Float = 0
            for i in 0..<loop.count {
                let a = loop[i], b = loop[(i + 1) % loop.count]
                area += a.x * b.z - b.x * a.z
            }
            if abs(area) < bestArea { bestArea = abs(area); best = loop }
        }
        return best
    }

    /// Casts open-curve pixels and keeps the longest contiguous run of hits when it has at least `minFraction` of them.
    static func longestRun(_ px: [SIMD2<Float>], camera: Camera3D, width: Int, height: Int, index: SurfaceIndex,
                           minFraction: Float) -> [SIMD3<Float>]? {
        var best = [SIMD3<Float>](), cur = [SIMD3<Float>]()
        for p in px {
            let r = ray(camera: camera, pixel: p, width: width, height: height)
            if let t = index.allHits(origin: r.origin, direction: r.direction, maxHits: 1).first {
                cur.append(r.origin + r.direction * t)
                if cur.count > best.count { best = cur }
            } else {
                cur.removeAll(keepingCapacity: true)
            }
        }
        return best.count >= 2 && Float(best.count) >= minFraction * Float(px.count) ? best : nil
    }

    /// Neck, shoulder, elbow and knee rings from the joints of `view`.
    static func bodyRings(_ view: View, index: SurfaceIndex, positions: [Float], welded: [Int32], diagonal: Float,
                          limbRings: Int) -> (GuideCurves, [String: SIMD3<Float>]) {
        var curves = GuideCurves()
        var centres = [String: SIMD3<Float>]()
        for (name, px) in view.joints {
            let r = ray(camera: view.camera, pixel: px, width: imageSize, height: imageSize)
            let hits = index.allHits(origin: r.origin, direction: r.direction, maxHits: 2)
            guard let first = hits.first else { continue }
            let t = hits.count >= 2 ? (hits[0] + hits[1]) / 2 : first + 0.05 * diagonal
            centres[name] = r.origin + r.direction * t
        }
        let tri = welded
        /// Adds the ring if it passes the checks; false when the section found none or it was rejected.
        @discardableResult
        func ring(point: SIMD3<Float>, normal: SIMD3<Float>, around centre: SIMD3<Float>, maxPerimeter: Float,
                  label: String) -> Bool {
            let loops = section(positions: positions, triangles: tri, point: point, normal: normal)
            guard let loop = ringAround(loops, centre: centre, normal: normal), loop.count >= 8 else { return false }
            guard perimeter(loop) <= min(maxPerimeter, 0.6 * diagonal) else { return false }
            curves.append(resampleClosed(loop, count: 24), closed: true, label: label)
            return true
        }
        func unit(_ v: SIMD3<Float>) -> SIMD3<Float> { simd_length(v) > 1e-9 ? simd_normalize(v) : SIMD3(0, 1, 0) }

        if let neck = centres["neck"], let nose = centres["nose"] {
            ring(point: neck + (nose - neck) * 0.35, normal: unit(nose - neck), around: neck,
                 maxPerimeter: 0.35 * diagonal, label: "neck")
        }
        for side in ["left", "right"] {
            if let s = centres["shoulder.\(side)"], let e = centres["elbow.\(side)"] {
                for f: Float in [0.15, 0.25, 0.35] {
                    if ring(point: s + (e - s) * f, normal: unit(e - s), around: s,
                            maxPerimeter: 2.4 * simd_length(e - s), label: "shoulder.\(side)") { break }
                }
            }
            for (joint, parent, child) in [("elbow", "shoulder", "wrist"), ("knee", "hip", "ankle")] {
                guard let a = centres["\(parent).\(side)"], let b = centres["\(joint).\(side)"],
                      let c = centres["\(child).\(side)"] else { continue }
                let normal = unit(unit(b - a) + unit(c - b))
                let spacing = 0.12 * simd_length(b - a)
                let offsets: [Float] = limbRings >= 3 ? [-1, 0, 1] : [0]
                for (k, o) in offsets.enumerated() {
                    ring(point: b + normal * (o * spacing), normal: normal, around: b,
                         maxPerimeter: 2.4 * simd_length(b - a), label: "\(joint).\(side).\(k)")
                }
            }
        }
        var landmarks = [String: SIMD3<Float>]()
        for (k, v) in centres { landmarks[k] = v }
        return (curves, landmarks)
    }

    // MARK: debug images

    static func drawPoints(on image: CGImage, view: View) -> CGImage {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        func dot(_ p: SIMD2<Float>, _ r: CGFloat, _ c: CGColor) {
            ctx.setFillColor(c)
            ctx.fillEllipse(in: CGRect(x: CGFloat(p.x) - r, y: CGFloat(h) - CGFloat(p.y) - r, width: r * 2, height: r * 2))
        }
        for p in view.joints.values { dot(p, 6, CGColor(red: 0, green: 1, blue: 1, alpha: 1)) }
        if let f = view.face { for p in f.all { dot(p, 2.5, CGColor(red: 1, green: 1, blue: 0, alpha: 1)) } }
        return ctx.makeImage() ?? image
    }

    static func writePNG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
}
