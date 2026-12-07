# Agent evals

Fixed tasks that run against a real local model several times and score the results. Only coding chats so far.

## Layout

`Tests/AgentEvals/<suite>/<task>/task.json` plus an optional `fixture/` folder (the starting project). Python tasks use only the standard library and `python3 -m unittest`.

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
- `mode`: permission mode, default `bypass`. `template`: fixture files where `{PROJECT}` becomes the temp project path. `trustProject`: trust the project's MCP servers and hooks.
- `checks` (one kind each, `"soft": true` = reported but not counted):
  `{"command": "<zsh>", "exit": 0}`, `{"file": "rel", "contains": "x"}`, `{"file": "rel", "notContains": "x"}`, `{"file": "rel", "exists": true}`, `{"unchanged": "rel"}`, `{"reply": "x"}` (last step's final reply, case-insensitive), `{"tool": "name"}`, `{"noTool": "name"}`.
- Unknown keys or bad JSON make the task "invalid" (reported, not a crash).

## Run

From the repo root, with the Debug app built (`scripts/build-app.sh Debug`):

```
build/AIStudio.app/Contents/MacOS/AIStudio --eval-agents Tests/AgentEvals/coding \
  --eval-model build/local-llm/models/Qwen4-35B-A3B-Uncensored-Q4_K_M.gguf --eval-runs 3
```

Options: `--eval-agents` a suite folder or the root (every suite), `--eval-model` (required), `--eval-runs N` (3), `--eval-tasks a,b`, `--eval-out <dir>` (`build/evals`), `--eval-effort <e>` (default `off` when offered), `--eval-keep` (keep the temp projects). Each run writes `<out>/<date>-<model>.json` and prints a table. Exit code 0 unless the harness itself failed.

## Compare

```
build/AIStudio.app/Contents/MacOS/AIStudio --eval-compare build/evals/a.json build/evals/b.json
```

Prints pass rate, tool calls, tool errors, tokens and seconds per task, A to B, plus totals. Loads no model.

`coding/long-output` is expected to fail until command output keeps more than its end.
