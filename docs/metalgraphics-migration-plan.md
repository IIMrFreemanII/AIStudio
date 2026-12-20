# Moving AIStudio's UI to MetalGraphics — plan

Status: planned 2026-12-19. Phases 0 to 3 are done (each phase's status is under it; for phase 0, §0 Spike results,
at the end). Headless sessions wait for the app's windows to move. Phase 4, the workflow editor, is planned step by
step (2026-12-20).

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
- **Anchors:** the tree's frames feed `MGTestAnchors` for the Studio agent, `results-button` and `generate-button`
  included.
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

`ChatKit` on the library's chat components (grown in MetalGraphics where generic, kept in AIStudio where not:
coding-chat panes, git, flows), with terminal, web and file panes on `NativeView` and the code editor on `TextEditor`.
Then `StudioAgent`, `MovieStudio`, `Characters`, `Objects3D` (the 3D viewer as a `RenderViewport` over `Render3D`),
and `PromptStudio` (the Prompt Builder window and sheet).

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
