# Osaurus ▸ Developer menu

The Developer submenu in the Osaurus (app) menu holds tools for testing
Osaurus itself: resetting onboarding, replaying announcements, and similar.
It appears in every development build (run from Xcode), whatever the
**Developer Tools** switch in the Settings sidebar says. Design-inspector
builds show it with only Live Design Inspector. Release, beta and nightly
builds never show it.

Code: `DeveloperMenu` in
`Packages/OsaurusCore/Views/Common/AppMenus.swift`. Conditions:
`DeveloperCondition` in `Packages/OsaurusCore/Utils/DeveloperCondition.swift`.

## Conditions

The menu appears when **Development build only** or **Design-inspector
build** is true. Development-build items are compiled only with `DEBUG`, so
release builds don't carry them. An item can add one more condition on top.

| Condition | `DeveloperCondition` case | True when |
|---|---|---|
| Developer switch on | `.developerSwitch` | The Developer Tools switch on the Settings sidebar heading is on (`SidebarSectionExpansion.isDeveloperToolsOn`). An item gated on it must re-check on `SidebarSectionExpansion.changed` to update without a relaunch. |
| Development build only | `.developmentBuild` | The app was built with `DEBUG`, i.e. run from Xcode. |
| Nightly builds only | `.nightlyBuild` | The version contains `-nightly.` (for example `1.0.18-nightly.4312`). |
| Beta or Nightly update channel | `.betaOrNightlyChannel` | Settings → General → Update Channel is Beta or Nightly. |
| Design-inspector build | `.designInspectorBuild` | Built with `OSAURUS_DESIGN_INSPECTOR`, which uses its own app identity and isolated data. |

Check a condition with `DeveloperCondition.nightlyBuild.isMet`. Don't read
the version string or the update channel directly in menu code, so every
gated item stays listed here. The one exception is `#if DEBUG`, which keeps
development-only code out of release builds.

## Current items

| Item | Condition |
|---|---|
| Reset Onboarding | Development build |
| Replay Onboarding Intro | Development build |
| Onboarding Pace ▸ (1×, 0.25×) | Development build |
| Onboarding Scene ▸ (Clock, Morning, Day, Evening, Night) | Development build |
| Reset Announcements & Fetch | Development build |
| Reset & Test Import History Prompt | Development build |
| Live Design Inspector (⌃⌥⌘D) | Design-inspector build |

## Adding an item

1. Add the item to `DeveloperMenu`. A development-build item goes inside
   the menu's `#if DEBUG` block, and so does the code it calls.
2. Wrap the item in `if DeveloperCondition.<case>.isMet` when it needs
   another condition. If no case fits, add one to `DeveloperCondition` and a
   row to the conditions table.
3. Give it an icon from `AppMenuSymbol` and a `MenuLabel`.
4. Titles stay in English, because these are testing tools. Anything meant
   for everyday users belongs in a regular menu with localized titles.
5. Add a row to **Current items**.

Developer items are not settings, so they need no `SettingsSearchIndex` row.
