# Moving AIStudio's UI to MetalGraphics — plan

Status: planned 2026-12-19, done 2026-12-21. Phases 0 to 6 are done (each phase's status is under it; for phase 0, §0
Spike results, at the end): every window draws a MetalGraphics tree, and the app runs on the library's
`RetainedApplication.run` with an AppKit menu bar. No file imports SwiftUI, and `MGDesign` is gone.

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

A throwaway package, `MGEmbedSpike` (never committed, deleted 2026-12-21; its findings are §0 Spike results), answers:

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
  **Superseded (2026-12-21, 6.9):** AIStudio joins the check with steps of its own (`Tools/consumer.json`).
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

The main window's centre and right side come first: the graph canvas on `NodeGraph`, the inspector, the results
pane and viewer, and the editor's sheets. Then comes the window's frame. That is about 6k lines of SwiftUI:

| Code | Lines |
|---|---|
| `GraphEditor/` | 1.9k |
| `InspectorView` and `NodeExtras` | 0.9k |
| results, viewer, compare and media views | 0.6k |
| the editor's sheets | 0.4k |
| `ContentView`, `WelcomeView` and `SidebarRail` | 1.1k |

None of it has a unit test today: there is no `AIStudioApp` test target. The window has no tab bar; open workflows
are the Workflows panel's (phase 3).

**Decisions (proposed 2026-12-20):**
- **The graph's truth stays on main.** `WorkflowDocument` (one per tab) is still the model, and
  `AppModel.mutate`/`mutateEditor` still make the undo steps. The editor reads a mirror (`EditorModel`, a `@Model`).
  - Every edit is one `NodeGraphEdit` posted to main and applied through `mutateEditor`, one undo step, as phase 3's
    bridges do.
  - This drops the earlier line "the graph model moves to a thread-safe store". Because `NodeGraph` is controlled, a
    drag costs one main-queue hop, at the release. Nothing outside the UI changes: the engine, `GraphHelperTools`,
    `StudioTools`, `PresetExport` and the automation commands all read and write the tab on main.
  - Revisit only if the hop shows up in 4.2's measurement.
- **The mapping is code we can test.** Turning a `Graph` and its schemas into `NodeGraphNode`s, links and groups is a
  pure function in `MGSurfaces` (`GraphCards`): sockets and hues from `SocketType`, rows from `InputSpec`, run states,
  previews, the current subgraph level. It is tested with `UIHarness` goldens, the editor's first tests.
- **Cards stay editable.** Today a card toggles, types numbers and short strings and picks a LoRA in place, and a note
  is text typed on the canvas. Leaving all that to the inspector would take something away, so the library's cards
  learn to edit (4.1).
- **A flag until it matches.** The new canvas ships behind `AppDefaults` `metalGraphicsEditor`, a Settings ▸ Graph
  Editor toggle that starts off, while 4.2 and 4.3 bring it level with today's. 4.3 then turns it on and deletes the
  SwiftUI editor. The other steps replace in place, as phase 3 did.
- **The main window stays a SwiftUI `Window` until phase 6.** After 4.7 its content is one MetalGraphics view.
  - `AppCommands`, the Settings and Models windows and the app's lifecycle stay SwiftUI until
    `RetainedApplication.run` in phase 6.
  - What hasn't moved by then sits in the tree as `NativeView(NSHostingView)` until phase 5: the chats, Movies, 3D
    Objects, Sessions, the Graph Helper and the prompt dock.

**Steps.** Each step is a PR or more, and a step that needs the library lands its library PR first.

**4.1 What the canvas lacks** (MetalGraphics: stories, goldens, `docs/NodeGraph.md`, the `graph.*` commands)
- **A context menu by target.** `NodeGraph(…menu:)` is given what was right-clicked (`.card(id)`, `.wire(link)`,
  `.group(id)`, `.canvas`) and the graph point, and returns the items as `[UIElement]`, as `.contextMenu` does. A
  right-click on a card that isn't selected selects it first.
- **Drops at a graph point.** `.dropDestination` on the graph reports where in the graph a drop landed: files from
  Finder and the Assets panel, `aistudio-node:` strings from the Node Library.
- **Card widgets that edit:**
  - a toggle flips on a click;
  - a number or short string is typed in a field laid over its row (Return or a click outside keeps it, Esc cancels);
  - a choice or library value is picked from a menu at the row;
  - each is one `.setValue(node:input:value)` edit. A multiline string still says "Edit in the inspector", and nothing
    edits below `summaryZoom`.
- **Notes.** `NodeCardContent.note(text:hue:)` is a card whose body is text, edited in place: a `TextEditor` lies over
  the body while you type, and the text goes out as `.setValue` when you finish.
- **Links:**
  - hidden links (`NodeGraphLink.isHidden`, for when AIStudio's Model Wires is off) still mark their input as linked;
  - a hovered wire shows its link's `label`.
- **Where things are on screen:**
  - `frame(of: .card(id))` gives a card's frame in window points, for the Studio agent's overlay and its anchors
    (`graph-node:<id>`, `graph-canvas`);
  - `reveal(node)` centres a card, for Studio's `scrollRequest` and for a double click on a socket, which shows its
    source.
- **Check on the way:** a dragged card must not snap back between the release and the app's new `nodes`. If it does,
  the graph keeps the drag's positions until `nodes` next change.

**4.2 The canvas, behind the flag**
- **`EditorModel` and `GraphCards` in `MGSurfaces`, with `EditorBridge` on main.**
  - The bridge mirrors the front tab with `withObservationTracking`: its current level's graph, the selection, the
    subgraph path, the run states, the previews, the viewport, and the wire style, minimap and Model Wires settings.
    While a run reports steps, it mirrors once per main-queue turn.
  - It applies each `NodeGraphEdit` through `mutateEditor`. A wire that would close a cycle is refused by not applying
    it, as today.
  - It writes the selection and the viewport back to the tab.
- **`GraphCanvas` in `MGSurfaces`:** `NodeGraph`, with the subgraph breadcrumbs (or the empty-level hint) above it and
  `RunStatusPill` and `ErrorBanner` over it. With the flag on, the centre's `VSplitView` holds it in a
  `MetalGraphicsHost`.
- **Live previews:** a sampler's step image becomes a texture once per step
  (`ImageManager.shared.texture(for:)`), and the previous one is released.
- **Commands:**
  - `graph.*`: the library's `NodeGraphAutomation.commands`, merged into AIStudio's registry;
  - `editor.inspect`, `editor.enterSubgraph`, `editor.exitSubgraph`, `editor.collapseSubgraph`,
    `editor.expandSubgraph`, `editor.arrange`, `editor.align`, `editor.copy`, `editor.cut`, `editor.paste`,
    `editor.duplicate`, `editor.group`, `editor.undo`, `editor.redo`, `editor.view` (wire style, Model Wires, minimap,
    snap);
  - the coverage check's ignored Graph ▸ and Edit ▸ Undo/Redo items map to these.
- **Measure:**
  - panning and dragging a 200-node workflow in the embedded host;
  - the time from an edit to its frame, for a move and a connect (one main hop);
  - that the window idles at rest and between a run's steps.

**4.3 The canvas, level with today's, then on**
- **What's left of today's editor:**
  - the context menus: the canvas (Add Node, Paste, Arrange, Fit), a card (`nodeMenuItems`), a wire (Insert Reroute,
    Delete Wire) and a group (colour, Delete, Delete with Nodes);
  - the node search (`NodePalette`) as a MetalGraphics sheet with a search field and a list. ⌘K, a double click and a
    wire dropped on the canvas open it, and it connects the new node as `pendingWire` does;
  - drops: a file becomes a Load node, a Node Library row becomes its node;
  - a double click enters a subgraph or opens a result;
  - the Studio agent's anchors come from `frame(of:)`.
- **The same card sizes for `GraphOps`.** Its placement uses `NodeLayout`'s sizes; it takes them from
  `NodeCardMetrics` instead, through a size function passed in so `AIStudioLibrary` stays free of UI. Otherwise
  Arrange and Paste would overlap the cards the new canvas draws.
- **Ports:**
  - SmokeChrome's canvas checks (menus, node search, F) move to `--smoke-metalgraphics`;
  - SmokeStudio's checks get `graph-node:` targets back;
  - `--smoke-workflows` stays: it touches only the model;
  - the snapshot tool's shots 1–5 and 20–21 go. Their goldens become `MGSurfacesTests`' `editor-*.png`, from fixture
    workflows: text to image, a running sampler, a subgraph, groups and Reroutes, collapsed cards, zoomed out.
- **Check live with real input:** wire, reconnect, Reroute, group drag, marquee, an edit on a card, drops from Assets
  and the Node Library, and undo of each.
- **Then switch over.** The flag goes on by default. After a live check it goes, along with the SwiftUI editor:
  `GraphEditorView`, `NodeView`, `SpecialNodes`, `MinimapView`, `NodeLayout`, the editor's scroll monitor and
  `FocusKeyArea` there, and `AIStudioLibrary/GraphGeometry/WireRouter.swift` (its tests have counterparts in
  `NodeWireRouterTests`).

**4.4 The inspector**
- **`InspectorPanel` in `MGSurfaces`, on the library's `Form`:**
  - the workflow: name, Save and Save As, run target, add-ons;
  - a node, every `Widget` kind: number; seed with its dice; text, multiline in a `TextEditor`; choice as a `Picker`;
    toggle; file path through the library's file picker; library (the LoRA picker) as a `Menu`; linked inputs as
    "← src.out";
  - `NodeExtras`' sections: model and size, Enhance and Describe, style, Paint Mask, Prompt Builder, the Engine chat;
  - a group, and a selection of several cards.
- **`InspectorBridge`.** `LiteralBindings`' undo becomes one `setEditorLiteral` per finished edit: a field's on
  Return or when it loses focus, a slider's on release.
- **Add from Link / Add File moves here too.** `LibraryAddSheet` comes along, and the Models window's SwiftUI host for
  it goes.
- **Commands:** `inspector.inspect`, `inspector.set`, `inspector.action` (one of an extra's buttons).
- **What goes:** SmokeChrome's `inspector-choice:` and `inspector-name` checks tested SwiftUI chrome that is gone after
  this, so they are retired; `inspector.*` and `InspectorPanelTests` cover what they did. Shots 3–5, 7, 10 and 22 go.

**4.5 Results and the viewer**
- **`ResultsPane`:**
  - images in `ImageViewer`, with compare split, side by side and as a difference;
  - `MediaPlayer`: audio drawn, video in AVKit through a `NativeView`;
  - 3D models in `Model3DLiveView`, through a `NativeView` until phase 5 moves `Viewer3D`;
  - the strip of results and the live preview.
- **`ResultViewer`, the window-wide viewer,** is a MetalGraphics host laid over the window until 4.7, and an overlay in
  the window's tree after it. A native view draws above an in-tree overlay, so the pane's player and 3D view unmount
  while the viewer shows.
- **Commands:** `results.inspect`, `results.show`, `results.compare`, `results.reveal`, `results.copy`,
  `viewer.open`, `viewer.step`, `viewer.zoom`, `viewer.close`.
- **What goes:** shots 15–18 and 23–28.

**4.6 The editor's sheets**
- **Moving:**
  - the mask editor: `MaskPainter` with its toolbar;
  - the XY plot: `PlotSheet` on `Form`;
  - the upscale cost gate, the Studio run gate and the prompt engine gate (moved to 4.7: see the status).
- **Commands:** the library's `mask.*`, and `plot.*`.
- **What goes:** shots 8 and 12.
- **Staying SwiftUI until phase 5, shown from a SwiftUI host on the window:**
  - the Prompt Builder sheet, which moves with the Prompt Builder window and `PromptStudio`;
  - the character sheets;
  - ChatKit's language-model sheets.

**4.7 The window's frame**
- **A spike first, not merged:** `NSHostingView` inside `NativeView`. Try:
  - typing in a chat;
  - focus moving between the tree's fields and SwiftUI's;
  - SwiftUI menus, popovers and `.mgSheet`s opened from inside it;
  - scrolling and resizing;
  - two of them at once.
- **`MainWindow` in `MGSurfaces`:**
  - the title bar (`TitleBar`) and its buttons: the memory gauge and its popover, Cancel, XY Plot, run target,
    Generate, and the Results, Graph Helper and Inspector toggles;
  - the rail, as `SidebarLink`s;
  - the sidebar panels as parts of the one tree, so one window thread replaces the eight hosts phase 3 left (their
    bridges stay);
  - resizable columns, with their widths in `AppDefaults`;
  - the centre: the welcome page, or the canvas over the results;
  - the inspector;
  - the window-wide file drop.
- **The window's sheets** (from 4.6): the three cost gates (upscale, Studio run, prompt engine; `CostGateContent`
  stays SwiftUI for the prompt chats' card and the Movie studio until phase 5) and Add from Link / Add File, one
  MetalGraphics sheet that the main window and the Models window each present when they ask for it.
- **Not moved yet:** the chats, Movies, 3D Objects, Sessions and Servers' Language Models tab sit in
  `NativeView(NSHostingView)`. `MainSheetsHost` goes, since the sheets belong to the tree.
- **Anchors:** the tree's frames feed `ScreenAnchors` (`MGTestAnchors` until 5.11) for the Studio agent,
  `results-button` and `generate-button` included.
- **Commands:** `window.inspect`, `window.sidebar`, `window.panel`, `window.toggle` (results, helper, inspector).
- **Snapshots:** the snapshot tool draws only SwiftUI, so its remaining shots of the window go. `MGSurfacesTests`
  takes `main-window-*.png` from fixture state.

**Done when:**
- the main window's content is one MetalGraphics view, with what hasn't moved hosted inside it;
- these are gone: `GraphEditor/`, `InspectorView`'s node part, `NodeExtras`, `ResultsPane`, `ResultViewer`,
  `CompareView`, `MediaViews`, `MaskEditorView`, `PlotSheet`, `ContentView`'s SwiftUI layout, `WelcomeView` and
  `SidebarRail`;
- the coverage check ignores none of the editor's menu items;
- the editor's goldens and smoke checks replace the snapshot tool's shots of the editor.

**Status (2026-12-20):**
- Done (MetalGraphics#194): 4.1 in the library: card widgets that edit in place (`NodeWidget.control`: toggle, field,
  menu; `lines` for a multiline preview), notes, a right click's menu by target (`NodeGraph(…menu:)`), hidden wire types
  and the hovered wire's label, cards held where a drag left them until the new nodes arrive (no snap-back), and
  `ExternalItem.text` for a Node Library row dropped from another MetalGraphics view. MetalGraphics#195 lets a body set
  the grid (AIStudio's 24) and snapping. Needed no library change: drops (a `.dropDestination` and the viewport map
  them) and card frames for the Studio agent (the bridge works them out from the cards and the viewport).
- Done: 4.2 and the parity part of 4.3, behind the flag (`editor.useMetalGraphics`, the `metalGraphicsEditor`
  setting).
  - `GraphCards` (MGSurfaces, now on `GraphRuntime`) turns a level into cards: sockets for linked or non-scalar
    inputs, widgets for the rest (fields, choice menus, toggles, three-line prompt previews; 0 as the zero label),
    Reroutes typed through, notes, Save and Preview result wells, the live step image, run states, "⟵ Source" on a
    model input while Model Wires is off, bound and exposed subgraph ports.
  - `GraphCanvas` holds the `NodeGraph`, the breadcrumbs, the zoom bar (−, %, +, Fit, Arrange, Minimap, Add node) and
    the node search, a sheet on the window. The menus are the SwiftUI editor's (card, wire, group, canvas with Add to
    Workflow); ⌘C, ⌘X, ⌘V and Escape (leave the subgraph) are its keys. `RunStatusPill` and `ErrorBanner` stay SwiftUI
    over it until 4.7. The minimap hides while the level fits in view, as before.
  - `EditorBridge` mirrors the front tab (once per main-queue turn while a run reports steps), applies each edit
    through `mutateEditor` (a cycle refused with a beep, a value that does not parse refused), keeps the tab's viewport,
    takes the Node Library's, Assets' and Studio agent's requests while it is on, and registers `graph-node:<id>` and
    `graph-canvas` for the Studio agent.
  - Commands: the library's `graph.*` on `Workflow`, and `editor.*` (docs/Automation.md ▸ Workflow editor). Coverage:
    142 commands, no gaps.
  - Checks: `GraphCanvasTests` (6, goldens light and dark); `--smoke-metalgraphics` drives every command; checked live
    through MCP with real input: a card dragged (one Move step), a field typed and kept, the canvas menu by right
    click, the node search typed and Return. The canvas idles; audit clean.
  - Found on the way: edits made in one turn of the main loop share an undo group (`UndoManager.groupsByEvent`), so
    one Undo takes back several commands sent at once; a user's gestures are separate events.
- Done: 4.3's switch-over. The canvas is the editor; the flag and `editor.useMetalGraphics` are gone, and so are
  `GraphEditorView`, `NodeView`, `SpecialNodes`, `MinimapView` and `AIStudioLibrary`'s `WireRouter` (its tests'
  counterparts are MetalGraphics' `NodeWireRouterTests`; `WireStyle` stays, in `WireStyle.swift`). `NodeLayout` stays:
  `GraphOps`' placement and Arrange read it, and its sizes are the library's (`GraphCanvasTests` checks a card's), so
  nothing overlaps.
  - SmokeChrome's canvas checks drive the MetalGraphics menus with real events: right-click, ↓ Return chooses the
    first item (Add Node… on the canvas, Collapse Node on a card, Insert Reroute on a wire), Esc and a click outside
    close it, the viewer covers it, F frames the graph. **A library gap found here, now closed:** a right click left
    the keyboard with SwiftUI, so the menu took no keys; MetalGraphics#196 makes a right click give the view the keys.
  - The snapshot tool's editor shots (20–21, 31–40, the node menu of 41) went: an offscreen SwiftUI render can't draw
    a Metal layer; the canvas's goldens are `MGSurfacesTests`' `graph-canvas-*.png`.
  - Coverage maps every Graph menu item, Edit ▸ Undo and Redo, and View ▸ Wire Style, Model Wires and Minimap to
    `editor.*` commands: none is ignored now (141 commands, no gaps).
  - Checked live with real input: a wire dragged from Empty Latent's output to the Sampler's input (one Connect
    step), and a Node Library row dragged with the real mouse onto the canvas, an AppKit drag across two
    MetalGraphics views (`ExternalItem.text`), added where it dropped (one step).
  - Not run: `--smoke-studio-agent` and `--smoke-welcome`, which need the fake GPU server, whose Python environment
    does not resolve here (its `models` and `music` extras pin different `transformers`). The Studio agent's
    `graph-node:` anchors are what SmokeChrome's card menu check aims its right click by.
- Done: 4.4, the inspector.
  - `InspectorPanel` (MGSurfaces) draws rows `InspectorBridge` describes for the selection, each kind a small
    component: headers, label and value, notes, fields (text, number, seed with Random, path with Choose…), a multiline
    editor, switches, menus, a stepper, rows of buttons, a picture with lines, a spinner with Stop. Every row binds an
    `InspectorRowItem` of its own, kept by id, so a field keeps its text while the rest change.
  - `InspectorBridge` builds the rows on main from what `InspectorView` and `NodeExtras` showed: the workflow (name,
    file, Save, batch, Randomize seed, Add to Workflow, model), a node (title, type, id, last run, inputs by widget,
    outputs) with its extras (model menu and Choose Folder, size presets, prompt tools and style, picture with its
    mask buttons, video and sound, voice preview, Prompt Builder and Engine Chat, GPU server and what it says, Prompt
    Engine's character, the LoRA card with trigger words), a group (title, colour, count, delete) and several nodes.
    Each edit is the same model call as before: one undo step. Typed text is kept on Return or after a 0.7 s pause
    (MetalGraphics' TextField has no focus-change handler a body can set).
  - Gone: `InspectorView`, `WorkflowInspector`, `NodeInspector`, `GroupInspector`, `LiteralBindings`, `NodeExtras`,
    `LibraryPicker` and `LibraryItemCard`; `SettingsView.swift` keeps the Settings window's tabs and `Thumbnail`.
    SmokeChrome's pop-up picker and text-menu checks were on the SwiftUI inspector and are retired.
  - The Add from Link / Add File sheet (`LibraryAddSheet`) stays SwiftUI, shown from the main window as before: it
    moves with the editor's sheets (4.6).
  - Commands: `inspector.inspect`, `inspector.set`, `inspector.press` (coverage: 144 commands, no gaps).
  - Checks: `InspectorPanelTests` (2, goldens light and dark); `--smoke-metalgraphics` drives the workflow, a node, a
    group and several nodes; checked live: audit clean in both, the seed typed with real keys and Return (one "Change
    seed" step), idle.
  - Not re-run: `--smoke-chrome` after this change — the Mac's screen was locked (loginwindow in front), so no app
    could become active for its real events; it passed in full at the end of 4.3.
- Done: 4.5, results and the viewer.
  - `ResultsPanel` (MGSurfaces): the title bar (the file, Reveal, Open in the viewer, Hide), the result — the empty
    state, a run starting, a picture in the library's `ImageViewer` (its menu: Open in Viewer, Reveal, Copy Image),
    two compared, a video or a sound in `MediaPlayer` — and the strip of the tab's results (a click shows one, a double
    click opens it). Collapsed, it is the title bar alone.
  - `ViewerPanel`: the full-window viewer, a MetalGraphics host laid over the window that takes the keyboard when it
    opens: the bar (name, place, size, −, %, +, 1:1, Fit, Reveal, ×), ← → and the side buttons, Escape.
  - `ResultsBridge` mirrors the front tab's preview, shown result, compare and outputs, makes each picture a texture
    once, and reads the viewer's picture from its file off the main thread.
  - 3D results stay the SwiftUI viewer (`Model3DView`), laid over the pane and the viewer, until 4.7 settles SwiftUI
    inside a tree.
  - Gone: `ResultsPane`, `ResultContent`, `ResultStrip`, `ResultThumb`, `ResultViewer` and `CompareView`.
  - Commands: `results.inspect`, `results.show`, `results.reveal`, `results.copy`, `results.hide`, `viewer.open`,
    `viewer.step`, `viewer.zoom`, `viewer.close`; View ▸ Open Result in Viewer and Hide Results Pane map to them
    (coverage: 153 commands, no gaps).
  - Checks: `ResultsPanelTests` (4, goldens of the pane light and dark and of the viewer); `--smoke-metalgraphics` on
    two pictures it makes (Reveal and Copy only where they refuse); checked live on a result shown from Assets: the
    pane, the viewer at 85%, "1 of 63", Escape closing it; idle, no log errors.
  - Known: the audit reports the picture's right-click area as unlabeled — the library's `.contextMenu` wrapper takes
    no label from what it wraps (a library change).
  - Not run: `--smoke-chrome` (the screen was still locked).
- Done (MetalGraphics#197): a component mounted while another thread wrote a model it reads kept the old value: it
  read its models while built and subscribed after. `--smoke-metalgraphics` failed on "the canvas draws its cards"
  about two runs in five because of it (the canvas host is rebuilt as tabs change); its mount now reads them again
  when any model was written meanwhile.
- Done: 4.6, the editor's sheets.
  - `MaskEditorPanel` (MGSurfaces, `EditorSheets.swift`): Brush / Eraser, the brush size, Undo Stroke, Clear, Cancel,
    Use Mask, and the library's `MaskPainter` over the picture with the mask it had. `SheetsBridge` opens it from the
    inspector's Paint Mask… (`maskEditorTarget`); Use Mask renders the strokes at the picture's size
    (`MaskRaster`), saves the PNG and wires it in as before (one undo step).
  - `PlotPanel`: each axis's Input menu, Values field (with its hint), Search and replace switch and what the values
    read as, the count, Queue Plot. The bridge parses the axes as they are typed; X starts on the first Sampler's
    seed.
  - Both are sheets the canvas's tree presents; Escape closes them.
  - Gone: `MaskEditorView`, `MaskEditorSheet`, `PlotSheet`; the snapshot tool's shots 8 and 12.
  - Commands: `plot.open`, `plot.inspect`, `plot.set`, `plot.queue`, `plot.cancel`, `maskEditor.open`,
    `maskEditor.inspect`, `maskEditor.stroke`, `maskEditor.brush`, `maskEditor.undo`, `maskEditor.clear`,
    `maskEditor.use`, `maskEditor.cancel`, and the library's `mask.list`, `mask.inspect`, `mask.stroke` (its
    `image.*` and `media.*` wait for checks on the results pane) — coverage: 169 commands, no gaps.
  - Checks: `EditorSheetsTests` (3: a drag paints and Undo Stroke takes it back, Use Mask and Queue Plot ask main,
    goldens of both light and dark); `--smoke-metalgraphics` (Queue Plot and Use Mask where they refuse, nothing
    queued or saved); `--smoke-chrome` passes again; checked live with real input: a drag on the picture paints one
    stroke, Undo Stroke and Escape; Values typed reads "seed 5 · seed 6", "2 × 1 = 2 images"; audit clean, idle, no
    log errors.
  - Moved to 4.7: the three cost gates and Add from Link / Add File. The gates open while the welcome page, a chat
    or a movie is in front, where the canvas's tree is not mounted, and the Models window shows Add from Link too;
    in 4.7 one tree is always there to present them.
- Done (spike, not merged; branch `spike/nativeview-hosting`): SwiftUI inside a tree through
  `NativeView(NSHostingView)`, a real chat and a pane of controls side by side, the pane in a tree `ScrollView`. Tried
  with real input:
  - typing works in the tree's field, the SwiftUI field (its Return submits) and the chat's composer (⇧↩ lines);
  - focus moves between them on a click, one focus at a time; a SwiftUI button doesn't take the keyboard, so the
    tree's field keeps it after one;
  - SwiftUI menus, pickers and popovers open above everything, their fields take the keys;
  - the pane's own list scrolls, a scroll of the tree carries the pane, a resized window lays it out again;
  - two hosting views at once, and the same chat in a second window, stay in step;
  - `.mgSheet`s need the window-wide SwiftUI overlay above the tree (a presenter in the pane confines them to it);
  - inside the tree's view a hosted pane's `.keyboardShortcut(.cancelAction)` (Escape) never fires, the overlay's
    does: a library follow-up (key routing through `MetalWindowView` to a native view).
  - Idle at rest, no log errors.
- Done: 4.7a, the window under its title bar as one tree.
  - `MainWindow` (MGSurfaces): the rail (`RailButton`s, Home and the panels, the queue's badge, the shown one's
    accent bar), the sidebar (phase 3's panels in the tree; Movies, 3D Objects, Sessions and Servers in a
    `NativeView`), the canvas over the results with handles that drag their widths and height, the run pill and the
    error over the canvas, the Graph Helper in a `NativeView`, the inspector, the window-wide file drop; the preset
    gallery and Save as Preset presented by it.
  - What is in front instead of the workflow (the welcome page, a chat, a movie, a 3D object) is one `NativeView`;
    a 3D result is a `NativeView` in the results pane. Their sheets go to the window's presenter, drawn over the whole
    window by ContentView.
  - `MainWindowBridge` mirrors what is in front, the columns and the settings, writes dragged widths back, keeps the
    rail and the Studio agent's anchors (`sidebar-rail`, `app-sidebar`, `rail-welcome`, `sidebar-tab:<panel>`) from the
    tree's frames. The canvas reports its origin in the window, so the editor's screen points and anchors still land.
  - One window thread for the window's content, where phase 3 and 4.2–4.5 left about a dozen hosts.
  - Gone: `SidebarRail`, `AppSidebar`, `SidebarPanelView`, `RunStatusPill`, `ErrorBanner`, `MainSheetsHost` and the
    per-panel hosts; ContentView keeps the SwiftUI title bar, the viewer overlays and the `.mgSheet`s.
  - Commands: `window.inspect`, `window.sidebar`, `window.panel`, `window.home`, `window.toggle`, `window.resize`
    (coverage: 175 commands, no gaps).
  - Checks: `MainWindowTests` (3: a rail click, handle drags clamped, goldens light and dark); `--smoke-metalgraphics`
    (the window's commands, the settings restored) and `--smoke-chrome` pass; checked live with real input: the
    Sessions panel and the welcome page in their native views, a SwiftUI menu from the welcome page, Blank Workflow
    back to the canvas, the inspector's handle dragged to its 460 limit; idle, no log errors.
- Done: the three cost gates (the upscale's, Studio's run, the prompt engine's) are one MetalGraphics sheet the
  window's tree presents (`CostGatePanel`: the plans, the lines and total, the notes, Cancel and Run), shown by
  `SheetsBridge` whichever gate waits and closed when the app clears it. `CostGateSheet` stays SwiftUI for the Movie
  studio and the prompt chats' card (phase 5). Commands `gate.inspect`, `gate.choose`, `gate.run`, `gate.cancel`;
  checks: a golden light and dark, `--smoke-metalgraphics` on a gate it makes (its Run only notes that it ran).
- Done: the viewer is in the window's tree, over everything (its own host goes); a 3D result in it is a `NativeView`.
  While it is open the native views under it (a SwiftUI sidebar panel, the Graph Helper, what is in front, a 3D result
  in the pane) hide, since they would draw above it, and its background takes the clicks it doesn't use. It takes the
  keyboard when it opens. Checked live: open on a picture, a click on the rail under it does nothing, Escape closes
  it; idle, no log errors. The audit reports the elements under it as overlapping (a false positive: they are covered).
  `--smoke-chrome` not re-run (the screen was locked).
- Done (MetalGraphics#198): the title bar is in the tree. The main window's tree draws under the title bar
  (`chrome: .translucent` in the SwiftUI `Window` scene, which keeps the menus, `openWindow` and the SwiftUI sheets'
  overlay); its toolbar is the library's new `WindowToolbar`: 52 tall, past the traffic lights the window centres in
  it, its empty parts dragging the window. The buttons are the SwiftUI bar's; the memory gauge is a progress bar and
  a menu of the loaded models (Unload), the run target a menu. Departure: the Studio agent's animated orb is an icon
  that turns accent while it works. `MGTitleBar` is no longer used by the main window; `RunTargetPicker`,
  `MemoryGauge` and `LoadedModelsView` go, and the snapshot tool's shot 29. The Studio agent's anchors
  (`studio-agent-button`, `generate-button`, `results-button`) come from the toolbar's frames. Checked live with real
  input: a drag on the bar moves the window, the sidebar button, the run target's menu; idle; `--smoke-chrome` passes.
- Done: the welcome page is in the window's tree (`MGSurfaces.WelcomePage`, kept in step by `WelcomeBridge`): the idea
  box, the start cards (Workflow's menu a popover), four columns of recents and the strip of what was made, their
  pictures read once per file off main. The Studio agent's anchors come from the tree's frames, as the rail's do;
  the commands are `welcome.*`. Departure: the header's animated orb is the Studio agent's icon.
- Done: Add from Link / Add LoRA File is one MetalGraphics sheet (`LibraryAddPanel`, kept by `LibraryAddBridge`),
  presented by the main window's tree (the inspector's LoRA and cloud model rows) and the Models window's, each
  through a flag of its own; `LibraryAddSheet` and `LinkCard` are gone. The commands are `libraryAdd.*`.
- Done: the snapshot tool's shots of the window. The window's tree is a Metal layer, which an offscreen render can't
  capture: the shots of its surfaces (1–30, 53–57, 80) are gone, their goldens being MGSurfacesTests'; the chat, Graph
  Helper and SwiftUI panel shots draw what the tree hosts with `SnapshotWindow` (`ContentView(snapshot: true)`), the
  window's sheets over it, as before.
- Done (MetalGraphics#199): Escape in a field inside a native view reaches the window, so a SwiftUI `.cancelAction`
  button in a `NativeView` fires. (MetalGraphics#200): a `.contextMenu` or `.onHover` around an icon button takes the
  button's label. The library's `image.*` and `media.*` are registered for the results pane and the viewer (`Result`,
  `Viewer`), with smoke checks.
- Phase 4 is done. Next: phase 5, chats and studios.

**Risks:**
- **Threads and display links.** Phase 3 left eight hosts in the window, each with its own thread. Until 4.7 the
  centre adds two or three more. Measure idle CPU and memory at each step; 4.7 merges them into one.
- **Native views draw above the tree.** Video and 3D results draw over in-tree overlays: a toast or a drag preview
  would be hidden. Menus and attached sheets are windows of their own, so they are fine.
- **The Graph Helper edits often.** `GraphHelperTools.edit` sets `doc.graph` many times in one reply. The mirror
  copies once per main-queue turn, but check that a long reply doesn't flood the tree.
- **Fields on cards at any zoom.** A field over a row has to follow its card's zoom and pan while you type, or end
  the edit when the view moves.

### 5. Chats and studios

Everything the main window still hosts as SwiftUI moves: the chats (the Centre, the Graph Helper, the prompt dock, the
3D object's chat), the coding chat's side panel, the Sessions panel, the language-model sheets, then the studios:
Characters, Movies, 3D Objects and the viewer, the Prompt Builder, and the Studio agent's panel and overlay. That is
about 23k lines of SwiftUI, nearly four times phase 4:

| Module | Lines in SwiftUI files | Module |
|---|---|---|
| `ChatKit` | 10.6k | 17.1k |
| `MovieStudio` | 3.0k | 4.9k |
| `Objects3D`, `Object3DChats`, `Viewer3D` | 3.5k | 6.4k |
| `Characters`, `CharacterChats` | 1.9k | 3.4k |
| `StudioAgent` | 1.6k | 4.0k |
| `StudioUI` | 1.2k | 1.2k |
| `PromptStudio` | 0.9k | 2.5k |
| the app's hosting (`MainWindowSwiftUI`, `HelperPanel`, `PromptDockPanel`, `PromptBuilderSheet`, `ServersPanel`, `ContentView`'s sheets) | 0.5k | |

Some of those files are mostly not views: `StudioController` (718) and `Object3DRetopo` (about 785 lines of logic)
import SwiftUI for a few types. The large views are `ChatView.swift` (2,082 lines: the header, transcript, turn and
composer), `ToolCards.swift` (1,098, with one `ToolCard` of about 410), `MovieVideoPages` (816), `LLMModelsSection`
(796, both language-model sheets included), `Object3DViewer` (727) and `GitChangesPane` (555).

None of these views has a unit test. Their checks are smoke checks that drive the models and read `ScreenAnchors`
(`--smoke-chat`, `--smoke-explorer`, `--smoke-movie`, `--smoke-characters`, `--smoke-object3d`,
`--smoke-prompt-engine`, `--smoke-studio-agent` and others), the `--perf-chats` and `--perf-stream` timings, and the
snapshot tool's SwiftUI shots. No automation command reaches them yet. `Tools/coverage.json` ignores their menu items
as "SwiftUI, not on MetalGraphics yet":
- File: New Chat, New Character Chat…, New Coding Chat…, New Prompt Chat, New Movie, New 3D Object;
- View: the Side Panel, Files, Changes, Plans, Browser, Terminal and Every Step toggles, and the next and previous open
  item;
- Generate: Prompt Builder…;
- Window: Prompt Builder, Studio Agent.

The library already has the generic chat parts, in `MetalGraphicsLib/RetainedModeUI/Chat/`:
- `ChatMessage`, `MarkdownText` (rebuilds only the blocks that changed as text streams), `ThinkingBlock`;
- `ToolCallCard`, `ApprovalCard`, `ChoiceCard`, `PlanChecklist`, `DiffView`;
- `ChatComposer` (the app supplies the editor), `MentionPopup`, `ReferenceChip`, `InlinePrompt`.

`MetalGraphicsAgentUI`'s `ChatPanel` assembles them around Claude Code's `AgentSession`.

**Decisions (proposed 2026-12-20):**
- **The same pattern as phases 3 and 4.**
  - The truth stays on main in the feature models: `ChatsModel`, `ChatDocument`, `MoviesModel`, `CharactersModel`,
    `Objects3DModel`, `PromptsModel`.
  - A bridge in `AIStudioApp` mirrors what a surface shows into `@Model` stores with `withObservationTracking`, and
    applies its actions through the models' own calls, one undo step where there is undo.
  - While a reply streams, the mirror runs once per main-queue turn and writes only the turn that changed. Only that
    row's `MarkdownText` re-parses, and only its changed blocks.
- **Two new modules, not a bigger `MGSurfaces`.**
  - `MGChat` holds the chat surface, the coding panes, Sessions and the language-model sheets. `MGStudios` holds
    Characters, Movies, 3D Objects, the Prompt Builder and the Studio agent's panel and overlay.
  - Neither imports SwiftUI or a feature module, so names like `ChatComposer`, `ChatHeader` and `DiffView`, which
    exist on both sides, never meet in one file.
  - `MGStudios` depends on `MGChat`, because the 3D object's workspace and the Studio panel hold a chat. Both depend
    on `MGSurfaces` for its shared panels (`CostGatePanel`, the window).
  - Each module gets its own test target (`MGChatTests`, `MGStudiosTests`), so a change to a studio builds and tests
    neither the editor nor the chat.
- **Compose the library's components, not `ChatPanel`.**
  - `ChatPanel` and `ChatTurnView` are tied to Claude Code's stream-json session. AIStudio's chats have several
    backends (Claude, local models, the GPU server) and kinds (character, coding, prompt, 3D object, flows).
  - So `MGChat` maps AIStudio's turns and blocks onto `ChatMessage`, `ToolCallCard` and the rest itself, with
    `ChatTurnView` as reference code.
  - What any chat app would need goes into the library first (5.2). What is AIStudio's stays here: tool cards per
    tool, flows, git, cost cards, characters.
- **AppKit content stays AppKit, in a `NativeView`.** These views are owned by models (`ChatWebPage`,
  `TerminalSession`, `FileBuffer`), so each becomes one `NativeViewHost` per model object, kept as chats switch:
  - the web pane's `WKWebView` and the transcript's live widgets (`WidgetWebView`);
  - the SwiftTerm terminal;
  - `PDFView` and `QLPreviewView` in the file preview;
  - video, through the library's `MediaPlayer` (AVKit inside).
- **The code editor moves in two steps.**
  - First the existing `NSTextView` (`FileBuffer.textView`, its ruler and the tree-sitter `SyntaxStyler`) sits in a
    `NativeView`.
  - Then `FileBuffer` keeps its text in a `TextDocument`, and the library's `TextEditor` shows it, with line numbers,
    folding and find. Highlighting comes from a `TextStyler` over `CodeEditing`'s tree-sitter highlights, which stays
    in AIStudio.
  - `FileBuffer`'s text *is* `textView.string` today, with its undo and delegate wired to the view. So the second step
    is a model change, with tests of its own, not a view swap.
- **The 3D view becomes a `RenderViewport`.**
  - `Render3D` learns to draw into an `MTLTexture` on the library's device (`Model3DOffscreen` starts this), handed to
    `RenderViewport` as a `ViewportFrame`. The viewport's orbit, pan, zoom and pick callbacks drive `Render3D`'s
    camera.
  - Until then `Model3DLiveView` stays in a `NativeView`, as it already is in the results pane.
- **Models stop presenting UI.**
  - `ChatsHost.presenter: MGPresenter`, and about 22 `presenter.alert` calls in model code (flows, sessions, git,
    characters, the 3D viewer), become calls on a UI-free `AlertPresenting` protocol: a title, a message and buttons
    in, the chosen button back.
  - The app implements it with the window tree's `.alert`. Phase 6 can then delete `MGDesign` without touching a
    model.
- **Data instead of `AnyView` seams.**
  - `ChatsHost.featureHeaderItems`/`featureComposerBar` (character chats) and `StudioAgentPort.stepRow` return values
    the chat surface draws: header items, a media bar's items, a step's row.
  - `StudioAgentPort` stops importing SwiftUI.
- **A flag for the chat only.**
  - The chat surface shipped behind `AppDefaults` `metalGraphicsChat` (Settings ▸ General, off at first) while 5.4
    brought it level, because it is used in four places and carries the perf baselines. 5.4's third part turned it on
    and deleted the flag and the SwiftUI chat (status below).
  - The other steps replace in place, as phases 3 and 4 did.
- **`ScreenAnchors` (AIStudioLibrary; MGDesign's `MGTestAnchors` until 5.11) is the Studio agent's map.** Every
  surface that moves feeds its anchors from the tree's frames, as `MainWindowBridge` does. The agent's tools aim at
  about 45 `movie-*` names, the 3D object's, the sidebar's and the chat's, so a name that disappears breaks the agent,
  not a test.

**Steps.** Each step is a PR or more, and a step that needs the library lands its library PR first.

**5.1 Groundwork** (no visible change)
- **The modules.** `MGChat` and `MGStudios` with their test targets, `Tools/test.json` shards and the CLAUDE.md test
  map.
- **`AlertPresenting`** replaces `MGPresenter` in `ChatsHost`, `CharactersModel` and `Viewer3D`. The SwiftUI views
  keep working through an adapter until they move.
- **The `AnyView` seams become data,** with the SwiftUI side drawing the data, so the switch in 5.4 changes no
  feature module.
- **Shared pieces the studios and the chat both use,** each a component with a golden:
  - `CostGateContent` as a card (the prompt chat's and the Movie studio's, on `CostGatePanel`'s rows);
  - `CharacterAvatar`;
  - the audio player (`ChatAudioPlayer` on the library's `MediaPlayer` and `Waveform`);
  - `PanelHeader` for the Movies, 3D Objects and Sessions panels.
- **The fake GPU server's environment.**
  - `--smoke-welcome` and `--smoke-studio-agent` have not run since 4.3, because the server's `models` and `music`
    extras pin different `transformers`.
  - Fix the lock (or split the extras) so both run. They are the Studio agent's only end-to-end checks, and 5.10
    needs them.

**5.2 What the chats lack** (MetalGraphics: components, stories retained and immediate, goldens and
the library's docs)
- **`ChatTranscript`:**
  - lazy rows of variable height over `LazyVStack`;
  - pinned to the bottom while at the bottom, so a streaming reply stays in view, and left alone once you scroll up;
  - a "Jump to latest" button;
  - a public way to keep the visible row still when rows above it change height. `ScrollView.contentSizeDidChange(_:
    offsetBy:)` is internal today; only `TextEditor` uses it;
  - `scrollTo(id)` for rows not built yet (today's proxy reaches only built rows), for find and jump-to-turn.
  - `ChatPanel` moves onto it later (a library follow-up, not this phase).
- **Selectable text.**
  - Today's transcript lets you select text in messages, Markdown, tool output and flow cards (`.textSelection`, 40
    uses in ChatKit). The library's `Text` selects nothing.
  - Selection within a `Text` and a `MarkdownText` (drag, double click, ⌘C, ⌘A) at least, and across the messages of
    a transcript if it fits.
- **`MarkdownText` grows:**
  - code blocks keep their fence's language, highlighted by a `TextStyler` the app supplies (Swift and Markdown
    ship). Each block gets a Copy button and an action slot (AIStudio's Run);
  - tables, horizontal rules, strikethrough and task lists;
  - images, through an attachment provider as `TextEditor`'s;
  - three levels of lists.
- **`ChatMessage`** gets an actions slot (copy, retry, edit, branch) shown on hover, and a streaming indicator for a
  reply that has no text yet.
- **A wrapping layout** for chips. The library has none, and AIStudio's `MGFlowLayout` is used by the chat's follow-up
  chips, the Prompt Builder, the prompt chat, Characters and the 3D viewer.
- **A `NativeView` in a lazy row.**
  - Scrolling `.ui` by default inside a transcript, so a web widget doesn't trap the wheel.
  - Mounted and unmounted as its row is built and recycled; height reported by the content (a widget's page).
- **Measure:** a 2,000-turn transcript of Markdown and tool cards — building it, scrolling it, switching to it, and a
  reply streaming at 20 Hz. These are the numbers `--perf-chats` and `--perf-stream` take today.

**5.3 Sessions and language models**
- **`SessionsPanel` in `MGChat`,** a sidebar panel in the window's tree (one `NativeView` fewer):
  - grouped by project;
  - pinned and archived;
  - search;
  - each row's menu.
- **The Servers panel's Language Models tab:** `LLMModelsSection` with its install, Mac copy and model rows. The
  Servers panel's segmented picker becomes the library's.
- **The two language-model sheets** (`LLMAddSheet`, `LLMSettingsSheet`), presented by the window's tree. Two of
  `ContentView`'s `.mgSheet`s go.
- **Commands:**
  - `sessions.inspect`, `sessions.open`, `sessions.new`, `sessions.rename`, `sessions.pin`, `sessions.archive`,
    `sessions.search`;
  - `llm.inspect`, `llm.add`, `llm.settings`, `llm.install` and `llm.load`.
  - Install, load and Mac copy start downloads or real work, so they are checked only where they refuse.
  - Archive and delete are checked only on sessions the check makes.
- **Ports:** `--smoke-sessions`' UI checks; the snapshot tool's LLM shots (58, 60 and the context shot) go, their
  goldens being `MGChatTests`'.

**5.4 The chat, behind the flag, then on**
- **`ChatSurface` in `MGChat`, with `ChatBridge` on main.** Each row of today's chat maps to a library component:

  | Today's chat | `ChatSurface` |
  |---|---|
  | header (`ChatHeader`) | the engine chip and its menus, the project, the context ring and its popover, the feature's header items |
  | banners | bypass, MCP trust, cold model, undo (`HelperUndoBar`) |
  | transcript | the `ChatTranscript` of 5.2 |
  | a turn | `ChatMessage` |
  | its quote | `QuoteBlock` |
  | its thinking | `ThinkingBlock` |
  | each tool call | `ToolCallCard`, with AIStudio's details per tool: diff, media, steps, the todo list |
  | permission | `ApprovalCard` |
  | question | `ChoiceCard` |
  | plan | `PlanChecklist`, with Adopt Plan |
  | other turn parts | rewind, flow, session, widget and 3D model cards; reply errors; follow-up chips; the branch switcher; run stats |
  | composer | the library's `ChatComposer`: a `TextEditor` (⇧↩ lines), @-suggestions in `MentionPopup`, the effort and permission-mode menus, attachments (the open panel through `performOnMain`), dictation, the queued bar |
  | empty state | `ChatEmptyState` |
  | `ChatMediaViewer` | a window-wide overlay in the tree, on `ImageViewer` and `MediaPlayer`, hiding the native views under it as the viewer does |
- **Where it shows** with the flag on: the Centre's chats, the Graph Helper and the prompt dock (`compact`), and the
  3D object's workspace.
- **Kept chats.**
  - Today the Centre keeps several `ChatView`s built and hidden so a switch is instant.
  - Keep the last few chats' trees mounted and not drawn, and choose how many from `--perf-chats`' switch time.
- **Commands:**
  - opening and closing: `chat.inspect`, `chat.new` (by kind), `chat.open`, `chat.close`;
  - the composer: `chat.compose` (set the text, attachments, mode, effort), `chat.send`, `chat.stop`;
  - in the transcript: `chat.answer` (a permission, a question, a plan), `chat.find`, `chat.scroll`, `chat.copy`;
  - the media viewer: `chat.viewer.open`, `chat.viewer.step`, `chat.viewer.close`.
  - `chat.send` is checked on the local fake backends the chat smoke checks already use, never on a paid one.
  - File ▸ New … Chat and View ▸ Every Step map to these.
- **Measure** against the SwiftUI chat, on the same chats:
  - `--perf-chats`' switch and scroll times;
  - `--perf-stream`'s 20 Hz reply, kept in view;
  - idle while a chat is open and between streamed chunks.
- **Ports:**
  - `--smoke-chat`, `--smoke-prompt-chat` and `--smoke-graph-helper` read the tree's anchors;
  - `--perf-*` time the tree;
  - the snapshot tool's chat shots go, their goldens being `MGChatTests`' `chat-*.png` from fixture chats (a long
    reply, every tool card state, a permission, a question, a plan, a streaming turn, the composer with suggestions).
- **Then switch over.** The flag goes on by default. After a live check with real typing, scrolling and streaming, it
  goes, along with:
  - `ChatView.swift`, `ChatShell`, `ToolCards`, `MarkdownView`, `StepViews`, `CollapsedText`, `ChatMediaViewer`;
  - `FlowCards`, `SessionCards`, `PromptChatViews`, `UIControlViews`' card;
  - the Centre's, Helper's and prompt dock's hosts.

**5.5 The coding chat's side panel**
- **`CodingSidePanel` in `MGChat`:**
  - the rail;
  - Files (the tree, a preview at a line, links);
  - Changes (branch menu, PR pill, change rows, `DiffView` per file, Create PR as a tree sheet);
  - Plans (`MarkdownText`), the live flow panel, Memory, Schedule;
  - the editor area's tabs.
- **In `NativeView`:** the terminal, the web pane (back, forward, reload and the address bar are tree controls), PDF
  and Quick Look previews, and the code editor's `NSTextView` (the first step of the editor's two).
- **Then the editor on `TextEditor`:**
  - `FileBuffer` on `TextDocument`;
  - the tree-sitter styler;
  - save, revert and undo as today;
  - `--smoke-explorer`'s editor checks run against it.
  - `CodeEditorView`, `CodeTextView` and `LineNumberRuler` go.
- **Commands:**
  - the panel: `side.inspect`, `side.show` (a tab), `side.width`;
  - files: `files.reveal`, `files.open` (at a line), `files.preview`;
  - git and plans: `changes.inspect`, `changes.diff`, `plans.inspect`;
  - the web pane: `web.open`, `web.back`, `web.forward`, `web.reload`;
  - the terminal: `terminal.inspect`, without typing into it (the agent's own tools run commands);
  - the code editor: `code.open`, `code.inspect`, `code.edit`, `code.save`.
  - Git commit, push and Create PR change the user's repositories, so they are checked only where they refuse, on a
    repository the check makes.
  - View ▸ Side Panel, Files, Changes, Plans, Browser and Terminal map to these.
- **Ports:** `--smoke-explorer`, its anchors and its hosted `DiffView` and `FileBuffer` views; `--smoke-agent`,
  `--smoke-git`, `--smoke-flow`, `--smoke-code-graph`. The snapshot tool's coding chat, git and flow panel shots go.
- Done: 5.5, first part: the side panel, its panes and the chat's sheets in the window's tree (MGChat), the code
  editor's `NSTextView` still in a native view.
  - `CodingSideColumn` (hand-built, as `ChatSurface`) beside a coding chat: the rail (counts, a dot while a page loads,
    the flow run's glyph, show/hide) and the pane shown at its own width (`SidePanelWidths`, a handle on its left
    edge); each pane is made the first time it shows and kept. Files: the tree (`LazyVStack` of `ListRow`s with git's
    marks and each row's menu; ↑↓→←↩), the filter, a handle between the tree and the open files. The editor area
    (`SideEditorArea`, also the expanded editor in place of the transcript): `DockTab`s (document style; a double click
    keeps a transient tab), Widen, Expand, the file's header (Preview/Source for Markdown, Reply while lines are
    selected, Mention, Open, Reveal, Copy Path), the conflict/deleted/read-only bars, and the file: the code editor
    (`FileBuffer.scrollView`), `MarkdownText`, `ImageViewer`, `MediaPlayer`, `PDFView`, `QLPreviewView`, the 3D model
    (SwiftUI's `Model3DView` until 5.8). Changes: the scope (`Picker`, segmented), the rows with their boxes and menus,
    the library's `DiffView` (4,000 lines at most: a 200,000-line diff shows in about 120 ms), the commit box on a
    `TextEditor`, Draft, Commit and Commit and Push (asks first), the pull request's pill or Create Pull Request…. Plans:
    the rows, the plan in `MarkdownText`, Approve / Keep Planning while it waits. The flow run: agents by phase, an
    agent's steps and output, Stop, Close Run (the clock is mirrored once a second while a run shows and runs). Browser:
    Back, Forward, Reload/Stop, the address field, the progress line, the page. Terminal: its tabs, New, Add to Chat,
    Clear, Restart.
  - Native views: one host per model object (`SideHosts`: the buffer's scroll view, the page's `WKWebView`, the
    terminal's SwiftTerm view), so a chat switched back to, even one made again, shows the same views; a closed page,
    terminal or file drops its host and its view leaves the window (MetalGraphics #211 fixed the crash a released
    host's container caused in a hit test).
  - The chat's sheets, presented by the window's tree (`ChatSheets`, `ChatSheetsBridge`): Create Pull Request (it left
    `ContentView`), Memory (`/memory`, delete asks in the sheet) and Scheduled Prompts (`/schedule`), which the MG chat
    had not shown since 5.4, for the chat in front, the Graph Helper's and the Studio agent's. Settings' memory and
    schedule lists keep SwiftUI's `MemoryPane` and `ScheduleSheet` until Settings moves.
  - `SideMirror` (+Actions) writes the chat's `CodingSideModel` part by part (the rail, each pane, the editor), each
    with its own observation and only while it shows, once per main-queue turn: a streamed token reaches the rail's
    counts (the plans' count is read again only when the transcript gains a turn or a call), not the tree or the diff.
    Fields report what is typed (`ChatAction.field`); main's own changes reach them by a revision.
  - Commands `side.inspect`, `side.show`, `side.width`, `files.reveal`, `files.open`, `files.preview`, `changes.inspect`,
    `changes.diff`, `plans.inspect`, `web.open`, `web.back`, `web.forward`, `web.reload`, `terminal.inspect`,
    `code.open`, `code.inspect`, `code.edit` (one undo step, through `FileBuffer.edit`), `code.save`; View ▸ Side
    Panel, Files, Changes, Plans, Browser and Terminal map to `side.show`. The side panel's anchors come from the
    tree's frames (`side-plan:<call>` is the Plans pane's row: `plan-row:` stays the transcript's).
  - Deleted: `SidePanel` (`CodingSidePanel`, `SidePanelRail`, `FilesPane`), `GitChangesPane` (`PRPill`,
    `CreatePRSheet`), `PlansPane`, `FlowPanel`, `WebPane`, `TerminalPane`, `FileEditorArea`, `MainWindowSwiftUI`'s
    `ChatSideColumn`, `ContentView`'s PR sheet host and its SwiftUI Memory and Schedule sheets (5.10's, for the Studio
    agent's chat too: the tree's sheets take every chat), `ToolCards`' SwiftUI `DiffView` and `PlanAnswerControls`,
    and `FlowCards` (the flow glyph and clock). What was not UI moved to `SidePanelFacts` (UI-free):
    `SidePanelWidths`, git's letters and `confirmPush` (`GitFacts`), `PreviewKind`, the Browser tab's `ChatsModel`
    calls. (`FilePreview` and `CodeEditorView` went with the second part, below.)
  - Departures: the Reply chip is a header button (a tree overlay can't sit over a native view); a transient tab is
    dimmed, not italic, and file tabs carry no file icon (`DockTab` has neither); Escape doesn't leave the expanded
    editor (Back to Chat, `files.preview {expanded: false}`).
  - Checks: `MGChatTests.CodingSidePanelTests` (the rail, each pane, the editor area, the sheets and what their controls
    ask; goldens `side-files`, `side-changes`, `side-plans`, `side-flow`, `chat-sheet-pr`, `chat-sheet-memory`,
    `chat-sheet-schedule`, light and dark, in place of the snapshot tool's shots 59 and 61); `--smoke-metalgraphics`
    drives every command on a repository it makes (commit and Create Pull Request only where they refuse; web pages
    only from local files); `--smoke-explorer` reads the panel's anchors (its SwiftUI `DiffView` check is the pane's
    200,000-line diff now); `--smoke-agent`, `--smoke-git`, `--smoke-flow`, `--smoke-code-graph`, `--smoke-chat` pass;
    coverage has no gaps; live: a tree row and the rail clicked, the editor typed into and saved, a local page, the
    terminal, `audit` clean, `perf duration:1` idle, no log errors.
- Done: 5.5, second part: the code editor on the library's `TextEditor` (MetalGraphics #215 for the tokens).
  - The design: `FileBuffer` stays main's truth (now in `CodeEditing`, UI-free, with `FileWatcher`): its text (an
    `NSMutableString`, `\n` line endings, the file's own put back on write) and a revision that moves with every
    change, so save, the three-way merge, conflict and reload, the watcher, `quoteFile`, `flushOpenFiles`, the agent's
    reads and the smoke checks still read and write it at once. The window thread's `TextDocument` follows it through
    `SideCodeSync` (MGChat, one per buffer, kept by `SideCodeBridge` as `SideHosts` keeps native views): the user's
    edits go to main as range replacements with the revision they were made on (the last one taken plus those still on
    their way); main takes a current one and acknowledges it, refuses a stale one and resets the document to its text
    (only what differs is replaced; the caret keeps its line and column). Main's own changes post an edit (`code.edit`:
    applied as a user transaction, one step the editor undoes) or a reset (a reload, a merge, Use Disk Version); a
    reset moves an epoch, so edits sent before it are dropped without another reset. Undo is the editor's; it comes
    back to main like typing. Why not the Editor app's way (its `FileBinding` keeps the text on the window thread and
    main posts work there): every one of `FileBuffer`'s main-side readers would have turned async; one owner on main
    with a follower by revisions keeps them as they were, and the library had what the follower needs
    (`TextDocumentListener`, `mapOffset`, posting to the window's `ThreadExecutor`).
  - Syntax colours: `FileBuffer` parses with tree-sitter off main 150 ms after typing pauses (at once after a load or a
    reset) and hands on the spans and what folds (`CodeFolding`: bracket pairs across lines, outside strings and
    comments) with the revision it read; the document takes them only at that revision, through the library's new
    `TextDocument.setTokens` (stored tokens, which move with edits until the next parse), and only the lines whose
    tokens changed get new ids and are reshaped. No `TextStyler`: the tokens come from outside.
  - The editor (`SideCodeView`, kept by the sync, so its history and place survive the pane being made again; one
    element in one `SideCodeHolder` at a time, the pane's or the expanded editor's): line numbers, folding from the
    parse, brackets matched in code, soft wrap for Markdown and plain text, read-only for read-only and partial files
    (typing refused), reveal at a line (selected, centred once laid out), the find bar (⌘F, ⌘G, ⇧⌘G, Esc, replace in an
    editable file), ⌘L and the menu's `Reply to Lines …` and `Copy Path and Lines …` (the header's Reply shows while
    lines are selected), the theme's editor colours, light and dark. Its selection and undo state come back to main.
  - The media viewer's file preview left SwiftUI: text and code read-only in the same editor (`viewer-code`), Markdown
    rendered (`MarkdownText`), a PDF in `PDFView`, anything else through Quick Look, from `ChatBridge`.
  - Deleted: `CodeEditorView`, `CodeTextView`, `LineNumberRuler`, `SyntaxStyler`, `FilePreview` (all of it: its
    image, video, PDF, Quick Look and Markdown cases had no user left), `ChatBridge.makePreview`. `MarkdownView`
    (ChatKit) has no view left using it; its file stays for `ChatFilesContext` and the inline-Markdown helpers.
  - Commands: `code.inspect` grew `revision` and `document` (what the window's editor holds, read on its thread:
    `inSync`, `styledLines`, `folds`, `pending`, `canUndo`), and its `selection` is the editor's; `code.edit` is
    main's edit that reaches the document as one undo step.
  - Departures: the Reply button shows while lines are selected, focused or not (the library's `TextEditor` doesn't
    report its focus); leaving the editor no longer saves by itself (autosave a second after typing, switching tabs and
    leaving the app still do); a file with mixed line endings is written with the first one it had.
  - Measured (Debug build, live, the screen locked): a 5,000-line Swift file opens in about 0.4 s (`code.open`, its
    first frame 88 ms: 270,000 characters into the document and the lines in view shaped), its 5,000 lines coloured and
    500 folds 0.76 s later; a typed character is one frame of about 3.5 ms (the first after an idle window, wake
    included: one line reshaped, the keystroke's range sent to main), main's side an `NSMutableString` replace; a
    scroll's frames 3.5 ms; at rest with the caret blinking two frames a second of 0.02 ms, with the editor unfocused
    none (`perf duration:2` idle, 0.1 % CPU).
  - Checks: `CodeEditingTests.FileBufferTests` (typing taken on its revision and saved in place, several changes, a
    reload while typing refusing the stale edit, merge then conflict and Use Disk Version, CRLF kept on disk,
    `code.edit` as an undoable change, read-only, the parse handed on, folds); `MGChatTests.CodingSideCodeTests` (typing
    and undo reaching main, read-only, main's edit undone in the editor, a reload while typing dropped by epoch, main's
    edit while typing carried by the reset, the caret's line and column across a reset that replaces only what
    differs, tokens taken at their revision only, a document made later, the menu and ⌘L, ⌘F and Esc, goldens
    `side-code-editor` light and dark); `--smoke-explorer` (the side panel's editor: line 3 revealed, the document
    coloured, Reply and the menu, typing pins a tab; buffers with editors of their own: read-only refuses typing, a
    reload keeps the caret's line, a merge, a reload raced against typing, a conflict, Save Again, `code.edit` undone,
    a wrapped Markdown file's selection) and `--smoke-metalgraphics` (`code.*`) pass; coverage has no gaps; live: a
    real click and typing into `Editor`, scrolling, the viewer's text file, `audit` clean in the side panel, no log
    errors.

**5.6 Characters**
- **In `MGStudios`:**
  - the gallery (`CharacterCard`, the group cast's picker);
  - the editor on the library's `Form`, with its look, photos and album, traits, voice (the audio player of 5.1) and
    training (its cost gate);
  - the six-step creator;
  - the memory view.
- **The four character sheets** move from `ContentView` to the window's tree.
- **Character chats'** header items and media bar come from 5.1's data.
- **Commands:**
  - `characters.inspect`, `characters.open`, `characters.new`, `characters.edit`, `characters.create`
    (the creator's steps), `characters.memory`, `characters.delete`;
  - delete is checked only on a character the check makes, and training only where its gate refuses.
- **Ports:** `--smoke-characters`; the snapshot tool's character shots (61–64) go.

**5.7 Movies**
- **In `MGStudios`:**
  - the Movies panel in the sidebar's tree;
  - the movie's stage rail and its pages, in the order of the stages: idea, story, script, shots, cast, keyframes,
    voices, sound, clips, edit;
  - the job and error bars;
  - its cost gate, on `CostGatePanel`.
- **Sound and video:**
  - `MovieSoundPlayer`'s `AVAudioPlayer` and the clip players become `MediaPlayer`s;
  - the edit page's preview of the composed `AVPlayerItem` is a `MediaPlayback` of AIStudio's;
  - the timeline is an AIStudio element class (`docs/CustomElements.md`): clips and sounds drawn in one pass, dragged
    to reorder with `.draggable`/`.dropDestination`, their ends dragged to trim, one undo step per drag.
- **Anchors:** the about 60 `movie-*` names the Studio agent aims at come from the tree's frames.
- **Commands:**
  - `movie.inspect`, `movie.new`, `movie.open`, `movie.stage`, `movie.set` (a page's fields), `movie.pick`
    (a take);
  - `movie.timeline` (move, trim), `movie.play`, `movie.export`, `movie.trash`;
  - generation goes through the gate (`gate.*`), checked where it refuses. Export writes only to a temporary folder in
    the check, and trash only touches a movie the check makes.
- **Ports:** `--smoke-movie` (idea to MP4 on the fake server) reads the tree's anchors.

**5.8 3D objects and the viewer**
- **`Viewer3D` on `RenderViewport`:**
  - `Render3D` draws to a texture on the library's device, and `RenderViewport` shows it, orbiting, panning, zooming
    and picking through `Render3D`'s camera;
  - the lighting menu and the inspect menu are tree menus;
  - the turntable, thumbnails and the save panels stay in the model.
  - The results pane's and the viewer's 3D results drop their `NativeView`.
- **In `MGStudios`:**
  - the 3D Objects panel;
  - the object's workspace (the chat of 5.4, the viewer, the object's panel);
  - the viewer's tools, compare, pins, the adjust and quads forms;
  - the retopology bar;
  - the views section;
  - the Make button's popover;
  - the transcript's 3D model card;
  - the object's cost gate.
- **Commands:**
  - `object3d.inspect`, `object3d.new`, `object3d.open`, `object3d.version`, `object3d.pin`, `object3d.compare`,
    `object3d.retopo`;
  - the viewer: `viewer3d.orbit`, `viewer3d.frame`, `viewer3d.lighting`, `viewer3d.capture`, the last into a temporary
    file.
  - Make 3D goes through the gate.
- **Measure:** orbiting a heavy model in the viewport against today's `Render3DView`, and idle when still.
- **Ports:** `--smoke-object3d` (it hosts `Model3DView` offscreen and reads the live camera), `--smoke-object3d-agent`,
  `--smoke-object3d-reach`. `Model3DLive`, `Model3DView` and `Model3DOffscreen`'s SwiftUI go.

**5.9 The Prompt Builder**
- **`PromptBuilderPanel` in `MGStudios`:**
  - the choice chips (the wrapping layout of 5.2);
  - the character picker;
  - the preview panel;
  - Engine Chat… (opens the prompt dock);
  - Use in Node (one `mutate` undo step).
- **Where it shows:**
  - the Prompt Builder window's content, a MetalGraphics host in its SwiftUI `Window` scene, as the Models window is;
  - the main window's sheet, presented by the tree.
  - The draft stays in `AppDefaults` (today `@AppStorage`).
- **`PromptEngineRunView` and `PromptEngineTryCard`** become components the prompt chat's bar (5.4) and the Studio
  agent's prompt card (5.10) reuse.
- **Commands:** `promptBuilder.open`, `promptBuilder.inspect`, `promptBuilder.choose`, `promptBuilder.use`,
  `promptBuilder.engineChat`. Generate ▸ Prompt Builder… and Window ▸ Prompt Builder map to them.
- **Ports:**
  - `--smoke-prompt-engine(-fake)`, `--smoke-prompt-engine-node`, `--smoke-prompt-draft`, `--smoke-engine-judge`;
  - the snapshot tool's Prompt Builder and engine shots (70–79) go.

**5.10 The Studio agent**
- **The panel:**
  - `StudioPanelWindow` keeps its floating `NSPanel` with a MetalGraphics host inside;
  - the header with its pace menu, New, Fold and Close; the empty state, gate bar and step rows;
  - the plan card with its tasks, the prompt card (5.9's component), the folded pill;
  - the chat's transcript, composer, permission card and attachments from `MGChat`.
- **The overlay:**
  - `StudioOverlayWindow` stays a borderless, click-through panel over the display, with a MetalGraphics host;
  - actors' orbs, rings, captions and echoes are drawn by the tree. It animates only while an actor moves or speaks,
    and its window idles otherwise, where today's `TimelineView` runs at 30 fps.
  - Departure, as in 4.7: the orb's SwiftUI shader (`StudioOrb.metal`) becomes the library's glass and an animated
    ring, unless the design canvas asks for the shader, which would need a library custom-shader element.
- **`StudioController`** keeps placing the pointer by `ScreenAnchors`, now all from tree frames.
- **Commands:**
  - `studio.inspect`, `studio.open`, `studio.close`, `studio.fold`, `studio.pace`, `studio.new`;
  - `studio.plan` (approve, reject), `studio.next`, `studio.resume`;
  - they are checked on the fake GPU server, as `--smoke-studio-agent` is. Window ▸ Studio Agent maps to `studio.open`.
- **Ports:** `--smoke-studio-agent` (the panel, the tools and the overlay's rings by anchors). `StudioPanel`'s,
  `StudioOverlay`'s, `StudioPlanCard`'s and `StudioPromptCard`'s SwiftUI go, and `StudioUI`'s `StudioOrb` and
  `StudioTrail`.

**5.11 What is left**
- **Settings ▸ Coding Agent** (`AgentSettingsSection`, MCP, hooks, `ToolUseSheet`, the studio memory pane) on
  `Form`, a MetalGraphics host in the Settings window's tab, as General is. Commands: `settings.agent.inspect`,
  `settings.agent.set`. MCP servers and hooks are checked only where they refuse, because they run commands.
- **The UI-control pill and the widget's Expand window:** MetalGraphics hosts in their `NSPanel`/`NSWindow`.
- **What goes:**
  - `MainWindowSwiftUI`, `HelperPanel`, `PromptDockPanel`, `PromptBuilderSheet`, the `ServersPanel` SwiftUI
    wrapper;
  - `ContentView`'s `.mgSheet`s and `.mgPresentationHost`;
  - the SwiftUI parts of `StudioUI`: `ZoomableImage` and its `ScrollProbeView`, `AudioResultView`,
    `ChatAudioPlayer`, `CostGateSheet`.
- **The snapshot tool goes.** Every surface it drew has goldens in `MGSurfacesTests`, `MGChatTests` or
  `MGStudiosTests`.
- **Docs:** `docs/Automation.md`'s and the app-control skill's "SwiftUI parts" sections go; the coverage check ignores
  none of the menu items listed above.

**Done when:**
- the main window's tree hosts no `NSHostingView`;
- `ChatKit`, `CharacterChats`, `Characters`, `MovieStudio`, `Objects3D`, `Object3DChats`, `Viewer3D`, `PromptStudio`,
  `StudioAgent` and `StudioUI` have no file importing SwiftUI (their models stay);
- `MGDesign` is imported only by the app's SwiftUI shell (`AppCommands`, the scenes), which phase 6 replaces;
- the coverage check ignores no menu item, and every surface's commands have a smoke check;
- `--perf-chats` and `--perf-stream` are no slower than the SwiftUI chat's last numbers, recorded in 5.4;
- the window and its panels go idle at rest.

**Status (2026-12-20):**
- Done: 5.1, the groundwork.
  - `AlertPresenting` and `AlertAction` (`AIStudioLibrary`, no UI). MGDesign's `MGAlertAction` is now a typealias of
    `AlertAction`, and `MGPresenter` adopts the protocol.
  - `ChatsHost.alerts` and `CharactersHost.alerts` replace their `presenter`. `ChatsModel`, `ChatsModel+Flows`,
    `Sessions` and `CharactersModel` no longer import MGDesign.
  - The window's SwiftUI presenter still draws the alerts: a native view would draw over an alert in the tree until
    the native views are gone.
  - The fake GPU server runs again. uv resolved the `models`, `music` and `speech` extras together, and they pin
    different `transformers`, so `pyproject.toml` declares them as conflicts. `scripts/fake-gpu-server.sh` starts the
    server; the Studio agent's check needs `AISTUDIO_LLM_SIZING=cloud`.
  - Baseline on main against it, each run with a preferences suite and a library of its own:
    - every phase 5 smoke check passes (chat, prompt chat, Graph Helper, sessions, flow, git, agent, code graph,
      movie, characters, the 3D object's agent and reach, the prompt engine, explorer, welcome, Studio agent);
    - except `--smoke-object3d`, which already fails on main: "the workspace viewer is a single Render3DView (0
      live)", and F framing the model. 5.8 replaces what it checks.
  - Moved to their first users, so no adapter is written twice: the new modules (`MGChat` with 5.3, `MGStudios` with
    5.6), the `AnyView` seams (5.4 and 5.10), and the shared pieces.
  - Checks: the app builds; `AIStudioLibraryTests` pass; `--smoke-sessions`, `--smoke-flow`, `--smoke-git`,
    `--smoke-characters`, `--smoke-metalgraphics` and `--smoke-chrome` pass.
- Done: 5.3's Sessions panel, the first piece of the new `MGChat` module (with `MGChatTests`).
  - `SessionsPanel`:
    - New session and its More menu (recent projects, Choose a Folder…, New Chat, New Character Chat…, New Prompt
      Chat);
    - the search: titles at once, transcripts after a pause, off main;
    - the groups, folding, kept between launches;
    - each session's row: status, title, snippet, to-dos, branch, age; Pin and Archive on hover; a double click
      renames; its menu; the rename sheet.
  - `SessionsBridge` keeps the rows from the chats. The list's logic moved to `ChatsModel+SessionList` (no UI), and
    the SwiftUI `SessionsPanel` is gone.
  - `MainWindowStore.setPanel` lets the app put a panel from a module above `MGSurfaces` in the sidebar, so the
    Sessions panel is in the window's tree, one `NativeView` fewer.
  - The Studio agent's anchors (`new-session`, `session-group:`, `session-row:`) come from the tree's frames.
  - Commands `sessions.*` (coverage: 214 commands, no gaps).
  - Checks:
    - `SessionsPanelTests` (6, goldens light and dark);
    - `--smoke-metalgraphics` creates a chat and renames, pins, archives, searches, folds, forks, stops and asks to
      delete it, then deletes it;
    - `--smoke-sessions`, `--smoke-explorer` (its sidebar anchors), `--smoke-chrome` pass;
    - checked live: the panel in the tree, audit clean, idle, no log errors.
- Done: 5.3's language models: the Servers panel is wholly in the window's tree, and its two sheets are the tree's.
  - `ServersTabsPanel` (MGChat, registered with `MainWindowStore.setPanel`): the library's segmented `Picker` over
    MGSurfaces' `ServersPanel` and `LanguageModelsPanel`; the tab is `ServersModel.tab`. `.servers` is no longer a
    SwiftUI panel: one `NativeView` fewer, and `ServersListHost`'s nested host is gone.
  - `LanguageModelsPanel`: Add a model, each server's error, installs in progress, the models (facts, the engine chip
    as `EngineChip` draws it, a failed action with ×, the menu: New Chat, Start / Shut Down GPU / Cancel the Start,
    GPUs and Context…, Make Mac Copy…, Remove…) and the Mac copies (Retry, Dismiss, ×).
  - `LLMAddPanel` and `LLMSettingsPanel`, presented by the window's tree through `MainWindowStore.setSheet` (a sheet
    slot for modules above MGSurfaces). `ContentView`'s `llm-add` and `llm-settings` `.mgSheet`s are gone, and
    `ChatsModel.llmAddRequest` (the chat header's Add a Model from a Link…) now opens the tree's sheet.
  - `LanguageModelsBridge` mirrors `LLMCatalog` and runs the sheets' work (inspect, install, plan, update, warm,
    stop, remove, Mac copies; the file panel on main). `EngineChip`'s words moved to `EngineText` (ChatKit, no UI),
    which both draw. `LLMModelsSection.swift` and the SwiftUI `ServersRailPanel` are deleted; the snapshot tool's shots
    58 and 60 (both settings sheets) go, their goldens being `MGChatTests`'.
  - The anchors `servers-tabs`, `llm-action-error` and `mac-copy-row` come from the tree's frames.
  - Commands `llm.*` (`inspect`, `add`, `lookUp`, `install`, `settings`, `close`, `chat`, `start`, `stop`,
    `macCopy`, `remove`, `dismissError`); `servers.show` switches the tree's tab.
  - Checks:
    - `LanguageModelsPanelTests` (9, goldens light and dark of the tab and both sheets); `MGSurfacesTests` pass;
    - `--smoke-metalgraphics` opens the panel in the tree and, on a GPU server where nothing listens, its error, the
      Add sheet and a failed Look Up, and every refusal; `--smoke-chat` on the fake GPU server lists the fake model,
      looks a link up (installs nothing), loads, re-plans and saves its settings, chats with it, asks before Remove,
      refuses Start and Mac copy where they can't, and shuts it down; `--smoke-chrome`, `--smoke-local-llm`,
      `--smoke-explorer` pass; coverage 226 commands, no gaps;
    - checked live: the tab and both sheets driven by label, audit clean, idle, no log errors.

- Done: 5.8's engine part, no UI moved yet.
  - `Render3DFrameDriver` (`Render3D`) holds what `Render3DView` did: the scene, the camera and its animation, the
    settings, the targets, accumulation, the denoiser and interpolation, and `framePlan`. `Render3DView` hosts it on
    main into its drawables, behaviour unchanged.
  - `renderFrame(width:height:)` draws into textures of the driver's own, one per frame slot (3), handed over as
    `bgra8Unorm` views (the compositor works in sRGB bytes) with the driver's `MTLSharedEvent` and the frame's number.
    It never waits for a frame on the GPU: a slot still in use skips the refresh. An interpolated frame shows its
    in-between first and its traced frame on the next call.
  - `Render3DViewportHost` (new target `Render3DViewport`, MetalGraphicsLib and no SwiftUI) gives `RenderViewport` its
    draw closure and maps orbit, pan, zoom, click picking and F to the driver's camera. The driver lives on the window
    thread; the app's scene, settings and camera moves go through a small locked mailbox and a post to the window's
    executor; camera, accumulation and clicks come back to main through callbacks. It asks for frames only while the
    driver wants one, and waits out the 150 ms of stillness with one timer, so the window goes idle.
  - The devices are one: `RenderDevice.shared` and `GPUDevice.main` are both `MTLCreateSystemDefaultDevice()`.
  - Measured (cube, 512×512): encode and submit 0.03 ms on the CPU either way; 0.25 ms a frame with the GPU through
    `renderFrame`, 0.24 ms through the view's path. A still model with 6 samples hands the viewport 7 frames and then
    idles.
  - Checks: `FrameDriverTests` (6), `Render3DViewportHostTests` (6, `HeadlessApp`), all of `Render3DTests`;
    `--smoke-object3d`, `--smoke-object3d-agent`, `--smoke-object3d-reach` and `--smoke-metalgraphics` pass.
  - Left for the UI step: the retopology edit gestures (`onEditPress`/`Drag`/`Release`) on the viewport's
    manipulation callbacks, markers' and lines' upload without a GPU wait, and moving `Model3DLive`'s users.
- Done: 5.8, first part: the 3D viewers on `RenderViewport` (MGSurfaces' `Model3DPane`), the 3D object's workspace still
  SwiftUI.
  - `Viewer3DStore` (MGSurfaces) holds a model per viewer (`result`, `viewer`, `chat-viewer`, `file`, `object`,
    `object-compare`) and asks the app for each viewer's viewport; `Model3DViewportSlot` shows it, a spinner while the
    GLB loads, or why there is nothing (no GLB, no Metal 4, can't read it); `Model3DPane` puts the bar under it: the
    four views (a segmented control), Inspect, the status, Lighting, Render, Export (GLB, USDZ, Open USDZ, Show in
    Finder). The Lighting and Inspect menus are tree menus of `Model3DMenuLine`s (Viewer3D, no UI).
  - `Viewer3DBridge` (AIStudioApp) makes one `Render3DViewportHost` per viewer the first time it shows a model, loads
    the GLB off main (`Model3DLiveCache`), hands the host the model, the settings for the view and lighting, markers
    and lines, and turns its clicks into picks and its edit gestures into `Model3DEditHooks`. Render's stills and
    turntables and Export's save panels stay in the app (`Model3DStill`, `Model3DTurntable`).
  - The results pane's and the full-window viewer's 3D results are the tree's: their `NativeView`s and
    `MainResult3D`/`MainViewer3D` are gone; so are the chat viewer's 3D preview (`FilePreview` in a native view: the
    tree's `chat-viewer` now) and `MediaCanvas`. A coding chat's Files pane shows a 3D file in a MetalGraphics host
    of its own (`ChatSurfaceHosting.make3D`, scene `model3d-file`) until 5.5 moves the pane.
  - The transcript's 3D model card shows the model's poster (`<file>.poster.png` beside it, rendered once off main).
  - `Render3DViewportHost` takes the retopology's gestures: with `editing` on, a press, its drags and its release go
    to main (`onEdit`, points y up as `Render3DView`'s); main decides whether the press is an edit, and one it refuses
    orbits (`orbit(by:)`) or, if it never moved, is a click. Shift-, Option- and Command-clicks come through the
    viewport's selection callback (box selection is on while editing); Option-drag orbits.
  - `Model3DViewHandle` reads a `Model3DViewSource` (a viewer slot, or the SwiftUI `Render3DView` until the workspace
    moves): the camera, the size, the model's bounds and picking, rays and the view-projection from Render3D's
    statics. Viewer3D's non-UI parts moved out of its SwiftUI files (`Model3DScene`, `Model3DExport`).
  - Found and fixed in the library (MetalGraphics #212): `MediaPlayer.setURL` swapped its content without unmounting
    the old file's view, so the results pane going from a sound to a 3D model crashed on the next frames
    (`MediaAudioView.frameDidUpdate`, `NativeClipView.hitTest`).
  - Commands `viewer3d.*` (`inspect`, `orbit`, `frame`, `lighting`, `capture` into a temporary PNG).
  - Checks: `Model3DPaneTests` (3, goldens light and dark; the viewport is a flat placeholder in goldens, no GPU
    picture), `Render3DViewportHostTests` (+1: the edit gestures), `MGSurfacesTests`, `MGChatTests`;
    `--smoke-metalgraphics` shows a GLB in the results pane, the viewer and the chat's viewer, drives `viewer3d.*`,
    and waits for a still model to refine and stop drawing (64 samples; about 25 s with the window covered, its frames
    throttled); `--smoke-object3d`, `--smoke-object3d-agent`, `--smoke-object3d-reach`, `--smoke-chat` pass;
    coverage 285 commands, no gaps; live: a GLB in the results pane, audit clean, no log errors.
- Done: 5.8, second part: 3D Objects in `MGStudios`; `Objects3D`, `Object3DChats` and `Viewer3D` import no SwiftUI.
  - The 3D Objects panel is in the sidebar's tree (`setPanel("objects")`; Move to Trash asks with the tree's alert), and
    the object in front is drawn in the window's centre by the tree (`setCentre("object3d")`). `MainWindow`'s centre has
    an arm per id (`movie`, `object3d`), so going straight from a movie to an object builds the other workspace. With
    that the main window's tree hosts no `NSHostingView`: the centre's and the sidebar's `NativeView`s,
    `MainWindowStore.setHosts`, `MainCentre`, `MainSidebarPanel` and `swiftUIPanel` are gone.
  - `Object3DWorkspace`: the agent's column composes MGChat's `ChatSurface` directly (a row keyed by the chat's id;
    `ChatBridge.attach` mirrors it, its anchors read from the window's tree), the header (hide the agent, rename,
    Ask over), `Object3DViewerPane` (the views, Inspect and Lighting as tree menus of the "object" viewer's entries;
    Adjust… and Quads… with their popovers, Pivot, Pin, Loops, Detail, Retopo, Compare, Export; the viewports `object`
    and `object-compare` with the version's chip, the guide loops' and detail stamps' bars, `Object3DRetopoBar`; the
    caption; without a version, the empty state with Make 3D…), the job and error bars, `Object3DSidePanel` (the brief,
    references, concepts with Make 3D… and Redo Texture… popovers, the views with Multi-view and Make Views…, the
    versions' posters, properties, pins with their notes, Resolved and delete, Ask the Agent to Fix These), and the cost
    sheet: `CostGatePanel` on a `SheetsStore` of its own (`gate.*` act on it while it is up).
  - `Objects3DBridge` (+Actions) mirrors the document and syncs its fields both ways; it hands the viewports the shown
    version's GLB (the sculpt under a retopology cage), the view and lighting (the object's own), the markers (pins,
    guides while drawing, the draft, detail stamps, the cage's) and lines, the click handler of the mode (a guide point,
    a stamp, a pin), and the retopology's `Model3DEditHooks` (the host's edit gestures, part 1). The viewports stop
    drawing while a full-window viewer covers the workspace. Pictures and GLBs dropped on the window while an object is
    in front become concepts and versions. The file panels stay in the model's side (`Object3DFiles`).
  - Deleted: `Object3DView`, `Object3DViewer` (the scene host, Adjust and Quads forms), `Object3DPanel` (tiles, Make
    button and form), `Object3DViewsSection`, `Objects3DPanel`, `Object3DRetopoBar`, Viewer3D's `Model3DLive` and
    `Model3DView` (`Model3DLiveView`, the lighting and inspect menus, `Model3DView`); `Model3DThumb` moved to ChatKit's
    `ChatModel3DCard`, the SwiftUI card ChatKit still has. `ChatSurfaceHosting.make` and `ChatSurfaceHostView` went.
  - Departures: the retopology bar's keys (M, Delete, ⌘Z, ⇧⌘Z, Return, Escape) are its buttons only (a retained tree
    takes no `.keyboardShortcut`); a pin's note isn't focused when the pin is placed; pictures dropped on the
    References section land as concepts (one drop for the window); Shift-drag in the Select tool doesn't move the
    selection (the viewport pans or marks a box with Shift).
  - Commands `object3d.*` (`inspect`, `new` with `model` for Open as 3D Object, `open`, `trash`, `version`, `compare`,
    `pin`, `retopo`, `press`, `set`); File ▸ New 3D Object maps to `object3d.new`. Make 3D, Redo Texture, Make Views,
    Apply and Pivot go through the cost sheet and are checked where they refuse (no GPU server).
  - Measured (`Render3DViewportHostTests.orbitingAHeavyModelTiming`, Debug, a UV sphere of 262,144 triangles at 1600 ×
    1000 pixels, 120 drag moves): raster, a viewport frame (input, the draw closure's encode, the compositor) 1.73 ms
    mean, 3.02 ms p95, 25% of a core; the same driver's frame with the GPU 0.93 ms through the view's path and 0.80 ms
    through `renderFrame` (CPU 0.16 and 0.17 ms). Ray traced while moving (denoised): 3.69 ms mean, 3.92 ms p95, 37% of a
    core; `renderFrame` 3.51 ms with the GPU (CPU 1.29 ms). Still, the window goes idle: in the live app, once a still
    model has refined to 64 samples `perf` reports idle, 0.1% CPU.
  - Checks: `Objects3DTests` (10, goldens light and dark of the panel, the workspace, its empty state, the retopology
    bar and the Adjust and Quads forms; the viewport a flat placeholder), `MGStudiosTests`, `MGSurfacesTests`,
    `MGChatTests`, `Render3DViewportTests`; `--smoke-metalgraphics` (a new object from the menu, a movie and back, a GLB
    as v1 in the viewport, pins, Adjust's summary, a Remesh on this Mac, Compare, the bars, retopology started empty and
    closed, Make 3D and Make Views refused without a server, the brief and the name, Close, Move to Trash),
    `--smoke-object3d` (on the viewports now: the live camera, markers, picking, the lighting, 64 samples, Compare),
    `--smoke-object3d-agent`, `--smoke-object3d-reach`, `--smoke-chat`, `--smoke-movie` pass; `--smoke-chrome` fails
    only its right-click and F checks (the screen locked, as on main); coverage 306 commands, no gaps; live: Pin,
    Retopo and Start Empty clicked by label, audit clean but the chat column's composer prompt cut at 340 points, idle
    once refined, no log errors.
  - Left: markers' and lines' upload without a GPU wait (a retopology drag still re-uploads them each move).
- Done: 5.6, Characters, the first piece of the new `MGStudios` module (with `MGStudiosTests`).
  - In the window's tree, as MetalGraphics sheets: the gallery (cards, the group cast's pick cards), the editor on the
    library's `Form` (persona, look, photos and LoRAs, the character LoRA with its cost sheet, voice samples played
    with `MediaPlayer`, chat settings), the six-step creator and the memory sheet. The editor, creator and memory sheet
    show over the gallery as sheets on its sheet, else over the window. `CharacterAvatar` is an MGStudios component.
  - `MainWindowStore.addSheetHost` puts a module's own sheet host in the window's tree (not `setSheet`'s one slot:
    the character sheets stack, a sheet on the gallery's sheet); `ContentView`'s four character `.mgSheet`s are gone.
  - `CharactersBridge` keeps the edited copy on main, mirrors it into the sheets, reads back what their fields write
    and does what they ask through `CharactersModel`'s own calls. Alerts model code asks while a character sheet is up
    are drawn in that sheet (the window under a sheet takes no input): `CharactersModel.alertsOverride`.
  - The training cost sheet is the library's `CostGatePanel` on a `SheetsStore` of its own, over the editor;
    `SheetsBridge.fill`/`readLines` fill both.
  - Trait chips are laid out in rows by width in the bridge until the library's wrapping layout lands (5.2; a TODO on
    `TraitEntryItem.chipRows`).
  - Deleted: the SwiftUI gallery, editor, creator, memory view, look, voice and training views. Kept for 5.4 and 5.9:
    `CharacterAvatar` and `CharacterDisplay` (ChatKit's SwiftUI chat and `CharacterHeader`), and `TraitGroupView` /
    `TraitChips` (the Prompt Builder's character look); `CharacterChats`' header items and media bar stay SwiftUI.
  - The Studio agent's anchors `training-make` and `training-train` come from the sheet's frames.
  - Commands `characters.*`; File ▸ New Character Chat… maps to `characters.gallery`.
  - The snapshot tool's character sheet shots (61, 61b, 62–64) go; `MGStudiosTests`' goldens replace them (61c, the
    group chat, stays with the chat).
  - Checks:
    - `CharacterSheetsTests` (17, goldens light and dark of the gallery, the editor, the creator and the memory sheet);
    - `--smoke-metalgraphics` creates a character in the creator (a name, a chip, an imported portrait), edits and
      saves it, opens and cancels its training cost sheet, teaches its memory a fact, picks a group cast, opens a
      chat, and deletes it through the sheet's alert; portraits and voices only where they refuse;
    - `--smoke-characters`, `--smoke-chat`, `--smoke-chrome` pass;
    - checked live: the nested sheets, real clicks, the alert in the editor, idle, no log errors.
- Done: 5.9, the Prompt Builder, in `MGStudios`.
  - `PromptBuilderPanel`: Model and subject (Start from and Write for menus, the person's gender, age and subject,
    MiniMax's face reference), the LoRAs, the look (the character sheets' trait lists, `TraitLists`, shared with
    `CharactersBridge`), the place chips, the catalog's chip groups, Extras, then the written prompt and negative
    (read-only `TextEditor`s), Copy, Use in Node or Refine in Chat, and the preview (aspect, seed, Keep seed, Fast,
    Fine-tune, Preview/Stop, the picture with its menu, Compare, Use These Choices, the strip).
  - Where it shows: the Prompt Builder window's content is one MetalGraphics host in its SwiftUI `Window` scene, as the
    Models window's is (`PromptBuilderWindow`, scene `prompt-builder`); the node's sheet is presented by the main
    window's tree (`addSheetHost("promptBuilder")`), with Engine Chat… (the prompt dock) and Cancel. ContentView's
    `prompt-builder` `.mgSheet` is gone.
  - `PromptBuilderBridge` (one for the window, one for the sheet) keeps a `PromptBuilderDraft` each, saved in
    `AppDefaults` on every change as the `@AppStorage` was; Use in Node is one `mutate` undo step.
  - The chips are laid out in rows by width for the left column's width (in 40-point steps) until the library's
    wrapping layout lands (5.2; the TODO on `ChipRows`).
  - `PromptEngineRunView` and `PromptEngineTryCard` are MGStudios components (with `PromptEngineStore`), for the
    prompt chat's bar (5.4) and the Studio agent's prompt card (5.10), which fill them from a `PromptEngineRecord`.
    Their SwiftUI versions stay in `PromptStudio` while `PromptChatViews` (ChatKit) and `StudioPromptCard`
    (StudioAgent) use them, and so do the snapshot tool's engine shots (78–79).
  - Deleted: `PromptBuilderView`, `ChoiceChips`, `PromptBuilderCharacterPicker`, `PromptPreviewPanel`,
    `PromptBuilderSheet`/`PromptBuilderWindow`'s SwiftUI, and `CharacterTraitViews` (nothing else used it). The
    snapshot tool's Prompt Builder shots (70–76) go; `PromptBuilderTests`' goldens replace them.
  - Departure: no ⌘R on Preview (a retained sheet takes no `.keyboardShortcut`).
  - Anchors from the tree: `prompt-builder-engine-chat`, `prompt-builder-refine`, `prompt-builder-add-lora`,
    `prompt-preview-fast`.
  - Commands `promptBuilder.*`; Generate ▸ Prompt Builder… and Window ▸ Prompt Builder map to `promptBuilder.open`.
  - Checks: `PromptBuilderTests` (14, goldens light and dark of the window, the sheet and a run's card running and
    finished); `--smoke-metalgraphics` drives the sheet (fields, chips, look, Copy, Use in Node and its undo, Engine
    Chat…, Cancel) and the window (Write for, Clear All, a preview without a server, Refine in Chat, close);
    `--smoke-prompt-engine-fake`, `--smoke-prompt-chat`, `--smoke-characters` pass; checked live: the window and the
    sheet, real clicks on chips, the look and Copy, audit clean, no log errors.
- Done: 5.7, Movies, in `MGStudios`.
  - The Movies panel is in the sidebar's tree (`setPanel("movies")`; Move to Trash asks with the tree's alert), and the
    movie in front is drawn in the window's centre by the tree: `MainWindowStore.setCentre` and `MainWindowModel.centre`
    put a module's surface there (the centre's `NativeView` now holds only a 3D object or a chat).
  - `MovieWorkspace`: the stage rail (a dot per sequence), the job, error and sequence bars, the movie's cost sheet
    (`CostGatePanel` on a `SheetsStore` of its own; `gate.*` act on it while it is up), and the ten pages, each a title
    and its buttons over `MoviePageScroll` (a scroll view in a reader that brings a card to the Studio agent's pointer).
    Cards in grids lay out by the page's width in the bridge (`gridRows`).
  - Takes: pictures in `MovieTakeStrip`; sounds on the library's `MediaPlayer` (one at a time, none mounted under the
    viewer), which replaces `MovieSoundPlayer`; clips on `MediaPlayer` (AVKit) once played. The Edit page's preview is
    AIStudio's `MediaPlayback` (`MovieEditPlayback`) on the composed `AVPlayerItem`, in an `AVPlayerView`
    `NativeView` with the subtitle over it; a main-thread clock runs only while it plays.
  - The timeline is an element class of AIStudio's (`MovieTimelineView`, docs/CustomElements.md): the ruler, the clips
    and the sounds drawn in one pass, culled to what shows; a drag moves a clip and an edge trims it, drawn at an
    offset while dragged and one model call on release (movies have no undo: one `moveShot`, one trim write).
  - `MoviesBridge` (+Writing, +Art, +Sound, +Video) mirrors the page in front and syncs its fields both ways: what the
    user typed goes into the movie, what a model wrote into the field. The SwiftUI pages' `.onChange` rules (an edit
    takes back an approval, the shot list fits durations to the lines, the Sound page's cues) run when what the page
    shows changes.
  - Commands `movie.*`; File ▸ New Movie maps to `movie.new`. The Studio agent's `movie-*` anchors come from the tree's
    frames, and its scroll requests scroll the page to a card.
  - Deleted: `MovieView`, `MoviePages`, `MovieStoryPage`, `MovieArtPages`, `MovieSoundPages`, `MovieVideoPages`,
    `MoviesPanel` and `MovieSoundPlayer`; `MovieStudio` imports no UI module any more. `MovieFormat` moved to
    `MovieCore`. `StudioUI`'s `CostGateSheet` stays for the prompt chat until 5.4.
  - Checks: `MGStudiosTests` (the panel and workspace, the writing, picture and sound pages, the timeline; goldens light
    and dark), `--smoke-metalgraphics` (a movie made, its fields, every page and its anchors, a scroll request, the
    refusals, Move to Trash), `--smoke-movie` (reads the workspace's anchors) and `--smoke-welcome` pass, coverage has
    no gaps; live: every page with clips, a clip dragged on the timeline with real input, the preview playing, idle when
    paused. `--smoke-studio-agent` (shot 4's card in view, `app_click` on the Assets tab) and `--smoke-chrome` (the
    canvas's right clicks and F) fail the same checks on main before this change, with the window in the background.
- 5.4, first part: the chat on MetalGraphics, behind the flag (`AppDefaults` `metalGraphicsChat`, Settings ▸ General ▸
  Chat, `settings.set`; off by default).
  - `ChatSurface` (MGChat, hand-built: header, banners, the app's bar and card slots, the transcript or the empty
    state or a coding chat's expanded editor, the composer, a coding chat's side panel) on `ChatSurfaceStore` and
    `ChatSurfaceChat` (a `ChatSurfaceModel` of plain values and one `ChatRowItem` per row). `ChatBridge` (places,
    actions, anchors, the viewer) and one `ChatMirror` per chat on a surface (AIStudioApp) keep them; the UI-free
    words and menus moved to ChatKit's `ChatSurfaceFacts` (`MGMenuItem`s turned into named actions) and CharacterChats'
    `CharacterChatEntries` (the `featureHeaderEntries`/`featureBarEntries` seams, as data).
  - The rows: a message is several rows (yours, a reply's text, each tool call, a look group, a reply's foot), plus
    the agent's status line and the follow-ups; each is updated in place when only its text changes (a token reaches
    only its reply's `MarkdownText`), else made again. The mirror runs once per main-queue turn and writes only the rows
    whose data changed. Mapping: header items and menus; `ChatMessage` (hover actions, typing dots); `ThinkingBlock`;
    `ToolCallCard` with each tool's diff (`DiffView`), command tail, subagent steps, pictures, recordings and 3D files
    (thumbnails into the viewer), Show File / Show Page / memory Undo, the auto-mode verdict; the permission under its
    step (Allow, Always Allow…, Deny: not `ApprovalCard`, whose middle answer is "Allow for This Turn", which AIStudio
    hasn't); `ChoiceCard` per question with Skip; the plan in a card (Markdown, Approve in a mode, Keep Planning with a
    note: a plan is prose, so `PlanChecklist` draws the to-dos instead, in `todo_write` rows, the status line and over
    the composer); `ReplyError` card, Adopt Plan, versions, run stats; the composer is the library's `ChatComposer` on a
    `TextEditor` (↩, ⇧↩, ↑, ⇧⇥, Esc), `MentionPopup` for "/" and "@", attachments, dictation, mode, effort, the context
    ring (a `VectorCanvas` ring and its popover), the cold hint, the quote, the queued message, the MCP bar, the rewind
    card and a character's media bar. The media viewer is a window-wide overlay (`ImageViewer`, `MediaPlayer`).
  - Where it shows with the flag on: the Centre (`chat-centre`: `ChatSlotView` keeps the three chats `keptChats` keeps,
    hidden and frozen behind the front one: a hidden element is still laid out, so a kept chat's `ChatKeepAlive` skips
    layout passes), the Graph Helper and the prompt dock (`chat-helper`, compact, with their title rows), the viewer
    (`chat-viewer`). The SwiftUI `MainCentre`/`MainHelper` and `ChatMediaViewer` stand back.
  - Commands `chat.*` (inspect, new, open, close, compose, send, stop, answer, steps, find, scroll, copy, viewer.open,
    viewer.step, viewer.close) and the library's `transcript.*`. File ▸ New Chat, New Coding Chat…, New Prompt Chat map
    to `chat.new`, View ▸ Show Every Step to `chat.steps`.
  - Anchors from the tree's frames (`ChatAnchor`, by chat, read while the chat is in front): `tool-step:`,
    `command-tail:`, `task-steps:`, `look-group:`, `plan-row:`, `run-buttons(-old)`, `run-stats`, `reply-error`,
    `try-again`, `error-details`, `adopt-plan`, `status-line`, `status-activity`, `status-todos`, `message-more:`,
    `message-open:`, `attachment:`, `code-run:`, `permission-mode`, `context-meter`, `cold-hint`, `composer-suggestions`,
    `queued-bar`, `mcp-trust-bar`, `character-media-bar`, `header-project`, `prompt-chat-character`,
    `prompt-chat-model`, `prompt-chat-speed`, `prompt-chat-ask`. A coding chat's side panel anchors stay SwiftUI's.
  - Left for the next part: widgets (`show_widget`), the prompt chat's run bar and cost gate card, the macOS access
    card, the session proposal and flow run cards (they show as plain steps), and the 3D workspace's and the Studio
    panel's chats.
  - Measured, Release, the same chats (30 question/answer pairs of Markdown, 143 KB each), the screen locked (a covered
    window's frames are throttled, so the tree is timed on its thread: the surfaces built, then the frame from its start
    to its end; SwiftUI's numbers are main-thread layout and display):

    | | SwiftUI (Debug, main) | SwiftUI (Release) | MetalGraphics (Release) |
    |---|---|---|---|
    | switch between two kept chats | 66 ms | 77 ms | 13 ms |
    | open a chat not used lately | 126 ms | 134 ms | 74 ms |
    | switch between empty chats | 3 ms (a no-op: the run's chats had dropped out) | 32 ms | 49 ms |
    | scroll, 120 pt steps: median / p95 | 8 / 15 ms | 8 / 15 ms | 3 / 92 ms |
    | whole scroll | 2.5 s | 2.5 s | 3.9 s |
    | 20 Hz stream: updates with the end in view | 80/80 | 80/80 | 80/80 |
    | after scrolling up: the view moved | 0 pt | 0 pt | 0 pt |

    A scroll step that brings a new reply in builds its whole Markdown (a 22-line highlighted code block, a table):
    one step in seven costs about 90 ms, where SwiftUI split a reply into rows. Cutting replies into rows at their
    headings, code blocks and tables brought "open a chat not used lately" to 50 ms but made every step dear (49 ms
    median): any `replaceChildren` lays the window out again (the library's layout epoch), and smaller rows come in
    more often. So the scroll is the one number the tree is slower at; it does not block main (SwiftUI's steps do).
- 5.4, second part: the rest of the table, still behind the flag.
  - A prompt chat's run bar: MGStudios' `PromptChatBar` (folded: the tries, the status, the drafts' spend; open: the
    `PromptEngineRunView` of 5.9, filled by the bridge from the chat's `PromptChatState` and record: the checklist, every
    try newest first with its picture, verdict, issues and Use in Node, Copy Prompt, Open as Workflow, Animate).
  - A prompt chat's cost card above the composer: MGSurfaces' `CostGatePanel` on a `SheetsStore` of the chat's
    (`SheetsBridge.fill`/`readLines`), Run and Cancel.
  - Widgets (`show_widget`): SwiftUI's `WidgetCard` in a `NativeView` per call (one host per widget, kept with the
    chat), `sizing: .content`, its height told by the hosting view as the page reports it.
  - The flow run card and the session proposal card (Open, Stop, Resume, Save Flow…, Remove Worktrees; Start Session,
    Dismiss, Open), and the macOS access card (`ui-access-*`) as cards of plain data (`ChatSurfaceFacts`).
  - The media viewer's buttons: Make 3D, Open as 3D Object, Upscale to 4K (Fast, Quality), Go to Source and the
    upscale's status (`viewer-*` anchors); a 3D model, a text file or a PDF shows in SwiftUI's `FilePreview` in a
    native view (nothing is over the viewer).
  - The 3D object's workspace hosts its chat as a `ChatSurface` in a `MetalGraphicsHost` (`ChatSurfaceHosting.make`,
    `ChatBridge.attach`), its anchors read from that host's view.
  - `ChatQuoting`: a mirrored chat counts itself on screen and takes posted quotes, as SwiftUI's did (a file's Reply
    to Lines, Reply with Selection). A streamed reply's code block gets Run once its fence closes.
  - Chips: the chat's own (attachments, header items, follow-ups) are `WrapStack`s; MGStudios' `ChipRows` (the run
    card's checklist, the traits' width-rows) is left as it is: its rows are list items its tests read by id, so
    moving it to `WrapStack` is its own change (noted for 5.9's follow-up).
  - Stays SwiftUI until 5.10: the Studio panel's pieces of the chat (`ChatHeader(compact:)`, `ChatTranscriptView`,
    `ChatComposer`, `PermissionCard`, `AttachmentStrip`) and `StudioAgentPort.stepRow`: the panel is a floating
    window of its own, rebuilt in 5.10 with its overlay.
- Done: 5.4, third part: the switch-over. The flag, its setting and `not_enabled` are gone; the chats are MGChat's.
  - Live check before it (a live session, its own library and preferences): the fake GPU server and its fake model,
    real typing in `Message` and Return, a streamed reply, the wheel scrolling up (unpinned) and `Jump to latest`
    (pinned), `audit` clean, `perf duration:1` idle at rest (not while streaming: the text and the dots), no log errors.
  - Deleted: `ChatView` (`ChatShell.swift`), the Centre's, the helper's and the prompt dock's SwiftUI hosts
    (`MainCentre`'s chats, `MainHelper`, `HelperPanel`, `PromptDockPanel`, the main window's helper `NativeView`),
    `ChatMediaViewer`, `PromptChatViews` (`PromptHeaderItems`, `PromptChatBar`, `CostGateCard`), `SessionCards`,
    `FlowEventCard`, `UIAccessCard`, `HelperUndoBar`, `ChatEmptyState`, `CodingHeaderItems`, `GitBranchMenu`,
    `CharacterHeaderItems`, `CharacterMediaBar`, and the `featureHeaderItems`/`featureComposerBar` seams (data now:
    `featureHeaderEntries`, `featureBarEntries`). The snapshot tool's chat shots (50–53, 57, 59, 61, 81–83) went with
    them: MGChatTests' `chat-*` and MGStudiosTests' `prompt-chat-bar` goldens replace the chat's; the side panel (59,
    61) has no shot until it moves in 5.5.
  - What `ChatView` did on its own moved to the bridge: a chat coming to the front looks at its repository again and
    tells the host (`chatShown`: a character chat marks itself read); the app becoming active reads edited files again;
    a pull request's checks are polled every 30 s; the Create Pull Request sheet is SwiftUI's, on the window
    (`ContentView`).
  - Still SwiftUI, used by the Studio panel's chat until 5.10: `ChatHeader` (its compact rows only), `ChatTranscriptView`
    and `ChatTurnView` (a studio chat's branches only: no flow or session events, widgets or proposals; its calls are
    `StudioAgentPort.stepRow`), `ChatComposer`, `ToolCards` (the look group's opened calls, `PermissionCard`,
    `AttachmentStrip`), `StepViews`, `MarkdownView`, `CollapsedText`, `FlowRunCard` (a `flow` call's card), and the
    inline media (`ChatMediaBlock`, `ChatVideoCard`). The coding chat's side panel (`CodingSidePanel`, its panes) and
    expanded editor stay SwiftUI in native views until 5.5.
- 5.10, first part: the Studio agent's panel on MetalGraphics.
  - `StudioPanelWindow` keeps its floating `NSPanel`; its content is one MetalGraphics host (`RetainedWindowContent`,
    scene `studio-panel`, translucent) drawing MGStudios' `StudioPanelView`: the header (a `WindowToolbar`: the
    architect's orb, the pace menu with Wander when idle, New Conversation, Fold, Close) or, folded, the pill (what the
    agent does, Resume or Next, Stop, Unfold), then the agent's chat on MGChat's `ChatSurface` (compact): the chat's
    header, transcript, permission card, attachments, empty state (with the agent's suggestions) and composer, as every
    other chat's. `ChatSurfaceModel.barPart`/`gatePart` name the app's parts a chat shows: the Studio chat's are
    MGStudios' `StudioBarPart` (the model's note, the plan card with its tasks, Change…'s field, each task's steps, the
    prompt card folded to a line per actor or open to each actor's run card, 5.9's `PromptEngineRunView`) and
    `StudioGatePart` (waiting for Run, paused with Resume and Stop, Step pace's Next and Skip).
  - `StudioAgentPort.stepRow` is data: `step(callID) -> StudioStepFacts` (Put Back, put back, Show Where, waiting on
    the user) and `perform(action)`; the chat's mirror gives the agent's steps `Put Back` and `Show Where` buttons and
    "(put back)". The port imports no SwiftUI. A panel button is `studio:<action>` through the chat's store, which the
    chat's mirror hands to the agent (`StudioPanelBridge.perform`, StudioAgent), as the commands do.
  - `StudioPanelBridge` mirrors the controller (pace, gate, plan, workers' steps, the prompt records, a running task's
    clock once a second while the agent works) into `StudioPanelStore`, and attaches the panel's chat to `ChatBridge` as
    a chat on a surface of its own (its anchors read through the panel's view). `PromptEngineFill` (AIStudioAppCore)
    fills a run card from a record for both the prompt chat's bar and the panel.
  - Anchors from the tree: `studio-header-icon`, `studio-task-icon:<task>` (the docks), `studio-pace`, `studio-fold`,
    `studio-unfold`, `studio-resume`, `studio-next`, `studio-plan-card`, `studio-plan-approve`, `studio-plan-reject`,
    `studio-prompt-card`, `studio-prompt-card-fold`, `studio-revert:<call>`, `studio-revisit:<call>`.
  - Commands `studio.*` (StudioAgent's `StudioAutomation`, handed to the app as `AIStudioAutomation.extraCommands` by
    `main.swift`): `inspect`, `open`, `close`, `fold`, `pace`, `new`, `plan` (approve, reject, change with a note, a
    task's row, fold), `next` (Skip), `resume`, `step` (revert, revisit), `prompt`. Window ▸ Studio Agent maps to
    `studio.open`.
  - Departures: the orb is the library's glass in a disc, rimmed and dotted in the actor's colour (no shader); a step's
    row is the library's `ToolCallCard` (Put Back and Show Where as its buttons, not hover icons and a row click); the
    header is a `WindowToolbar`, 52 points in the title bar's row (the pill too).
  - Deleted: `StudioPanel`'s SwiftUI (`StudioPanelView`, its header, empty state, gate bar, pill, `StudioStepRow`),
    `StudioPlanCard` and `StudioPromptCard`. Still SwiftUI until the next part: the overlay (`StudioOverlay`,
    `StudioUI`'s `StudioOrb` and `StudioTrail`), and the SwiftUI chat views the panel used (no user now).
  - Checks: `StudioPanelTests` (10, goldens light and dark of the empty panel, a waiting plan, an approved plan with
    the prompt card and the gate bar, the pill; idle at rest); `--smoke-studio-agent` drives the panel through the
    commands (the pace, New refused, Fold and Unfold, Close and Window ▸ Studio Agent, a step's Put Back, Resume,
    Next, the plan's Change… and Approve) and reads its anchors (waiting for the tree's frames, skipped with a note
    while the panel is covered).
- 5.10, second part: the overlay on MetalGraphics.
  - `StudioOverlayWindow` stays a borderless, click-through `NSPanel` over the main window's display, above the panel;
    its content is one MetalGraphics host (scene `studio-overlay`) with the library's new `WindowChrome.transparent`
    (MetalGraphics #210: a see-through window, no blur, no title bar), drawing MGStudios' `StudioOverlayView`.
  - Each actor is a layer of elements under effects: its ring (rounded, in its colour, with a glow), its orb (the
    library's glass in a disc, rimmed and dotted in its colour, an arc around it that turns while it flies or talks),
    its caption chip on glass (its label in its colour, then what it does), five glass echoes along its last flights,
    and the architect's handoff sparkle. What changes on events (a ring's size, a caption, fading in and out) is set
    once; a frame observer places the orbs, captions and echoes from the flight (`StudioFlight`, `StudioTrail`, the
    same curve and echoes as before) and asks for the next frame only while an actor flies, its echoes pull in, it
    drifts with nothing to point at, or it talks. At rest the window draws nothing; the SwiftUI overlay's
    `TimelineView` ran at 30 fps whenever anything moved.
  - `StudioOverlayBridge` (StudioAgent) mirrors the controller's cursors into `StudioOverlayStore` on main, its times
    moved from `Date` to the tree's clock. The controller has no `withAnimation` left (the overlay fades and moves
    itself) and StudioAgent imports no SwiftUI.
  - Departure, as in 4.7: the orb is the library's glass and an animated arc, not `StudioOrb.metal`'s shaded sphere with
    eyes (the design canvas has no board for it, and the library has no custom-shader element); paused is dimmed,
    waiting and the done/failed moments show in the panel's rows, not on the orb.
  - Deleted: the SwiftUI `StudioOverlayView` and `StudioPointer`, `StudioUI`'s `StudioOrb` (with `StudioOrb.metal`,
    `SparkleShape`, `StudioColors`) and `StudioTrail`; `--smoke-studio-agent`'s orb pictures (the goldens replace them).
  - Measured: a frame with three actors flying and their echoes, update, layout and draw offscreen at 1440×900, 1.6 ms
    (Debug, headless, `StudioOverlayTests`); the overlay and the panel idle at rest (live `perf duration:1`: 0 frames
    drawn, 0.2 % CPU for the process).
  - Checks: `StudioOverlayTests` (6: captions, idle at rest, frames only while flying or talking, the frame's cost,
    goldens light and dark); `--smoke-studio-agent` reads that the overlay's tree drew both workers at once, and its
    covers-the-display, above-the-panel and click-through checks pass.
- 5.10, third part: the SwiftUI chat views the Studio panel used, deleted.
  - Deleted: `ChatView.swift` (the compact `ChatHeader`, `EngineChip`, `ChatTranscriptView`, `ChatTurnView`,
    `TranscriptRow`, `ChatComposer` and their pieces), `StepViews`, `CollapsedText`'s `MessageBubbleText`,
    `FlowRunCard` and `FlowPhaseRow`, and `ToolCards`' cards (`ToolCard`'s view, `PermissionCard`, the to-do rows,
    `PermissionModeMenu`, `QuestionCard`, `PlanCard`, `RewindCard`).
  - Kept, as the coding chat's side panel (5.5) still draws them: `MarkdownView` (`PlansPane`, `FilePreview`; no view
    uses it since 5.5's second part), with
    `ChatMediaViewer`'s inline media; `DiffView` (`GitChangesPane`); `PlanAnswerControls` (`PlansPane`); `FlowCards`'
    glyph and clock (`FlowPanel`, `SidePanel`).
  - What the surfaces' logic used moved out of the SwiftUI files: `AgentRuns` and `ComposerSuggestion(s)` to
    `ChatRuns.swift`; `ToolCard` is an enum of tool facts (`lookTools`, `modelFiles`, `model3DTitle`); a plan's
    collapsed preview is `PlanPreview.collapsed`. `--smoke-explorer` drops its checks of the SwiftUI transcript's rows
    (`TranscriptRow`); the engine chip's words are checked on `EngineText`.
  - Fixed on the way: `/memory` and `/schedule` open their panes again for the MetalGraphics chats (the one in front, a
    graph helper's, the Studio agent's): SwiftUI's `MemoryPane` and `ScheduleSheet` as sheets on the main window
    (`ContentView`'s `ChatPaneSheets`); since 5.4 only the SwiftUI composer presented them.
  - Checks: `--smoke-studio-agent` (its `/schedule` and `/memory` open a sheet and send nothing), `--smoke-explorer`,
    `--smoke-flow`, `--smoke-chat`, `--smoke-agent`, `--smoke-prompt-chat`, `MGChatTests`, `MGStudiosTests` pass.
- 5.11, first part: Settings ▸ Coding Agent on MetalGraphics (MGChat).
  - The tab is one MetalGraphics host in the Settings window's SwiftUI `TabView` (scene `settings-agent`), as General
    is; the tab shown is `AppDefaults` `settingsTab` (`settings.open {tab}`). `AgentSettingsPanel` is the library's
    `Form`: Web Search (whether a key is saved, the secure field, Save Key, Remove Key), the coding agent's fields and
    switches (auto mode rules on a `TextEditor`, the worktree branch prefix, co-author, sandbox, notifications), the
    project map (graphify's path or Install graphify, which asks first), Flows (agents at a time, agents per flow),
    Memory and Tool Use, MCP (the switch, the app's and the front coding chat's project's servers with their status,
    switches and Reconnect, the files' errors, Open mcp.json, Trust Project's MCP Servers), the scheduled prompts (a
    switch and Delete each), Hooks (the switch, the app's and the project's hooks, the files' errors, Open
    settings.json, Trust Project's Hooks, the last 20 runs) and Skills (a switch each, Show Skills Folder, New
    Skill…). Its lists are `AgentSettingsList`s (made again when what they show changes); Tool Use and the Studio
    memory are sheets of the Settings window (`.presentationWindow(.attached)`): Tool Use's table by agent and model,
    a tool's errors, Reveal Log, Clear… (asks in the sheet); the Studio memory is MGChat's `ChatMemorySheet` on a store
    of the tab's own.
  - `AgentSettingsBridge` mirrors `AppDefaults` (what the SwiftUI tab kept in `@AppStorage`) and `ChatsModel` (memory,
    MCP, hooks, skills, the schedules, the front chat's project) into `AgentSettingsModel` and applies the tab's edits
    back; while the tab is on screen it reads the MCP servers' status and the hooks' runs once a second (the SwiftUI
    tab did too), and nothing otherwise.
  - Commands `settings.agent.inspect`, `settings.agent.set` (the fields and switches; a skill's, a server's or a
    schedule's switch by id), `settings.agent.press` (Tool Use and its filters, Clear… and its Cancel, the Studio
    memory, a schedule's Delete). No command saves a key; Install graphify, Reconnect, the two Trusts (they run
    programs), opening files in Finder or an editor, New Skill and clearing the log refuse, and in an automated run the
    buttons do nothing for them, nor the Studio memory's Save and Delete (the memory and the tool-call log are this
    Mac's, not a session's).
  - Deleted: ChatKit's `AgentSettingsSection`, `MCPSettingsSection`, `HooksSettingsSection`, `ToolUseSheet`,
    `MemoryPane` and `ScheduleSheet` (with `ScheduleSettingsList`), and `SettingsView`'s SwiftUI `CodingAgentSettingsTab`.
    The snapshot tool's shot 11 (the tab) goes: `AgentSettingsPanelTests`' `settings-agent` and `settings-tool-use`
    goldens replace it.
  - Departure: Tool Use's table is rows of fixed columns in a `ListRow` (not a sortable `Table`), its errors cut at 36
    characters in the row (all of them under the table when the tool is selected).
  - Checks: `AgentSettingsPanelTests` (5: the settings and lists, lists following the model, what the buttons and
    switches ask, Tool Use, goldens light and dark of the tab and the sheet); `--smoke-metalgraphics` (the bridge, every
    field it sets reaching `AppDefaults` and back, the refusals, a schedule whose chat is gone, both sheets, the tab
    shown by `settings.open {tab: agent}`); coverage 327 commands, no gaps; live: the tab by `settings.open`, a switch
    clicked by label, Show Tool Use… and Studio Memory… clicked (each a sheet window over the tab), `audit` clean,
    `perf duration:1` idle, no log errors.
- 5.11, second part: the UI-control pill and the live widgets on MetalGraphics; the main window hosts no SwiftUI.
  - The pill: ChatKit's `UIControlPanel` only says when (`presenter`, set at launch); `UIControlPillWindow` keeps the
    borderless, non-activating panel over every Space with one MetalGraphics host (scene `ui-control`,
    `WindowChrome.transparent`) drawing MGChat's `UIControlPillView`: a dot, "AIStudio is controlling <app>" (or
    recording), Stop, on the library's glass in a capsule. Departure: the dot is still (the SwiftUI one pulsed), so the
    pill's window draws nothing while it waits. Anchors `ui-control-panel`, `ui-control-stop`.
  - A live widget (`show_widget`) is the chat's own card now (MGChat's `WidgetRowView`): its title and Expand, Reload,
    Copy HTML and Save as icon buttons (shown always, not on hover), "Building the widget…" while its HTML streams in,
    the error when it failed; its page is ChatKit's `WidgetPageController` (AppKit: the sandboxed `WKWebView`, its
    content rules, the height, prompt and state reports) in the card's `NativeView`, one per call (`WidgetHosts`),
    sized to the page. Expand opens `WidgetWindow`: an `NSWindow` whose content is one MetalGraphics host (scene
    `widget`) with a second page in a `NativeView` filling it. Anchor `widget:<call>`.
  - Commands `widget.inspect`, `widget.expand`, `widget.reload`, `widget.copy`, `widget.save {path}` (no save panel),
    `widget.close`; `uiControl.inspect`, `uiControl.show` (for a check: its Stop only hides it), `uiControl.stop`.
  - Deleted: `MainWindowSwiftUI` (`ChatWidgetCardHost`, `ChatSizedHostingView`, `MainWindowHosting`), ChatKit's
    SwiftUI `WidgetCard`, `WidgetWebView` and `WidgetWindows`, `UIControlPill`'s SwiftUI, `ChatSurfaceHosting`
    (`make3D`, unused since 5.5's second part) and `Model3DFileHostView` (scene `model3d-file`); `ChatParts.makeWidget`.
    `WidgetView.swift` and `UIControlViews.swift` import no SwiftUI. With that the main window's tree hosts no
    `NSHostingView` at all: every native view in it is AppKit (web pages, widgets, the terminal, PDF, Quick Look, AVKit).
  - Checks: `MGChatTests` (`ChatSurfaceTests`' widget cards: what they show and ask, golden `chat-widgets`;
    `UIControlPillTests`: the line, Stop, idle while shown, goldens `ui-control-pill`), `MGSurfacesTests`,
    `MGStudiosTests`; `--smoke-metalgraphics` (a chat with a widget: inspect, its anchor, Reload, Expand's window and
    close, Copy, Save to a temporary file without the bridge; the pill shown, anchored, Stop, hidden, refused when
    hidden, `uiControl.show`), `--smoke-explorer`, `--smoke-chrome` pass; `--smoke-chat`'s widget probe now loads the
    page in a `WidgetPageController` (not run: it needs the fake GPU server); coverage 336 commands, no gaps; live:
    `uiControl.show`, the pill's window (328 × 38) `audit` clean and idle, a real click on Stop hides it, no log errors.
  - `--smoke-metalgraphics` has checks that fail now and then under load, on this branch with or without these
    changes: "Move to Trash… asks about the movie", "chat.send refuses an empty draft" (about one run in four). The
    two were checks racing main's next turns; the fourth part makes them wait.
- 5.11, third part: the main window's alerts and file picker in its tree; `ContentView`'s presentation host goes.
  - Alerts: what model code asks (`AlertPresenting`: `AppModel.alerts` is `WindowAlerts` now, not MGDesign's
    presenter; `TabCommands.close`'s Save / Don't Save / Cancel too) goes into `MainWindowModel`'s alert slot (title,
    message, buttons by place and role) and is drawn by `MainWindow` with the library's `.alert` (a confirmation with
    `.confirmationDialog`, Cancel added) as a sheet on the window. A button's answer comes back as
    `MainWindowAction.answerAlert` and runs its action on main; closed by the tree with no answer (Escape, a click
    outside), its Cancel runs. A second alert asked while one is up waits in a queue.
  - The in-app file picker (File ▸ Open…, Save As…, the inspector's Choose… for an image, mask, video or sound):
    MGSurfaces' `FilePickerPanel`, a sheet of the tree, with the SwiftUI picker's parts (the location as segments, the
    breadcrumbs, folders first then the files of the types, pictures as a grid with thumbnails made off main, a click
    selects and a double click opens, New Folder, the Save As name, Browse in Finder… handing over to the system's
    panel, Cancel, Open/Save, Replace? over a file that is there). `FilePickerBridge` lists folders off main and
    matches the types (UTType) on main; `AppModel.chooseFile` presents it.
  - Commands `alert.inspect`, `alert.choose`; `file.open`, `file.saveAs`; `filePicker.inspect`, `.root`, `.folder`,
    `.select`, `.name`, `.newFolder`, `.choose`, `.cancel`. File ▸ Open…, Save, Save As… and Close Workflow map to
    `file.open`, `workflows.save`, `file.saveAs`, `workflows.close` in `Tools/coverage.json`.
  - Fixed on the way: File ▸ Save and Save As… saved nothing when nothing waited on them: `then?(model.save(…))`
    skips its argument when `then` is nil (Swift's optional chaining), so the menus' Save As closed the picker and
    wrote no file. The save runs first now.
  - Deleted: `ContentView`'s `.mgPresentationHost(model.presenter)`; the snapshot tool's shots 44–47 (alert, rename,
    both pickers), replaced by `WindowAlertsTests`' goldens `window-alert`, `file-picker-open`, `file-picker-save`.
    `AppModel.presenter` stays only for the snapshot tool's renders (it goes with them). The Models, Prompt Builder and
    Settings windows keep MGDesign's presentation host (scenes of the SwiftUI shell, phase 6).
  - Checks: `WindowAlertsTests` (4: the alert's buttons answer by place, the picker's rows and buttons, Save's name
    field and New Folder, goldens light and dark), `MGSurfacesTests`, `MGChatTests`, `MGStudiosTests`,
    `AIStudioLibraryTests`; `--smoke-metalgraphics` (`SmokeWindowAlerts`: closing a dirty workflow asks in the
    window's alert, a second alert waits, a confirmation closed by the tree runs its Cancel; Save As into a new folder
    of the session's library, again over the file (Replace?), Open of the saved file, the location picker, Escape; and
    the sessions', language models' and characters' alerts through the window's), `--smoke-chrome` (Esc cancels the
    window's alert; Save As shows the in-app picker), `--smoke-explorer` pass; coverage 348 commands, no gaps; live:
    Save As's picker (a sheet window, `audit` clean) with `Name` and `Cancel` clicked, a session's Delete… alert with
    `Cancel` clicked, idle, no log errors.
- 5.11, fourth part: what is left goes; the snapshot tool goes; the docs.
  - Deleted, as nothing used them once the editor (5.5's second part) and the parts above had landed: the `StudioUI`
    module (`ZoomableImage` and its `ScrollProbeView`, `AudioResultView`, `ChatAudioPlayer`, `CostGateSheet`); ChatKit's
    SwiftUI `MarkdownView`, `MarkdownBlockView`, `CodeBlockView` and `MarkdownSegments` (`MarkdownView.swift` keeps
    `inlineMarkdown` and `ChatFilesContext`, without SwiftUI), `ChatMediaBlock` and `ChatVideoCard`
    (`ChatMediaViewer.swift` keeps `ChatViewerItem`, `VideoPoster`, `ViewerPlayback`), `ChatModel3DCard` and
    `Model3DThumb`, `DictationButton` (`ChatDictation` stays: the composer's microphone); Characters' SwiftUI
    `CharacterAvatar` (MGStudios has its own); PromptStudio's SwiftUI `PromptEngineRunView` and `PromptEngineTryCard`
    (`openEngineTry` moved to `PromptsModel+EngineTry.swift`); the app's `LibraryThumb`, `FamilyBadge`, `StateChip`,
    `AudioThumb`; Render3D's `Render3DSceneView`; the Models, Prompt Builder and Settings windows' MGDesign presenters
    (nothing presented with them). `HelperPanel`, `PromptDockPanel`, `PromptBuilderSheet`'s SwiftUI and the
    `ServersPanel` SwiftUI wrapper had gone already (5.4, 5.9, 5.3).
  - The snapshot tool (`--snapshot`, `Snapshot.swift`, `SnapshotWindow`, `ContentView`'s snapshot mode) goes, and with it
    `AppModel.presenter`. Every surface it drew has a golden: 11 (Settings ▸ Coding Agent) `MGChatTests`'
    `settings-agent` and `settings-tool-use`; 44–47 (the alert, the pickers) `MGSurfacesTests`' `window-alert`,
    `file-picker-open`, `file-picker-save` (45, MGDesign's rename prompt, has no user left: the rename sheets are the
    tree's, with goldens of their panels); 61c (a group chat) `MGChatTests`' `chat-group`, new; 78–79 (a prompt engine
    run) `MGStudiosTests`' `prompt-engine-running` and `prompt-engine-finished`. 41–43 and 48 drew MGDesign's own menu,
    searchable picker, tooltips and controls, which no window of the app draws any more (the menus, pickers and
    tooltips are the library's, in each panel's goldens).
  - Docs: `docs/Automation.md`'s and the app-control skill's "SwiftUI parts" go (the shell's menu bar through `native`,
    each item mapped to a command); `Tools/coverage.json` ignores no menu item as "SwiftUI, not on MetalGraphics yet":
    View ▸ Show/Hide Sidebar, Results Pane and Graph Helper, Appearance, Generate ▸ Cancel Current and Cancel All,
    Window ▸ Welcome map to `window.sidebar`, `window.toggle`, `settings.set`, `queue.cancel`, `queue.cancelAll`,
    `window.home`; View ▸ Switch to Last Used and Show Next/Previous Open Item to the new `window.showOpenItem`. Still
    ignored, each with its reason: Edit ▸ Delete (AppKit's, to the focused control), Reply with Selection (the focused
    selection, ⌘L), Generate ▸ Queue Workflow and Load Model Now (real work: no command, so no check starts one),
    Unload Models (the toolbar's memory menu does it per model), Window ▸ AIStudio (AppKit windowing), and AppKit's own.
  - Fixed: `--smoke-metalgraphics`' "Move to Trash… asks about the movie" failed now and then: the title typed just
    before had not reached the movies' list when the question read it; the check waits for it. So did "chat.send
    refuses an empty draft" (and then "chat.stop refuses…"): the emptied field had not reached the chat yet, so Send
    sent the old draft; the check waits for the draft to empty.
  - Fixed: the 3D object's chat composer prompt, cut at 340 points in the agent's column: an object chat's prompt is
    "Ask about this object…" (`ChatFacts.placeholder`); `audit` of the workspace is clean.
  - Checks: `MGSurfacesTests`, `MGChatTests`, `MGStudiosTests`, `AIStudioLibraryTests` pass (254 XCTest, 97
    swift-testing); `--smoke-metalgraphics` (with `window.showOpenItem`), `--smoke-explorer`, `--smoke-chrome` pass;
    coverage 349 commands, no gaps; live: a new 3D object's workspace `audit` clean, idle, no log errors. Not run: the
    smokes that need the fake GPU server (stopped during this step): `chat`, `prompt-chat`, `graph-helper`,
    `sessions`, `agent`, `flow`, `git`, `characters`, `code-graph`, `movie`, `object3d`, `object3d-agent`,
    `object3d-reach`, `prompt-engine-fake`, `welcome`, `studio-agent`.
- 5.11, fifth part: the six menu items left ignored get commands, on the items' own paths.
  - Edit ▸ Delete went past the tree (a SwiftUI hosting view took `delete:` and did nothing): MetalGraphics #216 has
    the retained view take it, as it takes Cut, Copy and Paste: focused text deletes its selection, anything else
    focused gets the Delete key, so the canvas deletes its selection. It maps to the library's `graph.delete`, which
    presses the same `deleteSelection()`.
  - Edit ▸ Reply with Selection only reached an AppKit text view, so in the tree it did nothing (it has ⌘L, before the
    window: the code editor's own ⌘L never came). `AppModel.replyWithSelection()`, which the item and `code.reply`
    call: an AppKit text's passage when one has the keys, else the code editor's selected lines in the chat in front
    (the header's Reply), else the key goes on to the tree's focused element (the editor quotes the caret's line). The
    tree's transcript selects no passage, so a chat's passage is replied to with each message's Reply.
  - Generate ▸ Queue Workflow: `queue.add` (`enqueue(undoManager:)`, which now returns the jobs); an empty workflow
    is refused ("Nothing to queue"), as one that doesn't validate is. Load Model Now: `models.load`
    (`preloadModel()`, which now refuses a model folder not chosen, as it refused one not on disk). Both start real
    work, so checks reach them only where they refuse, as `gate.run` and `plot.queue`. Unload Models:
    `models.unload` (`unloadModels()`, which now returns its task and refreshes the loaded list).
  - Window ▸ AIStudio: `window.show` runs SwiftUI's item, as `models.open` and `settings.open` run theirs.
  - Window ▸ Untitled is not AppKit's window list but the app's own list of open workflows, movies, 3D objects and
    recent chats (⌘1–⌘9, each titled after its item: Untitled in a fresh session). `window.showOpenItem` takes
    `index` (1–9, as the shortcuts) or `title` and shows the item through `AppModel.show(_:)`, as the menu's items
    do, from the same list (`windowMenuItems`, the first nine open items); with neither it steps as before. Only
    Help ▸ AIStudio Help (AppKit's) is still ignored.
    Checks: the same tests pass; `--smoke-metalgraphics` (an item by index and by title, refusing 0, 10 and an unknown
    title), `--smoke-chrome`, `--smoke-explorer` pass; coverage 354 commands, only Help ▸ AIStudio Help ignored, no
    gaps; live: `index` 1 and 2, the refusals, `by` still stepping, Window ▸ Untitled through the menu bringing the
    first workflow back from the second; `audit` clean, idle, no log errors.
  - Checks: `MGSurfacesTests`, `MGChatTests`, `MGStudiosTests`, `AIStudioLibraryTests` pass (254 XCTest, 97
    swift-testing); MetalGraphics' `EditMenuDeleteTests` and its whole suite (but a `ProfilerServerTests` timing test under load,
    which passes alone); `--smoke-metalgraphics` (`queue.add`
    and `models.load` refusing, `models.unload`, `window.show`, `code.reply` and its refusal), `--smoke-chrome`,
    `--smoke-explorer` pass; coverage 354 commands, 109 menu items, no gaps; live: Edit ▸ Delete through the menu
    deletes the canvas's selected card (and `graph.delete`), `window.show` and Window ▸ AIStudio, `models.unload` and
    Unload Models, `models.load` refusing a folder not there, `queue.add` refusing an empty workflow, `code.reply`
    quoting a line and refusing with the editor off screen; `perf` idle, no log errors. `audit` reports two issues
    that origin/main has too: the file tab's `Sources/main.swift` cut at 108 pt and the quote's `Don't Reply to It`
    hit area 8×8. Not checked live: Reply with Selection through the menu. `native` found it disabled with a coding
    chat in front, and Graph ▸ Copy Nodes disabled with a card selected: the SwiftUI menu's state looks stale in the
    background app with the screen locked (not confirmed on an unlocked screen). Its path was checked through
    `code.reply`, which calls the same function.
- Phase 5's "Done when", item by item (2026-12-21, after 5.11):
  - The main window's tree hosts no `NSHostingView`: done (5.11's second part). Its native views are AppKit only (web
    pages, widgets, the terminal, `PDFView`, Quick Look, AVKit). The one `NSHostingView` left in the app is
    `UIFixture`'s test window (`--ui-fixture`), not a window of the app.
  - No file importing SwiftUI in `ChatKit`, `CharacterChats`, `Characters`, `MovieStudio`, `Objects3D`,
    `Object3DChats`, `Viewer3D`, `PromptStudio`, `StudioAgent`, `StudioUI`: done; `StudioUI` is gone. SwiftUI is left in
    the app's shell (`AIStudioApp`: the scenes and `AppCommands` in `AIStudioApp.swift`, `ContentView`, `SettingsView`'s
    tab bar, `MetalGraphicsHost`, `MGMappings`' SwiftUI colours, the `environment(_:)` helper in
    `AppModel+Objects3DHost`, `UIFixture`'s test window), `AIStudioSmoke`'s `SmokeChrome` (it checks the menus and
    MGDesign's text menu) and MGDesign itself. `ModelManager`, `SidebarRail`, `NodeLayout`, `AppModel+ChatsHost` and
    `AddToWorkflow` imported SwiftUI for nothing and no longer do.
  - `MGDesign` imported only by the shell: done (2026-12-21). No module but `AIStudioApp`, `AIStudioSmoke` and
    MGDesign imports it, and `Package.swift` no longer lists it for `Characters`, `PromptStudio`, `ChatKit`,
    `CharacterChats` or `StudioAgent`. What the features took from it moved where it stays once MGDesign goes:
    - The anchors map: MGDesign's `MGTestAnchors` is `ScreenAnchors` (`AIStudioLibrary/UIGeometry`, AppKit, no
      view): names to a frame and a window, read when asked. `EditorAnchors.set`/`remove` write it, the Studio agent
      (`StudioController`, `StudioFallbackTools`, `studio.inspect`'s `anchors`) and the smoke checks read it; every
      name is the same. MGDesign's own `mgTarget` modifier (its tab strip and empty state) writes it too.
    - Menu data: `MGMenuItem` in the features is `MenuEntry` (`AIStudioLibrary`, with its `MenuEntryBuilder`): an
      action, a submenu, a header or a separator, with title, SF Symbol, checked, enabled, destructive. ChatKit's
      `ChatSurfaceFacts` and CharacterChats' `CharacterChatEntries` build them, `ChatMirror.entries` turns them into
      MGChat's `ChatMenuEntry`s as before, and Add to Workflow and Align (`AddToWorkflow`) are `MenuEntry`s too, which
      the menu bar shows through `MGNativeMenuItems(_ entries:)`. `MGMenuItem` stays for MGDesign's own menus (the
      text menu's shortcuts are SwiftUI's `KeyboardShortcut`).
    - Colours and radii: the widgets' CSS (`WidgetTheme`) and the terminal's colours (`TerminalTheme`) read
      MetalGraphics' theme through `MetalGraphicsCore` (`ThemeStore.shared.theme(for: .light/.dark)`: roles, the
      palette, `radii.md`), which ChatKit now depends on; it imports no SwiftUI. Compared before and after: every
      value is the same within 1/255 a channel and 0.002 of alpha (MGDesign's tokens were the theme's rounded to 8
      bits and cut to four decimals, so `#007AFF` came out `rgb(0, 121, 255)`), but one: the widgets' `--mg-text-2`
      in light is `rgba(0, 0, 0, 0.520)`, the theme's `secondaryLabel`, where MGDesign's copy had 0.549; the
      MetalGraphics chat around the widget draws its secondary text at 0.52 already. `SyntaxTheme` (`MGSyntaxColor`)
      had no caller and is gone (MGDesign's syntax colours are the theme's `EditorTheme` values, which the code
      editor on the library's `TextEditor` draws with).
    - The shell's and the smoke checks' imports: 11 files of `AIStudioApp` imported MGDesign and 4 still do; 21 of
      `AIStudioSmoke` did and 1 does. What is left of MGDesign and who uses it: the shell's scenes and `AppCommands`
      (`AIStudioApp.swift`: `mgRoot`, `mgWindow`, `MGAppearance`, `MGFonts`, `MGTextMenu`, `MGNativeMenuItems`,
      `ChatQuoting`); `ChatQuoting` (Reply with Selection's notice and count of chats on screen) in `ChatMirror` and
      `SideMirror`; `MGMappings`' SwiftUI hue colours, which nothing calls any more; and `SmokeChrome`, which checks
      MGDesign's floating menus, tooltips and popovers (`MGFloating`). Phase 6 moves `ChatQuoting` and deletes the
      rest with MGDesign.
  - The coverage check ignores no menu item: done (5.11's fifth part). Every item of the app's own menus maps to a
    command, the open items (⌘1–⌘9) to `window.showOpenItem`'s `index` and `title`; only AppKit's own items are
    ignored. Every surface's commands have a smoke check or a test (coverage 354 commands, no gaps).
  - `--perf-chats` and `--perf-stream` no slower than the SwiftUI chat's numbers in 5.4: yes. Release, the same chats
    (30 question/answer pairs, 143 KB each), two runs alike, the screen locked: switch between two kept chats 12 ms
    (SwiftUI 77 ms), open a chat not used lately 49 ms (134 ms), switch between empty chats 19 ms (32 ms), the 20 Hz
    stream 80/80 updates with the end in view, and the view stays put after scrolling up (0 pt). (A Debug build on a
    busy machine took 73, 221 and 99 ms.) The scroll's step, the one number 5.4 found slower: yes since MetalGraphics
    #217. 283 steps of 120 pt, three runs alike: median 2 ms, p95 11 ms, max 14–15 ms, no step over 16 ms, the whole
    scroll 0.77–0.79 s (SwiftUI: median 8 ms, p95 15 ms, 2.5 s). Before it the p95 was 21 ms, the max 40 ms, 36–37
    steps over 16 ms and the scroll 1.1 s: a step that brought a row in laid out the chat's column again, and the column
    measured its composer's nested rows of buttons again at every proposal, some 115,000 measurements (20 ms) a pass;
    building and shaping the new reply took 1–4 ms of it. The library now keeps an unchanged element's measurements
    from pass to pass and up to 32 proposals a pass. With it, in the same runs: switch between two kept chats 2 ms (12
    before), open a chat not used lately 34–35 ms (47–51), switch between empty chats 1 ms (19).
  - The window and its panels go idle at rest: yes (live `perf duration:1` idle with a workflow, a chat, the Settings
    tab, the pill, the file picker, a 3D object; the overlay and the Studio panel since 5.10).

**Risks:**
- **Transcript scale.** Long chats are thousands of rows of Markdown and tool cards. Text shaping is the expensive
  part, so rows must be lazy, shape once and re-shape only the streaming turn. 5.2 measures before 5.4 builds on it.
- **Native views inside a scrolling transcript.** Web widgets are `NativeView`s in lazy rows:
  - they clip only to rectangles, so rounded cards show square corners;
  - they draw above in-tree overlays (the media viewer hides them, as the result viewer does);
  - they lag a fast scroll by a main-thread hop.
  - Keep them few: a widget off screen is a placeholder.
- **Selection is new library work.** If cross-message selection doesn't fit 5.2, the fallback is selection within a
  message plus a Copy action per message, and that is a departure to name.
- **The code editor's model change.** `FileBuffer`'s undo, its delegate and the agent's edits all go through the
  `NSTextView` today. The `TextEditor` step needs its own tests of saving, reverting, external edits and undo.
- **Kept chats cost memory.** Each kept chat is a built tree. Too many and memory grows, too few and a switch builds
  one. Measure both.
- **Render3D to a texture.** It must render on the library's `MTLDevice` and hand over a texture each frame without a
  copy, and stop when still. If that isn't cheap, the 3D view stays a `NativeView` (rectangular, above overlays) and
  that is named.
- **The Studio agent leans on every surface's anchors.** It aims at names, not elements, so a moved surface that loses
  one fails only when the agent runs. Each step's PR lists the anchor names it moves, and `--smoke-studio-agent` runs
  at every step once 5.1 fixes its environment.
- **Size.** About 23k lines over eleven steps. 5.4 and 5.5 are the largest, and the flag keeps 5.4 off until it
  matches.

### 6. Finish

After phase 5, every window draws a MetalGraphics tree, but the app around them is still SwiftUI. About 1.3k lines are
left, plus `MGDesign` (4.3k lines, 19 files):

| What | Where | Lines |
|---|---|---|
| the scenes (main, Models, Prompt Builder, Settings), `AppDelegate`, the bridges made in `onAppear` | `AIStudioApp.swift` | 560 |
| the menu bar (`AppCommands`: File, Edit, View, Generate, Graph, Window, the appearance picker, the open items) | `AIStudioApp.swift` | in the 560 |
| the hosting glue (`MetalGraphicsHost`, `MainWindowHost`, `ModelsWindow`, `PromptBuilderWindow`, the two Settings tabs) | `MetalGraphicsHost.swift` | 112 |
| the Settings window's `TabView` | `SettingsView.swift` | 42 |
| the main window's title and launch tasks | `ContentView.swift` | 15 |
| the 3D object windows' host | `AppModel+Objects3DHost.swift` | 78 |
| hue colours nothing calls | `MGMappings.swift` | 70 |
| the `ui_*` tools' test window (`--ui-fixture`) | `UIFixture.swift` | 68 |
| checks of `MGDesign`'s own menus, tooltips and popovers | `SmokeChrome.swift` | 295 |

What still uses `MGDesign`:
- the scenes: `mgRoot`, `mgWindow`, `MGFonts.register`, `MGAppearance`;
- `MGTextMenu.install`, the edit menu of AppKit text fields;
- `MGNativeMenuItems`, for the menu bar's Add to Workflow and Align;
- `ChatQuoting`, for Reply with Selection on an AppKit text (`ChatMirror`, `SideMirror`);
- `SmokeChrome`.

**What the library has, and lacks.** `RetainedApplication.run(scenes:shouldClose:shouldQuit:setup:menus:)` opens and
restores the scenes' windows and builds a standard menu bar (`AppMenus`). It is enough for the template and the
Renderer. AIStudio's shell needs more:
- **Menus.** An app adds items only to the main and File menus (`menus: (main, file)`), and before Edit, View and
  Window exist. AIStudio adds to Edit (Delete, Reply with Selection), View (wire style, model wires, minimap, side
  panel, appearance), Window (Models, Studio Agent, ⌘1–⌘9) and Help, and has two menus of its own, Generate and Graph.
- **Live menu state.** SwiftUI's commands are re-read with the model: Undo is off with nothing to undo, a toggle shows
  its check, Add to Workflow lists what fits the selection, the Window menu lists the open items. The library's
  `addCommand` is a fixed title and action.
- **Settings.** No Settings scene, and no Settings… (⌘,) item in the app menu.
- **Titles.** A tree can't set its window's title or edited dot (`navigationTitle`, "— Edited").
- **Smaller ones:** a minimum window size (1000×640 for the main window), and starting with no window for
  `--headless`.

**Decisions (2026-12-21, all carried out):**
- **The bridges stay.** The plan's first line for this phase said to delete them, but they are no longer migration
  scaffolding:
  - The models stay main-actor (`AppModel`, `ChatsModel` and the studios'), as the plan's decisions say, and the
    trees run on their windows' threads. The bridges are how one reaches the other: a mirror into `@Model` stores, and
    requests posted back.
  - Removing them would mean rewriting every model as a locked store: a different project, with nothing to show for
    it in this migration.
  - What goes is what served SwiftUI only. `@Observable` on the bridges (`ModelsBridge`), the 25 lines that make
    them in two places (`init` for headless, `onAppear` otherwise) become one `Bridges.install(model:store:)`, and
    the `MetalGraphicsPreview` flag goes with its Preview panel, since every surface is on.
- **The menu bar is AppKit, on the library's menus.** It is the one place AppKit is the right UI: the system draws it,
  and its items are `NSMenuItem`s. Every item keeps its title, shortcut and command, so `Tools/coverage.json`'s map,
  the docs and the smoke checks don't change.
- **Library first.** What the shell lacks goes into `MetalGraphicsCore`'s app support (`AppMenus`, `AppScene`,
  `MetalApplication`), public, with tests and docs. The Renderer and the template can then use it. No app-local copy.
- **The `ui_*` tools see trees through automation.** The accessibility API sees nothing inside a MetalGraphics view
  (phase 0). The tools therefore work, for AIStudio's own windows and for any MetalGraphics app's, through the
  library's in-process automation, as `MetalGraphicsAgentUI`'s `AgentUITools` do. Other apps keep the accessibility
  path.

**Steps.** Each step is a PR or more, and a step that needs the library lands its library PR first.

**6.1 What an app shell needs** (MetalGraphics: `AppMenus`, `AppScene`, `MetalApplication`; tests in
`RetainedApplicationTests`, docs in `docs/Automation.md` and the plugin's `ui-authoring` reference)
- **Menus an app fills.**
  - `menus:` hands the app every standard menu (app, File, Edit, View, Window, Help) after they are built, with the
    standard items placed so an app can insert before or after them.
  - It can also add menus of its own between View and Window.
  - The `menus: (main, file)` form keeps working.
- **Live state.**
  - `addCommand(_:key:modifiers:enabled:checked:action:)`: the `enabled` and `checked` closures are read when the menu
    opens (`NSMenuItemValidation`), not stored.
  - `addDynamicSubmenu(_:items:)`: rebuilt from a closure each time it opens (`NSMenuDelegate.menuNeedsUpdate`), for
    Add to Workflow, Align and the open items.
  - Automation's `native` tool reads them all (it already lists the menu bar).
- **A Settings scene.** `AppScene(kind: .settings)`: one window, opened by the app menu's Settings… (⌘,), titled and
  closed like the system's.
- **Window title and edited state from the app:** `Windows.setTitle(_:edited:for:)` by scene id, safe from any thread.
- **Scene options:** `minimumSize`, and `launch: .none`, so a run opens no window at launch (AIStudio's
  `--headless`).
- **Lifecycle hooks:** `willFinishLaunching`, `didFinishLaunching` and `willTerminate`, so the app need not replace
  the library's delegate.
- **Checks:** `RetainedApplicationTests` for each; `python3 Tools/test-consumers.py` for the Renderer, the Editor and
  the template. The menus are AppKit's, not components, so they need no story.
- **6.1 status (2026-12-21):** done, MetalGraphics #222 (`05dadc6`). `run(scenes:launch:…setup:menus: (AppMenuBar) -> Void)`, `AppMenuBar` with standard items and a Help menu, live `addCommand`/`insertCommand` (enabled/checked/title closures), dynamic submenus and sections, `.settings` scenes, `withMinimumSize`, `Windows.setTitle(_:edited:for:)`, `AppLaunch.headless`, lifecycle hooks; `native menus` sees all of it. Docs: `docs/AppShell.md`.

**6.2 The Settings window** (MGSurfaces, the app)
- **One scene, `settings`:** the library's segmented tab bar over the two panels that exist, General
  (`SettingsPanel`) and Coding Agent (`AgentSettingsPanel`), in one tree.
- **`settings.open {tab}`** keeps working; the tab is kept in the scene's storage, not `@AppStorage`.
- **Goes:** `SettingsView`, `SettingsGeneralTab`, `CodingAgentSettingsTab`.
- **Check:** a golden of each tab, light and dark (`settings-window-general`, `settings-window-agent`).
- **Status (2026-12-21): done.**
  - `SettingsWindow` (MGChat, beside `AgentSettingsPanel`; it holds MGSurfaces' `SettingsPanel` too): the library's
    segmented `Picker` (`Settings tab`: General, Coding Agent; Components ▸ Controls ▸ Picker) over the two panels, each
    built when its tab comes to the front. The tab is `SettingsWindowModel.tab`, kept in the window's scene storage
    (`Settings.tab`); `settings.open {tab}` sets it through `SettingsWindowStore.select` (the open window switches, a
    closed one opens on it over what its storage holds). `settings.inspect` reports `tab`.
  - Host-agnostic: `SettingsWindow(scene:store:)` takes the window's `WindowScene`, as `AppScene`'s content closure
    hands it; today one `MetalGraphicsHost` (scene `settings`, was `settings` and `settings-agent`) in SwiftUI's
    `Settings` scene (`SettingsWindowHost`). `MetalGraphicsHost`'s root closure now gets the scene.
  - The Coding Agent tab is "on screen" (its once-a-second MCP and hooks reads) while the window is open on it:
    the tree's mount and unmount and the SwiftUI host's appear and disappear say `.opened`/`.closed`, and
    `AgentSettingsBridge` follows the model's tab.
  - Gone: `SettingsView` (its `TabView`), `SettingsGeneralTab`, `CodingAgentSettingsTab`, the `settingsTab` default.
    `SettingsView.swift` is `Thumbnail.swift` (what was left in it).
  - Checks: `SettingsWindowTests` (5: the tab bar clicked, storage restored, a tab chosen from main, opened, goldens
    `settings-window-general`/`-agent` light and dark); `MGChatTests` and `MGSurfacesTests` (154) pass;
    `--smoke-metalgraphics` (`settings.open {tab}` both ways, the agent tab on and off); coverage 354 commands, 0 gaps;
    live: `settings.open` agent, general, agent, then the tab bar clicked by label both ways, `audit` clean on each,
    `perf duration:1` idle, no log errors.

**6.3 The menu bar** (the app: `AppMenuBar.swift`, AppKit only)
- **Every item of `AppCommands`, in AppKit on 6.1's menus,** calling what the SwiftUI button calls today:
  - File: the New items, Open…, Save, Save As…, Save as Preset…, Close Workflow (or the key window, as today);
  - Edit: Undo and Redo (off with nothing to undo), Delete, Reply with Selection;
  - View: wire style (checked), model wires, minimap, the side panel and its panes, Every Step, Appearance
    (System, Light, Dark), the open-item steps;
  - Generate: Queue Workflow, Models…, Prompt Builder…, Load Model Now, Unload Models;
  - Graph: Add Node…, Arrange, Collapse and Expand, Copy, Cut, Paste, Duplicate, Group, the subgraph items, Add to
    Workflow and Align (dynamic);
  - Window: Models, Studio Agent, AIStudio, ⌘1–⌘9 (dynamic).
- **`MenuEntry` to `NSMenuItem` in one place** (`MenuEntry+AppKit`), replacing `MGNativeMenuItems`.
- **Appearance** becomes the app's setting applied to the library's theme and `NSApp.appearance`, replacing
  `MGAppearance`.
- **The check is the menu bar itself.** Before the switch, the `native` tool dumps today's menu bar as
  `Tests/Fixtures/menubar.json`: titles, shortcuts, order, enabled and checked in two states, empty and with a
  workflow and a selection. A test then compares the new menu bar against it. Coverage maps every item as before.

**Status (2026-12-21), the fixture:** `Tests/Fixtures/menubar.json` holds today's SwiftUI menu bar in three states,
`empty` (the blank workflow of a fresh launch), `workflow` (a text-to-image tab, one move to undo, two nodes selected:
Undo Move, Arrange Selection, Copy, Duplicate and Align on) and `chat` (a new chat in front: Close Chat, Reply with
Selection, its ⌘3), 154–156 items each, separators included. `python3 Tools/menubar.py --check` reads the running app's
through `native menus` (MetalGraphics #220 added `separators` and `refresh`: without `refresh`, SwiftUI's items read as
first built, Close Workflow with a chat in front) and reports every difference per state; it passes on today's build
in 6 to 10 s, launch included. AppKit's own items are recorded as `system` and not compared; the enabled state of Show
All, Hide Others, Minimize, Zoom, Cut, Copy, Paste, Delete and Select All (another app's, the main window's, the first
responder's) as `volatile`. Today's
quirks are in it as they are, for 6.3 to keep or change on purpose (then `--record`): Align stays on with a chat in
front (the tab's selection), and Help has SwiftUI's hidden Toggle Sidebar (`system`).

**6.4 The app on `RetainedApplication.run`**
- **`@main enum AIStudioMain`,** with four scenes:
  - `main`: translucent chrome, 1440×900, at least 1000×640;
  - `models` and `prompt-builder`, as single windows;
  - `settings`, from 6.2.
- **`AppDelegate`'s work moves to 6.1's hooks:**
  - the text-substitution defaults and the saved-state rule for smoke runs, at will-finish-launching;
  - activation, automation, the local server, the token provider and the launch hooks, at did-finish-launching;
  - saving the session, stopping streams, MCP servers, Claude Code and the local server, at will-terminate.
- **The window title** ("<workflow> — Edited") follows the model through `Windows.setTitle`, from
  `MainWindowBridge`. The launch tasks (load the model at launch, start the LLM client) run in `setup`.
- **`Bridges.install(model:store:)`** makes every bridge once, before the first window. The `.current == nil`
  guards and the headless copy go.
- **`--headless`** opens no window, through `launch: .none`, and stays an accessory app.
- **Goes:**
  - `MetalGraphicsHost.swift`, `ContentView.swift`, `SettingsView`'s rest, `AppModel+Objects3DHost`'s SwiftUI;
  - `mgRoot`/`mgWindow`, and `MGFonts.register`: the library registers its own JetBrains Mono.
- **`UIFixture` becomes AppKit:** a window of `NSButton`s, an `NSTextField` and an `NSTableView`, the same labels and
  rows. It stays the target the `ui_*` tools' accessibility path is tested against (`--smoke-ui`).

**Status (2026-12-21): 6.3 and 6.4 done, together** (SwiftUI's commands owned the menu bar while its `App` ran).
- Library (MetalGraphics #223): `TextFont.registerBundledFonts()`, the bundled JetBrains Mono by name for the app's
  own AppKit views (the terminal, `MGTextMenu`), as `MGFonts.register` did. The trees never needed it.
- **The app on `RetainedApplication.run`:** `@main enum AIStudioMain` (`Sources/AIStudioAppMain/AIStudioMain.swift`)
  hands the Studio agent and the smoke hooks over and calls `AIStudioShell.run()` (`AIStudioShell.swift`):
  - scenes `main` (`.single`, translucent, 1440×900, at least 1000×640), `models` (680×720, at least 620×560),
    `prompt-builder` (1000×720, at least 880×600) and `settings` (`.settings`, 600×720: 6.2's tree); `--headless` is
    `launch: .headless`, `terminatesAfterLastWindowClosed: false`;
  - `setup`: the legacy migration, Claude Code's launch, the fonts, `AppModel`, the UI-control pill,
    `Bridges.install(model:store:)` (every bridge once, in one place: the `.current == nil` guards, the headless copy
    in `init` and `onAppear`'s copy went), the appearance;
  - will-finish: the text-substitution defaults and `ApplePersistenceIgnoreState` for launch-hook runs; did-finish:
    activation, the text menu, automation, the agent link, the token provider, the local server, the model loaded
    at launch and the LLM client (`ContentView`'s tasks; not headless), the smoke hooks and `--install-links`,
    `--install-llm`, `--open`/`--generate`, `--export-presets`; will-terminate: as `AppDelegate`'s.
  - A scene's root closure tells main its window (`SceneWindows.watch`: found by its `WindowHandle`, named after
    the scene in `NSWindow.identifier`): `EditorBridge.canvasView`, the Models window's and the Prompt Builder's
    opened and closed. The title ("<workflow> — Edited", and the edited dot) is `Windows.setTitle` from
    `MainWindowBridge`. `AppDelegate.model` is `AIStudioShell.model`, made in `setup`, so `waitForModel` returns
    at once.
  - `ModelsBridge` keeps `@Observable`: `LibraryAddBridge` watches its `addRequest` (not only SwiftUI, as the plan
    thought). The `MetalGraphicsPreview` flag and its Preview panel went (`PreviewPanel`, the rail's
    `metalgraphics` item, `aistudio.inspect`'s `metalGraphicsPreview`); `TabsStore` and `TabsBridge` stay for
    `aistudio.inspect`'s `revision`.
- **The menu bar** (`AppMenuBar.swift`, `AIStudioMenuBar`, AppKit only) on 6.1's menus: every item of `AppCommands`
  with its title (the live ones: Close …, Undo/Redo with the action's name, Arrange Graph/Selection, Expand/Collapse
  Node, Stop Reply/Cancel Current, Hide/Show …), shortcut, order, enabled and checked closures; Add to Workflow and
  Align as dynamic submenus (`MenuEntry+AppKit`, replacing `MGNativeMenuItems`), the open items ⌘1–⌘9 as a dynamic
  section before Bring All to Front; Window ▸ AIStudio, Models, Prompt Builder; Edit ▸ Delete; Help ▸ AIStudio
  Help. Appearance is `AppAppearance` (`appearance` key, values kept) applied to `NSApp.appearance` and
  `ThemeStore.appearanceOverride`, replacing `MGAppearance`.
- **Gone:** `AIStudioApp.swift` (the SwiftUI `App`, `AppDelegate`, `AppCommands`), `MetalGraphicsHost.swift`,
  `ContentView.swift`, `MetalGraphicsPreview.swift`, `AppModel+Objects3DHost`'s SwiftUI environment helper (no 3D
  object window was SwiftUI any more), `mgRoot`/`mgWindow`, `MGFonts.register`, `MGNativeMenuItems`, `MGAppearance`
  (unused, left in `MGDesign` for 6.5). `UIFixture` is AppKit (`NSTextField` Name, `NSButton` Count and its count,
  an Enabled checkbox, an `NSTableView` of the same rows). SwiftUI is left in `Sources/MGDesign` and
  `Sources/AIStudioSmoke/SmokeChrome.swift`, both 6.5's.
- **Checks:**
  - `python3 Tools/menubar.py --check`: 0 differences in the three states after one deliberate re-record: View gains
    AppKit's Enter Full Screen (⌃⌘F) at its end, so the separator before it now counts as AppKit's; SwiftUI's hidden
    Help ▸ Toggle Sidebar is gone. Titles, shortcuts, order, enabled and checked are otherwise SwiftUI's, quirks
    included (Align on with a chat in front).
  - `python3 Tools/coverage.py`: 359 commands (after the rebase over 6.7 and 6.8), 110 menu items, 0 gaps.
  - `python3 Tools/test.py MGSurfacesTests MGChatTests AIStudioLibraryTests`: 151 XCTest + 97 swift-testing pass.
  - Smokes: `metalgraphics` (with new checks: the main window is scene `main`, titled after the workflow, at least
    1000×640), `workflows`, `tokens`, `explorer`, `chat`, `prompt-chat`, `graph-helper` (also `--headless`),
    `sessions`, `flow`, `git`, `agent`, `code-graph`, `characters`, `movie`, `object3d`, `object3d-agent`,
    `object3d-reach`, `prompt-engine-fake`, `welcome`, `--perf-chats` pass; after the rebase over 6.7 and 6.8 also
    `metalgraphics` with the tree's chrome checks, `ui-self`, `chrome` and `studio-agent` (screen locked).
    `media` stops at its model-eviction check as an origin/main build does (no model installed). `movie` and
    `workflows` failed once each in `MediaIO`/AVFoundation writing a video (a crash in `writeVideo`'s pixel buffer
    pool; files gone from the shared `AIStudio-previews` folder while other sessions' runs clear it), an
    origin/main build the same way, and passed when run again. `ui` fails to see the fixture's window through
    accessibility here, and an origin/main build's SwiftUI fixture fails the same way: the AppKit fixture is not
    verified.
  - Launch hooks with isolated data: `--export-presets` writes 43 of 44 presets (Image to Image needs FLUX.1 [dev]);
    an origin/main build here waits 60 s for a window and exits 3. `--open` (a live automation session) opens the
    graph in front, the window titled after it; `--install-links` reaches its GPU-server check with the model's
    store (no server in an isolated run, as before); `--headless` opens no window and keeps the menu bar.
  - Live through MCP: each scene opened from its menu item (Generate ▸ Models…, Prompt Builder…, Settings…), `audit`
    clean on all four, `perf duration:1` idle (0.2 % CPU), `logs errors:true` empty; View ▸ Appearance ▸ Dark and
    back reach the setting and the Settings window; a disabled item (Graph ▸ Duplicate) refuses; ⌘T through `act`
    finds File ▸ New Blank Workflow. Restored windows: `state save`, then a launch with that state, reopens `main`,
    `models` and `prompt-builder` (not `settings`, as designed).
  - Build times (Release, the machine shared with other sessions, load average 4–9): clean 372 s wall / 1,568 s CPU
    (`.build/xcode` emptied but `SourcePackages`; 358 s / 1,453 s before 6.1); incremental 56 s after touching
    `AIStudioShell.swift` (57 s after `ContentView.swift` before), 29 s after one MGSurfaces file (29 s).
  - Not run then (it was later: Risks ▸ Restored windows): a first launch over a session an origin/main build saved. A launch that restores tabs isn't an
    automated run, so it reads the user's GPU servers and checks them; nothing isolates that. The session code is
    unchanged (`AppModel.init` restores it, now from `setup`); `--smoke-workflows`' restored-session checks pass.

**6.5 `MGDesign` goes**
- **`ChatQuoting`** (Reply with Selection on an AppKit text) moves to `ChatKit`, with no UI.
- **`MGTextMenu`:** AppKit text views (the terminal, a widget's page) keep AppKit's own edit menu. The library's
  fields have theirs.
- **`SmokeChrome`'s checks:**
  - those of `MGDesign`'s floating menus, tooltips and popovers go with it;
  - those of the tree (the canvas's menus and their keys, the title bar, alerts, the save picker) move into
    `--smoke-metalgraphics`, through automation's input (`act`), not events posted to the app's queue. That
    also ends their screen-lock failures.
- **Remove the code:** `MGMappings.swift`, the `MGDesign` target, and its entries in `Package.swift`,
  `Tools/test.json`, CLAUDE.md and AGENTS.md.
- **`DesignLint`** then covers every UI folder of the app with no `MGDesign` exception.
- **Status (2026-12-21), first part:** two pieces that need nothing else.
  - `ChatQuoting` is in `ChatKit` (`ChatQuoting.swift`, AppKit and Foundation only), unchanged: the count of chats on
    screen, `post`, and ⌘L's `replyToFocusedSelection`. `ChatMirror` and `SideMirror` no longer import `MGDesign`.
    `MGTextMenu`'s Reply with Selection reaches it through a `Quoting` the app passes to `install(quoting:)`;
    `MGTextReplying`, which nothing adopted since the code editor moved (phase 5), went with it, so ⌘L's branch for it
    went too.
  - `MGMappings.swift` (`SocketType.color`, `NodeSchema.tint`, `GraphGroup.tint`, `Preset.Category.hue`, SwiftUI
    colours nothing called) is deleted.
  - No test covered `ChatQuoting` (there is no ChatKit test target): `code.reply`'s checks in `--smoke-metalgraphics`
    (a chat on screen, the editor's selected line quoted) cover it.

**Status (2026-12-21), the tree's chrome checks:** they moved from `SmokeChrome` into `--smoke-metalgraphics`
(`SmokeTreeChrome`, run first, on the fresh launch's workflow as `--smoke-chrome` did), driven through `act` on a
`LiveAutomation` of the app's windows instead of posted `NSEvent`s: right-click on the canvas, ↓ Return (Add Node…),
Esc and a click outside closing the menu, the viewer covering the canvas, the title bar's Results, a card's (Collapse
Node) and a wire's (Insert Reroute) menus and undo, F framing the graph, the window's alert (Save / Don't Save /
Cancel, a sheet on the window, Esc to Cancel, Don't Save, the welcome page after the last workflow, New Workflow ›
Blank), the save picker, and no system menu opening. Every assertion kept; two changed form: "context menus stay shut
under an alert" is now automation refusing the right click under the sheet (`window_blocked`) with no menu open, and
the menu checks also count the menu items open in the tree. Two library fixes made it pass with the app in the
background: MetalGraphics #221 (`act` makes the window it acts on key for its tree: a tree whose window is not key
ignored a canvas's right click) and #220 (for 6.3's fixture). It uses a `LiveAutomation` of its own: once
`AutomationHost.inProcess` has made one, every command's `settle` waits for the windows to go idle, which made the rest
of `--smoke-metalgraphics` three times slower and failed `media.play plays it`. The tree's checks add about 22 s to
`--smoke-metalgraphics` (97 s, against 75 s without them); `--smoke-chrome` is down to 9 s. `SmokeChrome` keeps
`MGDesign`'s tooltips and the menu in a popover, which go with it.

**Status (2026-12-21), `MGDesign` gone:** done, on 6.3–6.4's shell and 6.8's headless sessions.
- **No file imports SwiftUI or `MGDesign`.** The `MGDesign` target (19 files, its tokens, its copy of JetBrains Mono)
  is gone from `Package.swift` (`AIStudioAppCore`'s and `AIStudioSmoke`'s dependencies too); with it
  `scripts/sync-design-tokens.swift` and `design/metalgraphics/tokens.json`, which only made its tokens. The font the
  app bundles is the library's (`TextFont.registerBundledFonts`; `THIRD_PARTY_NOTICES.md` and the README point at its
  OFL text). It had no test target.
- **`MGTextMenu`** went with its install (`TextEditMenu`, called from the did-finish hook): the AppKit text views left
  (the terminal, a widget's page, `NSTextView`s) show AppKit's own context menu; the library's fields have theirs.
  Reply with Selection stays in Edit (⌘L, ChatKit's `ChatQuoting.replyToFocusedSelection`); AppKit's context menu
  has no such item.
- **`--smoke-chrome` is gone.** Everything it had left was `MGDesign`'s own (tooltips, a menu in a popover); its
  "no system menu opens" check already runs in `--smoke-metalgraphics` (`SmokeTreeChrome`). The flag, `SmokeChrome`,
  its hook and its lines in docs/Automation.md and the README went; nothing in `Tools/coverage.json` named it.
- **`DesignLintTests`** (`MGStudiosTests`, the library's `DesignLint`, replacing `CharacterSheetsTests`' MGStudios-only
  check) covers every UI folder with no exception: `MGSurfaces`, `MGChat`, `MGStudios`, `AIStudioApp`, `StudioAgent`,
  `ChatKit`, `Render3DViewport`. It found two lines, the Assets panel's play glyph (`.white` on the dark badge over a
  video frame), now kept with `// design:`.
- **Automated runs never write into the user's results** (a bug from before phase 6: `--smoke-media` and
  `--smoke-workflows` saved into, and cleared folders of, `~/Pictures/AIStudio`, and a live MCP session listed it).
  `AppModel.launchOutputDirectory`, the one place: every automated run (`--smoke-…`/`--perf-…`, `--export-presets`,
  a live or headless MCP session, the in-memory smoke suite) saves into its throwaway library's `outputs` folder, or
  the folder its own preferences suite names, never the user's preferences; and it doesn't save the folder. 6.8's
  headless-only temporary folder in `configureHeadless` went into it. The Studio agent's movie export (`~/Movies`)
  goes to the library's `exports` in an automated run. Checks: `--smoke-media` (refuses to run otherwise),
  `--smoke-workflows` and the in-memory suite's "the session is isolated" check that the folder is in the library;
  `~/Pictures/AIStudio` was listed (paths, sizes, dates) before and after every run here: unchanged.
- **Checks:**
  - `scripts/build-app.sh Debug`; `python3 Tools/test.py AIStudioAppTests MGStudiosTests MGSurfacesTests`: 184 XCTest +
    1 swift-testing (the in-memory smoke suite) pass, 63 s.
  - `python3 Tools/coverage.py`: 359 commands, 110 menu items, 0 gaps; `python3 Tools/menubar.py --check`: 0
    differences.
  - Smokes, each once: `metalgraphics` (95 s), `workflows`, `tokens`, `explorer`, `ui-self`, `ui`, `chat`,
    `prompt-chat`, `graph-helper`, `sessions`, `flow`, `git`, `agent`, `code-graph`, `characters`, `movie`,
    `object3d`, `object3d-agent`, `object3d-reach`, `prompt-engine-fake`, `welcome` pass. Run together with other
    sessions' builds (load 11–14), `metalgraphics` failed its Studio agent anchors (no frames from the movie
    pages), `explorer` its `open_page` screenshot and `sessions` its merge; each passed alone, and the last two
    pass on an origin/main build. `ui` passes one run in two: the others fail "AIStudio didn't come to the front"
    (an origin/main build passed the one run it had). `studio-agent` fails only "shot 4's card was scrolled into
    view" (screen locked, as before). `media` stops at its model-eviction check as an origin/main build does (no
    model installed), after its files landed in the library.
  - Live through MCP (`Tools/mcp_client.py`, live and headless): the output folder is `<library>/outputs` (an
    origin/main build's headless session: `AIStudio-output-<pid>`; live: the user's); live `audit` clean, `perf
    duration:1` idle (1.1 % CPU), `logs errors:true` empty. Headless at its default size, `audit` reports the
    main window's "None yet · ⌘↩ runs this workflow" cut at an ellipsis, as an origin/main build does.
  - Build times (Release, the machine shared with other sessions, load average 7–13): clean 398 s wall / 1,575 s
    CPU (`.build/xcode` emptied but `SourcePackages`; 372 s / 1,568 s after 6.4, 358 s / 1,453 s before 6.1);
    incremental 63 and 66 s after touching `AIStudioShell.swift` (56 s after 6.4), 35 and 31 s after one MGSurfaces
    file (29 s). A little slower, at about twice 6.4's load; not separated from it.

**6.6 The agent link** (the app; MetalGraphics' Agent app if needed)
- **Serve it:** `AgentCommandApp.serve(app: "AIStudio", toolServer: …, about: …, commands:
  { AIStudioAutomation.commands }, sourceRoot: …)` in `setup`, as the template does. Debug builds serve it at launch;
  release builds only with `METALGRAPHICS_AGENT_LINK=1`, never under XCTest.
- **Its chats** go in a folder of their own (`AgentCommandApp.prepare(chatsFolder: "AIStudioAgentChats")`), apart
  from AIStudio's own chats.
- **The Agent app launches AIStudio its own way:** `scripts/build-app.sh Debug`, then `build/AIStudio.app`, not
  `swift build` (SwiftPM can't compile MLX's shaders). That means `AgentAppModel.KnownApp` gets a build command and an
  executable path per app: a library PR.
- **Checks:**
  - `AgentLinkTests`-style: the link's `describe` lists AIStudio's commands;
  - live, the Agent app connects to a running AIStudio and runs `aistudio.inspect` and one `act`.

**Status (2026-12-21): 6.6 done.**
- Library (MetalGraphics #218): `AgentAppModel.KnownApp` has an optional `build` command and `executable` (relative
  to the app's folder); entries saved before decode as `swift build --product` and `.build/debug/<App>`.
  `Environment.siblingApps` lists AIStudio (`../AIStudio`: `scripts/build-app.sh Debug`, then
  `build/AIStudio.app/Contents/MacOS/AIStudio`) when its folder is there; a remembered entry from a worktree takes its
  command. `launch` and `app_relaunch` build with it; `agent.launchable` reports `build` and `executable`.
- The app: `AIStudioAgentLink.serveIfWanted()` (`Sources/AIStudioApp/MetalGraphics/AIStudioAgentLink.swift`), one
  call at did-finish-launching beside `AIStudioAutomation.enableIfRequested()`, for 6.4 to move into its hook.
  - `AgentCommandApp.serve(app: "AIStudio", toolServer: "aistudio", about:, commands: { AIStudioAutomation.commands },
    sourceRoot: AgentCommandApp.sourceRoot())`, after `prepare(chatsFolder: "AIStudioAgentChats")`.
  - Served by debug builds at launch; release builds with `METALGRAPHICS_AGENT_LINK=1`; off with `=0`. Never under
    XCTest, nor in an automated run (`ServerConnection.isAutomatedRun`, `--headless`) unless it sets `=1`.
  - `about:` names AIStudio, points at docs/Automation.md, says not to start paid or real work unasked, and to rebuild
    with `app_relaunch`: the host's `build` and `run_tests` tools run `swift build`, which can't compile MLX.
  - `AIStudioAppCore` depends on `MetalGraphicsAgent` and `MetalGraphicsAgentUI`.
- Checks:
  - `--smoke-metalgraphics` gains `checkAgentLink` (no AIStudio test target links the app module): a smoke run
    serves none; the serve rule's eight cases; the host answered in process (`AIStudioAgentLink.request`): describe
    (AIStudio, tool server `aistudio`, 22 tools), `app_commands` lists all 354 commands, `app_command
    aistudio.inspect` answers.
  - Live: an MCP live session with `METALGRAPHICS_AGENT_LINK=1` and a temporary `METALGRAPHICS_CHAT_DIRECTORY`
    served the link. Over its socket: `agent.host.describe`; `app_commands` (354); `app_command aistudio.inspect`
    (1 ms); `ui_act` click "New Tab" (1 tab, then 2). The Agent app, launched headless, answered `agent.connect
    {app: "AIStudio"}` and `agent.status` connected (22 tools), then disconnected. `audit` clean, `perf` idle (0.3 %
    CPU), `logs` no errors.
  - Coverage: 354 commands, 0 gaps. Incremental build of the change: about 1 min.
  - Not run: a Claude turn in the Agent app driving AIStudio (it would be a paid model call), and the Agent app
    building and launching AIStudio itself (that launch uses the user's real library).

**6.7 The `ui_*` tools and the Studio agent on in-process automation**
- **AIStudio's own windows.** Today the `ui_*` tools refuse AIStudio itself, and the accessibility API sees nothing
  in a copy of it. Instead:
  - the chat's agent drives AIStudio's own windows through `AgentUITools` (`ui_inspect`, `ui_act`, `ui_wait`,
    `ui_capture`, `ui_audit`);
  - it refuses inside its own chat's surface, and the Quit, Close and Hide menus (`AgentUITools.Refusals`), as the
    Storybook's agent does;
  - it asks permission once per chat, as for another app.
- **Another MetalGraphics app** (a second AIStudio, the Renderer) is driven through its automation session when it
  serves one: discovery folder, then `inspect` and `act` by label. Otherwise it uses accessibility, as today.
- **The Studio agent's fallback tools** (`StudioFallbackTools`: `app_click`, `app_key`, `app_scroll`, `app_type`, posting
  `NSEvent`s at `ScreenAnchors` frames) act through `AutomationHost` on the tree by anchor or label:
  - the same names and arguments;
  - nothing posted to the app's queue, so they work in the background and with the screen locked;
  - the smoke check's "app_click clicked the Assets tab" and "shot 4's card was scrolled into view" then pass in
    every environment;
  - the overlay's actor still flies to the anchor first.
- **Checks:** `--smoke-ui` (other apps, accessibility), `--smoke-studio-agent`, and a new `--smoke-ui-self` (the
  chat's agent on AIStudio's own window: a refusal inside the chat, an `act` on the canvas).

**Status (2026-12-21):** 6.7 done.
- Library first (MetalGraphics #219): automation's `act` takes `count` with a click (a double or triple click, live and
  headless; the MCP server's `act` and `ui_act` pass it). Every click carried click count 1 before, so nothing that
  needs a double click was reachable through automation.
- **AIStudio's own windows.** The `ui_*` tools keep their names and arguments; a driver is picked per app by
  `UIAutomationRouting` (`ToolContext.automation`, set from `ChatsModel.uiAutomation`, which the app fills with
  `UIAutomationRouter`, `Sources/AIStudioApp/MetalGraphics`):
  - AIStudio itself (its name or pid; a running copy still wins the name) through `AutomationUIDriver` (`Sources/Agent`,
    Foundation only, on automation's `windows`, `inspect`, `act`, `capture` as JSON) over `AutomationHost.inProcess`.
    `ui_elements` lists each window and its labelled controls with short ids, a control's hit area and text folded;
    `ui_screenshot` is `capture`; clicks (`count`, `button`, modifiers), typing, keys, scrolls and drags are `act`s, and
    each answer ends with the act's `changes` in a sentence. `ui_record` stays ScreenCaptureKit's.
  - The refusals, on every act: `ChatSurface` (every chat's surface, so the asking chat's transcript, composer, Send
    and Stop, its cards and what they present) and `UIControlPillView`, and the Quit, Close, Hide and Minimize menu
    keys. Automation refuses by element type, so every chat is refused, not only the asking one: the stricter guard.
  - The permission is asked once per chat for AIStudio, as for another app (`ToolPreview.app`, its bundle id);
    `UIPolicy.refusal` still refuses this process when no router drives it.
- **Another MetalGraphics app** serving an automation session (found by pid in automation's discovery folder) goes
  through the same driver over the session's socket; any other app through accessibility, as before. `ui_apps` says
  which.
- **The Studio agent's fallback** (`app_look`, `app_click`, `app_type`, `app_key`, `app_scroll`: same names and
  arguments) acts on the main window's tree (`act` at the anchor's point, or by a control's label; the picture from
  `capture`), after the overlay's pointer flies there. Nothing is posted to the event queue. Before the pointer goes to
  a card below the fold, `StudioController.settle` asks the window for frames until the card is in view and still: a
  covered window or a locked screen draws none of its own, which is what failed "shot 4's card was scrolled into view".
- **Checks:**
  - `python3 Tools/test.py AgentTests UIControlTests`: 400 tests pass, the new `UIToolsRoutingTests` (routing, the
    copy winning the name, refused without a router, asked once per chat) and `AutomationUIDriverTests` (ids and
    folding, the act requests with their refusals, screenshot pixels to points, a refusal's message, the changes
    sentence) among them. `LoopFeatureTests.parallelSubagents` (a 0.6 s wall-clock bound) failed once at 0.62 s
    under load and passed on the rerun.
  - The new `--smoke-ui-self` (no server, about 6 s) passes: `ui_apps`, `ui_elements`, `ui_screenshot`, a click on the
    canvas selecting the Sampler's card, a click on the chat's Attach button, typing into its focused composer and
    ⌘H refused, then a second, isolated AIStudio serving a live session listed, read and clicked through its socket.
  - `--smoke-studio-agent` passes (three runs of the last build). In the same session, with AIStudio in the
    background, `origin/main`'s build failed "app_click clicked the Assets tab" twice; this build's `app_click`
    passed every time.
  - `--smoke-ui` (another app through accessibility), `--smoke-metalgraphics`, `--smoke-agent`, `--smoke-chat` pass;
    coverage 354 commands, 0 gaps; live through MCP: `audit` clean, `perf` idle, `logs errors` empty.
  - Found on the way: an automation session restored the app's saved window state, shared by every run of the
    bundle id, so after a run that quit with no window MCP's `launch` found none ("App did not publish an automation
    session"; `origin/main`'s build too). Automation sessions now ignore saved window state as smoke runs do (one line
    in `AIStudioApp.swift`).

**6.8 Headless sessions and the app graph**
- **Headless:**
  - `AutomationHost.runHeadlessIfRequested` with an `AutomationApp` of the four scenes, so MCP can `launch`
    AIStudio headless (offscreen Metal, synthetic input, the fake clock) as it does the library's apps;
  - the smoke checks can then run in memory in XCTest (`SmokeTests`) as well as by launch argument.
  - What the model starts at launch (the local server, MLX, the LLM client) must stay off in a headless session, as
    it is in an automated run. Measure the launch.
- **App graph:** providers for the workflows (tabs, nodes, results), the chats, and the studios' documents, so the
  Agent app's agent can query AIStudio as it does the Storybook. `AgentCommandHost` says "This app has no app graph"
  until then.

**Status (2026-12-21), settle after `inProcess`:** real, and fixed in the library (MetalGraphics #224). Once
`AutomationHost.inProcess` had made its `LiveAutomation` (a `ui_*` tool on AIStudio, the Studio agent's fallback, a
smoke check), it was the process's live backend for good, so every later `AutomationHost.settle()` of AIStudio's
commands (29 call sites) waited for every window to go idle, up to 2 s each: a playing video never is. The backend
`inProcess` makes now serves only while one of its requests runs; `settle()` outside them is what it was before.
`SmokeTreeChrome` acts through `AutomationHost.inProcess` again instead of a `LiveAutomation` of its own. Measured
back to back under the same load: `--smoke-metalgraphics` 139 s through `inProcess`, 139 s with its own backend, and
`media.play plays it` passes.

**Status (2026-12-21), the app graph:** done.
- Library first (MetalGraphics #225): `AgentCommandHost` takes an app's graph providers (`AgentCommandApp.serve(…,
  graph:)`, `installGraph(_:session:)`) and adds the session's chats, app events and the windows; the `graph_*` tools
  and the per-turn `<graph>` block then answer, over the link too.
- `AIStudioGraph` (a new target, Foundation and `AppGraph` only): `AIStudioGraphContent` makes the nodes and links
  from plain snapshots: the open workflows (`mg://workflow/<tab>`, each node with its type and run status, the wires
  as `feeds`, the outputs on screen), the history's newest 200 results (`made` by the open workflow of the same name),
  AIStudio's own chats (`mg://conversation/<id>`, `talks_as` their characters, `shapes` their 3D object), the saved
  characters, the open movies with their scenes and cast, the open 3D objects (`has_chat`).
- Three providers in the app (`AIStudioGraph.swift`: workflows, chats, studios) read the models into snapshots; a
  provider's stamp is its snapshot, so an unchanged model is not built again. Pull-only, nothing per frame.
- The link's host has the graph (the Agent app's `graph_*` tools answer for AIStudio; its prompt names them), and the
  `appgraph.query`, `appgraph.explain`, `appgraph.path`, `appgraph.report`, `appgraph.inspect` commands read it with
  the windows' controls (the library's `graph.*` app-graph commands renamed: `graph.*` are the canvas's).
- Checks:
  - `AIStudioGraphTests` (4: every document a node with its links; query, explain, path and report; an unchanged
    model not read again and a change seen; the history cut at its limit): pass.
  - `--smoke-metalgraphics` gains `checkAppGraph` (every `appgraph.*` command on the open workflow, a rename seen, a
    new chat, movie and 3D object read, the link's `graph_query` and per-turn block): passes, 98 s.
  - Coverage: 359 commands, 0 gaps.
  - Live through MCP (an isolated session): `appgraph.inspect` 23 ms for 184 nodes (6 workflow nodes, 100 results,
    68 window elements), again 21 ms (the windows are read every time; AIStudio's providers were not), `appgraph.query
    Sampler` 22 ms, `appgraph.report` 14 ms; after `tabs.new` 42 ms. `audit` clean, `perf duration:1` idle (0.9 %
    CPU), `logs errors` empty.
  - Not run: a Claude turn in the Agent app using the graph (a paid model call); the link's graph is checked in
    process (`agent.host.graphTool`, `agent.host.graphSummary`), as `checkAgentLink` does.
  - Found: an isolated session's output folder is still the user's real one (`~/Pictures/AIStudio`; the library is a
    temporary one), so the history, and so the graph's results, list the user's real result files (read only).

**Status (2026-12-21), headless sessions:** done, on 6.4's shell.
- `AIStudioShell.automation` (an `AutomationApp` of the four scenes, every command, the menu bar) and, first in
  `run()`, `AutomationHost.runHeadlessIfRequested(automation)`: MCP's `launch` with the built
  `build/AIStudio.app/Contents/MacOS/AIStudio` and `mode: "headless"` (now the default) serves the scenes offscreen,
  with synthetic input and the fake clock. No library change: `launch` takes the executable as given; only
  `build: true` (SwiftPM) can't build the app.
- `configureHeadless` is what a session starts from: `willFinishLaunching`'s text defaults and `setup` (the model,
  `Bridges.install`, the appearance; no legacy migration). It marks the process an automated run
  (`METALGRAPHICS_AUTOMATION_MODE`, which `AppModel`, `ChatsModel` and the servers read: a throwaway library, chats and
  server settings, no tokens kept) and starts nothing beside the app: no local server, no model loaded at launch, no
  language models' client, no agent link, no launch hooks. Its output folder is a temporary one when the session's
  preferences name none (the gap found with the app graph, closed for headless; live sessions keep it).
- A headless window has no AppKit window, so `SceneWindows.watch` calls `opened(nil, nil)` for it: what a window's
  opening starts (the bridges' mirrors, the Models and Prompt Builder windows' open state) still runs.
- Launch to first `inspect`, warm: 0.33 s headless, 0.39 s live (three runs each); the first launch after a build
  2.3 s.
- **In memory:** `AppModel`'s init proved cheap and safe in a test process once the run is an automated one. The
  smoke suite `AIStudioSmoke` (`Sources/AIStudioSmokeChecks`, on `MetalGraphicsSmoke`) runs in
  `AIStudioAppTests.SmokeTests` through `InProcessSmoke`, each check on a new copy: `--smoke-metalgraphics`'s
  scenario through commands and labels (one workflow at launch, the session isolated, tabs, a click on the tab
  strip's +, Settings on each tab, the preset gallery, the Models window, the app graph, `state.save` and
  `state.restore`, idle) and the library's three (fresh copy, idle, audit): 13 checks, about 20 s with the build
  cached. The full `--smoke-metalgraphics` and the other launch-argument runs stay: they check the real windows'
  AppKit side, every bridge's commands and the studios' work.
- Coverage launches headless now: as complete (359 commands, 110 menu items, 0 gaps) and a little faster (7.2 s
  against 7.7–8.1 s live, two runs each).

**6.9 What is left**
- **Docs:**
  - README, CLAUDE.md, AGENTS.md, `docs/Automation.md` and the app-control skill: no SwiftUI shell; the menu bar
    through `native`; the agent link; headless launch;
  - this plan's status, and the decisions at the top marked done;
  - `MetalGraphics/docs/ConsumerProjectsPlan.md` gains AIStudio as an app on the library.
- **`python3 Tools/test-consumers.py`** in MetalGraphics builds and tests AIStudio too: it is the largest app on the
  library.
- **The Done-when check below,** with the whole suite and every smoke check once.
- **6.9 status (2026-12-21), the consumer check:** done, MetalGraphics #226 and AIStudio #366. The library's
  `python3 Tools/test-consumers.py` finds AIStudio (its manifest reads `METALGRAPHICS_PATH`; one folder per
  repository, so the worktrees beside it are left out) and runs `Tools/consumer.json`'s steps instead of its defaults:
  `scripts/build-app.sh Debug`; `Tools/test.py` on the six targets that use the library (`MGSurfacesTests`,
  `MGChatTests`, `MGStudiosTests`, `AIStudioAppTests` with the smoke suite in memory, `AIStudioGraphTests`,
  `Render3DViewportTests`: 269 tests); `--smoke-metalgraphics` through the new `Tools/smoke.py` (`smokes.sh`'s
  isolation in the repo: a preferences suite and a library of its own per check, a timeout, the log kept on failure);
  `Tools/menubar.py --check`; the coverage check. It checks `origin/main` (fetched), not the main checkout's working
  tree, in a copy kept in `~/Library/Caches/MetalGraphics/consumers/AIStudio`: each run rewrites only the files
  whose content changed; the first clones the checkout's `.build` (`cp -c -R`) and drops its module caches and
  precompiled headers. `METALGRAPHICS_PATH` points at a link named `MetalGraphics` beside the copy, so a library
  worktree builds as `metalgraphics` too. `--from AIStudio=<folder>` checks a working tree instead (this repo's
  CLAUDE.md row for `Tools/consumer.json`).
  - Times: cold (no `.build` at all) 710 s (build 253 s, tests 311 s with 267 s of it the test build, smoke 125 s,
    menu bar 12 s, coverage 7 s); warm, nothing changed, 166 s (build 13 s, tests 41 s, smoke 98 s, menu bar 7 s,
    coverage 7 s); after switching to another library checkout (the link's target changes: the library and what uses it rebuild) 380 s (build 139 s, tests 128 s).

**Done when:**
- no file in AIStudio imports SwiftUI, and the `MGDesign` module is gone;
- the app runs on `RetainedApplication.run`, its four scenes restoring as today;
- the menu bar matches `Tests/Fixtures/menubar.json` (titles, shortcuts, order, enabled and checked), and the coverage
  check ignores only Help ▸ AIStudio Help and AppKit's own items;
- the Agent app connects to a running AIStudio and drives it;
- the chat's agent drives AIStudio's own windows through automation, refusing inside its own chat;
- `--smoke-studio-agent` and the tree's chrome checks pass with the screen locked;
- MCP launches AIStudio headless, and the smoke checks run in memory;
- clean and incremental build times are no worse than today (measured before 6.1);
- the app goes idle at rest, and the chat, editor and canvas timings of phases 4 and 5 are no slower.

- Phase 6's "Done when", item by item (2026-12-21, on `main` after #367):
  - No SwiftUI, no `MGDesign`: done (6.5, #367). No file in `Sources`, `Tests` or `Packages` imports SwiftUI; the
    `MGDesign` target is gone, and only two comments name it.
  - On `RetainedApplication.run` with four scenes restoring: done (6.4, #364). `main`, `models` and `prompt-builder`
    come back from `state save`; `settings` is never restored, as the system's settings windows aren't. Not checked: a
    first launch over a session saved by a pre-6.4 build (it would read the user's real servers); the session code
    did not change, and `--smoke-workflows`' restored-session checks pass.
  - The menu bar matches `Tests/Fixtures/menubar.json`: done (6.3, #358 and #364). `Tools/menubar.py --check` reports
    no difference in the empty, workflow and chat states (re-recorded once in #364, for AppKit's Enter Full Screen
    and the separator before it, and SwiftUI's hidden Help ▸ Toggle Sidebar gone). Coverage maps every item but
    AppKit's own and Help ▸ AIStudio Help: the app menu's Settings… maps to `settings.open` (this PR), so the
    `{app} > *` ignore now covers only About, Services, Hide and Quit.
  - The Agent app connects and drives: done (6.6, #357; MetalGraphics #218). Checked over the link's protocol and with
    `agent.connect` from a headless Agent app. A real Claude turn since (2026-12-21, Haiku, on an isolated app): five
    tool calls (`aistudio.inspect`, `window.panel`, `nodes.add`, `aistudio.inspect`, `ui_inspect`), all succeeded, and
    the node it added made the tab dirty in the app.
  - The chat's agent drives AIStudio's own windows and refuses inside its chat: done (6.7, #360); `--smoke-ui-self`
    passes. Refusals are by element type, so every chat's surface is refused, not only the asking chat's.
  - `--smoke-studio-agent` and the tree's chrome checks with the screen locked: done as far as checked. Both act
    through automation now (#360, #361; MetalGraphics #221), nothing posted to the app's queue; they passed with the
    app in the background, where origin/main's build failed. The last runs (2 of 2 `--smoke-studio-agent`) were made
    with the screen unlocked; no run was confirmed on a locked screen.
    Run on a locked screen since (2026-12-21): "shot 4's card was scrolled into view" still failed, every time. The
    window had been given a smaller size and not laid out at it, so the page took the card to be in view by its old
    layout and didn't scroll. `StudioController.settle` now lays the window out before it decides. The tree's chrome
    checks passed; 17 other checks of `--smoke-metalgraphics` failed, all waiting for frames a locked window doesn't
    draw: they ask for them now (`layOutWhileHidden`), and two of the 3D viewport's are skipped with a note (it draws
    nothing then). `studio-agent`, `metalgraphics` and `ui-self` pass locked.
  - Headless MCP launch and the smoke checks in memory: done (6.8, #365): 0.33 s to the first `inspect`;
    `AIStudioAppTests.SmokeTests` runs `--smoke-metalgraphics`' scenario in memory; coverage launches headless.
  - Build times: about the same. Release, `.build/xcode` emptied but its packages: 358 s wall / 1,453 s CPU before
    6.1, 372 s / 1,568 s after 6.4, 398 s / 1,575 s after 6.5 (load 7–13, against about 4 before); incremental after
    one `AIStudioApp` file 57 s → 56–66 s, after one MGSurfaces file 29 s → 29–35 s. The CPU time is up 8%; the wall
    time is within what the load explains, not measured on a quiet machine.
  - Idle, and timings no slower: done. `perf duration:1` idle in each scene (0.2–1.1% CPU). `--perf-chats`, Release,
    the pre-6.1 build and `main` taken in turn: switch 1–2 ms both; open a chat not used lately 19–35 ms median both;
    scroll median 0–2 ms, p95 4–11 ms, no step over 16 ms, both; `--perf-stream` 80/80 updates with the end in view
    and 0 pt moved after scrolling up. The editor's and canvas's numbers of phases 4 and 5 were measured on their
    trees, which the shell's change doesn't touch.
  - The whole suite once: `python3 Tools/test.py` passes, 284 XCTest and 1,522 swift-testing tests (174 s). Every
    smoke check once on 6.5's final build (#367): 21 pass; `media` stops at its model-eviction check with no model
    installed, as on origin/main; `ui` fails "AIStudio didn't come to the front" about one run in two (the
    accessibility path, unchanged). Both fixed since: macOS refuses `NSRunningApplication.activate()` from an app that
    isn't in front about every other time (3 of 6 measured), so `UIDriver` sets the app's accessibility "frontmost"
    attribute (6 of 6), and `--smoke-ui` ends with two fixtures brought to the front in turn (5 runs of 5 pass);
    `--smoke-media` puts a stand-in through the model cache when no image model is installed, and passes.
    `python3 Tools/test-consumers.py` in MetalGraphics passes with AIStudio (627 s).

**Risks:**
- **The menu bar is the app's most-used surface after the canvas.** A missed shortcut or a wrong enabled state is
  felt at once. The fixture comparison of 6.3 is the guard; run it in both states.
- **Lifecycle order.** SwiftUI made the bridges when the main window appeared. With `run`, they are made in `setup`,
  before any window. A bridge that reads a window, or the launch hooks' `waitForModel`, may assume the old order.
  Smoke every launch-argument hook (`--open`, `--install-links`, `--export-presets`) after 6.4.
- **Restored windows.** `MetalApplication` restores windows by scene id. AIStudio's own session (tabs, chats) is
  separate. A first launch after the switch must not lose the user's open tabs: test with a saved session from today.
  Tested 2026-12-21: #363's build (the last on SwiftUI's shell) saved a session (four tabs, one saved with unsaved
  changes and one never saved, a chat with a message, a movie, the panels' state), quit and, in a second run, killed; `main`
  opened it with the same tabs, drafts, front tab, chat, movie and panels, and left the files unchanged. The main
  window's own size and place aren't carried over (SwiftUI kept them under a key the library doesn't read): it opens
  once at its default size, then remembers.
- **Driving its own windows.** An agent acting on the app it runs in can press its own Send or Stop. The refusals and
  the per-chat permission are the guard; `--smoke-ui-self` checks both.
- **Headless launch cost.** `AppModel`'s init touches the library, stores and servers. If a headless session can't be
  made cheap, 6.8's in-memory smoke checks stay launch-argument runs, and that is named.
- **Size.** About 1.3k lines of shell and 4.3k of `MGDesign` go. The new code is the library's app support
  (6.1, the largest library change of the phase), the menu bar (about 400 lines), and the agent and automation
  wiring (6.6–6.8).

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

Run 2026-12-19 in a throwaway package, `MGEmbedSpike`, checked by hand with real mouse and keyboard input. It was
never committed, and was deleted on 2026-12-21, once the app had no SwiftUI left to embed in: what follows is its only
record.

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
