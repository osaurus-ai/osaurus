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

Classic is frozen (see [End of Classic support](#end-of-classic-support)).
These steps are how 0.25.N releases were made.

1. Branch from `classic`, fix, and merge the PR into `classic`. Start the PR
   title with `Classic:` so it is never confused with a `main` PR of the
   same name. A hotfix branch cut from `classic` can be tagged directly.
2. Wait for green CI on the commit you will tag.
3. Create a draft release for the tag with hand-written notes. The pipeline
   publishes the draft and starts the notes with a fixed line saying this is a
   Classic maintenance release. Without a draft it generates notes from the
   previous 0.25 tag. A push to `main` while the draft is the newest one
   replaces its body with the 1.x changelog, as happened to 0.25.34, so
   check the draft's body right before tagging.
4. Push the `0.25.N` tag.

## Nightly builds

`.github/workflows/nightly.yml` runs when CI finishes on a `main` commit and
builds it when the same required CI checks as a release (`test-core`,
`test-cli`, `swiftlint`, `shellcheck`) are green, whatever the CI run's
overall conclusion. A run that reads `cancelled` because an optional lane
timed out, or because a newer push cancelled it after the required checks
passed, still publishes. Nobody tags anything. A newer merge cancels the
build in progress, so only the newest commit is published. A build whose
commit is no longer the tip of `main` stops before compiling, and so does one
where nothing outside `docs/` changed since the last nightly.

- **Versions.** The app reads `1.0.18-nightly.4312`: the next patch after the
  newest stable tag reachable from the commit, then the first-parent commit
  count of `main`. Sparkle compares the build version, `1.0.17.4312`, which
  sorts after `1.0.17` and before `1.0.18`. Sparkle stops reading a version at
  the first `-`, so the suffix alone could not order nightlies.
  `scripts/release/nightly.py export` derives both.
- **Where it lands.** The `nightly/` folder of the `OsaurusAI/osaurus-releases`
  Hugging Face dataset: `appcast.xml` (one item, channel `nightly`),
  `Osaurus-<version>.dmg`, `Osaurus-nightly.dmg` (always the newest) and
  `latest.json`. Every versioned DMG is kept for three weeks,
  and the five newest always: **Go Back…** installs the one a person had before
  an update of their chats, for 14 days after it. One commit adds the
  new files and removes old ones, so a cancelled build never leaves a feed
  pointing at a missing DMG. There is no GitHub release; the movable
  `nightly` tag marks the commit of the last published build.
- **Notes.** The changes since the last stable tag. What people need to know
  before they install goes into `docs/NIGHTLY_NOTICE.md`, which comes first
  in the notes of every nightly for as long as the file is there.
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

## DMG artwork

Every DMG (light, full and nightly) is built by
`scripts/build/create_dmgs.sh`, which styles the install window with
`assets/dmg-bg.tiff`. That TIFF holds a 1x and a 2x image and is rendered by
`scripts/design-handoff/build-dmg-background.swift` from the onboarding night
plate and the wordmark:

```bash
swift scripts/design-handoff/build-dmg-background.swift --preview /tmp/dmg-bg@2x.png
```

The output is deterministic, so commit the TIFF whenever the script changes.
The window size and icon positions in `create_dmgs.sh` must match the layout
constants at the top of the script.

To see the real window without a Developer ID, build an unsigned preview from
any built app in a scratch directory, then open it:

```bash
cd "$(mktemp -d)" && VERSION=preview DMG_SKIP_SIGN=1 \
  APP_PATH=/Applications/Osaurus.app bash <repo>/scripts/build/create_dmgs.sh
open build_output/Osaurus-preview.dmg
```

If Finder scripting fails three times, `create_dmgs.sh` ships a plain DMG
with no background and marks the run with a warning annotation.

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
`release` channel, replacing the previous offer. Every Classic install reads
that channel, so every Classic user is offered 1.x, and Sparkle asks before
installing it (`minimumAutoupdateVersion` 1.0.0), even for users who chose
automatic installs. The item carries `sparkle:phasedRolloutInterval` 86400:
Sparkle splits installs into seven groups that see the offer a day apart
after its `pubDate`, and **Check for Updates** skips the wait. The offer's
notes start with `UPGRADE_NOTICE` from `release_lane.py`, which says what
carries over and what changes, then the release's own notes.

`appcast.xml` may hold exactly one 1.x item, and only on the release channel.

## End of Classic support

Classic ended with 0.25.34. The first stable 1.x release after it moved the
offer to the release channel, and `classic` is frozen: no further 0.25.N
tags. Classic's own `release_lane.py` refuses a release-channel 1.x item in
`appcast.xml`, so a Classic tag can no longer publish.
