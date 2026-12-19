#!/usr/bin/env python3
"""Ensure literals handed to parameters that get localized are in the catalog.

`check-swift-catalog-keys.py` recognises literal markers (`L("`,
`Text(localized: "`, ...). It therefore cannot see a literal that is localized
one call frame later:

    struct SettingsToggle: View {
        let title: String
        var body: some View { Text(LocalizedStringKey(title), bundle: .module) }
    }
    SettingsToggle(title: "Group Thinking & Tool Activity")   // <- a catalog key

    private func policyRow(label: String, value: String, detail: String) -> some View {
        Text(LocalizedStringKey(label), bundle: .module)
        Text(LocalizedStringKey(detail), bundle: .module)
    }
    policyRow(label: "Usable conversation budget", ...)       // <- a catalog key

Both forms look up the literal at runtime, both are invisible to the marker
scan, and Xcode's automatic extraction misses them for the same reason, so the
string silently falls back to English in every locale. #2213 fixed 22 of these
and #2224 another 16; this check keeps the next one from shipping.

Two passes:

  1. collect declarations that localize one of their own parameters -- a
     non-generic `struct X: View` whose stored property reaches `LocalizedStringKey(...)`,
     or a `func f(...)` that does the same with an argument;
  2. walk every call site of those declarations and look each literal argument
     up in the catalog.

This is a source heuristic. It follows direct String arguments, not arbitrary
expressions, overload resolution or additional forwarding layers.
"""

from __future__ import annotations

import argparse
import bisect
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from xcstrings_util import load_catalog  # noqa: E402


TYPE_DECL = re.compile(
    r"^(?:public |internal |private |fileprivate )?struct\s+(\w+)\s*:\s*[^{]*\bView\b[^{]*\{",
    re.MULTILINE,
)
FUNC_DECL = re.compile(
    r"(?:public |internal |private |fileprivate |static |final )*func\s+(\w+)\s*\(([^)]*)\)"
)
# `let title: String` / `var badge: String?` inside a type body
STORED_PROP = re.compile(r"^\s*(?:let|var)\s+(\w+)\s*:\s*String\b", re.MULTILINE)
LOCALIZED_USE = re.compile(r"\bLocalizedStringKey\(\s*(?:self\.)?(\w+)\s*\)")
PRIVATE = re.compile(r"\b(?:private|fileprivate)\b")
NON_CODE = re.compile(
    r'//[^\n]*|/\*|(?P<hash>#+)(?P<quote>"""|").*?(?P=quote)(?P=hash)'
    r'|""".*?"""|"(?:[^"\\\n]|\\[^\n])*"',
    re.DOTALL,
)
BLOCK_COMMENT = re.compile(r"/\*|\*/")
BRACE = re.compile(r"[{}]")
DELIMITER = re.compile(r"[()[\]{},]")
ARGUMENT = re.compile(r'\s*(?:(\w+)\s*:\s*)?("[^"]*"|true)\s*')

# A literal that is not a UI string even though it reaches a localized
# parameter: code samples, format fragments, and anything the catalog should
# not carry. Kept beside the other i18n allowlist for the same reason.
DEFAULT_ALLOWLIST = Path(__file__).resolve().parent / "localizing-params-allowlist.txt"


def source_files(root: Path):
    """Shipping Swift sources: no build products, no test targets."""
    for path in root.rglob("*.swift"):
        relative = path.relative_to(root)
        if ".build" in relative.parts or "Tests" in relative.parts:
            continue
        if path.name.endswith("Tests.swift"):
            continue
        # Same inspector-only fixtures excluded by lint-allowlist.txt.
        if (
            relative.parts[0] == "DevelopmentDesign"
            or relative.as_posix() == "Views/DesignSystem/SettingsKitGallery.swift"
        ):
            continue
        yield path


def mask_non_code(text: str) -> str:
    """Keep offsets and quotes so delimiters in strings and comments are inert."""
    chunks, pos = [], 0
    while match := NON_CODE.search(text, pos):
        start, end = match.span()
        chunks.append(text[pos:start])
        if match.group() == "/*":
            # Swift block comments can nest.
            depth = 1
            for delimiter in BLOCK_COMMENT.finditer(text, end):
                depth += 1 if delimiter.group() == "/*" else -1
                if not depth:
                    end = delimiter.end()
                    break
            else:
                end = len(text)
        if match.group().startswith('"') and not match.group().startswith('"""'):
            chunks.append('"' + " " * (end - start - 2) + '"')
        else:
            chunks.append(re.sub(r"[^\n]", " ", text[start:end]))
        pos = end
    chunks.append(text[pos:])
    return "".join(chunks)


def brace_body(text: str, open_index: int) -> str:
    depth = 0
    for brace in BRACE.finditer(text, open_index):
        depth += 1 if brace.group() == "{" else -1
        if not depth:
            return text[open_index : brace.end()]
    return ""


def param_labels(params: str) -> list[tuple[str | int, str]]:
    """Map each String parameter's argument label or position to its local name."""
    out = []
    for index, chunk in enumerate(params.split(",")):
        head, _, type_name = chunk.partition(":")
        if not re.fullmatch(r"\s*String\??\s*", type_name.partition("=")[0]):
            continue
        names = head.split()
        if not names:
            continue
        out.append((index if names[0] == "_" else names[0], names[-1]))
    return out


def localizing_decls(root: Path) -> dict[str, dict[Path | None, set[str | int]]]:
    """Index localized arguments by name and file (None for shared helpers)."""
    decls = {}
    for path in sorted(source_files(root)):
        source = path.read_text(encoding="utf-8", errors="ignore")
        if "LocalizedStringKey" not in source:
            continue
        text = mask_non_code(source)

        for match in TYPE_DECL.finditer(text):
            body = brace_body(text, match.end() - 1)
            localized = set(LOCALIZED_USE.findall(body))
            props = set(STORED_PROP.findall(body))
            hit = localized & props
            if hit:
                scope = path if PRIVATE.search(match.group()) else None
                decls.setdefault(match.group(1), {}).setdefault(scope, set()).update(hit)

        for match in FUNC_DECL.finditer(text):
            open_index = text.find("{", match.end())
            if open_index == -1:
                continue
            body = brace_body(text, open_index)
            localized = set(LOCALIZED_USE.findall(body))
            labels = {
                label
                for label, internal in param_labels(match.group(2))
                if internal in localized
            }
            if labels:
                scope = path if PRIVATE.search(match.group()) else None
                decls.setdefault(match.group(1), {}).setdefault(scope, set()).update(labels)
    return decls


SIMPLE_SWIFT_ESCAPES = {
    "0": "\0",
    "\\": "\\",
    "t": "\t",
    "n": "\n",
    "r": "\r",
    '"': '"',
    "'": "'",
}


def decode_swift_literal(literal: str) -> str:
    """Return the runtime text for a conventional Swift string literal body."""
    out: list[str] = []
    index = 0
    while index < len(literal):
        if literal[index] != "\\" or index + 1 >= len(literal):
            out.append(literal[index])
            index += 1
            continue

        escape = literal[index + 1]
        if escape in SIMPLE_SWIFT_ESCAPES:
            out.append(SIMPLE_SWIFT_ESCAPES[escape])
            index += 2
            continue

        if escape == "u" and index + 2 < len(literal) and literal[index + 2] == "{":
            close = literal.find("}", index + 3)
            scalar = literal[index + 3 : close] if close != -1 else ""
            if re.fullmatch(r"[0-9A-Fa-f]{1,8}", scalar):
                value = int(scalar, 16)
                if value <= 0x10FFFF and not 0xD800 <= value <= 0xDFFF:
                    out.append(chr(value))
                    index = close + 1
                    continue

        # Keep interpolation and unknown escapes in source form. Interpolated
        # literals are filtered later because they are not fixed catalog keys.
        out.append("\\")
        index += 1

    return "".join(out)


def literal_arguments(code: str, start: int) -> dict[str | int, re.Match]:
    """Read only top-level arguments of this call, including verbatim flags."""
    depth = index = 0
    args = {}
    for token in DELIMITER.finditer(code, start):
        char = token.group()
        if char in "([{":
            depth += 1
        elif depth:
            if char in ")]}":
                depth -= 1
        else:
            match = ARGUMENT.fullmatch(code, start, token.start())
            if match:
                args[match.group(1) or index] = match
            if char == ")":
                return args
            if char != ",":
                break
            start = token.end()
            index += 1
    return {}


def call_site_literals(
    root: Path, decls: dict[str, dict[Path | None, set[str | int]]]
) -> dict[str, list[str]]:
    """literal -> ["path:line", ...] for every literal reaching a localized label."""
    if not decls:
        return {}
    # One alternation over every declaration name, so each file is scanned once
    # instead of once per declaration.
    call = re.compile(r"\b(" + "|".join(map(re.escape, sorted(decls))) + r")\s*\(")
    found: dict[str, list[str]] = {}
    for path in sorted(source_files(root)):
        text = path.read_text(encoding="utf-8", errors="ignore")
        if not call.search(text):
            continue
        code = mask_non_code(text)
        newlines = None
        for match in call.finditer(code):
            scopes = decls[match.group(1)]
            labels = scopes.get(None, set()) | scopes.get(path, set())
            if not labels:
                continue
            args = literal_arguments(code, match.end())
            flags = {key for key, arg in args.items() if arg.group(2) == "true"}
            if "verbatim" in flags:
                continue
            for label, arg in args.items():
                if label not in labels or label in flags:
                    continue
                if isinstance(label, str):
                    flag = "verbatim" + label[0].upper() + label[1:]
                    if flag in flags:
                        continue
                start, end = arg.span(2)
                literal = decode_swift_literal(text[start + 1 : end - 1])
                if newlines is None:
                    newlines = [i for i, c in enumerate(text) if c == "\n"]
                line = bisect.bisect_right(newlines, start) + 1
                found.setdefault(literal, []).append(f"{path}:{line}")
    return found


# A placeholder field often shows an example value rather than a phrase. These
# are never translation targets -- an example URL, a sample number or a path
# fragment reads the same in every locale -- so they are skipped by shape
# instead of forcing an allowlist entry each time one is added.
EXAMPLE_VALUE = re.compile(
    r"""^(?:
        (?:https?://|www\.)\S*      # an example URL
      | [\d.,]+                     # a sample number
      | /[\w./-]*                   # a path or route fragment
    )$""",
    re.VERBOSE,
)

# A glob list such as `docs/**, *.md` shown as a field placeholder. Path
# characters and wildcards only; the caller also requires at least one wildcard,
# so an ordinary word like `Include` is never caught by this.
GLOB = re.compile(r"^[\w.*/-]+(?:,\s*[\w.*/-]+)*$")


def is_translatable(literal: str) -> bool:
    """False for literals that are not UI prose and never become catalog keys."""
    if "\\(" in literal or literal.startswith("%") or len(literal) < 3:
        return False
    if EXAMPLE_VALUE.match(literal):
        return False
    if "*" in literal and GLOB.match(literal):
        return False
    return True


def load_allowlist(path: Path) -> set[str]:
    if not path.exists():
        return set()
    out = set()
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            out.add(decode_swift_literal(line))
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--catalog", type=Path, required=True)
    parser.add_argument("--swift-root", type=Path, required=True)
    parser.add_argument("--allowlist", type=Path, default=DEFAULT_ALLOWLIST)
    parser.add_argument("--max-report", type=int, default=30)
    args = parser.parse_args()

    catalog_keys = set(load_catalog(args.catalog).get("strings", {}))
    allowed = load_allowlist(args.allowlist)

    decls = localizing_decls(args.swift_root)
    literals = call_site_literals(args.swift_root, decls)

    missing = []
    for literal in sorted(literals):
        if literal in catalog_keys or literal in allowed:
            continue
        if not is_translatable(literal):
            continue
        missing.append(literal)

    if missing:
        print(
            f"{args.catalog}: {len(missing)} literal(s) passed to a localized "
            f"parameter but missing from the catalog",
            file=sys.stderr,
        )
        limit = len(missing) if args.max_report == 0 else args.max_report
        for literal in missing[:limit]:
            print(f"  - {literal} ({literals[literal][0]})", file=sys.stderr)
        if limit < len(missing):
            print(f"  ... and {len(missing) - limit} more", file=sys.stderr)
        print(
            "\nAdd the string to the catalog, or to "
            f"{args.allowlist.name} if it is not a UI string.",
            file=sys.stderr,
        )
        return 1

    print(
        f"{args.catalog}: OK ({len(decls)} localizing declarations, "
        f"{len(literals)} literal arguments checked)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
