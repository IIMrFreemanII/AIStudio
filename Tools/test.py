#!/usr/bin/env python3
"""The whole test suite in parallel processes: what `swift test` runs, in a fraction of the time.

`swift test` runs the test targets one after another (an xctest process per target), each
serially on its main thread, and apps built on MetalGraphics must: `HeadlessApp` swaps
process-wide globals (`UIStorage.defaults`, `MainQueue.post`, the theme, the window opener), so a
process holds one app at a time, and `--parallel` is never passed. This script builds once, then
runs several `swift test --skip-build --filter <shard>` at once. Each has its own processes,
globals and temporary folder (`TMPDIR`), plus its own preferences suite when `defaultsSuiteEnv`
is set (below), and runs its tests as `swift test` does. `UserDefaults.standard` itself is shared
between shards (every xctest process writes the `com.apple.dt.xctest.tool` domain through
cfprefsd, which ignores `CFFIXED_USER_HOME`), so a target that writes `.standard` directly, not
through the named variable, belongs in `whole`.

It is project-agnostic: the same file runs any Swift package's tests (the library's copy in
`Templates/App/Tools` is kept identical to it by `Tools/test-consumers.py`). It works in the
package root, the folder above `Tools/`.

A shard is a set of whole test targets. A target that alone takes longer than a shard should is
split by class, and such a class by test method, unless `Tools/test.json` keeps it whole. A
target's swift-testing tests outside any suite (top-level `@Test func`s) count as one class of it,
`<top level>`. Shards
are packed from the last full run's times, longest first: `.build/test-times.json`, written by
each full run that passes, or the committed seed `Tools/test-times.json` before the first
(`--update-seed` rewrites it; a missing seed is fine).

`Tools/test.json` is optional (absent or empty: the defaults); keys starting with `//` are
comments:

    {"split": "*", "whole": [], "skip": [], "env": {}, "swiftArgs": [], "before": [], "defaultsSuiteEnv": null,
     "together": [], "alone": []}

- `split`: `"*"` (default) lets every test target be split by class (and a long class by
  method); or a list of the target names allowed to split, the others run whole.
- `whole`: targets that always run whole in one process, whatever `split` says: for process-wide
  state the per-shard isolation cannot cover. Each is a name or `{"target": "X", "reason": "…"}`.
- `skip`: targets this runner never runs, because `swift test` cannot run them: each a name or
  `{"target": "X", "reason": "…"}`, e.g. tests that need Metal shaders only `xcodebuild` compiles
  (mlx-swift's). They are still built; the run prints them with their reasons, and a selection
  naming one runs nothing for it.
- `env`: environment variables set for every build and shard.
- `swiftArgs`: extra arguments for every `swift build`, `swift test` and test listing the runner
  makes, put right after the subcommand, before the runner's own: for a project that builds in
  its own scratch path or with its own flags, e.g. `["--scratch-path", ".build-dev", "-Xswiftc",
  "-O"]`. Every command runs in the package root, so relative paths resolve against it. The
  recorded times stay in `.build/test-times.json` whatever the scratch path.
- `defaultsSuiteEnv`: the name of an environment variable by which the code under test picks a
  `UserDefaults` suite instead of `.standard` (MetalGraphics apps: `METALGRAPHICS_DEFAULTS_SUITE`,
  read by `UIStorage.defaults`). Each shard's process gets it set to a suite of its own,
  `swift-test.<runner pid>.<shard index>`; the build does not. The suites are deleted when the run
  ends, passed, failed or interrupted (`defaults delete`, then the plist in
  `~/Library/Preferences`). Unset by default.
- `together`: `"Target.Class"` entries that run as one unit, in one process, one after another,
  never split by method; the rest of their targets still splits. For classes that share state
  the isolation cannot cover (a class that writes `UserDefaults.standard` directly). A class that
  is not in the test list, or whose target is in `whole` or may not split, is ignored with a
  warning on stderr.
- `alone`: `"Target.Class"` entries that run after the parallel shards, each by itself in its own
  process: for tests that measure wall-clock time and fail when every core is busy. The rest of
  their targets still splits. A class not in the test list, or in `together` too, is ignored
  with a warning on stderr.
- `before`: commands (each a list of arguments) run once, in order, from the package root, before
  the build; a non-zero exit stops the run. Skipped with `--skip-build` and `--plan`, e.g.
  `[["python3", "Tools/modules/inlinable.py", ".build-dev"]]`.

    python3 Tools/test.py                      # build, then every test, -j from the core count
    python3 Tools/test.py -j 6                 # six processes
    python3 Tools/test.py --skip-build         # what was last built
    python3 Tools/test.py StorybookTests       # some targets (or Target.Class), still sharded
    python3 Tools/test.py --plan               # the shards, without running them
    python3 Tools/test.py -c release           # release build (-Xswiftc -enable-testing)
    python3 Tools/test.py --profiler Profiler  # a profiling build (MG_PROFILER=1, .build/profiler)
                                               # (packages built on MetalGraphics)

Exits 1 when a test fails, a shard crashes, or fewer tests ran than were listed.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# The last full run's times, untracked; the committed seed until the first run (and with
# `--update-seed`, rewritten from the run).
TIMES = ROOT / ".build" / "test-times.json"
SEED = ROOT / "Tools" / "test-times.json"
# A test with no recorded time: most take a few milliseconds, a HeadlessApp test about a second.
DEFAULT_SECONDS = 0.05
# Each `swift test` launches every test bundle (those its filter leaves empty too), for XCTest and
# again for swift-testing, and sets up Metal before the first test.
PROCESS_OVERHEAD = 2.0

# Searched for anywhere in a line, not matched at its start: a test that prints without a final
# newline leaves XCTest's line glued to the end of its output.
XCTEST_CASE = re.compile(r"Test Case '-\[(\w+)\.(\w+) (\w+)\]' (passed|failed|skipped) \((\d+\.\d+) seconds\)")
XCTEST_ERROR = re.compile(r"(/[^:]*):(\d+): error: -\[(\w+)\.(\w+) (\w+)\] : (.*)$")
# swift-testing's summary of a bundle: `Test run with 12 tests in 2 suites passed after …`.
SWT_SUMMARY = re.compile(r"Test run with (\d+) tests? .*?(passed|failed)")
# `✘ Test name() failed after 0.1 seconds with 1 issue.`, `✘ Test name() recorded an issue at …`.
SWT_FAILURE = re.compile(r"^\S+\s+Test .* (failed after|recorded an issue)")


@dataclass
class Unit:
    """A target, one class (or swift-testing suite) of a split target, or one method of a split class."""
    target: str
    cls: str | None
    tests: list[str]  # "Target.Class/method"
    seconds: float
    swift_testing: bool  # holds swift-testing tests (`func name()` with parentheses)
    xctest: bool
    method: str | None = None
    group: list[tuple[str, str]] | None = None  # `together`: the (target, class) pairs, run in one process
    patterns: list[str] | None = None  # a selection narrower than the unit: exactly what to run
    alone: bool = False  # `alone`: runs after the parallel shards, by itself

    @property
    def name(self) -> str:
        if self.group:
            return "together(" + ", ".join(f"{t}.{c}" for t, c in self.group) + ")"
        if self.cls is None:
            return self.target
        return f"{self.target}.{self.cls}" + (f"/{self.method}" if self.method else "")

    @property
    def pattern(self) -> str:
        if self.patterns:
            return "|".join(self.patterns)
        if self.group:
            return "|".join(f"{re.escape(t)}\\.{re.escape(c)}/" for t, c in self.group)
        if self.cls is None:
            return f"{re.escape(self.target)}\\."
        if self.method:
            return f"{re.escape(self.target)}\\.{re.escape(self.cls)}/{re.escape(self.method)}$"
        if self.cls == TOP_LEVEL:
            return top_level_pattern(self.target)
        return f"{re.escape(self.target)}\\.{re.escape(self.cls)}/"


@dataclass
class Shard:
    index: int
    units: list[Unit] = field(default_factory=list)

    @property
    def seconds(self) -> float:
        return sum(u.seconds for u in self.units) + PROCESS_OVERHEAD

    @property
    def tests(self) -> int:
        return sum(len(u.tests) for u in self.units)

    @property
    def label(self) -> str:
        names = [u.name for u in sorted(self.units, key=lambda u: -u.seconds)]
        return ", ".join(names[:3]) + (f" +{len(names) - 3}" if len(names) > 3 else "")


@dataclass
class Result:
    shard: Shard
    code: int = 0
    seconds: float = 0
    log: Path | None = None
    tmp: Path | None = None
    times: dict[str, float] = field(default_factory=dict)  # "Target.Class/method" -> seconds
    failed: list[str] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)
    ran: int = 0
    swt_ran: int = 0


# Tools/test.json's `swiftArgs`, put after every swift subcommand (set by main).
SWIFT_ARGS: list[str] = []


# Tools/test.json's `defaultsSuiteEnv` (set by main): each shard gets its own preferences suite.
SUITE_ENV: str | None = None


def suite_name(index: int) -> str:
    return f"swift-test.{os.getpid()}.{index}"


def delete_suites(indices: list[int]) -> None:
    """Removes the shards' preferences suites, from cfprefsd and then from disk; errors are ignored."""
    for index in indices:
        suite = suite_name(index)
        subprocess.run(["defaults", "delete", suite], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            (Path.home() / "Library" / "Preferences" / f"{suite}.plist").unlink()
        except OSError:
            pass


def swift(args: list[str], config: list[str]) -> list[str]:
    return ["swift", args[0], *SWIFT_ARGS, *args[1:], *config]


def list_tests(config: list[str]) -> list[str]:
    out = subprocess.run(swift(["test", "list", "--skip-build"], config), cwd=ROOT, capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"swift test list failed:\n{out.stdout}{out.stderr}")
    return [line.strip() for line in out.stdout.splitlines() if LISTED.match(line.strip())]


# `swift test list` lines: `Target.Class/method` (XCTest), `Target.Suite/test()` (swift-testing), and
# `Target.test()` for a swift-testing test outside any suite (a top-level `@Test func`).
LISTED = re.compile(r"^\w+\.\w+/|^\w+\.[^/\s(]+\(.*\)$")
# The class a target's top-level swift-testing tests are put in. Not a name a test can have, so
# `together` and `alone` cannot name it.
TOP_LEVEL = "<top level>"


def top_level_pattern(target: str) -> str:
    """A filter for every top-level test of `target`. swift-testing matches it against the test's
    ID, `Target.name` followed by its source location, so a name ends at its `(`."""
    return f"{re.escape(target)}\\.[^/.(]+\\("


CONFIG = ROOT / "Tools" / "test.json"


@dataclass
class Config:
    """Tools/test.json: which targets may be split across processes, which never, extra environment."""
    split: set[str] | None = None  # None: every target may split
    whole: dict[str, str] = field(default_factory=dict)  # target -> reason ("" when none given)
    skip: dict[str, str] = field(default_factory=dict)  # target -> reason: never run here
    env: dict[str, str] = field(default_factory=dict)
    swift_args: list[str] = field(default_factory=list)
    before: list[list[str]] = field(default_factory=list)
    together: list[str] = field(default_factory=list)  # "Target.Class", run in one process
    alone: list[str] = field(default_factory=list)  # "Target.Class", each run by itself after the shards
    defaults_suite_env: str | None = None

    def may_split(self, target: str) -> bool:
        return target not in self.whole and (self.split is None or target in self.split)


def load_config() -> Config:
    """Tools/test.json, or the defaults when it is absent or empty."""
    try:
        text = CONFIG.read_text()
    except OSError:
        return Config()
    if not text.strip():
        return Config()
    try:
        data = json.loads(text)
    except ValueError as error:
        sys.exit(f"{CONFIG}: {error}")
    if not isinstance(data, dict):
        sys.exit(f"{CONFIG}: expected an object")
    data = {k: v for k, v in data.items() if not k.startswith("//")}
    split = data.get("split", "*")
    if split == "*":
        split_set = None
    elif isinstance(split, list) and all(isinstance(t, str) for t in split):
        split_set = set(split)
    else:
        sys.exit(f'{CONFIG}: "split" is "*" or a list of target names')
    whole: dict[str, str] = {}
    for entry in data.get("whole", []):
        if isinstance(entry, str):
            whole[entry] = ""
        elif isinstance(entry, dict) and isinstance(entry.get("target"), str):
            whole[entry["target"]] = str(entry.get("reason", ""))
        else:
            sys.exit(f'{CONFIG}: "whole" entries are a target name or {{"target": …, "reason": …}}')
    skip: dict[str, str] = {}
    for entry in data.get("skip", []):
        if isinstance(entry, str):
            skip[entry] = ""
        elif isinstance(entry, dict) and isinstance(entry.get("target"), str):
            skip[entry["target"]] = str(entry.get("reason", ""))
        else:
            sys.exit(f'{CONFIG}: "skip" entries are a target name or {{"target": …, "reason": …}}')
    env = data.get("env", {})
    if not isinstance(env, dict):
        sys.exit(f'{CONFIG}: "env" is an object of variables')
    swift_args = data.get("swiftArgs", [])
    if not isinstance(swift_args, list) or not all(isinstance(a, str) for a in swift_args):
        sys.exit(f'{CONFIG}: "swiftArgs" is a list of strings')
    before = data.get("before", [])
    if not isinstance(before, list) or not all(isinstance(c, list) and c and all(isinstance(a, str) for a in c) for c in before):
        sys.exit(f'{CONFIG}: "before" is a list of commands, each a non-empty list of strings')
    suite_env = data.get("defaultsSuiteEnv")
    if suite_env is not None and not (isinstance(suite_env, str) and suite_env):
        sys.exit(f'{CONFIG}: "defaultsSuiteEnv" is an environment variable name')
    together = data.get("together", [])
    if not isinstance(together, list) or not all(isinstance(c, str) and re.fullmatch(r"\w+\.\w+", c) for c in together):
        sys.exit(f'{CONFIG}: "together" is a list of "Target.Class"')
    alone = data.get("alone", [])
    if not isinstance(alone, list) or not all(isinstance(c, str) and re.fullmatch(r"\w+\.\w+", c) for c in alone):
        sys.exit(f'{CONFIG}: "alone" is a list of "Target.Class"')
    return Config(split_set, whole, skip, {str(k): str(v) for k, v in env.items()}, swift_args, before,
                  together=together, alone=alone, defaults_suite_env=suite_env)

# A test at least this long keeps its own time in Tools/test-times.json, to split its class.
SLOW_TEST = 1.0


def load_times() -> tuple[dict[str, float], dict[str, float]]:
    for path in (TIMES, SEED):
        try:
            data = json.loads(path.read_text())
            return data.get("classes", {}), data.get("slow_tests", {})
        except (OSError, ValueError):
            continue
    return {}, {}


def class_of(test: str) -> tuple[str, str]:
    target, rest = test.split(".", 1)
    if "/" not in rest:
        return target, TOP_LEVEL
    return target, rest.split("/", 1)[0]


def class_pattern(target: str, cls: str, members: list[str], full: int) -> str:
    """A filter for these tests of one class: the class, or (part of an XCTest class selected) each method."""
    if cls == TOP_LEVEL:
        if len(members) < full:
            return "|".join(f"{re.escape(t.split('(', 1)[0])}\\(" for t in members)
        return top_level_pattern(target)
    if len(members) < full and not any("(" in t for t in members):
        return "|".join(f"{re.escape(t)}$" for t in members)
    return f"{re.escape(target)}\\.{re.escape(cls)}/"


def make_units(tests: list[str], times: dict[str, float], slow: dict[str, float], jobs: int, selected: list[str],
               config: Config) -> list[Unit]:
    # How many tests each class and target has, to tell a selection narrower than either.
    class_count: dict[tuple[str, str], int] = {}
    for test in tests:
        key = class_of(test)
        class_count[key] = class_count.get(key, 0) + 1
    by_class: dict[tuple[str, str], list[str]] = {}
    for test in tests:
        target, cls = class_of(test)
        if selected and not any(target == s or f"{target}.{cls}" == s or s in test for s in selected):
            continue
        by_class.setdefault((target, cls), []).append(test)

    def seconds(key: tuple[str, str], members: list[str]) -> float:
        return times.get(f"{key[0]}.{key[1]}", DEFAULT_SECONDS * len(members))

    listed = {class_of(t) for t in tests}
    # `alone`: each class a unit of its own, run after the shards; taken out of its target.
    alone_units: list[Unit] = []
    for entry in config.alone:
        target, cls = entry.split(".")
        if (target, cls) not in listed:
            print(f"alone: {entry} is not in the test list; ignored", file=sys.stderr)
        elif entry in config.together:
            print(f"alone: {entry} ignored, it is in `together` too", file=sys.stderr)
        elif (target, cls) in by_class:
            members = by_class.pop((target, cls))
            alone_units.append(Unit(target, cls, members, seconds((target, cls), members),
                                    any("(" in t for t in members), any("(" not in t for t in members),
                                    patterns=[class_pattern(target, cls, members, class_count[(target, cls)])], alone=True))

    # `together`: those classes form one unit, taken out of their targets (which split around them).
    group: list[tuple[str, str]] = []
    for entry in config.together:
        target, cls = entry.split(".")
        if (target, cls) not in listed:
            print(f"together: {entry} is not in the test list; ignored", file=sys.stderr)
        elif target in config.whole:
            print(f"together: {entry} ignored, {target} is in `whole`", file=sys.stderr)
        elif not config.may_split(target):
            print(f"together: {entry} ignored, {target} is not allowed to split (it runs whole anyway)", file=sys.stderr)
        elif (target, cls) in by_class and (target, cls) not in group:
            group.append((target, cls))
    group_tests = [t for key in group for t in by_class.pop(key)]
    group_seconds = sum(seconds(key, [t for t in tests if class_of(t) == key]) for key in group)
    grouped_targets = {t for t, _ in group}

    by_target: dict[str, list[tuple[str, list[str], float]]] = {}
    for key, members in by_class.items():
        by_target.setdefault(key[0], []).append((key[1], members, seconds(key, members)))
    total = sum(s for classes in by_target.values() for _, _, s in classes) + group_seconds
    # The length a shard should have; a target longer than that is split by class.
    ideal = total / max(1, jobs)

    units = []
    if group:
        print(f"together: {', '.join(f'{t}.{c}' for t, c in group)} (1 unit)")
        group_patterns = [class_pattern(t, c, [m for m in group_tests if class_of(m) == (t, c)], class_count[(t, c)])
                          for t, c in group]
        units.append(Unit(group[0][0], group[0][1], group_tests, group_seconds,
                          any("(" in t for t in group_tests), any("(" not in t for t in group_tests), group=group,
                          patterns=group_patterns))
    for target, classes in by_target.items():
        target_seconds = sum(s for _, _, s in classes)
        if config.may_split(target) and (target in grouped_targets or (target_seconds > ideal and len(classes) > 1)):
            for cls, members, s in classes:
                if s > ideal and len(members) > 1 and not any("(" in t for t in members):
                    # A class longer than a shard: a unit per method, each with its own time when
                    # it is slow, the rest of the class's time shared by the others.
                    known = {t: slow[t] for t in members if t in slow}
                    rest = max(0.0, s - sum(known.values())) / max(1, len(members) - len(known))
                    for t in members:
                        units.append(Unit(target, cls, [t], known.get(t, rest), False, True, method=t.split("/", 1)[1]))
                else:
                    narrower = len(members) < class_count[(target, cls)]
                    units.append(Unit(target, cls, members, s, any("(" in t for t in members), any("(" not in t for t in members),
                                      patterns=[class_pattern(target, cls, members, class_count[(target, cls)])] if narrower else None))
        else:
            members = [t for _, ms, _ in classes for t in ms]
            # Only part of the target selected (or a grouped class taken out): name exactly what runs.
            narrower = len(members) < sum(n for (t, _), n in class_count.items() if t == target)
            units.append(Unit(target, None, members, target_seconds,
                              any("(" in t for t in members), any("(" not in t for t in members),
                              patterns=[class_pattern(target, cls, ms, class_count[(target, cls)]) for cls, ms, _ in classes]
                              if narrower else None))
    return units + alone_units


def pack(units: list[Unit], jobs: int) -> list[Shard]:
    """Longest first, each into the shard that ends soonest."""
    shards = [Shard(i) for i in range(min(jobs, len(units)))]
    for unit in sorted(units, key=lambda u: -u.seconds):
        min(shards, key=lambda s: s.seconds).units.append(unit)
    return [s for s in shards if s.units]


def run_shard(shard: Shard, config: list[str], run_dir: Path, lock: threading.Lock, progress: dict) -> Result:
    result = Result(shard)
    result.tmp = run_dir / f"tmp-{shard.index}"
    result.tmp.mkdir(parents=True)
    result.log = run_dir / f"shard-{shard.index}.log"
    pattern = "^(" + "|".join(u.pattern for u in shard.units) + ")"
    xunit = run_dir / f"shard-{shard.index}.xml"  # swift-testing writes shard-N-swift-testing.xml (this one with XCTest off)
    args = ["test", "--skip-build", "--filter", pattern, "--xunit-output", str(xunit)]
    if not any(u.swift_testing for u in shard.units):
        args.append("--disable-swift-testing")
    if not any(u.xctest for u in shard.units):
        args.append("--disable-xctest")
    env = dict(os.environ)
    # Every temporary file a test writes (NSTemporaryDirectory, FileManager.temporaryDirectory)
    # lands in the shard's own folder: no two processes share one.
    env["TMPDIR"] = str(result.tmp) + "/"
    if SUITE_ENV:
        env[SUITE_ENV] = suite_name(shard.index)
    start = time.monotonic()
    with open(result.log, "w") as log:
        log.write(f"$ swift {' '.join(args + config)}\n")
        log.flush()
        proc = subprocess.Popen(swift(args, config), cwd=ROOT, env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, errors="replace")
        assert proc.stdout
        for line in proc.stdout:
            log.write(line)
            m = XCTEST_CASE.search(line)
            if m:
                target, cls, method, status, secs = m.groups()
                key = f"{target}.{cls}/{method}"
                result.times[key] = float(secs)
                result.ran += 1
                if status == "failed":
                    result.failed.append(key)
                with lock:
                    progress["done"] += 1
                continue
            m = XCTEST_ERROR.search(line)
            if m:
                result.errors.append(f"{m.group(3)}.{m.group(4)}/{m.group(5)}: {m.group(6)}  ({Path(m.group(1)).name}:{m.group(2)})")
                continue
            m = SWT_SUMMARY.search(line)
            if m:
                result.swt_ran += int(m.group(1))
            if SWT_FAILURE.match(line):
                result.failed.append(line.strip())
        result.code = proc.wait()
    swt = xunit.with_name(xunit.stem + "-swift-testing.xml")
    if not swt.exists() and "--disable-xctest" in args:
        swt = xunit  # with XCTest off, swift-testing writes the xunit file itself
    if swt.exists():
        try:
            for case in ET.parse(swt).getroot().iter("testcase"):
                classname = case.get("classname") or ""
                # A top-level test's class is its target: list it as `swift test list` does, `Target.test()`.
                key = f"{classname}/{case.get('name')}" if "." in classname else f"{classname}.{case.get('name')}"
                result.times[key] = result.times.get(key, 0) + float(case.get("time") or 0)
        except ET.ParseError:
            pass
    result.seconds = time.monotonic() - start
    with lock:
        progress["shards"] += 1
        state = "ok" if result.code == 0 and not result.failed else "FAILED"
        print(f"  shard {shard.index:>2} {state:<6} {result.seconds:6.1f} s  {result.ran:>4} XCTest + {result.swt_ran} swift-testing  "
              f"[{progress['shards']}/{progress['total']}]  {shard.label}", flush=True)
    return result


def save_times(results: list[Result], seed: bool) -> None:
    measured: dict[str, float] = {}
    slow: dict[str, float] = {}
    for r in results:
        for test, secs in r.times.items():
            target, cls = class_of(test)
            key = f"{target}.{cls}"
            if test.endswith(")"):
                # swift-testing runs a process's tests at once: their times overlap, and the
                # longest stands for the suite.
                measured[key] = max(measured.get(key, 0), secs)
                continue
            measured[key] = measured.get(key, 0) + secs
            if secs >= SLOW_TEST:
                slow[test] = round(secs, 3)
    if not measured:
        return
    merged = {k: round(v, 3) for k, v in measured.items()}
    text = json.dumps({
        "about": "Seconds per test class, and per test of a second or more, from a full Tools/test.py run: "
                 "what it packs shards with. Each full run that passes writes .build/test-times.json; "
                 "this seed (Tools/test-times.json) is used until then, and rewritten with --update-seed.",
        "classes": dict(sorted(merged.items())),
        "slow_tests": dict(sorted(slow.items())),
    }, indent=1) + "\n"
    for path in ([TIMES, SEED] if seed else [TIMES]):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("select", nargs="*", help="targets, Target.Class, or text a test's name contains")
    parser.add_argument("-j", "--jobs", type=int, default=0, help="processes at once (default: three quarters of the cores, at most 12)")
    parser.add_argument("-c", "--configuration", choices=["debug", "release"], default="debug")
    parser.add_argument("--skip-build", action="store_true", help="run what was last built")
    parser.add_argument("--plan", action="store_true", help="print the shards and stop")
    parser.add_argument("--keep", action="store_true", help="keep every shard's log and temporary folder")
    parser.add_argument("--no-save", action="store_true", help="leave the recorded times as they are")
    parser.add_argument("--update-seed", action="store_true", help="also rewrite the committed Tools/test-times.json")
    parser.add_argument("--profiler", action="store_true",
                        help="build and test with the profiler compiled in (MG_PROFILER=1, in .build/profiler); "
                             "for packages built on MetalGraphics, harmless elsewhere")
    args = parser.parse_args()

    jobs = args.jobs or max(2, min(12, (os.cpu_count() or 4) * 3 // 4))
    config = ["-c", "release", "-Xswiftc", "-enable-testing"] if args.configuration == "release" else []
    if args.profiler:
        # Every swift invocation below (and every shard, which copies this environment) builds and
        # tests the profiling build, in its own scratch path so the normal one is left alone.
        os.environ["MG_PROFILER"] = "1"
        config = ["--scratch-path", str(ROOT / ".build" / "profiler"), *config]
    settings = load_config()
    # The build and every shard (which copies this environment) get the configured variables.
    os.environ.update(settings.env)
    SWIFT_ARGS[:] = settings.swift_args
    global SUITE_ENV
    SUITE_ENV = settings.defaults_suite_env
    started = time.monotonic()

    if not args.skip_build and not args.plan:
        for command in settings.before:
            print(f"Running {' '.join(command)}…", flush=True)
            try:
                code = subprocess.run(command, cwd=ROOT).returncode
            except OSError as error:
                print(f"{command[0]}: {error}", file=sys.stderr)
                return 1
            if code != 0:
                print(f"{' '.join(command)} exited {code}", file=sys.stderr)
                return 1
        print(f"Building tests ({args.configuration})…", flush=True)
        build = subprocess.run(swift(["build", "--build-tests"], config), cwd=ROOT)
        if build.returncode != 0:
            return 1
    built = time.monotonic()

    tests = list_tests(config)
    if settings.skip:
        skipped = sorted({class_of(t)[0] for t in tests} & settings.skip.keys())
        for target in skipped:
            reason = settings.skip[target]
            print(f"skip: {target}" + (f" ({reason})" if reason else ""), flush=True)
        tests = [t for t in tests if class_of(t)[0] not in settings.skip]
    times, slow = load_times()
    units = make_units(tests, times, slow, jobs, args.select, settings)
    if not units:
        print("No test matches.", file=sys.stderr)
        return 1
    shards = pack([u for u in units if not u.alone], jobs)
    # `alone` classes: a shard each, run one after another once the parallel shards are done.
    for unit in (u for u in units if u.alone):
        shards.append(Shard(max((s.index for s in shards), default=-1) + 1, [unit]))
    parallel = sum(1 for s in shards if not s.units[0].alone)
    listed = sum(s.tests for s in shards)
    listed_xctest = sum(len([t for t in u.tests if "(" not in t]) for s in shards for u in s.units)

    if args.plan:
        for s in shards:
            print(f"shard {s.index:>2}  ~{s.seconds:6.1f} s  {s.tests:>4} tests  " + ", ".join(u.name for u in s.units)
                  + ("  (alone, after the others)" if s.units[0].alone else ""))
        print(f"{listed} tests in {len(shards)} shards; the longest ~{max(s.seconds for s in shards):.0f} s")
        for target, reason in sorted(settings.whole.items()):
            print(f"whole: {target}" + (f" ({reason})" if reason else ""))
        return 0

    run_dir = Path(tempfile.mkdtemp(prefix="swift-test-"))
    print(f"{listed} tests in {len(shards)} processes (-j {jobs}); logs in {run_dir}", flush=True)
    lock = threading.Lock()
    progress = {"done": 0, "shards": 0, "total": len(shards)}
    results: list[Result] = [None] * len(shards)  # type: ignore[list-item]

    def work(i: int) -> None:
        results[i] = run_shard(shards[i], config, run_dir, lock, progress)

    threads = [threading.Thread(target=work, args=(i,), daemon=True) for i in range(parallel)]
    try:
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        for i in range(parallel, len(shards)):
            alone = threading.Thread(target=work, args=(i,), daemon=True)
            alone.start()
            alone.join()
    finally:
        if SUITE_ENV:
            delete_suites([s.index for s in shards])
    ended = time.monotonic()

    ran = sum(r.ran for r in results)
    failed = [r for r in results if r.code != 0 or r.failed]
    missing = listed_xctest - ran
    print()
    print(f"{'shard':>5}  {'s':>6}  {'XCTest':>6}  {'swt':>4}  contents")
    for r in sorted(results, key=lambda r: -r.seconds):
        print(f"{r.shard.index:>5}  {r.seconds:6.1f}  {r.ran:>6}  {r.swt_ran:>4}  {r.shard.label}")
    print()
    for r in failed:
        print(f"shard {r.shard.index} exited {r.code}: {r.log}")
        for e in r.errors[:20]:
            print(f"    {e}")
        for f in r.failed[:20]:
            print(f"    failed: {f}")
        if r.code != 0 and not r.failed and not r.errors:
            print("    (no failed test reported: a crash or a build error; see the log's end)")
        print(f"    its temporary folder (snapshot diffs): {r.tmp}")
    if missing > 0:
        print(f"{missing} XCTest test(s) listed but never ran: a shard stopped early.")

    if not args.no_save and not args.select and not failed:
        save_times(results, args.update_seed)
    ok = not failed and missing <= 0
    if ok and not args.keep:
        shutil.rmtree(run_dir, ignore_errors=True)
    build_s = built - started
    print(f"{'PASSED' if ok else 'FAILED'}: {ran} XCTest + {sum(r.swt_ran for r in results)} swift-testing tests, "
          f"{len(failed)} failing shard(s); build {build_s:.0f} s, tests {ended - built:.0f} s, total {ended - started:.0f} s")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
