# Moving AIStudio's UI to MetalGraphics — plan

Status: planned 2026-12-19. Phase 0 (the spike) is done: both embeddings work, with five fixes to make first
(§0 Spike results, at the end). Phase 1 is done (its status is under phase 1 below; headless sessions wait for the
app's windows to move). Phase 2 is under way: `NativeView` and the first `NodeGraph` are in the library.

AIStudio draws its windows with SwiftUI and AppKit, in the MetalGraphics Frosted Glass look copied into `MGDesign`.
This plan moves them onto MetalGraphics' retained UI (`MetalGraphicsLib`, `../MetalGraphics`), one surface at a
time, while the app keeps shipping. The models, the engine and the agents stay as they are.

## Decisions

- **Gradual, not a rewrite.** The app runs half SwiftUI and half MetalGraphics for a while: a MetalGraphics view
  hosted inside a SwiftUI window, and native views (web, PDF, terminal, video) hosted inside MetalGraphics trees.
  Phase 0 checks that both work before anything else is built.
- **Retained UI**, as the Renderer and the Editor use. Immediate mode only for what changes every frame (a live
  step preview, a meter), as an `ImmediateRegion` inside a retained tree.
- **Missing components go into the library**, public, with stories, as the design-system rule says. `MGDesign` is
  an app-local copy of the library's components; it shrinks as each piece moves and is deleted at the end.
- **The agents stay AIStudio's.** `Agent`, `ClaudeEngine`, `LLMClient`, `StudioAgent` keep their own loop and
  backends. Only their UI (`ChatKit`) moves, and it is built from the library's chat components (shared with
  `MetalGraphicsAgentUI`), not as a second chat UI.
- **The Agent app** (`swift run Agent` in MetalGraphics) is a developer tool. Once AIStudio's windows are on the
  library, AIStudio serves the agent link (`AgentSessionHost`, `AgentLinkServer.serveIfEnabled`) so the Agent app
  can drive it while developing. Users never see it.
- **Path dependency** on `../MetalGraphics` while developing (the repo moved beside it on 2026-12-19), as every app on
  the library does (`MetalGraphics/docs/ConsumerProjectsPlan.md`).

## What there is today

| Module | Lines | What it draws |
|---|---|---|
| `AIStudioApp` | 16.8k (most of it UI) | the main window: rail, workflow tabs, graph editor, minimap, inspector, results pane, viewer, presets, assets, queue, servers, models window, settings |
| `ChatKit` | 17.1k | chats and coding chats: transcript, tool cards, sessions, plans, flows, git, terminal, web pane, file editor, memory, settings sections |
| `MovieStudio` | 4.9k | movie pages |
| `Characters`, `CharacterChats` | 3.4k | character gallery, editor, creator, chat header and media bar |
| `StudioAgent` | 4.0k | Studio panel, overlay, plan and prompt cards |
| `Objects3D`, `Object3DChats`, `Viewer3D` | 6.4k | 3D object panels, viewer, retopo |
| `PromptStudio` | part of 2.5k | prompt builder and engine views |
| `StudioUI` | 1.2k | audio player, zoomable image, cost sheet, orb, trail |
| `MGDesign` | 4.3k | the design system copy: controls, menus, tooltips, glass, scroll, forms, file picker, window chrome |

About 135 files import SwiftUI. Four windows: main, Models, Prompt Builder, Settings.

**Native views** inside SwiftUI (`NSViewRepresentable`): `WebViewHost`, `WidgetWebView` (WebKit), `PDFPreview`,
`QuickLookPreview`, `TerminalHost` (SwiftTerm), `CodeEditorHost` (`NSTextView`), and the system's video player (AVKit).
The rest (`MGVisualEffect`, `MGWindowConfigurator`, `MGContextCatcher`, `MGDoubleClickWatcher`, `MGScrollFinder`,
`FocusKeyArea`, `MGAnchorView`, `MGWindowDragArea`, `ScrollProbeView`) are workarounds for SwiftUI that the library
does not need.

**State.** `AppModel` and `ChatsModel` are `@MainActor @Observable`. A MetalGraphics tree runs on its window's own
thread (`MetalGraphics/docs/Threading.md`) and reads shared state through a `@Model` (locked, not main-actor) or a
hand-written store with `ModelObservers`. So every model a migrated surface reads needs a thread-safe store or a
bridge.

## What the library lacks

| Needed | Library today | Plan |
|---|---|---|
| A native NSView inside a tree (web, PDF, Quick Look, terminal, video) | nothing | a `NativeView` element: phase 0 tries it app-side, phase 2 puts it in the library |
| Node graph canvas: wires (right-angled, curved, straight), ports, reroutes, groups, minimap, collapse, zoom levels | `NodeCard` (one node's card) | `NodeGraph` in the library, with stories: phase 2 |
| Video player with controls, waveform, audio player | nothing | phase 2 (on `NativeView` for AVKit first, Metal later if needed) |
| Zoomable image viewer, compare view, mask painter | nothing | phase 2 |
| Markdown transcript, tool cards, sessions list | `MetalGraphicsLib/Chat`, `MetalGraphicsAgentUI` | phase 5 grows the library's chat components |
| Menus, tooltips, sheets, alerts, file picker, tabs, forms, sliders | yes | use the library's; delete `MGDesign`'s |
| Code editor | `TextEditor` | replaces `CodeTextView`/`NSTextView` |
| Charts (plot sheet) | `Charts` | replaces `PlotSheet` |

## State bridge

While a model has both SwiftUI and MetalGraphics readers, it lives in one of two ways:

1. **A store both sides read.** The state moves into a locked store with `ModelObservers` (as
   `MetalGraphicsAgentUI`'s `AgentHover` does) or a `@Model`. MetalGraphics trees subscribe as usual. SwiftUI reads
   through a small `@MainActor @Observable` mirror that the store updates with a main-queue post on every change.
   Used for state the migrated surfaces own (the graph, the selection, the results).
2. **A mirror of the main-actor model.** The `@Observable` model stays the truth, and a `withObservationTracking`
   loop on main copies what a tree reads into a `@Model`; edits from the tree go back to main as a posted call.
   Used for models that stay main-actor until the end (`ChatsModel` until phase 5).

Phase 0 checks the first. When a surface's last SwiftUI reader is gone, its mirror goes.

## Phases

Each phase lands as its own PRs, each a surface that works end to end, with its tests, smoke checks and automation
(below). The app ships between them.

### 0. Spike (no merge)

A throwaway package, `Spikes/MGEmbedSpike` on `spike/metalgraphics-embedding`, answers:

- **A.** Does a `RetainedWindowContent` view work as one view among others in a SwiftUI window: sizing, resizing,
  clicks, typing in a field, keys, the theme, two of them in one window, a shared store edited from both sides?
- **B.** Can a native view (a `WKWebView`) sit inside a tree: placed by layout, following a scroll and a resize,
  taking its own input, hidden when its element unmounts? What doesn't work (clipping, z-order over overlays)?

### 1. Join the library

- `Package.swift` depends on `../MetalGraphics` (`MetalGraphicsLib`, `MetalGraphicsAutomation`,
  `MetalGraphicsTesting`, `MetalGraphicsSmoke`). Measure the clean and incremental build before and after.
- `Tools/test.py` and `Tools/test.json` (byte-identical runner), the area-to-tests table in CLAUDE.md, the graph
  hooks in `.claude/settings.json`, the Claude plugin, `AGENTS.md` beside CLAUDE.md.
- The app's process starts `MetalGraphicsAutomation` beside today's `UIControl`, so MCP sees the MetalGraphics
  surfaces as they arrive; `Tools/coverage.py` with its `coverage.json`.
- `Tools/test-consumers.py` in MetalGraphics picks up siblings that depend on it. AIStudio's package is heavy
  (mlx-swift, tree-sitter): decide whether it joins that check, or only its UI targets do.

Done when the app builds and runs as before with the library linked, and a hello-world MetalGraphics panel shows in
the rail behind a flag.

**Status (2026-12-19), first PR:**
- Done: the dependency (found by walking up to `../MetalGraphics`; `METALGRAPHICS_PATH` overrides), `MGSurfaces`
  (the MetalGraphics trees; never imports SwiftUI), the MetalGraphics Preview panel in the rail behind the flag (the
  open tabs through `TabsStore` and `TabsBridge`, New Tab, a click brings a tab in front), live MCP automation with
  `aistudio.inspect`, `tabs.new`, `tabs.select`, `state.save`, `state.restore`, isolation of automation sessions,
  `--smoke-metalgraphics`, `MGSurfacesTests` (`UIHarness`), `Tools/test.py` with `Tools/test.json`, the graph hooks
  and the plugin in `.claude/settings.json`, `AGENTS.md`, `docs/Automation.md`, the `app-control` skill.
- Found on the way, fixed in the library: its Agent app's target was named `Agent`, as is AIStudio's agent module,
  and target names are unique across a package graph (now `AgentApp`, product still `Agent`); its test runner gained
  `skip` for the targets that need MLX's shaders.
- Found on the way, here: `launch` waits for a MetalGraphics window, so an automation session opens with the preview
  panel shown, and its window's `@AppStorage` is the session's own suite.
- Coverage (2026-12-19): `Tools/coverage.py` runs live (the library's script gained a `launch.mode` for apps with no
  headless mode, MetalGraphics#182): 5 commands, 109 menu items, 0 gaps in about 10 s. The SwiftUI menu items are
  ignored one by one with the reason that their surface has not moved, so a new item fails the check; each surface's
  PR maps its items to its new commands.
- `test-consumers` (decided 2026-12-19): AIStudio stays out of the library's consumer check for now. Its clean build
  is about 5 minutes and its MLX tests need `xcodebuild`, against about 40 s for the other apps together, and what it
  uses of the library is small (`MGSurfaces`, the automation host). After pulling a library change, AIStudio runs
  `MGSurfacesTests`, `--smoke-metalgraphics` and the coverage check (CLAUDE.md's test table). Revisit in phase 3,
  when real surfaces are on the library: the check would then take a consumer's own list of targets.
- Not yet: headless sessions and `relaunch` (the app builds with `xcodebuild`).
- Test targets (checked 2026-12-19): every target without MLX passes under `Tools/test.py`, 27 XCTest and 1,493
  swift-testing tests in about a minute, twice in a row. Seven targets need MLX and are skipped there (xcodebuild
  only). `Render3DTests.EnvironmentTests` and `.PerformanceTests` have wall-clock bounds that failed under the
  parallel load, so they run `alone`. Found on the way, fixed in the library's runner: swift-testing tests outside a
  suite were never listed (116 of AIStudio's, and six whole targets), and a shard with only swift-testing tests left
  no times to pack shards with.
- Settings isolated (2026-12-19): every setting goes through `AppDefaults.shared` and every `@AppStorage` names it as
  its store, so a session automation launched, and each `Tools/test.py` shard (`defaultsSuiteEnv`), keeps its settings
  in a suite of its own. Checked live: menu and window settings changed in a session landed in its suite, and the
  user's preferences were byte-for-byte the same after it. `.defaultAppStorage` alone had missed the menu bar's
  `Commands`. `AppDefaultsTests` fails on a new `UserDefaults.standard` or a store-less `AppStorage`.
- Build time: a clean Release build (`scripts/build-app.sh`, packages already downloaded) takes 4 min 51 s with the
  library against 4 min 55 s without, on the same Mac the same day; CPU time 1,267 s against 965 s (+31%), which
  runs in parallel with MLX's.

### 2. Library components

In MetalGraphics, each with its story, immediate story, goldens and a line in the design system docs:
`NativeView`, `NodeGraph`, `MediaPlayer` (video and audio, waveform), `ImageViewer` (zoom, pan, compare), `MaskPainter`.
`NativeView` comes first and carries the spike's fixes: clipping to the tree's clip, hiding when not drawn, forwarding
unused scrolls, and its lag and cost measured. Before phase 3, `MetalWindowView` drops the tree's focus when it
resigns first responder.
This runs in parallel with phase 3, which needs only what the library already has.

**Status (2026-12-19):**
- Done (MetalGraphics#183): `NativeView(host)` and the immediate `ui.nativeView(host)`, with the spike's fixes: the
  view is cut to the clip around it, faded with the opacity above it, hidden when not drawn (scrolled out, unmounted,
  its window closed); a scroll over a view that does not scroll reaches the tree, and `scrolling: .ui` sends every
  scroll there. `MetalWindowView` now drops the tree's focus when another view in the window becomes first responder
  (the phase-3 prerequisite). Guide: `../MetalGraphics/docs/NativeViews.md`.
- Measured live: the view follows the tree 0.05 to 0.1 ms after each frame (3 to 5 ms for the first placement, which
  makes the view), and the window still idles.
- Still to measure: several embedded `RetainedWindowContent` views in one window, each with its own thread and
  display link (the first AIStudio surface that embeds two).
- A view that scrolls itself (`WKWebView`, `NSScrollView`) keeps every scroll over it, at its edges too: AppKit gives
  no way to tell a used scroll from an unused one. Panes that only show (a preview card in a list) use
  `scrolling: .ui`.
- Done (MetalGraphics#184): `NodeGraph`, the canvas's first part. Cards (`NodeCardDrawing`) and curved wires over a
  dot grid; pan (drag, scroll), zoom 0.2 to 2.5 round the pointer (⌘-scroll, pinch, keys), select (click, ⇧/⌘,
  marquee, a wire), drag cards snapped to the grid, wire typed sockets (`NodeSocket.type`, picked up from a linked
  input, dropped on canvas for the node search), Delete, Esc, F, ⌘A, double click. It is controlled: every change is
  a `NodeGraphEdit` for the app to apply as one undo step (a move once, on release), so AIStudio keeps its `Graph`,
  undo and cycle check, mapping edits to `AppModel.mutate`. Each card and socket in view is an automation item, and
  the `graph.*` commands run through the graph's own paths (an app merges `NodeGraphAutomation.commands`). Guide:
  `../MetalGraphics/docs/NodeGraph.md`.
- Measured (release, a 1,000 × 600 view): a drawn frame while panning 1.6 ms for 7 cards, 3.8 ms for 200 cards all
  in view; idle at rest.
- Done (MetalGraphics#185): the wire styles and the zoomed-out card. `NodeGraph(…wireStyle:)` takes the
  `wireStyle` setting's three styles; `NodeWireRouter` is `WireRouter` in the library (backward detours, lanes,
  shrinking stubs), allocation-free, and the hit tests follow the style. Below zoom 0.6 a card is a band of its hue
  and its title, 13 points on screen, as `NodeView`'s detail 0 (the title in the body only, not the header too).
  When the editor moves, `AIStudioLibrary/GraphGeometry/WireRouter.swift` goes; its tests have counterparts in
  `NodeWireRouterTests`.
- Measured (release): 200 cards and wires all in view, zoomed out, 1.9 to 2.4 ms a drawn frame by style.
- Done (MetalGraphics#186): groups, as `GraphGroup`: `NodeGraph(…groups:)` with `NodeGraphGroup` (a card is in it
  when its top-left corner is inside), dragged by the title (or the title floating above when zoomed out) with its
  cards, snapped; resized by the corner (at least 120 × 80); the body lets pans and the marquee through. Edits:
  `.moveGroup` and `.resizeGroup` once on release (AIStudio's live edit plus `commitLiveEdit` becomes one
  `mutateEditor`), `.deleteGroup` (cards stay), `.group` for ⌘G (`NodeGraphGeometry.groupFrame(around:)` is
  `groupSelection`'s rect). The group menu (colour, delete with its cards) stays the app's, on its context menu.
- Done (MetalGraphics#187): the rest of the canvas.
  - Reroutes: `NodeCardContent.reroute` (the 44 × 22 pill, `RerouteView`). ⌥-click on a wire is `.insertReroute`,
    which `insertReroute(into:input:at:)` applies; the app gives the pill the type it resolves (`resolvedType`).
  - Collapsed cards: `isCollapsed` (the header alone, 180 wide, one dot at each end, the link count). The chevron
    and ⌥C are `.collapse`.
  - Run states: `NodeCardState` is `NodeRunState`: pending → `.queued`, `running(step:total:)`, `cached`,
    `done(seconds:)`, `failed`. The status text stays `status`. The ring fills with the steps and does not spin.
  - Previews: `NodeCardPreview`. `.inside` is a Save or Preview node's result (`NodeResultView`, images; video,
    audio and 3D posters are images the app makes). `.below` is the sampler's `livePreview`.
  - The minimap: `NodeGraph(…minimap:)` is `MinimapView`; a click or drag centres the view there.
- Card widgets are drawn, not edited: values are edited in the inspector, as multiline strings already are. Notes and
  subgraph cards are the app's to draw, as cards.
- Done (MetalGraphics#188): the viewers, in `docs/MediaViews.md`.
  - `ImageViewer` is `ZoomableImage` plus `CompareView`. `ImageViewerZoom` is `ImageZoom`: the same range, steps
    and pan limits. The modes are split (the divider), side by side and difference; `ImageDifference.make` is
    `CompareView.difference`.
  - `MaskPainter` is `MaskEditorView`'s canvas. `MaskStroke` is its `Stroke`, and `MaskRaster.render` is `save`'s
    raster. The toolbar (Brush/Eraser, size, Undo Stroke, Clear, Use Mask) stays the app's.
  - `MediaPlayer(url:)`: audio is drawn, replacing `AudioResultView` and `ChatAudioPlayer` (full, and compact
    under 96 points). Video is AVKit's `AVPlayerView` in a `NativeView`, replacing `VideoResultView`.
  - `Waveform` is `Waveform` and `AudioThumb`'s bars; `AudioWaveform.peaks` replaces `MediaIO.waveform`.
  - Images go in as textures: `ImageManager.shared.texture(for: cgImage)`, now public.
  - Not yet: the 3D poster and viewer (`Model3DView`) stay app-side; the immediate UI has none of these.
- Phase 2's library pieces are all in. Next: phase 3, the small surfaces.

### 3. The small surfaces

In this order, each replacing its SwiftUI view in place: Settings, Models window, Servers, Queue, Presets gallery,
Assets, Workflows list, Node Library. They exercise forms, lists, menus, sheets and the file picker, and they read
`AppModel` through the bridge.

**Status (2026-12-20):**
- Done: Settings. The window has two tabs.
  - **General** is MetalGraphics: `SettingsPanel` in `MGSurfaces`, the library's `Form`. It holds Appearance,
    Library, Folders, Graph Editor, Memory, Claude, This Mac, Prompt Styles and Prompt Assistant.
  - **Coding Agent** stays SwiftUI (ChatKit's section, with its MCP, schedule, hooks and skills editors and the Tool
    Use and Studio Memory sheets) until ChatKit moves in phase 5.
  - `ClaudeSettingsSection`, `ThisMacSettingsSection`, `StylesEditor` and `AssistantPromptEditor` are gone.
- **The bridge pattern** for a surface that edits settings:
  - The tree binds a `@Model` (`SettingsModel`; each style a `PromptStyleItem` of its own).
  - `SettingsBridge` on main mirrors `AppDefaults`, `AppModel` and `LocalServer` into it: `UserDefaults`
    notifications and `withObservationTracking`.
  - It hears the tree's writes through a `ModelWatcher`, a `UIElement` no tree holds, subscribed to the model's
    observers from main, and applies them back.
  - Buttons that open a panel, Finder or Terminal post a `SettingsAction` to main.
- **Commands:** `settings.open` (runs the app menu's ⌘, item: SwiftUI's Settings window opens no other way),
  `settings.inspect`, `settings.set`, `settings.chooseFolder`, `settings.addStyle`, `settings.editStyle`,
  `settings.removeStyle`, `settings.restoreStyles`.
- **Checks:**
  - `SettingsPanelTests`: 6 tests, goldens light and dark.
  - `--smoke-metalgraphics` checks the bridge both ways and every command.
  - The coverage check has no gaps.
  - Checked live through MCP: a toggle and a segment clicked by label reached `AppDefaults`, and Add Style added a
    style. The window idles; audit clean.
- Done: the Models window, on the same pattern.
  - `ModelsPanel` in `MGSurfaces` binds `ModelsModel`: the catalog, Models from Links, LoRAs, folders added by hand,
    the Hugging Face token and the Civitai key. Each row binds an item of its own (`ModelsCatalogItem`,
    `ModelsLibraryItem`, `ModelsFolderItem`), kept by id so a row follows its download.
  - `ModelsBridge` on main mirrors `ModelStore`, its `LinkLibrary` and the GPU servers (`withObservationTracking`,
    one mirror per main-queue turn while a download reports progress). The tree's buttons post a `ModelsAction`, and
    a library row's menu commands post their `action`.
  - The download and rename sheets and the Trash dialog are MetalGraphics presentations bound to the model's flags,
    so the bridge and automation present them.
  - The Add from Link / Add File sheet stays SwiftUI (`LibraryAddSheet`, which the main window's LoRA picker shows
    too): the window's SwiftUI host shows it from `ModelsBridge.addRequest`. It moves with the main window.
  - Gone: `ModelManagerView`, `DownloadConfirmation`, `LibrarySection` and `LibraryRow`. The snapshot tool no longer
    draws the window: a Metal layer isn't cached, so its goldens are `MGSurfacesTests`' `models-window-*.png`.
  - **A library gap found here, now closed:** `Menu` and `.contextMenu` had no `TypeSpec`, so the rows built their
    Actions menu by hand in a one-row `VList` slot. MetalGraphics#189 gave both a spec with the items as a handler;
    a row's body now holds `Menu("Actions", items: self.menuEntries)`, made from the bridge's entries each time it
    opens.
  - Commands: `models.open` (Generate ▸ Models…), `models.inspect`, `models.download`, `models.startDownload`,
    `models.stop`, `models.use`, `models.trash`, `models.addFolder`, `models.removeFolder`, `models.useFolder`,
    `models.addFromLink`, `models.addFile`, `models.library`, `models.rename`, `models.dismiss`. The tokens have none.
  - Checks:
    - `ModelsPanelTests`: 7 tests, goldens light and dark.
    - `--smoke-metalgraphics` checks the mirror and every command; the ones that would download or trash are checked
      where they refuse.
    - The coverage check has no gaps; Generate ▸ Models… and Window ▸ Models map to `models.open`.
    - Checked live through MCP: a real click on Download… opened the sheet, which fetched the real file list, and
      Cancel closed it. The window idles; the audit flags only a long LoRA title cut at its one line.
- Done: the sidebar's Servers panel, on the same pattern, with two tabs as Settings has.
  - **Servers** is MetalGraphics: `ServersPanel` in `MGSurfaces` binds `ServersModel` (the header's refresh, the
    empty texts, the editor sheet); each row binds a `ServerItem` of its own (This Mac, the Macs running
    `aistudio-cli serve`, the GPU servers with their functions in a disclosure). A click on a Mac row runs the active
    tab there; a row's menu is `.contextMenu(self.menuEntries)`.
  - The editor is a sheet on the app's window (`.presentationWindow(.attached)`): inline, it would be clipped to the
    270-pt sidebar the panel's host is.
  - **Language Models** stays SwiftUI (ChatKit's `LLMModelsSection` and its sheets) until ChatKit moves in phase 5.
    The switch (SwiftUI, above both) shows only while a GPU server is saved.
  - `ServersBridge` on main mirrors `ConnectionStore`, the language models' refresh and the active tab's run target
    (`withObservationTracking`), works out the editor's URL as it is typed (a `ModelWatcher`), and does what the
    panel asks (`ServersAction`). The editor's token is typed only and never mirrored back; it is cleared on close.
  - Gone: the SwiftUI `ServersPanel`, `ServerRow`, `StatusDot`, `GPUTasksSummary` and `ServerEditor`, and the snapshot
    tool's shots 49–52; the goldens are `MGSurfacesTests`' `servers-panel-*.png` and `server-editor-*.png`.
  - **A library gap found here, now closed:** `.contextMenu(self.menuEntries)`, a method reference, compiled to a
    broken call (the modifier took only a closure). MetalGraphics#191 lets any handler take a reference, and a builder
    closure take an array of elements (`.contextMenu { self.menuEntries() }`); the row uses the reference.
  - Commands: `servers.open`, `servers.inspect`, `servers.show`, `servers.refresh`, `servers.target`, `servers.check`,
    `servers.dashboard`, `servers.functions`, `servers.add`, `servers.edit`, `servers.editor`, `servers.test`,
    `servers.save`, `servers.remove`, `servers.dismiss`. No command types a token.
  - Checks:
    - `ServersPanelTests`: 6 tests, goldens light and dark of the panel and the editor.
    - `--smoke-metalgraphics` checks the mirror and every command against a throwaway server on 127.0.0.1:9.
    - The coverage check has no gaps (43 commands).
    - Checked live through MCP: Add a server opened the editor in its window; the fields typed by real input and
      Save saved the server, whose check came back offline; a click on its row made it the tab's run target. The
      panel idles; audit clean.
- Done: the sidebar's Queue panel, on the same pattern.
  - `QueuePanel` in `MGSurfaces` binds `QueueModel` (the header's Clear Finished and Cancel All, the empty text);
    each row binds a `QueueRowItem` of its own, a job or one row for an XY plot's cells, kept by id so a row follows
    its job's steps. The status is the theme's animated glyphs (clock, spinner, checkmark, error); the rows drag to
    reorder through `VList.onMove(perform: self.move)`.
  - `QueueBridge` on main mirrors `AppModel.queue` (`withObservationTracking`, one mirror per main-queue turn while a
    job reports steps) and does what the panel asks (`QueueAction`). A move is refused with an XY plot queued, as
    before.
  - Gone: the SwiftUI `QueuePanel`, `QueueRow` and `PlotQueueRow`; the history list in the same file (`OutputList`,
    Assets › Output) stays, in `OutputList.swift`, until Assets moves. The snapshot tool's shot 2 keeps the mid-run
    window with the sidebar closed; the panel's goldens are `MGSurfacesTests`' `queue-panel-*.png`.
  - Commands: `queue.open`, `queue.inspect`, `queue.clearFinished`, `queue.cancelAll`, `queue.cancel`,
    `queue.remove`, `queue.move`. Queuing stays the main window's ⌘↩.
  - Checks:
    - `QueuePanelTests`: 4 tests, goldens light and dark.
    - `--smoke-metalgraphics` checks the mirror and every command on jobs queued with their status set (none runs),
      an XY plot included.
    - The coverage check has no gaps (50 commands).
    - Checked live through MCP: ⌘↩ (Generate ▸ Queue Workflow) queued a job, which failed at once with no model in
      the isolated session, and its row said why; a real click on its Remove button removed it. The panel idles;
      audit clean.
- Done: Presets, on the same pattern: the sidebar's panel, the gallery (⌘N) and Save as Preset.
  - `PresetsPanel` in `MGSurfaces` lists the presets by category (`SidebarTitle`, `ListRow`, `KindBadge`); each row
    binds a `PresetItem` of its own. One that can't run is dimmed, with Get (the Models window) or Add (a GPU server).
  - The gallery and the sheet are MetalGraphics sheets on the main window (`.presentationWindow(.attached)`), presented
    by `PresetSheets`, a tree one point in size behind the window's content (scene `main-sheets`) until the window
    moves in phase 4. The menus, the welcome page and the inspector still set `showPresetGallery` and
    `showSavePresetSheet`; the bridge shows the sheets and clears the flags when they close.
  - The gallery's cards are rows of three (`HList` in a `VList` row), the 820-point sheet SwiftUI's adaptive grid
    made; the bridge filters them by the search.
  - `PresetsBridge` on main mirrors `AppModel.presets`, the installed models and the GPU servers
    (`withObservationTracking`), reads a user preset's thumbnail once, and does what the panel asks (`PresetsAction`).
  - Gone: the SwiftUI `PresetsPanel`, `PresetGallery`, `PresetCard` and `SavePresetSheet`, and the snapshot tool's
    shots 13–14 (shots 6 and 23 now have the sidebar closed); the goldens are `MGSurfacesTests`'
    `presets-panel-*.png`, `preset-gallery-*.png` and `save-preset-*.png`.
  - Commands: `presets.open`, `presets.inspect`, `presets.gallery`, `presets.search`, `presets.use`,
    `presets.getModel`, `presets.delete`, `presets.blank`, `presets.saveSheet`, `presets.save`, `presets.dismiss`;
    File ▸ New Workflow from Preset… and Save as Preset… map to `presets.gallery` and `presets.saveSheet`.
- Done: the sidebar's Assets panel, on the same pattern.
  - `AssetsPanel` in `MGSurfaces` binds `AssetsModel` (the tab, the searches and filters, the rename sheet); each file
    binds an `AssetCell` of its own, kept by path. Input is a grid with as many columns as fit the panel's width;
    Output is a list or a grid. Rows are built only near what shows (`LazyVStack`), and a cell asks for its thumbnail
    as it comes into view; the bridge reads it once, off the main thread (a picture, a video's first frame, a sound's
    waveform, a 3D model's poster).
  - Files drag onto the graph editor, still SwiftUI, as their URL: **a library gap found here, now closed:**
    MetalGraphics#192 lets a `.draggable` payload that is a file `URL` or a `String` go on as an AppKit drag once the
    pointer leaves the tree's view, as SwiftUI's does. Finder drops on Input arrive as `ExternalItem`s.
  - `AssetsBridge` on main mirrors `AppModel.assets`, the history, what the results pane shows and what the workflow
    can take (`withObservationTracking`), keeps the tab, Favorites and Grid in `AppDefaults`, and does what the panel
    asks (`AssetsAction`).
  - Gone: the SwiftUI `AssetsPanel`, `InputAssetsView`, `AssetThumb` and `OutputList.swift` (`OutputList`,
    `HistoryActions`, `HistoryRow`, `HistoryThumb`); the snapshot tool's shot 19, and shot 30 has the sidebar closed.
    The goldens are `MGSurfacesTests`' `assets-*.png`.
  - Commands: `assets.open`, `assets.inspect`, `assets.set`, `assets.import`, `assets.refresh`, `assets.show`,
    `assets.addToWorkflow`, `assets.useAsReference`, `assets.useAsFirstFrame`, `assets.rename`, `assets.trash`,
    `assets.restore`, `assets.copyToInput`, `assets.favorite`, `assets.dismiss`.
  - **A library gap found here, now closed:** an unlabelled `TextField` (a search field) kept a label's 12-point gap
    before its box; MetalGraphics#193 drops it (the Editor's and Renderer's goldens followed, Editor#6, Renderer#9).
- Done: the sidebar's Workflows panel, on the same pattern.
  - `WorkflowsPanel` in `MGSurfaces` lists the open workflows (a spinner while one runs, a dot for unsaved changes,
    × to close while hovered), then the library's folders and saved workflows, flattened by which folders are open
    (or what the search finds); each row binds a `WorkflowRowItem` of its own. A saved workflow drags onto a folder
    (an in-tree drag) or onto the panel to move, and out of the panel as its file; Finder drops move workflows in.
    It opens on the click's release (`.onTapGesture`), so a press that becomes a drag opens nothing.
  - `WorkflowsBridge` on main mirrors `AppModel.tabs`, the front tab, the running one and `workflowTree`
    (`withObservationTracking`), keeps which folders are open, and does what the panel asks (`WorkflowsAction`);
    closing and saving still go through `TabCommands` (their alerts and file picker are SwiftUI).
  - Gone: the SwiftUI `WorkflowsPanel`, `OpenWorkflowsSection` and `OpenWorkflowRow`; `TabCommands` stays in
    `OpenWorkflows.swift`. The snapshot tool's shots 1 and 12 have the sidebar closed; the goldens are
    `MGSurfacesTests`' `workflows-panel-*.png`.
  - `--smoke-chrome` checked the design-system menus on a workflow row and the pop-up picker on Assets' kind filter;
    both moved to SwiftUI surfaces that stay (the canvas's menu, the inspector's choice picker, anchored
    `inspector-choice:<input>`). The Studio agent's Open Workflow step points at the panel (`app-sidebar`), as the
    rows have no SwiftUI anchor now.
  - Commands: `workflows.open`, `inspect`, `search`, `refresh`, `toggle`, `openFile`, `activate`, `close`,
    `closeOthers`, `save`, `duplicateTab`, `newFolder`, `rename`, `duplicate`, `move`, `trash`, `import`, `dismiss`.
- Done: the sidebar's Node Library, on the same pattern.
  - `NodeLibraryPanel` in `MGSurfaces` lists every node type by category (`SidebarTitle`, `ListRow`, `KindBadge` in
    the category's hue), searchable; each row binds a `NodeLibraryItem`. A click adds the node at the centre of the
    graph on its release; a drag carries `aistudio-node:` and the type, an AppKit drag once it leaves the panel, which
    the graph editor's drop already reads.
  - `NodeLibraryBridge` on main mirrors `AppModel.schemas` (remote nodes come and go with the GPU servers) and
    filters it; a click sets `nodeAddRequest`, as before.
  - Gone: the SwiftUI `NodeLibraryPanel` (`NodeAddRequest` stays: the graph editor takes it). The snapshot tool's
    shot 20 has the sidebar closed; the goldens are `MGSurfacesTests`' `node-library-*.png`.
  - Commands: `nodes.open`, `nodes.inspect`, `nodes.search`, `nodes.add`.
- **Phase 3 is done.** Every sidebar panel but Movies, 3D Objects and Sessions (phase 5) is MetalGraphics, with the
  Settings window's General tab, the Models window, and the preset gallery and Save as Preset sheets. Left in
  SwiftUI on purpose: Settings' Coding Agent tab and Servers' Language Models tab (ChatKit, phase 5), and the
  Add from Link / Add File sheet (the main window's, phase 4).
- Next: phase 4, the workflow editor.

### 4. The workflow editor

The main window's centre: workflow tabs, the graph canvas on `NodeGraph`, inspector, results pane, viewer, minimap,
mask editor, prompt assistant. The graph model (`GraphRuntime`'s documents, undo) moves to a thread-safe store here;
it is the biggest single piece. Then the main window's frame itself (rail, bars, chrome) becomes a `RetainedScene`.

### 5. Chats and studios

`ChatKit` on the library's chat components (grown in MetalGraphics where generic, kept in AIStudio where not:
coding-chat panes, git, flows), with terminal, web and file panes on `NativeView` and the code editor on `TextEditor`.
Then `StudioAgent`, `MovieStudio`, `Characters`, `Objects3D` (the 3D viewer as a `RenderViewport` over `Render3D`).

### 6. Finish

Delete `MGDesign`, the SwiftUI workarounds and the bridges; the app is `RetainedApplication.run(scenes:…)`. Serve the
agent link so the Agent app can drive AIStudio. Replace `UIControl`'s accessibility-based `ui_*` tools for the app's
own windows with the in-process automation ones.

## Automation and tests

Every moved surface keeps working through MCP from its first PR (global rule): its actions as registered commands,
its controls labelled, a line in the automation docs and the app-control skill, a test, and a smoke check. Headless
tests run it with `HeadlessApp`/`UIHarness` (no window, synthetic input, goldens). The existing `AIStudioSmoke`
checks of a surface are ported when the surface moves, not before.

## Costs and risks

- **Size.** Roughly 45–50k lines of SwiftUI. Phases 3–5 are most of the work; phase 4 alone is the largest PR series.
- **Threading.** SwiftUI code assumes one thread. Every handler that touches `AppModel` from a tree goes through the
  bridge; a missed one is a data race. Phase 0 and the bridge's tests set the pattern.
- **Native views over a Metal layer** cannot be clipped by the tree or drawn under its overlays (menus and popovers
  open in windows of their own, so those are fine; in-tree overlays are not). Phase 0 measures how much this matters.
- **Two UI systems in one process** for months: two theme sources (keep `MGDesign`'s tokens synced from the library
  until it goes), two automation layers.
- **Build time.** The library adds its own build (shaders plugin, macros) to an already heavy package.

## 0. Spike results

Run 2026-12-19 on the local branch `spike/metalgraphics-embedding`, which is not merged (`Spikes/MGEmbedSpike`: `./bundle.sh`, then open
`.build/MGEmbedSpike.app`), checked by hand with real mouse and keyboard input. Screenshots in
`Spikes/MGEmbedSpike/screenshots/`.

**Verdict: the gradual path works.** Both kinds of embedding do what the plan needs. Five things need fixing first,
four of them in the library.

What works:

- **A MetalGraphics view as a SwiftUI view.** `RetainedWindowContent(sceneID:root:).view` returned from an
  `NSViewRepresentable` draws, lays out and resizes with SwiftUI's layout. Two of them in one window work, each on its
  own window thread. Clicks and typing in a MetalGraphics `TextField` work, the theme matches, and closing the content
  in `dismantleNSView` (a SwiftUI `if` turning off) tears it down cleanly; turning it on again builds a fresh one.
- **The shared store (state bridge §1).** A locked store with `ModelObservers` plus a main-actor `@Observable` mirror:
  a write from SwiftUI shows in the tree, and a write from the tree's button shows in SwiftUI.
- **A native view in a tree.** A `WKWebView` placed by an app-side element (`NativeViewHost`: reports where it drew,
  main moves the view, a subview of the flipped `MetalWindowView`) sits where layout puts it, follows the tree's
  scrolling and a window resize, and takes its own clicks and typing.
- **Occluded windows.** A covered window pauses drawing as designed, and catches up (with the shared count) when shown.

What doesn't, and the fix:

| Found | Fix | Where |
|---|---|---|
| SwiftUI and `MetalGraphicsLib` share names (`Text`, `Button`, `VStack`, `Toggle`…): a file importing both fails to type-check, with a compiler crash rather than an ambiguity error | Each file imports one UI; the hosting glue lives in its own files that name nothing shared | AIStudio convention, phase 1 |
| The tree keeps its focus when the view stops being first responder: clicking a SwiftUI field leaves the MetalGraphics field with its focus ring and caret (keys go to the right place) | `MetalWindowView.resignFirstResponder` tells the tree it lost key focus | library, before phase 3 |
| A native view is not clipped: scrolled past the scroll view's edge it draws over the header. The tree's clip is package-only (`Graphics2D.currentClipBounds`), so an app cannot clip it | A library `NativeView` element that clips its view to the tree's clip (a clipping container view), and hides it when it is not drawn | library, phase 2 |
| A scroll with the pointer over the web view never reaches the tree's scroll view, so the list stops scrolling there | `NativeView`'s container forwards scrolls the native view doesn't use to the `MetalWindowView` | library, phase 2 |
| Native views always draw above the tree, so an in-tree overlay (a toast, a drag preview) is hidden under them. Menus, popovers and sheets are windows of their own and are fine | Accept, and keep in-tree overlays away from native panes; `NativeView` documents it | library docs, phase 2 |

Also learned:

- **The library adds about 20 s of build** to a clean spike build (1.4 s incremental); measure it in AIStudio's own
  package in phase 1.
- **Computer use sees nothing inside a MetalGraphics view** (no accessibility elements; a background click did not land).
  Live checks of migrated surfaces go through the library's MCP automation, which phase 1 adds; computer use stays
  for the remaining SwiftUI parts.
- **Not measured:** how many frames the native view lags behind a fast scroll (it is one main-queue hop per drawn
  frame), and the cost of several embedded views each with its own thread and display link. `NativeView` in phase 2
  measures both with the Profiler.
