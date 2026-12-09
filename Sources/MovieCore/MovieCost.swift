import Foundation

/// What a stage is about to spend, shown before it runs: one line per kind of work.
public struct CostEstimate: Sendable, Equatable {
    public struct Line: Sendable, Equatable, Identifiable {
        public var id: String { label }
        public var label: String
        /// How many jobs or requests.
        public var count: Int
        /// "L40S", "H100"…
        public var gpu: String
        /// GPU seconds, all of them together (cold starts included).
        public var seconds: Double
        public var usd: Double

        public init(label: String, count: Int, gpu: String, seconds: Double, usd: Double) {
            self.label = label
            self.count = count
            self.gpu = gpu
            self.seconds = seconds
            self.usd = usd
        }
    }

    /// One way to run the work: on one GPU per kind of job, or several at once (each extra GPU loads the model and
    /// idles too, so it costs more and finishes sooner).
    public struct Plan: Sendable, Equatable, Identifiable {
        public var id: Int { parallel }
        /// Jobs of a kind sent at once (1: one GPU each).
        public var parallel: Int
        public var lines: [Line]
        /// Roughly how long until everything is done.
        public var wallSeconds: Double

        public init(parallel: Int, lines: [Line], wallSeconds: Double) {
            self.parallel = parallel
            self.lines = lines
            self.wallSeconds = wallSeconds
        }

        public var usd: Double { lines.reduce(0) { $0 + $1.usd } }
    }

    public var title: String
    /// The chosen plan's lines.
    public var lines: [Line]
    /// Said under the lines: what the figure leaves out or rests on.
    public var notes: [String]
    /// Ways to run it to choose from (empty: just `lines`).
    public var plans: [Plan] = []

    public init(title: String, lines: [Line], notes: [String] = []) {
        self.title = title
        self.lines = lines
        self.notes = notes
    }

    /// With a choice of plans, `chosen` first.
    public init(title: String, plans: [Plan], chosen: Int, notes: [String] = []) {
        self.title = title
        self.plans = plans
        self.lines = plans.first { $0.parallel == chosen }?.lines ?? plans.first?.lines ?? []
        self.notes = notes
    }

    public var usd: Double { lines.reduce(0) { $0 + $1.usd } }
    public var seconds: Double { lines.reduce(0) { $0 + $1.seconds } }

    /// "$0.04", "<$0.01", "$1.20".
    public static func format(_ usd: Double) -> String {
        if usd > 0 && usd < 0.01 { return "<$0.01" }
        return String(format: "$%.2f", usd)
    }
}

public enum MovieCost {
    /// Modal's on-demand prices, USD per GPU-second (the server's `GPU_PRICES`, checked 2026-11-10): for an estimate
    /// when the server hasn't said its own price yet (a cold model).
    public static let gpuPrices: [String: Double] = [
        "B200": 0.001736, "H200": 0.001261, "H100": 0.001097, "A100-80GB": 0.000694, "A100-40GB": 0.000583,
        "L40S": 0.000542, "A10": 0.000306, "L4": 0.000222, "T4": 0.000164,
    ]

    /// The price of `count` GPUs of a kind ("H100", "h100:2" style names too); nil when it's not a known one.
    public static func price(gpu: String, count: Int = 1) -> Double? {
        let name = gpu.split(separator: ":").first.map(String.init)?.uppercased() ?? gpu
        let key = gpuPrices.keys.first { $0.uppercased() == name }
        return key.flatMap { gpuPrices[$0] }.map { $0 * Double(max(count, 1)) }
    }

    /// LLM requests on a GPU server's model. A cold model starts first (its usual cold start, billed); the GPU then
    /// stays up for the server's idle window after the last request, which is billed too.
    public static func llm(label: String, requests: Int, gpu: String, usdPerSecond: Double, warm: Bool,
                           coldStartSeconds: Double?, secondsPerRequest: Double = 45, idleSeconds: Double = 300)
        -> CostEstimate.Line
    {
        let start = warm ? 0 : (coldStartSeconds ?? 120)
        let seconds = start + Double(requests) * secondsPerRequest + idleSeconds
        return .init(label: label, count: requests, gpu: gpu, seconds: seconds, usd: seconds * usdPerSecond)
    }
}

extension MovieCost {
    /// Image jobs on a GPU server's task. A cold worker loads its models first (billed); after the last job it stays
    /// up for the server's idle window, which is billed too.
    /// How long a batch takes from Run to done: the model load when a GPU must start (any extra GPU is cold), then
    /// the jobs in rounds of `containers`.
    public static func wallSeconds(jobs: Int, containers: Int, perJob: Double, load: Double, warm: Bool) -> Double {
        let k = max(1, min(containers, jobs))
        let start = warm && k == 1 ? 0 : load
        return start + (Double(jobs) / Double(k)).rounded(.up) * perJob
    }

    /// Whether to run on several GPUs by default: only when it saves real waiting (5 minutes or more); otherwise one
    /// GPU, which skips the extra GPUs' loads and idle time.
    public static func prefersParallel(single: CostEstimate.Plan, parallel: CostEstimate.Plan) -> Bool {
        single.wallSeconds - parallel.wallSeconds >= 300
    }

    /// The GPUs a batch of `jobs` will use when the server runs `parallel` jobs of a kind at once and `busy` of them
    /// are taken already (other work): the free ones, at most `limit` and the jobs; with none free, one (the jobs
    /// wait for a busy GPU, whose model is loaded) and `waits`.
    public static func gpus(jobs: Int, parallel: Int, busy: Int, limit: Int) -> (count: Int, waits: Bool) {
        let free = max(0, parallel - busy)
        if free == 0 { return (1, true) }
        return (max(1, min(jobs, free, limit)), false)
    }

    /// `containers`: how many GPUs the jobs spread over (they run at once); each loads the model when it's cold
    /// (one is already up when `warm`) and stays up `idleSeconds` after its last job.
    public static func images(label: String, task: String, jobs: Int, megapixels: Double, gpu: String,
                              usdPerSecond: Double, timings: GPUTimings, warm: Bool, idleSeconds: Double,
                              containers: Int = 1)
        -> CostEstimate.Line
    {
        let gpus = max(1, min(containers, jobs))
        let loads = Double(warm ? gpus - 1 : gpus)
        let seconds = loads * timings.loadSeconds(task: task)
            + Double(jobs) * timings.seconds(task: task, megapixels: megapixels) + Double(gpus) * idleSeconds
        return .init(label: label, count: jobs, gpu: gpus > 1 ? "\(gpus)× \(gpu)" : gpu, seconds: seconds,
                     usd: seconds * usdPerSecond)
    }
}

/// How long a server task's jobs take, learned from the jobs that ran (GPU seconds per job, and the model loading
/// of a cold start), so the next estimate is closer. Until a task has run, conservative defaults measured or guessed
/// for its fast mode. Kept in the library (`gpu-timings.json`).
public struct GPUTimings: Codable, Sendable, Equatable {
    public struct Entry: Codable, Sendable, Equatable {
        /// GPU seconds per job (a running average).
        public var seconds: Double
        /// At this size.
        public var megapixels: Double
        public var count: Int
    }

    public struct Load: Codable, Sendable, Equatable {
        public var seconds: Double
        public var count: Int
    }

    public var jobs: [String: Entry] = [:]
    public var loads: [String: Load] = [:]
    /// When each task last finished a job: its worker is likely still warm within the server's idle window.
    public var lastJob: [String: Date] = [:]

    public init() {}

    /// The newest jobs count most: the average covers about the last 10.
    static let window = 10

    /// Defaults per task: GPU seconds per job at a size, and loading. The Qwen ones on an H100, from Modal on 2026-11-15
    /// (fast: 4.2 s and 6.9 s per job, 52 s and 45 s cold loads), with some room. Both are for their full modes, as
    /// Movie Studio runs them so the negative applies: guesses until learned, from the steps and guidance passes
    /// (Qwen-Image 50 steps with CFG ≈ 6× fast's GPU seconds, Qwen-Image-Edit 40 with CFG ≈ 10×).
    public static let defaults: [String: (seconds: Double, megapixels: Double, load: Double)] = [
        "qwen-image": (30, 1.5, 60),
        "qwen-image-edit": (75, 1.0, 60),
        // Their fast modes (Movie Studio's Fast switch), as measured.
        "qwen-image:fast": (5, 1.5, 60),
        "qwen-image-edit:fast": (8, 1.0, 60),
        "sdxl": (5, 1.0, 15),
        "sd35-large": (3, 1.0, 40),
        // Quality modes of the tasks whose plain name is fast (Wan Lightning, LTX distilled, SD 3.5 Turbo) and
        // chroma's Flash: guesses from steps × guidance passes until learned, except chroma's Flash measured
        // ≈ 10 s on an L40S 2026-11-25.
        "wan22-i2v:quality": (240, 32.3, 90),
        "wan22-t2v:quality": (240, 32.3, 90),
        "ltx23-video:quality": (300, 47, 60),
        "sd35-large:quality": (40, 1.0, 40),
        "chroma:fast": (10, 1.0, 30),
        "flux1-dev": (20, 1.0, 45),
        // Full Chroma1-HD (40 steps with guidance), as character photos run it, measured on Modal's L40S on 2026-11-25:
        // ≈ 50–57 s a job at 832×1216, a 26 s cold load. Flash (fast) took 10 s, so learned timings bring it down.
        "chroma": (55, 1.0, 30),
        // A clip's "megapixels" are megapixels × frames (`MovieShots.work`): 832×480 × 81 frames ≈ 32.3. Measured
        // on Modal's H100 on 2026-11-10: 24 s a clip with fast on, about 90 s to load.
        "wan22-i2v": (24, 32.3, 90),
        // Text to video: the same size of model and steps; a guess until learned.
        "wan22-t2v": (24, 32.3, 90),
        // LTX-2.3, fast (8 steps) with its sound, fp4 on a B200: a guess (5 s at 768×512 ≈ 47) until learned.
        "ltx23-video": (40, 47, 60),
        // S2V as measured on Modal's H100 on 2026-11-15 with flash-attn (832×448, one 80-frame pass): 28 s of text,
        // audio and VAE encoding, 9.8 s a step (both guidance passes), so ≈ 430 s for the default 40 steps; a 77 s
        // cold load. The rest are guesses until measured; the audio models' work is seconds of audio
        // (`MovieVoices.work`).
        "wan22-s2v": (450, 32.3, 90),
        // The distilled lip-sync models: guesses (8 and 4 steps of a 14–16B DiT) until measured.
        "longcat-avatar": (90, 32.3, 120),
        "infinitetalk": (60, 32.3, 150),
        // Wan-Animate-2 on an H200 (2026-11-27): 145 s for 5 s at 576×841 (0.48 MP × 120 frames); load and compile 75 s.
        "wan-animate2": (145, 58.1, 75),
        "qwen3-tts": (6, 4, 60),
        "breeze-tts": (6, 4, 60),
        // MiniMax H3, fast (8 steps), fp8 on a B200 (fp4 until 2026-12-09): a 5 s 1344×768 clip is 124 frames ≈ 128.
        // Measured on Modal on 2026-11-29 in fp4: 31–56 s to sample a clip (67–73 s with reference pictures), a 27–38 s
        // cold load; fp8 on 2026-12-09: 35.3 s to sample (fp4 30.5 s), a 37.9 s warm job.
        "h3-video": (45, 128, 35),
        // MiniMax H3 Fastest (AnyFlow 2.0, 4 steps), measured on Modal: in fp4 on 2026-12-08, 17.4–17.6 s to sample a
        // 5 s 1344×768 clip vs 29.2 s for Fast (8 steps), ≈ 19–20 s a warm job; in fp8 (the default since 2026-12-09)
        // a step takes ≈ 15 % longer (3.97 vs 3.39 s on a cold container).
        "h3-video:fastest": (32, 128, 35),
        "h3-references": (70, 128, 35),
        // From references at Fastest (AnyFlow 2.0 Ref2VA, 4 steps), one picture and one voice, measured on Modal
        // 2026-12-08: 20 s to sample a 5 s 1344×768 clip (3.7 s a step), a 22.6 s warm job vs 53.4 s for Fast.
        "h3-references:fastest": (32, 128, 35),
        // Their Quality mode (49 steps): guesses from 49 vs 8 model evaluations (≈ 4.4 s an evaluation on a B200 in
        // fp4, a little more in fp8, plus setup) until learned.
        "h3-video:quality": (230, 128, 35),
        "h3-references:quality": (290, 128, 35),
        // The 3D object's tasks, measured on Modal on 2026-12-01: an H3 Image concept (1024², 6 steps, fp4 on a B200;
        // fp8 since 2026-12-09, about the same: 3.0 vs 2.8 s to sample 832×1216)
        // 8.2 s with a 40 s cold load; a Hunyuan3D mesh with texture (L40S) 67 s with an 88 s load; mesh-ops (CPU) 1.3 s
        // with a 13 s cold start. Before these, the 60 s / 120 s fallbacks made the concept sheets 3–5× too high.
        "h3-image": (9, 1.05, 45),
        "hunyuan3d": (70, 1.0, 90),
        "mesh-ops": (3, 1.0, 15),
        // MV-Adapter, measured on Modal on 2026-12-02: 4 views in 19 s on an L40S, a 30 s cold load.
        "mv-adapter": (20, 1.0, 35),
        // SeedVR2 upscaler, measured on Modal on 2026-12-03 (H100). Pictures: output megapixels (3840×2194 ≈ 8.4),
        // 6–8 s Fast (3B), 8.3 s Quality (7B). A video's work is output megapixels × frames: a 5 s 1344×768 H3 clip to
        // 3840×2194 (≈ 1045) took 378 s Fast; Quality is ≈ 8 % slower (the tiled VAE at 4K is ¾ of the time, the DiT
        // the rest). Both DiTs load together in 20–30 s.
        "upscale-image": (8, 8.4, 30),
        "upscale-image:quality": (9, 8.4, 30),
        "upscale-video": (378, 1045, 30),
        "upscale-video:quality": (410, 1045, 30),
        "stable-audio-3": (4, 5, 40),
        "ace-step-xl": (25, 30, 90),
    ]

    /// Which mode a task's plain timing name holds (its history so far); the other mode is timed apart under
    /// `task:fast` or `task:quality` (`timingTask`). Loading and the warm worker are the task's, shared.
    public enum PlainMode: Sendable { case fast, full }

    public static let modes: [String: PlainMode] = [
        "qwen-image": .full, "qwen-image-edit": .full, "chroma": .full,
        "h3-video": .fast, "h3-references": .fast, "wan22-i2v": .fast, "wan22-t2v": .fast,
        "ltx23-video": .fast, "sd35-large": .fast, "upscale-image": .fast, "upscale-video": .fast,
    ]

    /// Tasks whose plain name holds the full mode: their fast jobs are kept under `task:fast`.
    public static var modeTimed: Set<String> { Set(modes.filter { $0.value == .full }.map(\.key)) }

    /// Tasks whose plain name holds the fast mode: their Quality jobs are kept under `task:quality`.
    public static var qualityTimed: Set<String> { Set(modes.filter { $0.value == .fast }.map(\.key)) }

    /// The name a job's times are kept under: the task, `task:fast` for a fast job of a task whose plain name is
    /// full, or `task:quality` for a non-fast job of a task whose plain name is fast.
    /// MiniMax H3's Fastest mode (`fastest` with `fast`) is kept under `h3-video:fastest` / `h3-references:fastest`.
    public static func timingTask(_ task: String, fast: Bool, fastest: Bool = false) -> String {
        if fastest && fast && ["h3-video", "h3-references"].contains(task) { return task + ":fastest" }
        switch modes[task] {
        case .full where fast: return task + ":fast"
        case .fast where !fast: return task + ":quality"
        default: return task
        }
    }

    /// The mode a job ran in when its record has no `fast` setting: the mode its plain name holds (full for tasks
    /// without modes).
    public static func assumedFast(_ task: String) -> Bool { modes[task] == .fast }

    /// The server task a timing name is for (`qwen-image:fast` → `qwen-image`).
    public static func serverTask(_ timing: String) -> String {
        timing.split(separator: ":", maxSplits: 1).first.map(String.init) ?? timing
    }

    /// Jobs of a task are bucketed by size (half-megapixel steps), since time grows with the pixel count.
    static func key(_ task: String, _ megapixels: Double) -> String {
        "\(task)@\(String(format: "%.1f", max(0.5, (megapixels * 2).rounded() / 2)))"
    }

    /// `task` may be a timing name (`timingTask`): the job's time goes under it, its load and finish under the task.
    public mutating func record(task: String, megapixels: Double, gpuSeconds: Double, loadSeconds: Double,
                                at date: Date = Date()) {
        let k = Self.key(task, megapixels)
        var e = jobs[k] ?? Entry(seconds: gpuSeconds, megapixels: megapixels, count: 0)
        e.count += 1
        e.seconds += (gpuSeconds - e.seconds) / Double(min(e.count, Self.window))
        e.megapixels = megapixels
        jobs[k] = e
        let server = Self.serverTask(task)
        if loadSeconds >= 1 {
            var l = loads[server] ?? Load(seconds: loadSeconds, count: 0)
            l.count += 1
            l.seconds += (loadSeconds - l.seconds) / Double(min(l.count, Self.window))
            loads[server] = l
        }
        lastJob[server] = date
    }

    /// GPU seconds per job at this size: learned at this size, else scaled from the task's nearest learned size or
    /// its default (time ∝ pixels), else a minute.
    public func seconds(task: String, megapixels: Double) -> Double {
        if let e = jobs[Self.key(task, megapixels)] { return e.seconds }
        let learned = jobs.filter { $0.key.hasPrefix(task + "@") }.values
            .min { abs($0.megapixels - megapixels) < abs($1.megapixels - megapixels) }
        if let e = learned { return e.seconds * megapixels / max(e.megapixels, 0.1) }
        if let d = Self.defaults[task] { return d.seconds * megapixels / d.megapixels }
        return 60
    }

    public func loadSeconds(task: String) -> Double {
        let server = Self.serverTask(task)
        return loads[server]?.seconds ?? Self.defaults[task]?.load ?? Self.defaults[server]?.load ?? 120
    }

    /// Whether the task's worker probably hasn't shut down yet.
    public func isWarm(task: String, idleSeconds: Double, now: Date = Date()) -> Bool {
        lastJob[Self.serverTask(task)].map { now.timeIntervalSince($0) < idleSeconds - 15 } ?? false
    }

    public static func load(_ url: URL) -> GPUTimings {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(GPUTimings.self, from: $0) } ?? GPUTimings()
    }

    public func save(_ url: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try e.encode(self).write(to: url, options: .atomic)
    }
}

/// A cost confirmation on screen: the estimate, and what to run when the user approves.
public struct CostGate: Identifiable {
    public let id = UUID()
    public var estimate: CostEstimate
    public var run: @MainActor () -> Void
    /// Told the chosen plan's `parallel` before `run`, when the estimate offers plans.
    public var choose: @MainActor (Int) -> Void = { _ in }

    public init(estimate: CostEstimate, run: @escaping @MainActor () -> Void,
                choose: @escaping @MainActor (Int) -> Void = { _ in }) {
        self.estimate = estimate; self.run = run; self.choose = choose
    }
}
