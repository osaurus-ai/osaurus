---
title: Sync Between Your Devices
summary: What syncs between your Macs and your iPhone, how adding a device differs from Workspaces and guest links, recovery phrases, and common questions.
order: 172
---

# Sync Between Your Devices

Sync (Settings… (⌘,) → Sharing → **Devices**, also the laptop-and-iPhone button on the main window's rail; its advanced settings are in Developer Tools → Sync) keeps your chats on all your Macs and lets your iPhone use your Macs' agents. It is end-to-end encrypted and needs no account: your devices form one sync account when you add them, and only they can read it. Devices find each other anywhere with **Anywhere (Beta)** (the default), which connects directly on the same network and otherwise through Osaurus servers, or only on the same network with **Same Network**.

## What syncs

- **Chats you start** in the chat window, with their attachments, titles, folders and settings.
- **Conversations teammates and your iPhone have with your agents.** They appear on all your devices, under **On <Mac>** for the Mac that ran them. From any of them you can speak in a teammate's conversation and answer its approvals; your Mac that runs the agent delivers them when it's awake. They never appear in the teammate's sync. Conversations from your iPhone are there to read: you can't speak in them from your Macs.
- **Your agents' availability.** With **Run Agents for My Other Devices** on (the default), each Mac lists its agents in the chat sidebar of your other devices under **On <this Mac>**. Picking one there chats with it while it runs on that Mac, with that Mac's models, tools, memory and files. Your iPhone sees the same list plus each Mac's Default agent.
- **What needs you, for your iPhone.** The requests listed in Inbox → **Needs You** (tool approvals, questions, workflow forms, a teammate's tool call, configuration changes, Computer Use steps, and the Privacy Filter's review of a chat you're having on the iPhone) also reach your iPhone when its row in Settings → General → **Notifications** includes **iPhone**. Answering on either one clears the other. The iPhone sees what it's asked to allow: the tool call's arguments, the configuration plan, the Computer Use step, or what the Privacy Filter found. Secret values are never sent this way.

**This Mac only:** chats from the HTTP API, plugins, channels, automations, schedules, watchers, webhooks, email and delegation. The chat sidebar marks them **This Mac only**. Agents' settings, memory, tools and files never copy; your other devices send their chats to the Mac that runs the agent.

## Adding a device, Workspaces, and guest links

These are separate, and turning one on never turns on another:

- **Add Device** on the Devices page is for your own Macs and your iPhone. Press **Show Code**, then scan the QR code with the Osaurus app on your iPhone, from its pairing screen. No app yet? **Get the iPhone App** opens the page to get it. Can't scan? Copy the Mac's pairing link and paste it into **Enter Link from Mac** on the iPhone. For another Mac, **Adding a Mac?** shows this Mac's pairing link: paste it into **Adding a Mac?** → **Join** on the other Mac. The code works for 5 minutes, and a new one replaces it while the page stays open. Joining asks you to confirm, since this Mac's chats move to the other device's account; use only a link shown on your own device's screen. Then both devices show **Check the Number** with the same six digits: look at the other device, choose **Numbers Match** on both if they're the same, or **They're Different** to stop. Both devices need the latest Osaurus to pair. If the code was wrong or expired, or the other device can't be reached, Devices says which. Your iPhone shows in **Your Devices** like any other device, with whether it's connected and when it was last seen, and **Remove Device…** in its … menu removes it. The confirmation's default, **Remove and Change Phrase**, also changes the recovery phrase: a removed device still holds your account's secret until the phrase changes. The new phrase shows at the top of Devices under **Write Down Your New Recovery Phrase** until you choose **I Wrote It Down**. Choose **Remove Only** for a device you've wiped. Showing a code or the recovery phrase, removing a device, restoring and signing out ask for Touch ID or your login password first.
- **Workspaces** (Settings… (⌘,) → Sharing → Workspaces) share agents with other people, one agent at a time, over that agent's Remote Access. See the Workspaces topic.
- **Guest links** (**Share Agent** → **Guest link**) give one person access to one agent. Everyone holding one is listed in Settings… (⌘,) → Sharing → Access → **Guests**.

Osaurus no longer advertises individual agents on the local network; nothing else on your network sees your agents.

## Recovery

Sync has a 24-word recovery phrase (**Recovery** → **Recovery Phrase** → **Show**). If this Mac loses its sync keys, the phrase, or another paired device that still has the chats, gets them back.

When this Mac has an Osaurus ID, the Osaurus ID's recovery phrase can restore sync too, so you keep one phrase. Creating or restoring an Osaurus ID on a Mac with no other sync devices links them automatically; otherwise **Use My Osaurus Recovery Phrase** → **Use…** links them, and your other devices stop syncing with this Mac until each does the same. Removing a device with **Remove and Change Phrase** ends the link and gives sync its own phrase again.

If this Mac says **Did You Remove This Mac?** on the Devices page, it was signed out of your account. If you didn't remove it, **Restore From Phrase…** or **Pair Again…** brings it back with its chats. A Mac that has never synced with that account needs pairing even after the phrase. If one of your own devices removed it, neither works, and its chats stay here to read. **Sign Out and Remove Chats** (Developer Tools → Sync) is the last resort: it deletes every chat on this Mac, and chats that are only on it are lost.

## When an update changes how chats are stored

Some versions of Osaurus update how your synced chats are stored the first time they open. A window says so and shows the progress. Osaurus makes a copy of your chats first and restores it if the update doesn't finish. Your other devices keep syncing while they wait for their own update.

- **If it didn't finish**, you can read your chats but not continue them here. **Try Again** runs the update again, **Use the Earlier Version…** downloads the version you had, and **Send Report…** fills in a report that is only sent when you send it. The Devices page shows **Show Options** to open the window again.
- **If it finished and something looks wrong**, the Devices page shows **Your Chats Were Updated** with **Go Back…** for 14 days. It restores the copy, downloads the earlier version and quits; drag Osaurus to Applications, replacing this one. Messages written since the update return from your other devices. What was only on this Mac and hadn't synced won't be in the earlier version; it is kept on this Mac, not deleted.
- If the nightly you had isn't available to download anymore, Osaurus offers an earlier release instead, which opens the same chats.
- **Go Back…** changes nothing and says why if a person or device was removed, or a role changed, since the update: the copy would let them in again. If someone may be in again afterwards, Osaurus says to look at who is in your shared chats.
- Use **Go Back…** rather than installing an earlier version yourself: an earlier version can't open updated chats.
- An upgraded account (see below) can't return to the copy, so **Go Back…** isn't shown there.
- If the Devices page says **Your Account Is From an Earlier Beta**, that account doesn't sync with this version. Choose **Start Over…** on each device and add them again; the chats stay on each one. If it asks for your recovery phrase, enter that first: starting over would lock the chats it opens.

## Account security upgrade

Osaurus doesn't offer this upgrade for now. Nightly builds did before. An account that was upgraded then stays upgraded and keeps working, and the rest of this section is about it. The upgrade can't be undone. On an upgraded account each device holds its own key instead of one shared secret, Macs and PCs are **Admin** devices that add and remove devices, and an iPhone is a **Member**. Update Osaurus on your iPhone first: an iPhone with an older version can't join an upgraded account.

- **Upgrade Account Security (Beta)** appears at the top of the Devices page. If a device needs the latest Osaurus first, the card lists it with when it was last seen: update and open Osaurus on it, or remove a device you haven't used in 30 days.
- Upgrading shows a new 24-word recovery phrase. Write it down, tick "I wrote down all 24 words" and choose **I Saved It**. Until then this Mac keeps the phrase and shows it again after a relaunch (**Show Phrase**). With an Osaurus ID, your Osaurus recovery phrase keeps restoring sync.
- **Add Device** shows a QR code and a six-digit code. Scan the QR code with the new device and type the digits it shows into this Mac, or choose this Mac on the new device and type the code there (same network only: not over a VPN or cellular data, so use the QR code there). Pick **Admin** or **Member**, then **Add**. Only Admin devices add devices.
- After you remove a device that added others, the Devices page may show **Check Devices Added by a Removed Device**. Those devices may have lost the role it gave them or miss new chats: remove them and add them again after reinstalling Osaurus on them.
- When another of your devices removes this Mac, it stops syncing and its chats become read-only. The Devices page says so and offers **Leave and Keep Chats…**. After that, its chats stay to read, some chats that never synced can still be continued, and you can start new chats and pair this Mac again. The kept chats don't sync again, even with the same account. It shows this Mac's own recovery phrase to write down.
- Don't install an earlier version of Osaurus on an upgraded account. It may not open your synced chats or sync with your other devices, and **Go Back…** isn't available there. This is only about the account upgrade: on other accounts, **Go Back…** works for 14 days after an update of how chats are stored (see above).

## Your iPhone

- Your iPhone chats with an agent on one of your Macs while that Mac is awake and **Run Agents for My Other Devices** is on. **Keep Mac Awake for iPhone** (Developer Tools → Sync) stops idle sleep while an iPhone is in the account.
- With **Anywhere (Beta)**, the default, your iPhone reaches your Mac on any network, cellular included. With **Same Network** it reaches your Mac only on the same Wi-Fi; **Find Devices** (Developer Tools → Sync) changes it. A Mac that kept Same Network from an earlier version moves to Anywhere once, unless you answered **Not Now** when it asked. When it can't reach a Mac, the iPhone says whether that Mac is asleep, only on the same network, or out of reach.
- When an agent run from your iPhone needs approval, the approval card appears in that chat on the iPhone, with **Allow**, **Allow for This Conversation**, **Always Allow** and **Deny**. When it needs a secret, the iPhone asks for it and sends it encrypted to that Mac only; it is never written into your synced chats.
- Your iPhone can create agents, edit their settings and tools, change the default model and delete agents on a Mac; the Mac applies each change the same way as its own Agents page.
- The 6-digit code is retired: this Mac only adds devices with Sync. An iPhone paired with a 6-digit code before keeps working, and shows on the Devices page marked **Old Pairing**, with **Move to Sync** and **Unpair…** in its ⋯ menu. Its approvals, questions and secret requests show on that iPhone and on this Mac; the first answer wins. When it joins with Sync, this Mac undoes the old pairing: it revokes the old iPhone key and turns off the Remote Access that pairing turned on (Remote Access you turned on for a workspace, a guest link or a webhook stays on). An iPhone app that still asks for a 6-digit code is told to update.

## Questions

**Does adding a device share all my agents?** Yes, every agent except the built-in ones (your iPhone also gets the Default agent), as long as **Run Agents for My Other Devices** is on. There's no per-agent choice. The agents' settings, memory, tools and files don't copy: your other device sends its chats to the Mac that runs them. Chats you start sync; headless chats don't. Adding a device only covers your own devices, never other people.

**Does a device on my network find my agents automatically?** Only devices already added to your sync account. They find each other with **Same Network**, or anywhere with **Anywhere (Beta)**. Nothing else on the network sees your agents.

**Why aren't my devices connecting, or why is history slow?**
- With **Same Network**, devices on different networks never meet. After a while Devices shows **Your Devices Aren't Connecting**; **Use Anywhere** switches this Mac, and each other device needs the same setting.
- Same Network also needs macOS to let Osaurus use the local network (System Settings → Privacy & Security → **Local Network**). When it doesn't, Devices, the pairing code and Developer Tools → Sync show **Local Network Access Is Off**, with **Use Anywhere** and **Open System Settings**. With Anywhere, devices nearby still sync, through Osaurus servers instead of directly, and Developer Tools → Sync says **Devices Connect Through Osaurus Servers**.
- If your iPhone's camera does nothing when it scans the code, update Osaurus on the iPhone: older iPhone versions don't read the code an upgraded account shows.
- **Older Messages** shows how many chats are still downloading their history. New messages sync first; older ones wait while the network is metered or in Low Data Mode, or Low Power Mode is on.
- A device **Connected through a relay server** syncs normally, just with more delay than one **Connected directly**.

**Can Workspaces choose which agents to share?** Yes, one agent at a time. That is sharing with other people over the agent's Remote Access, and it is separate from sync: turning on sync never shares an agent with a workspace.

**If I lose my Keychain, are my chats gone?**
- Not if you have a way back: the sync recovery phrase (or your Osaurus recovery phrase once linked), another paired device that still has the chats (pair this Mac again), or, with a linked Osaurus ID still in iCloud Keychain, **Unlock With My Osaurus Recovery Phrase**.
- Without any of those, the chats on this Mac stay locked. They're unreadable, not deleted.
- Other local data (memory, file history, tool and automation databases, and the pre-sync chat backup) uses this Mac's storage key in its Keychain, which a phrase can't recover. Export a plaintext backup (Privacy & Security → Data & Storage) before reinstalling macOS.

**How do Workspaces and Remote Access fit with sync? Where do those conversations live?** Sync never runs anything on someone else's Mac.
- Your side of a chat with a teammate's agent is an ordinary chat, so it syncs to your other Macs. Each of your Macs connects to the teammate's agent itself. An agent shared with you through a guest link is added per device: on another Mac the history shows, but continuing there needs the link redeemed on that Mac.
- The owner's side, a conversation a teammate had with your agent, syncs to all your devices, labeled with the teammate and the Mac that served it. From any of them you can speak in it and answer its approvals; the serving Mac delivers them. It never enters the teammate's sync: their copy is their own chat.
- These are two different networks. An agent's Remote Access uses the Osaurus agent relay (`*.agent.osaurus.ai`) and the router. Sync's **Anywhere (Beta)** uses Osaurus servers of its own and only carries your own devices' sync. Neither carries the other's traffic.

**Does it work with older versions of Osaurus?**
- Workspaces, guest links and Remote Access chats are unchanged: a teammate on an older build can still chat with your shared agent, and you with theirs.
- Your other Macs on builds from before sync don't sync. They still reach your agents the old way for now.
- A synced Mac on an older sync build receives teammates' conversations but lists them with its own agents, may still let you send in them, and shows no approval cards or waiting state until it updates.
- Older Mac builds that paired with this Mac over the local network can't pair that way anymore. An Osaurus iPhone app that still uses the 6-digit code can't pair anew: update it and scan the code on the Devices page. One already paired that way keeps working until it moves to Sync.
- Going back to a build from before sync shows your chats from before sync, from the untouched backup. Chats started since then live only in sync, so they stay behind until you upgrade again.
