# Osaurus ▸ Developer menu

The Developer submenu in the Osaurus (app) menu holds tools for testing
Osaurus itself: resetting onboarding, replaying announcements, and similar.
It appears only in development builds (run from Xcode), and there only while
the **Developer Tools** switch in the Settings sidebar is on. Release, beta
and nightly builds never show it.

Code: `DeveloperMenu` in
`Packages/OsaurusCore/Views/Common/AppMenus.swift`. Conditions:
`DeveloperCondition` in `Packages/OsaurusCore/Utils/DeveloperCondition.swift`.

## Conditions

The whole menu needs **Development build only** and **Developer switch on**
(`DeveloperMenuState.conditionsMet`). An item can add one more condition on
top.

| Condition | `DeveloperCondition` case | True when |
|---|---|---|
| Developer switch on | `.developerSwitch` | The Developer Tools switch on the Settings sidebar heading is on (`SidebarSectionExpansion.isDeveloperToolsOn`). The menu appears and disappears as it changes, without a relaunch. |
| Development build only | `.developmentBuild` | The app was built with `DEBUG`, i.e. run from Xcode. |
| Nightly builds only | `.nightlyBuild` | The version contains `-nightly.` (for example `1.0.18-nightly.4312`). |
| Beta or Nightly update channel | `.betaOrNightlyChannel` | Settings → General → Update Channel is Beta or Nightly. |
| Design-inspector build | `.designInspectorBuild` | Built with `OSAURUS_DESIGN_INSPECTOR`, which uses its own app identity and isolated data. |

Check a condition with `DeveloperCondition.nightlyBuild.isMet`. Don't read
`#if DEBUG`, the version string or the update channel directly in menu code,
so every gated item stays listed here.

## Current items

| Item | Extra condition |
|---|---|
| Reset Onboarding | None |
| Replay Onboarding Intro | None |
| Onboarding Pace ▸ (1×, 0.25×) | None |
| Onboarding Scene ▸ (Clock, Morning, Day, Evening, Night) | None |
| Reset Announcements & Fetch | None |
| Reset & Test Import History Prompt | None |
| Live Design Inspector (⌃⌥⌘D) | Design-inspector build |

## Adding an item

1. Add the action to `DeveloperMenu`. The action itself must compile in
   every build: don't wrap it in `#if DEBUG`, because the menu already checks
   `.developmentBuild`.
2. Wrap the item in `if DeveloperCondition.<case>.isMet` when it needs more
   than the switch. If no case fits, add one to `DeveloperCondition` and a
   row to the conditions table.
3. Give it an icon from `AppMenuSymbol` and a `MenuLabel`.
4. Titles stay in English, because these are testing tools. Anything meant
   for everyday users belongs in a regular menu with localized titles.
5. Add a row to **Current items**.

Developer items are not settings, so they need no `SettingsSearchIndex` row.
