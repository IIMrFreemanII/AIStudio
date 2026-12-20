import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

// The Prompt Builder, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.9): in its own window
// (Generate ▸ Prompt Builder…) and as the main window's sheet for one node. The draft stays in the app (its
// `PromptBuilderDraft`, kept in `AppDefaults`); the app's bridge mirrors what it writes into the model below, reads
// back what the fields write and does what the buttons ask (`PromptBuilderAction`).

/// What the builder shows: the draft's fields as the controls edit them, and what the app computed from it (the
/// written prompt, the menus, the preview).
@Model
public final class PromptBuilderFormModel {
    /// The main window's sheet is up (its store only).
    public var sheetShown: Bool = false
    /// Laid out as the sheet for one node: Engine Chat… and Cancel above, Use in Node under the prompt. Else the
    /// window's: Refine in Chat.
    public var inSheet: Bool = false
    public var useTitle: String = "Use in Node"

    // Model and subject
    public var characterTitle: String = "No character"
    /// "No character", the saved characters, and a deleted one still linked.
    public var characterChoices: [CharacterChoice] = []
    /// The node fixes the model: "Writing for …" instead of the menu.
    public var lockedModel: Bool = false
    public var modelTitle: String = "SDXL"
    public var modelChoices: [CharacterChoice] = []
    public var isPerson: Bool = true
    /// "woman", "man" or "person".
    public var gender: String = "woman"
    public var age: Int = 28
    public var minimumAge: Int = 18
    public var subject: String = ""
    public var subjectPrompt: String = ""
    /// MiniMax: the reference picture is their face.
    public var takesFaceReference: Bool = false
    public var faceReference: Bool = false

    // LoRAs from the Models library that fit the model
    public var lorasShown: Bool = false
    public var loraChoices: [CharacterChoice] = []
    public var canAddLoRA: Bool = false
    public var addLoRAHelp: String = ""
    /// "No SDXL LoRAs in the Models library yet", or "".
    public var noLoRAsNote: String = ""

    // The look: the character creator's options, folded until opened
    public var lookOpen: Bool = false
    /// "3 picked", or "".
    public var lookPicked: String = ""

    // What happens and where
    public var action: String = ""
    public var actionPrompt: String = ""
    public var place: String = ""

    // Extras
    public var drawsText: Bool = false
    public var text: String = ""
    public var takesTriggerWords: Bool = false
    public var triggerWords: String = ""
    public var triggerPrompt: String = ""
    public var avoid: String = ""
    public var avoidPrompt: String = ""

    // What it writes
    public var howItReads: String = ""
    /// Why nothing can be written (a youth term in a field), or "".
    public var problem: String = ""
    public var prompt: String = ""
    public var negative: String = ""
    public var takesNegative: Bool = true
    /// "About 40 tokens" for a tag model's prompt, or "".
    public var tokensLine: String = ""
    public var tokensOver: Bool = false
    /// "prompt" or "negative" after a Copy, else "".
    public var copied: String = ""
    /// A prompt is written: Copy, Use in Node and Refine in Chat can go.
    public var canUse: Bool = false

    // The preview
    public var canDraw: Bool = true
    /// "Draws Mia with their face, LoRAs and fine-tune.", or "".
    public var previewNote: String = ""
    /// "portrait", "square" or "landscape".
    public var aspect: String = "portrait"
    public var keepSeed: Bool = true
    public var fastShown: Bool = false
    public var fast: Bool = false
    public var seedHelp: String = "New seed"
    public var fineTuneShown: Bool = false
    public var fineTuneTitle: String = ""
    public var fineTuneChoices: [CharacterChoice] = []
    public var running: Bool = false
    public var canPreview: Bool = false
    /// The price before a preview, its progress while it runs.
    public var statusLine: String = ""
    public var previewError: String = ""
    /// The picture shown (the newest, or the one picked in the strip).
    public var hasShot: Bool = false
    public var shotImage: NSImage = NSImage()
    public var shotCaption: String = ""
    public var shotPrompt: String = ""
    public var canCompare: Bool = false
    public var comparing: Bool = false
    public var beforeImage: NSImage = NSImage()
    public var afterImage: NSImage = NSImage()
    /// What changed between the two compared: "+ Freckles · Seed 12 → 40".
    public var changesLine: String = ""
    public var hasShots: Bool = false

    /// The left column's width, as laid out: the app lays the chips out in rows for it.
    public var columnWidth: Float = 0

    /// Frames in their window (x, y, width, height): the anchors the Studio agent and the smoke checks read.
    public var engineChatFrame: SIMD4<Float> = .zero
    public var refineFrame: SIMD4<Float> = .zero
    public var addLoRAFrame: SIMD4<Float> = .zero
    public var fastFrame: SIMD4<Float> = .zero

    public init() {}
}

/// One of the draft's LoRAs: which (a menu of the family's), how strongly, and the trigger words it adds.
@Model
public final class BuilderLoRAItem {
    public var id: String = ""
    public var index: Int = 0
    public var title: String = "Pick a LoRA"
    public var strength: Double = 0.8
    public var strengthText: String = "0.80"
    /// "Adds: grainy film", or "".
    public var adds: String = ""
    public var help: String = ""

    public init(id: String) { self.id = id }
}

/// A preview in the strip under the picture: the one shown is ringed.
@Model
public final class PreviewShotItem {
    public var id: String = ""
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    public var selected: Bool = false
    public var prompt: String = ""

    public init(id: String) { self.id = id }
}

/// What the builder asks main to do; previews are named by their id.
public enum PromptBuilderAction: Equatable, Sendable {
    /// The sheet's Cancel (Escape and a click outside close it too).
    case close
    /// The sheet's Engine Chat…: a prompt chat docked beside the graph for the node.
    case engineChat
    /// The sheet's Use in Node: the prompt (and negative, and LoRAs) into the node, one undo step.
    case use
    /// The window's Refine in Chat: a new prompt chat with this prompt.
    case refine
    case copyPrompt
    case copyNegative
    case clearAll
    /// "Write for": a `PromptModel`'s raw value.
    case setModel(String)
    /// "Start from": a saved character's id, "" for none.
    case setCharacter(String)
    case toggleLook
    /// A chip of the catalog's: "<group>/<choice>"; a place chip fills the Place field.
    case toggleChoice(String)
    case pickPlace(String)
    case addLoRA
    case setLoRA(Int, String)
    case removeLoRA(Int)
    case newSeed
    case setFineTune(String)
    case preview
    case stopPreview
    case showShot(String)
    case compare
    case endCompare
    /// Use These Choices: the builder back to the choices a preview was made with.
    case useShot(String)
    case openShot(String)
    case revealShot(String)
    case copyShotImage(String)
    case copyShotPrompt(String)
    case deleteShot(String)
}

/// The builder's model, its lists and the way back to main. Thread-safe: the tree reads it on its window's thread.
/// One for the window and one for the main window's sheet, so both can be up with drafts of their own.
public final class PromptBuilderStore: @unchecked Sendable {
    public static let window = PromptBuilderStore()
    public static let sheet = PromptBuilderStore(inSheet: true)

    public let form: PromptBuilderFormModel
    /// The lists and their items: the catalog's chip groups ("groups", "places"), the look's chips as the character
    /// sheets draw them ("traits:look", with their `toggleTrait`/`toggleSection` and 18+ switch), the LoRA rows
    /// ("loras") and the preview strip ("shots").
    public let lists = CharactersStore()

    private let lock = NSLock()
    private var perform: @MainActor @Sendable (PromptBuilderAction) -> Void = { _ in }

    public init(form: PromptBuilderFormModel = PromptBuilderFormModel(), inSheet: Bool = false) {
        self.form = form
        form.inSheet = inSheet
    }

    public func setActions(perform: @escaping @MainActor @Sendable (PromptBuilderAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: PromptBuilderAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// Lays labels out in rows no wider than `width`, as the trait chips are, from each label's width. TODO: the
/// library's wrapping layout when it lands (plan 5.2), as on `TraitEntryItem.chipRows`.
public enum ChipRows {
    /// A chip's width: its label in 11-point JetBrains Mono (0.6 em a character) and 10 points each side.
    public static func chipWidth(_ label: String, extra: Double = 0) -> Double { 20 + extra + Double(label.count) * 6.7 }

    public static func rows<ID>(_ items: [(ID, Double)], width: Double, spacing: Double) -> [[ID]] {
        var rows: [[ID]] = [], row: [ID] = [], used = 0.0
        for (id, w) in items {
            if !row.isEmpty, used + spacing + w > width {
                rows.append(row)
                row = []
                used = 0
            }
            used += (row.isEmpty ? 0 : spacing) + w
            row.append(id)
        }
        if !row.isEmpty { rows.append(row) }
        return rows
    }
}
