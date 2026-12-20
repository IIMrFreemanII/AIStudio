import AIStudioLibrary
import CharacterCore
import CoreGraphics
import Foundation
import MovieCore
import NodesRemote
import NodesStandard
import Observation

/// The characters feature: the saved characters, the gallery, editor and creator, their portraits, voice samples and
/// LoRA training (CharactersModel+Store, +Photos, +Media, +Training). The app owns one and is its host: the library
/// folders, the GPU servers and graph runs, the Models library's LoRAs, and the chat model that writes details.
/// Character chats and their media stay in the app.
@MainActor @Observable
package final class CharactersModel {
    /// `Character` would collide with Swift's own.
    package typealias Companion = CharacterCore.Character

    /// Saved characters (CharacterCore), newest first.
    package var characters: [CharacterCore.Character] = []
    package var showCharacterGallery = false
    package var editingCharacter: CharacterEdit?
    /// The step-by-step creator of a new character (File › New Character Chat… › New Character).
    package var creatingCharacter: CharacterEdit?
    /// Unsaved characters that were cancelled: a portrait or voice still being made for one removes its folder again.
    @ObservationIgnored package var discardedDrafts: Set<UUID> = []
    /// LoRA training: each running character's status line, a counter that redraws the training section when its
    /// pictures or state change, and the running tasks.
    package var trainingStatus: [UUID: String] = [:]
    package var trainingRevision = 0
    @ObservationIgnored package var trainingTasks: [UUID: Task<Void, Never>] = [:]
    package var memoryCharacter: CharacterRef?
    /// Automated runs turn the 18+ options on or off without touching the user's setting.
    package nonisolated(unsafe) static var adultOverride: Bool?

    /// Set by the app right after it makes this model (the app owns it, so the reference is weak).
    @ObservationIgnored package weak var host: (any CharactersHost)!

    package init() {}

    package var library: LibraryPaths { host.library }
    /// Where model code asks the user (deleting, importing): the character sheet that is up, else the window
    /// (`CharactersBridge` sets it), or the host's presenter until it does.
    @ObservationIgnored package weak var alertsOverride: (any AlertPresenting)?
    package var alerts: any AlertPresenting { alertsOverride ?? host.alerts }
    package var isAutomatedRun: Bool { host.isAutomatedRunNow }
    /// The first GPU server (portraits, voice samples, training), nil when none is connected.
    package var gpuServer: String? { host.gpuServerIDs.first }
    package var hasChatModel: Bool { host.hasChatModel }
}

/// What the editor or the creator edits: a copy of a character, new (unsaved) or existing.
package struct CharacterEdit: Identifiable {
    package let id = UUID()
    package var character: CharacterCore.Character
    package var isNew: Bool
    package init(character: CharacterCore.Character, isNew: Bool) { self.character = character; self.isNew = isNew }
}

/// A character by id (the memory sheet's request).
package struct CharacterRef: Identifiable {
    package let id: UUID
    package init(id: UUID) { self.id = id }
}

/// What the characters feature needs from the app.
@MainActor
package protocol CharactersHost: AnyObject {
    var library: LibraryPaths { get }
    var alerts: any AlertPresenting { get }
    var isAutomatedRunNow: Bool { get }

    /// The connected GPU servers, in order, and what one runs (nil while unknown or offline).
    var gpuServerIDs: [String] { get }
    func gpuInfo(_ server: String) -> GPUServerInfo?
    /// The measured GPU job timings (prices and warm models).
    var gpuTimingsURL: URL { get }
    /// Runs a movie-style template on the GPU servers without a tab: the pictures and files it made, and its jobs.
    func runCharacterGraph(template: MovieTemplate, render: MovieArt.Render, title: String,
                           progress: @escaping @MainActor (String) -> Void) async throws -> CharacterGraphRun
    /// Books GPU jobs into the app's spend (`work`: seconds of output, for per-second prices); their cost.
    func recordCharacterJobs(_ jobs: [RemoteJobRecord], work: Double?) -> Double?

    /// The Models library's fine-tunes and LoRAs (nil before the model store is up).
    var loraLibrary: (any CharacterLoRALibrary)? { get }

    /// Opens (or brings forward) the chat with this character; starts a group chat with these characters.
    func chat(withCharacter id: UUID)
    func startCharacterChat(_ ids: [UUID])
    /// Brings a photo's place and outfit back into the character's chat.
    func reuseAlbumLook(_ item: AlbumItem, characterID: UUID)

    /// Whether a chat model is installed (the creator's Write button needs one), and the details it writes.
    var hasChatModel: Bool { get }
    func writeDetails(_ c: CharacterCore.Character, newName: Bool, progress: @escaping @MainActor (String) -> Void)
        async throws -> (details: CharacterDetails, cost: Double)
}

/// The Models library as the characters feature sees it.
@MainActor
package protocol CharacterLoRALibrary: AnyObject {
    var items: [LibraryEntry] { get }
    func item(_ id: String) -> LibraryEntry?
    func models(for family: String) -> [LibraryEntry]
    func loras(for family: String?) -> [LibraryEntry]
    func loraTitle(_ item: LibraryEntry, for family: String) -> String
    func addFile(_ url: URL, title: String, family: String?, servers: [String]) throws -> String
    func reload()
}

/// A graph run's pictures, files (with their media kind: "image", "audio", "video", "model3d") and GPU jobs.
package struct CharacterGraphRun {
    package var images: [CGImage]
    package var files: [(kind: String, url: URL)]
    package var jobs: [RemoteJobRecord]

    package init(images: [CGImage], files: [(kind: String, url: URL)], jobs: [RemoteJobRecord]) {
        self.images = images; self.files = files; self.jobs = jobs
    }
}
