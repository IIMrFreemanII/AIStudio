#!/usr/bin/env python3
"""The menu bar against its fixture: AIStudio's menu bar, read live through MCP's `native menus`
(with `separators: true` and `refresh: true`, so each menu reads as it would open), in the
states below, compared with Tests/Fixtures/menubar.json.

    python3 Tools/menubar.py --check            # exit 1 on any difference, 2 when it can't run
    python3 Tools/menubar.py --record           # rewrite the fixture from the running app
    python3 Tools/menubar.py --check --state workflow --json

Build the app first (scripts/build-app.sh Debug). Each run launches one isolated live session
(a throwaway library and preferences suite, as Tools/coverage.py does) and sets the states up
with the app's own commands, in order:

  empty     a fresh launch: the blank workflow in front, nothing selected, nothing to undo
  workflow  a text-to-image tab (tabs.new) with one move made (graph.move: Undo has a name) and
            two of its nodes selected (graph.select): Copy, Duplicate, Align… enabled
  chat      a new chat in front (chat.new): Close Chat, Reply with Selection

Per item it records the path (menu > submenu > item), title, key and modifiers, enabled, checked,
hidden, whether it has a submenu, and the separators, in menu order. Items AppKit (or SwiftUI)
puts in by itself (Writing Tools, AutoFill, Start Dictation…, Emoji & Symbols, the Services
submenu's services, Enter Full Screen, the window list…) are recorded with `system` and their
reason, and never compared: they come and go with the OS and the windows. A few items' `enabled`
depends on more than the app (Show All, Cut and Copy): those are recorded with `volatile`, the
fields not compared.

A difference is reported per state: a missing or extra item or separator, a title (an item in
the same place under another name), a key or modifiers, enabled, checked, hidden, or an item
moved (the same title elsewhere in its menu).
"""
import argparse
import contextlib
import difflib
import fnmatch
import json
import os
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
from mcp_client import MCPClient, MCPError  # noqa: E402

FIXTURE = ROOT / "Tests/Fixtures/menubar.json"
EXECUTABLE = "build/AIStudio.app/Contents/MacOS/AIStudio"
STATES = ["empty", "workflow", "chat"]
SEPARATOR = "—"

# Items the system adds by itself, by path pattern (fnmatch, " > " between titles): recorded,
# never compared.
SYSTEM = {
    "AIStudio > Services > *": "the services installed on this Mac",
    "Edit > Writing Tools": "AppKit's own (Apple Intelligence)",
    "Edit > Writing Tools > *": "AppKit's own (Apple Intelligence)",
    "Edit > AutoFill": "AppKit's own",
    "Edit > AutoFill > *": "AppKit's own",
    "Edit > Start Dictation*": "AppKit's own",
    "Edit > Emoji & Symbols": "AppKit's own",
    "Edit > Substitutions*": "AppKit's own text menus",
    "Edit > Transformations*": "AppKit's own text menus",
    "Edit > Speech*": "AppKit's own text menus",
    "Edit > Spelling and Grammar*": "AppKit's own text menus",
    "View > Enter Full Screen": "AppKit's own, for windows that can go full screen",
    "View > Exit Full Screen": "AppKit's own, for windows that can go full screen",
    "View > Show Tab Bar": "AppKit's own window tabbing",
    "View > Show All Tabs": "AppKit's own window tabbing",
    "Window > Fill": "AppKit's own window tiling",
    "Window > Center": "AppKit's own window tiling",
    "Window > Move & Resize*": "AppKit's own window tiling",
    "Window > Full Screen Tile*": "AppKit's own window tiling",
    "Window > Tile *": "AppKit's own window tiling",
    "Window > Remove Window from Set": "AppKit's own window tiling",
    "Window > Return to Previous Size": "AppKit's own window tiling",
    "Window > Merge All Windows": "AppKit's own window tabbing",
    "Window > Show Previous Tab": "AppKit's own window tabbing",
    "Window > Show Next Tab": "AppKit's own window tabbing",
    "Window > Move Tab to New Window": "AppKit's own window tabbing",
    "Help > Toggle Sidebar": "SwiftUI's own, hidden",
}

# Items compared except for some fields, which depend on more than the app (another app hidden,
# which view has the keyboard).
VOLATILE = {
    "AIStudio > Hide Others": (["enabled"], "AppKit's: on while another app is visible"),
    "AIStudio > Show All": (["enabled"], "AppKit's: on while another app is hidden"),
    "Window > Minimize": (["enabled"], "AppKit's: on while a window is main, which a run in the background may lack"),
    "Window > Zoom": (["enabled"], "AppKit's: on while a window is main, which a run in the background may lack"),
    "Edit > Cut": (["enabled"], "the first responder's: a focused text"),
    "Edit > Copy": (["enabled"], "the first responder's: a focused text"),
    "Edit > Paste": (["enabled"], "the first responder's: a focused text"),
    "Edit > Delete": (["enabled"], "the first responder's: a focused text"),
    "Edit > Select All": (["enabled"], "the first responder's: a focused text"),
}

KEY_NAMES = {"\r": "return", "\n": "return", "\t": "tab", "\x1b": "escape", " ": "space",
             "\x7f": "delete", "\x08": "delete", "\x19": "tab", "\x03": "enter",
             "\uf700": "up", "\uf701": "down", "\uf702": "left", "\uf703": "right",
             "\uf728": "deleteForward", "\uf729": "home", "\uf72b": "end",
             "\uf72c": "pageUp", "\uf72d": "pageDown"}
FIELDS = ["key", "modifiers", "enabled", "checked", "hidden", "submenu"]


def say(text):
    print(text, flush=True)


def system_reason(path):
    return next((reason for pattern, reason in SYSTEM.items() if fnmatch.fnmatchcase(path, pattern)), None)


def key_name(key):
    if not key:
        return ""
    if key in KEY_NAMES:
        return KEY_NAMES[key]
    if len(key) == 1 and 0xF704 <= ord(key) <= 0xF726:
        return f"f{ord(key) - 0xF704 + 1}"
    return key.lower()


def normalize(items):
    """`native menus` items as the fixture records them: in order, separators named by the item
    before them, AppKit's window list and its own items marked `system`."""
    records, previous = [], {}
    window_list = False
    for item in items:
        path = item.get("path") or []
        parent = path[:-1]
        parent_key = " > ".join(parent)
        if item.get("separator"):
            after = previous.get(parent_key)
            record = {"path": " > ".join(parent + [SEPARATOR]), "separator": True,
                      "after": after, "hidden": bool(item.get("hidden"))}
        else:
            title = item.get("title", "")
            record = {"path": " > ".join(path), "title": title, "key": key_name(item.get("key", "")),
                      "modifiers": item.get("modifiers", []) if item.get("key") else [],
                      "enabled": bool(item.get("enabled")), "checked": bool(item.get("checked")),
                      "hidden": bool(item.get("hidden")), "submenu": bool(item.get("submenu"))}
            previous[parent_key] = title
        if parent == ["Window"] and not record.get("separator") and record["title"] == "Bring All to Front":
            window_list = True  # AppKit lists the windows after it
        elif parent == ["Window"] and window_list:
            record["system"] = "AppKit's window list: the open windows' titles"
        reason = system_reason(record["path"])
        under_system = any(r.get("system") and record["path"].startswith(r["path"] + " > ") for r in records)
        if reason or under_system:
            record["system"] = reason or "inside a system submenu"
        if not record.get("separator") and record["path"] in VOLATILE:
            record["volatile"] = VOLATILE[record["path"]][0]
        records.append(record)
    # A separator beside a system item is the system's too (AppKit puts one before its own).
    for i, record in enumerate(records):
        if not record.get("separator") or record.get("system"):
            continue
        parent = record["path"].rsplit(" > ", 1)[0]
        siblings = [r for r in records if r["path"].rsplit(" > ", 1)[0] == parent and r["path"].count(" > ") == record["path"].count(" > ")]
        at = next(j for j, r in enumerate(siblings) if r is record)
        before = next((r for r in reversed(siblings[:at]) if not r.get("separator")), None)
        after = next((r for r in siblings[at + 1:] if not r.get("separator")), None)
        if (before and before.get("system")) or (after and after.get("system")):
            record["system"] = "the separator of the system's items beside it"
    return records


def compared(records):
    """Per menu, the items a check compares, in order: (title or separator, record)."""
    menus = {}
    for record in records:
        if record.get("system"):
            continue
        parts = record["path"].split(" > ")
        parent = " > ".join(parts[:-1])
        menus.setdefault(parent, []).append(record)
    return menus


def q(value):
    return json.dumps(value, ensure_ascii=False)


def label(record):
    if record.get("separator"):
        return f"{record['path'].rsplit(' > ', 1)[0] or 'the menu bar'}: the separator after {record.get('after') or 'the top'}"
    return record["path"]


def show(record, field):
    value = record.get(field)
    if field == "modifiers":
        return "+".join(value) if value else "(none)"
    if field == "key":
        return value or "(none)"
    return q(value)


def differences(expected, actual):
    """Every difference between two states' records, as lines."""
    lines = []
    want, got = compared(expected), compared(actual)
    want_paths = {r["path"] for rs in want.values() for r in rs}
    got_paths = {r["path"] for rs in got.values() for r in rs}
    for menu in sorted(set(want) | set(got), key=lambda m: (m.count(" > "), m)):
        a, b = want.get(menu, []), got.get(menu, [])
        if menu and (menu not in want_paths or menu not in got_paths):
            continue  # inside a missing or extra submenu: the submenu itself is reported
        names = lambda rs: [SEPARATOR if r.get("separator") else r["title"] for r in rs]
        matcher = difflib.SequenceMatcher(a=names(a), b=names(b), autojunk=False)
        missing, extra = [], []
        for op, i1, i2, j1, j2 in matcher.get_opcodes():
            if op == "equal":
                pairs = zip(a[i1:i2], b[j1:j2])
            elif op == "replace" and i2 - i1 == j2 - j1 and not any(r.get("separator") for r in a[i1:i2] + b[j1:j2]):
                pairs = zip(a[i1:i2], b[j1:j2])
            else:
                missing += a[i1:i2]
                extra += b[j1:j2]
                continue
            for x, y in pairs:
                if not x.get("separator") and x["title"] != y["title"]:
                    lines.append(f"{x['path']}: title {q(x['title'])} → {q(y['title'])}")
                for field in FIELDS:
                    if field in x.get("volatile", []) or field in y.get("volatile", []):
                        continue
                    if not x.get("separator") and x.get(field) != y.get(field):
                        lines.append(f"{y['path'] if not y.get('separator') else label(y)}: {field} {show(x, field)} → {show(y, field)}")
                if x.get("separator") and x.get("hidden") != y.get("hidden"):
                    lines.append(f"{label(y)}: hidden {show(x, 'hidden')} → {show(y, 'hidden')}")
        for x in list(missing):
            twin = next((y for y in extra if not x.get("separator") and y.get("title") == x.get("title")), None)
            if twin:
                missing.remove(x)
                extra.remove(twin)
                def after(rs, r):
                    at = next(i for i, s in enumerate(rs) if s is r)
                    return next((q(s["title"]) for s in reversed(rs[:at]) if not s.get("separator")), "the top")
                lines.append(f"{x['path']}: moved, now after {after(b, twin)} (was after {after(a, x)})")
                for field in FIELDS:
                    if field not in x.get("volatile", []) and x.get(field) != twin.get(field):
                        lines.append(f"{x['path']}: {field} {show(x, field)} → {show(twin, field)}")
        lines += [f"missing: {label(x)}" for x in missing]
        lines += [f"extra: {label(y)}" for y in extra]
    return lines


@contextlib.contextmanager
def quiet_stderr(log):
    """The MCP server builds itself and talks on stderr: into `log`, not the report."""
    saved = os.dup(2)
    os.dup2(log.fileno(), 2)
    try:
        yield
    finally:
        os.dup2(saved, 2)
        os.close(saved)


class Session:
    def __init__(self, client, executable):
        self.client = client
        self.id = client.tool("launch", executable=str(executable), mode="live")["session"]

    def command(self, name, **arguments):
        return self.client.tool("command", session=self.id, name=name, arguments=arguments)

    def menus(self):
        return self.client.tool("native", session=self.id, action="menus", separators=True, refresh=True).get("items", [])

    def settled_menus(self, timeout=6.0):
        """The menu bar once two reads half a second apart agree: SwiftUI rebuilds its commands
        a turn after the model changes."""
        try:
            self.client.tool("wait", session=self.id, idle=True, timeout=3)
        except MCPError:
            pass
        last, deadline = None, time.monotonic() + timeout
        while True:
            items = normalize(self.menus())
            if items == last or time.monotonic() > deadline:
                return items
            last = items
            time.sleep(0.5)

    def close(self):
        with contextlib.suppress(Exception):
            self.client.call("session_close", session=self.id)


def set_up(session, state):
    """Puts the session in `state`, from the one before it."""
    if state == "empty":
        return
    if state == "workflow":
        session.command("tabs.new")
        graph = session.command("graph.inspect", graph="Workflow")
        nodes = [n["id"] for n in graph.get("nodes", [])]
        if len(nodes) < 2:
            raise RuntimeError(f"tabs.new made a graph of {len(nodes)} node(s)")
        first = next(n for n in graph["nodes"] if n["id"] == nodes[0])
        x, y = (first.get("position") or [0, 0])[:2] if isinstance(first.get("position"), list) else (0, 0)
        session.command("graph.move", graph="Workflow", nodes={nodes[0]: [x + 48, y + 24]})
        session.command("graph.select", graph="Workflow", nodes=nodes[:2])
        return
    if state == "chat":
        session.command("chat.new", kind="chat")
        return
    raise ValueError(state)


def dump(executable, states):
    log = tempfile.NamedTemporaryFile("w", prefix="menubar-mcp-", suffix=".log", delete=False)
    server = json.loads((ROOT / "Tools/coverage.json").read_text()).get("server")
    result = {}
    with quiet_stderr(log):
        client = MCPClient.from_project(ROOT, server)
    try:
        with client:
            session = Session(client, executable)
            try:
                for state in STATES:
                    set_up(session, state)
                    if state in states:
                        result[state] = session.settled_menus()
            finally:
                session.close()
    except (MCPError, RuntimeError) as error:
        print(f"menubar: {error} (server log: {log.name})", file=sys.stderr)
        sys.exit(2)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="compare the running app with the fixture")
    mode.add_argument("--record", action="store_true", help="rewrite the fixture from the running app")
    parser.add_argument("--state", action="append", choices=STATES, help="only this state (repeatable)")
    parser.add_argument("--executable", type=Path, default=ROOT / EXECUTABLE)
    parser.add_argument("--fixture", type=Path, default=FIXTURE)
    parser.add_argument("--json", action="store_true", help="print a machine-readable report")
    args = parser.parse_args()
    if not args.executable.exists():
        print(f"menubar: {args.executable} is missing (scripts/build-app.sh Debug first)", file=sys.stderr)
        sys.exit(2)
    states = args.state or STATES
    started = time.perf_counter()
    live = dump(args.executable, states)

    if args.record:
        fixture = json.loads(args.fixture.read_text()) if args.fixture.exists() else {}
        fixture["//"] = ("AIStudio's menu bar per state, read through MCP's native menus (separators and refresh). "
                         "Rewritten by python3 Tools/menubar.py --record; checked by --check. Items with "
                         "`system` are the OS's own and never compared.")
        fixture.setdefault("states", {})
        for state in states:
            fixture["states"][state] = live[state]
        args.fixture.parent.mkdir(parents=True, exist_ok=True)
        args.fixture.write_text(json.dumps(fixture, indent=1, ensure_ascii=False) + "\n")
        say(f"menubar: recorded {', '.join(f'{s} ({len(live[s])} items)' for s in states)} into "
            f"{args.fixture.relative_to(ROOT) if args.fixture.is_relative_to(ROOT) else args.fixture} "
            f"in {time.perf_counter() - started:.1f} s")
        return

    if not args.fixture.exists():
        print(f"menubar: no fixture at {args.fixture} (--record makes one)", file=sys.stderr)
        sys.exit(2)
    fixture = json.loads(args.fixture.read_text()).get("states", {})
    report, total = {}, 0
    for state in states:
        if state not in fixture:
            report[state] = [f"the fixture has no state {state} (--record --state {state})"]
        else:
            report[state] = differences(fixture[state], live[state])
        total += len(report[state])
    elapsed = time.perf_counter() - started
    if args.json:
        print(json.dumps({"states": report, "differences": total, "seconds": round(elapsed, 1)}, indent=2,
                         ensure_ascii=False))
    else:
        for state in states:
            items = [r for r in live[state] if not r.get("system")]
            say(f"\n{state}: {len(items)} items compared, {len(report[state])} difference(s)")
            for line in report[state]:
                say(f"  ✗ {line}")
        say(f"\nmenubar: {total} difference(s) in {elapsed:.1f} s")
    sys.exit(1 if total else 0)


if __name__ == "__main__":
    main()
