# Automation

AIStudio's windows are MetalGraphics trees (`docs/metalgraphics-migration-plan.md`, phases 3–5), driven by agents
through MetalGraphics' MCP server: the `metalgraphics` Claude plugin (`.claude/settings.json`), whose server is built
from this package (`swift build --product MetalGraphicsMCP`). Tools and their arguments:
`../MetalGraphics/docs/Automation.md`. The app runs on the library's `RetainedApplication.run` (`AIStudioShell`):
four scenes, `main`, `models`, `prompt-builder` and `settings`, each window one tree. The menu bar is AppKit's, on the
library's menus (`AIStudioMenuBar`): `native` with `action: "menus"` lists it and `action: "menu"` runs an item, and
each maps to a command in `Tools/coverage.json`. The Settings window is one tree (scene `settings`) with its own tab
bar (`settings.open {tab}`).
The `--smoke-…` launch arguments (README ▸ App) still work as before. The agents' tools that drive the UI (coding chats'
`ui_*`, the Studio agent's `app_*`) reach AIStudio's own windows through automation too: see The agents' UI tools.

## Launching

Build the app (`scripts/build-app.sh Debug`), then launch it with the MCP `launch` tool and
`executable: <repo>/build/AIStudio.app/Contents/MacOS/AIStudio`, headless (the default, `mode: "headless"`) or
`mode: "live"`.

- **Headless** (`AIStudioShell.automation`, served by `AutomationHost.runHeadlessIfRequested`): the four scenes
  offscreen (real Metal, no AppKit window), synthetic input, the fake clock (`step`, `wait` advance it), at
  `width`×`height` (1440×900 is the main window's size). From `launch` to the first `inspect`: about 0.35 s (live:
  0.4 s), 2.3 s for the first launch after a build. It is an automated run and starts nothing beside the app: no local server, no model loaded at launch,
  no language models' client, no agent link, no launch hooks. Its output folder, as every automated run's (a live
  session, a `--smoke-…` run), is its throwaway library's `outputs` (`AppModel.launchOutputDirectory`). Use it for
  anything a command or `act` reaches; AppKit's own (a native menu opening, the file panels, real `NSEvent`s, an
  AVKit player) needs `live`.
- **Live**: the real windows, as the user sees them.
- `launch` with `build: true` cannot build it (SwiftPM cannot compile MLX's Metal shaders; the app builds with
  `xcodebuild`). `relaunch` rebuilds the same way, so rebuild with the script and `launch` again.
- **Isolated.** A session automation launched uses a throwaway library (no restored tabs, nothing saved to your
  workflows, no restored windows), throwaway chats and server settings, as the `--smoke-…` runs do, and every setting
  it reads or writes, its windows' `@AppStorage` included, is in the session's own preferences suite (`AppDefaults.shared`,
  `METALGRAPHICS_DEFAULTS_SUITE`, removed when the session closes): your preferences stay as they were.
- `launch` waits until the main window shows, and `windows` lists the app's windows, each with its scene.

## Commands

| Command | Arguments | Result |
| --- | --- | --- |
| `aistudio.inspect` | none | `tabs` (`id`, `name`, `dirty`, `active`), `activeTab`, `revision` (advanced by every tab change the MetalGraphics surfaces see, through `TabsStore`) |
| `tabs.new` | none | a new text-to-image tab in front, as File ▸ New Blank Workflow (⌘T): the inspect result plus `added` (its id) |
| `tabs.select` | `id` | that tab in front, as a click on its row; `not_found` for an id that is not open |
| `state.save` | none | the open tabs (`name`, `graph` as JSON) and `active` (an index) |
| `state.restore` | what `state.save` returned | those tabs, replacing the open ones, with the same one in front |
| `settings.open` | `tab` (`general`, `agent`; optional) | opens the Settings window (⌘,) on that tab (else the one its scene storage keeps), as a click on its tab bar chooses it; returns `settings.inspect` |
| `settings.inspect` | none | `tab` (the tab the window shows, or opens on: `general`, `agent`), and the General tab's values as the bridge keeps them: `appearance`, `wireStyle`, `showModelWires`, `snapToGrid`, `showMinimap`, `memoryBudget`, `memoryTotalGB`, `libraryPath`, `libraryNext` (the folder for the next launch), `modelPath`, `outputDirectory`, `claude` (`installed`, `version`, `outdated`, `tokenSaved`), `server` (`state`, `status`, `available`, `uv`, `llamaCommit`), `assistant` (which prompts are customized), `styles` (`name`, `template`) |
| `settings.set` | `key`, `value` | as the tab's control writes it, applied by the bridge: `appearance` (`system`, `light`, `dark`), `wireStyle` (`rightAngle`, `curved`, `straight`), `showModelWires`, `snapToGrid`, `showMinimap` (booleans), `memoryBudget` (0.5 to 0.95), `enhancePrompt`, `editPrompt`, `describePrompt` (`""` is the built-in prompt); `invalid_argument` otherwise |
| `settings.chooseFolder` | `folder` (`library`, `model`, `output`), `path` | what the folder panel does with the folder picked: the library from the next launch, the Qwen-Image folder (one undo step), the output folder |
| `settings.addStyle` | none | Add Style: "New Style", "New Style 2"…; `added` names it |
| `settings.editStyle` | `index`, `name` and/or `template` | as the style's row fields write it; `not_found` for an index out of range |
| `settings.removeStyle` | `index` | as the row's Remove |
| `settings.restoreStyles` | none | Restore Built-in Styles |
| `settings.agent.inspect` | none | Settings ▸ Coding Agent (scene `settings`, its second tab) as the bridge keeps it: `open` (the tab on screen), `searchKeySaved` (never the key), `autoModeRules`, `branchPrefix`, `gitCoAuthor`, `sandboxCommands`, `codeGraph`, `graphifyInstalled`, `flowConcurrency`, `flowMaxAgents`, `notifySessions`, `memoryOn`, `toolCallCount`, `mcp` (`enabled`, `servers`, `project`, `projectServers`, `projectTrusted`, `errors`), `hooks` (`enabled`, `app`, `project`, `projectHooks`, `projectTrusted`, `errors`, `recent`), `schedules`, `skills` (rows: `id`, `title`, `detail`, `on`, `disabled`), `toolUse` (`shown`, `agent`, `model`, `agents`, `models`, `selected`, `confirmClear`, `rows`), `studioMemory` (`shown`, `scope`, `entries`, `selected`) |
| `settings.agent.set` | `key`, `value`; `id` for `skill`, `mcpServer`, `schedule` | as the tab's control writes it, applied by the bridge: `autoModeRules`, `branchPrefix` (strings), `gitCoAuthor`, `sandboxCommands`, `codeGraph`, `notifySessions`, `memoryOn`, `mcpEnabled`, `hooksEnabled` (booleans), `flowConcurrency` (0 for Auto, 2, 3, 4, 6, 8, 12, 16), `flowMaxAgents` (5 to 100 by 5), and a row's switch (`skill`, `mcpServer`, `schedule` by `id`; `refused` for an untrusted server or a schedule whose chat is gone). `searchKey` is `refused`: no command saves a key |
| `settings.agent.press` | `action`, and `tool`, `value` or `id` | the tab's buttons: `toolUse`, `toolUseClose`, `toolUseSelect` (`tool`), `toolUseAgent`/`toolUseModel` (`value`, `""` for all), `toolUseClear` (asks), `toolUseClearCancel`, `studioMemory` (MGChat's memory sheet on the Studio memory), `studioMemoryDone`, `deleteSchedule` (`id`). `refused`: `toolUseClearConfirm` (this Mac's log), `installGraphify`, `reconnectMCP`, `trustMCPProject`, `trustHooksProject` (they run programs), `saveSearchKey`, `removeSearchKey`, `openMCPFile`, `openHooksFile`, `showSkillsFolder`, `newSkill`, `toolUseReveal` (outside the session) |
| `models.open` | none | opens the Models window (Generate ▸ Models…, ⇧⌘M); returns `models.inspect` |
| `models.load` | none | Generate ▸ Load Model Now: the workflow's image model read into memory (gigabytes): only when the user asks; checks reach it only where it refuses, `invalid_state` with no model chosen, one not on disk, or one loading already. Returns the memory: `status`, `loading`, `modelPath`, `loaded` (`key`, `bytes`, `pinned`) |
| `models.unload` | none | Generate ▸ Unload Models: every loaded image model freed (the toolbar's memory menu frees one); returns the memory as `models.load` |
| `models.inspect` | none | the window as the bridge keeps it: `modelsDirectory`, `catalog` (`id`, `name`, `state`: `notInstalled`/`checking`/`downloading`/`installed`/`failed`, `progress`, `supported`, `gated`, `resumable`, `failure`), `linkModels` and `loras` (`id`, `title`, `family`, `places`, `triggerWords`, `menu`: each command's `title`, `action`, `enabled`, `checked`), `folders` (`path`, `name`, `detail`, `usable`), `tokens` (`huggingFace`, `civitai`: saved or not), the sheets `download` (`shown`, `id`, `state`, `size`, `free`, `fits`, `licenses`, `accepted`), `trash`, `rename` (`shown`, `id`), and `add` (the Add sheet's request: `source` `link` with `input`, or `file` with `path`; null when closed; `libraryAdd.inspect` has the sheet) |
| `models.download` | `id` | Download… or Resume…: the sheet, which fetches the file list first (network); `invalid_state` for an entry installed or coming later |
| `models.startDownload` | `accept` (optional) | the sheet's license toggle, then Download: starts the download; `invalid_state` unless the sheet shows its file list, the license is accepted and it fits on disk |
| `models.stop` | `id` | Stop: the download stops, its files stay to resume |
| `models.use` | `id` | Use: an installed image model becomes the workflow's |
| `models.trash` | `id` | Delete…: the confirmation dialog; its `Move to Trash` button moves the files |
| `models.addFolder` | `path` | what Add Model Folder…'s panel does with the folder picked |
| `models.removeFolder` | `path` | the folder's Remove |
| `models.useFolder` | `path` | Use for Images; `invalid_state` for a folder with no model the app runs |
| `models.addFromLink` | `kind` (`lora`, `model`) | Add LoRA from Link… / Add Model from Link…: the Add sheet (MetalGraphics, on this window) |
| `models.addFile` | `path` | what Add LoRA File…'s panel does with the file picked: the Add sheet for it |
| `models.library` | `id`, `action` | a command of the item's Actions menu, by its `action` from `models.inspect` (`rename`, `family:<family>`, `installOnMac`, `installOn:<server>`, `removeFrom:<server>`, `copyLink`, `remove`…); `invalid_state` for one it doesn't have or that is off |
| `models.rename` | `id`, `title` | Rename… in the item's menu, the sheet's field, then Rename |
| `models.dismiss` | none | closes the window's sheets, its dialog and the Add sheet |
| `servers.open` | none | opens the rail on the Servers panel (what Manage Servers… and the Add a GPU Server buttons do); returns `servers.inspect` |
| `servers.inspect` | none | the panel as the bridge keeps it: `tab` (`servers`, `languageModels`), `target` (where the active tab runs: `local` or a server's id), `refreshing`, the rows `mac` (This Mac first, id `local`) and `gpu` (`id`, `name`, `detail`, `status`: `none`/`unknown`/`checking`/`online`/`offline`, `target`, `info`, `failure`, `insecure`, `functions`, `functionsOpen`), and the `editor` (`shown`, `id`, `new`, `kind`, `name`, `url`, `urlValid`, `insecure`, `tokenTyped`, `testing`, `result`, `ok`) |
| `servers.show` | `tab` (`servers`, `languageModels`) | the panel's tab switch (its segments); Language Models only while a GPU server is saved (`llm.*` below) |
| `servers.refresh` | none | the header's refresh: checks every server and the language models (network); `invalid_state` while a check runs |
| `servers.target` | `id` (`local` for This Mac) | a click on a Mac row, or Run This Tab Here: the active tab runs there |
| `servers.check` | `id` | Check Connection: asks the server for its info (network; a GPU server starts no GPU) |
| `servers.dashboard` | `id` | Open Dashboard: returns `dashboard`, the URL; an automated run opens nothing |
| `servers.functions` | `id`, `open` (default true) | a GPU server's functions shown or hidden |
| `servers.add` | `kind` (optional: `aistudio`, `gpu`) | the header's +: the editor for a new server |
| `servers.edit` | `id` | Edit…: the editor for a saved server |
| `servers.editor` | `kind`, `name`, `url` (each optional) | the editor's fields as typed; `kind` only for a new server. Never a token |
| `servers.test` | none | the editor's Test (network) |
| `servers.save` | none | the editor's Save; `invalid_state` without a valid URL, or for a new server with no token typed |
| `servers.remove` | `id` | Remove: the tabs it ran come back to This Mac; a GPU server's language models are forgotten |
| `servers.dismiss` | none | closes the editor |
| `queue.open` | none | opens the rail on the Queue panel; returns `queue.inspect` |
| `queue.add` | none | Generate ▸ Queue Workflow (⌘↩), the toolbar's Generate: the workflow in front queued (the batch count, the seed rule); `added` lists the jobs. It starts a generation (a paid server's run shows its cost sheet first): only on a run the user means; checks reach it only where it refuses, `invalid_state` for a workflow with no nodes or one that doesn't validate (the window's error says why) |
| `queue.inspect` | none | the panel as the bridge keeps it: `empty`, `hasFinished` (Clear Finished shows), `hasPending` (Cancel All shows), and `rows` in order (`id`: a job's, or `plot-` and an XY plot's; `plot`, `title`, `subtitle`: workflow and server, `state`: `pending`/`running`/`done`/`failed`/`cancelled`, `detail`, `progress`) |
| `queue.clearFinished` | none | Clear Finished; `invalid_state` when nothing has finished |
| `queue.cancelAll` | none | Cancel All: what waits is cancelled, and the running job stops; `invalid_state` when nothing waits |
| `queue.cancel` | `id` | a running row's button: Cancel a job, Stop an XY plot with cells left (finished cells are still saved as a grid) |
| `queue.remove` | `id` | a finished or waiting row's button: Remove (an XY plot only once all its cells are done) |
| `queue.move` | `from` (row indices), `to` (an offset) | what dragging a row does, with SwiftUI's `move(fromOffsets:toOffset:)` arguments; `invalid_state` with an XY plot queued or out of range |
| `nodes.open` | none | opens the rail on the Node Library; returns `nodes.inspect` |
| `nodes.inspect` | none | `query`, `noMatches`, and `nodes` as the search leaves them, by category (`type`, `name`, `category`) |
| `nodes.search` | `query` (`""` clears it) | types into the library's search (name, type or category) |
| `nodes.add` | `type` | a click on its row: the graph editor adds the node at the centre of the view; returns `aistudio.inspect` |
| `workflows.open` | none | opens the rail on the Workflows panel and reads the library again, as showing the panel does; returns `workflows.inspect` |
| `workflows.inspect` | none | `query`, `libraryEmpty`, `root` (the library's folder); `open` (each open workflow: `id`, `name`, `front`, `running`, `dirty`, `saved`); `library` as listed (`kind` folder or workflow, `name`, `depth`, `path`; a folder's `expanded`, a workflow's `open` and `front`); `rename` (the sheet's `title`, `name`, or null) |
| `workflows.search` | `query` (`""` clears it) | types into the panel's search: the saved workflows whose name has it |
| `workflows.refresh` | none | Refresh |
| `workflows.toggle` | `path` (a folder) | a click on a folder: shows or hides what is in it |
| `workflows.openFile` | `path` (a saved workflow) | a click on it: opens it (or brings its tab in front); returns `aistudio.inspect` with `workflows` |
| `workflows.activate` | `id` (an open workflow) | a click on an open workflow |
| `workflows.close`, `workflows.closeOthers` | `id` | its × and its menu's Close Others; one with changes asks Save / Don't Save / Cancel in the window's alert first (`alert.choose`) |
| `workflows.save` | `id` (a saved workflow's tab) | its menu's Save; `invalid_state` for one not saved yet (its Save… asks for a name in the window's file picker) |
| `workflows.duplicateTab` | `id` | its menu's Duplicate: a copy in a new tab |
| `workflows.newFolder` | `in` (a folder), optional | the header's New folder, or a folder's New Folder Inside |
| `workflows.rename` | `path`; `name` | Rename…: shows the sheet; with `name` fills it and presses Rename |
| `workflows.duplicate` | `path` (a saved workflow) | its menu's Duplicate |
| `workflows.move` | `path`, `to` (a folder, or `root` for the top) | what dragging it onto a folder (or the panel) or its Move to menu does; `invalid_state` into itself or where it is |
| `workflows.trash` | `path` | Move to Trash (a workflow or a folder) |
| `workflows.import` | `paths` | what a drop of workflow files from Finder does: moves them into the library's top |
| `workflows.dismiss` | none | Cancel on the rename sheet |
| `assets.open` | `tab` (`input`, `output`), optional | opens the rail on the Assets panel (on that tab) and reads the input folder again, as showing the panel does; returns `assets.inspect` |
| `assets.inspect` | none | `tab`; `input` (`query`, `filter`, `empty`, `folder`, `columns`, `files` as shown: `id` = the path, `title`, `kind`, `selected`, `thumbnail`); `output` (`query`, `favoritesOnly`, `grid`, `workflow`, `workflows`, `empty`, `noMatch`, `results` as shown, with `detail`, `favorite`, `compared`); `rename` (the sheet's `title` and `name`, or null) |
| `assets.set` | any of `tab`, `inputQuery`, `inputFilter` (`all` or a kind), `outputQuery`, `favoritesOnly`, `grid`, `workflow` (`""` for all) | what the panel's controls set; the tab, Favorites and Grid are kept in the app's defaults |
| `assets.import` | `paths` | what a drop from Finder on the Input grid (or Import) does: copies the files into the input folder |
| `assets.refresh` | none | both tabs' Refresh |
| `assets.show` | `id`; `viewer`, `compare` (results only) | a click on a file (shows it in the results pane), a double click (`viewer`), a ⌘-click on a result (`compare`: with the image shown; `invalid_state` with none) |
| `assets.addToWorkflow` | `id` (an input file) | its menu's Add to Workflow as Load …; returns `aistudio.inspect` with `assets` |
| `assets.useAsReference`, `assets.useAsFirstFrame` | `id` (an input image) | its menu's items; `invalid_state` when the workflow takes none now |
| `assets.rename` | `id` (an input file); `name` | Rename…: shows the sheet; with `name` fills it and presses Rename |
| `assets.trash` | `id` | Move to Trash (an input file or a result) |
| `assets.restore` | `id` (a result) | Restore Graph as New Workflow; returns `aistudio.inspect` |
| `assets.copyToInput` | `id` (a result) | Copy to Assets › Input |
| `assets.favorite` | `id` (a result) | Add to (or Remove from) Favorites |
| `assets.dismiss` | none | Cancel on the rename sheet |
| `presets.open` | none | opens the rail on the Presets panel; returns `presets.inspect` |
| `presets.inspect` | none | `presets` in the panel's order (`id`, `name`, `model`, `category`, `available`, `missing`: what its button says when it can't run, `builtIn`, `thumbnail`), `gallery` (`shown`, `query`, `matches`: the cards the search shows, by id), `save` (the sheet's `name`, `category`, `summary`, `folder`; null while it is down) |
| `presets.gallery` | none | File ▸ New Workflow from Preset… (⌘N), the panel's Gallery…: shows the gallery |
| `presets.search` | `query` (`""` clears it) | types into the gallery's search |
| `presets.use` | `id` | a row's or a card's click: opens the preset in a new tab and closes the gallery; `invalid_state` when it can't run; returns `aistudio.inspect` with `presets` |
| `presets.getModel` | `id` | a dimmed preset's Get/Get Model… (the Models window) or Add/Add GPU Server… (the Servers panel); `invalid_state` when it runs |
| `presets.delete` | `id` | a user preset's Delete Preset (its menu); `invalid_state` for a built-in one |
| `presets.blank` | none | the gallery's Blank Text to Image |
| `presets.saveSheet` | none | File ▸ Save as Preset…, the inspector's and the panel's buttons: shows the sheet, named after the tab |
| `presets.save` | `name`, `category` (`image`, `video`, `sound`, `music`, `speech`, `model3d`), `summary`, all optional | fills the sheet and presses Save Preset; `invalid_state` with the sheet down or no name |
| `presets.dismiss` | none | Cancel on the gallery or the sheet |

### The main window (MetalGraphics, scene `main`)

The whole window is one MetalGraphics tree, its title bar row included (`chrome: .translucent`): the toolbar
(`WindowToolbar`: `Sidebar`, `Studio Agent`, the title, then with a workflow in front the memory gauge, a menu titled
with the memory in use whose items unload models, `Cancel` while a job runs, `XY Plot`, the run target's menu titled
with its name, `Generate` (`Queue` while one runs, with the batch count), `Results`, `Graph Helper`, `Inspector`; its
empty parts drag the window), the rail (Home and a button per panel, by its title;
the queue's count as a badge), the sidebar (every panel is in the tree), the canvas over the results (or what is in
front instead, in the tree: the welcome page, a chat, a movie or a 3D object), the Graph Helper and the inspector. The column handles are found by `.help` ("Drag to change the …").
Files dropped on the window open, as before.

| Command | Arguments | Does |
| --- | --- | --- |
| `window.inspect` | none | `front` (`workflow`, `welcome`, `chat`, `movie`, `object`), `sidebar` (`open`, `panel`, `width`), `helper` and `inspector` (`shown`, `width`), `results` (`shown`, `expanded`, `height`), `running` (the run pill's text), `lastError`, `rail` (`id`, `title`, `selected`, `badge`) |
| `window.sidebar` | `open` | the title bar's sidebar button, ⌃⌘S |
| `window.panel` | `panel` (a raw value or title) | a rail button: opens the sidebar on it |
| `window.home` | none | the rail's Home: the welcome page in front |
| `window.show` | none | Window ▸ AIStudio (the menu's item for the main window's scene, run as the user runs it): the main window brought forward, opened again once closed; `window` (`visible`, `key`, `miniaturized`) |
| `window.showOpenItem` | `by` (1 or -1), `last: true`, `index` (1–9) or `title` | View ▸ Show Next / Previous Open Item (⇧⌘] / ⇧⌘[), Switch to Last Used (⌃⇥), or one of the Window menu's open workflows, movies, 3D objects and recent chats (⌘1–⌘9) by its place in that list (from 1) or its title; `item` names the one in front. `invalid_argument` for an index the list doesn't reach, `not_found` for a title it doesn't show |
| `window.toggle` | `what` (`results`, `helper`, `inspector`), `on` | the title bar's Results, Graph Helper and Inspector buttons |
| `window.resize` | `column` (`sidebar`, `helper`, `inspector`, `results`), `to` (points) | a handle's drag, clamped the same (240–420, 320–600, 280–460, 150–900); saved in the settings |

### The welcome page (MetalGraphics, scene `main`)

In front when nothing else is open (`window.home`, ⌘0). The idea box (prompt `What do you want to make?`, then Return
or `Ask the Studio Agent`), the start cards by title (`Character Chat`, `Movie`, `3D Object`, `Prompt Chat`, and
`Workflow`, whose popover holds `Blank Workflow`, `From a Preset…`, `Open…`), four columns of recents (`Show All Chats`,
`Show All Movies`, `Show All 3D Objects`, `Show All Workflows`; each recent by its title) and the strip of what was made
lately (each tile by its title). The Studio agent's anchors: `welcome-page`, `welcome-ask`, `welcome-start:<kind>`,
`welcome-recent:<id>`, `welcome-made:<file name>`.

| Command | Arguments | Does |
| --- | --- | --- |
| `welcome.inspect` | none | `shown`, `idea`, `agentReady`, `note` (the line under the box), `needsServer`, `loaded`, `chats`, `movies`, `objects`, `workflows` (`id`, `title`, `detail`, `picture`), `made` (`file`, `title`, `badge`, `picture`) |
| `welcome.ask` | `text` | typed in the idea box, then Return: the Studio Agent opens with it and starts (a language model must be set: `not_ready` otherwise) |
| `welcome.start` | `kind` (`character`, `movie`, `object3d`, `prompt`, `blank`, `preset`, `open`) | a start card (the last three: the Workflow card's menu); `movie`, `object3d` and `prompt` make one |
| `welcome.showAll` | `panel` (`chats`, `movies`, `objects`, `workflows`) | a column's Show All: the sidebar on that panel |
| `welcome.open` | `id` (from `welcome.inspect`) | a click on a recent |
| `welcome.made` | `index` or `file` | a click on a tile: the viewer over the strip, ← → and Go to Source |
| `welcome.reload` | none | reads the recents again (they are read when the page shows and when something new could be in them) |

### Sessions (MetalGraphics, scene `main`, in the rail)

The sidebar's Sessions panel: `New session` (`.help` says where it starts) and `More` (its menu: the recent projects,
`Choose a Folder…`, `New Chat`, `New Character Chat…`, `New Prompt Chat`), the search by its prompt `Search sessions`
(titles at once, the transcripts after a pause), then the groups (Pinned, each project, Characters, Prompt chats, Chats,
Workflow helpers, Archived): a group's row folds it, a project's + (`.help` "New session in <project>") starts one there.
A session's row (`type: "ListRow"`, by its title) opens it on release, a double click renames it; while hovered `Pin` /
`Unpin` and `Archive` / `Unarchive`; its menu: `Open`, `Rename…`, `Pin`, `Archive`, `Fork`, `Stop` (working), the
worktree's `Show Worktree in Finder`, `Merge Branch…`, `Create Pull Request…`, `Remove Worktree…`, then `Delete…`. The
rename sheet: the field by its prompt `Title`, `Cancel`, `Rename`. The Studio agent's anchors: `new-session`,
`session-group:<key>`, `session-row:<id>`.

| Command | Arguments | Does |
| --- | --- | --- |
| `sessions.open` | none | the rail's Sessions icon: the panel opens and reads the saved sessions again |
| `sessions.inspect` | none | `query`, `empty`, `noMatches`, `newProject`, `recentProjects`, `groups` (`key`, `title`, `open`, `count`, `working`, `canNew`), `sessions` (`id`, `title`, `status`: working, waiting, unread, failed or idle, `front`, `pinned`, `archived`, `depth`, `ago`, `branch`, `group`, `snippet`, `todos`), `rename` |
| `sessions.search` | `query` (`""` clears) | typed in the search; waits for the transcript search |
| `sessions.toggle` | `group` (a key from `groups`) | a click on the group's row: folds or opens it (kept between launches) |
| `sessions.new` | `kind` (`coding`, `chat`, `character`, `prompt`), `project` (a folder, for `coding`) | New session (in `project`, else where its button says), or the menu's New Chat, New Character Chat…, New Prompt Chat |
| `sessions.select` | `id` | a click on the row: the session opens in front |
| `sessions.rename` | `id`, `title` | Rename…, the title typed, Rename |
| `sessions.pin` / `sessions.archive` | `id`, `on` (default true) | the row's Pin / Archive (and back) |
| `sessions.fork` | `id` | Fork: a new session from its last turn |
| `sessions.stop` | `id` | Stop: ends its reply |
| `sessions.delete` | `id` | Delete…: the window asks first; nothing is deleted until it is answered |

### Chat (MetalGraphics, scene `main`)

The Centre's chats, the Graph Helper and the prompt dock are MGChat's `ChatSurface`s in the window's tree (the 3D
object's chat is one in a host of its own; the Studio panel's chat is one too, in the panel's host: see Studio agent). A chat is named by `id` (a session's id, as
`sessions.inspect` lists it); without one, the chat in front, else the helper's. The Centre keeps the last three chats
built and hidden, so a switch to one of them builds nothing.

A surface, by label: the header's model menu (titled with the model's name; `Add a Model from a Link…` and the GPU's
Start and Shut Down in it), the feature's items (a coding chat's branch menu and `More`, a character chat's cast and
scene menus, a prompt chat's pins), the cost; the banners (Bypass Permissions, the helper's `Undo`); the transcript
(`ChatTranscript`, labelled `Transcript <id>`: `Jump to latest`); each message a `ChatMessage` (yours with `Reply to This
Message`, `Edit Message`, `Rewind to Here` on hover; a reply with `Copy` and `Reply to This Message`; both with a menu
on a right click: `Copy`, `Reply`, `Edit…`/`Regenerate`, `Rewind to Here…`, `Fork from Here`), its thinking (a
`ThinkingBlock`), each tool call a `ToolCallCard` (its header opens it; `Show File`, `Show Page`, `Undo` on it; a
permission's `Allow`, `Always Allow …`, `Deny` under it), back-to-back reads one line that opens, a question's
`ChoiceCard`s and `Skip`, a plan's `Approve, Auto-accept Edits`, `Approve, Ask Each Time`, the note's prompt `Note for
the agent (optional)` and `Keep Planning`, a run's foot (`Regenerate`, `Copy`, `Reply to This Message`, the stats, a
failed reply's `Details`, `Try Again`, `Compact`), a live widget's card (`Expand`, `Reload`, `Copy HTML`, `Save`; its
page a `NativeView` labelled `Widget`), the follow-up chips by their text; the composer: the field `Message`
(↩ sends, ⇧↩ a new line, ↑ in an empty field the last message, ⇧⇥ the mode, Esc closes the suggestions or stops),
`Send`, `Stop`, `Attach Files`, `Dictate`, the mode and effort menus, a prompt chat's bar (`Prompt Chat Record`, its
tries' buttons) and cost card (`Run`, `Cancel`), a widget's page (a `NativeView` labelled `Widget`), a flow's and a
proposed session's cards' buttons, the context ring (`.help` "Context: …", a click
opens its popover with `Compact`), the "/" and "@" suggestions (a `MentionPopup`), the quote's `Don't Reply to It`, the
queued message's `Edit` and `Don't Send It`, the MCP bar's `Trust` and `Not Now`, the rewind card's buttons, a
character's media bar's `Skip`, `Take It`/`Make It`, `Quality`. A coding chat's side panel and its expanded editor are
the tree's too (▸ Side panel below). The media
viewer covers the window (`Chat Viewer`: an `ImageViewer` or a `MediaPlayer`, a 3D model, a text file read-only in the
tree's code editor (`Editor`, anchor `viewer-code`), Markdown rendered, a PDF or anything else in a native view (`PDF`,
`Quick Look`); `Previous`, `Next`, `Make 3D`, `Open as 3D Object`, `Upscale to 4K, Fast`/`Quality`,
`Go to Source`, `Close`, Esc). The 3D object's workspace hosts its chat as a surface of its own (scene `chat-<id>`).
The Studio agent's and the smoke checks' anchors come from the tree's frames: `tool-step:<call>`, `command-tail:<call>`,
`task-steps:<call>`, `look-group:<key>`, `plan-row:<call>`, `run-buttons`, `run-buttons-old`, `run-stats`,
`reply-error`, `try-again`, `error-details`, `adopt-plan`, `status-line`, `status-activity`, `status-todos`,
`message-more:<turn>`, `message-open:<turn>`, `attachment:<name>`, `code-run:<command>`, `permission-mode`,
`context-meter`, `cold-hint`, `composer-suggestions`, `queued-bar`, `mcp-trust-bar`, `character-media-bar`,
`header-project`, `prompt-chat-character`, `prompt-chat-model`, `prompt-chat-speed`, `prompt-chat-ask`.

| Command | Arguments | Does |
| --- | --- | --- |
| `chat.inspect` | `id` | the chat on its surface: `card` (the rewind or macOS access card's title), `bar` (a prompt chat's bar: "3 tries"), `gate` (its cost card is up), `title`, `kind`, `front`, `helper`, `kept`, `streaming`, `pinned`, `empty`, `model`, `engine`, `headerItems`, `composer` (`draft`, `placeholder`, `running`, `canSend`, `mode`, `effort`, `context`, `suggestions`, `attachments`, `notices`, `quote`, `queued`), `waiting` (a permission, question or plan and its `call`), `rows` (`id`, `kind`: user, reply, step, looks, foot, event, summary, status, followUps; `title`, `text`, `status`, `expanded`, `asking`, `error`, `streaming`) |
| `chat.new` | `kind` (`chat`, `coding` with `project`, `prompt`, `character`) | File ▸ New Chat, New Coding Chat…, New Prompt Chat (a coding chat in `project`); `character` opens the gallery (File ▸ New Character Chat…) |
| `chat.open` | `id` | a session's row: the chat in front |
| `chat.close` | `id` (default: in front) | ⌘W on the chat: it leaves the front and the recent chats |
| `chat.compose` | `text`, `append`, `attachments` (paths), `clearAttachments`, `mode` (`ask`, `acceptEdits`, `auto`, `plan`, `bypass`), `effort` (a level, or null) | the field typed in, files attached (as the paperclip or a drop), the mode and effort menus |
| `chat.send` | `id` | Send (↩): refuses an empty draft. Checked only on the fake GPU server (`--smoke-chat`) |
| `chat.stop` | `id` | Stop (Esc): refuses with no reply streaming |
| `chat.answer` | `permission` (`allow`, `always`, `deny`), or `answers` (one `{choices, text}` per question) or `skip`, or `plan` (`acceptEdits`, `ask`, `keepPlanning` with `note`) | the card waiting on the user |
| `chat.steps` | `on` | View ▸ Show Every Step (⌃O): every step of an agent chat opened |
| `chat.find` | `text` | the newest message with it: brought to the middle and flashed, as a quote's original; returns `found` (its row) |
| `chat.scroll` | `to` (`top`, `bottom`), `row` (a row's id), or `by` (points down) | the wheel, Jump to latest, a row brought into view (the library's `transcript.scroll`) |
| `chat.copy` | `turn` (default: the last reply) | the message's Copy |
| `chat.viewer.open` | `path`, or the newest message's pictures and `index` | a thumbnail's click: the media viewer over the window |
| `chat.viewer.step` | `by` (default 1) | ← and → in the viewer |
| `chat.viewer.close` | none | Close (Esc) |
| `widget.inspect` | `id` (the chat; optional) | the chat's live widgets (`show_widget`): `id`, `title`, `status`, `loaded` (its web view made), `height` (as the page reported it), `reloads`, `window` (Expand's window open), `state` (what the page reported) |
| `widget.expand` | `id` (the call; else the last), `chat` | the card's Expand: the widget in a window of its own (scene `widget`, its page in a `NativeView`), in front if open |
| `widget.reload` | `id`, `chat` | the card's Reload (the card's page and its window's) |
| `widget.copy` | `id`, `chat` | Copy the HTML, to the pasteboard |
| `widget.save` | `id`, `chat`, `path` (an `.html` file) | what Save writes once its panel has a file: the page without the app's bridge (no save panel) |
| `widget.close` | `id`, `chat` | closes the widget's own window; `invalid_state` when none is open |
| `uiControl.inspect` | none | the UI-control pill (scene `ui-control`, over every Space while the agent uses or records another app): `shown`, `line`, `app`, `verb` |
| `uiControl.show` | `app`, `verb` (`controlling`, `recording`) | shows the pill as a reply that uses another app does, for a check: its Stop only hides it; `invalid_state` while the agent's is up |
| `uiControl.stop` | none | the pill's Stop: ends the reply (`invalid_state` while it isn't showing) |

The library's `transcript.list`, `transcript.inspect` and `transcript.scroll {transcript: "Transcript <id>"}` reach the
same transcripts.

### Side panel (MetalGraphics, scene `main`, a coding chat's right edge)

A coding chat's side panel is MGChat's `CodingSideColumn` beside its chat: the rail (one button per pane, labelled with
its title and count, `Changes, 3`; `Hide the Side Panel`/`Show the Side Panel`), and the pane shown, at its own width
(a handle on its left edge). Panes: Files (`Refresh`, `Collapse All Folders`, the filter's prompt `Filter files`, the
tree's rows, a `ListRow` per file or folder with its menu: `Mention in Message`, `Open in Browser Tab`, `Open in Default
App`, `Reveal in Finder`, `Copy Relative Path`, `Copy Full Path`; ↑↓ move, →← open and close folders, ↩ opens), and the
open files under it: their tabs (a `DockTab` each; a double click keeps a transient one), `Widen`/`Restore Width`,
`Expand`/`Back to Chat`, the file's header (`Preview`/`Source` for Markdown, `Reply` while lines are selected, `Mention
in Message`, `Open in Default App`, `Reveal in Finder`, `Copy Path`), a bar's buttons (`Keep Mine`, `Use Disk Version`,
`Save Again`), and the file: the code editor, the library's `TextEditor` (label `Editor`; line numbers, folding, the
find bar on ⌘F with ⌘G/⇧⌘G and Esc, ⌘L and its menu's `Reply to Lines …` and `Copy Path and Lines …`; its document
follows the buffer on main by revisions, anchor `code-editor`), a Markdown rendering, an
`ImageViewer`, a `MediaPlayer`, a PDF or Quick Look view (`PDF`, `Quick Look`), a 3D model (`3D model`). Changes (the
`Changes` segmented control, `Refresh`, `Include <name> in the commit`, each change's row and menu, the selected file's
`DiffView`, the commit message (`Commit message`), `Draft`, `Commit`/`Commit 1 of 2`, `More` ▸ `Commit and Push`, the
pull request's pill and `Open`, `Create Pull Request…`). Plans (each plan's row and menu, `Copy Plan`, `More`, the plan
rendered, `Approve`, `Approve, Ask Each Time`, the note's prompt `What to change (optional)`, `Keep Planning`, `Switch to
Plan Mode`). A flow run (`Stop`, `Close Run`, each agent's row). Browser (`Back`, `Forward`, `Reload`/`Stop`, the
address's prompt `Enter a web address`, `Open in Safari`, `More` ▸ `Copy Link`, `Actual Size`, `Close Page`; the page in
the `Web page` native view). Terminal (a tab per terminal, `New Terminal`, `Add to Chat`, `Clear`, `Restart`; the
SwiftTerm view in the `Terminal` native view, which no command types into). Each native view is the model object's own
view (the buffer's, the page's, the terminal's), kept while the object lives, so switching chats or panes makes none
again. The chat's sheets over the window (MGChat's `ChatSheets`): `Create Pull Request` (`Title`, `Description`,
`Base`, `Create as a draft`, `Cancel`, `Push and Create`), `Memory` (`/memory`: the entries, `One line`, the memory's
text, `Delete Memory`, `Delete Memory Now`, `Save`, `Show in Finder`, `Done`) and `Scheduled Prompts` (`/schedule`: each
schedule's switch and `Delete Schedule`, `What to send`, `Repeat`, the minutes or the time, `Add Schedule`, `Done`).
Anchors: `side-panel`, `side-rail`, `side-tab:<pane>`, `side-panel-toggle`, `file-row:<path>`, `file-tab:<path>`,
`file-editor`, `file-editor-expanded`, `files-widen`, `files-expand`, `editor-reply`, `editor-conflict`,
`editor-deleted`, `editor-mode`, `editor-note`, `change-row:<path>`, `commit-button`, `create-pr`, `side-plan:<call>`,
`plans-empty-plan-mode`, `flow-close`, `flow-agent:<id>`, `web-pane`, `web-address`, `terminal-pane`,
`terminal-tab:<n>`, `terminal-new`, `terminal-add`, `terminal-restart`, `terminal-empty-new`.

| Command | Arguments | Does |
| --- | --- | --- |
| `side.inspect` | `id` | the panel: `pane` (files, changes, plans, web, terminal, flow, or "" while hidden), `shown`, `width`, `rail` (`pane`, `label`, `selected`, `badge`), `detail` (the pane's rows or state), `editor` (`expanded`, `tabs`, `preview`) |
| `side.show` | `pane` (a pane, or `none`), `toggle` | a rail button (shows the pane); with `toggle`, View ▸ Side Panel (⌥⌘S), Files (⇧⌘E), Changes (⇧⌘D), Plans (⇧⌘P), Browser (⇧⌘B), Terminal (⌃\`): the pane, or the panel hidden when it shows it. Refuses Flow with no run |
| `side.width` | `width` (300–1000) | the handle dragged: the pane shown keeps that width |
| `files.reveal` | `path`, `filter`, `collapse` | the tree: its folders opened and the row selected and brought into view; the filter typed; Collapse All Folders |
| `files.open` | `path`, `line`, `pin` | a link to the file in a reply (a transient tab, at its line); with `pin`, a double click in the tree (kept) |
| `files.preview` | `markdown` (`rendered`, `source`), `expanded`, `close` (a tab's path) | the file's header and the tabs: Preview/Source, Expand/Back to Chat, a tab's close; returns the editor area |
| `changes.inspect` | `id` | the Changes pane: `repo`, `scope`, `gitError`, `rows` (`path`, `letter`, `included`, `added`, `removed`), `diff` (`state`, `lines`, `more`, its first lines as `text`), `commit`, `footer`, `pr` |
| `changes.diff` | `path`, `scope` (`uncommitted`, `base`) | a change's row clicked (and the scope picked): waits for its diff |
| `plans.inspect` | `select` (a plan's call id) | the Plans pane: `count`, `plans`, the `selected` one's `status`, `waiting` and `markdown` |
| `web.open` | `url`, `wait` | the address typed and Return: the page in the Browser tab (waits for it to load); returns `url`, `title`, `loading`, `canBack`, `canForward`, `pageError`, `address`, `addressError`. Checked only on local files |
| `web.back`, `web.forward`, `web.reload` | none | Back, Forward, Reload: refuse with nowhere to go |
| `terminal.inspect` | `lines` (default 20) | the terminals (`title`, `running`, `exitCode`, `active`) and the shown one's last lines. Nothing types into a terminal |
| `code.open` | `path`, `line`, `pin` (default true) | a text file in the code editor, kept, at its line: returns `code.inspect` once the window's editor shows the line selected (3 s at most) |
| `code.inspect` | `text` (all of it) | the file in front: `path`, `loaded`, `editable`, `state` (clean, dirty, conflict, deleted), `mode`, `language`, `note`, `selection` (the editor's, with its lines), `lines`, `text` (2,000 characters unless `text`), `canUndo`, `revision` (the buffer's), and `document`: what the window's editor holds, read on its thread (`shown`, `length`, `lines`, `revision`, `pending`, `inSync`: the buffer's text with nothing of its own on the way, `styledLines` coloured by the parse, `folds`, `canUndo`) |
| `code.edit` | `text` (all of it), or `find` and `replace`, or `insert` (at `line` and `column`, from 1, else the selection) | typing: main's edit, which reaches the editor's document as one step it undoes; the tab kept, saved a second later |
| `code.save` | none | the file written now |
| `code.reply` | none | Edit ▸ Reply with Selection (⌘L), the file header's Reply, on the chat in front: the code editor's selected lines (`code.open` with `line` selects one) into the quote bar with their path and numbers; returns `chat.inspect` and `replyTo` (`path`, `startLine`, `endLine`, `text`). `invalid_state` with no coding chat in front, the editor off screen or no lines selected. The menu item also replies with an AppKit text's selected passage when one has the keys, and with only a caret hands ⌘L to the focused element (the editor quotes the caret's line) |

### Characters (MetalGraphics, sheets over scene `main`)

File ▸ New Character Chat… opens the character gallery, a sheet the window's tree presents (`scene: "presentation"`, a
window of its own: address it by the id `windows` lists). Over it, as sheets on the sheet, the editor, the creator and
the memory sheet; opened from elsewhere (a character chat's header menu) they are sheets on the window. Escape or a
click outside closes a sheet (an unsaved character's portraits and voices go with it).

- **The gallery:** `New Group Chat`, `New Character`, each card by its name (`Chat with <name>`, `Edit <name>`; a
  template's `Use <name>`); while a cast is chosen a card is a button labelled by the name, then `Cancel`,
  `Start Group Chat (n)`; `Close`.
- **The editor:** the fields by their captions (`Name`, `Gender`, `Backstory`, `Greeting`, `More look details`,
  `More about them`, `Speaking style`, `Things they love`, `More about the voice`), the steppers `Age: n` and
  `Media on their own per day: n`, the segmented pickers (`Image model`, `Style`, `Speech model`, `Photos`, `Videos`),
  the sliders (`Ask before media over`, `Temperature`, `Top-p`, a LoRA's `Strength`), the menus titled with their
  choice (`Model`'s, `Texts you first`'s, each LoRA's), `Add LoRA`, `Remove LoRA`, the switches `Photos`, `Videos`,
  `Voice messages`, `Video messages`, `Show 18+ options`; a trait chip or tile by its option's label (several
  categories share labels: add `within` the category's title), a look section's header by its name (`Hair`, `Face`,
  `Body`, `Style`); the profile photo's `Make 4 Photos` / `Make 4 More`, `Import Artwork…`, each portrait
  (`Portrait`, or `Portrait, chosen as the profile photo`) with `Delete Portrait` on hover; a voice sample's player
  (`Voice sample n`: `Play`, its waveform), `Use Voice sample n`, `Delete Voice Sample`, `Make a Voice Sample`;
  the character LoRA's `Make Training Pictures`, `Train LoRA`, each picture (`Training picture, picked` / `…, left
  out`) with `Redraw Picture` on hover; `Delete`, `Cancel`, `Save`, `Save & Chat`.
- **The creator:** the steps' bar (`Basics` … `Voice`), `Surprise Me`, `Write Details`, `Stop`; each step's fields as
  the editor's (`Gender` is a segmented picker), `Cancel`, `Back`, `Next` (`Skip` on the photo step with no photo),
  `Create`, `Create & Chat`.
- **The memory sheet:** `Stage`, `Affection`, `Mood`, each fact's `Forget This`, the field by its prompt `Add
  something they should know` and `Add`, the album's photos (`Photo from <date>`; their menu: `Open`, `Use This Look
  Again`), `Your story so far`, `Cancel`, `Save`.
- **Alerts** model code asks while one of these sheets is up (Delete, Import, a portrait's or sample's Delete) are drawn
  in that sheet, by their buttons' labels: the window under a sheet takes no input.
- **The training cost sheet**, over the editor: the library's cost gate (`Cancel`, `Run (≈ $x)`); not the window's
  `gate.*`.

Portraits, voice samples and training run real, paid GPU work: their commands start it only as the buttons do (with a
GPU server; training only through its cost sheet's Run), and the checks use them only where they refuse
(`--smoke-characters` makes portraits and voices on the fake GPU server). The Studio agent's anchors: `training-make`,
`training-train`.

| Command | Arguments | Does |
| --- | --- | --- |
| `characters.inspect` | none | `gallery` (`shown`, `picking`, `picked`, `startTitle`, `canGroup`, `mine` and `templates`: `id`, `name`, `detail`, `picked`, `hasPhoto`), `saved`, `form` (the open editor's or creator's copy: `sheet`, `over` gallery or window, `id`, `isNew`, `title`, the fields, `traits`, `portraits`, `voiceSamples`, `loras`, `problems`, `canSave`, `step`, `next`, `photos`, `voiceSample`, `training`, `lookSections`), `memory`, `alert` (`title`, `message`, `buttons`), `gate` |
| `characters.gallery` | `open` (default true) | File ▸ New Character Chat…; `false`: the gallery's Close |
| `characters.new` | `template` (an id from `templates`) | New Character, or a template's Use: the creator |
| `characters.open` | `id` | a card's Edit: the editor |
| `characters.chat` | `id` | a card's Chat: their chat opens, the gallery closes |
| `characters.group` | `pick` (ids), `start`, `cancel` | New Group Chat, a click on each card, Start Group Chat or Cancel |
| `characters.edit` | the fields (`name`, `age`, `gender`, `backstory`, `greeting`, `look`, `personality`, `speakingStyle`, `likes`, `voice`, `voiceEngine`, `temperature`, `topP`, `initiative`, `sends`, `fastPhotos`, `videoSpeed`, `style`, `family`, `adult`, `autoUSD`), `traits` (`category/option`s to tap), `section` (fold), `checkIn`, `variant`, `addLoRA`, `removeLoRA`, then `save` (true, or `"chat"`) or `cancel` | what the open editor's or creator's controls write; Save (Create), Save & Chat (Create & Chat), Cancel |
| `characters.create` | `step` (0–5, `next`, `back`), `surprise`, `write`, `stop` | the creator's steps bar, Next, Back, Surprise Me, Write Details (needs a chat model) and Stop |
| `characters.portrait` | `action` (`make`, `cancel`, `import` with `path`, `select` or `delete` with `name`) | Make 4 Photos (paid; refuses without a GPU server), Cancel, what Import Artwork… does with the picture chosen (asks first), a click on a portrait, Delete Portrait (asks first) |
| `characters.voice` | `action` (`make`, `use` or `delete` with `name`) | Make a Voice Sample (paid; refuses without a GPU server), Use, Delete Voice Sample (asks first) |
| `characters.training` | `action` (`pictures`, `train`, `redraw` or `toggle` with `file`, `cancel`) | Make Training Pictures, Train LoRA and Redraw Picture show the cost sheet; a click on a picture; Cancel |
| `characters.gate` | `action` (`choose` with `parallel`, `run`, `cancel`) | the training cost sheet's plan, Run (starts the paid work) and Cancel |
| `characters.memory` | `id` (opens it), `stage`, `affection`, `mood`, `summary`, `addFact`, `forget` (a fact's id), `save` or `cancel` | the memory sheet: a character chat's Memory…, its controls, Save or Cancel |
| `characters.delete` | `id` (opens the editor on it) | the editor's Delete: it asks first, in the sheet; nothing is deleted until it is answered |
| `characters.alert` | `button` (a label from `alert.buttons`) | a click on the button of the alert in a character sheet |

### Prompt Builder (MetalGraphics: scene `prompt-builder`, and a sheet over scene `main`)

Generate ▸ Prompt Builder… (⌥⌘P) opens its window (scene
`prompt-builder`); a Cloud GPU node's Prompt Builder… in the inspector opens it as a sheet the main window's tree
presents (`scene: "presentation"`), writing for the node's model. Each keeps its own draft; both save it in the
defaults (`promptBuilder.draft`) on every change. Escape or a click outside closes the sheet. Commands take `builder`
(`window` or `sheet`); without it, the sheet while it is up, else the window.

- **Model and subject:** the menus titled with their choice (`Start from`'s, `Write for`'s; the sheet shows `Writing
  for <model>` instead), the switch `A person`, the gender picker (`Woman`, `Man`, `Person`), the stepper `n years
  old`, the fields by their prompts (`Who they are (optional)…` or `The subject…`), MiniMax's switch `The reference
  picture (<Picture 1>) is their face`.
- **LoRAs:** each row's menu (titled with its LoRA), its slider `Strength` and `Remove LoRA`, then `Add LoRA`.
- **Look:** its header `Look` folds it; inside, the character sheets' look (section headers, chips and tiles by their
  label, `Show 18+ options`).
- **What happens and where, the chips, Extras:** the fields by their prompts (`What they're doing…` or `What
  happens…`, `Place (or pick one below)`, `Exact text in the picture…`, the trigger words', `Keep out…`), each chip by
  its label (a place chip fills the Place field), `Clear All`.
- **The output:** the read-only `Prompt` and `Negative` editors, `Copy Prompt`, `Copy Negative`, then `Use in Node`
  (the sheet) or `Refine in Chat` (the window); in the sheet's bar `Engine Chat…` and `Cancel`.
- **Preview:** the aspect picker (`Portrait`, `Square`, `Landscape`), `New Seed`, the switches `Keep seed` and `Fast`,
  the `Fine-tune` menu, `Preview` / `Stop`, the picture (double-click opens it; its menu: `Open`, `Reveal in Finder`,
  `Copy Image`, `Copy Prompt`, `Use These Choices`, `Delete`), `Compare` / `Done`, `Use These Choices`, and the strip's
  previews (`Preview <id>`, the same menu).

A preview runs real, paid GPU work: `promptBuilder.preview` starts it only as Preview does (with a GPU server; without
one it says so). Anchors: `prompt-builder-engine-chat` (the sheet), `prompt-builder-refine` (the window),
`prompt-builder-add-lora`, `prompt-preview-fast`.

| Command | Arguments | Does |
| --- | --- | --- |
| `promptBuilder.inspect` | none | `window` and `sheet`: `shown`, `open`, `node`, `model`, `locked`, `models`, `character`, the fields, `traits`, `picks`, `lookOpen`, `adult`, `groups` (`id`, `title`, `chips`), `loras`, `prompt`, `negative`, `problem`, `canUse`, `copied`, `tokens`, `preview` (`canDraw`, `canPreview`, `running`, `status`, `error`, `aspect`, `seed`, `keepSeed`, `fast`, `fineTune`, `comparing`, `changes`, `shots`) |
| `promptBuilder.open` | `node` (a node id in the tab in front) | without it, Generate ▸ Prompt Builder…: the window; with it, the inspector's Prompt Builder… for that Cloud GPU node: the sheet |
| `promptBuilder.set` | `builder`, the fields (`subject`, `action`, `place`, `text`, `triggerWords`, `avoid`), `isPerson`, `gender`, `age`, `faceReference`, `aspect`, `keepSeed`, `fast`, `adult`, `loraStrength` (`index`, `value`), `character` (an id, `""` for none), `clear` | what the fields, switches, pickers, steppers and sliders write; Start from's menu; Clear All. Every `promptBuilder.*` returns once the builders' forms and drafts agree (2 s at most) |
| `promptBuilder.choose` | `builder`, `model` (the window's Write for), `chips` (`group/choice`s to tap), `place` (a place chip's id), `look` (open or fold), `traits` (`category/option`s), `section`, `addLoRA`, `setLoRA` (`index`, `id`), `removeLoRA`, `fineTune` (`""` for the base), `newSeed` | the menus, chips, the look's header and chips, the LoRA rows, the Fine-tune menu and the dice |
| `promptBuilder.copy` | `builder`, `what` (`prompt` or `negative`) | Copy Prompt, Copy Negative |
| `promptBuilder.use` | `builder` | the sheet's Use in Node: the prompt, negative and LoRAs into the node as one undo step; the sheet closes |
| `promptBuilder.refine` | `builder` | the window's Refine in Chat: a new prompt chat with the prompt |
| `promptBuilder.engineChat` | `builder` | the sheet's Engine Chat…: the sheet closes and the prompt dock opens for the node |
| `promptBuilder.preview` | `builder`, `action` (`start`, `stop`, `show`, `compare`, `done`, `restore`, `copyPrompt`, `delete`), `id` (a shot's; none for the one shown) | Preview (paid), Stop, a click in the strip, Compare, Done, Use These Choices, the picture's menu |
| `promptBuilder.close` | `builder` | the sheet's Cancel, or the window's close button |

### Studio agent (MetalGraphics: its floating panel, scene `studio-panel`; the overlay over the display, scene `studio-overlay`)

Window ▸ Studio Agent (⌥⌘A, the title bar's `Studio Agent`) opens a floating `NSPanel` whose content is one
MetalGraphics host (translucent): the header (`WindowToolbar`: the agent's orb, `Studio Agent`, the pace menu titled
with its pace — `Fast`, `Watchable`, `Step by Step`, `Wander when idle` — then `New Conversation`, `Fold`, `Close`),
and the agent's chat on MGChat's surface (the chat's own header, transcript, composer and permission card; its step
rows have `Put Back` and `Show Where`). Under the chat's header: the model's note, the plan card (`Approve`,
`Change…` with its field `What should change?` and `Send`, `Reject`; approved, each task with `Show <worker>'s
Steps`, `Show the Plan's Tasks`/`Hide the Plan's Tasks`), the prompt card (`Show the Checklists and Drafts`, then each
actor's run card, 5.9's); over the composer the gate bar (`Resume` and `Stop`, or `Next` and `Skip`, or the hourglass
while a cost sheet waits for Run). Folded, the pill: what the agent does, `Resume` or `Next`, `Stop`, `Unfold`.
Anchors from the panel's tree: `studio-header-icon` (the architect's dock), `studio-task-icon:<task>` (a worker's),
`studio-pace`, `studio-fold`, `studio-unfold`, `studio-resume`, `studio-next`, `studio-plan-card`, `studio-plan-approve`,
`studio-plan-reject`, `studio-prompt-card`, `studio-prompt-card-fold`, `studio-revert:<call>`, `studio-revisit:<call>`.
The overlay (scene `studio-overlay`, a borderless, click-through panel over the main window's display, `WindowChrome.transparent`) draws each actor's orb, ring, caption and echoes; it takes no input and draws only while an actor flies or talks (`perf` on it is idle at rest). The agent's replies are its own: no command sends to a model (`chat.compose` on its chat id types in its composer).

| Command | Arguments | Does |
| --- | --- | --- |
| `studio.inspect` | none | `shown`, `folded`, `pace`, `wanders`, `working`, `chat`, `empty`, `canNew`, `modelNote`, `pill`, `gate` (`kind`: `""`, `waiting`, `paused`, `next`; `text`), `plan` (`shown`, `waiting`, `folded`, `changing`, `progress`, `tasks`: `id`, `worker`, `title`, `status`, `open`, `steps`), `prompt` (`shown`, `folded`, `lines`), `steps` (each call: `id`, `name`, `canRevert`, `reverted`, `canRevisit`), `anchors` (the `studio-*` names placed), `overlay` (`visible`, `drawn` — the actors its tree shows —, `actors`: `actor`, `state`, `caption`, `offscreen`, `position`, `ring`) |
| `studio.open` | `chat` (a Studio agent session's id) | without it, Window ▸ Studio Agent; with it, Sessions' Open on that session |
| `studio.close` | none | the header's Close (a reply in progress stops) |
| `studio.fold` | `folded` (default true) | Fold, or the pill's Unfold |
| `studio.pace` | `pace` (`fast`, `watchable`, `step`), `wander` | the pace menu's items |
| `studio.new` | none | New Conversation (this one stays in Sessions) |
| `studio.plan` | `answer` (`approve`, `reject`, `change` with `note`), or `task` (a row to open or close), or `fold` | the plan card's buttons, Change…'s field and Send, a task's chevron, the card's fold |
| `studio.next` | `skip` | Step pace's Next, or Skip |
| `studio.resume` | none | Resume after you used the window |
| `studio.step` | `id` (a call id), `action` (`revert`, `revisit`) | a step's Put Back or Show Where |
| `studio.prompt` | `open` (default true) | the prompt card's fold |

### Movies (MetalGraphics, scene `main`: the Movies panel in the rail, the movie's workspace in the centre)

The Movies panel lists the saved movies (newest change first; open ones have a dot, the one in front is selected); a
click on a row (`type: "ListRow"`, by its title) puts it in front, its menu has `Open`, `Close`, `Reveal in Finder`
and `Move to Trash…` (an alert in the tree: `Cancel`, `Move to Trash`). `New Movie` (File ▸ New Movie, ⌃⌘N) and
`Movies Folder` are the header's icon buttons. The movie in front is drawn by the window's tree in the centre: the
stage rail (each stage a `ListRow` by its title; a locked one does nothing), the job bar (`Stop`), the error bar
(`Dismiss`), the sequence bar's menu (a film in several sequences), and the page.

- **Pages:** each page's buttons by their titles (`Write Story…`, `Approve Story`, `Write Script…`, `Approve Shot
  List`, `Make Sheets…`, `Make Keyframes…`, `Make Voices…`, `Speak Lines…`, `Make Effects…`, `Make Music…`, `Make
  Clips…`, `Final Render in Quality…`, `Export…`, `Approve Edit`…), `Edit Template` (its menu: the other template);
  fields by their accessibility labels (`Title`, `Idea`, `Shape`, `Length`, `Budget`, `Premise`, `Logline`, a card's
  `Name`, `Role`, `Wants`, `Look`, `Voice`, `Framing`, `Camera`, `Motion`, `Sound effects`, `Scene heading`…), menus
  titled with their choice (style, the model that writes, a scene's sequence and place, a line's speaker and mode, the
  voice and video engines); a card's icon buttons by label (`Earlier`, `Later`, `Remove Shot`, `Retake Keyframe`,
  `Retake Clip`, `Play Clip`, `Open in Viewer`…): add `within` the card's heading or number where they repeat.
- **Takes:** a picture take by its tooltip (`Choose this take · $0.04`, `Chosen`): a click chooses it, a double click
  opens the viewer, its menu has `Choose`, `Open in Viewer`, `Reveal in Finder`, `Move to Trash`. A sound take is the
  library's `MediaPlayer` (`Play`/`Pause`, its waveform; `media.*` drive it), `Take n` beside it chooses it; one plays
  at a time, and none is mounted under the viewer.
- **Edit:** the preview is AIStudio's `MediaPlayback` on the composed film in an AVKit view (`NativeView`), `Play
  Film`, the clock, `Burn In Subtitles`, `Speaker Names in .srt`, the zoom slider, and the timeline (`.help`
  "Timeline: …"): a click on a clip selects it and moves the playhead to it, a double click opens it, a drag of its
  body moves it (one `moveShot` on release), a drag of an edge trims it (one write on release), the ruler seeks; its
  context menu has `Open in Viewer`, the four transitions and `Reset Trim`. `movie.inspect`'s `timeline.clips[].frame`
  are the clips' window frames, for an `act` `drag`.
- **The cost sheet** a Make button opens is the library's cost gate over the workspace: `gate.inspect`, `gate.choose`,
  `gate.run`, `gate.cancel` act on it while it is up (else on the window's). Generation is paid GPU work: check it
  where it refuses, or on the fake GPU server (`--smoke-movie`).

The Studio agent's anchors come from the tree's frames: `movies-new`, `movie-row:<title>`, `movie-view`,
`movie-stage-<stage>`, `movie-job`, `movie-error`, `movie-sequence-picker`, `movie-cost-gate`, `movie-gate-run`, each
page's buttons and fields (`movie-write-story`, `movie-idea`, `movie-length`, `movie-budget`, `movie-approve-story`,
`movie-premise`, `movie-outline`, `movie-character-bible`, `movie-write-script`, `movie-approve-script`,
`movie-critique-notes`, `movie-write-shots`, `movie-approve-shots`, `movie-shot-note`, `movie-shot-card`,
`movie-line-mode`, `movie-make-sheets`, `movie-fast-pictures`, `movie-approve-cast`, `movie-cast-card`,
`movie-place-card`, `movie-make-keyframes`, `movie-approve-keyframes`, `movie-keyframe-card`, `movie-voice-engine`,
`movie-make-voices`, `movie-speak-lines`, `movie-approve-voices`, `movie-voice-card`, `movie-lines-card`,
`movie-make-effects`, `movie-make-music`, `movie-approve-sound`, `movie-music-card`, `movie-effects-card`,
`movie-make-clips`, `movie-video-engine`, `movie-clip-mode`, `movie-final-render`, `movie-lip-sync`,
`movie-lip-sync-engine`, `movie-approve-clips`, `movie-clip-card`, `movie-export-sequence`, `movie-export-4k`,
`movie-export`, `movie-edit-player`, `movie-burn-subtitles`, `movie-speaker-names`, `movie-timeline`,
`movie-clip-inspector`) and each card's (`movie-shot:<shot>`, `movie-cast:<id>`, `movie-place:<id>`,
`movie-keyframe:<shot>`, `movie-voice:<id>`, `movie-lines:<shot>`, `movie-music:<cue>`, `movie-effects:<shot>`,
`movie-clip:<shot>`), which is also its scroll id: the agent's scroll request scrolls the page to it.

| Command | Arguments | Does |
| --- | --- | --- |
| `movie.inspect` | none | `movies` (`id`, `title`, `detail`, `open`, `active`), `trash` (the title asked about), `movie`: `id`, `title`, `stage`, `sequence`, `sequences`, `busy`, `job`, `error`, `gate`, `stages` (`stage`, `unlocked`, `approved`, `selected`), `page` (`title`, `subtitle`, `buttons`: `title`, `enabled`, `help`), `fields`, `characters`, `shots`, `spent`, `lastExport`; on Edit `timeline` (`duration`, `position`, `playing`, `zoom`, `selected`, `clock`, `clips` with their `frame`, `buildError`) |
| `movie.new` | none | File ▸ New Movie: a movie in front on its Idea page |
| `movie.open` | `id`, `close` | a click on its row; `close`: the row's Close |
| `movie.stage` | `stage` (`idea` … `edit`), `sequence` (an id, "" for the whole film) | a click on the stage's row; the sequence bar's menu |
| `movie.set` | the page's fields (`title`, `idea`, `style`, `aspect`, `length`, `budget`, `llm`, `premise`, `tone`, `theme`, `logline`, `critique`, `fastPictures`, `voiceEngine`, `mixDialogue`/`mixEffects`/`mixMusic`/`mixDuck`, `videoEngine`, `clipSpeed`, `lipSync`, `lipSyncEngine`, `codec`, `burnSubtitles`, `speakerNames`, `zoom`, `transition`, `trimStart`, `trimEnd`), `shots` (`id` and `framing`, `camera`, `keyframePrompt`, `motionPrompt`, `sfx`, `duration`, `transition`, `talking`, `continuesPrevious`), `characters` (`id`, `name`, `look`, `voice`, `role`), `places` (`id`, `name`, `look`) | what the controls write; an edit takes back an approval as the page's did |
| `movie.press` | `button` (a name from `page.buttons`) | the page's Make or Approve button; one that makes something opens the cost sheet (`gate.*`) |
| `movie.pick` | `owner` (`char:<id>`, `place:<id>`, `keyframe:<shot>`, `clip:<shot>`, `voice:<id>`, `line:<shot>:<line>`, `effects:<shot>`, `music:<cue>`), `take` (its id or number from 1), `do` (`choose`, `open`, `delete`) | a click on the take, its menu's Open in Viewer or Move to Trash |
| `movie.timeline` | `move` (a shot) with `before` (a shot, "" for the end), `trim` (a shot) with `start`, `end` (seconds), `transition` (a shot) with `to`, `select`, `zoom` | a clip dragged, an edge dragged, the clip's menu, a click on it, the zoom slider (Edit page) |
| `movie.play` | `play` (true/false), `seek` (seconds); `clip` (a shot, Shots page) | the preview's play button and the ruler; a clip card's play button |
| `movie.export` | `folder`, `codec` (`h264`, `hevc`), `sequence` | Export…'s work into `folder` (the button asks with a save panel); `exported` is the MP4's path |
| `movie.trash` | `id`; then `confirm` or `cancel` | the row's Move to Trash…, which asks; the alert's Move to Trash or Cancel |

### Workflow editor (MetalGraphics, scene `main`)

The canvas is the library's `NodeGraph`, labelled `Workflow` (docs/metalgraphics-migration-plan.md, phase 4). Its `graph.*` commands are the library's
(MetalGraphics' docs/Automation.md ▸ Node graphs; pass `graph: "Workflow"`), run through the paths its pointer and keys
take, so each edit reaches the tab as one undo step: `graph.list`, `graph.inspect`, `graph.select`, `graph.viewport`,
`graph.move`, `graph.connect`, `graph.disconnect`, `graph.delete`, `graph.group`, `graph.moveGroup`,
`graph.resizeGroup`, `graph.collapse`, `graph.reroute`, `graph.activate` (a double click: a subgraph opens, a result
opens in the viewer, the canvas opens the node search), `graph.setValue` (a widget typed or picked on its card; a value
that does not read as the input's type is refused), `graph.edit` (opens a widget's field over the card for `type`),
`graph.menu` (a right click's menu, as below). Edit ▸ Delete with the canvas focused sends it the Delete key, which
`graph.delete` presses: the selected wire, else the selected group, else the selected nodes (`nothing_selected` with
none); with a text field focused it deletes the field's selection.

| Command | Arguments | Does |
| --- | --- | --- |
| `editor.inspect` | none | the level (`path`, `breadcrumbs`, `nodes` with `subgraph`, `links`, `groups` with `color`), `selection`, `selectedGroup`, `viewport`, `wireStyle`, `modelWires`, `minimap`, `snap`, `addOns`, the node search (`palette`: `shown`, `query`, `wire`, `types`) and the next `undo` |
| `editor.enterSubgraph`, `editor.expandSubgraph` | `node`, a subgraph instance at this level | a card's Open Subgraph and Expand Subgraph (⇧⌘G) |
| `editor.exitSubgraph` | `to` (a breadcrumb's level), optional | the breadcrumbs' Back (Esc) and Graph; `invalid_state` at the top level |
| `editor.collapseSubgraph`, `editor.copy`, `editor.cut`, `editor.duplicate`, `editor.group`, `editor.toggleCollapse` | none: the selection | the card menu's Collapse to Subgraph (⌥⌘G), Copy (⌘C), ⌘X, Duplicate (⌘D), Group Selection (⌘G), Collapse/Expand Node (⌥C); `invalid_state` with nothing selected |
| `editor.align` | `mode`: `left`, `centerX`, `right`, `top`, `centerY`, `bottom`, `distributeX`, `distributeY` (or its title) | the card menu's Align; `invalid_state` with too few selected |
| `editor.arrange` | `selectionOnly` | Arrange Graph / Arrange Selection (⇧⌘L), the zoom bar's arrange button |
| `editor.paste` | `at` (`[x, y]`, graph points), or `connections: true` | the canvas menu's Paste (⌘V), Graph ▸ Paste Nodes with Connections |
| `editor.undo`, `editor.redo` | none | Edit ▸ Undo and Redo on the tab's history; `invalid_state` with nothing to undo |
| `editor.view` | `wireStyle` (`rightAngle`, `curved`, `straight`), `modelWires`, `minimap`, `snap` | View ▸ Wire Style, Model Wires, Minimap, Snap to Grid |
| `editor.fit`, `editor.zoom` | `by` (a factor) for zoom | the zoom bar's Fit, + and − |
| `editor.palette` | `at` (`[x, y]`), `query`, optional | Add Node… (⌘K, a double click, the zoom bar): the node search, as a sheet on the window |
| `editor.search`, `editor.choose`, `editor.dismiss` | `query`; `type` (the first match when left out) | type in the node search, pick a row (Return takes the first), Cancel; `invalid_state` with it closed |
| `editor.groupColor`, `editor.deleteGroup` | `group`, `color` (`blue`, `green`, `yellow`, `red`, `purple`, `gray`); `withNodes` | a group's menu: Color, Delete Group (and Its Nodes) |
| `editor.addOn` | `index` or `title` (`editor.inspect`'s `addOns`) | the canvas menu's Add to Workflow; `invalid_state` when it can't be added now |
| `editor.drop` | `at`, and `node` (a type) or `files` (paths) with `onto` (a node) | a Node Library row or files dropped on the canvas: a node there, or Load nodes (a file replaces the one of the Load node it lands on) |

A right click opens the menu for what is under it: a card's (Open and Expand Subgraph, Collapse Node, Copy, Duplicate,
Arrange Selection and Align with several selected, Group Selection, Collapse to Subgraph, Delete), a wire's (Insert
Reroute, Delete Wire), a group's (Color, Delete Group, Delete Group and Its Nodes) or the canvas's (Add Node…, Add to
Workflow, Paste, Arrange Graph, Fit Graph to Window). Cards edit in place: a toggle on a click, a number or short string
in a field laid over it (Return keeps it, Escape gives it up), a choice from a menu; a note's words on a double click.

### Inspector (MetalGraphics, scene `main`)

The inspector beside the canvas is rows the bridge describes for the selection: the workflow (Name, File, Save,
Batch, Randomize seed, Add to Workflow, Model), one node (Title, Type, ID, Last run, its extras — model, size, prompt
tools and style, picture and mask, GPU server, LoRA — then its inputs and outputs), a group (Title, Color, Nodes inside,
Delete), or several nodes.

| Command | Arguments | Does |
| --- | --- | --- |
| `inspector.inspect` | none | `rows`: each one's `id`, `kind` (`header`, `info`, `note`, `text`, `multiline`, `number`, `seed`, `path`, `toggle`, `choice`, `stepper`, `buttons`, `thumbnail`, `status`), `label`, `value`, `enabled`, a switch's `on`, a stepper's `number`, a choice's or a buttons row's `options` (`value`, `title`, `enabled`), a picture's `detail` |
| `inspector.set` | `label` or `id`, `value` (text, a number, `true`/`false`, or an option's value or title) | types into a field and presses Return, flips a switch, steps a count, or picks an option, as the row does: one undo step; a value that doesn't read as the input's type is refused |
| `inspector.press` | `label` or `id`, `button` (an id or title) | presses a row's button: Save, Enhance, Choose…, Paint Mask…, Random, Delete Group…, or a choice's action (Add from Link…) |

Typing in a field is kept on Return, or after a pause.

### Results and the viewer (MetalGraphics, scene `main`, the viewer over the window in it)

The pane under the canvas shows the front tab's live preview or its shown result (a picture in the library's
`ImageViewer`, two compared, a video or a sound in `MediaPlayer`, a 3D model in the 3D viewer below), with a strip of the tab's results. The viewer covers the window: the result zoomed and panned, ← → through
the tab's results, Escape to close.

| Command | Arguments | Does |
| --- | --- | --- |
| `results.inspect` | none | `pane` (`shown`, `collapsed`, `shows`: `empty`, `running`, `image`, `compare`, `video`, `audio`, `model3d`; `title`, `canReveal`, `canOpenViewer`, `results` newest first with `id`, `kind`, `file`) and `viewer` (`shown`, `shows`, `title`, `position`, `size`, `zoom`, `percent`, `canPrevious`, `canNext`) |
| `results.show` | `id`, or `index` (0 the newest); `open: true` opens it in the viewer too | a click on the strip (a double click with `open`) |
| `results.reveal`, `results.copy` | none | the title bar's Reveal in Finder, the picture's Copy Image; `invalid_state` with no file or picture shown |
| `results.hide` | none | the title bar's chevron, View ▸ Hide Results Pane |
| `viewer.open` | none | Open in Viewer (⌘Y, the title bar's button, the picture's menu); `invalid_state` with no result |
| `viewer.step` | `by` (1 or -1) | → and ←, the side buttons |
| `viewer.zoom` | `to`: `in`, `out`, `actual`, `fit` | the bar's −, +, 1:1, Fit (and the keys −, =, 1, 0) |
| `viewer.close` | none | Escape, the bar's ×; `invalid_state` with it closed |

The library's media commands reach the pane's and the viewer's pictures and players by label: `Result` (the pane) and
`Viewer` (the viewer). `image.list`, `image.inspect {viewer}` (`zoom`, `offset`, `fitted`, `mode`, `split`, the image's
size), `image.zoom {viewer, to | step, anchor}` (a zoom, `fit` or `actual`; or a wheel step), `image.pan {viewer, by}`,
`image.split {viewer, to}` (the divider of a split compare, 0 to 1); `media.list`, `media.inspect {player}` (`kind`,
`duration`, `position` in seconds, `playing`, `muted`), `media.play`, `media.pause`, `media.toggle {player}`,
`media.seek {player, to | fraction}`. Each is the pointer's or the control's own path (docs/MediaViews.md in the
library).

### 3D Objects (MetalGraphics, scene `main`: the 3D Objects panel in the rail, the object's workspace in the centre)

The panel lists the saved objects (a row per object by its name; its menu: `Open`, `Close`, `Reveal in Finder`,
`Move to Trash…`, which asks), `New 3D Object` and `3D Objects Folder`. The workspace: the agent's column (MGChat's
chat surface, the object's agent chat), the header (`Show the agent`/`Hide the agent`, the name: a click renames, the
Ask-over menu), the viewer (viewer `object`, and `object-compare` while comparing: the views, `Inspect`,
`Lighting`; `Adjust…` and `Quads…` with their popovers, `Pivot`, `Pin`, `Loops`, `Detail`, `Retopo`, `Compare`,
`Export`; the version's chip; the bar of the mode it is in: the guide loops' `Undo`, `Close Loop`, `End Curve`,
`Find Character Loops`, `Clear`, `Done`; the detail stamps' `More`/`Less`, `Small`/`Medium`/`Large`; the
retopology bar), the job and error bars, and the object's panel (the brief, `REFERENCES`, `CONCEPTS` with `Make 3D…`
and `Redo Texture…`, `VIEWS` with `Multi-view` and `Make Views…`, `VERSIONS`, `PROPERTIES`, `PINS` with each pin's
field `What needs fixing here?`, `Resolved` and `Delete the pin`, and `Ask the Agent to Fix These`). Make 3D, Redo
Texture and Make Views show the object's cost sheet first (`gate.*`): check them where they refuse or on the fake GPU
server. Pictures and GLBs dropped on the window while an object is in front become concepts and versions. File ▸ New
3D Object maps to `object3d.new`. Anchors from the tree: `object3d-view`, `object3d-chat`, `object3d-viewer`,
`object3d-viewer-compare`, `object3d-empty`, `object3d-make-empty`, `object3d-adjust`, `object3d-quads`,
`object3d-pin-toggle`, `object3d-loops-toggle`, `object3d-detail-toggle`, `object3d-retopo-toggle`, `object3d-compare`,
`object3d-export`, `object3d-job`, `object3d-error`, `object3d-ask-over`, `object3d-panel`, `object3d-reference:<i>`,
`object3d-concept:<i>`, `object3d-make`, `object3d-retexture`, `object3d-views`, `object3d-view:<side>`,
`object3d-multiview`, `object3d-make-views`, `object3d-make-multiview`, `object3d-version:<n>`, `object3d-pin:<i>`,
`object3d-ask-fix-pins`, `object3d-retopo-bar`, `object3d-retopo-tool`, `object3d-retopo-stroke`,
`object3d-retopo-symmetry`, `object3d-retopo-slide`, `object3d-retopo-save`, `objects-new`, `object-row:<name>`.

| Command | Arguments | Does |
| --- | --- | --- |
| `object3d.inspect` | none | `objects` (`id`, `name`, `detail`, `open`, `active`), `trash`, `object`: `id`, `name`, `brief`, `versions` (`number`, `note`, `origin`, `current`, `pins`), `current`, `compare`, `references`, `concepts` (`id`, `file`, `chosen`), `views`, `multiView`, `pins` (`id`, `note`, `resolved`), `modes` (`pin`, `guide`, `detail`, `retopo`), `viewMode`, `chat`, `chatHidden`, `askOver`, `busy`, `job`, `error`, `gate`, `guideDraft`, `guides`, `stamps`, `caption`, `forms`, and in retopology `retopo` (`state`, `status`, `tool`, `select`, `stroke`, `symmetry`, `xray`, `edits`, `canSave`, `canUndo`, `selected`) |
| `object3d.new` | `model` (a .glb's path) | File ▸ New 3D Object (the panel's `New 3D Object`); with `model`, a model viewer's Open as 3D Object (v1 the GLB) |
| `object3d.open` | `id`; `close: true` | a click on its row; the row's Close |
| `object3d.trash` | `id`, then `confirm` or `cancel` | the row's Move to Trash… (asks first), the alert's buttons |
| `object3d.version` | `number` | a click on the version's tile: shows it |
| `object3d.compare` | `with` (a version, 0 for Off) | the Compare menu |
| `object3d.pin` | `mode` (Pin on or off); `add` ([x, y, z] on the model, `normal`), or `id` with `note`, `resolved`, `delete` | the Pin button, a click on the model in Pin mode, a pin's field and Return, its Resolved, its trash |
| `object3d.retopo` | `mode`; `do`: `start:current`, `start:autoRemesh`, `start:empty`, `tool:<draw\|strokes\|select\|relax\|loopCut>`, `select:<vertices\|faces>`, `stroke:<strip\|contour\|fill\|bridge>`, `symmetry:<off\|x\|y\|z>`, `xray`, `merge`, `delete`, `undo`, `redo`, `makeFace`, `cancelPoints`, `endTube`, `bridge`, `dissolveLoop`, `save`, `done`, `discard` | the Retopo button and the retopology bar's controls; the cage itself is edited on the viewport (real input) |
| `object3d.press` | `button`: `pin`, `loops`, `detail`, `retopo`, `adjust`, `applyAdjust`, `quads`, `remesh` (free, on this Mac), `make`, `makeEmpty`, `retexture`, `runMake`, `makeViews`, `runMakeViews`, `askFixPins`, `stop`, `dismissError`, `toggleChat`, `pivot:<bottom\|ground\|center>`, `lighting:<entry>`, `view:<mode>`, `guide:<undo\|close\|end\|find\|clear\|confirmClear\|done>`, `detail:<undo\|clear\|confirmClear\|done>`, `chooseConcept:<id>`, `useAsConcept:<id>`, `removePicture:<id>`, `useConceptAsFront`, `removeView:<side>` | the workspace's buttons, menus' items and bars; `runMake`, `runMakeViews`, `applyAdjust` and `pivot:*` start GPU work (the cost sheet over Ask over) |
| `object3d.set` | `fields`: `brief`, `name`, `viewMode`, `multiView`, `adjustSize`, `adjustAxis`, `adjustPivot`, `adjustFaces`, `quadsTarget`, `quadsSymmetry`, `quadsHardSurface`, `quadsNormalMap`, `makeFaces`, `makeTexture`, `detailMore`, `detailSize`, `viewsMethod`, `askOver` | the fields typed, pickers and switches set, as their controls do |

Export, Add, Choose Picture… and Import GLB… open AppKit panels: drive those with `native`, or not in checks.

### 3D viewers (MetalGraphics, scene `main`)

A 3D model is Render3D's frames in a `RenderViewport` (a `Render3DViewportHost` per viewer): drag to orbit, Shift-drag
or a two-finger scroll to pan, the wheel or a pinch to zoom, F to frame it. Under it the bar: the four views
(`Textured`, `Clay`, `Wireframe`, `Normals`, a segmented control), `Inspect` (the material views), the status (faces
and vertices, `Ray tracing n/64` while it refines, a render's progress), `Lighting` (anchor `model3d-lighting`),
`Render` (stills and turntables, through a save panel), `Export GLB…`, `Export USDZ…`, `Open USDZ`, `Show in Finder`.
The viewers: `result` (the results pane), `viewer` (the full-window viewer), `chat-viewer` (a chat's media viewer),
`file` (a coding chat's file preview), `object` and `object-compare` (the 3D object's workspace). A still model
refines to 64 samples and then draws nothing.

| Command | Arguments | Does |
| --- | --- | --- |
| `viewer3d.inspect` | none | `viewers`: `id`, `file`, `live`, `loading`, `empty` (why nothing shows), `view`, `status`, `busy`, `lighting` (`entry`, `title`, `checked`, `enabled`), `editing`, `picks`, `faces`, `vertices`, `camera` (`azimuth`, `elevation`, `zoom`, `distance`, `target`), `samples` (`done`, `target`), `size`, `framesDrawn` |
| `viewer3d.orbit` | `viewer`; `azimuth`, `elevation`, `zoom` (a shot around the model, `animated`), or `dx`, `dy` (a drag in points) | the camera, as the agent's `set_camera` and a drag move it; the viewer's state |
| `viewer3d.frame` | `viewer`, `animated` | F: the model framed again |
| `viewer3d.lighting` | `viewer`; `entry` (a Lighting entry: `environment:<name>`, `rig:<name>`, `ground`, `rayTracing`, `whileMoving`, `smooth`, `depthOfField`, `bloom`, `vignette`), `view` (`textured`, `clay`, `wireframe`, `normals`, or an Inspect view: `base_color`, `roughness`, `metallic`, `ao`, `uv_checker`) | the Lighting menu's entry, the segmented control or Inspect |
| `viewer3d.capture` | `viewer`, `size` (the long side, 64…4096, 1024) | a still from the viewer's camera, as Render ▸ Still, into a temporary PNG: `path`, `width`, `height` |

Without `viewer`, a command takes the first viewer that shows a model (the object's first). Render's save panels and
Export's are not driven by commands: `viewer3d.capture` is the still to check.

### Alerts and the file picker (MetalGraphics, on scene `main`)

What model code asks (`AlertPresenting`: closing a workflow with changes, a chat's or a character's questions, Remove…,
Revert…) is the window's alert, drawn by its tree as a sheet on the window (scene `presentation`), its buttons by
their labels; a second one waits until the first has closed. File ▸ Open…, Save As… and the inspector's Choose… (an
image, a mask, a video, a sound) open the in-app file picker, a sheet of the tree: the location (`Location`,
segments by root), the breadcrumbs, the rows (a click selects, a double click opens a folder or chooses a file;
pictures as a grid), `New Folder` (its field `Folder name`, `Create`, `Cancel New Folder`), the field `Name` (Save
As), `Browse in Finder…` (the system's panel: `native`), `Cancel`, `Open`/`Save`, and over a file that is there the
alert `Replace`/`Cancel`.

| Command | Arguments | Does |
| --- | --- | --- |
| `alert.inspect` | none | the alert up: `title`, `message`, `kind` (`alert`, `confirm`), `buttons` (`label`, `role`), `shown`; and `queued` |
| `alert.choose` | `button` (a label) | its button's click; `invalid_state` with none up, `invalid_argument` for a label it hasn't |
| `file.open` | none | File ▸ Open…: the picker on the library and Output; returns `filePicker.inspect` |
| `file.saveAs` | `id` (a workflow tab; else the one in front) | File ▸ Save As…: the picker on the library, named after the workflow, in its folder |
| `filePicker.inspect` | none | `shown`, `title`, `message`, `mode` (`open`, `save`), `multiple`, `types`, `roots`, `root`, `folder`, `crumbs`, `entries` (`name`, `path`, `folder`, `selected`), `name`, `canCommit`, `replace` |
| `filePicker.root` | `root` (a title or index) | the location picker |
| `filePicker.folder` | `name` (a folder here) or `depth` (a breadcrumb) | a folder's double click, or a breadcrumb |
| `filePicker.select` | `name` or `names` | a row's click (⌘-click for more, where it takes several) |
| `filePicker.name` | `name` | typed in Save As's field |
| `filePicker.newFolder` | `name` | New Folder, its field, Create |
| `filePicker.choose` | `replace` (when it asks) | Open or Save; over a file that is there it asks first: answer `replace` true or false |
| `filePicker.cancel` | none | Cancel |

### The editor's sheets (MetalGraphics, on scene `main`)

The mask editor (the inspector's Paint Mask… on a Load Image) and the XY plot (the title bar's XY Plot button) are
sheets the canvas's tree presents. A cost sheet (a cloud upscale, a Studio run, a prompt engine draft waiting on its
price) is a sheet the window's tree presents, whatever is in front; so is Add from Link / Add File (see below).

| Command | Arguments | Does |
| --- | --- | --- |
| `plot.open` | none | the title bar's XY Plot: X on the first Sampler's seed (four seeds from the current one), Y none |
| `plot.inspect` | none | `shown`, `inputs` (`key`, `label`, `text`), `x` and `y` (`input`, `values`, `replace`, `reads`, `failed`), `summary`, `ready` |
| `plot.set` | `axis` (`x`, default, or `y`), `input` (a key or label; `""` for Y's None), `values`, `replace` | the axis's Input menu, Values field and Search and replace switch; `invalid_argument` for an unknown input |
| `plot.queue` | none | Queue Plot; `invalid_state` while an axis doesn't read |
| `plot.cancel` | none | Cancel, Escape |
| `gate.inspect` | none | the cost sheet: `shown`, `title`, `plans` (`parallel`, `title`), `chosen`, `lines` (`label`, `jobs`, `gpu`, `time`, `cost`), `total`, `run`, `notes` |
| `gate.choose` | `parallel` | a click on a plan: its lines and price |
| `gate.run` | none | Run: closes the sheet, tells the plan, starts the run (it costs money: use it on a run you mean); `invalid_state` with none open |
| `gate.cancel` | none | Cancel, Escape |
| `maskEditor.open` | `node` (a Load Image with a picture; the reference image when left out) | the inspector's Paint Mask… |
| `maskEditor.inspect` | none | `shown`, `strokes`, `hasBase` (the mask it had), `brush`, `erasing`, `canUse`; `saveError` when Use Mask could not save |
| `maskEditor.stroke` | `points` (`[[x, y], …]`, 0…1 from the picture's top left), `width`, `erase` | a drag on the picture: one stroke |
| `maskEditor.brush` | `size` (0.01…0.25 of the picture's width), `erasing` | the slider, Brush / Eraser |
| `maskEditor.undo`, `maskEditor.clear` | none | Undo Stroke, Clear |
| `maskEditor.use` | none | Use Mask: saves the mask at the picture's size and wires it in as inpainting (one undo step); `invalid_state` with nothing painted |
| `maskEditor.cancel` | none | Cancel, Escape |

The library's `mask.list`, `mask.inspect` and `mask.stroke` reach the painter by its label, `Mask`: a stroke through the
painter itself, as a drag paints one.

The tokens have no commands (the Models window's, a server's): type into the secure fields and press their buttons, so
no secret goes through automation.

Before the window has opened, every command returns `not_ready`.

## Labels

| Surface | Control | Label |
| --- | --- | --- |
| Settings window (scene `settings`) | the tab bar | `Settings tab` (segments `General`, `Coding Agent`) |
| Settings ▸ General (scene `settings`) | the controls | their labels: `Appearance`, `Wires` (segments `System`/`Light`/`Dark`, `Right-angle`/`Curved`/`Straight`), `Show model wires`, `Snap nodes to the grid`, `Show minimap`, `Models may use` (slider), `Token` (secure field) |
| | the buttons | their titles: `Show Library`, `Change Library…`, `Choose Qwen-Image Folder…`, `Choose Output Folder…`, `Get Claude Code`, `Update Claude Code…`, `Check Version Again`, `Save Token`, `Remove Token`, `Get a Token…`, `Start Server`, `Restart Server`, `Stop Server`, `Show Log`, `Get uv`, `Build llama.cpp…`, `Check Again`, `Show Models Folder`, `Add Style`, `Restore Built-in Styles`, `Open Wildcards Folder`, `Customize Enhance` / `Use Default Enhance` (and `… Reference Enhance`, `… Describe`) |
| | a prompt style's row | its fields `Name` and `Template`, and `Remove` (use `within` the style's name) |
| Models window (scene `models`) | the buttons | `Open Models Folder`, `Add Model from Link…`, `Add LoRA from Link…`, `Add LoRA File…`, `Add Model Folder…`, `Save Token`, `Remove Token`, `Save Key`, `Remove Key` |
| | a catalog row | `Download…` or `Resume…`, `Stop`, `Use`, `Show in Finder`, `Delete…`, and its license (`.help` "Read the license"); use `within` the entry's name |
| | a library row | its `Actions` menu (`.help` "Rename, install, copy or remove"), its items by title; use `within` the item's title |
| | a folder's row | `Use for Images`, `Remove` |
| | the sheets | download: `I accept the license`, `Read the License`, `Cancel`, `Download`; rename: `Name`, `Cancel`, `Rename`; the dialog: `Move to Trash`, `Cancel` |
| | the fields | `Hugging Face token`, `Civitai API key` (secure fields) |
| Servers panel (scene `main`, in the rail) | the tab switch | segments `Servers` and `Language Models` (`.accessibilityLabel` "Servers tab", while a GPU server is saved) |
| | the header | `Check every server` (`Checking the servers…` while it runs), `Add a server` (icon buttons, by `.help`) |
| | a server's row | a click on a Mac row runs the tab there; its menu (right click): `Run This Tab Here`, `Check Connection` (`Checking…`), `Open Dashboard`, `Edit…`, `Remove`; a GPU server's functions are a disclosure titled with their summary |
| | the editor (a window of its own, scene `presentation`, attached to the app's) | `Kind` (segments `Mac server`/`GPU server`, new servers only); the fields by their prompts: name `Studio Mac` or `Modal`, URL `https://studio.tail1234.ts.net` or `https://you--aistudio-gpu-api.modal.run`, token (secure field) `from aistudio-cli serve`, `wk-….ws-… (Modal proxy token)` or `unchanged`; `Test`, `Cancel`, `Save` |
| Queue panel (scene `main`, in the rail) | the header | `Clear Finished`, `Cancel All` |
| | a row | its button by `.help`: `Cancel` (running), `Remove`, `Stop the plot (finished cells are still saved as a grid)`; use `within` the row's title. Drag a row (`act` `drag`) to reorder |
| Node Library (scene `main`, in the rail) | | the search by its prompt `Search nodes`; a node's row (`.help` "Click to add at the centre of the graph, or drag onto it"): a click adds it on release; a drag carries it onto the graph editor (an AppKit drag once it leaves the panel: real input only) |
| Workflows panel (scene `main`, in the rail) | the header | `New folder`, `Open the workflows folder in Finder`, `Refresh` (icon buttons, by `.help`); the search by its prompt `Search workflows`; OPEN's + by `.help` "New workflow from a preset (⌘N)…" |
| | an open workflow | its row (`type: "ListRow"`, by its name) brings it in front; while hovered its × (`.help` "Close (⌘W)"); its menu: `Close`, `Close Others`, `Save`/`Save…`, `Duplicate`, `Reveal in Finder` |
| | the library | a folder's row shows or hides it; a workflow's row opens it on release, and drags (`act` `drag`) onto a folder to move there; a folder's menu: `New Folder Inside`, `Rename…`, `Reveal in Finder`, `Move to Trash`; a workflow's: `Open`, `Rename…`, `Duplicate`, `Move to` (`Workflows` and each folder), `Reveal in Finder`, `Move to Trash`; the rename sheet: `Name`, `Cancel`, `Rename` |
| Assets panel (scene `main`, in the rail) | the header | `Import files into the input folder`, `Open the input folder in Finder`, `Refresh the input folder`; on Output `Open the output folder in Finder`, `Refresh the results` (icon buttons, by `.help`); the tabs `Input`, `Output` (segments, `.accessibilityLabel` "Assets tab") |
| | Input | the search by its prompt `Search files`, the `Kind` picker (`All`, `Images`, `Masks`, `Videos`, `Sounds`, `3D Models`); a file's cell by its `.help` (its path, "— drag onto the graph…"): a click shows it, a double click opens the viewer, a drag (`act` `drag`, or a real one) carries its file onto the graph editor; its menu: `Add to Workflow as Load …`, `Use as Reference Image`, `Use as First Frame`, `Rename…`, `Reveal in Finder`, `Move to Trash` |
| | Output | the search `Search prompts`, `Grid`, `Favorites` (toggle chips), the workflow menu (`All workflows` or one); a result's row or cell: a click shows it, ⌘-click compares, double click opens the viewer; its menu: `Show in Results`, `Open in Viewer`, `Compare with Shown Image`, `Restore Graph as New Workflow`, `Copy to Assets › Input`, `Add to Favorites`/`Remove from Favorites`, `Reveal in Finder`, `Move to Trash` |
| | the rename sheet (scene `presentation`) | the field by its prompt `Name`, `Cancel`, `Rename` |
| Presets panel (scene `main`, in the rail) | the header and foot | `Gallery…`, `Save Current Workflow as Preset…` |
| | a preset's row | a click opens it (`type: "ListRow"`, by its name); `Get` (`.help` "Get … in the Models window") or `Add` (`.help` "Add a GPU server (Servers panel)") on one that can't run; its menu (right click): `Open`, `Delete Preset` (yours only) |
| The gallery (a sheet on the main window, scene `presentation`) | | the search field by its prompt `Search presets`; a card by its name (click opens it), `Get Model…`, `Add GPU Server…`; `Blank Text to Image (⌘T)`, `Open Workflow…`, `Cancel` |
| Save as Preset (a sheet on the main window, scene `presentation`) | | `Name`, `Category` (a menu picker), `Description` (prompt `What it makes`), `Cancel`, `Save Preset` |

### Settings ▸ Coding Agent (MetalGraphics, scene `settings`, the Settings window's second tab)

| Control | Label |
| --- | --- |
| the fields | `Brave Search API key` (secure field: type and Save Key in the tab only), the auto mode rules' editor (`.help` "In Auto mode a reviewer model…"), `Worktree branch prefix` |
| the switches | `Add a co-author line to commits`, `Run commands in a sandbox`, `Notify when a background session finishes or needs you`, `Project map for the agent (graphify)`, `Remember things across chats`, `Use MCP servers`, `Run hooks`; a row's: `Use <server>`, `Run “<prompt>”`, `Use the <skill> skill` |
| the pickers | `Agents at a time` (`Auto`, 2 … 16), `Agents per flow` (stepper) |
| the buttons | `Save Key`, `Remove Key`, `Install graphify`, `Studio Memory…`, `Show Tool Use…`, `Open mcp.json`, `Trust Project's MCP Servers`, `Reconnect <server>`, `Open settings.json`, `Trust Project's Hooks`, `Delete Schedule` (use `within` the prompt), `Show Skills Folder`, `New Skill…` |
| Tool Use (a sheet) | `Reveal Log`, `Clear Log` (then `Keep the Log` / `Clear the Log Now`), `Done`, the pickers `Agent` and `Model`, a tool's row by its name |
| Studio memory (a sheet: MGChat's memory sheet) | as the chat's (`Show in Finder`, `Done`, a memory's row, `Description`, `Memory`, `Delete Memory`, `Save`); the memory is the user's: an automated session reads it, and its Save and Delete do nothing |

### Language models (MetalGraphics, scene `main`: the Servers panel's tab, and two sheets the window presents)

The Servers panel's `Language Models` tab (its segment, while a GPU server is saved): the header's `Add a model` (+,
`.help` "Add a model from a Hugging Face link"), then per server its error, its installs in progress (name, state,
a bar), its models and This Mac's Mac copies. A model's row (by its `.help` "Chat with <name>") chats with it on a
click; its engine chip (`.help`: the state's tooltip); a failed action's line with `Dismiss`; its menu (right click):
`New Chat`, then (not Claude's) `Start` / `Shut Down GPU` / `Cancel the Start` (or what runs, greyed out),
`GPUs and Context…` (This Mac's: `Context…`), `Make Mac Copy…` (a GPU server's, while This Mac's server can run),
`Remove…`. A Mac copy's row: `Retry` and `Dismiss` when it failed, `Cancel` (×). The Studio agent's anchors:
`servers-tabs`, `llm-action-error`, `mac-copy-row`.

The sheets (windows of their own, scene `presentation`, attached to the main window; Escape closes them):
- **Add a Model from a Link**: `Server` (a menu, with several), the link field (its prompt `Qwen/Qwen3.8-Flash-Next-FP8
  or a Civitai link`, or on This Mac `A Hugging Face GGUF link, or choose a .gguf file on this Mac`; Return looks it
  up), `Look Up`; on This Mac `Choose GGUF File…`, `Choose Projector…` / `Choose Another…`, `Remove`; once found the
  `Quantization`, `GPUs` and `Context` menus (by `.help`: "The GGUF file it downloads", "The GPUs it runs on", "How
  many tokens of context"), the fields `Name` and `ID`; `Cancel`, `Install`.
- **GPUs, Context and Start-up**: the `Context` and `GPUs` menus, the fallback list (each GPU's `Try it earlier` and
  `Don't try this GPU`, and the `Add a GPU to Try` menu), `Weight loading` (a menu: `Standard`, `Fast start`, `Run:ai
  streamer`), the switches `GPU snapshot (experimental)` and `Faster replies (MTP)`; `Cancel`, `Save and Restart`
  (a running model), `Save`.

Install, Start, Make Mac Copy and Remove start real work (a download, a GPU billed by the second, a conversion, a
deletion on the server): check them only where they refuse, and never run them unasked. Look Up and the settings'
plan only ask the server.

| Command | Arguments | Does |
| --- | --- | --- |
| `llm.inspect` | none | `tab`, `canAdd`, `hint`, `errors` (a line per server that didn't answer), `installs` (`id`, `name`, `state`, `progress`, `error`), `models` (`server`, `model`, `name`, `detail`, `subscription`, `state`, `chip`, `busy`, `failure`, `menu`: `power`, `powerEnabled`, `settings`, `idle`, `macCopy`, `macCopyEnabled`), `macCopies` (`server`, `model`, `name`, `state`, `failed`, `error`), and the sheets: `add` (`servers`, `server`, `local`, `link`, `busy`, `error`, `file`, `projector`, `found` (`repo`, `facts`, `parsers`, `notes`, `noFit`), `quants`, `gpus`, `gpu`, `contexts`, `context`, `name`, `id`, `canInstall`; each list's `id`, `title`, `checked`) and `settings` (`server`, `model`, `title`, `loaded`, `error`, `busy`, `replanning`, `contexts`, `context`, `gpus`, `gpu`, `fallbacks`, `fallbackChoices`, `smaller`, `note`, `agents`, `loadFormat`, `loadFormatEnabled`, `snapshot`, `snapshotEnabled`, `mtp`, `coldStart`, `lastStart`, `running`), null when closed |
| `llm.add` | `server`, `link`, `name`, `id`, `file`, `projector` (paths, This Mac), `quant`, `gpu` (a label: `H100`, `2× H200`), `context` (tokens); each optional | the header's + (on `server`), then the fields as typed or picked; `file`/`projector` stand for the open panel and look the link up; `quant` looks it up again |
| `llm.lookUp` | none | Look Up (Return in the link field): waits for it (the server reads the model's files' facts; nothing downloads) |
| `llm.install` | none | Install: the server downloads the model; `invalid_state` before a Look Up found one that fits |
| `llm.settings` | `server`, `model` (to open it), `context` (tokens; re-planned), `gpu` (a label), `loadFormat` (`auto`, `processed`, `runai`), `fallbacks` (GPU labels, in order), `snapshot`, `mtp`, `save` (`true`, or `"restart"`) | GPUs and Context… on the model's menu, then the sheet's menus and switches, then Save (and Restart) |
| `llm.close` | none | the sheet's Cancel |
| `llm.chat` | `server`, `model`, `new` | a click on the model's row (its chat, else a new one); `new: true` is the menu's New Chat |
| `llm.start` / `llm.stop` | `server`, `model` | the menu's Start / Shut Down GPU or Cancel the Start; `invalid_state` when the menu doesn't offer it (a subscription model, one that runs or is stopping) |
| `llm.macCopy` | `server`, `model`, `action` (`start`, `cancel`, `retry`) | Make Mac Copy… (the cost sheet comes first), or a copy's ×/Dismiss and Retry |
| `llm.remove` | `server`, `model` | Remove…: the window asks first; nothing is removed until it is answered |
| `llm.dismissError` | `server`, `model` | the × on the model's failed action |

### Add from Link and Add LoRA File (MetalGraphics, a sheet on scene `main` or `models`)

One sheet, shown on the window that asked: the Models window (`models.addFromLink`, `models.addFile`) or the main
window (the inspector's LoRA and cloud model rows). Its controls: the link field (prompt `Civitai model page or Hugging
Face link`, Return looks it up), `Look Up`, the name field, the family menu (titled with the family), a switch per
target (`This Mac`, each GPU server by name), `Cancel`, and `Add` (`Use Existing` when the link's file is in the
library already). Escape closes it.

| Command | Arguments | Does |
| --- | --- | --- |
| `libraryAdd.inspect` | none | `shown`, `window` (`main`, `models`), `title`, `file` (`name`, `size`), `link`, `lookup` (`idle`, `looking`, `failed`, `found`), `failure`, `found` (`title`, `detail`, `base`, `trigger`, `existing`), `name`, `family`, `families` (`id`, `title`), `targets` (`id`, `name`, `on`, `enabled`, `note`), `warning`, `canAdd`, `addTitle` |
| `libraryAdd.set` | `link`, `name`, `family` (an id from `families`, empty for none), `targets` (`{id: on}`) | typed in the fields, chosen in the menu, a switch flipped (a fixed target refuses) |
| `libraryAdd.lookUp` | none | Look Up (Return in the link field): waits for the lookup, up to 30 s; it reaches Civitai or Hugging Face |
| `libraryAdd.add` | none | Add: into the library, installing on the targets on (a download); a LoRA row's request points the row at it |
| `libraryAdd.cancel` | none | Cancel: closes the sheet and clears the request |

## The agent link

MetalGraphics' Agent app (`swift run Agent` in `../MetalGraphics`, a developer tool) connects to a running AIStudio
and drives it: its agent works through `app_commands` and `app_command` (every command above), the `ui_*` tools on the
MetalGraphics windows (`ui_inspect`, `ui_act`, `ui_wait`, `ui_capture`, `ui_audit`), `perf` and `app_logs`
(`AIStudioAgentLink`, served at did-finish-launching through `AgentCommandApp.serve`, tool server `aistudio`).

- **When.** Debug builds serve it at launch; release builds only with `METALGRAPHICS_AGENT_LINK=1`, and
  `METALGRAPHICS_AGENT_LINK=0` turns it off. Never under XCTest, and not in an automated run (`--smoke-…`, `--perf-…`,
  `--headless`, a session MCP launched) unless that run sets `METALGRAPHICS_AGENT_LINK=1`.
- **Chats.** The Agent app keeps them (`AgentChats/AIStudio`); the link's own store is
  `Application Support/MetalGraphics/AIStudioAgentChats` (`METALGRAPHICS_CHAT_DIRECTORY` moves it), apart from
  AIStudio's chats.
- **Launch.** The Agent app lists AIStudio under "Not running" when `../AIStudio` is beside the library, and builds it
  with `scripts/build-app.sh Debug`, then starts `build/AIStudio.app/Contents/MacOS/AIStudio` (`agent.launch {app:
  "AIStudio"}`; minutes, and against your real library: it is the app as you run it). Its `app_relaunch` rebuilds the
  same way. The `build` and `run_tests` tools run `swift build`, which can't compile MLX's shaders: rebuild with
  `app_relaunch`.
- **Check without a window or a Claude turn.** An isolated session that serves the link: run the MCP client with
  `METALGRAPHICS_AGENT_LINK=1` and `METALGRAPHICS_CHAT_DIRECTORY=<temp>` in its environment (the server passes them
  to the app) and `launch` AIStudio live; then the Agent app (`launch` its executable headless) answers
  `agent.connect {app: "AIStudio"}`, or speak the link's protocol to the socket in the discovery folder
  (`/tmp/metalgraphics-automation-<uid>/*.json`, mode `agent-link`): `agent.host.describe`, then `agent.host.call`
  with `tool`, `arguments` and a `turn` (`turnID`, `chatID`); `agent.host.graphTool` with `tool` (`graph_query`…),
  `arguments` and a `chatID` reads the app graph below.
- **The app graph.** The link's host has one (MetalGraphics' `AgentCommandHost.installGraph`): AIStudio's providers
  (`AIStudioGraph`), the link's own chats and app events, and the windows' labelled controls. So the Agent app's
  `graph_query`, `graph_explain`, `graph_path` and `graph_report`, and each turn's `<graph>` block, answer for AIStudio.

## The app graph

What the app holds as nodes and links, for an agent to query instead of dumping the model (MetalGraphics'
docs/AppGraph.md). Built on demand from the models (`AIStudioGraph`'s three providers; their nodes and links are
`AIStudioGraphContent`'s), each provider read again only when its snapshot changed; nothing runs per frame.

| Kind | Id | Attributes and links |
|---|---|---|
| workflows, workflow | `mg://workflows`, `mg://workflow/<tab id>` | `nodes`, `file`, `active`, `edited`, `status` (running); `contains` its nodes |
| node, output | `mg://workflow/<tab>/node/<node id>`, `…/output/<n>` | `type`, `node`, `status` (`running 4/20`, `done`, `failed: …`), `collapsed`; `feeds` the node its wire goes to; `produced` the run's outputs on screen |
| results, result | `mg://results`, `mg://result/<workflow>/<file>` | the history's newest 200: `kind`, `file`, `workflow`, `favorite`, `date`, the prompt as its label; `made` by the open workflow of its folder's name |
| chats, conversation | `mg://chats`, `mg://conversation/<chat id>` | AIStudio's own chats: `type` (chat, coding, studio, object, prompt, character), `model`, `turns`, `status` (streaming), `project`; `talks_as` its characters, `shapes` its 3D object |
| characters, character | `mg://characters`, `mg://character/<id>` | `age`, `gender`, `portraits`, `voice` |
| movies, movie, scene | `mg://movies`, `mg://movie/<id>`, `…/scene/<scene id>` | the open movies: `stage`, `approved`, `cast`, `scenes`, `shots`, `status` (its job); `contains` its scenes (`shots`) |
| objects, object3d | `mg://objects`, `mg://object3d/<id>` | the open 3D objects: `versions`, `current`, `concepts`, `status`; `has_chat` its chat |
| window, element | `mg://window/<id>`, `mg://element/<window>:e<n>` | the library's windows provider: the ids `inspect` and `act` take |

The commands are the library's app-graph commands under a name of their own (`graph.*` are the canvas's):

| Command | Arguments | Result |
|---|---|---|
| `appgraph.query` | `query` (words or `mg://` ids), `kinds`, `depth` (1–3, 2), `budget` (tokens, 1500) | `text` (the best matches and their neighbours), `version`, `nodes` (`id`, `kind`, `label`) |
| `appgraph.explain` | `id` (an id or words) | one node with every attribute and its links |
| `appgraph.path` | `from`, `to` | the shortest chain of links between two nodes |
| `appgraph.report` | `budget` | the summary lines (workflows, chats, studios, windows), the busiest nodes, the groups |
| `appgraph.inspect` | none | `nodes`, `edges`, `kinds` (count per kind), `providers`, `contributions` (reads per provider) |

## The agents' UI tools

Two of AIStudio's own agents drive a UI, and both act through automation's `act` (input into a window's tree, nothing
posted to the event queue: they need no macOS permission and work with AIStudio in the background and the screen
locked).

- **A coding chat's `ui_*` tools** (`Sources/Agent/UITools.swift`; `ui_apps`, `ui_elements`, `ui_screenshot`,
  `ui_click`, `ui_type`, `ui_key`, `ui_scroll`, `ui_drag`, `ui_record`, the same names and arguments for every app)
  pick a driver per app (`UIAutomationRouter`, `Sources/AIStudioApp/MetalGraphics`):
  - **AIStudio itself** (its name or pid; a separately started copy still wins the name): `AutomationHost.inProcess`
    through `AutomationUIDriver` (`Sources/Agent`). `ui_elements` lists each visible window (`e1 window "…"`) and its
    labelled controls (automation's `inspect` with `labelled: true`, a control's hit area and text folded into one),
    with short ids that last until the next call; `ui_screenshot` is automation's `capture` (the window's own pixels,
    at most 1280 px), and its pixels are window points over its scale; `ui_click` (with `count: 2`, a double click;
    `button: right`), `ui_type`, `ui_key` (`cmd+s`, `esc`…), `ui_scroll` (12 points a line) and `ui_drag` are `act`s,
    and each answer ends with the act's `changes` in a sentence. Every act carries `refuse`: inside any chat's surface
    (`ChatSurface`: the asking chat's transcript, composer, Send and Stop, its cards and what they present) and the
    UI-control pill (`UIControlPillView`), and the Quit, Close, Hide and Minimize menu keys; a refused act is an error
    the model reads (`… is inside the agent's own ChatSurface`). `ui_record` records with ScreenCaptureKit, as for any
    app. The user approves AIStudio once per chat, as any other app (`ToolPreview.app`: its bundle id).
  - **Another MetalGraphics app serving an automation session** (one MCP launched: a second AIStudio, the Renderer,
    the Demo), found by its pid in automation's discovery folder (`/tmp/metalgraphics-automation-<uid>`): the same
    driver over the session's socket, with no refusals.
  - **Any other app**: the accessibility API (`UIControl`'s `UIDriver`), as before; it needs Accessibility and Screen
    Recording. It brings the app to the front through accessibility too: macOS refuses `NSRunningApplication.activate()`
    about every other time when AIStudio isn't the app in front.
  `ui_apps` marks AIStudio and such apps as driven through automation.
- **The Studio agent's fallback** (`app_look`, `app_click`, `app_type`, `app_key`, `app_scroll`,
  `Sources/StudioAgent/StudioFallbackTools.swift`) acts on the main window's tree (scene `main`) at a named control's
  frame (`ScreenAnchors`), a control's label, or a point of `app_look`'s picture (automation's `capture`); the overlay's
  pointer flies there first. A key refuses the Quit, Close, Hide and Minimize menus (and ⌘Q, ⌘W). Before the pointer
  goes to a control, the window is laid out as it is now; to a card below the fold, the page scrolls and the window
  lays out frames until the card is in view and still (a covered window or a locked screen draws none of its own).

Checks: `--smoke-ui-self` (no server: `ui_apps`, `ui_elements`, `ui_screenshot`, a click on the canvas selecting a
node's card, and refusals of a click on a chat's Attach button, typing into its focused composer and ⌘H),
`--smoke-studio-agent <url>` (the fallback's `app_look` and `app_click`), `--smoke-ui` (another app through
accessibility: the `--ui-fixture` window, then two of them brought to the front in turn), and `AgentTests` (`UIToolsRoutingTests`, `AutomationUIDriverTests`).

## Limits

- A tree's buttons and rows ask the main thread to change the model, and the tree updates from it a moment later,
  so an `act` on them may return no `changes`: pass `until` (a label that appears).

## Checks

- `python3 Tools/test.py AIStudioAppTests`: the smoke suite (`AIStudioSmoke`, `Sources/AIStudioSmokeChecks`) in
  memory, through MetalGraphics' `InProcessSmoke`: each check on a new headless copy of the app in the test process
  (`AIStudioShell.automation`), by command and by label: one workflow at launch, the session isolated (throwaway
  library and output folder), tabs, a click on the tab strip's +, Settings on each tab, the preset gallery, the Models
  window, the app graph, `state.save`/`state.restore`, idle; and the library's own (a fresh copy matches the first
  launch, idle when left alone, audit). About 20 s. The launch-argument runs below stay: they check the real windows,
  every bridge's commands and the studios' work.
- `build/AIStudio.app/Contents/MacOS/AIStudio --smoke-metalgraphics` (no model needed): the store mirroring the tabs
  and its requests, the main window (scene `main`, titled after the workflow, at least 1000×640), and every command
  above; the agent link (`checkAgentLink`:
  when it serves, and its host answered in process: describe, `app_commands` listing every command, `app_command`);
  the app graph (`checkAppGraph`: every `appgraph.*` command on the open workflow, a rename seen, a new chat, movie and
  3D object read, and the link's `graph_query` and per-turn block).
  With the main window covered or the screen locked it is laid out every 50 ms (`layOutWhileHidden`), and the two
  checks that need a 3D viewport to draw are skipped with a note.
  First, the window's chrome through automation's input (`SmokeTreeChrome`: `act` through `AutomationHost.inProcess`,
  a `LiveAutomation` of the app's windows, so it passes with the app in the background and the screen locked): right-click on the canvas,
  ↓ Return (Add Node…), Esc and a click outside closing the menu, the viewer covering the canvas, the title bar's
  `Results`, a card's (Collapse Node) and a wire's (Insert Reroute) menus, F framing the graph, the window's alert
  (refusing a right click under its sheet with `window_blocked`, Esc to Cancel, Don't Save) and the save picker.
- `python3 Tools/test.py MGSurfacesTests`: the surfaces and their stores headless (`UIHarness`).
- `python3 Tools/coverage.py` (about 10 s, the built app, live): every command in this page or the app-control skill
  and in a smoke check or test, every menu item mapped to its command or ignored with its reason in
  `Tools/coverage.json`, and the app idle when left alone.
- `python3 Tools/menubar.py --check` (about 10 s, the built app, live): the menu bar against
  `Tests/Fixtures/menubar.json`, read through `native` with `action: "menus"`, `separators: true` and `refresh: true`
  (each menu as it would open: its dynamic items built, its titles, enabled and checked read from the model). One isolated session, three states
  set up with commands: `empty` (the fresh launch's blank workflow), `workflow` (`tabs.new`, one `graph.move`, two nodes
  selected with `graph.select`) and `chat` (`chat.new`). Per item: path, title, key and modifiers, enabled, checked,
  hidden, submenu, and the separators, in order. It reports each missing or extra item or separator, a title (an item in
  the same place under another name), a shortcut, enabled, checked and an item moved, per state, and exits 1 on any.
  AppKit's own items (Writing Tools, AutoFill, Start Dictation, Emoji & Symbols, the services, the window list) are
  recorded with `system` and not compared; Show All, Hide Others, Minimize, Zoom and the text items' `enabled` (another
  app's, the main window's, the first responder's) with `volatile`. `--record` rewrites the fixture (`--state` for one); `--json` for a report to read.
