# Osaurus ▸ Developer menu

The Developer submenu in the Osaurus (app) menu holds tools for testing
Osaurus itself: resetting onboarding, replaying announcements, and similar.
It ships in every build, beta and stable included, but stays hidden until the
user turns on the **Developer Tools** switch in the Settings sidebar.

Code: `DeveloperMenu` in
`Packages/OsaurusCore/Views/Common/AppMenus.swift`. Conditions:
`DeveloperCondition` in `Packages/OsaurusCore/Utils/DeveloperCondition.swift`.

## Conditions

The whole menu needs **Developer switch on**. An item can add one more
condition on top.

| Condition | `DeveloperCondition` case | True when |
|---|---|---|
| Developer switch on (any build) | `.developerSwitch` | The Developer Tools switch on the Settings sidebar heading is on (`SidebarSectionExpansion.isDeveloperToolsOn`). The menu appears and disappears as it changes, without a relaunch. |
| Development build only | `.developmentBuild` | The app was built with `DEBUG`, i.e. run from Xcode. |
| Nightly builds only | `.nightlyBuild` | The version contains `-nightly.` (for example `1.0.18-nightly.4312`). |
| Beta or Nightly update channel | `.betaOrNightlyChannel` | Settings → General → Update Channel is Beta or Nightly. |
| Design-inspector build | `.designInspectorBuild` | Built with `OSAURUS_DESIGN_INSPECTOR`, which uses its own app identity and isolated data. |

Check a condition with `DeveloperCondition.nightlyBuild.isMet`. Don't read
`#if DEBUG`, the version string or the update channel directly in menu code,
so every gated item stays listed here.

## Current items

| Item | Conditions |
|---|---|
| Reset Onboarding | Developer switch on |
| Replay Onboarding Intro | Developer switch on |
| Onboarding Pace ▸ (1×, 0.25×) | Developer switch on |
| Onboarding Scene ▸ (Clock, Morning, Day, Evening, Night) | Developer switch on |
| Reset Announcements & Fetch | Developer switch on |
| Reset & Test Import History Prompt | Developer switch on |
| Live Design Inspector (⌃⌥⌘D) | Developer switch on, design-inspector build |

## Adding an item

1. Add the action to `DeveloperMenu`. The action itself must compile in
   every build: don't wrap it in `#if DEBUG` unless the item uses
   `.developmentBuild`.
2. Wrap the item in `if DeveloperCondition.<case>.isMet` when it needs more
   than the switch. If no case fits, add one to `DeveloperCondition` and a
   row to the conditions table.
3. Give it an icon from `AppMenuSymbol` and a `MenuLabel`.
4. Titles stay in English, because these are testing tools. Anything meant
   for everyday users belongs in a regular menu with localized titles.
5. Add a row to **Current items**.

Developer items are not settings, so they need no `SettingsSearchIndex` row.
