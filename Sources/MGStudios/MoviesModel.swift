import AppKit
import Foundation
import MetalGraphicsLib
import MGChat
import MGSurfaces
import ReactiveUI

// The Movie studio, drawn by MetalGraphics (docs/metalgraphics-migration-plan.md, phase 5.7): the sidebar's Movies
// panel and the open movie's workspace in the window's centre (the stage rail, the job and error bars, each stage's
// page, the timeline and the cost sheet). The truth stays in the app's `MoviesModel` and `MovieDocument` on main;
// its bridge mirrors what these show into the models below, reads back what their fields write, and does what their
// buttons ask (`MoviesAction`) through the model's own calls, as the SwiftUI pages did.

/// One choice of a picker or a menu: its value and title, the chosen one checked.
public struct MovieChoice: Equatable, Sendable {
    public var id: String
    public var title: String
    public var checked: Bool
    public var enabled: Bool

    public init(id: String, title: String, checked: Bool = false, enabled: Bool = true) {
        self.id = id
        self.title = title
        self.checked = checked
        self.enabled = enabled
    }
}

/// A page's button: its title, whether it can be pressed, its tooltip, and whether it is the page's prominent one.
public struct MovieButton: Equatable, Sendable {
    public var title: String
    public var enabled: Bool
    public var help: String
    public var prominent: Bool
    public var shown: Bool

    public init(_ title: String = "", enabled: Bool = true, help: String = "", prominent: Bool = false, shown: Bool = true) {
        self.title = title
        self.enabled = enabled
        self.help = help
        self.prominent = prominent
        self.shown = shown
    }
}

/// The Movies panel: whether there is any movie, and the frames the Studio agent points at.
@Model
public final class MoviesPanelModel {
    public var empty: Bool = true
    /// Move to Trash… asks first: the movie's title in the question, and the alert up.
    public var trashTitle: String = ""
    public var trashShown: Bool = false

    public init() {}
}

/// A saved movie in the panel: open ones are marked, the one in front selected.
@Model
public final class MovieRowItem {
    public var id: String = ""
    public var title: String = ""
    /// "Shot List · 12 shots".
    public var detail: String = ""
    public var open: Bool = false
    public var active: Bool = false

    public init(id: String) { self.id = id }
}

/// A stage on the rail: unlocked once the one before is approved; a per-sequence stage of a film in several
/// sequences has a dot per sequence.
@Model
public final class MovieStageItem {
    public var id: String = ""
    public var title: String = ""
    public var image: NSImage = NSImage()
    public var selected: Bool = false
    public var approved: Bool = false
    public var unlocked: Bool = false
    /// Not in this version of the studio ("soon").
    public var later: Bool = false
    /// Each sequence's approval, when the stage is made per sequence and there are several (at most 12).
    public var dots: [Bool] = []
    public var dotsHelp: String = ""
    public var help: String = ""

    public init(id: String) { self.id = id }
}

/// The movie in front, as its workspace shows it: the rail's summary, the bars, and each stage's page. Fields a
/// control writes (titles, prompts, sliders, pickers, switches) come back to the bridge; the rest it computes.
@Model
public final class MovieWorkspaceModel {
    // The shell
    /// A movie is in front: the window's centre shows this workspace.
    public var shown: Bool = false
    public var movieID: String = ""
    /// `MovieStage`'s raw value.
    public var stage: String = "idea"
    public var pageTitle: String = ""
    public var pageSubtitle: String = ""
    /// The movie is busy: buttons that start work are off.
    public var busy: Bool = false
    public var jobShown: Bool = false
    public var jobTitle: String = ""
    /// Every running render's line, one per line.
    public var jobLines: String = ""
    public var jobHasProgress: Bool = false
    public var jobProgress: Double = 0
    public var error: String = ""
    /// A per-sequence page of a film in several sequences: which one it shows and makes.
    public var sequenceBarShown: Bool = false
    public var sequenceTitle: String = ""
    public var sequenceChoices: [MovieChoice] = []
    public var sequenceInfo: String = ""
    public var sequenceState: String = ""
    // The rail's summary
    public var summaryShots: String = ""
    public var summarySequences: String = ""
    public var summaryAim: String = ""
    public var summarySpent: String = ""
    public var spentOver: Bool = false
    public var spentHelp: String = ""
    /// The movie's cost sheet is up.
    public var gateShown: Bool = false
    /// The page's width: the card grids lay out from it.
    public var pageWidth: Float = 0
    /// Each card of a grid: as wide as its column.
    public var cardWidth: Float = 340

    // Idea
    public var hasStory: Bool = false
    public var writeStory: MovieButton = MovieButton("Write Story…", prominent: true)
    public var title: String = ""
    public var idea: String = ""
    public var style: String = ""
    public var styleTitle: String = ""
    public var styleChoices: [MovieChoice] = []
    /// `MovieAspect`'s raw value.
    public var aspect: String = ""
    public var aspectChoices: [MovieChoice] = []
    /// The target length in seconds (the slider's value; the bridge rounds it to its steps).
    public var length: Double = 60
    public var lengthMax: Double = 1200
    public var lengthText: String = ""
    /// The budget in dollars as typed ("" for none).
    public var budget: String = ""
    public var estimateText: String = ""
    public var estimateOver: Bool = false
    public var estimateHelp: String = ""
    public var styleBrief: String = ""
    /// The model that writes: its server and model id ("<server>\u{1F}<model>"), "" for none.
    public var llm: String = ""
    public var llmTitle: String = "Choose a model…"
    public var llmChoices: [MovieChoice] = []
    public var llmEmpty: Bool = false

    // Story
    public var rewriteStory: MovieButton = MovieButton("Rewrite Story…")
    public var approveStory: MovieButton = MovieButton("Approve Story", prominent: true)
    public var premise: String = ""
    public var tone: String = ""
    public var theme: String = ""
    public var narratorAddable: Bool = true

    // Script
    public var critique: Bool = false
    public var writeScript: MovieButton = MovieButton("Write Script…", prominent: true)
    public var approveScript: MovieButton = MovieButton("Approve Script", prominent: true)
    public var logline: String = ""
    public var canAddLine: Bool = false

    // Shot list
    public var writeShots: MovieButton = MovieButton("Write Shot List…", prominent: true)
    public var approveShots: MovieButton = MovieButton("Approve Shot List", prominent: true)
    public var shotsEmpty: Bool = false
    /// A shot card's keyframe area: as tall as a 16:9 picture as wide as the card's content.
    public var shotThumbHeight: Float = 178

    // Cast
    public var makeSheets: MovieButton = MovieButton("Make Sheets…", prominent: true)
    public var approveCast: MovieButton = MovieButton("Approve Cast", prominent: true)
    public var fastPictures: Bool = true
    public var castEmpty: Bool = false
    public var hasPlaces: Bool = false

    // Keyframes
    /// The movie's keyframe width over height: a keyframe card's picture is this shape.
    public var keyframeAspect: Float = 16.0 / 9.0
    public var makeKeyframes: MovieButton = MovieButton("Make Keyframes…", prominent: true)
    public var approveKeyframes: MovieButton = MovieButton("Approve Keyframes", prominent: true)

    // Voices
    public var voiceEngine: String = ""
    public var voiceEngineTitle: String = ""
    public var voiceEngineChoices: [MovieChoice] = []
    public var makeVoices: MovieButton = MovieButton("Make Voices…", prominent: true)
    public var speakLines: MovieButton = MovieButton("Speak Lines…")
    public var approveVoices: MovieButton = MovieButton("Approve Voices", prominent: true)
    public var voicesEmpty: Bool = false

    // Sound
    public var makeEffects: MovieButton = MovieButton("Make Effects…", prominent: true)
    public var makeMusic: MovieButton = MovieButton("Make Music…", prominent: true)
    public var approveSound: MovieButton = MovieButton("Approve Sound", prominent: true)
    public var mixDialogue: Double = 1
    public var mixEffects: Double = 1
    public var mixMusic: Double = 1
    public var mixDuck: Double = 0.3

    // Shots (clips)
    public var makeClips: MovieButton = MovieButton("Make Clips…", prominent: true)
    public var videoEngine: String = ""
    public var videoEngineTitle: String = ""
    public var videoEngineChoices: [MovieChoice] = []
    /// "fastest", "fast" or "quality" (Wan 2.2 has no fastest).
    public var clipSpeed: String = "fast"
    public var clipSpeedChoices: [MovieChoice] = []
    public var clipSpeedHelp: String = ""
    public var finalRender: MovieButton = MovieButton("Final Render in Quality…")
    public var lipSyncShown: Bool = false
    public var lipSync: Bool = true
    public var lipSyncEngine: String = ""
    public var lipSyncEngineTitle: String = ""
    public var lipSyncEngineChoices: [MovieChoice] = []
    public var approveClips: MovieButton = MovieButton("Approve Shots", prominent: true)

    // Edit
    /// `MovieComposer.Codec`'s raw value.
    public var codec: String = "h264"
    public var codecChoices: [MovieChoice] = []
    public var exportSequenceShown: Bool = false
    public var exportSequences: [MovieChoice] = []
    public var export: MovieButton = MovieButton("Export…", prominent: true)
    public var export4K: Bool = false
    /// The last export's file name ("" before one).
    public var lastExport: String = ""
    public var approveEdit: MovieButton = MovieButton("Approve Edit")
    /// The composition is built and the preview plays it.
    public var previewReady: Bool = false
    public var previewAspect: Float = 16.0 / 9.0
    /// The preview's height on the page (as wide as the page, at most 460 high), and a clip card's picture's.
    public var previewHeight: Float = 300
    public var clipHeight: Float = 190
    public var buildError: String = ""
    public var subtitle: String = ""
    public var playing: Bool = false
    public var clock: String = ""
    public var missing: String = ""
    public var burnSubtitles: Bool = false
    public var speakerNames: Bool = false
    /// Points per second on the timeline.
    public var zoom: Double = 90
    public var timelineShown: Bool = false
    /// The timeline's contents, its playhead and its selection (a shot's id, "" for none).
    public var timeline: MovieTimelineContent = MovieTimelineContent()
    public var position: Double = 0
    public var selectedClip: String = ""
    /// The clips' posters by `MovieTimelineClip.poster`, loaded off main by the bridge.
    public var timelinePosters: [String: NSImage] = [:]
    // The selected clip's inspector
    public var inspectorShown: Bool = false
    public var inspectorTitle: String = ""
    /// `ShotTransition`'s raw value.
    public var transition: String = "cut"
    public var transitionTitle: String = ""
    public var transitionChoices: [MovieChoice] = []
    public var trimStart: Double = 0
    public var trimEnd: Double = 0
    public var trimStartMax: Double = 1
    public var trimEndMax: Double = 1
    public var playsText: String = ""

    public init() {}
}

/// A character: the story bible's card, the cast's sheet card and the voices' card.
@Model
public final class MovieCharacterItem {
    public var id: String = ""
    public var name: String = ""
    public var role: String = ""
    public var narrator: Bool = false
    public var goal: String = ""
    public var flaw: String = ""
    public var arc: String = ""
    public var relationships: String = ""
    public var look: String = ""
    public var voice: String = ""
    public var motif: String = ""
    /// "in 3 shots".
    public var detail: String = ""
    /// "Make Sheet…" or "Another Take…" (cast), "Make Voice…" or "Another Take…" (voices).
    public var makeTitle: String = ""
    public var hasTakes: Bool = false

    public init(id: String) { self.id = id }
}

/// A place: the story bible's row and the cast page's plate card.
@Model
public final class MoviePlaceItem {
    public var id: String = ""
    public var name: String = ""
    public var look: String = ""
    /// "in 2 scenes".
    public var detail: String = ""
    public var makeTitle: String = ""
    public var hasTakes: Bool = false

    public init(id: String) { self.id = id }
}

/// A sequence: its outline card (Story) and its header over its first scene (Script).
@Model
public final class MovieSequenceItem {
    public var id: String = ""
    /// "ACT 1 · SEQUENCE 2" (Story), "SEQUENCE 2 · ACT 1" (Script).
    public var header: String = ""
    public var title: String = ""
    public var summary: String = ""
    /// Its scenes' planned time.
    public var total: String = ""
    /// The editor's notes on it (the critique pass), "" when none.
    public var notes: String = ""
    public var notesOpen: Bool = false

    public init(id: String) { self.id = id }
}

/// A scene: its outline row (Story) and its editor (Script).
@Model
public final class MovieSceneItem {
    public var id: String = ""
    /// "S3".
    public var code: String = ""
    public var heading: String = ""
    public var summary: String = ""
    public var action: String = ""
    public var mood: String = ""
    public var beat: String = ""
    public var written: Bool = false
    /// Its sequence's id, and the picker's choices (a film in several sequences).
    public var sequence: String = ""
    public var sequenceTitle: String = ""
    public var sequenceChoices: [MovieChoice] = []
    /// Its place's id ("" for none), and the picker's choices (when there are places).
    public var location: String = ""
    public var locationTitle: String = ""
    public var locationChoices: [MovieChoice] = []
    /// Seconds on screen (the stepper's value).
    public var seconds: Double = 0
    public var secondsText: String = ""
    /// Who is in it, by name.
    public var cast: String = ""

    public init(id: String) { self.id = id }
}

/// A line of dialogue in the script's scene editor.
@Model
public final class MovieLineItem {
    public var id: String = ""
    public var scene: String = ""
    public var character: String = ""
    public var characterTitle: String = ""
    public var characterChoices: [MovieChoice] = []
    public var text: String = ""
    public var delivery: String = ""

    public init(id: String) { self.id = id }
}

/// A scene's group of shots (Shot List, Keyframes, Shots): its heading, count and note.
@Model
public final class MovieGroupItem {
    public var id: String = ""
    public var heading: String = ""
    public var detail: String = ""
    /// What the shot list's checks still found ("" when none).
    public var note: String = ""

    public init(id: String) { self.id = id }
}

/// A shot, as each of its cards shows it: the shot list's, the keyframe's, the clip's, the lines' and the effects'.
@Model
public final class MovieShotItem {
    public var id: String = ""
    public var number: Int = 1
    // The plan (Shot List)
    public var framing: String = ""
    public var camera: String = ""
    public var coverage: String = ""
    public var keyframePrompt: String = ""
    public var motionPrompt: String = ""
    public var sfx: String = ""
    public var duration: Double = 3
    public var durationMax: Double = 10
    public var durationText: String = ""
    /// `ShotTransition`'s raw value.
    public var transition: String = "cut"
    public var transitionTitle: String = ""
    public var transitionChoices: [MovieChoice] = []
    public var talking: Bool = false
    public var hasDialogue: Bool = false
    public var continuesPrevious: Bool = false
    /// "MCU · 3 s", the card's line under its number.
    public var info: String = ""
    // The chosen keyframe
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    /// Takes beyond the chosen one: the card shows their strip.
    public var keyframeTakes: Bool = false
    public var refs: String = ""
    public var refsHelp: String = ""
    public var hasRefs: Bool = false
    // The clip (Shots)
    /// The chosen clip's file ("" when none) and its poster.
    public var clip: String = ""
    public var poster: NSImage = NSImage()
    public var hasPoster: Bool = false
    public var clipTakes: Bool = false
    /// "Quality", "Fast" or "Fastest", "" when the engine has no modes.
    public var mode: String = ""
    public var modeHelp: String = ""
    public var qualityShown: Bool = false
    public var starts: String = ""
    public var startsHelp: String = ""
    public var fromClip: Bool = false
    /// "lip-synced" or "no lip-sync" on a talking shot.
    public var lipSync: String = ""
    public var lipSyncHelp: String = ""
    public var retakeHelp: String = ""
    /// A clip player was started: it shows instead of the poster.
    public var playing: Bool = false
    // Voices
    public var needs: String = ""
    public var lipSyncOn: Bool = false
    public var lipSyncBadgeHelp: String = ""
    public var linesHelp: String = ""
    // Effects
    public var hasSounds: Bool = false
    public var canEffects: Bool = false
    public var effectsHelp: String = ""

    public init(id: String) { self.id = id }
}

/// A line on a shot's card (Shot List) or in its lines card (Voices).
@Model
public final class MovieShotLineItem {
    public var id: String = ""
    public var shot: String = ""
    public var speaker: String = ""
    public var text: String = ""
    public var delivery: String = ""
    /// `LineMode`'s raw value.
    public var mode: String = ""
    public var modeTitle: String = ""
    public var modeChoices: [MovieChoice] = []
    /// A J cut's lead, seconds (the first line of a shot).
    public var lead: Double = 0
    public var leadText: String = ""
    public var leadMax: Double = 2
    /// An L cut (the last line of a shot).
    public var carry: Bool = false
    public var first: Bool = false
    public var last: Bool = false
    /// Its marks: off screen or voice-over, a J or L cut ("OFF · J −0.5 s").
    public var marks: String = ""
    public var marksHelp: String = ""
    public var hasTakes: Bool = false

    public init(id: String) { self.id = id }
}

/// A take of a picture (a sheet, a plate, a keyframe, a clip's poster) or of a sound.
@Model
public final class MovieTakeItem {
    public var id: String = ""
    /// What it is a take of: "char:<id>", "place:<id>", "keyframe:<shot>", "clip:<shot>", "voice:<id>",
    /// "line:<shot>:<line>", "effects:<shot>", "music:<cue>".
    public var owner: String = ""
    /// "Take 2".
    public var label: String = ""
    public var image: NSImage = NSImage()
    public var hasImage: Bool = false
    /// A sound's file.
    public var url: URL = URL(fileURLWithPath: "/")
    public var selected: Bool = false
    public var help: String = ""
    /// Whether the viewer can open it.
    public var opens: Bool = true

    public init(id: String) { self.id = id }
}

/// A scene's music (Sound).
@Model
public final class MovieMusicItem {
    public var id: String = ""
    public var heading: String = ""
    public var seconds: String = ""
    public var prompt: String = ""
    public var makeTitle: String = "Make Music…"
    public var hasTakes: Bool = false

    public init(id: String) { self.id = id }
}

/// The edit's timeline: clips on one lane (crossfades overlap) and the sounds under them.
public struct MovieTimelineContent: Equatable, Sendable {
    public var clips: [MovieTimelineClip]
    public var sounds: [MovieTimelineSound]
    public var duration: Double

    public init(clips: [MovieTimelineClip] = [], sounds: [MovieTimelineSound] = [], duration: Double = 0) {
        self.clips = clips
        self.sounds = sounds
        self.duration = duration
    }
}

/// A clip on the timeline: its shot, where it plays, its trims and how it starts.
public struct MovieTimelineClip: Equatable, Sendable, Identifiable {
    /// The shot's id.
    public var id: String
    public var number: Int
    public var start: Double
    public var duration: Double
    /// The clip's file's whole length, and what is trimmed off its start.
    public var sourceDuration: Double
    public var trimStart: Double
    public var trimEnd: Double
    /// `ShotTransition`'s raw value ("cut", "crossfade", "fadeFromBlack", "fadeToBlack").
    public var transition: String
    /// The poster's path (relative to nothing: a file URL's path), "" when none.
    public var poster: String

    public init(id: String, number: Int, start: Double, duration: Double, sourceDuration: Double, trimStart: Double,
                trimEnd: Double, transition: String, poster: String) {
        self.id = id
        self.number = number
        self.start = start
        self.duration = duration
        self.sourceDuration = sourceDuration
        self.trimStart = trimStart
        self.trimEnd = trimEnd
        self.transition = transition
        self.poster = poster
    }

    public var end: Double { self.start + self.duration }
}

/// A sound under the picture: a clip's own (H3), a line, a shot's effects or a scene's music, on its kind's lane.
public struct MovieTimelineSound: Equatable, Sendable, Identifiable {
    public var id: String
    /// "clip", "dialogue", "effects" or "music".
    public var kind: String
    /// Its row within its kind (sounds that overlap stack).
    public var track: Int
    public var start: Double
    public var duration: Double
    public var label: String

    public init(id: String, kind: String, track: Int, start: Double, duration: Double, label: String) {
        self.id = id
        self.kind = kind
        self.track = track
        self.start = start
        self.duration = duration
        self.label = label
    }

    public var end: Double { self.start + self.duration }
}

/// What the panel and the workspace ask main to do. Movies, shots and takes are named by their ids; characters,
/// places, scenes and cues by theirs; a take's owner as `MovieTakeItem.owner` says.
public enum MoviesAction: Equatable, Sendable {
    // The panel
    case newMovie
    case revealFolder
    case open(String)
    case close(String)
    case reveal(String)
    /// Move to Trash…: asks first.
    case trash(String)
    /// The question's Move to Trash.
    case confirmTrash
    // The shell
    case stage(String)
    /// A sequence of a film in several ("" for the whole film).
    case sequence(String)
    case dismissError
    case stopJob
    case runGate
    case cancelGate
    /// A Make or Approve button of the page in front, by its field's name in `MovieWorkspaceModel` ("writeStory",
    /// "approveCast", "makeMusic"…).
    case press(String)
    /// Edit Template (and the alternative template in its menu: "line", "talking").
    case editTemplate(String)
    // Idea
    case goToStory
    case refreshWriters
    // Story
    case addCharacter
    case addNarrator
    case removeCharacter(String)
    case addPlace
    case removePlace(String)
    // Script
    case rewriteSequence(String)
    case rewriteScene(String)
    case removeScene(String)
    case addScene
    case addLine(String)
    /// A line of a scene: scene, line.
    case removeLine(String, String)
    // Shot list
    case rewriteSceneShots(String)
    /// Earlier (-1) or later (+1) within its scene.
    case moveShot(String, Int)
    case removeShot(String)
    // Cast, keyframes, voices, sound and clips: one item's own button
    case makeSheet(String)
    case makePlate(String)
    case retakeKeyframe(String)
    case viewKeyframes(String)
    case makeVoice(String)
    case speakShot(String)
    case makeCue(String)
    case makeShotEffects(String)
    case retakeClip(String)
    case qualityClip(String)
    case viewClips(String)
    case playClip(String)
    // Takes: owner, take
    case selectTake(String, String)
    case deleteTake(String, String)
    case openTake(String, String)
    case revealTake(String, String)
    // Edit
    case export
    /// 4K: Fast (true) or Quality.
    case export4K(Bool)
    case exportSequence(String)
    case revealExport
    case togglePlay
    case seek(Double)
    case selectClip(String)
    case openClip(String)
    case openSound(String)
    /// A clip dragged before another ("" for the end).
    case moveClip(String, String)
    /// A clip's trims after a drag of its edge: shot, start, end (seconds).
    case trimClip(String, Double, Double)
    case setTransition(String, String)
}

/// The panel's and the workspace's models, their lists, the frames the Studio agent points at, and the way back to
/// main. Thread-safe: the trees read it on their own thread.
public final class MoviesStore: @unchecked Sendable {
    public static let shared = MoviesStore()

    public let panel: MoviesPanelModel
    public let workspace: MovieWorkspaceModel
    /// The movie's cost sheet, presented over the workspace (`CostGatePanel` on a store of its own).
    public let gate = SheetsStore()

    private let lock = NSLock()
    private var lists: [String: [String]] = [:]
    private var items: [String: AnyObject] = [:]
    private var observers: [String: ModelObservers] = [:]
    private var frames: [String: SIMD4<Float>] = [:]
    private var scrollTarget: String?
    private var perform: @MainActor @Sendable (MoviesAction) -> Void = { _ in }

    public init(panel: MoviesPanelModel = MoviesPanelModel(), workspace: MovieWorkspaceModel = MovieWorkspaceModel()) {
        self.panel = panel
        self.workspace = workspace
    }

    // MARK: Lists

    /// The list's readers: notified when its rows change.
    public func changes(_ list: String) -> ModelObservers {
        self.lock.withLock {
            if let o = self.observers[list] { return o }
            let o = ModelObservers()
            self.observers[list] = o
            return o
        }
    }

    public func rows(_ list: String) -> [ModelsRowID] { self.lock.withLock { (self.lists[list] ?? []).map(ModelsRowID.init) } }

    public func ids(_ list: String) -> [String] { self.lock.withLock { self.lists[list] ?? [] } }

    public func item<T: AnyObject>(_ id: String, as type: T.Type = T.self) -> T? { self.lock.withLock { self.items[id] as? T } }

    /// Items not in a list (a grid's cells), by id.
    public func setItems(_ new: [(String, AnyObject)]) {
        self.lock.withLock { for (id, item) in new { self.items[id] = item } }
    }

    /// The list's rows, in order; `items` are kept by their id.
    public func setList(_ list: String, _ ids: [String], items: [(String, AnyObject)] = []) {
        let changed: Bool = self.lock.withLock {
            for (id, item) in items { self.items[id] = item }
            let changed = self.lists[list] != ids
            self.lists[list] = ids
            return changed
        }
        if changed { self.changes(list).notify() }
    }

    /// Drops every list whose name `keep` refuses, and the items no list holds that `keepItem` refuses.
    public func prune(lists keep: (String) -> Bool, items keepItem: (String) -> Bool) {
        self.lock.withLock {
            self.lists = self.lists.filter { keep($0.key) }
            self.items = self.items.filter { keepItem($0.key) }
        }
    }

    // MARK: The edit's preview

    private var preview = NativeViewHost(label: "Edit preview", scrolling: .ui) { NSView() }

    /// The edit page's player (AVKit, playing the composed film), set by the app on main; shown while the
    /// composition is ready.
    public var editPreview: NativeViewHost {
        get { self.lock.withLock { self.preview } }
        set { self.lock.withLock { self.preview = newValue } }
    }

    // MARK: Frames

    /// Where a control or card is in the window (x, y, width, height), by its Studio agent anchor's name; nil when it
    /// went (its page closed).
    public func place(_ name: String, _ frame: SIMD4<Float>?) {
        // The bridge names the anchors: told when one comes or goes, not when it moves.
        let changed: Bool = self.lock.withLock {
            let was = self.frames[name] != nil
            self.frames[name] = frame
            return was != (frame != nil)
        }
        if changed { self.changes("frames").notify() }
    }

    /// Clears `name`'s frame only when it is still `frame` (a name several cards place, the last laid out winning).
    public func unplace(_ name: String, _ frame: SIMD4<Float>) {
        let changed: Bool = self.lock.withLock {
            guard self.frames[name] == frame else { return false }
            self.frames[name] = nil
            return true
        }
        if changed { self.changes("frames").notify() }
    }

    public func frame(_ name: String) -> SIMD4<Float>? { self.lock.withLock { self.frames[name] } }

    public var frameNames: [String] { self.lock.withLock { Array(self.frames.keys) } }

    // MARK: Scrolling

    /// Asks the page in front to bring a card into view (its scroll id, as `.id` tags it).
    public func scroll(to target: String) {
        self.lock.withLock { self.scrollTarget = target }
        self.changes("scroll").notify()
    }

    /// The card asked for, taken once.
    public func takeScrollTarget() -> String? {
        self.lock.withLock {
            let t = self.scrollTarget
            self.scrollTarget = nil
            return t
        }
    }

    // MARK: Actions

    public func setActions(perform: @escaping @MainActor @Sendable (MoviesAction) -> Void) {
        self.lock.withLock { self.perform = perform }
    }

    public func request(_ action: MoviesAction) {
        let perform = self.lock.withLock { self.perform }
        DispatchQueue.main.async { perform(action) }
    }
}

/// A list of the movie store's, refreshed from it by hand; `make` builds a row by its id.
@Component
public final class MovieRows: SingleChildElement {
    let store: MoviesStore
    let list: String
    let spacing: Float
    let make: (String) -> UIElement
    @State var rows: [ModelsRowID] = []

    public init(store: MoviesStore, list: String, spacing: Float = 8, make: @escaping (String) -> UIElement) {
        self.store = store
        self.list = list
        self.spacing = spacing
        self.make = make
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        VList(alignment: .leading, spacing: self.spacing, items: self.rows) { row in self.make(row.id) }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(self.list).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.store.changes(self.list).remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows(self.list)
        if rows != self.rows { self.rows = rows }
    }
}

/// The same, across: a horizontal list (a strip of takes).
@Component
public final class MovieRowsAcross: SingleChildElement {
    let store: MoviesStore
    let list: String
    let spacing: Float
    let make: (String) -> UIElement
    @State var rows: [ModelsRowID] = []

    public init(store: MoviesStore, list: String, spacing: Float = 8, make: @escaping (String) -> UIElement) {
        self.store = store
        self.list = list
        self.spacing = spacing
        self.make = make
        super.init()
    }

    @UIElementBuilder public var body: [UIElement] {
        HList(alignment: .top, spacing: self.spacing, items: self.rows) { row in self.make(row.id) }
    }

    public override func onMount(_ context: UIContext) {
        self.store.changes(self.list).add(self, token: 0)
        self.refresh()
    }

    public override func onUnmount(_ context: UIContext) { self.store.changes(self.list).remove(self) }
    public override func __modelDidChange(_ token: Int, _ animated: Bool) { self.refresh() }

    private func refresh() {
        let rows = self.store.rows(self.list)
        if rows != self.rows { self.rows = rows }
    }
}

/// The movie studio's sizes: the canvas's numbers, named.
public enum MovieMetrics {
    public static let railWidth: Float = 196
    public static let stageRowHeight: Float = 30
    public static let pageInset: Float = 24
    public static let pageMaxWidth: Float = 1100
    public static let cardMinWidth: Float = 300
    public static let cardMaxWidth: Float = 420
    public static let cardSpacing: Float = 12
    public static let fieldWidth: Float = 200

    /// How many cards fit across a page `width` wide, and how wide each is.
    public static func grid(_ width: Float) -> (columns: Int, card: Float) {
        guard width > 0 else { return (1, 340) }
        let columns = max(1, Int((width + cardSpacing) / (cardMinWidth + cardSpacing)))
        let card = min(cardMaxWidth, (width - cardSpacing * Float(columns - 1)) / Float(columns))
        return (columns, max(card, 200))
    }
}

/// The movie studio's SF Symbols, as templates the role tints.
public enum MovieIcons {
    public static func symbol(_ name: String, size: CGFloat = 11, weight: NSFont.Weight = .regular) -> NSImage {
        ChatIcons.symbol(name, size: size, weight: weight)
    }
}
