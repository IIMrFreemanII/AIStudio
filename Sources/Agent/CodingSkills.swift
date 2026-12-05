import Foundation

/// Skills that ship for coding chats: `/init`, `/review` and `/security-review`. Installed with `BundledSkills`.
public enum CodingSkills {
    public static let all: [(name: String, text: String)] = [
        (name: "init", text: initText),
        (name: "review", text: reviewText),
        (name: "security-review", text: securityText),
    ]

    static let initText = """
    ---
    name: init
    description: Write or improve AGENTS.md for this project: how to build, test and run it, its layout and conventions.
    agents: coding
    ---
    # Write AGENTS.md

    Give the next agent session what it needs to work in this project without exploring first.

    1. Look at the project. Use list_files on the top folder and the main source folders. Read the README, the build
       files (Package.swift, package.json, Cargo.toml, pyproject.toml, CMakeLists.txt, Makefile, scripts/), the CI
       configuration (.github/workflows and similar), and any existing AGENTS.md or CLAUDE.md.
    2. Find the real commands. Take the build, test (one target or file, and the whole suite), lint and run commands
       from scripts, CI and build files. If a command is unclear, run it with run_command to see that it works
       (a short build or a `--help`), but do not start servers or long jobs.
    3. Write AGENTS.md in the project root with write_file, concise and under about 80 lines:
       - Commands first: build, test (including how to run a single test), lint, run.
       - Layout: the main folders and what lives in each, one line apiece.
       - Conventions the code follows that a newcomer would get wrong (naming, error handling, dependency rules).
       - Gotchas: things that fail silently, slow steps, files not to edit by hand, required tools or environment.
    4. Leave out generic advice ("write clean code", "add tests"), anything you could not confirm in the files, and
       long lists of files.
    5. If AGENTS.md already exists, improve it instead: keep what is still true, fix what is stale, add what is
       missing, and tell the user what you changed. If only CLAUDE.md exists, base the new file on it and mention it.

    Arguments, if any, say what to focus on. End with a two-line summary of the file.
    """

    static let reviewText = """
    ---
    name: review
    description: Review the current changes (or a branch, PR or path given as arguments) for real bugs, then report them most severe first.
    agents: coding
    ---
    # Review changes

    Find real bugs in a change. Do not edit files unless the user asks.

    1. Find the change. Arguments override this: a branch, a PR number (use `gh pr diff <n>` if gh is installed), or a
       path. Otherwise run `git status` and `git diff` (staged and unstaged); when the work is committed on a branch,
       run `git diff <base>...HEAD` with the base from `git merge-base` against main or master.
    2. Read the changed code in full, not only the diff lines, and read the callers and callees it depends on
       (search for usages). Look at the tests that cover it.
    3. For a large diff, split it by area and use the task tool with agent "reviewer" for each part, giving it the
       files and what to look for. Keep a todo_write list of the areas.
    4. Look for: wrong logic, off-by-one and boundary errors, unhandled errors and nil/empty cases, races and
       ordering problems, resource leaks, broken callers after a signature or behaviour change, and tests that no
       longer test what they claim.
    5. Check each finding against the code before reporting it: open the file, follow the call path, and drop it if
       it does not hold. Do not report style, naming or taste.
    6. Report the findings most severe first. For each: `file:line`, what goes wrong, a concrete case that fails
       (inputs and result), and a suggested fix.
    7. If nothing is wrong, say so plainly and list what you checked. Never invent findings to fill the report.
    """

    static let securityText = """
    ---
    name: security-review
    description: Review the current changes for security problems: injection, secrets, unsafe file or network access, auth mistakes.
    agents: coding
    ---
    # Security review of changes

    Find security problems in a change. Do not edit files unless the user asks.

    1. Find the change as `/review` does: arguments (a branch, a PR number, a path) first; otherwise `git status`,
       `git diff`, or `git diff <base>...HEAD` on a branch.
    2. Read the changed code in full and trace where its inputs come from (user text, files, network, environment,
       model output) and where they end up.
    3. For a large diff, use the task tool with agent "reviewer" per area, and track the areas with todo_write.
    4. Focus on:
       - Command, SQL, path and template injection (strings built into shell commands, queries or file paths).
       - Secrets in code, logs, error messages or committed files.
       - Unsafe deserialization and parsing of untrusted data.
       - SSRF and unchecked URLs (redirects, local addresses, file: URLs).
       - File access outside the intended folders (`..`, symlinks, absolute paths).
       - Missing or wrong authentication and permission checks.
       - Risky defaults: disabled verification, wide permissions, debug switches left on.
    5. Check each finding against the code before reporting it; drop what you cannot make work. Skip style issues
       and theoretical problems with no reachable path.
    6. Report each finding with: severity (high, medium, low), `file:line`, the exploit scenario (who sends what, and
       what they gain), and a concrete fix. Most severe first.
    7. If nothing is wrong, say so plainly and list what you checked.
    """
}
