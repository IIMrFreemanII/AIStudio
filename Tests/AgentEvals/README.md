# Agent evals

Fixed tasks that run against a real local model several times and score the results. Three agent kinds: `coding` chats, the 3D `object3d` chat and the `studio` agent.

**Evals never spend money.** While an eval runs, `SpendGuard` (AIStudioProtocol) refuses every request to a GPU or LLM server that isn't this Mac (127.0.0.1, ::1, localhost). Paid tools that try show up as tool errors, not harness failures. Keep object3d and studio tasks to questions and free local tools.

## Layout

`Tests/AgentEvals/<suite>/<task>/task.json` plus an optional `fixture/` folder (the starting project). Python tasks use only the standard library and `python3 -m unittest`. Suites: `coding`, `object3d` (shared model files in `object3d/fixtures/`), `studio`.

## task.json

```json
{
  "agent": "coding",
  "steps": [ {"prompt": "…", "newChat": false, "timeLimit": 600} ],
  "mode": "bypass",
  "template": [".mcp.json"],
  "trustProject": false,
  "checks": [ {"command": "python3 -m unittest discover -s tests -q", "exit": 0} ]
}
```

- `steps`: sent in order. `newChat: true` opens a fresh chat on the same project (the first step always does). `timeLimit` seconds, default 600.
- `agent`: `coding` (default), `object3d` or `studio`.
- `mode`: permission mode, default `bypass` for coding and `acceptEdits` for the others (bypass is refused there). `template`: fixture files where `{PROJECT}` becomes the temp project path. `trustProject`: trust the project's MCP servers and hooks. Both are coding only.
- `object3d`: `"model": "<glb path relative to the task folder>"` is required. Each run imports it as a new 3D object (a `.usdz` with the same name beside it is imported with it, so no server job is needed), opens the object's agent chat on the eval model, and deletes the object and its chat afterwards. `newChat` is ignored (one chat).
- `studio`: each run opens a new Studio agent conversation on the eval model, then deletes it and puts the user's previous conversation back. Ask questions or use free local tools only.
- `checks` (one kind each, `"soft": true` = reported but not counted):
  `{"command": "<zsh>", "exit": 0}`, `{"file": "rel", "contains": "x"}`, `{"file": "rel", "notContains": "x"}`, `{"file": "rel", "exists": true}`, `{"unchanged": "rel"}`, `{"reply": "x"}` (last step's final reply, case-insensitive), `{"tool": "name"}`, `{"noTool": "name"}`, `{"toolArg": "name", "contains": "x"}` (some call to that tool had arguments containing x, case-insensitive; "a|b" accepts a call to either tool, and "x|y" in contains either text), `{"anyTool": ["a", "b"]}` (at least one was called), `{"newFile": "renders/*.png"}` (object3d only: a file matching the glob, relative to the object's folder, appeared during the run). `command`, `file` and `unchanged` checks are coding only.
- Unknown keys or bad JSON make the task "invalid" (reported, not a crash).

## Run

From the repo root, with the Debug app built (`scripts/build-app.sh Debug`):

```
build/AIStudio.app/Contents/MacOS/AIStudio --eval-agents Tests/AgentEvals/coding \
  --eval-model build/local-llm/models/Qwen4-35B-A3B-Uncensored-Q4_K_M.gguf --eval-runs 3
```

Options: `--eval-agents` a suite folder or the root (every suite; `Tests/AgentEvals/object3d`, `Tests/AgentEvals/studio`), `--eval-model` (required), `--eval-runs N` (3), `--eval-tasks a,b`, `--eval-out <dir>` (`build/evals`), `--eval-effort <e>` (default `off` when offered), `--eval-keep` (keep the temp projects). Each run writes `<out>/<date>-<model>.json` and prints a table. Exit code 0 unless the harness itself failed.

## Compare

```
build/AIStudio.app/Contents/MacOS/AIStudio --eval-compare build/evals/a.json build/evals/b.json
```

Prints pass rate, tool calls, tool errors, tokens and seconds per task, A to B, plus totals. Loads no model.

`coding/long-output` is expected to fail until command output keeps more than its end.
