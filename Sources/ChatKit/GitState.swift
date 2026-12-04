import Agent
import Foundation
import LLMClient

/// A coding chat's repository at a glance.
package struct GitState: Equatable {
    package var root: URL                // the repo's top folder
    package var status: GitStatus
    package var base: String             // the worktree's base branch, else Git.defaultBranch
    package var baseChanges: [GitChange] // Git.changes(root, base:): everything that differs from base
    package var aheadOfBase: Int         // GitWorktree.unmergedCommits(branch: "HEAD", base: base, repo: root)
    package var ghReady: Bool
    package var pr: PRInfo?
    package var onBase: Bool { status.branch == base }

    package init(root: URL, status: GitStatus, base: String, baseChanges: [GitChange], aheadOfBase: Int, ghReady: Bool,
                 pr: PRInfo?) {
        self.root = root; self.status = status; self.base = base; self.baseChanges = baseChanges
        self.aheadOfBase = aheadOfBase; self.ghReady = ghReady; self.pr = pr
    }
}

package enum ChangesScope: Hashable { case uncommitted, base }

/// The pull request being written in the Create Pull Request sheet.
package struct PRDraft: Identifiable {
    package let id = UUID()
    package var title = ""
    package var body = ""
    package var base: String
    package var draft = false
    package var drafting = true

    package init(base: String) { self.base = base }
}
