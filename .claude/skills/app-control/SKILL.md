---
name: app-control
description: Drive and check AIStudio through MCP. Use to launch the app live through MetalGraphics automation, call its commands (aistudio.inspect, tabs.*, chat.*, settings.*, …), act on and inspect its MetalGraphics windows (the main window, Settings, the Models and Prompt Builder windows, the Studio agent's panel), take captures, or check it goes idle.
---

# Driving AIStudio

AIStudio's windows are MetalGraphics trees (`docs/metalgraphics-migration-plan.md`), and the app runs on the library's
`RetainedApplication.run` (`AIStudioShell`: scenes `main`, `models`, `prompt-builder`, `settings`; an AppKit menu bar
on the library's menus). The library's own `app-control` skill (from the
`metalgraphics` plugin) covers the MCP tools; this page is what differs here. Commands, labels and limits:
`docs/Automation.md`.

## Launch

1. Build: `scripts/build-app.sh Debug` (unsandboxed). Not `launch` with `build: true`: SwiftPM cannot compile MLX's
   shaders, so the app builds with `xcodebuild`.
2. `launch` with `executable: <repo>/build/AIStudio.app/Contents/MacOS/AIStudio`: headless by default (offscreen,
   the fake clock, about 0.35 s to the first `inspect`; nothing started beside the app), or `mode: "live"` for real
   windows (native menus opening, file panels, real events, AVKit).
3. The session is isolated (throwaway library; every setting in its own preferences suite) and opens the main
   window.
4. After a code change: rebuild with the script, `session_close`, `launch` again (`relaunch` would try `swift build`).
5. While iterating, `launch` with `hotReload: true` instead: every saved Swift file and shader is then in the running
   session in a few seconds, with no rebuild (`CLAUDE.md` ▸ Hot reload).

## Drive

- **State and setup through commands:** `aistudio.inspect` (tabs, `activeTab`, `revision`), `tabs.new`,
  `tabs.select {id}`, `state.save`/`state.restore`.
- **The Settings window** is one tree (scene `settings`): its tab bar (`Settings tab`: `General`, `Coding Agent`) over
  the two tabs; `settings.open {tab: general|agent}` shows the window on that tab, `settings.inspect`'s `tab` says which.
- **Settings ▸ General** (MetalGraphics, scene `settings`): `settings.inspect`,
  `settings.set {key, value}`, `settings.chooseFolder {folder, path}` (no folder panel), `settings.addStyle`,
  `settings.editStyle {index, name, template}`, `settings.removeStyle {index}`, `settings.restoreStyles`. Its controls
  and buttons are found by their labels (docs/Automation.md ▸ Labels). **Settings ▸ Coding Agent** (MetalGraphics, scene
  `settings`, the second tab): `settings.agent.inspect`, `settings.agent.set {key, value[, id]}` (switches, fields, a skill's,
  an MCP server's or a schedule's switch), `settings.agent.press {action}` (Tool Use and its filters and Clear, the
  Studio memory sheet, Delete on a schedule). No command saves a key; Install graphify, Reconnect and Trust (they run
  programs) refuse: check them only that way.
- **Models window** (MetalGraphics, scene `models`): `models.open`, `models.inspect`; the catalog's
  `models.download {id}` (the sheet; fetches the file list), `models.startDownload {accept}`, `models.stop`,
  `models.use`, `models.trash` (the dialog); the folders' `models.addFolder`/`removeFolder`/`useFolder {path}`; the
  library's `models.library {id, action}` (an Actions menu command, as `models.inspect` lists it), `models.rename
  {id, title}`; `models.addFromLink {kind}` and `models.addFile {path}` open the Add sheet (MetalGraphics, shared with the main
  window's LoRA rows: `libraryAdd.inspect`, `libraryAdd.set {link, name, family, targets}`, `libraryAdd.lookUp`,
  `libraryAdd.add`, `libraryAdd.cancel`; never `libraryAdd.add` unasked: it downloads); `models.dismiss`
  closes any sheet. Generate ▸ Load Model Now is `models.load` (reads the image model into memory, gigabytes: only
  when the user asks; checked only where it refuses, no model chosen or one not on disk) and Unload Models is
  `models.unload` (frees them; both return `status`, `loading`, `loaded`). Never `models.startDownload` or press `Move to Trash` unasked: they download gigabytes or trash
  the user's models. The tokens have no commands.
- **Servers panel** (MetalGraphics, scene `main`, in the rail): `servers.open` opens the rail on it;
  `servers.inspect`, `servers.show {tab}` (the Servers / Language Models switch, while a GPU server is saved),
  `servers.refresh`, `servers.target {id}` (`local` is This Mac), `servers.check {id}`, `servers.dashboard {id}`
  (returns the URL, opens nothing when automated), `servers.functions {id, open}`, and the editor: `servers.add
  {kind}`, `servers.edit {id}`, `servers.editor {kind, name, url}`, `servers.test`, `servers.save`,
  `servers.dismiss`; `servers.remove {id}`. The editor is a window of its own (scene `presentation`): its fields are
  found by their prompts (docs/Automation.md ▸ Labels). A token is typed into its secure field only, never through a
  command, so a new server can't be saved by commands alone. Never `servers.remove` a server the user saved unasked.
- **Language models** (MetalGraphics, scene `main`: the Servers panel's Language Models tab, and the two sheets the
  window presents, scene `presentation`): `llm.inspect`, `llm.add {server, link, name, id, file, projector, quant, gpu,
  context}` (Add a Model from a Link, its fields; `file`/`projector` stand for the open panel), `llm.lookUp`,
  `llm.install`, `llm.settings {server, model, context, gpu, loadFormat, fallbacks, snapshot, mtp, save}` (GPUs and
  Context…, then Save or `"restart"`), `llm.close`, `llm.chat {server, model, new}`, `llm.start`/`llm.stop {server,
  model}`, `llm.macCopy {server, model, action}`, `llm.remove {server, model}` (asks first), `llm.dismissError`. Never
  run `llm.install`, `llm.start`, `llm.macCopy` or answer Remove unasked: they download, bill a GPU, convert on the
  server or delete its weights. Look Up and the settings' plan only ask.
- **Queue panel** (MetalGraphics, scene `main`, in the rail): `queue.open`, `queue.inspect`, `queue.clearFinished`,
  `queue.cancelAll`, `queue.cancel {id}` (a running job, or an XY plot's cells left), `queue.remove {id}`,
  `queue.move {from, to}` (a drag's arguments; refused with an XY plot queued). Queuing a job is `queue.add`
  (Generate ▸ Queue Workflow, ⌘↩, the toolbar's Generate): it starts a generation, so only on a run the user means;
  checks call it only where it refuses (a workflow with no nodes, or one that doesn't validate). Never `queue.cancelAll` or cancel a job the user started unasked.
- **Node Library** (MetalGraphics, scene `main`, in the rail): `nodes.open`, `nodes.inspect`, `nodes.search {query}`,
  `nodes.add {type}` (a click: at the centre of the graph). Dropping a node where it should go is a drag onto the
  graph editor (`editor.drop`, or real input).
- **The main window** (MetalGraphics, scene `main`): one tree, the title bar row included (its toolbar's buttons by
  label: `Sidebar`, `Studio Agent`, `Cancel`, `XY Plot`, `Generate`, `Results`, `Graph Helper`, `Inspector`; the run
  target and the memory gauge are menus titled with their values); `window.inspect`,
  `window.sidebar {open}`, `window.panel {panel}`, `window.home`, `window.showOpenItem {by | last | index | title}` (with `index` or `title`, Window ▸ an open item, ⌘1–⌘9), `window.show` (Window ▸ AIStudio: the main window forward), `window.toggle {what, on}`, `window.resize {column, to}`.
  AppKit content owned by a model (web pages, widgets, the terminal, PDF, Quick Look, video) is a `NativeView`:
  automation sees the element, not its content.
- **The welcome page** (MetalGraphics, scene `main`, in front with nothing open): `welcome.inspect`,
  `welcome.ask {text}` (the Studio Agent: needs a language model), `welcome.start {kind}`, `welcome.showAll {panel}`,
  `welcome.open {id}`, `welcome.made {index|file}`, `welcome.reload`; its controls by label (the idea box's prompt,
  `Ask the Studio Agent`, the start cards' titles, `Show All <column>`, each recent's and tile's title).
- **Sessions** (MetalGraphics, scene `main`, in the rail): `sessions.open`, `sessions.inspect`, `sessions.search
  {query}`, `sessions.toggle {group}`, `sessions.new {kind, project}`, `sessions.select {id}`, `sessions.rename {id,
  title}`, `sessions.pin`/`sessions.archive {id, on}`, `sessions.fork {id}`, `sessions.stop {id}`, `sessions.delete
  {id}` (asks first); its controls by label (`New session`, `More`, `Search sessions`, a session's title as a
  `ListRow`, `Pin`, `Archive`).
- **Alerts and the file picker** (MetalGraphics, sheets on scene `main`): model code's alerts are the window's
  (`alert.inspect`, `alert.choose {button}`); File ▸ Open… and Save As… and the inspector's Choose… open the in-app
  picker (`file.open`, `file.saveAs {id}`, `filePicker.inspect|root|folder|select|name|newFolder|choose|cancel`). Save
  As writes only into the session's library; Browse in Finder… is the system's panel (`native`).
- **Chat** (MetalGraphics, scene `main`; the Studio panel's chat too, in its panel):
  `chat.inspect {id}`, `chat.new {kind, project}`, `chat.open {id}`, `chat.close {id}`, `chat.compose {text, append,
  attachments, mode, effort}`, `chat.send` (only on a fake backend), `chat.stop`, `chat.answer {permission | answers |
  skip | plan, note}`, `chat.steps {on}`, `chat.find {text}`, `chat.scroll {to | row | by}`, `chat.copy {turn}`,
  `chat.viewer.open {path | index}`, `chat.viewer.step {by}`, `chat.viewer.close`; a live widget's card: `widget.inspect`,
  `widget.expand|reload|copy|close {id}`, `widget.save {id, path}` (its buttons `Expand`, `Reload`, `Copy HTML`, `Save`);
  the UI-control pill (scene `ui-control`): `uiControl.inspect`, `uiControl.show {app}` (for a check: Stop only hides it), `uiControl.stop`; the library's `transcript.*` on
  `Transcript <id>`. Controls by label: the field `Message`, `Send`, `Stop`, `Attach Files`, a step's header, `Allow`,
  `Deny`, the plan's buttons, a reply's `Copy`, a prompt chat's `Prompt Chat Record` and its cost card's `Run`/`Cancel`,
  the viewer's `Make 3D`, `Open as 3D Object`, `Go to Source`, `Close`; `chat.inspect` says `bar`, `gate`, `card`. The
  3D object's chat is a surface of its own (scene `chat-<id>`) (docs/Automation.md ▸ Chat).
- **Side panel** (MetalGraphics, a coding chat's right edge in scene `main`): `side.inspect`, `side.show {pane,
  toggle}` (the View menu's Side Panel, Files, Changes, Plans, Browser, Terminal with `toggle`), `side.width {width}`,
  `files.reveal {path, filter, collapse}`, `files.open {path, line, pin}`, `files.preview {markdown, expanded, close}`,
  `changes.inspect`, `changes.diff {path, scope}`, `plans.inspect {select}`, `web.open {url}` (local files and
  about:blank in checks), `web.back`, `web.forward`, `web.reload`, `terminal.inspect {lines}` (read only),
  `code.open {path, line}`, `code.inspect {text}`, `code.edit {text | find, replace | insert, line, column}`,
  `code.save`, `code.reply` (Edit ▸ Reply with Selection, ⌘L, the header's Reply: the editor's selected lines into the
  quote bar of the chat in front; refused with none selected or the editor off screen) (`code.inspect`'s `document` is the window's editor: `inSync`, `styledLines`, `folds`). Commit, push and Create Pull Request only where they refuse, on a repository the check makes. Controls
  by label: the rail's buttons (`Changes, 3`, `Hide the Side Panel`), `Filter files`, the tree's rows, `Widen`,
  `Expand`, `Reply`, `Commit message`, `Draft`, `Commit`, `Create Pull Request…`, `Approve`, `Keep Planning`,
  `Enter a web address`, `Back`, `New Terminal`, `Add to Chat`; the code editor `Editor` (a `TextEditor`; ⌘F, ⌘L, its
  menu's `Reply to Lines …`, `Copy Path and Lines …`); the native views `Web page`, `Terminal`,
  `PDF`, `Quick Look`; the chat's sheets `Create Pull Request`, `Memory`, `Scheduled Prompts` (docs/Automation.md ▸
  Side panel).
- **Characters** (MetalGraphics sheets: the gallery over scene `main`, the editor, creator and memory sheet over it, each
  a `presentation` window): `characters.inspect`, `characters.gallery {open}` (File ▸ New Character Chat…),
  `characters.new {template}`, `characters.open {id}`, `characters.chat {id}`, `characters.group {pick, start,
  cancel}`, `characters.edit {fields, traits, section, checkIn, variant, addLoRA, removeLoRA, save|cancel}`,
  `characters.create {step, surprise, write, stop}`, `characters.portrait {action}`, `characters.voice {action}`,
  `characters.training {action}` and `characters.gate {action}` (the training cost sheet), `characters.memory {id,
  …, save}`, `characters.delete {id}` (asks first, in the sheet), `characters.alert {button}`. Portraits, voices and
  training are paid GPU work: check them where they refuse. Controls by label: the cards' `Chat with`/`Edit`/`Use
  <name>`, the fields' captions, chips by option label (`within` the category), `Make 4 Photos`, `Import Artwork…`,
  `Make Training Pictures`, `Delete`, `Save`, `Next`, `Create`.
- **Prompt Builder** (MetalGraphics: its window, scene `prompt-builder`; a node's sheet over scene `main`, a
  `presentation` window): `promptBuilder.inspect`, `promptBuilder.open {node}` (Generate ▸ Prompt Builder… without
  `node`, the inspector's Prompt Builder… with it), `promptBuilder.set {fields, isPerson, gender, age, aspect, keepSeed,
  fast, adult, loraStrength, character, clear}`, `promptBuilder.choose {model, chips, place, look, traits, section,
  addLoRA, setLoRA, removeLoRA, fineTune, newSeed}`, `promptBuilder.copy {what}`, `promptBuilder.use` (one undo step),
  `promptBuilder.refine` (the window), `promptBuilder.engineChat` (the sheet), `promptBuilder.preview {action, id}`
  (start is paid GPU work), `promptBuilder.close`; each takes `builder` (`window`, `sheet`). Controls by label: the
  fields by their prompts, chips by label, `Look`, `Add LoRA`, `Copy Prompt`, `Use in Node`, `Refine in Chat`,
  `Engine Chat…`, `Cancel`, `Preview`. Anchors from the tree: `prompt-builder-engine-chat`, `prompt-builder-refine`.
- **Movies** (MetalGraphics, scene `main`: the panel in the rail, the movie's workspace in the centre):
  `movie.inspect`, `movie.new` (File ▸ New Movie), `movie.open {id, close}`, `movie.stage {stage, sequence}`,
  `movie.set {fields, shots, characters, places}`, `movie.press {button}` (Make buttons open the cost sheet: `gate.*`
  act on it), `movie.pick {owner, take, do}`, `movie.timeline {move|trim|transition|select|zoom}`, `movie.play {play,
  seek, clip}`, `movie.export {folder}` (a temporary folder in checks), `movie.trash {id; confirm|cancel}` (asks
  first). Generation is paid: check it where it refuses or on the fake GPU server. Controls by label: the rows' titles,
  `New Movie`, the stages' titles, the page buttons' titles, the fields' labels, `Play Film`, the timeline (`.help`
  "Timeline…": drag a clip from `timeline.clips[].frame`), a sound take's `Play` and `Take n`.
- **Workflow editor** (MetalGraphics, scene `main`): the canvas is the library's `NodeGraph` labelled `Workflow` (`graph.list`, `graph.inspect`,
  `graph.select`, `graph.viewport`, `graph.move`, `graph.connect`, `graph.disconnect`, `graph.delete`, `graph.group`,
  `graph.moveGroup`, `graph.resizeGroup`, `graph.collapse`, `graph.reroute`, `graph.activate`, `graph.setValue`,
  `graph.edit`, `graph.menu`, each with `graph: "Workflow"`: one undo step each; Edit ▸ Delete with the canvas focused
  is `graph.delete`), and `editor.inspect`,
  `editor.enterSubgraph`, `editor.exitSubgraph`, `editor.expandSubgraph`, `editor.collapseSubgraph`, `editor.copy`,
  `editor.cut`, `editor.paste`, `editor.duplicate`, `editor.group`, `editor.toggleCollapse`, `editor.align {mode}`,
  `editor.arrange`, `editor.undo`, `editor.redo`, `editor.view {wireStyle, modelWires, minimap, snap}`, `editor.fit`,
  `editor.zoom {by}`, the node search (`editor.palette`, `editor.search`, `editor.choose`, `editor.dismiss`: a sheet,
  so `act` addresses its window), `editor.groupColor`, `editor.deleteGroup`, `editor.addOn`, `editor.drop`.
  Real input: drag cards by their titles' labels (`GraphNode`), sockets by `Title.socket` (`GraphSocket`), right-click
  for menus; a field opened on a card takes `type` and Return.
- **Studio agent** (MetalGraphics: its floating panel, scene `studio-panel`, and the overlay): `studio.inspect`,
  `studio.open {chat}` (Window ▸ Studio Agent), `studio.close`, `studio.fold {folded}`, `studio.pace {pace, wander}`,
  `studio.new`, `studio.plan {answer: approve|reject|change, note | task | fold}`, `studio.next {skip}`,
  `studio.resume`, `studio.step {id, action: revert|revisit}`, `studio.prompt {open}`. Its chat is a chat on a surface
  of its own (`chat.*` by its id). Never let it reply with a paid model; the fake GPU server's fake model only.
- **Inspector** (MetalGraphics, scene `main`): `inspector.inspect` (the rows for the selection),
  `inspector.set {label|id, value}`, `inspector.press {label|id, button}`. Real input: rows are labelled by their
  label's text; a field keeps its text on Return or after a pause.
- **Results and the viewer** (MetalGraphics, scene `main`, the viewer over the window in it): `results.inspect`, `results.show {id|index,
  open}`, `results.reveal`, `results.copy`, `results.hide`, `viewer.open`, `viewer.step {by}`, `viewer.zoom {to}`,
  `viewer.close`. `assets.show` puts a file in the pane, the way to try it without running a model. The library's
  `image.*` (`list`, `inspect`, `zoom`, `pan`, `split`) and `media.*` (`list`, `inspect`, `play`, `pause`, `toggle`,
  `seek`) reach the pane's and the viewer's pictures and players by label: `Result`, `Viewer`.
- **3D Objects** (MetalGraphics, scene `main`: the panel in the rail, the object's workspace in the centre):
  `object3d.inspect`, `object3d.new` (File ▸ New 3D Object), `object3d.open {id, close}`, `object3d.trash {id;
  confirm|cancel}`, `object3d.version {number}`, `object3d.compare {with}`, `object3d.pin {mode, add, normal | id, note,
  resolved, delete}`, `object3d.retopo {mode, do}`, `object3d.press {button}`, `object3d.set {fields}`; the viewer is
  `viewer3d.* {viewer: "object"}`. Make 3D, Redo Texture, Make Views, Apply and Pivot are GPU work through the cost
  sheet (`gate.*`): check them where they refuse or on the fake GPU server; Remesh runs free on this Mac. Controls by
  label: the rows' names, `New 3D Object`, the tools' titles, the bars' buttons, `What needs fixing here?`.
- **3D viewers** (MetalGraphics; Render3D's frames in a `RenderViewport`): `viewer3d.inspect`, `viewer3d.orbit
  {viewer, azimuth, elevation, zoom | dx, dy}`, `viewer3d.frame {viewer}` (F), `viewer3d.lighting {viewer, entry,
  view}` (the Lighting menu, the segmented views, Inspect), `viewer3d.capture {viewer, size}` (a still into a temporary
  PNG). Viewers: `result`, `viewer`, `chat-viewer`, `file`, `object`, `object-compare`. Real input: drag on the viewport
  to orbit, the bar's controls by label (`Textured`…, `Inspect`, `Lighting`, `Render`, `Export GLB…`, `Show in
  Finder`); `perf` idles once a still model has refined.
- **The editor's sheets** (MetalGraphics, on scene `main`): a cost sheet, `gate.inspect`, `gate.choose {parallel}`,
  `gate.run` (starts a paid run: only on one the user means), `gate.cancel`; the XY plot, `plot.open`, `plot.inspect`,
  `plot.set {axis, input, values, replace}`, `plot.queue`, `plot.cancel`; the mask editor, `maskEditor.open {node}`,
  `maskEditor.inspect`, `maskEditor.stroke {points, width, erase}`, `maskEditor.brush {size, erasing}`,
  `maskEditor.undo`, `maskEditor.clear`, `maskEditor.use`, `maskEditor.cancel`; the library's `mask.list`,
  `mask.inspect`, `mask.stroke {mask: "Mask", points}` paint through the painter itself. `plot.queue` queues real jobs and
  `maskEditor.use` writes a mask into the workflow: check them where they refuse unless the user asks.
- **Workflows panel** (MetalGraphics, scene `main`, in the rail): `workflows.open`, `workflows.inspect`,
  `workflows.search {query}`, `workflows.refresh`, `workflows.toggle {path}`, `workflows.openFile {path}`, the open
  workflows by tab id (`workflows.activate`, `workflows.close`, `workflows.closeOthers`, `workflows.save`,
  `workflows.duplicateTab`), the library by path (`workflows.newFolder {in}`, `workflows.rename {path, name}`,
  `workflows.duplicate`, `workflows.move {path, to}`, `workflows.trash`, `workflows.import {paths}`),
  `workflows.dismiss`. Closing a workflow with changes asks in the window's alert (`alert.choose`). Never trash or move the user's
  workflows unasked.
- **Assets panel** (MetalGraphics, scene `main`, in the rail): `assets.open {tab}`, `assets.inspect`, `assets.set
  {tab, inputQuery, inputFilter, outputQuery, favoritesOnly, grid, workflow}`, `assets.import {paths}`,
  `assets.refresh`, `assets.show {id, viewer, compare}`, `assets.addToWorkflow {id}`, `assets.useAsReference {id}`,
  `assets.useAsFirstFrame {id}`, `assets.rename {id, name}`, `assets.trash {id}`, `assets.restore {id}`,
  `assets.copyToInput {id}`, `assets.favorite {id}`, `assets.dismiss`. A file's id is its path. A file drags onto
  the graph editor as an AppKit drag (it leaves the panel's view): drive that with real input. In an automated
  session (live or headless) Output lists the session's own folder (`<library>/outputs`), never the user's; still
  never `assets.trash` or `assets.favorite` a result unasked. Import, Reveal and the Finder buttons open nothing in an automated run.
- **Presets** (MetalGraphics; the panel is scene `main`, in the rail; the gallery and Save as Preset are sheets on
  the main window, scene `presentation`, presented by the window's tree): `presets.open`,
  `presets.inspect`, `presets.gallery` (⌘N), `presets.search {query}`, `presets.use {id}`, `presets.getModel {id}`,
  `presets.delete {id}` (yours only), `presets.blank`, `presets.saveSheet`, `presets.save {name, category, summary}`,
  `presets.dismiss`. Never `presets.delete` or `presets.save` in the user's library unasked.
- **The thing under test through real input:** `act` on a tree by label. Its actions hop to the main thread, so give
  `act` an `until` (a label that appears) rather than reading its `changes`.
- `windows` lists the app's windows with their scenes (the main window is scene `main`, titled after the workflow in
  front).
- Then `perf` with `duration: 1` (should be idle), `audit`, `logs` with `errors: true`, and `capture` only for a visual
  question.

## The agents' UI tools

AIStudio's own agents drive its windows through automation, not events: a coding chat's `ui_*` tools (the same names
and arguments as for any app) reach AIStudio itself through `AutomationHost.inProcess`, refusing every chat's surface,
the UI-control pill and the Quit, Close, Hide and Minimize keys, and reach another MetalGraphics app serving an
automation session through its socket; any other app goes through accessibility. The Studio agent's `app_*` act on the
main window's tree by anchor, label or picture point. Checks: `--smoke-ui-self`, `--smoke-studio-agent <url>`,
`--smoke-ui`. Details: `docs/Automation.md` ▸ The agents' UI tools.

## The menu bar

The menu bar is AppKit's, on the library's menus (`AIStudioMenuBar`; titles, enabled and checks read from the model
when a menu opens, Add to Workflow, Align and the open items built then): `native` with `action: "menus"` lists it and
`action: "menu"`,
`path: "View > Wire Style > Curved"` runs an item. Every item maps to its command in `Tools/coverage.json` (or is
ignored there with its reason: AppKit's own, or real work like Queue Workflow); prefer the command.

## The agent link

Debug builds serve MetalGraphics' agent link at launch (`AIStudioAgentLink`; release builds with
`METALGRAPHICS_AGENT_LINK=1`; never in smoke, perf, headless or MCP runs unless that variable is 1), so the Agent app
(`swift run Agent` in `../MetalGraphics`) connects and its agent drives AIStudio through `app_command` and the `ui_*`
tools. The Agent app builds AIStudio with `scripts/build-app.sh Debug`. To check it in isolation, start the MCP client
with `METALGRAPHICS_AGENT_LINK=1` and `METALGRAPHICS_CHAT_DIRECTORY=<temp>`, `launch` AIStudio live, then the Agent
app headless and `agent.connect {app: "AIStudio"}` (docs/Automation.md ▸ The agent link). The link's host has the
app graph, so the Agent app's `graph_*` tools answer for AIStudio.

## The app graph

`appgraph.query {query: "Portrait"}` (words or `mg://` ids, optional `kinds`), `appgraph.explain {id}`,
`appgraph.path {from, to}`, `appgraph.report` and `appgraph.inspect` read the app as nodes and links: the open
workflows (`mg://workflow/<tab>`) and their nodes (`…/node/<id>`, `feeds` along the wires), the history's results,
AIStudio's own chats (`mg://conversation/<id>`), characters, open movies and their scenes, open 3D objects, and the
windows' labelled controls (`mg://element/…`, the ids `act` takes). Cheaper than dumping the model: use it to find
things, then the feature's `*.inspect` for the details. `graph.*` are the canvas's commands, not these.

## Check

`python3 Tools/coverage.py` after a change to a command or a menu item (the built app, live, about 10 s): a new
command needs a line here or in `docs/Automation.md` and a smoke check or test; a new menu item maps to its command
in `Tools/coverage.json`, or is ignored there with its reason.
