import CharacterCore
import Foundation

/// The saved characters: loading, saving (behind the age guard) and deleting them.
extension CharactersModel {
    package var characterStore: CharacterStore {
        CharacterStore(root: library.root.appendingPathComponent("characters", isDirectory: true))
    }

    package func reloadCharacters() { characters = characterStore.list() }

    package func character(_ id: UUID) -> Companion? {
        characters.first { $0.id == id } ?? characterStore.load(id)
    }

    /// Saves (`updated` = now); returns the age-guard problems (nothing is saved) or [] when saved.
    @discardableResult
    package func saveCharacter(_ c: Companion) -> [String] {
        let problems = AgeGuard.problems(c)
        guard problems.isEmpty else { return problems }
        var saved = c
        saved.updated = Date()
        do {
            try characterStore.save(saved)
        } catch {
            return [error.localizedDescription]
        }
        reloadCharacters()
        return []
    }

    package func deleteCharacter(_ id: UUID) {
        characterStore.delete(id, useTrash: !isAutomatedRun)
        reloadCharacters()
    }
}
