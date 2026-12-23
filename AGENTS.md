## graphify

This project has a knowledge graph at graphify-out/ (local only, gitignored) with god nodes, community structure, and cross-file relationships.

Rules:
- For codebase questions, first run `graphify query "<question>"` when graphify-out/graph.json exists. Use `graphify path "<A>" "<B>"` for relationships and `graphify explain "<concept>"` for focused concepts. These return a scoped subgraph, usually much smaller than GRAPH_REPORT.md or raw grep output.
- The graph is a map, not the source: confirm anything it says against the files before editing or reporting it as fact. INFERRED edges are guesses.
- Read graphify-out/GRAPH_REPORT.md only for broad architecture review or when query/path/explain do not surface enough context.
- After modifying code, run `graphify update .` to keep the graph current (AST-only, no API cost). `.graphifyignore` keeps the Kokoro lexicon JSON out of the graph.

## MetalGraphics

The UI is MetalGraphics, the retained UI library in `../MetalGraphics` (a path dependency;
`Package.swift` walks up to find it, `METALGRAPHICS_PATH` overrides it). Plan and status:
`docs/metalgraphics-migration-plan.md`. Xcode names a path package after its folder: after building against a checkout in a folder
named otherwise (`METALGRAPHICS_PATH=../MetalGraphics-x`), delete `.build/xcode/Build` and
`.build/xcode/SourcePackages/workspace-state.json`, or the next build looks for `metalgraphics-x_…` products.

- MetalGraphics trees live in `Sources/MGSurfaces` (and `MGChat`, `MGStudios`). No file imports SwiftUI (the
  migration removed the last in phase 6.5, with the `MGDesign` copy of the design system); AppKit views that stay
  (the terminal, a widget's page, `NSTextView`s) keep AppKit's own edit menu. The app runs on the
  library's `RetainedApplication.run` (`Sources/AIStudioApp/AIStudioShell.swift`: the four scenes and the lifecycle
  hooks); its menu bar is AppKit on the library's menus (`AppMenuBar.swift`); `Bridges.install` makes every bridge
  in `setup`, before the first window.
- A tree runs on its own window thread: it reads app state from a thread-safe store (`TabsStore`), never from
  `AppModel`, and asks main to change the model (the plan's "State bridge").
- Before writing or changing MetalGraphics UI, load the plugin's `ui-authoring` and `design-system` skills; take every
  colour, size and font from the theme, and use the library's components (a missing one goes into the library).
  `DesignLintTests` (`MGStudiosTests`, the library's `DesignLint`) fails on a colour written out in any UI folder
  (`MGSurfaces`, `MGChat`, `MGStudios`, `AIStudioApp`, `StudioAgent`, `ChatKit`, `Render3DViewport`); a deliberate
  one carries `// design: <reason>`.
- Settings go through `AppDefaults.shared` (`AIStudioLibrary`), never `UserDefaults.standard`: it is a session's or a
  test shard's own suite when `METALGRAPHICS_DEFAULTS_SUITE` names one. Every `@AppStorage` names it as its store
  (`store: AppDefaults.shared`; `.defaultAppStorage` misses `Commands` and views AppKit hosts). `AppDefaultsTests` fails
  on a `UserDefaults.standard` or an `AppStorage` without it in `Sources/`; a deliberate one carries `// defaults: <reason>`.

## Tests

Run only the tests a change can break: the related-tests skill picks them. Swift test targets that don't need MLX
run in parallel with `python3 Tools/test.py <Target>…` (MetalGraphics' runner, byte-identical; `Tools/test.json`
skips the targets that need MLX's Metal shaders, which only `xcodebuild` compiles); those run with
`xcodebuild test -only-testing` (the related-tests skill's `--run`). Everything `Tools/test.py` can run is about
1,500 tests in about a minute (`python3 Tools/test.py`); run it whole only when a change reaches most targets
(`Package.swift`, a module most others depend on). `Tools/test.json` runs two Render3D
suites with wall-clock bounds `alone`, after the parallel shards.

| Change | Run |
|---|---|
| `Sources/MGSurfaces` (a MetalGraphics surface or store) | `python3 Tools/test.py MGSurfacesTests`, and `--smoke-metalgraphics` |
| `Sources/MGChat` (Sessions, the language models, the chat surface, a coding chat's side panel, the chat's sheets, the Settings window and its Coding Agent tab) | `python3 Tools/test.py MGChatTests MGSurfacesTests`, `--smoke-metalgraphics`, and `--smoke-chat <url>` on the fake GPU server for the language models; for the chat surface and its bridge (`ChatBridge`, `ChatMirror*`) also `--smoke-prompt-chat`, `--smoke-graph-helper`, `--smoke-explorer`, `--smoke-object3d-reach` and `--perf-chats`; for the side panel and the sheets (`SideMirror*`, `ChatSheetsBridge`) also `--smoke-explorer` (no server), `--smoke-git`, `--smoke-flow`, `--smoke-agent` and `--smoke-code-graph` <url> |
| `Sources/MGStudios` (the studios' MetalGraphics surfaces: Characters, Movies, 3D Objects, the Prompt Builder, the Prompt Engine's run card, the Studio agent's panel and overlay) | `python3 Tools/test.py MGStudiosTests`, `--smoke-metalgraphics` (its character sheets, movies, 3D objects and Prompt Builder checks), `--smoke-characters`, `--smoke-movie`, `--smoke-object3d`, `--smoke-object3d-agent`, `--smoke-object3d-reach` and `--smoke-prompt-engine-fake` against the fake GPU server, `--smoke-studio-agent` (with `AISTUDIO_LLM_SIZING=cloud`) for the Studio panel and overlay and their bridges (`StudioPanelBridge`, `StudioOverlayBridge`, `StudioAutomation`), and `python3 Tools/coverage.py` |
| The bridge, the automation commands, the preview's rail panel (`Sources/AIStudioApp/MetalGraphics`) | `--smoke-metalgraphics`, `python3 Tools/coverage.py`, and a live check through MCP (docs/Automation.md) |
| A new library checkout (a pull in `../MetalGraphics`) | the library's `python3 Tools/test-consumers.py --only AIStudio` (in `../MetalGraphics`): `origin/main` against that checkout, in a copy kept in `~/Library/Caches/MetalGraphics/consumers/AIStudio`; the steps are `Tools/consumer.json`'s: the app builds, `python3 Tools/test.py` on the targets that use the library (`MGSurfacesTests MGChatTests MGStudiosTests AIStudioAppTests AIStudioGraphTests Render3DViewportTests`), `python3 Tools/smoke.py metalgraphics`, `python3 Tools/menubar.py --check` and `python3 Tools/coverage.py` |
| `Tools/consumer.json` or `Tools/smoke.py` | `python3 ../MetalGraphics/Tools/test-consumers.py --only AIStudio --from AIStudio=$PWD` (this working tree instead of `origin/main`) |
| A menu item (`AIStudioMenuBar`, `Sources/AIStudioApp/AppMenuBar.swift`) | `python3 Tools/coverage.py` (map it to its command, or ignore it with a reason) |
| The menu bar (`AIStudioMenuBar`) or the shell (`AIStudioShell`, `Bridges`) | `python3 Tools/menubar.py --check` (the built app live, about 10 s): titles, shortcuts, order, enabled, checked and separators in three states against `Tests/Fixtures/menubar.json`; `--record` rewrites it, for a deliberate change only; for the shell also `python3 Tools/coverage.py`, `--smoke-metalgraphics`, `--smoke-ui` (the AppKit `--ui-fixture`) and the launch-argument hooks (`--open`, `--export-presets`, `--install-links`) with a throwaway library |
| A target with MLX in its tests (Flux, LTX2, MLXDiffusionCore, ModelImport, NodesRemote, StableAudio, Wan) | the related-tests skill (`xcodebuild test`) |
| `Render3D`'s frame loop (`Render3DFrameDriver`, `Render3DView`), `Render3DViewport` or the 3D viewers (`Viewer3DBridge`, MGSurfaces' `Model3DPane`) | `python3 Tools/test.py Render3DTests Render3DViewportTests`, then `--smoke-object3d-agent` and `--smoke-object3d-reach` |
| The agents' UI tools (`Sources/Agent/UITools.swift`, `UIDriving.swift`, `AutomationUIDriver.swift`; `UIControl`; `UIAutomationRouter`; `StudioFallbackTools`) | `python3 Tools/test.py AgentTests UIControlTests`, `--smoke-ui-self` (no server), `--smoke-ui` (needs Accessibility and Screen Recording) and `--smoke-studio-agent <url>` |
| Headless sessions (`AIStudioShell.automation`, `configureHeadless`) or the in-memory smoke suite (`Sources/AIStudioSmokeChecks`) | `python3 Tools/test.py AIStudioAppTests` (the suite in memory, about 20 s), `python3 Tools/coverage.py` (launches headless) and `--smoke-metalgraphics` |
| The app graph (`Sources/AIStudioGraph`, its providers in `AIStudioApp/MetalGraphics/AIStudioGraph.swift`) | `python3 Tools/test.py AIStudioGraphTests`, `--smoke-metalgraphics` (`checkAppGraph`) and `python3 Tools/coverage.py` |
| Any other target | `python3 Tools/test.py <its test targets>` |
| The chats' and studios' models (`ChatKit`, `CharacterChats`, `Characters`, `MovieStudio`, `PromptStudio`, `StudioAgent`; the 3D objects' `Objects3D`, `Object3DChats`, `Viewer3D`) | its smoke runs against the fake GPU server (`scripts/fake-gpu-server.sh`; `AISTUDIO_LLM_SIZING=cloud` for the Studio agent): `--smoke-chat`, `--smoke-prompt-chat`, `--smoke-graph-helper`, `--smoke-sessions`, `--smoke-flow`, `--smoke-git`, `--smoke-agent`, `--smoke-code-graph`, `--smoke-explorer` (no server), `--smoke-characters`, `--smoke-movie`, `--smoke-object3d`, `--smoke-object3d-agent`, `--smoke-object3d-reach`, `--smoke-prompt-engine-fake`, `--smoke-welcome`, `--smoke-studio-agent`, each with `<url>` |
| `Package.swift` | the app builds (`scripts/build-app.sh Debug`) and `--smoke-metalgraphics` |

There is no CI: name what was not run in the summary.

## Hot reload

Iterate on a running app, without relaunching: build with `scripts/build-app.sh Debug`, `launch`
`build/AIStudio.app/Contents/MacOS/AIStudio` with `hotReload: true` (not `build: true`), and every saved Swift file
and shader, this package's and the library's, is in the running session in a few seconds (`logs` says so, or gives the
compile error). A new stored property, a new `@State` or a new override needs the script and a new `launch`. It needs
InjectionNext in `/Applications` (it need not run). Limits: `../MetalGraphics/docs/HotReload.md`.

## Automation

Before adding or changing a feature, invoke the `automation-first` skill. MetalGraphics surfaces are driven through
MetalGraphics' MCP server (the `metalgraphics` plugin) in a live session; the AppKit menu bar through `native` (each
item maps to a command). How to launch and drive the app: `docs/Automation.md` and `.claude/skills/app-control/SKILL.md`.
Every feature on a MetalGraphics surface ships with its command (on the UI's own path), labels, a line in both
docs, a test, a check in `--smoke-metalgraphics` (or a smoke run of its own), and a passing coverage check:
`python3 Tools/coverage.py` (the library's, byte-identical, with `mcp_client.py`; about 10 s) launches the built app
headless (`scripts/build-app.sh Debug` first) and fails on a command missing from the docs or from every smoke check and
test, a menu item that neither maps to a command nor is ignored with a reason in `Tools/coverage.json`, or an app that
doesn't go idle. A new menu item fails it until it maps to its command (or is ignored with its reason).
Debug builds serve MetalGraphics' agent link (`AIStudioAgentLink`, `METALGRAPHICS_AGENT_LINK`), so the library's
Agent app can drive AIStudio; never in an automated run unless asked (docs/Automation.md ▸ The agent link). A new
model or document kind adds its nodes to the app graph (`AIStudioGraphContent`, read by `AIStudioGraph`'s providers;
docs/Automation.md ▸ The app graph), which the link's `graph_*` tools and the `appgraph.*` commands read.
