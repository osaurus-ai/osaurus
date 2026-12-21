#!/usr/bin/env python3
"""Metadata fingerprint for the agent-mode write-outside-root test.

Records path, type, size, and modification time (never file contents) for
every place an eval could write outside its throwaway run directory, then
compares two snapshots.

    isolation_fingerprint.py snapshot OUT.json --run-root R [--models-dir M]
    isolation_fingerprint.py compare BEFORE.json AFTER.json --app-running 0|1
    isolation_fingerprint.py leftovers

    isolation_fingerprint.py selftest

`compare` exits 1 when the test fails. A change under ~/.osaurus fails the
test only when no Osaurus app process was running: the running app writes
there itself, and the sandbox already denies the eval any read or write of
it, so such a change is recorded but cannot be attributed to the eval.

~/Library/WebKit and ~/Library/HTTPStorages are shared with every other
app and system agent (the hourly Contacts sync rewrites its own cache
there). In those groups any created or removed entry fails the test, and so
does any change to an entry whose path contains an eval name anywhere
(`com.apple.WebKit.GPU+osaurus-evals-…`); a change to another app's
existing entry is recorded under `recorded_other_apps` without failing.

`leftovers` lists every eval-named entry already present where `snapshot`
looks, and exits 1 if there is any. Other processes (system cache cleanup,
other sessions) change such entries on their own, so the wrapper refuses to
start while one exists instead of failing the run later. Entries the system
flags no-unlink (WebKit helper folders under System Integrity Protection)
cannot be removed by the user; they are listed on stderr and skipped, and
`snapshot` still watches them.
"""

import json
import os
import pwd
import stat
import subprocess
import sys

HOME = pwd.getpwuid(os.getuid()).pw_dir
EVAL_NAME_MARKERS = ("osaurus-evals", "osaurus-agent-mode", "agent-mode-isolation")
SHARED_GROUPS = ("library-webkit", "library-httpstorages")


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


def named_roots(directory, run_root, depth=1):
    """Paths in `directory`, down to `depth` levels, whose name marks them
    as eval output. System services name per-client folders after the
    client process (`com.apple.WebKit.GPU+osaurus-evals-…`,
    `com.apple.metal/osaurus-evals`), so the search goes one level deeper in
    the per-user temp and cache folders."""
    out = []
    try:
        names = os.listdir(directory)
    except OSError:
        return out
    for name in sorted(names):
        path = os.path.join(directory, name)
        if run_root and os.path.realpath(path) == os.path.realpath(run_root):
            continue
        if any(marker in name for marker in EVAL_NAME_MARKERS):
            out.append(path)
        elif depth > 1 and os.path.isdir(path) and not os.path.islink(path):
            out.extend(named_roots(path, run_root, depth - 1))
    return out


def named_entries(directory, run_root, depth=1):
    out = {}
    for path in named_roots(directory, run_root, depth):
        out.update(walk(path))
    return out


def named_search(library):
    """(directory, depth) pairs searched for eval-named entries."""
    pairs = [(os.path.join(library, name), 1) for name in (
        "Preferences",
        "Application Support",
        "Caches",
        "Containers",
        "Group Containers",
        "Saved Application State",
        "Cookies",
        "Logs",
    )]
    pairs += [(HOME, 1), ("/private/tmp", 1)]
    for name in ("DARWIN_USER_TEMP_DIR", "DARWIN_USER_CACHE_DIR"):
        directory = darwin_user_dir(name)
        if directory:
            pairs.append((directory, 2))
    return pairs


def system_protected(path):
    try:
        return bool(os.lstat(path).st_flags & stat.SF_NOUNLINK)
    except (OSError, AttributeError):
        return False


def leftovers():
    """(removable, system-protected) eval-named entries."""
    library = os.path.join(HOME, "Library")
    pairs = named_search(library) + [(os.path.join(library, "WebKit"), 1), (os.path.join(library, "HTTPStorages"), 1)]
    found = []
    for directory, depth in pairs:
        found.extend(named_roots(directory, None, depth))
    protected = [p for p in found if system_protected(p)]
    return [p for p in found if p not in protected], protected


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
    for directory, depth in named_search(library):
        eval_paths.update(named_entries(directory, run_root, depth))
    groups["eval-named-paths"] = eval_paths
    return groups


def diff(before, after):
    changed = sorted(k for k in after if k in before and before[k] != after[k])
    created = sorted(k for k in after if k not in before)
    removed = sorted(k for k in before if k not in after)
    return {"changed": changed, "created": created, "removed": removed}


def compare(before, after, app_running):
    result = {"failed": False, "groups": {}, "app_running": app_running}
    for group in sorted(set(before) | set(after)):
        d = diff(before.get(group, {}), after.get(group, {}))
        if group in SHARED_GROUPS:
            eval_changes = [p for p in d["changed"] if any(m in p for m in EVAL_NAME_MARKERS)]
            d["recorded_other_apps"] = [p for p in d["changed"] if p not in eval_changes]
            failing = eval_changes + d["created"] + d["removed"]
        else:
            failing = d["changed"] + d["created"] + d["removed"]
        attributable = group != "osaurus-root" or not app_running
        fails = bool(failing) and attributable
        result["groups"][group] = {**d, "fails_test": fails}
        result["failed"] = result["failed"] or fails
    return result


def selftest():
    """The compare policy on synthetic snapshots; exits 0 when every row holds."""
    other = "/u/Library/HTTPStorages/com.apple.AddressBookSourceSync/httpstorages.sqlite-wal"
    named = "/u/Library/HTTPStorages/com.apple.WebKit.Networking+osaurus-evals-abc/data"
    rows = [
        ("other app's existing entry changed", "library-httpstorages", {other: [1]}, {other: [2]}, False),
        ("eval-named entry changed", "library-httpstorages", {named: [1]}, {named: [2]}, True),
        ("other app's entry created", "library-webkit", {}, {other: [1]}, True),
        ("other app's entry removed", "library-webkit", {other: [1]}, {}, True),
        ("eval-named entry created", "library-webkit", {}, {named: [1]}, True),
        ("models folder changed", "models-dir", {other: [1]}, {other: [2]}, True),
        ("named temp entry changed", "eval-named-paths", {other: [1]}, {other: [2]}, True),
    ]
    failures = []
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        os.makedirs(os.path.join(tmp, "com.apple.metal", "osaurus-evals"))
        open(os.path.join(tmp, "osaurus-evals-prep.log"), "w").close()
        os.makedirs(os.path.join(tmp, "unrelated", "deeper", "osaurus-evals"))
        got = named_roots(tmp, None, depth=2)
        want = [os.path.join(tmp, "com.apple.metal", "osaurus-evals"), os.path.join(tmp, "osaurus-evals-prep.log")]
        ok = got == want
        print(f"{'ok  ' if ok else 'FAIL'} named roots to depth 2: {len(got)} found, expected {len(want)}")
        if not ok:
            failures.append("named roots")
    for label, group, b, a, want in rows:
        got = compare({group: b}, {group: a}, app_running=False)["failed"]
        print(f"{'ok  ' if got == want else 'FAIL'} {label}: failed={got}, expected {want}")
        if got != want:
            failures.append(label)
    return 1 if failures else 0


def main(argv):
    if len(argv) >= 2 and argv[1] == "selftest":
        return selftest()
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
    if len(argv) >= 2 and argv[1] == "leftovers":
        found, protected = leftovers()
        for path in protected:
            sys.stderr.write(f"system-protected, skipped: {path}\n")
        for path in found:
            print(path)
        return 1 if found else 0
    if len(argv) >= 4 and argv[1] == "compare":
        app_running = "--app-running" in argv and argv[argv.index("--app-running") + 1] == "1"
        with open(argv[2]) as fh:
            before = json.load(fh)
        with open(argv[3]) as fh:
            after = json.load(fh)
        result = compare(before, after, app_running)
        json.dump(result, sys.stdout, indent=2)
        sys.stdout.write("\n")
        return 1 if result["failed"] else 0
    sys.stderr.write(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
