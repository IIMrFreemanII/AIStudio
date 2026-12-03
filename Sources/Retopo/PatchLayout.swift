import Foundation
import simd

/// A quad patch layout on the dense triangle mesh (QuadWild-style): separatrices traced through the direction field
/// from its singularities cut the surface into four-sided regions; each region later becomes one structured grid of
/// quads, so the only poles left are the field's singularities.
///
/// Layout (data-oriented): regions are sets of dense triangles (`triRegion`); their boundaries are chains of dense
/// mesh edges split at nodes into segments shared by at most two regions; each region lists its boundary segments in
/// counter-clockwise order with the side (0…3) each lies on. Quantization picks a quad count per segment; gridding
/// samples every segment once, so neighbouring regions share their boundary vertices exactly.
public struct PatchLayout: Sendable, Equatable {
    /// The traced separatrices as open polylines on the surface (debug drawing, the report).
    public var lines = GuideCurves()
    /// Per dense triangle: its region (-1 = none).
    public var triRegion: [Int32] = []
    public var regionCount = 0
    /// Node = a dense vertex where segments meet: a region corner, a T-junction, or a meeting point of 3+ regions.
    public var nodeVertex: [Int32] = []
    /// Segments: chains of dense vertices between two nodes (both ends included), along region boundaries.
    public var segStart: [Int32] = [0]          // CSR into segVerts; segment s = segVerts[segStart[s] ..< segStart[s + 1]]
    public var segVerts: [Int32] = []
    public var segNodes: [Int32] = []           // 2 per segment: start node, end node
    public var segRegions: [Int32] = []         // 2 per segment: the region on its left, on its right (-1 = mesh border)
    /// Per region, its boundary: segments in counter-clockwise order (seen from outside the surface).
    public var regionSegStart: [Int32] = [0]    // CSR into regionSeg / regionSegReversed / regionSegSide
    public var regionSeg: [Int32] = []
    public var regionSegReversed: [UInt8] = []  // 1 = walk the segment from its end to its start
    public var regionSegSide: [UInt8] = []      // 0…3: bottom, right, top, left of the patch rectangle
    /// 1 = a disk with exactly four sides (can be gridded); 0 = not.
    public var regionValid: [UInt8] = []

    public init() {}

    public var segmentCount: Int { segStart.count - 1 }
    public func segment(_ s: Int) -> ArraySlice<Int32> { segVerts[Int(segStart[s])..<Int(segStart[s + 1])] }
    public func regionRange(_ r: Int) -> Range<Int> { Int(regionSegStart[r])..<Int(regionSegStart[r + 1]) }
}

public struct LayoutOptions: Sendable, Equatable {
    /// Stop a separatrix this close to another singularity (× dense mean edge) and end it there.
    public var snapRadius: Float = 2
    /// Give up on a separatrix longer than this × the model's bounding diagonal.
    public var maxLength: Float = 3
    /// Two separatrices leaving one singularity must differ by at least this many degrees.
    public var minSeparation: Float = 40
    /// The target quad edge length (absolute). Thresholds that are about patch size (slivers, parallel separatrices)
    /// are relative to it; 0 = use the dense mesh's mean edge × 4.
    public var quadSize: Float = 0
    public init() {}
}

public struct LayoutReport: Sendable, Codable, Equatable {
    public var singularities = 0, separatrices = 0, unfinished = 0   // unfinished: hit maxLength
    public var regions = 0, validRegions = 0, segments = 0
    public var nonDiskRegions = 0                       // regions with more than one boundary loop
    public var cornerHistogram = [Int](repeating: 0, count: 9)   // disk regions by corner count (8 = 8 or more)
    public var mergedSlivers = 0
    public var validBeforeSplit = 0                     // valid regions before the split pass
    public var splitRegions = 0                         // regions centre-split into k four-sided pieces
    public var cutAnnuli = 0                            // two-loop regions cut into two disks
    public var paddedCorners = 0                        // corners added to regions with 2 or fewer
    public var balancedRegions = 0                      // valid regions whose opposite sides agree within 30 %
    public var medianImbalance: Float = 1               // area-weighted median over valid regions of the worse opposite-side ratio
    public var mergedLeftovers = 0                      // invalid regions merged into a neighbour and split again
    public var unbalancedRegions = 0                    // valid regions whose opposite sides differ by more than 2x
    public var meanImbalance: Float = 1                 // area-weighted mean of the worse opposite-side ratio over valid regions
    public var cutShells = 0                            // closed shells (no boundary) cut into annuli or disks
    public var droppedCorners = 0                       // surplus corners dropped (smallest turning first)
    public var traceSeconds = 0.0, partitionSeconds = 0.0
    public init() {}
}

public enum PatchTracer {
    /// Traces separatrices from the singular triangles of `field` on the compact dense mesh `mesh` (whose vertices are
    /// the field's level 0: `normals` 3 per vertex, unit) and partitions the triangles into regions.
    public static func layout(_ mesh: TriMesh, normals: [Float], field: OrientationField,
                              options: LayoutOptions = .init()) -> (layout: PatchLayout, report: LayoutReport) {
        traceLayout(mesh, normals: normals, field: field, options: options)   // PatchTrace.swift
    }
}

public enum PatchGrid {
    /// Grids one valid region: `counts[k]` quads along the k-th boundary segment of the region (in the region's
    /// boundary order, `layout.regionRange(r)`); sides 0 and 2 have equal totals, 1 and 3 too. `boundary` gives, for
    /// each boundary segment of the region in the same order, its sample points (count + 1 points, from the segment's
    /// start to its end in the region's walking direction — already shared with the neighbour). Returns the grid
    /// points row by row ((nu + 1) × (nv + 1), row 0 = side 0, column 0 = side 3), nu = total of side 0, nv = of side 1;
    /// boundary points equal the given samples exactly; interior points lie on the region's triangles. nil = failed.
    public static func grid(_ mesh: TriMesh, layout: PatchLayout, region r: Int, counts: [Int],
                            boundary: [[SIMD3<Float>]]) -> (points: [SIMD3<Float>], nu: Int, nv: Int)? {
        gridImpl(mesh, layout: layout, region: r, counts: counts, boundary: boundary)
    }
}
