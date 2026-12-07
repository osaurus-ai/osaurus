# Releasing Osaurus

This repository ships two products. The version number in the tag decides
which one a release is, and `scripts/release/release_lane.py` applies that
decision to every release step.

| | Osaurus 1.x | Osaurus Classic 0.25.x |
| --- | --- | --- |
| Branch | `main` | `classic` |
| Tags | `1.Y.Z`, `1.Y.Z-beta.N` | `0.25.N` |
| Sparkle feed | `docs/appcast-next.xml` | `docs/appcast.xml` |
| GitHub Latest, website download, Homebrew cask | Stable releases | Never |
| Model-bundled ("full") DMG | Yes | No |
| Release notes | Release Drafter's draft from `main` | Written by hand |

Classic gets fixes only. New features go to `main`. Every PR into `classic`
starts its title with `Classic:`.

Release Drafter rewrites the newest draft release on every push to `main`.
Write or restore hand-written 1.x notes after the last merge before tagging.

## Releasing 1.x

1. Merge to `main`.
2. Wait until CI on that `main` commit is green: `test-core`, `test-cli`,
   `swiftlint` and `shellcheck`. The release workflow refuses a commit
   without them.
3. Review the release draft. The pipeline publishes the draft's body as the
   notes.
4. Push the tag at that commit, for example `git tag 1.0.1 <sha> && git push
   origin 1.0.1`.

A stable 1.x release also updates the Classic upgrade offer (below). A beta
does not.

## Releasing a Classic patch

1. Branch from `classic`, fix, and merge the PR into `classic`. Start the PR
   title with `Classic:` so it is never confused with a `main` PR of the
   same name. A hotfix branch cut from `classic` can be tagged directly.
2. Wait for green CI on the commit you will tag.
3. Create a draft release for the tag with hand-written notes. The pipeline
   publishes the draft and starts the notes with a fixed line saying this is a
   Classic maintenance release. Without a draft it generates notes from the
   previous 0.25 tag.
4. Push the `0.25.N` tag.

## Nightly builds

`.github/workflows/nightly.yml` builds `main` after every green CI run on a
`main` commit. Nobody tags anything. A newer merge cancels the build in
progress, so only the newest commit is published. A build whose commit is no
longer the tip of `main` stops before compiling, and so does one where
nothing outside `docs/` changed since the last nightly. The same required CI
checks as a release must be green.

- **Versions.** The app reads `1.0.18-nightly.4312`: the next patch after the
  newest stable tag reachable from the commit, then the first-parent commit
  count of `main`. Sparkle compares the build version, `1.0.17.4312`, which
  sorts after `1.0.17` and before `1.0.18`. Sparkle stops reading a version at
  the first `-`, so the suffix alone could not order nightlies.
  `scripts/release/nightly.py export` derives both.
- **Where it lands.** The `nightly/` folder of the `OsaurusAI/osaurus-releases`
  Hugging Face dataset: `appcast.xml` (one item, channel `nightly`),
  `Osaurus-<version>.dmg`, `Osaurus-nightly.dmg` (always the newest) and
  `latest.json`. The five newest versioned DMGs are kept. One commit adds the
  new files and removes old ones, so a cancelled build never leaves a feed
  pointing at a missing DMG. There is no GitHub release; the movable
  `nightly` tag marks the commit of the last published build.
- **Who gets it.** Settings → General → Updates → **Update Channel** →
  **Nightly**. Only that channel reads the nightly feed. Stable and Beta read
  `appcast-next.xml`, which never holds a nightly item (`release_lane.py`
  refuses one in either appcast). Leaving Nightly keeps the installed build
  until the next stable release, because Sparkle never downgrades.
- **Rebuilding by hand.** Run the workflow from the Actions tab on `main`.
  **force** publishes even when nothing outside `docs/` changed since the last
  nightly.
- **Secrets.** The release signing, notarization and Sentry secrets, plus
  `SPARKLE_PRIVATE_KEY` and `HF_TOKEN`. The feed is signed with
  `sign_update`, and `nightly.py` refuses a feed whose version, enclosure,
  length or signature disagrees with the build, or that is older than the
  live feed.

## Never

- Never tag a 0.x version on 1.x code or a 1.x version on Classic code. A 0.x
  tag on `main` would ship 1.0 to every Classic user as a normal update. The
  release workflow refuses both (`release_lane.py check-source`).
- Never edit `docs/appcast.xml` or `docs/appcast-next.xml` by hand. The
  pipeline writes them and refuses a feed holding the other product's items.
- Never mark a Classic release as Latest. `releases/latest/download/Osaurus.dmg`,
  the website and Homebrew must keep serving 1.x. The same rule covers the full
  DMG with the bundled model, which is too large for a GitHub release asset and
  lives in the `OsaurusAI/osaurus-releases` Hugging Face dataset: its stable
  link,
  `https://huggingface.co/datasets/OsaurusAI/osaurus-releases/resolve/main/Osaurus-full.dmg`,
  is rewritten by `upload_full_dmg_hf.sh` only for releases that
  `release_lane.py` marks Latest (never a beta or Classic).

## Classic upgrade offer

Each stable 1.x release also writes its feed item into `appcast.xml` on the
`beta` channel, replacing the previous offer. Classic asks Sparkle for the
`beta` channel only when **Beta Updates** is on in Settings → General, so only
those users are offered 1.x, and Sparkle asks before installing it
(`minimumAutoupdateVersion` 1.0.0). Everyone else stays on Classic. The
offer's notes start with `UPGRADE_NOTICE` from `release_lane.py`, which says
what carries over and what changes, then the release's own notes.

`appcast.xml` may hold exactly one 1.x item, and only on the beta channel.
Classic patches publish around it.

## End of Classic support

Moving every Classic user to 1.x means publishing a 1.x item to `appcast.xml`
on the release channel. The lane rules forbid that today, so it needs a
deliberate change to `release_lane.py` when the date comes. After that
release, `classic` is frozen.
