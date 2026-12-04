# Claude agent in AIStudio — plan

Status: built 2026-12-04 in one PR (everything below except the real run on the subscription, which needs the
token from Settings › Claude). What was built differs from the first design in one place, for the better:

## As built

Claude is a **chat backend**, not a second agent loop. `ClaudeCode.stream(request)` behaves like
`OpenAIChatClient.stream`: one model step. So `AgentLoop`, its permission check, cards, reviewer, subagents, flows,
compaction and every feature run unchanged on Claude, and no `ToolGate` split was needed.

- **`ClaudeHub`** keeps one `claude -p` process per conversation (stream-json in and out). It matches each request to
  a session by fingerprints of the messages that session has seen, and sends only the new tail.
- **Tool calls**: when a model message ends in tool calls, the step's stream ends (`finish: tool_calls`). The CLI then
  calls the tools through the app's MCP server (`MCPServer`, 127.0.0.1, one route and secret per session). Those calls
  are **parked** until the loop's next request brings the results as `.tool` messages. Text the user sent meanwhile
  rides along with the last result.
- **Retry, edit, branch, compaction or an app restart** (a history the hub hasn't seen) starts a new session whose
  first message carries the earlier turns as a transcript. There's no JSONL forking.
- **Model, effort or new tools** restart the process with `--resume` on the same CLI session, between turns.
- **Stop** ends the process. Idle sessions end after 15 min, helpers' one-shots right after their turn, and at most
  12 processes run at once.
- **Process environment**: a clean environment, `CLAUDE_CONFIG_DIR` set to AIStudio's own folder, and
  `CLAUDE_CODE_OAUTH_TOKEN` from the tokens file (`SavedToken.claude`). Long MCP timeouts, so a tool can wait for the
  user. `--tools ""`, `--strict-mcp-config` and `--setting-sources ""` are always passed.
- **App side**: "Claude (subscription)" is a pseudo GPU server, listed last and always ready, with GPU actions hidden.
  Helpers use Haiku: the reviewer, summaries, commit/PR drafts, task subagents, Studio workers, character memory and
  the character writer. Video attachments are not sent to Claude. Characters are SFW only while the 18+ options are on.
  Movie Studio skips the cost sheet for Claude. Settings › Claude has the CLI status, the token field and Get a Token….
- **Usage limit notice**: the CLI sends a `rate_limit_event` with every reply (status, window, utilization, reset).
  When it says `allowed_warning` or `rejected`, Claude chats show it above the composer and in the model menu, e.g.
  "Claude's weekly limit is 88% used. It resets Sun 23:00." Tokens are still the only usage figures; no dollars.
- **CLI version**: Claude chats need Claude Code 2.1.280 or newer (Opus 5.5 refuses older ones; Haiku didn't). The app
  reads `claude --version` in the background at launch. An old CLI shows a warning above Claude chats' composer and
  in Settings › Claude (with Update Claude Code…, which runs `claude update` in Terminal, and Check Again), and the hub
  refuses to start it. The CLI's own "version X or newer is required" refusal maps to the same message.
- **Tool names**: our prompts call tools by short names (`run_command`), but the CLI offers them as
  `mcp__aistudio__run_command`. The first real runs often called the short name first and got "No such tool
  available", so the system prompt file ends with a note giving the full names.
- **Images from files**: `read_file` on a PNG/JPEG/GIF/WebP/HEIC/TIFF/BMP returns the picture (a JPEG, long side
  ≤ 1568 px) instead of failing as "not a text file", so Claude can look at frames a renderer wrote to disk. Every
  vision model gets it; others are told it was left out.
- **Tests**:
  - `ClaudeEngineTests` (46): decoder, transcript, MCP server, and the hub end to end against a fake `claude` script.
  - `--smoke-claude`: a coding chat through the fake CLI covering the permission card, the write, a second turn on the
    same process, and Stop.

## What you chose

| Question | Answer |
|---|---|
| What "Claude agent" means | Claude is a model source under AIStudio's existing agents. It is not a separate product UI. |
| Sign-in and billing | **Claude subscription only** (Pro/Max). No API key and no per-token billing. |
| Engine | That means the **installed `claude` CLI, run headless**. Raw Messages API calls can't use a subscription, so Claude Code runs the loop. |
| Features | Coding + plain chats, Studio agent, creative agents (prompt engine, Movie Studio writers, 3D object agent, graph helper), character chat (SFW only on Claude). |
| Tools | **Only AIStudio tools**: Claude Code's built-ins are off everywhere, so Claude chats behave like the Modal agents. |
| Permissions | **Our modes and cards** (Ask / Auto-accept edits / Plan / Bypass, auto reviewer, allow rules). |
| Models | Per-chat picker. **One engine per chat**: inside a Claude chat, the main agent uses Opus 5.5 and helpers (subagents, workers, reviewer, commit messages) use Haiku 5.5. Each role can be changed, but only to another Claude model. |
| Default | **Opt-in**: Modal models stay the default, and Claude shows as a "Claude (subscription)" source in every picker. |
| Usage shown | **Tokens and speed only**, no dollars. |
| History | **Separate**: AIStudio's Claude sessions live in AIStudio's own config folder, not in your `~/.claude` history. |

## How it works

```
 Chat / Studio / Prompt / 3D / Movie feature
            │  same call shape as AgentLoop.run(...)
            ▼
   AgentEngine ── Modal model ──▶ AgentLoop (today)  ──▶ OpenAIChatClient ──▶ Modal vLLM
            │
            └──── Claude model ──▶ ClaudeLoop
                                     │ spawns, one process per active chat
                                     ▼
                        claude -p  (stream-json in/out, --tools "", strict MCP,
                                    no setting sources, our system prompt)
                                     │ tool calls over MCP
                                     ▼
                        AIStudio MCP server (in the app, 127.0.0.1 + secret)
                                     │ the chat's [any AgentTool]
                                     ▼
                        ToolGate (shared with AgentLoop): mode → rules → reviewer → ask card → tool.run
```

### Pieces

1. **`ClaudeEngine` library** (new SwiftPM target; depends on `Agent` and `LLMClient`; `ChatKit` and the feature
   libraries depend on it). Use the build-structure skill when adding it.
   - `ClaudeCLI` finds the binary (Volta, `~/.local/bin`, Homebrew, PATH), checks a minimum version, and builds the
     environment. That environment sets `CLAUDE_CONFIG_DIR` to `~/Library/Application Support/AIStudio/claude`, and
     `CLAUDE_CODE_OAUTH_TOKEN` to the token from our 0600 tokens file.
   - `ClaudeProcess` runs one long-lived `claude -p --input-format stream-json --output-format stream-json
     --include-partial-messages` per active chat. Further flags: `--model`, `--effort`, `--tools ""`,
     `--strict-mcp-config --mcp-config <ours>`, `--setting-sources ""` (none of your hooks, CLAUDE.md or plugins),
     `--system-prompt-file <feature prompt>`, `--allowedTools mcp__aistudio__*`, `--session-id` / `--resume`. New turns
     and mid-reply messages are written to stdin. Stop sends an interrupt, and closing the chat ends the process.
   - `StreamJSONDecoder` turns CLI events into our `AgentEvent`s: text/thinking/tool-input deltas, finished assistant
     messages, tool results, compact boundaries (→ `.compacted`), the final usage (→ tokens, speed and the context
     meter), and usage-limit errors. Unknown events are skipped, so new CLI versions don't break it.
   - `AIStudioMCPServer` is an MCP server inside the app, using streamable HTTP on 127.0.0.1 with a random port and a
     secret for each process. It lists the chat's tools (name, description and JSON schema straight from `AgentTool`).
     Each call goes through **`ToolGate`**, which runs the chat's mode, rules and reviewer, then `tool.run`. Results go
     back as text and images (MCP image content, so Studio-agent screenshots reach Claude).
   - `ToolGate` is the per-call gate taken out of `AgentLoop` (permission, reviewer, ask, run, events). Both loops use
     it, so the cards, allow rules and auto-mode reviews are the same code.
   - `ClaudeLoop.run(...)` takes the same inputs and returns the same outcome as `AgentLoop.run`. The five call sites
     (`ChatsModel+Send`, `SubagentTool`, `FlowAgents`, `PromptEngineSession`, `StudioDelegation`) pick a loop through a
     small `AgentEngine` switch on the chat's `LLMKey`.
   - `ClaudeOneShot: ChatStreaming` covers tool-less helpers: commit/PR messages, the auto reviewer, `MoviePlanner.ask`,
     follow-up chips, titles and judges. Each one is a `claude -p --tools "" --no-session-persistence` call on Haiku, so
     all of today's `any ChatStreaming` helpers work unchanged.
2. **Model source.** An `LLMKey.serverID` of `claude-subscription` holds Opus 5.5, Sonnet 5.5 and Haiku 5.5 (vision
   on, no video, 1M context). Video attachments are refused, with a note in the composer.
3. **Settings › Claude.** Shows the CLI path and version and the sign-in state. **Sign In…** runs `claude setup-token` in
   a small terminal sheet and saves the long-lived token to the tokens file; a paste field is the fallback. There is
   also a Sign Out button.
4. **One engine per chat.** In a Claude chat, task subagents, Studio architect/workers, flow agents and helpers all run
   on Claude, as nested `ClaudeLoop`s or `ClaudeOneShot`s. A role menu offers only Claude models there. Compaction is
   Claude Code's own, and we show its summary card.
5. **Character chats.** Claude is offered only for characters without 18+ options; for those characters the picker
   greys Claude out and gives the reason. The age/real-person guard stays as it is. Claude refusals show as a refusal
   note.
6. **Usage limits.** A "usage limit reached, resets at …" card offers to switch this chat to a Modal model.

### Branching, retry, edit

The chat document keeps our transcript as the source of truth and stores the Claude session id.
- **Retry or edit** copies the session file (JSONL in AIStudio's config dir), cut at that turn, and resumes the copy
  with `--fork-session`.
- **Fallback** if that proves fragile: start a new session whose first message carries a summary of the earlier turns.
- PR 0 decides which one to use.

### Effort and mode changes mid-chat

`--effort` and `--model` are set at launch, so a live change ends the process and resumes the same session with the new
flags. A permission-mode change needs no restart, because `ToolGate` reads the mode on every call.

## PRs

| PR | What | Checked by |
|---|---|---|
| **0 Spike** (scratch, no app code) | Run the CLI by hand: `--tools ""` + strict MCP + no setting sources leaves only our tools in `init`. Record stream-json fixtures for text, thinking, tool use, images, compaction, interrupt, mid-reply input and the usage-limit error. Confirm `setup-token` works with a separate `CLAUDE_CONFIG_DIR`, that a cut JSONL fork resumes, and that `--system-prompt-file` fully replaces the coding prompt. Write the findings to `docs/claude-engine-notes.md`. | Notes + fixtures |
| **1 Engine core** | `ClaudeEngine` target: `ClaudeCLI`, `ClaudeProcess`, `StreamJSONDecoder`, `AIStudioMCPServer`, `ToolGate` taken out of `AgentLoop`, `ClaudeLoop`, `ClaudeOneShot`. Includes a fake `claude` executable that replays fixtures and calls MCP tools. | Decoder/gate unit tests, AgentTests stay green |
| **2 Chats** | Settings › Claude (sign-in), the Claude source in model pickers, plain and coding chats on `ClaudeLoop`, helpers on `ClaudeOneShot`, tokens/speed display, the video refusal. | `--smoke-claude-chat` (fake CLI) |
| **3 Chat behaviour** | Retry/edit/branch, mid-reply messages, Stop, effort/model change, compaction card, context meter, usage-limit card, deleting a chat deletes its session. | Smoke + unit tests |
| **4 Studio agent** | Studio agent, architect + workers, and task subagents on Claude (Haiku workers), with screenshots through MCP images. | `--smoke-studio-agent` on the fake CLI |
| **5 Creative agents** | Prompt engine and prompt chats, Movie Studio writers' room, 3D object agent, graph helper, character chats (SFW, 18+ guard in the picker). | The existing smokes on the fake CLI |
| **6 Real run** | Run each feature on your subscription (Haiku where possible to save usage), fix what breaks, update the Field Guide. | Hand check via computer use |

Every PR follows the usual flow: related tests only, Debug builds, then commit, PR and merge.

## Risks

- **CLI drift.** stream-json and the flags can change between Claude Code releases. We pin a minimum version, the
  decoder ignores unknown events, and fixture tests catch shape changes.
- **Subscription limits.** Long agent runs (Studio architect + workers) can use up a 5-hour window. Haiku helpers and
  the usage-limit card soften this.
- **Fork by cutting the JSONL** depends on Claude Code's session file format, hence the fallback above.
- **Terms.** This is your own Claude Code install on your own Mac, signed in with your own plan through the documented
  headless token (`setup-token`). AIStudio must never ship or share that sign-in with anyone else.
- **GPU cost**: none. Real runs spend subscription usage, not money.
