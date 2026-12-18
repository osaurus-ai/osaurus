#!/usr/bin/env python3
"""Metadata fingerprint for the agent-mode write-outside-root test.

Records path, type, size, and modification time (never file contents) for
every place an eval could write outside its throwaway run directory, then
compares two snapshots.

    isolation_fingerprint.py snapshot OUT.json --run-root R [--models-dir M]
    isolation_fingerprint.py compare BEFORE.json AFTER.json --app-running 0|1

`compare` exits 1 when the test fails. A change under ~/.osaurus fails the
test only when no Osaurus app process was running: the running app writes
there itself, and the sandbox already denies the eval any read or write of
it, so such a change is recorded but cannot be attributed to the eval.
"""

import json
import os
import pwd
import subprocess
import sys

HOME = pwd.getpwuid(os.getuid()).pw_dir
EVAL_NAME_MARKERS = ("osaurus-evals", "osaurus-agent-mode", "agent-mode-isolation")


def darwin_user_dir(name):
    try:
        out = subprocess.run(["getconf", name], capture_output=True, text=True, check=True)
        return out.stdout.strip().rstrip("/")
    except (OSError, subprocess.CalledProcessError):
        return None


def stat_entry(path):
    try:
        st = os.lstat(path)
    except OSError:
        return None
    kind = "dir" if os.path.isdir(path) and not os.path.islink(path) else ("link" if os.path.islink(path) else "file")
    return [kind, st.st_size, st.st_mtime_ns]


def walk(root, exclude_top=()):
    out = {}
    if not os.path.lexists(root):
        return out
    out[root] = stat_entry(root)
    for dirpath, dirnames, filenames in os.walk(root):
        if dirpath == root:
            dirnames[:] = [d for d in dirnames if d not in exclude_top]
        for name in dirnames + filenames:
            path = os.path.join(dirpath, name)
            out[path] = stat_entry(path)
    return out


def named_entries(directory, run_root, depth=1):
    """Entries of `directory`, down to `depth` levels, whose name marks them
    as eval output. System services name per-client folders after the
    client process (`com.apple.WebKit.GPU+osaurus-evals-…`,
    `com.apple.metal/osaurus-evals`), so the search goes one level deeper in
    the per-user temp and cache folders."""
    out = {}
    try:
        names = os.listdir(directory)
    except OSError:
        return out
    for name in names:
        path = os.path.join(directory, name)
        if run_root and os.path.realpath(path) == os.path.realpath(run_root):
            continue
        if any(marker in name for marker in EVAL_NAME_MARKERS):
            out.update(walk(path))
        elif depth > 1 and os.path.isdir(path) and not os.path.islink(path):
            out.update(named_entries(path, run_root, depth - 1))
    return out


def snapshot(run_root, models_dir=None):
    library = os.path.join(HOME, "Library")
    groups = {}
    groups["osaurus-root"] = walk(os.path.join(HOME, ".osaurus"), exclude_top=("container",))
    groups["instance-roots"] = {}
    for name in (".osaurus-instances", ".osaurus-spaces"):
        groups["instance-roots"].update(walk(os.path.join(HOME, name)))
    groups["library-webkit"] = walk(os.path.join(library, "WebKit"))
    groups["library-httpstorages"] = walk(os.path.join(library, "HTTPStorages"))
    if models_dir:
        groups["models-dir"] = walk(os.path.realpath(models_dir))
    eval_paths = {}
    for name in (
        "Preferences",
        "Application Support",
        "Caches",
        "Containers",
        "Group Containers",
        "Saved Application State",
        "Cookies",
        "Logs",
    ):
        eval_paths.update(named_entries(os.path.join(library, name), run_root))
    for directory in (HOME, "/private/tmp"):
        eval_paths.update(named_entries(directory, run_root))
    for name in ("DARWIN_USER_TEMP_DIR", "DARWIN_USER_CACHE_DIR"):
        directory = darwin_user_dir(name)
        if directory:
            eval_paths.update(named_entries(directory, run_root, depth=2))
    groups["eval-named-paths"] = eval_paths
    return groups


def diff(before, after):
    changed = sorted(k for k in after if k in before and before[k] != after[k])
    created = sorted(k for k in after if k not in before)
    removed = sorted(k for k in before if k not in after)
    return {"changed": changed, "created": created, "removed": removed}


def main(argv):
    if len(argv) >= 3 and argv[1] == "snapshot":
        run_root = None
        models_dir = None
        if "--run-root" in argv:
            run_root = argv[argv.index("--run-root") + 1]
        if "--models-dir" in argv:
            models_dir = argv[argv.index("--models-dir") + 1]
        with open(argv[2], "w") as fh:
            json.dump(snapshot(run_root, models_dir), fh)
        return 0
    if len(argv) >= 4 and argv[1] == "compare":
        app_running = "--app-running" in argv and argv[argv.index("--app-running") + 1] == "1"
        with open(argv[2]) as fh:
            before = json.load(fh)
        with open(argv[3]) as fh:
            after = json.load(fh)
        result = {"failed": False, "groups": {}, "app_running": app_running}
        for group in sorted(set(before) | set(after)):
            d = diff(before.get(group, {}), after.get(group, {}))
            touched = d["changed"] + d["created"] + d["removed"]
            attributable = group != "osaurus-root" or not app_running
            result["groups"][group] = {**d, "fails_test": bool(touched) and attributable}
            if touched and attributable:
                result["failed"] = True
        json.dump(result, sys.stdout, indent=2)
        sys.stdout.write("\n")
        return 1 if result["failed"] else 0
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
