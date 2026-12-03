import AIStudioLibrary
import AppKit
import MGDesign
import Render3D
import Retopo
import SwiftUI
import simd
import Viewer3D

/// The tool the pointer drives in retopology mode.
package enum RetopoTool: String, CaseIterable { case draw, strokes, select, relax, loopCut }

/// The kind of stroke the Strokes tool makes.
package enum RetopoStroke: String, CaseIterable { case strip, contour, fill, bridge }

/// An open manual retopology: the cage session, what it snaps to, and the cached overlay. Plain data; the overlay is
/// rebuilt by `refresh()` after every change, never in a view body.
package struct RetopoState {
    package var session: CageSession
    /// The version shown and snapped to (the sculpt).
    package var sculpt: Int
    /// The version the cage came from; nil when started empty. A saved version becomes the new base.
    var base: Int?
    package var surface: SurfaceIndex?
    var xray = false
    /// The sculpt's bounding sphere: marker normals point away from `center`.
    package var center = SIMD3<Float>.zero
    package var radius: Float = 1
    // The cached overlay.
    package var lines = Lines3D()
    package var markers: [Marker3D] = []
    var stats = CageStats()
    // Drag scratch, reused across events.
    var grabbed: Int32?
    var grabIndex = 0
    var grabStart = SIMD3<Float>.zero
    var dragIDs: [Int32] = []
    var dragStart: [Float] = []
    var dragPoints: [Float] = []
    var moved = false
    /// A shift-clicked, already selected vertex: deselected on release when the gesture did not drag.
    var pendingDeselect: Int32?
    // Tools.
    package var tool: RetopoTool = .select
    var brushRadius: Float = 60
    var brushStrength: Float = 0.5
    /// A relax stroke is under way, and whether any dab moved something.
    var brushing = false
    var relaxMoved = false
    var relaxIDs: [Int32] = []
    var relaxWeights: [Float] = []
    /// Average cage edge length (faces-mode visibility tolerance), and mirror partner counts (symmetry on).
    var avgEdge: Float = 0
    var mirrorPaired = 0
    var mirrorTotal = 0
    // Draw tool scratch: a vertex pressed (a click picks it, a drag moves it, a drop on another welds), a strip being
    // grown from a border edge (its two source and two new vertices, the press hit and the sources' start positions).
    var drawPressVertex: Int32?
    var extrudeIDs: SIMD4<Int32> = SIMD4(repeating: -1)   // a, b, na, nb
    var extrudeHit = SIMD3<Float>.zero
    var extrudeStart: [Float] = []
    var extrudePoints: [Float] = []
    var extrudeMoved = false
    /// A short notice in the status (a rejected face).
    var drawMessage: String?
    // Strokes tool.
    var stroke: RetopoStroke = .strip
    var stripWidth: Float = 30
    var contourCount = 8
    var bridgeSegments = 1
    /// The sculpt's positions and welded triangles, for contour sections.
    package var sculptPositions: [Float] = []
    package var sculptTriangles: [Int32] = []
    // Stroke scratch, reused across strokes: screen samples (x, y), surface hits and their normals (xyz).
    var stroking = false
    var strokeScreen: [Float] = []
    var strokeHits: [Float] = []
    var strokeNormals: [Float] = []
    var strokeStartEdge: SIMD2<Int32> = SIMD2(-1, -1)

    init(session: CageSession, sculpt: Int, base: Int?, surface: SurfaceIndex?) {
        self.session = session
        self.sculpt = sculpt
        self.base = base
        self.surface = surface
    }

    static func linear(_ color: NSColor, alpha: Float = 1) -> SIMD4<Float> {
        let space = NSColorSpace(cgColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)!
        let c = color.usingColorSpace(space) ?? color
        return SIMD4(Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent), alpha)
    }
    private static let edgeColors: [UInt32] = [
        Lines3D.rgba8(linear(.systemBlue, alpha: 0.75)),   // normal
        Lines3D.rgba8(linear(.systemOrange)),              // boundary
        Lines3D.rgba8(linear(.systemYellow)),              // selected
    ]
    private static let vertexColors: [SIMD4<Float>] = [linear(.systemBlue), linear(.systemRed), linear(.systemYellow)]
    private static let vertexScales: [Float] = [0.18, 0.3, 0.4]
    private static let drawColor = linear(.systemGreen)
    private static let drawLineColor = Lines3D.rgba8(linear(.systemGreen))

    /// Rebuilds the lines, markers and stats from the session.
    package mutating func refresh() {
        let (edgePos, kinds) = CageOverlay.edges(session)
        var colors = [UInt32]()
        colors.reserveCapacity(kinds.count)
        for k in kinds { colors.append(Self.edgeColors[Int(min(k, 2))]) }
        var pos = edgePos
        if tool == .draw {
            // One line between consecutive picks, in the same batch as the cage edges.
            let picks = session.drawPicks
            if picks.count > 1 {
                let cp = session.cage.positions
                for i in 1..<picks.count {
                    let a = Int(picks[i - 1]) * 3, b = Int(picks[i]) * 3
                    pos.append(contentsOf: [cp[a], cp[a + 1], cp[a + 2], cp[b], cp[b + 1], cp[b + 2]])
                    colors.append(Self.drawLineColor)
                }
            }
        }
        if tool == .strokes {
            // The live stroke on the surface, and the pending contour ring as a closed loop.
            if stroking {
                let nh = strokeHits.count / 3
                if nh > 1 {
                    for i in 1..<nh {
                        pos.append(contentsOf: strokeHits[((i - 1) * 3)..<((i + 1) * 3)])
                        colors.append(Self.drawLineColor)
                    }
                }
            }
            let ring = session.contourRing
            if ring.count > 1 {
                let cp = session.cage.positions
                for i in 0..<ring.count {
                    let a = Int(ring[i]) * 3, b = Int(ring[(i + 1) % ring.count]) * 3
                    pos.append(contentsOf: [cp[a], cp[a + 1], cp[a + 2], cp[b], cp[b + 1], cp[b + 2]])
                    colors.append(Self.drawLineColor)
                }
            }
        }
        let draped = Self.drape(pos, colors, surface: surface, step: 0.015 * radius, lift: 0.002 * radius, center: center)
        lines = Lines3D(positions: draped.positions, colors: draped.colors, width: 1.5, xray: xray)

        let vk = CageOverlay.vertices(session)
        let p = session.cage.positions
        var out = [Marker3D]()
        out.reserveCapacity(vk.count)
        for v in 0..<vk.count {
            if vk[v] == CageOverlay.VertexKind.hidden.rawValue { continue }
            let q = SIMD3(p[v * 3], p[v * 3 + 1], p[v * 3 + 2])
            let d = q - center
            let len = simd_length(d)
            let k = Int(min(vk[v], 2))
            out.append(Marker3D(position: q, normal: len > 1e-9 ? d / len : SIMD3(0, 1, 0),
                                color: Self.vertexColors[k], scale: Self.vertexScales[k]))
        }
        if tool == .draw {
            // Placed points stay visible (loose ones small), picks on top.
            func marker(_ v: Int32, _ scale: Float) {
                let q = SIMD3(p[Int(v) * 3], p[Int(v) * 3 + 1], p[Int(v) * 3 + 2])
                let d = q - center
                let len = simd_length(d)
                out.append(Marker3D(position: q, normal: len > 1e-9 ? d / len : SIMD3(0, 1, 0),
                                    color: Self.drawColor, scale: scale))
            }
            let picks = session.drawPicks
            for v in session.drawLoose where !picks.contains(v) { marker(v, 0.25) }
            for v in picks { marker(v, 0.4) }
        }
        if tool == .strokes {
            for v in session.contourRing {
                let q = SIMD3(p[Int(v) * 3], p[Int(v) * 3 + 1], p[Int(v) * 3 + 2])
                let d = q - center
                let len = simd_length(d)
                out.append(Marker3D(position: q, normal: len > 1e-9 ? d / len : SIMD3(0, 1, 0),
                                    color: Self.drawColor, scale: 0.25))
            }
        }
        markers = out
        stats = session.stats
        // Average edge length, for the faces-mode visibility tolerance.
        let (pairs, _, _) = CageEdit.edges(session.cage)
        let ne = pairs.count / 2
        var total: Float = 0
        for e in 0..<ne {
            let a = Int(pairs[2 * e]) * 3, b = Int(pairs[2 * e + 1]) * 3
            let dx = p[a] - p[b], dy = p[a + 1] - p[b + 1], dz = p[a + 2] - p[b + 2]
            total += (dx * dx + dy * dy + dz * dz).squareRoot()
        }
        avgEdge = ne > 0 ? total / Float(ne) : 0
        // Mirror partners.
        let partners = session.partners
        mirrorTotal = partners.count
        var paired = 0
        for q in partners where q >= 0 { paired += 1 }
        mirrorPaired = paired
    }

    /// Long edges (a hand-drawn quad's sides, a few strips across a limb) are straight chords that dip under a curved
    /// sculpt and get hidden by the depth test. Each edge longer than `step` is drawn as up to 16 pieces whose inner
    /// points are put on the surface (one closestPoints call for all of them) and lifted a little away from `center`.
    /// Short edges (a dense cage) pass through untouched.
    static func drape(_ pos: [Float], _ colors: [UInt32], surface: SurfaceIndex?, step: Float, lift: Float,
                      center: SIMD3<Float>) -> (positions: [Float], colors: [UInt32]) {
        guard let surface, step > 0 else { return (pos, colors) }
        let n = colors.count
        // Pass 1: pieces per segment and the inner points to snap.
        var pieces = [Int32](repeating: 1, count: n)
        var inner = [Float]()
        for i in 0..<n {
            let a = SIMD3(pos[i * 6], pos[i * 6 + 1], pos[i * 6 + 2]), b = SIMD3(pos[i * 6 + 3], pos[i * 6 + 4], pos[i * 6 + 5])
            let k = min(16, Int((simd_distance(a, b) / step).rounded(.up)))
            if k < 2 { continue }
            pieces[i] = Int32(k)
            for j in 1..<k {
                let q = a + (b - a) * (Float(j) / Float(k))
                inner.append(q.x); inner.append(q.y); inner.append(q.z)
            }
        }
        if inner.isEmpty { return (pos, colors) }
        let snapped = surface.closestPoints(inner).points
        // Pass 2: write the pieces.
        var outPos = [Float](), outCol = [UInt32]()
        outPos.reserveCapacity(pos.count + inner.count * 2); outCol.reserveCapacity(n + inner.count / 3)
        var c = 0
        for i in 0..<n {
            let k = Int(pieces[i])
            if k < 2 {
                outPos.append(contentsOf: pos[(i * 6)..<(i * 6 + 6)]); outCol.append(colors[i])
                continue
            }
            var prev = SIMD3(pos[i * 6], pos[i * 6 + 1], pos[i * 6 + 2])
            for j in 1...k {
                var q: SIMD3<Float>
                if j == k {
                    q = SIMD3(pos[i * 6 + 3], pos[i * 6 + 4], pos[i * 6 + 5])
                } else {
                    q = SIMD3(snapped[c * 3], snapped[c * 3 + 1], snapped[c * 3 + 2]); c += 1
                    let d = q - center
                    let len = simd_length(d)
                    if len > 1e-9 { q += d / len * lift }
                }
                outPos.append(prev.x); outPos.append(prev.y); outPos.append(prev.z)
                outPos.append(q.x); outPos.append(q.y); outPos.append(q.z)
                outCol.append(colors[i])
                prev = q
            }
        }
        return (outPos, outCol)
    }

    /// Selected count in the current mode.
    var selectedCount: Int {
        session.mode == .vertices ? session.selectedVertices.reduce(0) { $0 + ($1 ? 1 : 0) }
                                  : session.selectedFaces.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
}

// MARK: actions and interaction

extension Object3DDocument {
    /// Runs a change on the open retopology in place (no copy of the cage) and rebuilds the overlay.
    private func editRetopo(refresh: Bool = true, _ body: (inout RetopoState) -> Void) {
        guard retopo != nil else { return }
        body(&retopo!)
        if refresh { retopo!.refresh() }
    }

    package func retopoSetMode(_ mode: CageSelectMode) {
        editRetopo { $0.session.mode = mode; $0.session.clearSelection() }
    }
    package func retopoToggleXray() { editRetopo { $0.xray.toggle() } }
    package func retopoDelete() { editRetopo { $0.session.deleteSelection() } }
    package func retopoMerge() { editRetopo { $0.session.mergeSelection(surface: $0.surface) } }
    package func retopoSetTool(_ tool: RetopoTool) {
        // Leaving the Draw tool drops half-built points; the overlay depends on the tool.
        editRetopo {
            if $0.tool == .draw && tool != .draw { $0.session.drawCancel() }
            if $0.tool == .strokes && tool != .strokes { $0.session.endContours(); $0.stroking = false }
            $0.tool = tool
        }
    }
    package func retopoSetStroke(_ s: RetopoStroke) {
        editRetopo { if $0.stroke == .contour && s != .contour { $0.session.endContours() }; $0.stroke = s }
    }
    package func retopoEndContours() { editRetopo { $0.session.endContours() } }
    /// Bridges the two selected border loops (or spans).
    package func retopoBridge() {
        var text: String?
        editRetopo { st in
            guard let r = st.session.bridgeSelection(segments: st.bridgeSegments, surface: st.surface) else {
                text = "Select two border loops (or two border spans) to bridge"; return
            }
            if r.quads + r.triangles == 0 { text = r.rejected > 0 ? "That bridge would overlap the cage" : "Nothing to bridge there" }
            else if r.triangles > 0 { text = "Bridged with \(r.triangles) triangle(s): the loops have different counts" }
        }
        if let text { retopoNotice(text) }
    }
    package func retopoDrawCancel() { editRetopo { $0.session.drawCancel(); $0.drawMessage = nil } }
    /// Makes a face from the picks; a rejected one (it would overlap the cage) says so for a few seconds.
    package func retopoMakeFace() {
        var rejected = false
        editRetopo { st in
            if st.session.drawCommit(normal: nil) == nil { rejected = true } else { st.drawMessage = nil }
        }
        if rejected { retopoNotice("That face would overlap the cage") }
    }
    /// Shows a notice in the status and clears it after 4 s (if it is still the same text).
    private func retopoNotice(_ text: String) {
        editRetopo(refresh: false) { $0.drawMessage = text }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.retopo?.drawMessage == text { self?.retopo?.drawMessage = nil }
        }
    }
    package func retopoSetSymmetry(_ axis: SymmetryAxis?) {
        editRetopo { st in
            let tol = 0.005 * st.radius
            if let axis {
                st.session.setSymmetry(Symmetry.Plane(axis: axis, offset: st.center[axis.index]), tolerance: tol)
            } else {
                st.session.setSymmetry(nil, tolerance: tol)
            }
        }
    }
    package func retopoBeginSlide() { editRetopo(refresh: false) { $0.session.beginSlide() } }
    package func retopoSlide(_ amount: Float) { editRetopo { $0.session.slide(amount, surface: $0.surface) } }
    package func retopoEndSlide() { editRetopo { $0.session.endSlide() } }
    package func retopoDissolveLoop() { editRetopo { $0.session.dissolveLoop() } }
    package func retopoUndo() { editRetopo { $0.session.undo() } }
    package func retopoRedo() { editRetopo { $0.session.redo() } }

    /// Merge needs two or more selected vertices in vertices mode.
    package var retopoCanMerge: Bool {
        guard let r = retopo, r.session.mode == .vertices else { return false }
        return r.selectedCount >= 2
    }

    /// Is the cage point visible from the camera (x-ray: always)? Casts toward it and compares with the surface hit.
    private func retopoVisible(_ p: SIMD3<Float>, tolerance: Float? = nil) -> Bool {
        guard let r = retopo else { return false }
        if r.xray { return true }
        guard let cam = viewHandle.cameraPosition, let picking = viewHandle.view?.picking else { return true }
        let d = p - cam
        let dist = simd_length(d)
        if dist < 1e-9 { return true }
        guard let hit = picking.intersect(origin: cam, direction: d / dist) else { return true }
        return hit.distance >= dist - (tolerance ?? 0.01 * r.radius)
    }

    /// The edit gestures of the viewer in retopology mode.
    package func retopoHooks() -> Model3DEditHooks {
        Model3DEditHooks(
            press: { [unowned self] point, mods in retopoPress(point, mods) },
            drag: { [unowned self] point in retopoDrag(point) },
            release: { [unowned self] _ in retopoRelease() },
            click: { [unowned self] point, mods in retopoClick(point, mods) })
    }

    private func retopoPress(_ point: CGPoint, _ mods: NSEvent.ModifierFlags) -> Bool {
        // Option-click picks a loop or ring: let the click through.
        if mods.contains(.option) { return false }
        guard let r = retopo else { return false }
        switch r.tool {
        case .loopCut: return false
        case .draw: return retopoDrawPress(point)
        case .strokes: return retopoStrokePress(point)
        case .relax:
            guard viewHandle.surfaceHit(point) != nil else { return false }
            editRetopo(refresh: false) { st in
                st.session.checkpoint()
                st.brushing = true
                st.relaxMoved = false
            }
            retopoDab(point)
            return true
        case .select: break
        }
        guard r.session.mode == .vertices, let vp = viewHandle.viewProjection,
              let size = viewHandle.viewportSize else { return false }
        let cage = r.session.cage
        guard let v = CagePick.nearestVertex(cage, at: SIMD2(Float(point.x), Float(point.y)), radius: 10,
                                             viewProjection: vp, viewport: size,
                                             isVisible: { retopoVisible(cage.position(Int($0))) }) else { return false }
        let shift = mods.contains(.shift)
        editRetopo(refresh: false) { st in
            st.pendingDeselect = nil
            if !st.session.selectedVertices[Int(v)] { st.session.selectVertex(v, extend: shift) }
            else if shift { st.pendingDeselect = v }
            st.session.checkpoint()
            st.grabbed = v
            st.dragIDs = st.session.selectedVertexIDs
            st.grabIndex = st.dragIDs.firstIndex(of: v) ?? 0
            st.dragStart.removeAll(keepingCapacity: true)
            for id in st.dragIDs {
                let o = Int(id) * 3
                st.dragStart.append(contentsOf: st.session.cage.positions[o..<(o + 3)])
            }
            let g = Int(v) * 3
            st.grabStart = SIMD3(st.session.cage.positions[g], st.session.cage.positions[g + 1], st.session.cage.positions[g + 2])
            st.moved = false
            st.refresh()
        }
        return true
    }

    /// One relax dab: the visible on-screen vertices within the brush radius of the pointer, weighted by a smoothstep
    /// falloff, relaxed in a single batch.
    private func retopoDab(_ point: CGPoint) {
        guard retopo != nil, let vp = viewHandle.viewProjection, let size = viewHandle.viewportSize else { return }
        var ids = retopo!.relaxIDs, weights = retopo!.relaxWeights
        retopo!.relaxIDs = []; retopo!.relaxWeights = []
        ids.removeAll(keepingCapacity: true)
        weights.removeAll(keepingCapacity: true)
        let radius = retopo!.brushRadius
        let (xy, on) = CagePick.project(retopo!.session.cage.positions, viewProjection: vp, viewport: size)
        let px = Float(point.x), py = Float(point.y)
        let r2 = radius * radius
        for v in 0..<on.count where on[v] {
            let dx = xy[v * 2] - px, dy = xy[v * 2 + 1] - py
            let d2 = dx * dx + dy * dy
            if d2 > r2 { continue }
            if !retopoVisible(retopo!.session.cage.position(v)) { continue }
            let t = (d2.squareRoot() / radius)
            let s = t * t * (3 - 2 * t)
            ids.append(Int32(v)); weights.append(1 - s)
        }
        editRetopo { st in
            if !ids.isEmpty {
                st.session.relax(ids, weights: weights, strength: st.brushStrength, surface: st.surface)
                st.relaxMoved = true
            }
            st.relaxIDs = ids; st.relaxWeights = weights
        }
    }

    /// Screen position of a point (nil when behind the camera).
    private func retopoScreen(_ p: SIMD3<Float>) -> SIMD2<Float>? {
        guard let vp = viewHandle.viewProjection, let size = viewHandle.viewportSize else { return nil }
        let (xy, on) = CagePick.project([p.x, p.y, p.z], viewProjection: vp, viewport: size)
        return on[0] ? SIMD2(xy[0], xy[1]) : nil
    }

    /// The visible cage vertex nearest a screen point within 10 points, leaving out `excluding`.
    private func retopoVertex(at xy: SIMD2<Float>, excluding: [Int32]) -> Int32? {
        guard let r = retopo, let vp = viewHandle.viewProjection, let size = viewHandle.viewportSize else { return nil }
        let cage = r.session.cage
        return CagePick.nearestVertex(cage, at: xy, radius: 10, viewProjection: vp, viewport: size,
                                      isVisible: { !excluding.contains($0) && retopoVisible(cage.position(Int($0))) })
    }

    /// Quad Draw press: a cage vertex (pick / move / weld), a border edge (grow a strip), else the camera.
    private func retopoDrawPress(_ point: CGPoint) -> Bool {
        let xy = SIMD2(Float(point.x), Float(point.y))
        if let v = retopoVertex(at: xy, excluding: []) {
            editRetopo(refresh: false) { st in
                st.session.checkpoint()
                st.drawPressVertex = v
                st.grabbed = v
                st.dragIDs = [v]
                st.grabIndex = 0
                let o = Int(v) * 3
                st.dragStart.removeAll(keepingCapacity: true)
                st.dragStart.append(contentsOf: st.session.cage.positions[o..<(o + 3)])
                st.grabStart = SIMD3(st.dragStart[0], st.dragStart[1], st.dragStart[2])
                st.moved = false
            }
            return true
        }
        guard let (a, b) = retopoEdge(point, radius: 8), let r = retopo,
              CageDraw.isBoundaryEdge(r.session.cage, a, b), let hit = viewHandle.surfaceHit(point) else { return false }
        var began = false
        editRetopo { st in
            guard let (na, nb) = st.session.beginExtrude(a, b) else { return }
            began = true
            st.extrudeIDs = SIMD4(a, b, na, nb)
            st.extrudeHit = hit.position
            let pa = st.session.cage.position(Int(a)), pb = st.session.cage.position(Int(b))
            st.extrudeStart = [pa.x, pa.y, pa.z, pb.x, pb.y, pb.z]
            st.extrudeMoved = false
        }
        return began
    }

    private func retopoDrawDragStrip(_ hit: PickHit) {
        editRetopo { st in
            let d = hit.position - st.extrudeHit
            let s = st.extrudeStart
            st.extrudePoints.removeAll(keepingCapacity: true)
            st.extrudePoints.append(contentsOf: [s[0] + d.x, s[1] + d.y, s[2] + d.z, s[3] + d.x, s[4] + d.y, s[5] + d.z])
            if let surface = st.surface { st.extrudePoints = surface.closestPoints(st.extrudePoints).points }
            let e = st.extrudePoints
            st.session.moveExtrude(SIMD3(e[0], e[1], e[2]), SIMD3(e[3], e[4], e[5]))
            st.extrudeMoved = true
        }
    }

    private func retopoDrawRelease() {
        guard let r = retopo else { return }
        if r.extrudeIDs.x >= 0 {
            let ids = r.extrudeIDs
            let all = [ids.x, ids.y, ids.z, ids.w]
            var welds: [(Int32, Int32)] = []
            if r.extrudeMoved {
                var used: [Int32] = []
                for n in [ids.z, ids.w] {
                    guard let xy = retopoScreen(r.session.cage.position(Int(n))),
                          let w = retopoVertex(at: xy, excluding: all + used) else { continue }
                    welds.append((n, w)); used.append(w)
                }
            }
            editRetopo { st in
                st.session.endExtrude(welds: welds)
                st.extrudeIDs = SIMD4(repeating: -1)
                st.extrudeMoved = false
            }
            return
        }
        guard let v = r.drawPressVertex else { return }
        if !r.moved {
            let normal = retopoScreen(r.session.cage.position(Int(v)))
                .flatMap { viewHandle.surfaceHit(CGPoint(x: Double($0.x), y: Double($0.y))) }?.normal
            editRetopo { st in
                st.session.discardCheckpoint()
                _ = st.session.drawPick(v, normal: normal)
                st.drawMessage = nil
            }
        } else if let xy = retopoScreen(r.session.cage.position(Int(v))), let w = retopoVertex(at: xy, excluding: [v]) {
            editRetopo { $0.session.weld(v, into: w) }
        }
        editRetopo(refresh: false) { st in
            st.drawPressVertex = nil
            st.grabbed = nil
            st.moved = false
            st.dragIDs.removeAll(keepingCapacity: true)
        }
    }

    private func retopoDrag(_ point: CGPoint) {
        if retopo?.stroking == true { retopoStrokeDrag(point); return }
        if retopo?.brushing == true { retopoDab(point); return }
        if retopo?.extrudeIDs.x ?? -1 >= 0 {
            if let hit = viewHandle.surfaceHit(point) { retopoDrawDragStrip(hit) }
            return
        }
        guard retopo?.grabbed != nil, let hit = viewHandle.surfaceHit(point) else { return }
        editRetopo { st in
            let n = st.dragIDs.count
            if n == 0 { return }
            let delta = hit.position - st.grabStart
            st.dragPoints.removeAll(keepingCapacity: true)
            for i in 0..<n {
                st.dragPoints.append(st.dragStart[i * 3] + delta.x)
                st.dragPoints.append(st.dragStart[i * 3 + 1] + delta.y)
                st.dragPoints.append(st.dragStart[i * 3 + 2] + delta.z)
            }
            if let surface = st.surface, n > 1 { st.dragPoints = surface.closestPoints(st.dragPoints).points }
            // The grabbed vertex sits exactly under the pointer.
            let g = st.grabIndex * 3
            st.dragPoints[g] = hit.position.x; st.dragPoints[g + 1] = hit.position.y; st.dragPoints[g + 2] = hit.position.z
            st.session.setPositions(st.dragIDs, st.dragPoints)
            st.moved = true
        }
    }

    private func retopoRelease() {
        if retopo?.stroking == true { retopoStrokeRelease(); return }
        if retopo?.tool == .draw && (retopo?.drawPressVertex != nil || (retopo?.extrudeIDs.x ?? -1) >= 0) {
            retopoDrawRelease()
            return
        }
        editRetopo { st in
            if st.brushing {
                if !st.relaxMoved { st.session.discardCheckpoint() }
                st.brushing = false
                st.relaxMoved = false
            }
            if !st.moved && st.grabbed != nil {
                st.session.discardCheckpoint()
                if let v = st.pendingDeselect { st.session.deselectVertex(v) }
            }
            st.pendingDeselect = nil
            st.grabbed = nil
            st.moved = false
            st.dragIDs.removeAll(keepingCapacity: true)
        }
    }

    // MARK: strokes

    /// Starts a strip or contour stroke. A strip needs a surface hit (else the camera moves); a contour always starts.
    private func retopoStrokePress(_ point: CGPoint) -> Bool {
        guard let r = retopo else { return false }
        let hit = viewHandle.surfaceHit(point)
        switch r.stroke {
        case .fill, .bridge: return false
        case .strip: if hit == nil { return false }
        case .contour: break
        }
        var startEdge = SIMD2<Int32>(-1, -1)
        if r.stroke == .strip, let (a, b) = retopoEdge(point, radius: 8), CageDraw.isBoundaryEdge(r.session.cage, a, b) {
            startEdge = SIMD2(a, b)
        }
        editRetopo(refresh: false) { st in
            st.stroking = true
            st.strokeScreen.removeAll(keepingCapacity: true)
            st.strokeHits.removeAll(keepingCapacity: true)
            st.strokeNormals.removeAll(keepingCapacity: true)
            st.strokeStartEdge = startEdge
            st.strokeScreen.append(Float(point.x)); st.strokeScreen.append(Float(point.y))
            if let hit { Self.appendHit(&st, hit) }
            st.refresh()
        }
        return true
    }

    private static func appendHit(_ st: inout RetopoState, _ hit: PickHit) {
        st.strokeHits.append(hit.position.x); st.strokeHits.append(hit.position.y); st.strokeHits.append(hit.position.z)
        st.strokeNormals.append(hit.normal.x); st.strokeNormals.append(hit.normal.y); st.strokeNormals.append(hit.normal.z)
    }

    private func retopoStrokeDrag(_ point: CGPoint) {
        let hit = viewHandle.surfaceHit(point)
        editRetopo { st in
            st.strokeScreen.append(Float(point.x)); st.strokeScreen.append(Float(point.y))
            guard let hit else { return }
            let n = st.strokeHits.count
            if n >= 3 {
                let last = SIMD3(st.strokeHits[n - 3], st.strokeHits[n - 2], st.strokeHits[n - 1])
                if simd_distance(last, hit.position) < 0.002 * st.radius { return }
            }
            Self.appendHit(&st, hit)
        }
    }

    /// World units per view point at `hit`: the distance to the camera times the angle of a 10-point step.
    private func retopoWorldPerPoint(at hit: SIMD3<Float>, screen: SIMD2<Float>) -> Float? {
        guard let cam = viewHandle.cameraPosition,
              let r0 = viewHandle.ray(CGPoint(x: Double(screen.x), y: Double(screen.y))),
              let r1 = viewHandle.ray(CGPoint(x: Double(screen.x) + 10, y: Double(screen.y))) else { return nil }
        let cosA = max(-1, min(1, simd_dot(simd_normalize(r0.direction), simd_normalize(r1.direction))))
        return simd_distance(cam, hit) * acos(cosA) / 10
    }

    private func retopoStrokeRelease() {
        guard let r = retopo else { return }
        var text: String?
        switch r.stroke {
        case .strip:
            let nh = r.strokeHits.count / 3
            if nh >= 2, r.strokeScreen.count >= 2 {
                let first = SIMD3(r.strokeHits[0], r.strokeHits[1], r.strokeHits[2])
                if let wpp = retopoWorldPerPoint(at: first, screen: SIMD2(r.strokeScreen[0], r.strokeScreen[1])), wpp > 0 {
                    let w = r.stripWidth * wpp
                    let edge = r.strokeStartEdge
                    editRetopo(refresh: false) { st in
                        let n = st.session.strokeStrip(st.strokeHits, normals: st.strokeNormals, width: w,
                                                       startEdge: edge.x >= 0 ? (edge.x, edge.y) : nil,
                                                       weldRadius: 0.4 * w, surface: st.surface)
                        if n == 0 { text = "That strip would overlap the cage" }
                    }
                }
            }
        case .contour:
            let ns = r.strokeScreen.count / 2, nh = r.strokeHits.count / 3
            let x0 = ns >= 2 ? r.strokeScreen[0] : 0, y0 = ns >= 2 ? r.strokeScreen[1] : 0
            let x1 = ns >= 2 ? r.strokeScreen[(ns - 1) * 2] : 0, y1 = ns >= 2 ? r.strokeScreen[(ns - 1) * 2 + 1] : 0
            // The ring is the one under the middle of the stroke on screen (a fast drag gives few samples, so the
            // middle sample can sit on a neighbouring arm); else the middle surface sample.
            let midHit = ns >= 2 ? viewHandle.surfaceHit(CGPoint(x: Double((x0 + x1) / 2), y: Double((y0 + y1) / 2)))?.position : nil
            if ns >= 2, nh >= 1 || midHit != nil {
                if ((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0)).squareRoot() >= 12,
                   let cam = viewHandle.cameraPosition,
                   let a = viewHandle.ray(CGPoint(x: Double(x0), y: Double(y0))),
                   let b = viewHandle.ray(CGPoint(x: Double(x1), y: Double(y1))) {
                    let cross = simd_cross(simd_normalize(a.direction), simd_normalize(b.direction))
                    if simd_length(cross) > 1e-9 {
                        let mid = nh / 2
                        let middle = midHit ?? SIMD3(r.strokeHits[mid * 3], r.strokeHits[mid * 3 + 1], r.strokeHits[mid * 3 + 2])
                        let loops = PlaneSection.section(positions: r.sculptPositions, triangles: r.sculptTriangles,
                                                         point: cam, normal: simd_normalize(cross))
                        if let i = PlaneSection.nearestLoop(loops, to: middle) {
                            var flat = [Float]()
                            flat.reserveCapacity(loops[i].count * 3)
                            for p in loops[i] { flat.append(p.x); flat.append(p.y); flat.append(p.z) }
                            editRetopo(refresh: false) { st in
                                _ = st.session.addContour(flat, count: st.contourCount, surface: st.surface)
                            }
                        } else { text = "No ring there: draw across a limb" }
                    }
                }
            }
        case .fill, .bridge: break
        }
        editRetopo { st in
            st.stroking = false
            st.strokeScreen.removeAll(keepingCapacity: true)
            st.strokeHits.removeAll(keepingCapacity: true)
            st.strokeNormals.removeAll(keepingCapacity: true)
            st.strokeStartEdge = SIMD2(-1, -1)
        }
        if let text { retopoNotice(text) }
    }

    /// Fill: click a hole's border. Bridge: click border loops to select them.
    private func retopoStrokeClick(_ point: CGPoint) {
        guard let r = retopo else { return }
        switch r.stroke {
        case .strip, .contour: return
        case .fill:
            guard let (a, b) = retopoEdge(point, radius: 14), CageDraw.isBoundaryEdge(r.session.cage, a, b) else {
                retopoNotice("Click the border of a closed hole"); return
            }
            var ok = false
            editRetopo { st in ok = st.session.fillHole(a, b, surface: st.surface) != nil }
            if !ok { retopoNotice("Click the border of a closed hole") }
        case .bridge:
            if let (a, b) = retopoEdge(point, radius: 10), CageDraw.isBoundaryEdge(r.session.cage, a, b) {
                editRetopo { $0.session.selectBorder(a, b, extend: true) }
            } else {
                editRetopo { $0.session.clearSelection() }
            }
        }
    }

    /// The cage edge under the pointer (midpoint visible), within `radius` points.
    private func retopoEdge(_ point: CGPoint, radius: Float) -> (Int32, Int32)? {
        guard let r = retopo, let vp = viewHandle.viewProjection, let size = viewHandle.viewportSize else { return nil }
        // A long edge (a contour ring's) is a chord whose midpoint sits inside the sculpt; the overlay drapes it on the
        // surface, so test the midpoint put on the surface (only for the few candidates tried).
        let surface = r.surface
        return CagePick.nearestEdge(r.session.cage, at: SIMD2(Float(point.x), Float(point.y)), radius: radius,
                                    viewProjection: vp, viewport: size, isVisible: { p in
            guard let q = surface?.closestPoints([p.x, p.y, p.z]).points, q.count == 3 else { return retopoVisible(p) }
            return retopoVisible(SIMD3(q[0], q[1], q[2]))
        })
    }

    private func retopoClick(_ point: CGPoint, _ mods: NSEvent.ModifierFlags) {
        guard let r = retopo else { return }
        let shift = mods.contains(.shift)
        if mods.contains(.option) {
            if let (a, b) = retopoEdge(point, radius: 10) {
                if r.session.mode == .vertices { editRetopo { $0.session.selectLoop(a, b, extend: shift) } }
                else { editRetopo { $0.session.selectRing(a, b, extend: shift) } }
            }
            return
        }
        switch r.tool {
        case .relax: return
        case .strokes:
            retopoStrokeClick(point)
            return
        case .draw:
            if let hit = viewHandle.surfaceHit(point) {
                editRetopo { st in _ = st.session.drawPoint(hit.position, normal: hit.normal); st.drawMessage = nil }
            }
            return
        case .loopCut:
            // A plain click cuts inside the quad patch (the cut ends in pentagons at the next poles); Shift cuts the
            // whole ring through poles (it can wind around an irregular remesh).
            if let (a, b) = retopoEdge(point, radius: 12) {
                editRetopo { $0.session.insertLoop(a, b, t: 0.5, stopAtPoles: !shift, surface: $0.surface) }
            }
            return
        case .select: break
        }
        if r.session.mode == .faces, let vp = viewHandle.viewProjection, let size = viewHandle.viewportSize {
            let tol = max(0.01 * r.radius, 2 * r.avgEdge)
            if let f = CagePick.face(r.session.cage, at: SIMD2(Float(point.x), Float(point.y)), viewProjection: vp,
                                     viewport: size, isVisible: { retopoVisible($0, tolerance: tol) }) {
                editRetopo { $0.session.selectFace(f, extend: shift) }
                return
            }
        }
        if !shift { editRetopo { $0.session.clearSelection() } }
    }
}

// MARK: bar

/// The bar over the bottom of the viewer in retopology mode.
package struct Object3DRetopoBar: View {
    @Environment(Objects3DModel.self) private var model
    @Bindable package var doc: Object3DDocument
    @Binding package var confirmDiscard: Bool
    @State private var slideValue: Float = 0
    @State private var sliding = false

    package var body: some View {
        // One row when it fits, else status and modes over the actions (a narrow viewer, e.g. Compare): buttons keep
        // their natural width instead of shrinking to empty boxes.
        Group {
            if let r = doc.retopo {
                VStack(alignment: .leading, spacing: 6) {
                    // The tool's extra row (brush sliders, loop controls) goes on top: the bar grows upward from the
                    // bottom of the viewer, so the main rows below stay where they are when it comes and goes.
                    if r.tool == .relax || r.tool == .draw || r.tool == .strokes || r.session.loop != nil {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { extras(r) }
                            VStack(alignment: .leading, spacing: 6) { extras(r, stacked: true) }
                        }
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { info(r); modes(r); actions(r) }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) { info(r); modes(r) }
                            HStack(spacing: 8) { Spacer(minLength: 0); actions(r) }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) { info(r); modes(r, options: false) }
                            HStack(spacing: 8) { viewOptions(r); Spacer(minLength: 0); actions(r) }
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            info(r)
                            HStack(spacing: 8) { modes(r, options: false); Spacer(minLength: 0) }
                            HStack(spacing: 8) { viewOptions(r); actions(r, compact: true) }
                        }
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { starting }
                    VStack(alignment: .leading, spacing: 6) { startingButtons }
                }
            }
        }
        .buttonStyle(.mg(.bordered))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: MGRadius.md, style: .continuous).fill(MG.barOverContent))
        .mgTestAnchor("object3d-retopo-bar")
    }

    private func start(_ how: RetopoStart) {
        Task { @MainActor in
            do { try await model.enterRetopoStarting(doc, how) }
            catch is CancellationError {}
            catch { doc.error = error.localizedDescription }
        }
    }

    @ViewBuilder private var starting: some View {
        if doc.retopoLoading {
            ProgressView().controlSize(.small)
            Text("Loading…").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            Spacer(minLength: 8)
        } else {
            Text("Start retopology:").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize()
            Spacer(minLength: 8)
            startChoices
        }
        Button("Done") { doc.retopoMode = false }.keyboardShortcut(.cancelAction).fixedSize()
    }

    /// The narrow form: the label over the choices.
    @ViewBuilder private var startingButtons: some View {
        if doc.retopoLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading…").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
                Spacer(minLength: 0)
                Button("Done") { doc.retopoMode = false }.keyboardShortcut(.cancelAction).fixedSize()
            }
        } else {
            Text("Start retopology:").font(.mgFootnote).foregroundStyle(MG.secondaryLabel)
            HStack(spacing: 8) {
                startChoices
                Button("Done") { doc.retopoMode = false }.keyboardShortcut(.cancelAction).fixedSize()
            }
        }
    }

    @ViewBuilder private var startChoices: some View {
        if (doc.project.currentVersion?.quads ?? 0) > 0 {
            Button("Edit These Quads") { start(.current) }.fixedSize()
        }
        Button("Auto Remesh First") { start(.autoRemesh) }.disabled(doc.isBusy).fixedSize()
        Button("Start Empty") { start(.empty) }.fixedSize()
    }

    private func status(_ r: RetopoState) -> String {
        if let m = r.drawMessage { return m }
        var parts = ["\(r.stats.quads) quads"]
        if r.stats.triangles > 0 { parts.append("\(r.stats.triangles) triangles") }
        if r.stats.ngons > 0 { parts.append("\(r.stats.ngons) n-gons") }
        parts.append("\(r.stats.poles) poles")
        parts.append("\(r.selectedCount) selected")
        if r.session.symmetry != nil {
            parts.append("mirror \(r.mirrorPaired.formatted())/\(r.mirrorTotal.formatted())")
        }
        return parts.joined(separator: " · ")
    }

    private func info(_ r: RetopoState) -> some View {
        Text(status(r)).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1).fixedSize()
    }

    /// The mode and tool pickers, then (unless `options` is false) the Symmetry menu and X-ray.
    @ViewBuilder private func modes(_ r: RetopoState, options: Bool = true) -> some View {
        Spacer(minLength: 8)
        MGSegmentedPicker(selection: Binding(get: { doc.retopo?.session.mode ?? .vertices },
                                             set: { doc.retopoSetMode($0) }),
                          options: [(CageSelectMode.vertices, "Vertices"), (CageSelectMode.faces, "Faces")])
            .frame(width: 150)
        MGSegmentedPicker(selection: Binding(get: { doc.retopo?.tool ?? .select },
                                             set: { doc.retopoSetTool($0) }),
                          options: [(RetopoTool.draw, "Draw"), (RetopoTool.strokes, "Strokes"), (RetopoTool.select, "Select"), (RetopoTool.relax, "Relax"), (RetopoTool.loopCut, "Loop Cut")])
            .frame(width: 400)
            .mgHelp("Draw quads on the model (click points, grow strips from border edges), lay strips, rings, fills and bridges with Strokes, select and move, brush to relax the cage, or click an edge to cut a loop up to the next poles (Shift: the whole ring). Option-click picks a loop (a ring in faces mode)")
            .mgTestAnchor("object3d-retopo-tool")
        if options { viewOptions(r) }
    }

    @ViewBuilder private func viewOptions(_ r: RetopoState) -> some View {
        MGMenuButton(kind: .bordered) {
            MGMenuItem.button("Off") { doc.retopoSetSymmetry(nil) }
            MGMenuItem.button("X") { doc.retopoSetSymmetry(.x) }
            MGMenuItem.button("Y") { doc.retopoSetSymmetry(.y) }
            MGMenuItem.button("Z") { doc.retopoSetSymmetry(.z) }
        } label: {
            HStack(spacing: 6) {
                Text("Symmetry: \(r.session.symmetry.map { $0.axis.rawValue.uppercased() } ?? "Off")")
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).foregroundStyle(MG.secondaryLabel)
            }
        }
        .fixedSize()
        .mgHelp("Mirror moves, selection, merges, loop cuts and relax across a plane through the model's centre")
        .mgTestAnchor("object3d-retopo-symmetry")
        Button { doc.retopoToggleXray() } label: { Label("X-ray", systemImage: "eye") }
            .buttonStyle(.mg(r.xray ? .prominent : .bordered))
            .fixedSize()
            .mgHelp("Show the whole cage through the model, and pick hidden vertices")
    }

    /// The brush sliders (Relax tool) and the loop controls (a selected loop).
    @ViewBuilder private func extras(_ r: RetopoState, stacked: Bool = false) -> some View {
        if r.tool == .draw {
            let hint = "Click the model to place points · 4 make a quad · click a vertex to use it · drag a border edge to grow a strip · drop a vertex on another to weld"
            if stacked {
                Text(hint).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(hint).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1).fixedSize()
            }
            if !r.session.drawPicks.isEmpty {
                Button("Make Face") { doc.retopoMakeFace() }
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(r.session.drawPicks.count < 3 || r.session.drawPicks.count > 4)
                    .fixedSize()
                    .mgHelp("Make a triangle or quad from the picked points (Return)")
                Button("Cancel Points") { doc.retopoDrawCancel() }
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
                    .mgHelp("Drop the picked points (Escape)")
            }
        }
        if r.tool == .strokes {
            MGSegmentedPicker(selection: Binding(get: { doc.retopo?.stroke ?? .strip },
                                                 set: { doc.retopoSetStroke($0) }),
                              options: [(RetopoStroke.strip, "Strip"), (RetopoStroke.contour, "Contour"),
                                        (RetopoStroke.fill, "Fill"), (RetopoStroke.bridge, "Bridge")])
                .frame(width: 300)
                .mgTestAnchor("object3d-retopo-stroke")
            switch r.stroke {
            case .strip:
                Text("Width").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize()
                MGSlider(value: Binding(get: { doc.retopo?.stripWidth ?? 30 },
                                        set: { v in doc.retopo?.stripWidth = v }), in: 10...120)
                    .frame(width: 120)
                strokeHint("Drag on the model to lay a strip · start on a border edge to continue it", stacked)
            case .contour:
                Text("Segments").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize()
                Stepper(value: Binding(get: { doc.retopo?.contourCount ?? 8 }, set: { v in doc.retopo?.contourCount = v }),
                        in: 4...32) { Text("\(r.contourCount)").font(.mgFootnote) }
                    .fixedSize()
                strokeHint("Draw across a limb for a ring · each next ring joins into a tube", stacked)
                if !r.session.contourRing.isEmpty {
                    Button("End Tube") { doc.retopoEndContours() }
                        .keyboardShortcut(.cancelAction)
                        .fixedSize()
                        .mgHelp("Stop joining rings (Escape)")
                }
            case .fill:
                strokeHint("Click the border of a hole to fill it with quads", stacked)
            case .bridge:
                strokeHint("Click two border loops (or select border vertices), then Bridge", stacked)
                Text("Segments").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize()
                Stepper(value: Binding(get: { doc.retopo?.bridgeSegments ?? 1 }, set: { v in doc.retopo?.bridgeSegments = v }),
                        in: 1...8) { Text("\(r.bridgeSegments)").font(.mgFootnote) }
                    .fixedSize()
                Button("Bridge") { doc.retopoBridge() }
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(r.selectedCount == 0)
                    .fixedSize()
                    .mgHelp("Bridge the two selected border loops with quads (Return)")
            }
        }
        if r.tool == .relax {
            Text("Size").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize()
            MGSlider(value: Binding(get: { doc.retopo?.brushRadius ?? 60 },
                                    set: { v in doc.retopo?.brushRadius = v }), in: 20...200)
                .frame(width: 120)
            Text("Strength").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize()
            MGSlider(value: Binding(get: { doc.retopo?.brushStrength ?? 0.5 },
                                    set: { v in doc.retopo?.brushStrength = v }), in: 0.1...1)
                .frame(width: 120)
        }
        if r.session.loop != nil {
            Text("Slide").font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize()
            Slider(value: $slideValue, in: -1...1) { editing in
                if editing { sliding = true; doc.retopoBeginSlide() }
                else { sliding = false; doc.retopoEndSlide(); slideValue = 0 }
            }
            .frame(width: 140)
            .onChange(of: slideValue) { _, v in if sliding { doc.retopoSlide(v) } }
            .mgHelp("Slide the selected loop along its neighbours")
            .mgTestAnchor("object3d-retopo-slide")
            Button("Dissolve Loop") { doc.retopoDissolveLoop() }
                .fixedSize()
                .mgHelp("Remove the selected loop, joining the faces on both sides")
        }
    }

    @ViewBuilder private func strokeHint(_ hint: String, _ stacked: Bool) -> some View {
        if stacked {
            Text(hint).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).fixedSize(horizontal: false, vertical: true)
        } else {
            Text(hint).font(.mgFootnote).foregroundStyle(MG.secondaryLabel).lineLimit(1).fixedSize()
        }
    }

    /// `compact`: icons only (the narrowest viewer), with the names in the help.
    @ViewBuilder private func actions(_ r: RetopoState, compact: Bool = false) -> some View {
        Group {
            Button { doc.retopoMerge() } label: { Label("Merge", systemImage: "arrow.triangle.merge") }
                .keyboardShortcut("m", modifiers: [])
                .disabled(!doc.retopoCanMerge)
                .mgHelp("Merge the selected vertices into one (M)")
            Button { doc.retopoDelete() } label: { Label("Delete", systemImage: "trash") }
                .keyboardShortcut(.delete, modifiers: [])
                .disabled(r.selectedCount == 0)
                .mgHelp("Delete the selected vertices or faces (Delete)")
            Button { doc.retopoUndo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(r.session.undoStack.isEmpty)
                .mgHelp("Undo (⌘Z)")
            Button { doc.retopoRedo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(r.session.redoStack.isEmpty)
                .mgHelp("Redo (⇧⌘Z)")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        Button(compact ? "Save" : "Save Version") {
            Task { @MainActor in
                do { try await model.saveRetopo(doc) }
                catch is CancellationError {}
                catch { doc.error = error.localizedDescription }
            }
        }
        .buttonStyle(.mg(.prominent))
        .fixedSize()
        .disabled(r.session.edits == 0 || r.session.cage.faceCount == 0 || doc.isBusy)
        .mgHelp("Bake the cage onto the model as a new textured version")
        .mgTestAnchor("object3d-retopo-save")
        Group {
            let done = { if (doc.retopo?.session.edits ?? 0) > 0 { confirmDiscard = true } else { doc.retopoMode = false } }
            // While points are picked (or a contour tube is open), Escape cancels them instead of closing.
            if (r.tool == .draw && !r.session.drawPicks.isEmpty)
                || (r.tool == .strokes && r.stroke == .contour && !r.session.contourRing.isEmpty) {
                Button("Done", action: done)
            } else {
                Button("Done", action: done).keyboardShortcut(.cancelAction)
            }
        }
        .fixedSize()
    }
}

extension Objects3DModel {
    /// `enterRetopo`, then the Draw tool when the cage starts empty (drawing is all there is to do).
    package func enterRetopoStarting(_ doc: Object3DDocument, _ how: RetopoStart) async throws {
        try await enterRetopo(doc, how)
        if how == .empty, let r = doc.retopo, r.session.cage.faceCount == 0 { doc.retopoSetTool(.draw) }
    }
}
