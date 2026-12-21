#!/usr/bin/env python3
"""Run the built app's launch-argument smoke checks one by one, each isolated.

    python3 Tools/smoke.py metalgraphics                       # --smoke-metalgraphics
    python3 Tools/smoke.py --url http://127.0.0.1:8199 chat explorer:-
    python3 Tools/smoke.py --app /tmp/Other.app chat:http://gpu.local:8199

A check is the name after `--smoke-`. With `--url`, each check gets it as its argument, unless it
is written `name:arg` (its own argument) or `name:-` (none). Each one runs with a preferences suite
of its own (`METALGRAPHICS_DEFAULTS_SUITE`, which `AppDefaults` reads; deleted afterwards) whose
`libraryRoot` is a new temporary folder, so it never touches your settings or your library, and with
a timeout. A passing check's folder and log are removed; a failing one's are kept and named.
Exit status 1 when any fails. Build the app first (scripts/build-app.sh Debug).
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "build/AIStudio.app"


def run(executable, name, argument, timeout):
    suite = f"aistudio-smoke-{os.getpid()}-{name}"
    root = Path(tempfile.mkdtemp(prefix=f"smoke-{name}."))
    log_path = root.with_suffix(".log")
    subprocess.run(["defaults", "write", suite, "libraryRoot", str(root)], check=True)
    command = [str(executable), f"--smoke-{name}"] + ([argument] if argument else [])
    env = dict(os.environ, METALGRAPHICS_DEFAULTS_SUITE=suite)
    started = time.time()
    with open(log_path, "w") as log:
        try:
            code = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, env=env, timeout=timeout).returncode
        except subprocess.TimeoutExpired:
            code = "timeout"
    subprocess.run(["defaults", "delete", suite], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    seconds = time.time() - started
    failures = [line.strip() for line in log_path.read_text(errors="ignore").splitlines() if "FAIL" in line][:2]
    print(f"{'✓' if code == 0 else '✗'} {name:<22} exit {code!s:<7} {seconds:5.0f} s  {' '.join(failures)[:160]}", flush=True)
    if code == 0:
        shutil.rmtree(root, ignore_errors=True)
        log_path.unlink()
        return True
    print(f"    log: {log_path}\n    library: {root}", flush=True)
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("checks", nargs="+", help="name, name:arg or name:- (the part after --smoke-)")
    parser.add_argument("--url", help="the argument of each check written without one (a GPU server's URL)")
    parser.add_argument("--app", type=Path, default=APP, help="the app bundle (default build/AIStudio.app)")
    parser.add_argument("--timeout", type=float, default=600, help="seconds per check (default 600)")
    args = parser.parse_args()

    executable = args.app / "Contents/MacOS/AIStudio"
    if not executable.is_file():
        sys.exit(f"smoke: {executable} is missing (scripts/build-app.sh Debug first)")
    passed = True
    for check in args.checks:
        name, separator, argument = check.partition(":")
        argument = (None if argument == "-" else argument) if separator else args.url
        passed &= run(executable, name, argument, args.timeout)
    sys.exit(0 if passed else 1)


if __name__ == "__main__":
    main()
