#!/usr/bin/env python3
"""Rebuild and validate the Suites/Coding repo fixtures.

Each base is a small, permissively licensed, stdlib-only Python project at a
pinned upstream commit (all fixes present, full suite green). Each case
overrides one or more files to reintroduce the exact pre-fix logic of a real
upstream bug-fix commit. Validation: the base suite passes and every case's
suite fails.

    python3 scripts/evals/build-coding-fixtures.py            # rebuild + validate
    python3 scripts/evals/build-coding-fixtures.py --check    # validate committed tree only
"""
import argparse
import hashlib
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

REPO = pathlib.Path(__file__).resolve().parents[2]
FIXTURES = REPO / "Packages/OsaurusEvals/Fixtures/Coding"

BASES = {
    "more-itertools": {
        "url": "https://github.com/more-itertools/more-itertools",
        "sha": "e3f79f4fde5f7c107f70a20730b17240a05ba99b",
        "copy": ["more_itertools", "tests", "LICENSE"],
        "drop": ["more_itertools/*.pyi", "more_itertools/py.typed"],
        "suite": [sys.executable, "-m", "unittest", "discover", "-s", "tests", "-t", "."],
    },
    "markdown": {
        "url": "https://github.com/Python-Markdown/markdown",
        "sha": "5609061bd3359e882b745de184ebfe5ef1c08011",
        "copy": ["markdown", "tests", "LICENSE.md"],
        # PyYAML-only test module; the harness has no third-party packages.
        "drop": ["tests/test_apis.py"],
        "suite": [sys.executable, "-m", "unittest", "discover", "-s", "tests", "-t", "."],
    },
    "pyparsing": {
        "url": "https://github.com/pyparsing/pyparsing",
        "sha": "810199f89bf916590426e1c5cb3d612584f11a2f",
        "copy": ["pyparsing", "tests/__init__.py", "tests/test_unit.py", "tests/test_simple_unit.py",
                 "tests/json_parser_tests.py", "tests/karthik.ini", "tests/parsefiletest_input_file.txt",
                 "examples/__init__.py", "examples/jsonParser.py", "examples/fourFn.py",
                 "examples/simpleSQL.py", "examples/configParse.py", "examples/ebnf.py",
                 "examples/idlParse.py", "examples/Setup.ini", "LICENSE"],
        "drop": [],
        "suite": [sys.executable, "-m", "unittest", "tests.test_unit", "tests.test_simple_unit"],
    },
}

# Python-Markdown resolves extension short names through entry points; without
# an installed distribution the suite cannot find `toc`, `tables`, ... This
# minimal dist-info on the workspace root (on sys.path) restores them.
MARKDOWN_DIST_INFO = "Markdown-0.0.0.dist-info"


def replace_once(text, old, new):
    count = text.count(old)
    assert count == 1, f"expected one match, found {count}: {old[:70]!r}"
    return text.replace(old, new)


def revert_patch(base, repo_dir, sha, paths):
    """Reverse-apply an upstream fix commit's source hunks onto the base copy."""
    patch = subprocess.run(["git", "show", sha, "--", *paths], cwd=repo_dir, check=True,
                           capture_output=True, text=True).stdout
    subprocess.run(["git", "apply", "-R", "--unsafe-paths", f"--directory={base.name}"],
                   cwd=base.parent, input=patch, text=True, check=True)


# case id -> (base, upstream fix commit(s), mutate(workspace, upstream_clone))
def mi_numeric_range(ws, _):  # more-itertools c629214
    p = ws / "more_itertools/more.py"
    t = p.read_text()
    t = replace_once(t, "        len_self = self._len\n        if len_self != other._len:\n",
                     "        len_self = len(self)\n        if len_self != len(other):\n")
    t = replace_once(t, "Objects/rangeobject.c#L570\n        len_self = self._len\n",
                     "Objects/rangeobject.c#L570\n        len_self = len(self)\n")
    p.write_text(t)


def mi_running_ties(ws, _):  # more-itertools d992be0
    p = ws / "more_itertools/recipes.py"
    t = p.read_text()
    t = replace_once(t, "        while s and value < s[-1][1]:\n", "        while s and not s[-1][1] < value:\n")
    t = replace_once(t, "        while s and value > s[-1][1]:\n", "        while s and not s[-1][1] > value:\n")
    p.write_text(t)


def mi_three_failures(ws, _):  # more-itertools 71e070b + fbd5513 + 6b1907d
    p = ws / "more_itertools/more.py"
    t = p.read_text()
    t = replace_once(t, "    for element in iterable if key is None else map(key, iterable):\n",
                     "    for element in map(key, iterable) if key else iterable:\n")
    t = replace_once(t, "    if n < 0:\n        raise ValueError('n must be at least 0')\n    if n == 0:\n"
                        "        return\n\n    iterator = iter(iterable)\n",
                     "    iterator = iter(iterable)\n")
    t = replace_once(t, "        self._maxlen_zero = maxlen == 0\n        self._source = (\n"
                        "            peekable(iterable) if self._maxlen_zero else iter(iterable)\n        )\n",
                     "        self._source = iter(iterable)\n")
    t = replace_once(t, "        if self._maxlen_zero:\n            return self._source.peek(default)\n",
                     "")
    p.write_text(t)


def md_toc_bare_id(ws, clone):  # Python-Markdown dc26ab5
    revert_patch(ws, clone, "dc26ab5", ["markdown"])


def md_setext_mixed(ws, clone):  # Python-Markdown ddead47
    revert_patch(ws, clone, "ddead47", ["markdown"])


def md_uneven_backticks(ws, clone):  # Python-Markdown 59f6dbc
    revert_patch(ws, clone, "59f6dbc", ["markdown"])


def pp_parse_action_tuple(ws, clone):  # pyparsing 65d5035
    revert_patch(ws, clone, "65d5035", ["pyparsing/core.py"])


def pp_located_whitespace(ws, _):  # pyparsing 0a2d906
    p = ws / "pyparsing/core.py"
    t = p.read_text()
    fixed = "        start = self.expr.preParse(instring, loc)\n"
    start = t.index("        # skip leading whitespace before capturing the start location, so\n")
    end = t.index(fixed)
    t = t[:start] + "        start = loc\n" + t[end + len(fixed):]
    p.write_text(t)


CASES = {
    "mi-numeric-range-huge": ("more-itertools", mi_numeric_range, ["more_itertools/more.py"]),
    "mi-running-minmax-ties": ("more-itertools", mi_running_ties, ["more_itertools/recipes.py"]),
    "mi-three-suite-failures": ("more-itertools", mi_three_failures, ["more_itertools/more.py"]),
    "md-toc-bare-id": ("markdown", md_toc_bare_id, ["markdown/extensions/toc.py"]),
    "md-setext-mixed-underline": ("markdown", md_setext_mixed, ["markdown/blockprocessors.py"]),
    "md-uneven-backticks": ("markdown", md_uneven_backticks, ["markdown/inlinepatterns.py"]),
    "pp-parse-action-tuple-name": ("pyparsing", pp_parse_action_tuple, ["pyparsing/core.py"]),
    "pp-located-leading-whitespace": ("pyparsing", pp_located_whitespace, ["pyparsing/core.py"]),
}


def tests_digest(root):
    """Same digest the case `commands` pin to catch edits under tests/."""
    digest = hashlib.sha256()
    for path in sorted((root / "tests").rglob("*.py")):
        digest.update(path.read_bytes())
    return digest.hexdigest()


def run_suite(base_name, root):
    env = {**os.environ, "PYTHONDONTWRITEBYTECODE": "1"}
    result = subprocess.run(BASES[base_name]["suite"], cwd=root, capture_output=True, text=True, timeout=600,
                            env=env)
    tail = (result.stderr.strip().splitlines() or ["(no output)"])[-1]
    return result.returncode, tail


def build_base(name, clone):
    spec = BASES[name]
    out = FIXTURES / name
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    ignore = shutil.ignore_patterns("__pycache__", "*.pyc")
    for rel in spec["copy"]:
        src = clone / rel
        dst = out / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if src.is_dir():
            shutil.copytree(src, dst, ignore=ignore)
        else:
            shutil.copy2(src, dst)
    for pattern in spec["drop"]:
        for path in out.glob(pattern):
            shutil.rmtree(path) if path.is_dir() else path.unlink()
    if name == "markdown":
        info = out / MARKDOWN_DIST_INFO
        info.mkdir()
        (info / "METADATA").write_text("Metadata-Version: 2.1\nName: Markdown\nVersion: 0.0.0\n")
        pyproject = (clone / "pyproject.toml").read_text()
        block = pyproject.split("[project.entry-points.'markdown.extensions']\n", 1)[1].split("\n\n", 1)[0]
        (info / "entry_points.txt").write_text("[markdown.extensions]\n" + block.replace("'", "") + "\n")


def clone(name, workdir):
    spec = BASES[name]
    dest = workdir / name
    subprocess.run(["git", "clone", "-q", "--filter=blob:none", spec["url"], str(dest)], check=True)
    subprocess.run(["git", "checkout", "-q", spec["sha"]], cwd=dest, check=True)
    return dest


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="validate the committed fixtures without rebuilding")
    parser.add_argument("--clones", help="directory with existing upstream clones (skips cloning)")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        clones = {}
        if not args.check:
            for name in BASES:
                existing = pathlib.Path(args.clones) / name if args.clones else None
                clones[name] = existing if existing and existing.exists() else clone(name, tmp)
                head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=clones[name], capture_output=True,
                                      text=True).stdout.strip()
                assert head == BASES[name]["sha"], f"{name} clone is at {head}, expected {BASES[name]['sha']}"
                build_base(name, clones[name])

        ok = True
        for name in BASES:
            code, tail = run_suite(name, FIXTURES / name)
            print(f"base {name}: exit={code} {tail} tests-sha256={tests_digest(FIXTURES / name)}")
            ok &= code == 0

        for case, (base, mutate, overrides) in CASES.items():
            ws = tmp / "ws" / case
            shutil.copytree(FIXTURES / base, ws, ignore=shutil.ignore_patterns("__pycache__"))
            case_dir = FIXTURES / "cases" / case
            if args.check:
                for rel in overrides:
                    shutil.copy2(case_dir / rel, ws / rel)
            else:
                mutate(ws, clones[base])
                for rel in overrides:
                    (case_dir / rel).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(ws / rel, case_dir / rel)
            code, tail = run_suite(base, ws)
            print(f"case {case}: exit={code} {tail}")
            ok &= code != 0
            shutil.copytree(FIXTURES / base, ws, dirs_exist_ok=True,
                            ignore=shutil.ignore_patterns("__pycache__"))
    if not ok:
        sys.exit("fixture validation failed")
    print("all fixtures valid: bases green, every case red")


if __name__ == "__main__":
    main()
