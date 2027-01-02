import datetime
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import xml.etree.ElementTree as ElementTree

sys.path.insert(0, str(Path(__file__).parent))
spec = importlib.util.spec_from_file_location("nightly", Path(__file__).with_name("nightly.py"))
nightly = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nightly)

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DISPLAY, BUILD = "1.0.18-nightly.4312", "1.0.17.4312"
SIGNED = 'sparkle:edSignature="sig+/==" length="127556578"\n'


def generated(display=DISPLAY, build=BUILD, channel="nightly", url=None, signature=None, items=1):
    url = url or f"{nightly.DOWNLOAD_PREFIX}Osaurus-{display}.dmg"
    signature_attribute = f' sparkle:edSignature="{signature}"' if signature else ""
    item = (f"        <item>\n"
            f"            <title>{display}</title>\n"
            f"            <pubDate>Sat, 05 Dec 2026 08:00:00 +0000</pubDate>\n"
            f"            <sparkle:channel>{channel}</sparkle:channel>\n"
            f"            <sparkle:releaseNotesLink>https://example.invalid/notes.html</sparkle:releaseNotesLink>\n"
            f"            <sparkle:version>{build}</sparkle:version>\n"
            f"            <sparkle:shortVersionString>{display}</sparkle:shortVersionString>\n"
            f"            <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>\n"
            f'            <enclosure url="{url}" length="127556578" type="application/octet-stream"{signature_attribute}/>\n'
            f"        </item>\n")
    return ('<?xml version="1.0" standalone="yes"?>\n'
            f'<rss xmlns:sparkle="{SPARKLE}" version="2.0">\n'
            "    <channel>\n        <title>Osaurus</title>\n" + item * items + "    </channel>\n</rss>\n")


def live_feed(build):
    return ('<?xml version="1.0" encoding="utf-8"?>'
            f'<rss version="2.0" xmlns:sparkle="{SPARKLE}"><channel><item>'
            f"<sparkle:channel>nightly</sparkle:channel><sparkle:version>{build}</sparkle:version>"
            "</item></channel></rss>")


class NightlyVersionTests(unittest.TestCase):
    def test_last_stable_is_the_newest_stable_main_tag(self):
        tags = ["0.25.40", "1.0.16", "1.0.17", "1.0.18-beta.1", "1.0.0-dev", "nightly", "1.0.9", "v1.0.10"]
        tag, version = nightly.last_stable(tags)
        self.assertEqual((tag, str(version)), ("1.0.17", "1.0.17"))

    def test_last_stable_requires_a_stable_main_tag(self):
        for tags in ([], ["0.25.40", "1.0.0-beta.1", "nightly"]):
            with self.assertRaises(ValueError):
                nightly.last_stable(tags)

    def test_versions_sort_between_the_last_stable_and_the_next(self):
        display, build = nightly.nightly_versions(nightly.Version.parse("1.0.17"), 4312)
        self.assertEqual((display, build), (DISPLAY, BUILD))
        ordered = ["1.0.17", "1.0.17.4312", "1.0.17.4313", "1.0.18", "1.0.18.4320"]
        self.assertEqual(sorted(ordered, key=nightly.build_key), ordered)
        with self.assertRaises(ValueError):
            nightly.nightly_versions(nightly.Version.parse("1.0.17"), 0)

    def test_build_key_refuses_non_numeric_versions(self):
        for version in ("1.0.18-nightly.4312", "", "1.0.x"):
            with self.assertRaises(ValueError):
                nightly.build_key(version)

    def test_resolve_counts_one_step_per_merge_on_main(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                   GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")

        def git(*args):
            subprocess.run(["git", "-C", directory.name, *args], env=env, check=True, capture_output=True)

        git("init", "-q", "-b", "main")
        git("commit", "-q", "--allow-empty", "-m", "root")
        git("commit", "-q", "--allow-empty", "-m", "release")
        git("tag", "1.0.17")
        git("tag", "1.0.18-beta.1")
        git("checkout", "-q", "-b", "feature")
        for index in range(3):
            git("commit", "-q", "--allow-empty", "-m", f"work {index}")
        git("checkout", "-q", "main")
        git("merge", "-q", "--no-ff", "-m", "Merge feature (#1)", "feature")
        previous = os.getcwd()
        os.chdir(directory.name)
        self.addCleanup(os.chdir, previous)

        resolved = nightly.resolve()
        self.assertEqual(resolved, {"stable_tag": "1.0.17", "display": "1.0.18-nightly.3", "build": "1.0.17.3"})
        notes = Path(directory.name) / "notes.md"
        with patch("sys.stdout"):
            self.assertEqual(nightly.main(["notes", "--output", str(notes)]), 0)
        self.assertIn("- Merge feature (#1)", notes.read_text())
        self.assertNotIn("work 0", notes.read_text())
        (Path(directory.name) / "docs").mkdir()
        (Path(directory.name) / nightly.NOTICE).write_text("Know this first.\n")
        self.assertEqual(nightly.main(["notes", "--output", str(notes)]), 0)
        self.assertTrue(notes.read_text().startswith("Know this first.\n\nNightly build"))

    def test_export_writes_versions_to_github_env(self):
        resolved = {"stable_tag": "1.0.17", "display": DISPLAY, "build": BUILD}
        with tempfile.TemporaryDirectory() as directory:
            env_path = Path(directory) / "env"
            with patch.dict(os.environ, {"GITHUB_ENV": str(env_path)}), patch.object(nightly, "resolve",
                                                                                   return_value=resolved), \
                    patch("sys.stdout"):
                self.assertEqual(nightly.main(["export"]), 0)
            env = env_path.read_text().splitlines()
        for line in (f"VERSION={DISPLAY}", f"OSAURUS_VERSION={DISPLAY}", f"BUILD_VERSION={BUILD}",
                     "SPARKLE_CHANNEL=nightly", "NIGHTLY_STABLE_TAG=1.0.17"):
            self.assertIn(line, env)


class NightlyNotesTests(unittest.TestCase):
    def test_notes_list_changes_since_the_last_stable(self):
        notes = nightly.release_notes("1.0.17", ["Fix a (#2)", "Add b (#1)"], "a" * 40)
        self.assertTrue(notes.startswith(f"Nightly build of `main` at {'a' * 12}. Changes since 1.0.17:"))
        self.assertIn("- Fix a (#2)\n- Add b (#1)\n", notes)

    def test_a_notice_comes_before_the_changes(self):
        notes = nightly.release_notes("1.0.17", ["Fix a (#2)"], "a" * 40, "**Read this**\n\n- First.\n")
        self.assertTrue(notes.startswith("**Read this**\n\n- First.\n\nNightly build of `main`"))
        self.assertIn("- Fix a (#2)\n", notes)
        self.assertTrue(nightly.release_notes("1.0.17", [], "a" * 40, " \n").startswith("Nightly build"))

    def test_notes_cap_long_lists_and_say_when_nothing_changed(self):
        many = [f"Change {index}" for index in range(nightly.MAX_NOTE_LINES + 7)]
        self.assertIn("- …and 7 more", nightly.release_notes("1.0.17", many, "b" * 40))
        self.assertIn("No changes since 1.0.17", nightly.release_notes("1.0.17", [], "b" * 40))


class NightlyFeedTests(unittest.TestCase):
    def test_feed_holds_one_signed_nightly_item_with_notes(self):
        for generated_signature in (None, "sig+/=="):
            text = nightly.nightly_feed(generated(signature=generated_signature), DISPLAY, BUILD,
                                        "Changes ]]> here\n", SIGNED)
            enclosure = ElementTree.fromstring(text).find("channel/item/enclosure")
            self.assertEqual(enclosure.get(f"{{{SPARKLE}}}edSignature"), "sig+/==")
            self.assertEqual(text.count("edSignature"), 1)
        root = ElementTree.fromstring(text)
        items = list(root.iter("item"))
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0].find(f"{{{SPARKLE}}}channel").text, "nightly")
        self.assertEqual(items[0].find(f"{{{SPARKLE}}}version").text, BUILD)
        self.assertIsNone(items[0].find(f"{{{SPARKLE}}}releaseNotesLink"))
        self.assertEqual(items[0].find("description").text, "\nChanges ]]> here\n")
        self.assertEqual(items[0].find(f"{{{SPARKLE}}}minimumSystemVersion").text, "15.0")
        self.assertEqual(root.find("channel/title").text, "Osaurus Nightly")

    def test_feed_refuses_anything_that_is_not_this_signed_nightly(self):
        cases = {
            "channel": generated(channel="release"),
            "sparkle:version": generated(build="1.0.18-nightly.4312"),
            "shortVersionString": generated(display="1.0.18-nightly.1"),
            "enclosure": generated(url="https://github.com/osaurus-ai/osaurus/releases/download/x/Osaurus.dmg"),
            "disagree on the edSignature": generated(signature="other=="),
            "one generated feed item": generated(items=2),
        }
        for message, text in cases.items():
            with self.subTest(message), self.assertRaisesRegex(ValueError, message):
                nightly.nightly_feed(text, DISPLAY, BUILD, "notes\n", SIGNED)
        with self.assertRaisesRegex(ValueError, "length"):
            nightly.nightly_feed(generated(), DISPLAY, BUILD, "notes\n", 'sparkle:edSignature="sig==" length="1"')
        with self.assertRaisesRegex(ValueError, "sign_update printed no signature"):
            nightly.nightly_feed(generated(), DISPLAY, BUILD, "notes\n", "error: no key\n")

    def test_feed_refuses_to_replace_a_newer_live_nightly(self):
        with self.assertRaisesRegex(ValueError, "1.0.17.4313"):
            nightly.nightly_feed(generated(), DISPLAY, BUILD, "notes\n", SIGNED, live_feed("1.0.17.4313"))
        nightly.nightly_feed(generated(), DISPLAY, BUILD, "notes\n", SIGNED, live_feed(BUILD))
        nightly.nightly_feed(generated(), DISPLAY, BUILD, "notes\n", SIGNED, live_feed("1.0.17.4300"))

    def test_feed_command_writes_the_feed(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "generated.xml").write_text(generated())
            (root / "notes.md").write_text("notes\n")
            (root / "signature.txt").write_text(SIGNED)
            with patch("sys.stdout"):
                code = nightly.main(["feed", "--generated", str(root / "generated.xml"), "--version", DISPLAY,
                                     "--build-version", BUILD, "--notes", str(root / "notes.md"),
                                     "--signature", str(root / "signature.txt"),
                                     "--live", str(root / "missing.xml"), "--output", str(root / "appcast.xml")])
            self.assertEqual(code, 0)
            self.assertIn(f"<sparkle:version>{BUILD}</sparkle:version>", (root / "appcast.xml").read_text())


class NightlyRetentionTests(unittest.TestCase):
    def test_prune_keeps_the_newest_dmgs_and_never_the_stable_link(self):
        paths = [f"nightly/Osaurus-1.0.{17 + (n > 4305)}-nightly.{n}.dmg" for n in range(4300, 4312)]
        paths += ["nightly/Osaurus-nightly.dmg", "nightly/appcast.xml", "nightly/latest.json", "1.0.17/Osaurus.dmg"]
        now = datetime.datetime(2027, 1, 31, tzinfo=datetime.timezone.utc)
        published = dict.fromkeys(paths, now - datetime.timedelta(days=30))
        stale = nightly.stale_dmgs(published, keep=5, now=now)
        self.assertEqual(len(stale), 7)
        self.assertNotIn("nightly/Osaurus-nightly.dmg", stale)
        self.assertNotIn("nightly/Osaurus-1.0.18-nightly.4311.dmg", stale)
        self.assertIn("nightly/Osaurus-1.0.17-nightly.4300.dmg", stale)
        self.assertEqual(nightly.stale_dmgs(dict.fromkeys(paths[:3], published[paths[0]]), keep=5, now=now), [])

    def test_prune_keeps_every_dmg_for_three_weeks(self):
        """However many come out: a person can go back to the one they had for 14 days."""
        now = datetime.datetime(2027, 1, 31, tzinfo=datetime.timezone.utc)
        path = "nightly/Osaurus-1.0.26-nightly.{}.dmg".format
        published = {path(4199 - n): now - datetime.timedelta(hours=4 * n) for n in range(200)}
        stale = nightly.stale_dmgs(published, now=now)
        self.assertEqual(len(stale), 200 - 21 * 6 - 1)
        self.assertTrue(all(now - published[name] > datetime.timedelta(days=21) for name in stale))
        published[path(3000)] = None
        self.assertNotIn(path(3000), nightly.stale_dmgs(published, now=now))

    def test_prune_reads_paths_with_their_times(self):
        lines = ["nightly/a.dmg\t2027-01-01T18:14:34+00:00\n", "nightly/b.dmg\n", "\n"]
        times = nightly.published_times(lines)
        self.assertEqual(times["nightly/a.dmg"].day, 1)
        self.assertIsNone(times["nightly/b.dmg"])
        self.assertEqual(len(times), 2)


if __name__ == "__main__":
    unittest.main()
