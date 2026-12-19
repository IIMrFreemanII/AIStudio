# Automation

AIStudio is driven by agents in two ways while its UI moves from SwiftUI to MetalGraphics
(`docs/metalgraphics-migration-plan.md`):

- **MetalGraphics surfaces** (the rail's MetalGraphics Preview panel today, more as they move) through
  MetalGraphics' MCP server: the `metalgraphics` Claude plugin (`.claude/settings.json`), whose server is built
  from this package (`swift build --product MetalGraphicsMCP`). Tools and their arguments:
  `../MetalGraphics/docs/Automation.md`.
- **SwiftUI surfaces** through what the app had before: the `--smoke-…` launch arguments (README ▸ App) and the
  agents' `ui_*` tools in `UIControl` (accessibility and screen capture).

## Launching

Build the app (`scripts/build-app.sh Debug`), then launch it **live** with the MCP `launch` tool and
`executable: <repo>/build/AIStudio.app/Contents/MacOS/AIStudio`, `mode: "live"`.

- **Live only.** The app's windows are SwiftUI, so there is no headless mode, and `launch` with `build: true` cannot
  build it (SwiftPM cannot compile MLX's Metal shaders; the app builds with `xcodebuild`). `relaunch` rebuilds the
  same way, so rebuild with the script and `launch` again.
- **Isolated.** A session automation launched uses a throwaway library (no restored tabs, nothing saved to your
  workflows), throwaway chats and server settings, as the `--smoke-…` runs do, and every setting it reads or
  writes, its windows' `@AppStorage` included, is in the session's own preferences suite (`AppDefaults.shared`,
  `METALGRAPHICS_DEFAULTS_SUITE`, removed when the session closes): your preferences stay as they were.
- **The preview is on** in such a session, and its window opens with the MetalGraphics Preview panel shown:
  `launch` waits until the app shows a MetalGraphics window, and `windows` lists the MetalGraphics views (each a
  "window" with its own id and scene), not the SwiftUI windows around them.

## Commands

| Command | Arguments | Result |
| --- | --- | --- |
| `aistudio.inspect` | none | `tabs` (`id`, `name`, `dirty`, `active`), `activeTab`, `revision` (advanced by every tab change the MetalGraphics surfaces see), `metalGraphicsPreview` |
| `tabs.new` | none | a new text-to-image tab in front, as the panel's New Tab: the inspect result plus `added` (its id) |
| `tabs.select` | `id` | that tab in front, as a click on its row; `not_found` for an id that is not open |
| `state.save` | none | the open tabs (`name`, `graph` as JSON) and `active` (an index) |
| `state.restore` | what `state.save` returned | those tabs, replacing the open ones, with the same one in front |

Before the window has opened, every command returns `not_ready`.

## Labels

| Surface | Control | Label |
| --- | --- | --- |
| MetalGraphics Preview (scene `metalgraphics-preview`) | New Tab button | `New Tab` |
| | a tab's row (`ListRow`) | the tab's name |
| | the tab count | `1 tab`, `2 tabs`… |

## Limits

- The panel's buttons and rows ask the main thread to change the model, and the panel updates from it a moment
  later, so an `act` on them may return no `changes`: pass `until` (for example `{"label": "2 tabs"}`).

## Checks

- `build/AIStudio.app/Contents/MacOS/AIStudio --smoke-metalgraphics` (no model needed): the preview panel in the rail,
  the store mirroring the tabs, the panel's requests, and every command above.
- `python3 Tools/test.py MGSurfacesTests`: the panel and its store headless (`UIHarness`).
- `python3 Tools/coverage.py` (about 10 s, the built app, live): every command in this page or the app-control skill
  and in a smoke check or test, every menu item mapped to its command or ignored with its reason in
  `Tools/coverage.json` (the SwiftUI menus, until their surfaces move), and the app idle when left alone.
