"""Version, notes and Sparkle feed for nightly builds of main.

A nightly is built from main after CI passes and published to the Hugging
Face releases dataset under nightly/, never to GitHub Releases or to
appcast.xml / appcast-next.xml.

Sparkle's version comparator stops at the first "-", so 1.0.18-nightly.5 and
1.0.18-nightly.6 compare equal. A nightly therefore carries two versions:

  build version    CFBundleVersion and sparkle:version, what Sparkle compares:
                   <newest stable tag>.<first-parent commit count>, e.g.
                   1.0.17.4312. Above 1.0.17, below 1.0.18, and rising with
                   every merge.
  display version  CFBundleShortVersionString, DMG name and Sentry:
                   <next patch>-nightly.<count>, e.g. 1.0.18-nightly.4312.
"""
import argparse
import datetime
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ElementTree

sys.path.insert(0, str(Path(__file__).parent))
from release_lane import NIGHTLY_CHANNEL, SPARKLE_NAMESPACE, Version, lane_name  # noqa: E402

HF_RELEASES_REPO = "OsaurusAI/osaurus-releases"
NIGHTLY_FOLDER = "nightly"
DOWNLOAD_PREFIX = f"https://huggingface.co/datasets/{HF_RELEASES_REPO}/resolve/main/{NIGHTLY_FOLDER}/"
FEED_URL = DOWNLOAD_PREFIX + "appcast.xml"
LATEST_DMG_NAME = "Osaurus-nightly.dmg"
# The newest DMGs are always kept, and every one for three weeks. That is more than the 14 days the sync core keeps
# the copy from before a store update: Osaurus installs the nightly the person had before when they go back
# (`SyncEarlierVersion.swift`).
KEEP_DMGS = 5
KEEP_DAYS = 21
NOTICE = Path("docs/NIGHTLY_NOTICE.md")
MAX_NOTE_LINES = 100
_ITEM = re.compile(r"[ \t]*<item>.*?</item>", re.DOTALL)
_NIGHTLY_DMG = re.compile(r"^Osaurus-\d+\.\d+\.\d+-nightly\.(\d+)\.dmg$")


def git(*arguments):
    return subprocess.run(["git", *arguments], check=True, capture_output=True, text=True).stdout


def last_stable(tags):
    """The newest stable Osaurus 1.x (or later) tag; betas and Classic do not count."""
    stable = []
    for tag in tags:
        try:
            version = Version.parse(tag)
        except ValueError:
            continue
        if lane_name(version.major) == "main" and not version.is_prerelease:
            stable.append((version.sort_key(), tag, version))
    if not stable:
        raise ValueError("no stable 1.x tag is reachable from this commit; fetch tags (fetch-depth: 0)")
    _, tag, version = max(stable)
    return tag, version


def nightly_versions(stable, count):
    """(display version, build version) for a nightly `count` first-parent commits into main."""
    if count < 1:
        raise ValueError(f"first-parent commit count must be positive, got {count}")
    display = f"{stable.major}.{stable.minor}.{stable.patch + 1}-nightly.{count}"
    build = f"{stable.major}.{stable.minor}.{stable.patch}.{count}"
    return display, build


def build_key(version):
    parts = version.strip().split(".")
    if not parts or not all(part.isdigit() for part in parts):
        raise ValueError(f"{version!r} is not a numeric build version")
    return tuple(int(part) for part in parts)


def resolve(ref="HEAD"):
    tag, stable = last_stable(git("tag", "--merged", ref).split())
    count = int(git("rev-list", "--count", "--first-parent", ref).strip())
    display, build = nightly_versions(stable, count)
    return {"stable_tag": tag, "display": display, "build": build}


def env_lines(resolved):
    return [
        f"VERSION={resolved['display']}",
        f"OSAURUS_VERSION={resolved['display']}",
        f"BUILD_VERSION={resolved['build']}",
        f"NIGHTLY_STABLE_TAG={resolved['stable_tag']}",
        f"SPARKLE_CHANNEL={NIGHTLY_CHANNEL}",
        "IS_BETA=true",
    ]


def release_notes(stable_tag, subjects, sha, notice=""):
    """`notice` is what people need to know before they install, ahead of the list of changes."""
    lines = [notice.strip(), ""] if notice.strip() else []
    lines += [f"Nightly build of `main` at {sha[:12]}. Changes since {stable_tag}:", ""]
    shown = subjects[:MAX_NOTE_LINES]
    lines += [f"- {subject}" for subject in shown]
    if len(subjects) > len(shown):
        lines.append(f"- …and {len(subjects) - len(shown)} more")
    if not subjects:
        lines.append(f"- No changes since {stable_tag}.")
    return "\n".join(lines) + "\n"


def parse_signature(sign_update_output):
    """(edSignature, length) from `sign_update <dmg>` output."""
    signature = re.search(r'sparkle:edSignature="([A-Za-z0-9+/=]+)"', sign_update_output)
    length = re.search(r'\blength="(\d+)"', sign_update_output)
    if not signature or not length:
        raise ValueError(f"sign_update printed no signature and length: {sign_update_output.strip()!r}")
    return signature.group(1), length.group(1)


def nightly_feed(generated_text, display, build, notes, signature, live_text=None):
    """One-item nightly feed from generate_appcast output, refusing anything unsafe to publish.

    generate_appcast leaves the enclosure unsigned when the app's SUPublicEDKey
    does not match the key it was given, so the item is always signed with
    `sign_update` output. Ed25519 signatures are deterministic: one that
    generate_appcast did write must be the same.
    """
    ed_signature, length = parse_signature(signature)
    root = ElementTree.fromstring(generated_text)
    items = list(root.iter("item"))
    if len(items) != 1:
        raise ValueError(f"expected one generated feed item, found {len(items)}")
    item = items[0]

    def field(name):
        element = item.find(f"{{{SPARKLE_NAMESPACE}}}{name}")
        return (element.text or "").strip() if element is not None else None

    if field("channel") != NIGHTLY_CHANNEL:
        raise ValueError(f"nightly item is on channel {field('channel')!r}, not {NIGHTLY_CHANNEL!r}")
    if field("version") != build:
        raise ValueError(f"nightly item has sparkle:version {field('version')!r}, expected {build}")
    if field("shortVersionString") != display:
        raise ValueError(f"nightly item has shortVersionString {field('shortVersionString')!r}, expected {display}")
    enclosure = item.find("enclosure")
    if enclosure is None:
        raise ValueError("nightly item has no enclosure")
    expected_url = f"{DOWNLOAD_PREFIX}Osaurus-{display}.dmg"
    if enclosure.get("url") != expected_url:
        raise ValueError(f"nightly enclosure is {enclosure.get('url')!r}, expected {expected_url}")
    generated_signature = enclosure.get(f"{{{SPARKLE_NAMESPACE}}}edSignature")
    if generated_signature and generated_signature != ed_signature:
        raise ValueError("generate_appcast and sign_update disagree on the edSignature; were they given different keys?")
    if enclosure.get("length") != length:
        raise ValueError(f"nightly enclosure length {enclosure.get('length')!r} does not match the signed {length}")

    if live_text:
        live = [version for version, _ in _feed_versions(live_text)]
        newest = max(live, key=build_key) if live else None
        if newest and build_key(build) < build_key(newest):
            raise ValueError(f"the live nightly feed already offers {newest}; refusing to publish older {build}")

    item_text = _ITEM.search(generated_text).group(0)
    item_text = re.sub(r"\s*<sparkle:releaseNotesLink>[^<]*</sparkle:releaseNotesLink>", "", item_text)
    item_text = re.sub(r"\s*<description\b.*?</description>", "", item_text, flags=re.DOTALL)
    item_text = re.sub(r'\s*sparkle:edSignature="[^"]*"', "", item_text)
    item_text = re.sub(r"(<enclosure\b[^>]*?)\s*/>", rf'\1 sparkle:edSignature="{ed_signature}"/>', item_text)
    description = notes.replace("]]>", "]]]]><![CDATA[>")
    closing = item_text.rindex("</item>")
    item_text = (item_text[:closing].rstrip() + "\n"
                 + f'            <description sparkle:format="markdown"><![CDATA[\n{description}]]></description>\n'
                 + "        " + item_text[closing:])
    return ('<?xml version="1.0" encoding="utf-8"?>\n'
            f'<rss version="2.0" xmlns:sparkle="{SPARKLE_NAMESPACE}" xmlns:dc="http://purl.org/dc/elements/1.1/">\n'
            "  <channel>\n"
            "    <title>Osaurus Nightly</title>\n"
            f"{item_text}\n"
            "  </channel>\n"
            "</rss>\n")


def _feed_versions(text):
    root = ElementTree.fromstring(text)
    versions = []
    for item in root.iter("item"):
        element = item.find(f"{{{SPARKLE_NAMESPACE}}}version")
        channel = item.find(f"{{{SPARKLE_NAMESPACE}}}channel")
        if element is not None and (element.text or "").strip():
            versions.append((element.text.strip(), (channel.text or "").strip() if channel is not None else None))
    return versions


def stale_dmgs(published, keep=KEEP_DMGS, days=KEEP_DAYS, now=None):
    """Versioned nightly DMGs beyond the newest `keep` and published more than `days` ago. `published` has the time of
    each path, or None where it isn't known, which keeps it. The stable link and other files are never listed."""
    oldest = (now or datetime.datetime.now(datetime.timezone.utc)) - datetime.timedelta(days=days)
    dmgs = []
    for path in published:
        name = path.rsplit("/", 1)[-1]
        match = _NIGHTLY_DMG.match(name)
        if match:
            dmgs.append((int(match.group(1)), path))
    dmgs.sort(reverse=True)
    return [path for _, path in dmgs[keep:] if published[path] is not None and published[path] < oldest]


def published_times(lines):
    """`path<TAB>ISO time` lines, the time left out where it isn't known."""
    times = {}
    for line in lines:
        path, _, time = line.strip().partition("\t")
        if path:
            times[path] = datetime.datetime.fromisoformat(time) if time else None
    return times


def manifest(display, build, sha, dmg_name, size, digest):
    return {
        "version": display,
        "buildVersion": build,
        "commit": sha,
        "asset": dmg_name,
        "url": DOWNLOAD_PREFIX + dmg_name,
        "latestUrl": DOWNLOAD_PREFIX + LATEST_DMG_NAME,
        "feedUrl": FEED_URL,
        "bytes": size,
        "sha256": digest,
        "publishedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    export = commands.add_parser("export", help="print the nightly versions and append them to GITHUB_ENV")
    export.add_argument("--ref", default="HEAD")
    notes = commands.add_parser("notes", help="write release notes: first-parent changes since the last stable tag")
    notes.add_argument("--ref", default="HEAD")
    notes.add_argument("--notice", type=Path, default=NOTICE, help="text to put first, if the file exists")
    notes.add_argument("--output", required=True, type=Path)
    feed = commands.add_parser("feed", help="write the one-item nightly feed from generate_appcast output")
    feed.add_argument("--generated", required=True, type=Path)
    feed.add_argument("--version", required=True)
    feed.add_argument("--build-version", required=True)
    feed.add_argument("--notes", required=True, type=Path)
    feed.add_argument("--signature", required=True, type=Path, help="`sign_update <dmg>` output")
    feed.add_argument("--live", type=Path, help="the currently published nightly feed, if any")
    feed.add_argument("--output", required=True, type=Path)
    prune = commands.add_parser("prune", help="print nightly DMG paths to delete; stdin has `path<TAB>ISO time` lines")
    prune.add_argument("--keep", type=int, default=KEEP_DMGS)
    latest = commands.add_parser("manifest", help="write latest.json for a nightly DMG")
    latest.add_argument("--version", required=True)
    latest.add_argument("--build-version", required=True)
    latest.add_argument("--commit", required=True)
    latest.add_argument("--dmg", required=True, type=Path)
    latest.add_argument("--sha256", required=True)
    latest.add_argument("--output", required=True, type=Path)
    arguments = parser.parse_args(argv)

    try:
        if arguments.command == "export":
            lines = env_lines(resolve(arguments.ref))
            print("\n".join(lines))
            if os.environ.get("GITHUB_ENV"):
                with open(os.environ["GITHUB_ENV"], "a", encoding="utf-8") as env:
                    env.write("\n".join(lines) + "\n")
        elif arguments.command == "notes":
            tag, _ = last_stable(git("tag", "--merged", arguments.ref).split())
            subjects = [line for line in git("log", "--first-parent", "--pretty=%s",
                                             f"{tag}..{arguments.ref}").splitlines() if line.strip()]
            sha = git("rev-parse", arguments.ref).strip()
            notice = arguments.notice.read_text(encoding="utf-8") if arguments.notice.exists() else ""
            arguments.output.write_text(release_notes(tag, subjects, sha, notice), encoding="utf-8")
        elif arguments.command == "feed":
            live = arguments.live.read_text(encoding="utf-8") if arguments.live and arguments.live.exists() else None
            text = nightly_feed(arguments.generated.read_text(encoding="utf-8"), arguments.version,
                                arguments.build_version, arguments.notes.read_text(encoding="utf-8"),
                                arguments.signature.read_text(encoding="utf-8"), live)
            arguments.output.write_text(text, encoding="utf-8")
            print(f"nightly feed offers {arguments.version} ({arguments.build_version})")
        elif arguments.command == "prune":
            for path in stale_dmgs(published_times(sys.stdin), arguments.keep):
                print(path)
        else:
            payload = manifest(arguments.version, arguments.build_version, arguments.commit, arguments.dmg.name,
                               arguments.dmg.stat().st_size, arguments.sha256)
            arguments.output.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    except (ValueError, ElementTree.ParseError, subprocess.CalledProcessError) as error:
        detail = error.stderr.strip() if isinstance(error, subprocess.CalledProcessError) and error.stderr else error
        print(f"nightly: {detail}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
