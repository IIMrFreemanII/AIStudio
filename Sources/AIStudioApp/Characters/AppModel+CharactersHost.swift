import AIStudioLibrary
import CharacterCore
import CharacterChats
import Characters
import ChatKit
import Foundation
import MovieCore
import NodesRemote
import NodesStandard

/// The app as the characters feature's host: the library, GPU servers and graph runs, the Models library's LoRAs,
/// and the chat model that writes character details.
extension AppModel: CharactersHost {
    /// `Character` would collide with Swift's own.
    package typealias Companion = CharacterCore.Character

    /// The saved characters' folders and a character by id (the feature's; for chats, movies and agents).
    package var characterStore: CharacterStore { charactersModel.characterStore }
    package func character(_ id: UUID) -> Companion? { charactersModel.character(id) }
    package func portraitURL(_ c: Companion) -> URL? { charactersModel.portraitURL(c) }

    package var gpuServerIDs: [String] { connections.gpuServers.map(\.id) }

    package func gpuInfo(_ server: String) -> GPUServerInfo? {
        if case .gpuOnline(let info)? = connections.status[server] { return info }
        return nil
    }

    package func runCharacterGraph(template: MovieTemplate, render: MovieArt.Render, title: String,
                                   progress: @escaping @MainActor (String) -> Void) async throws -> CharacterGraphRun {
        let (outputs, jobs) = try await runHeadlessGraph(template: template, render: render, title: title, progress: progress)
        return CharacterGraphRun(images: outputs.filter { $0.kind == .image }.compactMap(\.image),
                                 files: outputs.compactMap { o in o.url.map { (o.kind.rawValue, $0) } }, jobs: jobs)
    }

    package func recordCharacterJobs(_ jobs: [RemoteJobRecord], work: Double?) -> Double? { recordGPUJobs(jobs, work: work) }

    package var loraLibrary: (any CharacterLoRALibrary)? { store?.library }

    package func startCharacterChat(_ ids: [UUID]) { chatsModel.newCharacterChat(ids) }
    package func chat(withCharacter id: UUID) { chatsModel.chat(withCharacter: id) }
    package func reuseAlbumLook(_ item: AlbumItem, characterID: UUID) { chatsModel.reuseAlbumLook(item, characterID: characterID) }

    package var hasChatModel: Bool { defaultChatModel != nil }

    package func writeDetails(_ c: CharacterCore.Character, newName: Bool, progress: @escaping @MainActor (String) -> Void)
        async throws -> (details: CharacterDetails, cost: Double)
    {
        try await chatsModel.writeCharacterDetails(c, newName: newName, progress: progress)
    }
}

extension LinkLibrary: CharacterLoRALibrary {
    package func loraTitle(_ item: LibraryEntry, for family: String) -> String { Self.loraTitle(item, for: family) }
}
