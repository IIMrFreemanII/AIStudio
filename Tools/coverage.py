#!/usr/bin/env python3
"""Automation coverage: fails when something a user can do has no automation, or a command is
undocumented or never exercised. Works for any app whose MCP server speaks the automation-first
contract. Copy it to the project's Tools/ next to mcp_client.py, and describe the project in
Tools/coverage.json:

    {
      "docs": ["docs/Automation.md", ".claude/skills/app-control/SKILL.md"],
      "docsRequire": "any",                       // a command must appear in "any" or "all" docs
      "exercised": ["Sources/SmokeChecks/**/*.swift", "Tests/**/*.swift", "Tests/SmokeScenarios/**/*.json"],
      "require": ["*.inspect", "state.save", "state.restore"],
      "server": "metalgraphics",                  // optional: a server in .mcp.json, or an entry in its
                                                  // shape ({"command": …}) when the project has none
      "ignoreMenus": {"{app} > *": "the app menu", "Window > *": "system window menu"},
      "apps": {
        "Notes": {
          "executable": ".build/debug/Notes",
          "launch": {"width": 1200, "height": 800},   // "mode": "live" for an app with no headless mode
          "menus": {"File > New Note": "notes.add"},   // menu path → the command it runs
          "ignoreMenus": {"Help > *": "links to the website"},
          "ignoreCommands": {"debug.crash": "debug only"},
          "unexercised": {"chat.send": "costs a real model turn"},  // no check needed
          "require": [],                                // added to the global list
          "help": ["--help", "--json"]                  // console: a run listing subcommands
        }
      }
    }

Patterns are shell-style (fnmatch); "{app}" stands for the app's name. Every ignore carries
its reason. For each app it launches a session (headless, unless the app's "launch" names
another mode) and checks:

  require      every pattern matches a registered command
  menus        every visible menu item maps to a registered command or is ignored
  help         console apps: every subcommand from `help` (JSON {"commands": [{"name"}]}) is
               a registered command, mapped through "menus" by its name, or ignored
  docs         every command appears in the docs
  exercised    every command appears in the smoke check or the tests
  idle         left alone for 0.5 s the app goes idle
  audit        unlabelled, clipped and overlapping controls: warnings, gaps with --strict

    python3 Tools/coverage.py [--app NAME] [--strict] [--json] [--config PATH] [--root DIR]

Exits 1 when it finds gaps, 2 when it can't run.
"""
import argparse
import fnmatch
import glob
import json
import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from mcp_client import MCPClient, MCPError  # noqa: E402

PROBLEMS = {"unlabeled", "clipped", "overlap"}


def matches(text, patterns, app):
    return next((reason for pattern, reason in patterns.items()
                 if fnmatch.fnmatchcase(text, pattern.replace("{app}", app))), None)


def mentioned(name, text):
    """`name` appears as a whole command name (scene.add, not scene.addLight)."""
    return re.search(r"(?<![\w.])" + re.escape(name) + r"(?![\w])", text) is not None


def spelled_out(text):
    """The Swift smoke DSL's `Run.scene.add(…)` written as the name it calls, `"scene.add"(…)`."""
    return re.sub(r"\bRun((?:\.\w+)+)\s*\(", lambda m: '"' + m.group(1)[1:] + '"(', text)


def read_files(root, patterns):
    texts = {}
    for pattern in patterns:
        for path in sorted(glob.glob(str(root / pattern), recursive=True)):
            if Path(path).is_file():
                texts[str(Path(path).relative_to(root))] = Path(path).read_text(errors="replace")
    return texts


def check_app(client, root, config, app, spec, strict):
    gaps, warnings, facts = [], [], {}
    executable = root / spec.get("executable", f".build/debug/{app}")
    if not executable.exists():
        return [f"launch: {executable} is missing (build it first)"], warnings, facts
    try:
        launch = {"mode": "headless", **spec.get("launch", {})}
        session = client.tool("launch", executable=str(executable), **launch)["session"]
    except MCPError as error:
        return [f"launch: {error}"], warnings, facts
    try:
        listed = client.tool("command", session=session).get("commands", [])
        commands = sorted({c if isinstance(c, str) else c["name"] for c in listed})
        ignored_commands = spec.get("ignoreCommands", {})
        facts["commands"] = len(commands)

        for pattern in [*config.get("require", []), *spec.get("require", [])]:
            if not any(fnmatch.fnmatchcase(c, pattern) for c in commands):
                gaps.append(f"require: no registered command matches {pattern}")

        menu_map = spec.get("menus", {})
        ignore_menus = {**config.get("ignoreMenus", {}), **spec.get("ignoreMenus", {})}
        try:
            items = client.tool("native", session=session, action="menus").get("items", [])
        except MCPError as error:
            items = []
            if error.code not in ("unsupported_action", "unsupported_operation"):
                warnings.append(f"menus: {error}")
        seen = set()
        for item in items:
            if item.get("submenu") or item.get("hidden") or not item.get("title"):
                continue
            path = " > ".join(item["path"])
            if path in seen:
                continue
            seen.add(path)
            if path in menu_map:
                if menu_map[path] not in commands:
                    gaps.append(f"menus: {path} maps to {menu_map[path]}, which isn't registered")
            elif matches(path, ignore_menus, app) is None:
                gaps.append(f"menus: {path} has no command (map it in coverage.json, or ignore it with a reason)")
        facts["menuItems"] = len(seen)

        if spec.get("help"):
            try:
                run = client.tool("run", session=session, args=spec["help"])
                listing = run.get("json") or json.loads(run.get("stdout") or "{}")
                for sub in listing.get("commands", []):
                    name = sub if isinstance(sub, str) else sub.get("name")
                    if name not in commands and name not in menu_map and matches(name, ignore_menus, app) is None:
                        gaps.append(f"help: subcommand {name} has no command")
            except (MCPError, ValueError) as error:
                gaps.append(f"help: {spec['help']} gave no JSON listing: {error}")

        docs = read_files(root, config.get("docs", []))
        for pattern in config.get("docs", []):
            if not glob.glob(str(root / pattern), recursive=True):
                gaps.append(f"docs: {pattern} doesn't exist")
        exercised = spelled_out("\n".join(read_files(root, config.get("exercised", [])).values()))
        need_all = config.get("docsRequire", "any") == "all"
        for name in commands:
            if name in ignored_commands:
                continue
            found = [path for path, text in docs.items() if mentioned(name, text)]
            missing = [path for path in docs if path not in found]
            if not docs:
                pass
            elif need_all and missing:
                gaps.append(f"docs: {name} is missing from {', '.join(missing)}")
            elif not found:
                gaps.append(f"docs: {name} is in none of {', '.join(docs)}")
            if name not in spec.get("unexercised", {}) and not mentioned(name, exercised):
                gaps.append(f"exercised: {name} is called by no smoke check or test")

        try:
            perf = client.tool("perf", session=session, duration=0.5)
            if not perf.get("idle", True):
                gaps.append(f"idle: still busy after 0.5 s alone: {str(perf.get('windows', perf))[:200]}")
        except MCPError as error:
            warnings.append(f"perf: {error}")

        try:
            issues = client.tool("audit", session=session, limit=200).get("issues", [])
            for issue in issues:
                if issue["kind"] in PROBLEMS:
                    line = f"audit: {issue['kind']}: {issue.get('label') or issue.get('type')}: {issue.get('detail', '')}"
                    (gaps if strict else warnings).append(line)
        except MCPError as error:
            if error.code not in ("unsupported_action", "unsupported_operation"):
                warnings.append(f"audit: {error}")
    finally:
        try:
            client.call("session_close", session=session)
        except Exception:
            pass
    return gaps, warnings, facts


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=None, help="project root (default: the config's parent's parent)")
    parser.add_argument("--config", type=Path, default=None, help="default: Tools/coverage.json under the root")
    parser.add_argument("--app", action="append", help="check only this app (repeatable)")
    parser.add_argument("--strict", action="store_true", help="layout problems are gaps, not warnings")
    parser.add_argument("--json", action="store_true", help="print a machine-readable report")
    args = parser.parse_args()
    root = (args.root or Path(__file__).resolve().parents[1]).resolve()
    config_path = args.config or root / "Tools/coverage.json"
    if not config_path.exists():
        print(f"coverage: no config at {config_path}", file=sys.stderr)
        sys.exit(2)
    config = json.loads(config_path.read_text())
    apps = config.get("apps", {})
    selected = args.app or list(apps)
    unknown = [a for a in selected if a not in apps]
    if unknown:
        print(f"coverage: unknown app(s) {', '.join(unknown)}; the config has {', '.join(apps)}", file=sys.stderr)
        sys.exit(2)

    report, total_gaps, total_commands = {}, 0, 0
    started = time.perf_counter()
    with MCPClient.from_project(root, config.get("server")) as client:
        for app in selected:
            gaps, warnings, facts = check_app(client, root, config, app, apps[app], args.strict)
            report[app] = {"gaps": gaps, "warnings": warnings, **facts}
            total_gaps += len(gaps)
            total_commands += facts.get("commands", 0)
            if not args.json:
                print(f"\n{app}: {facts.get('commands', 0)} commands, {facts.get('menuItems', 0)} menu items, "
                      f"{len(gaps)} gap(s)")
                for gap in gaps:
                    print(f"  ✗ {gap}")
                for warning in warnings[:12]:
                    print(f"  ! {warning}")
                if len(warnings) > 12:
                    print(f"  ! … {len(warnings) - 12} more warning(s)")
    elapsed = time.perf_counter() - started
    if args.json:
        print(json.dumps({"apps": report, "gaps": total_gaps, "commands": total_commands,
                          "seconds": round(elapsed, 1)}, indent=2))
    else:
        print(f"\ncoverage: {total_commands} commands, {total_gaps} gap(s) in {elapsed:.1f} s")
    sys.exit(1 if total_gaps else 0)


if __name__ == "__main__":
    main()
