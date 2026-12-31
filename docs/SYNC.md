# Sync

Osaurus keeps chats in [osaurus-sync](https://github.com/osaurus-ai/osaurus-sync), a Rust core
that stores conversations as signed, end-to-end encrypted event logs and syncs them directly
between a user's devices. It is the only conversation store: there is no second copy that has to
be kept in step.

User-facing operation is in the in-app guide
(`Packages/OsaurusCore/Resources/Guide/guide-sync.md`; Settings → Sharing → Devices, the rail's Devices card, and
Settings → Developer Tools → Sync for the advanced settings). This
document is for developers changing the integration.

## Layout

| Piece | Role |
| --- | --- |
| `Packages/Vendor/OsaurusSync` | The vendored Swift package and xcframework (Git LFS). Update it with `scripts/update-osaurus-sync.sh`. |
| `SyncService` | Owns the one `SyncCore`: open, close, network settings, sleep and wake, core events, the device list. `observeCore(attach:detach:)` hands a consumer the open core after every open or identity replacement and tells it when the core closes; the core consumers below use it instead of their own open and close observers. |
| `SyncConversationStore` | `ConversationStore` backed by the core. `ChatSessionStore` is the facade every caller uses. |
| `SyncConversationMapper` | Session and turn to conversation and message, with app data, tags and blobs. |
| `SyncInboundApplier` | Applies other devices' changes to the sidebar and to open chats. |
| `SyncTurnStreamer` | Streams the reply being generated to other devices. |
| `SyncLegacyImporter` | Copies chats from the read-only `chat-history` database (SQLCipher when storage encryption is on), once, rebuilding chats whose turns were lost from their Memory transcript. |
| `SyncStatusModel`, `SyncSettingsView` | Settings → Devices. |
| `SyncNetworkDirectory` | The relay and discovery servers **Anywhere (Beta)** uses, fetched from `https://osaurus.ai/sync/network.json` (`OSAURUS_SYNC_NETWORK_URL` overrides it with an `https` URL, or `http` on localhost). A launch fetches at each open and network change until one fetch succeeds, at most every 15 minutes. |
| `SyncAgentDirectory` | Publishes this Mac's agents for the user's other devices and reads theirs. |
| `SyncHostRunner` | Runs chats another device asked this Mac to host. |
| `SyncHostedRunMonitor`, `ChatSession+HostedRun` | The caller's side of a hosted chat. |
| `SyncHostedRunContract` | The hosted-run app data records. |
| `SyncServedChats`, `SyncServedChatsContract` | Served chats: delivering owner turns from other devices, publishing and answering owner approvals. |
| `SyncSecretPromptQueue`, `HostedSecretCard` | Secrets a hosted run asks for, answered sealed by the device the user chats on. |
| `SyncAttentionFeed`, `SyncManageFeed`, `SyncDeviceFeedContract` | The iPhone's attention feed and agent management, with each iPhone's answers and requests in its own namespace (`docs/SYNC_MOBILE_CONTRACT.md`). |
| `SyncManageDetail` | The manage conversation's models message and one detail message per agent (system prompt, avatar, tools), with blobs. |
| `SyncRunProgress`, `SyncContextUsage` | `ai.osaurus.run-progress/1` while a synced turn runs, and `ai.osaurus.context-usage/1` after a hosted run. |
| `SyncPhoneDevices` | Names device platforms; keeps the Mac awake while an iPhone is in the account. |
| `LocalNetworkAccess` | Whether macOS lets Osaurus reach the local network: a Bonjour probe on `_osaurus-permission._tcp` (allowed when it sees any instance, denied on `kDNSServiceErr_PolicyDenied`). `SyncStatusModel.localNetwork` runs it when sync opens and while a page shows sync, and `SyncLocalNetworkCallout` shows **Local Network Access Is Off** (Same Network) or **Devices Connect Through Osaurus Servers** (Anywhere). |
| `MobileConnectMigration` | Retires the 6-digit iPhone pairing once an iPhone joins over Sync. |

On disk:

| Path | Contents |
| --- | --- |
| `~/.osaurus/sync/` | The core's data directory: its database and encrypted attachments. |
| `~/.osaurus/sync-local/` | Per-session state that never syncs (`SyncLocalSessionState`): the folder bookmark, tool step logs, turn fields over the app-data cap. Also `legacy-import.json`, the importer's ledger; `host-runs.json`, the host runner's; `served-deliveries.json`, the owner turns from other devices this Mac delivered; and `served-promoted.json`, set once served chats from before they synced were promoted. |
| `~/.osaurus/config/sync.json` | `SyncConfiguration`: `networkEnabled`, `networkMode`, `networkModeChosen`, `hostAgentsForOtherDevices`. |
| `~/.osaurus/config/sync-network.json` | The last good server list from `SyncNetworkDirectory`. |
| `~/.osaurus/file-history/` | File history (`FileChangeJournal`) in its own database (SQLCipher when storage encryption is on). It never syncs: snapshots are of files on this Mac. |
| Keychain service `OsaurusKeychainServices.sync` | The device key, user secret and database key. Under `OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS` a file store in `~/.osaurus/sync-keys/`; unit tests use an in-memory store. |

**Find Devices default.** `networkMode` defaults to Anywhere (`developmentServers` on disk).
Same Network relies on mDNS, which macOS's Local Network privacy drops with only a core log
("error sending mDNS: No route to host"), and an iPhone can't send mDNS at all; Anywhere needs
no permission and still connects directly on one network when access is allowed.
`networkModeChosen` records a pick in **Find Devices** or a **Use Anywhere** button.
`SyncConfigurationStore.load()` brings a file without it forward once
(`SyncConfigurationStore.migrated`): Same Network moves to Anywhere unless
`syncAnywherePromptAsked` is set (the retired `SyncReachabilityPrompt` was shown and the user kept
Same Network), and is written back. A Same Network picked before this build moves too, as it
can't be told from the old default.

## What syncs

`SessionSource.syncsAcrossDevices` is the single routing rule, applied when a session's scope is
created. Chats the user starts (`.chat`, `.imported`) and chats a Mac served for someone else
(`.workspace`, see Served chats) are synced scopes. Everything headless (`.plugin`, `.http`,
`.channel`, `.schedule`, `.watcher`, `.webhook`, `.email`, `.automation`, `.selfSchedule`,
`.delegation`) is a device-local scope: same store, never offered to peers. The sidebar marks
those rows **This Mac only**.

## Data contract

The mapping is specified upstream in `docs/app-data.md`, with fixtures under
`tests/fixtures/app-data/` that are vendored into `Tests/Sync/SyncFixtures` and read by
`SyncAppDataFixtureTests`. Other clients (Windows, iOS) read and write the same shape.

- A session is a conversation. Title, pinned and archived are native fields; the rest of
  `ChatSessionData` is conversation app data under `ai.osaurus.session/1`. Session id, source,
  agent, project and external key are also tags, so lists can filter without decoding app data.
- A turn is one message. Role, content and attachments are native; the rest of `ChatTurnData`
  is message app data under `ai.osaurus.turn/1`. Tool results use the `toolResult` role.
- Timestamps are integer milliseconds and UUIDs are lowercase.
- Values over 16 KiB move into app-data blobs (`{"$blob": i, "size": n}`), fetched on demand. A
  turn's app data is capped at 64 KiB; past that, fields are dropped in the order
  `injectedContextPrefix`, `responsesOutputItems`, `reasoningEncrypted`, `thinking` and kept in
  `sync-local/` on the device that wrote them.
- Keys and tags Osaurus doesn't know are preserved on rewrite. A field another client wrote in a
  shape Osaurus can't decode is dropped on read without losing the rest of the object.
- Synced turns name the Mac's files without the Mac's paths (`SyncHostPaths`), because those
  paths carry the Mac's user name and folder names:
  - A shared artifact or `/screenshot` capture in `sharedArtifacts` syncs with `hostPath: ""`.
    The key stays so older builds still decode the artifact. Id, filename, type, size and
    `contextId` are kept.
  - Share and image tool results (assistant `toolResults` and tool result messages) drop
    `host_path` and `path` from their `---SHARED_ARTIFACT_START---` marker. `context_id` and
    `filename` still name the file.
  - In replies and tool results, paths inside the Osaurus data folder are written relative to
    it: `![fox](file:///generated-images/fox.png)`. `ai.osaurus.turn-detail/1` writes a generated
    image's `link` the same way, so other devices still match it to its blob. While a reply
    streams, text that could still grow into such a path is held back until it can't.
  - This Mac keeps what it replaced in `sync-local/` (`hostPaths`, per turn) and puts it back
    when it reads its own turns, so its cards, previews and model context are unchanged. When
    that record is missing, an artifact still opens if its file is in this Mac's `artifacts/`
    folder.
  - The user's own messages, the model's text outside the data folder and its tool-call
    arguments sync as written. So does the session's working folder (`folderPath`).
  - Old data: turns synced before this change keep their paths in the event log, and the core
    can't rewrite past events. When a chat is next saved, a turn this user wrote gets its app
    data replaced and its reply text edited, so the current copy drops the paths. Tool result
    messages can't be edited and keep theirs, as do turns written under an earlier user key.
    iOSaurus doesn't read any of these paths.

## Writes

Saves are diffs: the store reads the scope's message index, sends new turns, edits changed
ones, and deletes removed ones. A save made from a copy older than what's stored must not undo
another device's work, so the store remembers which turns each session has seen:

- A stored turn this copy never saw arrived from another device; the save keeps it.
- A turn this copy saw that is no longer stored was removed elsewhere; the save doesn't resend it.
- A turn this device removed itself can be added back.

Busy chats (a run in flight or unsaved edits) don't take remote changes until they are idle, so
they never mark turns seen early.

Deleting a device-local chat deletes its scope; deleting a synced chat leaves it, which removes
it from this user's other devices too. A deleted chat is also removed from the legacy database,
and the importer's ledger keeps it from coming back.

## Inbound and streaming

`SyncInboundApplier` subscribes to the conversation list and to each open chat's scope. List
changes are debounced (250 ms) and skip scopes this device wrote in the last 2 s, so a local save
doesn't reload itself. Scope changes authored by this device are ignored the same way, by device
key.

While a reply is being generated, `SyncTurnStreamer` opens a stream on the chat's scope (synced
scopes only, and only when another device exists), pushes text deltas every 150 ms, and finishes
the stream with the final turn when the run ends. The finished stream commits the message under
the stream's id, so the run's own save finds it in the index and doesn't send it again. Other
devices show the text in a read-only bubble ("Replying on …"), lock that chat's composer, and
swap the bubble for the committed message when it arrives. The bubble is never saved. If the
message hasn't arrived 10 s after the stream finished, the bubble goes, unless the writing device
is still connected: then it waits up to 2 minutes, since a slow link is still delivering it.

Messages still in the outbox show "Waiting to reach your other devices" under the composer.

## Migration

On first launch with sync, `SyncLegacyImporter` copies every session from the SQLCipher
`chat-history` database in batches of 20, newest first, and records each imported id in
`sync-local/legacy-import.json`. It is resumable and idempotent: a session already in the store
or in the ledger is skipped, so a chat deleted after import stays deleted. The importer waits for
the storage key if it isn't available yet. Settings → Devices shows progress under **Earlier Chats**.

`ChatHistoryDatabase` is now a read-only import source. Nothing writes chats to it: it keeps its
migrations so an old file still opens, the reads the importer and file history need, and delete,
so deleting a chat also removes its old copy. The file is otherwise left as it was, as a backup.

A session with no turn rows (lost to #1737) is rebuilt at import from its Memory transcript.
The importer opens Memory only when such a session exists and Memory's database file does. If
Memory can't open, those sessions wait and the import finishes on a later launch. A session with
no transcript either is skipped. Ledger version 2 added this: a ledger finished by an earlier
build re-checks only the sessions it skipped as empty. Loading a chat no longer queries Memory.

The plaintext backup (Privacy & Security → Data & Storage) exports each conversation with
`exportConversation` into `conversations/` alongside the databases.

## Failures

An open failure is recorded as a `sync` store issue ("Synced conversations") in
`PersistenceHealth`, so the storage recovery UI shows it. Retry reopens the core. A launch open
that fails for a reason that can clear by itself (`isTransientOpenFailure`: a locked Keychain,
another copy still holding the database, the disk, the network) retries after 5 s, 30 s, 2 min
and 10 min. Sync has no Reset there (`Store.offersReset`): its open errors are a lost or replaced
key (`keyStore`, including the core's stop after five set-asides in a row), a newer build's data
(`newerDatabase`) or a database being moved to a new key (`corrupt`), and a reset would delete its
Keychain items and every database waiting in `locked/`. Each shows what happened and Retry, and
the data directory stays as it is: unlock or restore the Keychain, update Osaurus, or contact
support. The only reset is Developer Tools → Sync → **Remove chats from this Mac**, on an open
core, behind a confirmation that says chats waiting for a recovery phrase go too. Sign-out holds
the open lock throughout, so no other open lands between it and the fresh core. Settings →
Devices shows the failure too.

The core syncs again on every network change while online (Wi-Fi to Ethernet, a VPN, a hotspot),
not only when the network comes back.
`SyncError+Osaurus.swift` maps error codes to user copy, including a database from a newer build
and a damaged one; logs use `logDetail`.

Core events surface as toasts from `SyncStatusModel`: a paired device, an incompatible peer, this
Mac being revoked, and chats waiting for their recovery phrase.

**Set-aside databases.** When the key store loses the database key, the core sets the database
aside in `locked/<ms>/` and opens a fresh one. `SyncStatusModel.waitingDatabases` reads
`lockedDatabases()` (those not yet `phraseTried`), and the Devices page's recovery notice says how
many were set aside and when, with **Enter phrase** and **I Don't Have the Phrase**. The second
calls `dismissLockedDatabases()`: the prompt stops, nothing is deleted, and every phrase entered
later is still tried on them. Osaurus doesn't prompt again on its own for `recoveryAvailable`.

## Removing a device

The Devices page has one **Remove Device…** in each other device's ⋯ menu. Which confirmation it
shows depends on the account's version (`accountVersion()`), not on the app's version, and once
confirmed it asks for Touch ID or the login password (`SyncAccountActions.remove`).

**Account version 2** (device grants). A plain confirm, **Remove <device name>?**, "It stops
receiving your chats. It keeps the chats it already has.", with **Remove** (the
default, destructive) and **Cancel**. Remove calls `removeDevices`: each removed device's grant is
revoked in every synced conversation and the conversations' keys rotate once. The recovery
phrase, the user key and the wallet link (`walletLinked`, `walletUserKey`) don't change, so there
is no new phrase to write down; `revokeAndRotate` is never called, and the core refuses it on
version 2.

- **Removing an admin device** (a Mac or PC) that added devices lists them
  (`devicesAddedBy`), newest first with the date each was added, none ticked, and the message
  adds "If you no longer control this device, also remove anything it added that you don't
  recognise." Ticked devices go in the same `removeDevices` call; the others stay, granted again
  by this Mac. With nothing added, there is no list.
- **The removed device keeps what it has.** It stops syncing when it hears of the removal and
  nothing on it is deleted. A device on an earlier 0.2.0 beta core still deletes its synced chats.
- **This Mac removed.** See [Account version 2 → This Mac removed](#this-mac-removed).

**Account version 1.** The confirmation offers two choices, unchanged until the version 1 path
is deleted (phase 5 of the device grants migration):

- **Remove and Change Phrase**, the default (`revokeAndRotate`). It replaces the account
  identity, so the old secret no longer admits anyone. Other devices pick up the new identity
  the next time they connect, and a wallet-linked account gets its own phrase again.
- **Remove Only** (`revokeDevice`), for a device that was wiped. Other devices turn away its
  sessions, so nothing new reaches it and nothing it writes afterwards arrives. It still holds
  the account secret, so it isn't enough for a device someone else may be holding.

What a device wrote before it was removed can still reach this Mac through another device.
The Mac's iPhone feeds are written to limit that: management requests and attention answers
older than 24 hours are ignored, an answer only settles an item that is still pending, and a
secret answer only opens for the prompt that is still waiting.

Showing the recovery phrase or a pairing code, restoring from a phrase, switching to the Osaurus
recovery phrase and signing out ask for Touch ID or the login password too
(`CredentialReveal.confirmOwner`). A Mac with no login password skips the prompt.

## Account version 2

On version 2 (device grants) each device holds its own grant instead of the shared user secret,
the recovery phrase is the account root and no device keeps it once the user saved it, and only
the account's main device (the admin of its account log) adds devices. Every screen picks its version
from `accountVersion()`, read when the screen opens, never from the app's version.
`SyncAccountModel` holds what the Devices page shows about it; `SyncAddDevice` is the pairing
state machine; `SyncVersion2` holds the switch, the upgrade card's rules and the root.

The page marks one device **Main Device**: `SyncAccountModel.mainDevice`, which is `admin` in the
core's `accountStatus()`, read again on `accountStatusChanged` and `accountConflictChanged`. It is
never worked out from `Device.role`, since more than one device can hold an admin role, and no device
is marked while the core names none. A Mac in the account that isn't the main device gets "This Mac Is
a Member" (`SyncVersion2.isMember`). Rows don't show a role.

**Conflict.** While `accountStatus().inConflict`, the page says the devices don't agree on the account
and shows each list in `branches` (`SyncVersion2.conflictLists`): its devices, its main device and the
device that wrote it. No device is marked **Main Device**, and Add Device and Remove Device are off. A
toast says so when a conflict starts (`accountConflictChanged`). **Keep This List…** ends it
(`SyncConflictEnd`, the core's `keepList`): the page says which device becomes the main one and which are
out, checks the owner, then asks for the recovery phrase. The core says which lists this Mac can keep
(`canKeep`) and whether any can be (`conflictCanEnd`). Nothing is tried again by itself: when the lists
changed since they were shown, the user looks again. Moving to a new account is offered in every case.

**Starting over** (`SyncStartOverNotice`, `SyncAccountModel.startOver`). An account made with an
earlier beta of version 2 has no account log (`accountStatus().needsReset`): nothing syncs, no device
can be added, and every chat stays readable. The page says so and offers **Start Over…**, which asks,
checks the owner and calls the core's `startOver()`. This Mac then has a new identity in no account and
its own recovery phrase, shown as after leaving a removed account. Chats that synced stay as read-only
archives. Nothing starts over by itself, and each device does it on its own. While a recovery phrase
would unlock chats here (`recoveryAvailable`), the page asks for that first and has no button. The same
card, less urgent, covers adding this Mac to an account when that was cut off (`pairingUnfinished`):
add it again first, and start over only if that keeps failing.

### The switch

No build offers the upgrade for now (`SyncVersion2.offeredByDefault`). Nightly builds did until
osaurus-sync 0.2.0-beta.10; accounts upgraded then stay on version 2 and work as before.
Developer Tools → Sync → Account → **Offer Account Version 2** overrides it either way
(`SyncConfiguration.offersAccountVersion2`, absent from `sync.json` unless set). With the switch
off, a version 1 account looks exactly as before: no card, the version 1 Add Device and Remove
Device. The core is opened with the same answer (`allowVersion2`, and again when the setting changes): off,
this Mac can't upgrade or join an account on version 2 (`version2Off`), and the account's other
devices list it among what holds up their upgrade. The account moves to version 2 only when the user
chooses **Upgrade** on the card (`SyncAccountModel.upgrade`), never when the switch turns on. An
account another device already upgraded is version 2 on every build, and a Mac holding an
unsaved new phrase shows it whatever the switch says, unless the account is from an earlier beta and
this Mac has to start over.

Version 2 has osaurus-sync 0.2.0-beta.2's accepted limitations (its
changelog and upstream `docs/security/device-grants.md`). The main one: the removal fix
(osaurus-sync #41, open point 15) comes in a later beta, so a removal reaches a device only through a synced
conversation the remover has received, and on an account with no synced conversation it
reaches no other device. Upstream still recommends an external review of the PAKE pairing.

### Rollout and older devices

The upgrade is one-way, so what matters is which devices can still join or sync afterwards.

- **Version 1 accounts are unchanged.** A Mac on osaurus-sync 0.2.0-beta.7 keeps a version 1
  account's pairing (`osaurus-pair:2:`) and sync as before, including with Macs on
  0.1.0-beta.11 (Osaurus 1.0.21 and earlier).
- **Older devices block the upgrade, they aren't cut off by it.** `upgradeBlockers()` lists every
  device of the account that hasn't said hello on `osaurus/sync/2`, which only 0.2.0 cores do:
  Macs on 1.0.21 or earlier, iPhone builds before osaurus-sync 0.2.0 (TestFlight 1.0 (17) and
  1.0 (18) among them), the Windows app until it ships 0.2.0. The core refuses the upgrade while any is listed. A device unseen
  for 30 days gets **Remove…**; removing it is what cuts it off, and it can join again only
  with a build that joins version 2 accounts.
- **Joining after the upgrade takes a version 2 build.** An upgraded account's Add Device shows
  only `osaurus-pair:4:` codes. An iPhone build that turns those down (iOSaurus before it
  enabled version 2 in App Store builds), can't read them (TestFlight 1.0 (17) and 1.0 (18),
  on cores beta.7 and beta.11) or has no Sync (App Store 1.0(11)) can't be added, nor can a
  reinstalled or reset iPhone on such a build. A Mac on 1.0.21 or earlier can't either.
- **Ship order.** The iPhone build that joins version 2 accounts has to be live on the App
  Store before a Mac release offers the upgrade, and Mac release builds don't offer it until
  osaurus-sync #41 ships. Release notes say the upgrade can't be undone,
  to update the iPhone first, and not to go back to an earlier build.
- **Beta, and no going back.** The upgrade card, its confirmation and the iPhone's version 2
  screens label account version 2 Beta. Release notes for every build that offers the upgrade
  carry the line "Do not go back to an earlier build after upgrading.", and so does the in-app
  guide (`guide-sync.md`, Account security upgrade).

### Upgrade

On a version 1 account with the switch on, the Devices page shows **Upgrade Account Security
(Beta)** (`SyncUpgradeCard`); its confirmation says account version 2 is in beta.

- **Blockers.** While `upgradeBlockers()` lists devices, the card is **Update Osaurus on These
  Devices First**, one row per device with when it was last seen. A device never seen, or not
  seen for 30 days (decision 5's deadline), gets **Remove…**, which runs the usual version 1
  Remove Device. The upgrade stays unavailable until the list is empty.
- **The root.** `upgradeAccount(rootEntropy:)` gets 32 bytes from the wallet master key:
  HKDF-SHA256, no salt, info `osaurus-sync/root/v2` (`SyncWalletLink.rootEntropy`), read once
  with Touch ID. Never from the version 1 user secret, which every version 1 device holds. On a
  Mac with no wallet the root is 32 random bytes after the usual owner check, and only the new
  phrase restores the account. A cancelled Touch ID prompt stops the upgrade; it never falls back
  to random.
- **The wallet link.** A wallet root keeps the link: `walletUserKey` becomes the new root's user
  key, so the Osaurus recovery phrase restores sync too. On version 2, `SyncWalletLink.link`
  only accepts the root the wallet derives (a restored backup waiting for its phrase recovers
  with it); any other root throws `LinkError.differentRoot`. Other Macs lose their link when the
  new root reaches them, since it changes their user key; **Use My Osaurus Recovery Phrase**
  links them again.
- **The phrase.** After the upgrade the card becomes **Write Down Your New Recovery Phrase** with
  the 24 words. **I Saved It** stays disabled until the user ticks "I wrote down all 24 words",
  then calls `confirmPhraseSaved()`. Until then this Mac holds the root: after a relaunch the
  card comes back with **Show Phrase**, behind the owner check. The core can't change the phrase of a
  version 2 account yet (`rotateRoot` always fails), so nothing offers it.
- **Failures.** A device that showed up between the list and the upgrade gets "A device still
  needs the latest Osaurus"; anything else is the core's error. An upgrade interrupted between
  key writes is finished or undone by the core when it opens next.

### Add Device

**What the QR code shows** (`PhonePairingLink.qrText`, osaurus #3763). A version 1 offer
(`osaurus-pair:2:`, the version 1 Devices page and onboarding) is the raw payload: iPhone builds
before iOSaurus #23 (TestFlight 1.0 (17)) read only text that starts with `osaurus-pair:` and
silently ignore the https link, so Osaurus 1.0.21's link left them with no way to pair. A
version 2 offer (`osaurus-pair:4:`) is the https link: only iPhone builds that read the link can
join a version 2 account, and the Camera opens the app with it. Without a camera that scans, the
iPhone's **Enter Link from Mac** takes the raw payload (version 2: the sheet's pairing link;
version 1: **Adding a Mac?** → **Show Pairing Link**), and on version 2 the typed code works on
the same network.

**Address hints.** The version 2 link also says where this Mac listens
(`PhonePairingLink.AddressHints`): `a=<ip:port>` for at most two IPv4 addresses of the core's
endpoint on `en` interfaces (from `localAddress()`, without VPN, bridge or link-local ones) and
`r=<relay url>` for its home relay, in the query, before the `#payload`
(`docs/SYNC_MOBILE_CONTRACT.md` §1). The device that scans it calls `addPeerAddress` first, so
the dial needn't wait on mDNS or the discovery server; `SyncStatusModel.join(link:)` does the same
on a Mac. The link is about 210 bytes, a 57-module QR code at M. The sheet's pairing link to
copy is the same link. The text under the code says to update Osaurus on the iPhone if nothing
happens on scan: iPhone builds before 1.1 ignore the link.

On version 2 **Add Device** opens `SyncAddDeviceSheet` instead of the version 1 sheet, after the
owner check. The app doesn't work out whether this Mac may add devices: it asks for an offer, and
when the core refuses with `permissionDenied` the sheet says "This Mac can't add devices" and to
use the account's main device (`SyncAddDevice.Screen.notMainDevice`). The screens follow the core's client guide ("Pairing into a version 2
account"):

- **Offer.** `pairingOffer(ttlMs: 120_000)`. The QR code (`PhonePairingLink.qrText`: the
  `osaurus-pair:4:` payload as `https://osaurus.ai/pair#…`, which the iPhone's Camera opens in
  the app), the typed code grouped "123 456", "Scan this code with the new device. Or,
  on the same network, choose <this Mac's name> on it and type these digits.", a two-minute
  countdown, and the payload
  to paste on another Mac or in an iPhone's **Enter Link from Mac**. This Mac never shows the new device's digits. Cancel or closing the
  sheet calls `cancelPairing()`.
- **Approval** (`pairingApproval`). "Add <name>?" with its platform icon. There is no role to
  pick: every device joins as a member, whatever `role` the event suggests. On the QR route a field asks for the six digits shown on the new device; on the
  typed-code route the sheet warns "Only add it if it's the device in front of you" instead.
  The field takes digits from a localized number pad as typed (Arabic-Indic, Persian, Devanagari,
  fullwidth and the other scripts the core reads, `SyncAddDevice.isPairingDigit`) and drops
  anything else. **Add** calls `approvePairing(device:digits:role: .member)` once and is disabled while
  it runs, then shows "Waiting for <name>" until `paired`. **Decline** calls `rejectPairing`,
  which closes the offer.
- **Errors.** `approvePairing` throwing `invalidInput` with fewer than six digits keeps the screen
  and asks for them (no attempt used). With six digits, or none asked for, it means the device was
  already approved: the first approval stands, so the sheet shows "Waiting for
  <name>". `pairing` closes the screen. Every `pairingFailed` on this side ended an
  attempt: the sheet goes back to the codes with the guide's words for the reason and the
  attempts left of five. `pairingOfferClosed` closes the sheet with its reason (too many attempts,
  expired, declined) and **Show New Code**; "a device was paired" is ignored after `paired`.
  `SyncAddDevice.message(for:)` has the whole table. A typed code works only on the local
  network itself: the core refuses it over cellular, VPNs, tunnels and overlays, and whenever it
  can't tell the interface. The new device hears it; if the path changed mid-attempt this Mac does
  too, and the sheet says "Typed codes work only on the same network, not over a VPN. Scan the QR
  code instead." The QR code works over any network. A beta.1 device still joins over the QR code:
  this Mac's user types the digits it shows.
- **This Mac joining.** The version 1 sheet's paste field still joins. For an `osaurus-pair:4:`
  link the number screen reads "Type these digits on <name>" with **Join <name>** and Cancel,
  since the other device shows no number, and keeps the digits up after joining. This Mac can't
  yet pick a device nearby and type its code (route B as the new device).

### Devices a removed device added

- **Devices a removed device still vouches for.** `removeDevices` re-grants, as this Mac, only the
  devices a removed admin added that have no other chain. A device
  still in the account whose `addedBy` is a removed device (`SyncVersion2.notRegranted`) kept
  another chain's role, which may be lower than the one it had, or may miss new chats. On the main
  device the Devices page names these devices in **Check Devices Added by a Removed Device**, with
  **Remove <name>** for each (the usual Remove Device) and a close button that hides it for those
  devices (`sync.notRegrantedDismissed`). The core gives neither the new role nor a way to raise
  it, so the answer is to remove the device and add it again after reinstalling Osaurus on it.

### Removing and leaving

Only the account's main device removes devices, so on version 2 **Remove Device…** shows only while the core
names this Mac as that one (`SyncAccountModel.isMainDevice`). `removeDevices` returns the chats it couldn't take
the device out of, normally none. The Devices page then names them (`SyncChatsNotReachedNotice`).

**Leave Account…**, in this Mac's own ⋯ menu, and **Sign Out and Keep Chats** in Developer Tools → Sync both run
`SyncAccountModel.leaveAccount`, after a confirm and the owner check:

1. `leaveAccount()`, then `syncNow()`. The core refuses it with `mainDeviceCantLeave` on the main device of an
   account with other devices, and nothing changes.
2. Up to 10 seconds for `leavePending()` to reach 0, which means another device has it.
3. `signOut(keepConversations: true)`, whether or not one has. The new identity goes on telling the account, and
   the card with the new phrase says that the others list this Mac until then.

A Mac cut off between 1 and 3 shows **This Mac Hasn't Finished Leaving**, with the button that does 3.
**Sign Out and Remove Chats** isn't shown on version 2.

### Moving to a new account

**Move to a New Account…** (this Mac's own ⋯ menu, and Developer Tools → Sync) is for a phrase somebody else may
have, or an account that can't be put right. It works in any state of a version 2 account. `SyncMoveSheet` says what
happens to this Mac's chats, the other devices and the phrase, and that this Mac can only join an account where the
build doesn't offer account version 2. Then:

1. The owner check, and `moveToNewAccount(withoutMain: false)`.
2. On `mainDeviceCantLeave` nothing has changed. The sheet says what the others lose without their main device, and only
   **Move Anyway** passes `true`.
3. This Mac opens as a new device in no account, with its chats and a new phrase to write down. The old account isn't
   told. `leftAccounts()` lists it from then on.
4. The Devices page says **This Mac Is in No Account**, with **Start New Account…** where version 2 is offered
   (`upgradeAccount` with this Mac alone) and **Add This Mac…** (`SyncVersion2.Card.newAccount`).

Once this Mac has left a version 2 account, every account it starts gets a random root, also with an Osaurus wallet
(`SyncVersion2.rootEntropy(for:masterKey:)`): the wallet derives the same root each time, so the new account would
have the old one's phrase. The wallet link is cleared, and the phrase step says that only the new words restore it.

While a recovery phrase would unlock chats on this Mac, the sheet asks for that first: the core refuses the move.

### Moving chats into the new account

Chats kept from a left account can only be read (`fromLeftAccount`). `SyncMoveModel` reads `moveStatus()` at launch,
on `moveStatusChanged` and when the devices change, and the Devices page shows `SyncMoveChatsNotice` once this Mac is
in an account again, or while devices may still be in the old one. `SyncMoveChatsSheet` lists each chat with its state
and what can be done with it. Nothing moves by itself, and one chat moves at a time, off the main thread.

- `moveChat` is first called with nothing agreed to. What the core answers with becomes a question
  (`SyncMoveQuestion`) with its counts: files that stay out, messages this Mac can't read, copies that differ, who
  else would read it. Only the options that question names are added to the next call, and each answer can bring
  another question.
- **Move All** takes only the chats that are ready with nobody else in them, and leaves the ones with a question.
- A chat waiting for the main device or for the other copy to arrive says so. Neither is a failure.
- A chat still in this account is taken up again with **Continue Here** (`resumeChat`). What was written here meanwhile
  is listed (`unsent`) and either all sent or dropped for good.
- **Take Off List** calls `dismissOldDevice`.

A moved chat keeps its `session` tag, so it stays the same chat in the sidebar and in open windows:
`SyncConversationStore.forget(scope:)` returns nil when the chat goes on in another conversation, and
`SyncInboundApplier` subscribes an open one again. When another device moved it, this Mac has both conversations for a
while. The one in the account is shown, and this Mac's copy stays in the list of chats to move. A message somebody else
wrote says "Moved. Originally from …" (`ChatTurnData.movedFrom`), which is a label and never its author.

Leaving gives this Mac another device key, and `hostDevice` and `servedBy` name Macs by theirs. `SyncDeviceKeys` knows
the keys this Mac had (`leftAccounts()`), so its own chats don't look like another Mac's, and once a chat has moved it
writes the present key on it, so that this Mac runs it again and iPhones list it under this Mac.

### Making this Mac the main device

**Make This Mac the Main Device…** (this Mac's ⋯ menu, and wherever only that helps) is for a lost main device, or an
account whose devices aren't all the user's. `SyncRecoverySheet` works on `SyncRecovery`, a copy of
`checkpointOptions()`:

1. What happened: the main device is lost, or it's a change of main device. After a loss only this Mac is ticked among
   the devices, and the user ticks the others one by one.
2. What the devices left out did in the chats: people they let in or took out, chats they took the account out of.
   Nobody is ticked. **Choose Everyone From …** ticks what one device let in.
3. The owner check and the recovery phrase, for the one `makeMainDevice` call. A wrong phrase changes nothing.
4. The chats that stay as they were, by name.

`optionsChanged` starts the sheet over with what is new; the app never repeats the call by itself. On every other device
`SyncAccountModel.alarm` shows who became the main device, as a dialog at once and at each start, until **It Was Me**
(`acknowledgeCheckpoint`). **It Wasn't Me…** opens the move to a new account.

### Notices about the account's devices

`SyncAccountNotices` turns `accountStatus()` into cards on the Devices page. A removal the account's list never saw offers
**Remove Again** only when the core says that the main device made it (`author_admin`), and only on the main device;
otherwise it is a notice to dismiss. A device that a removed one may have let in is a question for the main device. A
device the list doesn't have, and this Mac running from an older copy of the account, are notices without a button
that changes anything.

### The recovery phrase, asked again

`SyncOldPhrase` handles the phrase for chats the core set aside (`lockedDatabases()`) when their key was lost. An Osaurus
wallet's phrase is taken for the account it made. When the phrase turns out to be the root of a version 2 account
(`startOverFromPhrase`), nothing is changed: a question says what it opens and what that costs, and only then does
`openOldChats` run. A Mac that was signed out is `SyncWayBack`'s (below).

### Chats to finish after a recovery

A chat that reaches the main device only after a recovery can still have a device that was left out, or miss one that
stayed. `SyncFinishChats` reads `conversationsToFinish()` with the account and a few seconds after a new chat comes in, on
the main device only. The Devices page names the chats and who is in them, and **Enter Recovery Phrase…** calls
`finishConversations`. What comes back stays as it was, and is named.

### An update is needed

- **The chats are from a newer version** (`SyncStatusModel.openNeedsUpdate`: `newerDatabase`, `incompatibleVersion`, and
  `corrupt` after a newer build). The sidebar and the Devices page offer the update, and nothing offers a reset.
- **A device doesn't fully sync with this version** (`incompatiblePeer`, once per device until the app starts again). One
  toast names all of them (`SyncUpdateNotice`), and the last page of a recovery names them again: until they update, they
  don't take in which devices are out.

### This Mac removed

When another device removes this Mac, the core delivers `selfRevoked`, stops syncing and keeps
everything it holds, read-only: the same on version 1 and version 2 accounts. A toast says "This
Mac was removed from your devices", and the Devices page says so until the Mac leaves the account.

A signed-out version 1 Mac asks **Did You Remove This Mac?** on the Devices page and in Developer
Tools → Sync (`SyncWayBackNotice`, words and phrase in `SyncWayBack`). **Restore From Phrase…** and
**Pair Again…** bring it back with its chats (osaurus-sync 0.2.0-beta.10), unless one of the account's
own devices removed it. The core doesn't say which it is beforehand:

- It takes the phrase either way, so `SyncStatusModel.recover` reads this Mac's own row afterwards.
  Still removed, the notice turns into **Your Account Removed This Mac**, the only one that names
  **Sign Out and Remove Chats**. Any other account's phrase is refused and changes nothing.
- It never answers a pairing on a Mac its own account removed, so a join that times out says that too
  (`unansweredMessage`). **Add Device** opens the same join sheet there, since nobody can join a
  signed-out Mac.
- A Mac that never synced with the account's devices isn't found by the phrase alone and has to be
  paired as well.

On version 2 (`SyncAccountModel.isRemoved`, from this Mac's own entry in `devices()`):

- Chats show without a way to write: `ComposerLock.removedFromAccount` disables the composer and
  points to Devices, and renaming, pinning, archiving or moving a chat says why it can't
  (`ChatSessionsManager.refusesChanges`). The core refuses every write until the Mac leaves.
- **Leave and Keep Chats…** (`SyncRemovedNotice`, on the Devices page and in Developer Tools →
  Sync) says what it does, checks the owner and calls `signOut(keepConversations: true)`
  (`SyncAccountModel.leaveAfterRemoval`). Nothing is sent to the account. The Mac gets a new device
  key, belongs to no account, forgets the wallet link and shows its own recovery phrase
  (`SyncPhraseAfterLeaving`). To sync again, add it from the account's main device.
- Chats that synced, and chats started here while in the account, stay as archives
  (`Conversation.readOnly`, `ChatSessionData.isReadOnlyArchive`): read and deleted, never written,
  with no input card (`ComposerLock.keptFromLeftAccount`). They stay archives after pairing into the
  same account again. Chats from before this Mac joined that never synced stay writable, and on a Mac
  that joined as an admin so do the ones started while in the account and never synced. The core
  never syncs a chat with `Conversation.fromLeftAccount`, so saving one doesn't try to.

### Push

`pushSendRequest` makes the `/v2/send` form on a version 2 account. Every sender reads the path
with `SyncWorkflowPush.sendPath(core)` just before it builds the body, so the two agree. Grants
an iPhone made before the account moved get 403 from `/v2/send` and are dropped like any refused
grant; the iPhone makes new ones when its identity changes. The Mac makes no grants and no
revoke requests.

## Devices that can use this Mac

Syncing chats and steering a Mac are different rights. Each Mac keeps its own list of the devices
that may ask it to run an agent (hosted runs), answer its tool approvals, answer its secret
prompts and send it management requests (`SyncControlList`, `SyncControlStore`, in
`config/sync-control.json`). The list never
syncs. This Mac itself is always allowed.

- **Hosted runs.** `SyncHostRunner` declines a request from a device off the list with the usual
  `host_declined` reply, which tells the user to turn on **Can Use This Mac** for that device.
- **Answers.** Run control (Stop), approval answers and secret prompt answers
  (`SyncHostedRunContract.readFromAllowedDevice`), served-chat owner approval answers and
  attention answers count only from a device on the list.
- **Management requests** (`SyncManageFeed.sources`) count only from a device on the list, read
  from that device's own namespace and signed by it. The shared request list older iPhone builds
  wrote isn't read. One of the user's current devices off the list gets the same `host_declined`
  answer as a hosted run for each request, in its own result namespace, and nothing runs; a
  request refused this way stays refused after the device is let in.
- **Seeding.** The first device list a build with the list sees (`SyncService.refreshDevices`)
  seeds it with every current device, so nothing that worked stops. A Mac that hasn't loaded
  its device list yet saves nothing.
- **New devices.** A device this Mac pairs is added once the pairing number is confirmed (the
  core's `paired` event). A device that joined through another Mac stays off here until the
  user turns on **Can Use This Mac** in its ⋯ menu on the Devices page, where a device off the
  list reads **Can't use this Mac**. Asking on this Mac the first time such a device makes a
  request isn't built yet.
- **Not covered.** Owner turns in served chats still take any current device of the account.

### What a phone can't do alone

On top of the list, two management requests depend on the role of the device that signed them (`SyncRequester`, from
the account's device list: Admin or Member on version 2; version 1 has no roles and every device
counts as an Admin here). A device that isn't a current one (removed, or still waiting for
approval) counts as neither and is refused.

- **Privacy protections** (`setPrivacy`, `SyncPrivacySettings`). Turning the Privacy Filter or
  encrypted chats on, or Skip Code Blocks off, is done at once from any device. Turning one off
  never is: from an Admin device the request answers `confirm_on_mac` and this Mac asks the person
  there ("<device> wants to turn off the Privacy Filter"; **Turn Off** / **Don't Allow**). Once
  allowed, and only if the device may still ask, the change is made and a warning toast says
  "<device> turned off the Privacy Filter". A Member device is answered `admin_required` and this
  Mac isn't asked. A newer request from the same device replaces an unanswered one.
- **Folders** (`listMacFolder`, `SyncMacFolders`). The phone can list only Desktop, Documents and
  Downloads and what's in them, at most 2,000 entries of a folder, read on a queue two at a time.
  Without Full Disk Access, the first read of one of them raises macOS's prompt. An Admin device
  may raise it; a Member device's first ask makes this Mac ask "Let <device> open your Downloads
  folder?" first, answering the phone `waiting_for_permission` until the person allows it. **Don't
  Allow** answers that device's asks for that place `not_permitted` for ten minutes. A place that
  has opened once on this Mac (kept across launches) doesn't prompt again, so it doesn't ask.

Both questions use `SyncMacConfirmation`: a themed alert in the focused chat window, else over
other apps, one per device and request. They never sync to the phone.

## What the core guarantees

The app relies on these properties of osaurus-sync 0.1.0-beta.6 (upstream
`docs/threat-model.md`, `sync/engine.rs`, `auth.rs`) instead of checking them again:

- **Revoked devices.** Conversation app data and tags are Loro updates, which are control-layer
  events. A revocation's cutoff, the newest event the revoking device had seen from the revoked
  one, rejects anything later from it, whichever device relays it. A removed device can't publish
  new requests or answers. What the revoking device had already seen stays applied; the 24-hour
  and pending-only rules above cover that.
- **Pairing offers.** One offer is open at a time. The code is 12 characters from a 32-character
  alphabet (60 bits). The offer admits one device and closes, closes after five wrong attempts,
  and expires after `pairingTTL` (5 minutes). Both sides prove the code with a keyed BLAKE3 hash
  over both device keys, so a device that doesn't know the code can't answer a typed one. It isn't
  a PAKE.
- **Pairing failures.** `PairingFailed` carries the core's reason: `invalid or expired code` from
  the host, or a proof or grant mismatch on the joiner. `pairWithOffer` returns once it connects;
  a host that never answers sends nothing, so the app times the join out itself.
- **Sign out, keeping conversations.** The device key stays. The user identity is replaced, the
  other devices are revoked here, and every conversation this device owned becomes device-local,
  the Mac's own feeds (agent directory, attention, management) included. Feed lookups ask for
  synced conversations only, so pairing again creates new synced feeds.
- **Servers.** The relays are Osaurus's project on number0's Iroh Services, at
  `edag1kfpk3whvwgcf.{use1,usw1,euc1,aps1}.relay.iroh-svc.com`, and Osaurus runs the discovery
  server at `dns.sync.osaurus.ai` on a VM with DNS on port 53 (upstream `docs/deployment.md`,
  "The Osaurus deployment"). They are this Mac's bundled default, and the iPhone and Windows
  apps ship the same list. Devices on different discovery servers can't find each other over the
  internet (they still sync on one network). Osaurus 1.0.0 and 1.0.1 bundled number0's servers,
  so they move only when `osaurus.ai/sync/network.json` publishes the Osaurus list. Publish it
  before or with the build that changes the default.
- **Moving relays.** Builds up to this one bundled the Fly.io relays at `relay-us`, `relay-eu`
  and `relay-ap.sync.osaurus.ai`, which lost UDP replies, so fewer connections went direct. The
  published list carries both sets until installed builds have opened with it, then only the
  Iroh Services ones. A device reaches a peer through the peer's home relay even when that relay
  isn't in its own list, so mixed lists keep syncing.

From osaurus-sync 0.1.0-beta.6:

- **Pairing confirmation.** After the code checks out, both devices show the same six digits
  (`pairingConfirmation`) next to the other device's name, and the account is handed over only
  after the user confirms on both (`confirmPairing`). "They're Different" calls `rejectPairing`.
  On the Mac showing the code, a new device that leaves before confirming puts the code back on
  screen, since the core keeps the offer open. A confirmation that arrives with no pairing in
  progress is ignored, which hands over nothing. A beta.6 Mac doesn't add a device running an
  older core, so the iPhone and Windows apps must ship beta.6 before pairing with this build.
  Links are `osaurus-pair:2:`. A `:1:` link from a Mac before beta.6 is refused from 0.2.0-beta.1
  on (see below).
- **Signed app data.** Conversation app data reports the device that signed each value.
  `SyncHostedRunContract.readFromAllowedDevice` reads run control (Stop), tool approval answers
  and secret prompt answers only when the signer is this Mac or a current device on this Mac's
  list (see Devices that can use this Mac). Per-device namespaces (attention answers, manage
  requests, served-chat answers) drop a value signed by any device other than the one the
  namespace names. The checks read a `SignatureState` (`unsigned`, `invalid`, `signed`):
  `invalid` never counts, and `unsigned` still does, since older builds don't sign, except for
  the answers 0.2.0-beta.7 refuses unsigned (below).
  `SyncHostedRunContract.signatureState(of:)` is the one place that maps the binding's
  `AppDataEntry.signature` to it (nil on entries an app builds, which reads as unsigned). A value
  a beta.5-or-older device writes over a signed one keeps the old signature and is ignored as
  invalid. Unsigned doesn't
  prove an old writer, since any member device can delete a signature. From 0.2.0-beta.7 Stop,
  tool approval answers, secret prompt answers, attention answers, served-chat answers and
  management requests are refused unsigned.
- **Live state** (`setLiveState`) isn't used yet. Run progress is still stored app data, so the
  iPhone app reads it unchanged. Moving progress to live state needs the iPhone app to read it
  first, since devices before beta.6 neither send nor receive it.

From osaurus-sync 0.1.0-beta.10:

- **Metrics.** The published list may carry `irohServicesApiKey` and `metricsIntervalSecs`
  (at least 60). With Anywhere on and **Share Anonymous Usage Data** granted, the core reports
  connection counts (direct or relayed, dial times, sync counters; no names, scope ids or
  content) to Osaurus's Iroh Services project; upstream `docs/deployment.md`, "Metrics".
  Changing the consent reopens the core. A key the core rejects (`invalidInput`) opens it again
  without metrics, so a bad published value can't stop sync. The iPhone and Windows apps read
  the same fields under their own usage-analytics consent, applied at their next open.

From osaurus-sync 0.2.0-beta.1:

- **Old pairing links are refused.** An `osaurus-pair:1:` link, from a Mac before beta.6, fails
  in `pairWithOffer` with `invalidInput` and a reason asking to update that Mac, instead of
  pairing without the confirmation number. Anyone who saw such a link could have answered in
  that Mac's place.
- **Account version 2 is in the core, switched off.** No account moves to it until the app calls
  `upgradeAccount`. The app offers that behind a switch (see Account version
  2 → The switch). Every version 2 screen is picked by `accountVersion()`, so version 1 accounts
  keep the old ones.
- **Going back to an older build.** The core's store version is now 8. An older Osaurus refuses
  the data with `newerDatabase`, or with `corrupt` if this build stopped while moving the
  database to a new key. The data is intact in both cases. Osaurus never resets sync on its own:
  Stores Needing Attention shows **Newer version** without Reset for `newerDatabase`, and so it
  does for `corrupt` once a newer build has opened sync on this Mac (`SyncBuildHistory`, which
  keeps the newest `CFBundleVersion` that opened sync in `config/sync-opened-by`). Either way it
  tells the user to update. Builds from before this one don't keep that record, so going back to
  one after an interrupted move shows `corrupt` with Reset; the answer is still to update. From
  osaurus-sync 0.2.0-beta.3 no sync open error offers Reset (see Failures).

From osaurus-sync 0.2.0-beta.2:

- **API version 5, same data.** The protocol (1) and store (8) versions are unchanged, so beta.1
  and beta.2 open each other's data, and version 1 accounts sync with beta.1 and beta.11 devices
  as before.
- **Version 2 pairing changed.** The existing device types the digits the new device shows
  (`approvePairing(device:digits:role:)`) and picks its role, typed codes work only on the local
  network, and localized digits count; see Account version 2 → Add Device. Upstream accepts the
  removal gap (#41, open point 15) as a known limitation of version 2; see Account version 2 →
  The switch.
- **Removed devices.** Until the core on `main`, a removed Mac erased its synced chats (`wiped`), and
  devices a removed admin added may not be re-granted; see Account version 2 → This Mac removed
  and Devices a removed device added.

From osaurus-sync 0.2.0-beta.3:

- **No more deleted databases.** Releases from 0.1.0-beta.3 to 0.2.0-beta.2 deleted `sync.db` when
  the key store had lost its key and `locked/sync.db` existed. The core now sets each such
  database aside in a folder of its own (`locked/<ms>/`, an older release's `locked/sync.db`
  moving to `locked/0/`) and never deletes one it can't open. API (5), protocol (1) and store (8)
  versions are unchanged.
- **Don't go back.** Once a database was set aside, an older build can't unlock it and can still
  delete it. Nightly and release notes should say not to go back to an earlier build.
- **No Reset on open errors, and a prompt the user can stop.** See Failures.

From osaurus-sync 0.2.0-beta.4:

- **Windows set-aside and unlock work.** beta.3 failed both on Windows with "Access is denied (os
  error 5)". The fix is Windows-only; on the Mac and iPhone beta.4 behaves as beta.3. API (5),
  protocol (1) and store (8) versions are unchanged, so beta.3 and beta.4 open each other's data
  and sync together.

From osaurus-sync 0.2.0-beta.5:

- **The chat list no longer stays empty after an update whose first open didn't finish.** The
  first open after the 0.1.0 to 0.2.0 update rebuilds the views from the stored events, which takes
  tens of seconds on a large database. beta.3 and beta.4 marked the views current before that
  rebuild committed, so quitting during it, or one conversation failing to rebuild, left the list
  empty at every later open. Nothing was deleted. The rebuild now commits as it goes and resumes at
  the next open, a failing conversation no longer hides the others, and a database already left
  empty lists its chats again after one open, with nothing for the user to do.
- **Support Report.** The bundle gains a `views` object (counts only, including `last_rebuild`),
  so a report from an affected Mac says whether its views were rebuilt and why. API (5), protocol
  (1), store (8) and view (4) versions are unchanged, so beta.3, beta.4 and beta.5 open each
  other's data and sync together.

From osaurus-sync 0.2.0-beta.6:

- **Security fix for shared chats.** API (5), protocol (1), store (8) and view (4) versions are
  unchanged, so beta.3 through beta.6 open each other's data and sync together.

From osaurus-sync 0.2.0-beta.7:

- **Security hardening.** API (5), protocol (1), store (8) and view (4) versions are unchanged,
  so beta.3 through beta.7 open each other's data and sync together.
- **Older iPhones.** An iPhone on a sync core older than 0.1.0-beta.6 doesn't sign what it
  writes, so it can no longer stop runs, approve tools, answer prompts or send management
  requests (editing agents, models and workflows, running workflows, picking folders) to a Mac
  with this build until it updates.

From osaurus-sync 0.2.0-beta.8:

- **Live reasoning in the core.** `OutgoingStream.pushReasoning(delta:)` streams a reply's
  thinking beside its text, and `StreamUpdate.reasoning` carries the thinking so far (empty when
  the sender has none or runs an older core). This build doesn't send it yet.
- **Catch-up from two devices.** A conversation caught up from two devices at once reaches each
  of them on the same connection, instead of after a reconnect.
- **Versions.** API 8 (was 5), since `StreamUpdate` gained a field: the generated Swift and the
  static libraries must come from the same release. Protocol (1), store (8) and view (4) versions
  are unchanged, so beta.3 through beta.8 open each other's data and sync together.

From osaurus-sync 0.2.0-beta.10 (includes beta.9):

- **Fixes in the core.** Joining, removing and syncing devices, catching up after a pause, and search. No new
  calls, and the Swift interface is unchanged.
- **Versions.** The view version is 5 (was 4): the first launch rebuilds the chat views and the search index once,
  from what this device already holds. API (8), protocol (1) and store (8) versions are unchanged, so beta.3
  through beta.10 open each other's data and sync together.

From osaurus-sync 0.2.0-beta.11:

- **Fixes in the core.** Syncing what a device changed while it was offline. No new calls, and the Swift interface is
  unchanged.
- **Versions.** API (8), protocol (1), store (8) and view (5) versions are unchanged, so beta.3 through beta.11 open
  each other's data and sync together.

## Recovery phrase

The sync identity's 24-word phrase can come from the Osaurus wallet, so the Osaurus recovery
phrase restores sync too. `SyncWalletLink` derives a 32-byte user secret with HKDF-SHA256 over the
wallet master key (info `osaurus-sync/user-secret/v1`) and encodes it as BIP39 English with
`MasterKeyMnemonic`, the same encoding the core's `UserSecret::from_phrase` reads. Linking calls
`recoverFromPhrase`, which adopts that identity and keeps this Mac's chats.

- **When.** Creating or restoring the wallet links automatically, unless the sync account already
  has other devices: switching identity would split this Mac from them. Settings → Devices →
  Recovery → **Use My Osaurus Recovery Phrase** links on request and warns about that split.
- **Record.** `SyncConfiguration.walletLinked` and `walletUserKey`. Once linked, Settings points to
  the wallet phrase instead of showing a second one, and a restored backup waiting for its phrase
  offers to unlock with the wallet.
- **Unlinked.** Rotation (`revokeAndRotate`) retires the derived identity, and the core then
  rejects the wallet phrase, so the Mac shows its own phrase again. Joining another device's
  account, or any identity change to a user key other than `walletUserKey`, clears the link too.
  Wiping the wallet clears it. A Mac with no wallet keeps its own phrase.
- **Version 2.** The root comes from the wallet under info `osaurus-sync/root/v2` instead, and
  the link holds only for that root. See [Account version 2 → Upgrade](#upgrade). A Mac that
  isn't in the account yet can't tell a version 2 phrase from a version 1 one, so linking or
  restoring there still uses version 1; add such a Mac with Add Device instead.

## Hosted runs

A chat can run its agent on another of the user's Macs: Mac B chats, Mac A runs the agent with
A's models, tools, memory and files. The contract is "Hosted runs" in upstream
`docs/app-data.md`; fixture `hosted.json`.

- **Directory.** Each Mac with **Run Agents for My Other Devices** on (the default) writes its
  agents, plus its Default agent marked `isDefault` (other Macs skip it; the iPhone offers it),
  into its own conversation, tagged `ai.osaurus.kind=agent-directory` and
  `device`, under `ai.osaurus.directory/1`. A Mac writes only its own, so writes never conflict.
  Readers skip revoked devices and their own. The store hides these conversations from chats.
  The chat sidebar lists each other Mac's agents under **On <Mac>**.
- **Request.** Picking one opens a tab whose session carries `hostDevice` (also a tag) and the
  host's agent id; the window agent stays the default one. Each user turn sent there carries
  `hostRun {device, requestedMs}`, and nothing runs on B. B sends only while A is connected; the
  composer says when A is offline. The directory also carries `features` (what A's build
  supports), `build` and `presence` (`awake`, `sleeping` or `quitting`, with A's network mode),
  written best effort as A sleeps, quits and wakes.
- **Run options.** `hostRun` MAY also carry these fields:
  - `model`, `options {reasoningEffort, thinking}`;
  - `voiceCall {instructions}`, applied to that run only;
  - `privacy` (`auto` or `off`);
  - `image`, the composer's settings for an image model.

  A honours them only from its own device or another of the user's devices that isn't revoked.
  A missing model or an option the model doesn't take is declined. The iPhone sends these;
  Mac B doesn't yet.
- **Run.** `SyncHostRunner` on A watches conversations tagged `hostDevice=A`. It runs the latest
  `hostRun` turn addressed to A once: the turn goes into `host-runs.json` before the run starts,
  then `BackgroundTaskManager` continues the stored chat (`DispatchRequest.continueSessionId`,
  reusing an open copy when one is idle) on the agent's model, not the one the chat saved on B
  (`ExecutionContext.followsAgentModel`). It assigns the agent to the conversation with the key
  from `AgentKey` (30 days, renewed in the last 7) and sends and streams the reply as the agent;
  if that fails the reply goes out as A. A writes `ai.osaurus.host-run/1` (`running`, then `done`).
  It declines with a short reply (`terminalStopReason` `host_declined`) when the asking device
  isn't on A's list (see Devices that can use this Mac), the setting is off, the agent isn't on
  A, or the chat is busy there. A request first seen more than an hour after
  it was made (the later of `requestedMs` and the message's HLC) is declined the same way. A run a quit or crash cut off gets an `interrupted` reply at the
  next launch; it isn't retried.
- **Stop.** B writes `ai.osaurus.run/1 {stop: <turn>}`; A cancels the task when it names the
  running turn. If A doesn't confirm within 15 seconds, B unlocks the composer anyway.
- **Approvals.** A hosted run's tool prompts don't show a panel on A. `ToolPermissionPromptService`
  holds them for the requester `.syncedDevice(scope)` (bound by the `syncReviewerScope`
  task-local), A publishes them as `ai.osaurus.approval/1`, and B renders cards (Deny, Allow,
  Allow for This Conversation, Always Allow) and writes `ai.osaurus.approval-answer/1`. Always
  Allow saves the policy on A. Prompts still waiting when the run ends are denied. A cloud image
  run's spend asks through the same card (`tool: "image"`).
- **Other prompts.** Computer Use and config prompts aren't routed to the chat yet. They show on
  A, and the iPhone answers them from its attention feed, with their detail. A hosted run's
  Privacy Filter review doesn't open a sheet on A: it is a `privacy_review` attention item,
  which the iPhone answers with the detections to redact.
- **Progress and detail.**
  - While the run goes, A writes `ai.osaurus.run-progress/1`: phase, prefill, tool steps,
    image steps and files, coalesced to 500 ms (2 s when every connected device is relayed).
  - The committed reply carries `ai.osaurus.turn-detail/1`: each tool call's label and its
    generated images and shared files as blobs, named by filename, never by Mac path (see
    Data contract).
  - After the run A writes `ai.osaurus.context-usage/1`.
  - Contract and fixtures: `SYNC_MOBILE_CONTRACT.md` §3 and `mobile-hosted.json`.
- **Secrets.** `sandbox_secret_set` without a value parks the request in
  `SyncSecretPromptQueue`. A publishes it as `ai.osaurus.prompt/1` with a one-use X25519 key;
  B seals the value to it (`PairingKeyEnvelope`, info `osaurus-sync-secret-v1:<id>`) and writes
  `ai.osaurus.prompt-answer/1`. Only A can open it, and it goes straight into A's Keychain.
- **Notice on A.** While A runs a chat for another device, A's window for it shows **Answering
  for <device>…** and Inbox → Live Now lists it.
- **Files.** A chat bound to a folder on B can't be hosted: picking a hosted agent clears it,
  and the folder picker is hidden there. Attachments travel as blobs.
- **Workspace agents.** A hosted session with `workspace {workspaceId, agentAddress}` and no
  agent id runs toward that teammate's shared agent with A's identity, while it is still shared
  into one of the user's workspaces. This is how the iPhone, which has no wallet, chats with
  them.
- **Edit and resend.** Deleting a turn and those after it, then sending a new `hostRun` turn,
  gets one reply to the new turn.

## Served chats

A `.workspace` session is a chat a Mac served with one of the user's agents for a workspace
teammate or an invite-link caller (or, before the move to Sync, the paired iPhone). It syncs to the user's devices; the caller
is never one of them, so it never enters the caller's sync. Only the serving Mac talks to the
caller. The contract is "Served chats" in upstream `docs/app-data.md`; fixture `served.json`.

- **Tag.** `SyncConversationStore` stamps `servedBy` (this device's key) when it creates the
  conversation, and `SyncServedChats` stamps it when it promotes the device-local `.workspace`
  chats from before this change, once (`served-promoted.json`). It isn't an owned tag, so other
  devices' saves keep it, and `ChatSessionData.servedBy` is never encoded.
- **Listing.** On another device, `ChatSessionsManager.sessions(forHost:agentId:)` lists the chat
  under the serving Mac's agent (**On <Mac>**) and `sessions(for:)` leaves it out of the local
  agents. `ChatTabScope` opens it as `.hosted`. It has no `hostDevice`, so `SyncHostRunner`
  never runs it.
- **Owner turns.** `HostedOwnerComposer` on another device appends a user turn authored
  `.ownerDevice(<device name>)` and saves it (`SyncServedChats.postOwnerMessage`). The serving
  Mac picks up user turns another of the user's non-revoked devices wrote as the user, authored
  `.owner` or `.ownerDevice`, from the latest 50 messages, and hands each to
  `InboundSharedRunBridge.deliverOwnerTurn` (the run, the caller's stream or mailbox, Insights,
  the audit) once. It records the turn in `served-deliveries.json` (30 days) before acting and in
  `ai.osaurus.served-delivery/1`, which the other devices read to show **Waiting for <Mac>**.
  Turns more than 7 days old when the Mac first sees them aren't delivered. Chats from the
  iPhone take no owner turns (`acceptsOwnerMessages`).
- **Approvals.** The serving Mac publishes the owner approvals a chat is waiting on
  (`OwnerApprovalService`, kind `.ownerApproval`) as `ai.osaurus.owner-approval/1` whenever
  `AttentionCenter` raises or settles one. Each other device raises a mirror: an Approvals entry,
  a notification and, when the chat is open, the inline card. Its answer goes to
  `ai.osaurus.owner-approval-answer/1/<its device key>`, one namespace per device, so answers
  never overwrite each other. The serving Mac resolves the item with the earliest answer from a
  current device on its list, `decidedBy: .ownerDevice(<name>)`, which Insights and the audit record; the first
  answer anywhere wins and later ones are ignored. Timeouts and cancellation happen on the
  serving Mac only; the other devices withdraw their mirror when the approval leaves `pending`.
- **Streaming.** The serving Mac streams the reply to its other devices with `SyncTurnStreamer`
  pinned to the streamed turn, and leaves that turn out of saves (`syncStreamingTurnId`) until
  the stream commits it, so the reply isn't written twice.

## Deprecated

Hosted runs replace reaching your own agents on another Mac over the relay. When the agent's host
is one of the user's sync devices, `ChatWindowState.switchToWorkspaceAgent` opens a hosted chat
instead. The iPhone is a sync device too (`docs/SYNC_MOBILE_CONTRACT.md`). Kept for Macs on older
builds, and to be removed once those are gone:

- `OwnerDeviceAccessHost` (owner redeem on `POST /pair-invite`) and its access keys.
- The owned-elsewhere relay route behind `SharedAgentIdentity.isOwnedElsewhere`.
- Resumable owner runs (`osaurus_run_id`, `GET /runs/{id}/events`, `POST /runs/{id}/stop`,
  `DetachedPhoneRuns`). They were built for the iPhone's HTTP client, which Sync replaced; they
  stay while other owner HTTP clients may name runs.
- What is left of the iPhone's 6-digit pairing (`docs/MOBILE_PROTOCOL.md`), for the App Store
  iPhone 1.0(11). The pairing routes always answer `410 update_required`, the Bonjour
  advertiser is off, and the routes only that phone called are gone. `MobilePairingService`
  keeps a phone already paired that way on the Devices page as **Old Pairing** until it joins
  over Sync, when `MobileConnectMigration` retires its keys and relay tunnels
  (`SYNC_MOBILE_CONTRACT.md` §8).

## FAQ

The user-facing version is the in-app guide topic `guide-sync.md`.

1. **Pairing my device shares all my agents?** Yes, every custom agent while **Run Agents
   for My Other Devices** is on (the default); there is no per-agent choice. The Default agent
   is published too, marked `isDefault`: the iPhone offers it and other Macs skip it. Agent settings,
   memory, tools and files don't copy: the other device sends hosted runs to the Mac that runs
   the agent. Chats the user starts sync; headless chats don't. Pairing covers the user's own
   devices only.
2. **A device on my network finds my agents automatically?** Only devices paired into the same
   sync account, through **Anywhere (Beta)** (the default) or **Same Network**. Per-agent Bonjour
   (`_osaurus._tcp`) is gone. The iPhone joins with a Sync pairing code like any device; the
   Mac's `_osaurus-mobile._tcp` advertiser for the 6-digit flow stays up only until an iPhone
   joins Sync.
3. **Workspaces let me choose which agents to share?** Yes, one agent at a time
   (`WorkspacesService.shareAgent`), with other people through the router and relay. Sync never
   shares an agent with a workspace.
4. **Losing my Keychain bricks my chats?** Not with a way back: the sync phrase (or the wallet's
   once linked, see Recovery phrase), another paired device that still has the chats, or a linked
   wallet still in iCloud Keychain (**Unlock With My Osaurus Recovery Phrase**). Without one, the
   store stays sealed: unreadable, not deleted. Other local data (memory, file history, tool and
   automation databases, the legacy chat backup) uses the separate per-device storage key
   (`StorageKeyManager`), which no phrase recovers.
5. **How do Workspaces and the relay fit with sync?** Sync never carries a run to someone else's
   Mac.
   - The member's side of a chat with a teammate's agent is an ordinary `.chat` session with a
     `WorkspaceSessionContext`, so it syncs. Each of the member's Macs connects to the agent
     itself (`WorkspaceAgentConnectService`). Invite-link agents are paired per device: another
     Mac shows the history but needs the link redeemed there to continue.
   - The owner's side (`InboundSharedRunBridge`) is a `.workspace` session. It syncs to the
     owner's devices with a `servedBy` tag; any of them can speak in it and answer its
     approvals, and the serving Mac delivers them (see Served chats). It never enters the
     teammate's sync.
   - Agent traffic uses the agent relay (`*.agent.osaurus.ai`) and the router. **Anywhere
     (Beta)** uses the sync relays from `SyncNetworkDirectory`. Neither carries the other's
     traffic.
6. **Is it backwards compatible?**
   - Workspaces, invite links and relay chats are unchanged (`/pair-invite`, Secure Channel and
     the router are untouched).
   - The user's Macs on pre-sync builds don't sync; they still reach the user's agents through
     owner redeem, which stays until pre-sync builds are no longer supported.
   - A synced Mac on an older sync build receives promoted `.workspace` chats without knowing
     `servedBy`: it lists them under the local agents, its composer may still append an owner
     turn (which the host delivers, as an owner turn from one of the user's devices), and it
     shows no approval cards or waiting state.
   - Older builds can no longer pair over the LAN: `/pair` and `/pair/challenge` return an
     error. Agents they already paired that way stay as providers and keep working until the
     key expires (90 days by default) or is revoked. The relay still works. The iPhone's
     `/pair/code` and its phone-only routes are gone: `/pair/*` answers `410` and the iPhone
     pairs through Sync.
   - A downgrade to a pre-sync build shows the pre-sync chats from the untouched `chat-history`
     backup. Chats started after sync exist only in the sync store.

## Tests

| Suite | Covers |
| --- | --- |
| `SyncConversationStoreTests` | Round trips, diffs, metadata, delete, search, routing. |
| `SyncAppDataFixtureTests` | Upstream fixtures, tolerant decode, unknown-field preservation. |
| `SyncInboundTests` | Stale-copy saves, remote changes into open chats, streaming. |
| `SyncLegacyImporterTests` | Import once, resume, skip deleted chats, device-local headless chats, transcript recovery, the version 2 re-check. |
| `SyncCoreObserverTests` | `observeCore`, and the four core consumers dropping and regaining their subscriptions across close and reopen. |
| `SyncLoopbackTests` | Two cores paired over loopback: a chat and its live reply reach the other device. |
| `SyncAppDataFixtureTests` (`mobile-*.json`) | The iPhone's v2 records read against the Mac's own encoders: run options, progress, turn detail, context usage, the image spend card, workspace chats, the directory's features and presence, attention detail and per-iPhone answers, the new manage ops and detail messages. |
| `SyncMobileProtocolTests` | Sealed secrets, attention answers, management requests, the Default agent in the directory. |
| `SyncMobileV2Tests` | Per-iPhone namespaces, presence, run options and their gate, progress cadence, turn detail and blobs, the manage ops, attention detail, image settings, workspace agents, where a Mac confirmation opens. |
| `MobileToSyncMigrationTests` | Retiring the 6-digit pairing once an iPhone joins over Sync, and only then. |
| `PhoneLegacySSEParityTests` | The run stream's SSE extension events answer as on upstream `main` (`PhoneLegacyFixtures/upstream-sse.json`). |
| `PhoneLegacyCrossSurfaceTests` | A card answered over Sync settles the Mac's card and the reverse. |
| `SyncNetworkDirectoryTests` | Server list fetch, validation, cache and fallback; the Anywhere default and the one-time move of an old `sync.json`. |
| `SyncLocalNetworkTests` | The Bonjour probe's denial mapping, which Local Network notice shows by Find Devices, the blocked join message. |
| `PhonePairingLinkTests` | What the QR code shows by offer version, the link forms, address hints (from the core's address, in the link, back to `addPeerAddress`). |
| `SyncWayBackTests` | A signed-out version 1 Mac: what each state says, its own phrase and another account's, with real cores, the wallet's phrase, pairing without an answer. |
| `SyncRecoveryTests` | Store issue and Retry, never Reset; a lost key sets the database aside until dismissed. |
| `SyncWalletLinkTests` | The wallet-derived phrase, BIP39 vectors and core compatibility, one identity across Macs, unlink on rotation and handoff. |
| `SyncHostedRunTests` | Directory over loopback, the host's run, declines and stop, held approvals, the caller's waiting state, edit and resend. |
| `SyncControlListTests` | Devices that can use this Mac: an invalid signature counts for nothing, values and attention answers only from devices on the list, seeding from the account's devices, a device off the list declined over loopback. |
| `SyncServedChatsTests` | The `servedBy` tag and promotion, authors, which owner turns are delivered, delivery once across a restart and approvals answered from another device over loopback, mirrors on the other device. |
| `SyncHostPathsTests` | No Mac path in any synced byte for shared files, `/screenshot` captures, share and image tool results and generated image links; this Mac reads its turns back with their paths and re-saves without writing; artifacts still open without the local record; an old turn's paths leave its current copy on the next save; streams hold back partial paths. |
| `SyncRemoveDeviceTests` | Remove Device by account version, the admin's added-devices list, and a removed device keeping its chats. |
| `SyncLeaveAccountTests` | Over loopback: leaving a version 2 account with another device in reach and with none, the main device refused while it has others, and naming the chats a removal couldn't reach. |
| `SyncMoveAccountTests` | Over loopback: the main device moving only when asked twice, the chats it keeps, a new account whose phrase differs with the same wallet, and joining another account after a move. |
| `SyncMainDeviceRecoveryTests` | Over loopback: making another device the main one with the phrase, a wrong phrase changing nothing, choices for the devices and people, and the alarm on the others. |
| `SyncAccountNoticesTests` | Over loopback: a removal made while this Mac was away, dismissed or done again, and which notices offer an action. |
| `SyncOldPhraseTests` | Chats set aside opened again with the phrase, on version 1 and, only when asked, on version 2; the wallet's phrase taken for the account it made. |
| `SyncFinishChatsTests` | Over loopback: a chat that comes in after a recovery is listed, a wrong phrase changes nothing, the right one finishes it. |
| `SyncUpdateNoticeTests` | Who is named when versions differ, and which failed opens offer the update instead of a reset. |
| `SyncVersion2Tests` | The switch and its build defaults, the upgrade card (blockers, 30 days, the phrase step), the root's HKDF vector, every Add Device screen and error on both routes, the push path. |
| `SyncVersion2CoreTests` | Over loopback: the upgrade from the wallet's root and its phrase across a relaunch, Add Device on both routes with a wrong code, every device joining as a member, a Mac that isn't the main device turned down, this Mac reopening after an admin removed it. |

Run them with the targeted filter from `.cursor/rules/testing-workflow.mdc`.
