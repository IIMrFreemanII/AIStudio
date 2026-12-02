import Foundation
import Retopo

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
    /// Finds the loops on a `.glb`/`.gltf`. Throws when the model can't be loaded or rendered; finding nothing is not
    /// an error (empty guides, faceFound and bodyFound false).
    public static func find(model url: URL, options: LoopOptions = .init()) throws -> FoundLoops {
        FoundLoops()   // stub: implemented by the CharacterLoops task
    }
}
