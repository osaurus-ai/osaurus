# Themes

A theme paints every Osaurus window: colors, fonts and readability. Pick one in
**Settings → General → Appearance → Theme** or **View → Theme**.

Themes are generated, not hand-painted. A theme stores a few choices (accent,
tone, contrast, corners, transparency, scroll bars, readability) plus optional token overrides. Osaurus
layers them onto the bundled design library (`design-library.json`) and checks
the result for contrast. Every theme therefore keeps the same components,
spacing and states, and the default **Osaurus** theme is the bundled design
itself.

## Built-in themes

| Theme    | Tone    | Accent   | Notes                                             |
| -------- | ------- | -------- | ------------------------------------------------- |
| Osaurus  | Warm    | Teal     | The default: cream neutrals, teal actions and lime highlights in light; near-black with lime actions and teal links in dark (osaurus.ai brand) |
| Graphite | Neutral | Graphite | Monochrome, the pre-brand 1.0 look                |
| Nord     | Cool    | Blue     |                                                   |
| Paper    | Warm    | Amber    | Light only, subtle corners, solid window          |
| Terminal | Neutral | Green    | Dark only, SF Mono interface font                 |

Built-in themes are read-only. **Duplicate** one to make it your own.

## The editor

**New Theme**, **Edit…** and **Duplicate** open the editor. Changes preview
across Osaurus while it is open; **Cancel** puts the saved theme back. The
editor has two columns. On the left, **Name** and the tabs (**Colors**,
**Readability**, **Outlines**, **Window**, **Chat**, **Advanced**) stay put
while the chosen tab's settings scroll. On the right, the preview stays still
so every change shows at once; its **Light**/**Dark** switch picks the mode
to preview (a theme locked to one appearance shows only that mode). Hover
the preview's rows to test hover fills; it also shows a notification dot, a
count badge and a status chip. Badge and dot rings are cut-outs, not
outlines, so Outline Thickness leaves them alone.

- **Accent**: buttons, links and focus. Seven swatches, or any custom color.
  A custom color keeps its hue. Chroma is capped and lightness is solved
  separately for light and dark so links and focus rings reach 4.5:1 and
  filled buttons reach 4.5:1 for their labels.
- **Tone**: Warm, Neutral or Cool backgrounds and borders.
- **Appearance**: Light and Dark, Light only, or Dark only. A single-mode
  theme locks General → Appearance while it is active.
- **Contrast**: Standard, or High (7:1 text, 4.5:1 control borders). macOS
  **Increase Contrast** turns High on for every theme.
- **Corners**: Rounded, or Subtle for tighter radii.
- **Transparency**: how much of the desktop shows through the icon rail and
  title bar. **Frosted** (the default) tints the blur heavily, **Glass** lets
  more through, and **Solid** makes them opaque. The window keeps three tones
  at every level: content, the opaque sidebar, and the rail. macOS **Reduce
  Transparency** and **Increase Contrast** make every theme solid.
- **Scroll Bars**: **When Scrolling** (the default) shows overlay scroll bars
  only while you scroll, even with a mouse connected. **Minimal** is the same,
  thinner and fainter. **Follow macOS** leaves it to System Settings →
  Appearance → Show scroll bars. macOS **Always** wins over every choice. The
  choice applies to scroll views on screen right away and to every scroll view
  from the next launch.
- **Chat Minimap**: the markers at a chat's right edge, one per message you
  sent. Hover them to open a list and jump to a message. On by default.
- **Activity Hover**: the fill behind work summaries ("Worked for 12s"), tool
  calls, thoughts and file changes in a chat while the pointer is over them.
  **Default** is the shared hover wash; pick **Accent** or a custom color, and
  set **Activity Hover Opacity** (0% leaves them unfilled).
- **Readability**: **Reading Size** (Default, Large, Larger; stacks with
  Text Size), **Line Spacing** (Default, Relaxed), **Interface Font** and
  **Code Font**, and **Larger Controls**.
- **Outlines**: **Outline Thickness** (0.5 to 3 pt in half-point steps; focus
  rings stay twice as thick, up to 4 pt), **Outline Color** (Tone, Accent or a
  custom color) and **Outline Opacity** (0% to 100%; 0% hides them) for the
  borders around cards, dividers and containers. Activity rows, tool results,
  diffs and code blocks in a chat have no outline, so these don't change them.
  Field, switch and focus outlines keep their contrast whatever you pick.
  Contrast → High and macOS Increase Contrast keep their own border colors and
  at least 1.5 pt. This replaces the Stronger Outlines switch, which was 1.5 pt.

The font menus list System, then readable families that are installed:
Atkinson Hyperlegible, Lexend, OpenDyslexic, Inter and IBM Plex Sans for the
interface; Menlo, JetBrains Mono, IBM Plex Mono and Fira Code for code. A
family that is missing on this Mac falls back to the system font.

## Files

Themes live in `~/.osaurus/themes/library/<id>.json`. **Show Themes Folder**
opens it. Files edited in another app reload when Osaurus regains focus.
**Import Theme…** and **Export…** read and write the same format; an imported
theme whose id is already taken gets a new one.

## Store

**Publish…** in a theme card's ⋯ menu puts the theme on store.osaurus.ai.
The theme travels as a signed `osaurus.template` with `kind: "theme"` and the
theme file above under `theme`, at format version 8 so older Osaurus builds
refuse it instead of misreading it. A theme that sets `preferences.outlines`
or `preferences.activityHover` travels at format version 9, so builds that
only read format 8 refuse it with their unsupported-version message instead
of dropping those keys; every other theme stays at 8. Signing needs an Osaurus ID, and your
handle is written into the theme's `author`. Built-in themes can't be
published; duplicate one first.

- **Who can see it**: Public (reviewed by the Osaurus team before it's
  listed), Unlisted or Password. Themes can't be shared to a workspace.
- **Listing Details**: the Name and Description on its store page. Themes
  have no Topics, which are for workflows and agents.
- **Screenshots**: optional images beside the color preview the store draws
  from the theme's preferences.
- Versions follow edits: publishing an unchanged theme updates its listing,
  and editing it offers **Publish Version N…**. **Take Down…** removes it.

**Browse Themes in Store** in the header's ⋯ menu opens
store.osaurus.ai/themes. A theme's Install button there opens **Install
Theme**, which shows the theme's colors and names any fonts this Mac lacks.
**Preview in Osaurus** tries it across the app before installing,
**Replace "name"** updates a copy you already have (otherwise it installs as a
new theme), and **Use It Now** switches to it.

```json
{
  "appearance": "both",
  "author": "",
  "createdAt": "2026-11-16T12:00:00Z",
  "id": "0E1C4B7A-5F3E-4D0B-9C51-2B7A0F6E8D21",
  "name": "Reading Room",
  "overrides": {
    "tokens": {
      "color.text.link": { "light": "#0B5F8A", "dark": "#6CC4F0" },
      "type.chatBody": { "light": { "size": 17, "lineHeight": 26 }, "dark": { "size": 17, "lineHeight": 26 } }
    }
  },
  "preferences": {
    "accent": { "swatch": "blue" },
    "chatMinimap": true,
    "contrast": "standard",
    "corners": "rounded",
    "readability": {
      "codeFont": "system",
      "largerControls": false,
      "lineSpacing": "relaxed",
      "readingSize": "large",
      "strongerOutlines": false,
      "uiFont": "Atkinson Hyperlegible"
    },
    "scrollBars": "whenScrolling",
    "tone": "cool",
    "transparency": "frosted"
  },
  "schemaVersion": 1,
  "updatedAt": "2026-11-16T12:00:00Z"
}
```

- `preferences.accent` is `{ "swatch": "teal" | "blue" | "violet" | "rose" | "amber" | "green" | "graphite" }`
  or `{ "custom": "#RRGGBB" }`.
- `preferences.scrollBars` is `"system"`, `"whenScrolling"` (the default when
  left out) or `"minimal"`.
- `preferences.chatMinimap` is `true` (the default when left out) or `false`.
- `preferences.outlines` (optional) is
  `{ "width": 0.5–3, "color": "tone" | "accent" | "#RRGGBB", "opacity": 0–1 }`.
  Width moves in 0.5 steps and opacity is kept to two decimals; values outside
  the range are clamped with a warning. It is written only when it differs
  from what `readability.strongerOutlines` alone renders (width 1.5 when true,
  1 when false), and `strongerOutlines` is always written (true from 1.5), so
  themes that don't use it stay byte-identical and older builds come close.
- `preferences.activityHover` (optional) is
  `{ "color": "neutral" | "accent" | "#RRGGBB", "opacity": 0–1 }`. Left out
  means the shared hover wash. The color is also the
  `color.surface.activityHover` token, so a JSON override works too.
- `codeHighlightTheme` (optional) names the syntax highlighting theme for code
  blocks. `messages` (optional) has `showInlineAvatar` and `showAgentName`.
- Unknown keys are rejected so typos surface instead of silently doing
  nothing. A file with a newer `schemaVersion` is refused.

Example, with both:

```json
"preferences": {
  "activityHover": { "color": "accent", "opacity": 0.12 },
  "outlines": { "color": "#3A7BD5", "opacity": 0.6, "width": 2 },
  "readability": { "strongerOutlines": true }
}
```

## Compatibility

- `schemaVersion` stays 1: older builds drop library files with a newer
  schema, so the new keys are additive instead. Older builds read a theme
  with `outlines` or `activityHover` and ignore those keys, rendering Stronger
  Outlines from the flag.
- Store themes that use either key need format 9 (see Store).

### Store (workflows-registry) changes for format 9

The registry (`osaurus-ai/workflows-registry`) must accept format 9 themes
before any are published:

- `src/template.ts`: set `CURRENT_FORMAT_VERSION` to 9 and accept format 8 or
  9 for themes; require 9 when `preferences.outlines` or
  `preferences.activityHover` is present, as the app does.
- Add `outlines` and `activityHover` to `THEME_PREFERENCE_KEYS`, but not to
  `requireKeys`: the app omits them at their defaults and older apps never send
  them. Keep `readability.strongerOutlines` required.
- Validate `outlines.width` (0.5–3 in 0.5 steps), `outlines.color` (`tone`,
  `accent` or `#RRGGBB`), `outlines.opacity` (0–1), `activityHover.color`
  (`neutral`, `accent` or `#RRGGBB`) and `activityHover.opacity` (0–1).
- `themePreview()`: copy `outlines` and `activityHover` into the card preview;
  `apps/web/src/lib/theme-preview.ts` and `types.ts` draw the card border with
  the theme's width, color and opacity.
- Listings: show "Requires a newer Osaurus" on format 9 themes (optionally let
  clients send the highest format they read so older builds don't list them).
- Fixtures: Reading Room (format 8) must verify unchanged. Add the app's
  `theme-template-harbor-lines.json` (format 9) from
  `Packages/OsaurusCore/Tests/Workflow/RegistryFixtures/` with its hash from
  `expected_hashes.json`, and update `docs/API.md`.

## JSON overrides

**Edit JSON…** opens the theme file in a validating editor. `overrides.tokens`
sets design-library tokens directly, per mode (`light`, `dark`, or both).
Overrides win over the editor choices; **Reset to Preferences** removes them.

| Tokens                                              | Values                                      |
| --------------------------------------------------- | ------------------------------------------- |
| `color.*` (except `color.status.*`, `color.data.*`) | `#RRGGBB` or `#RRGGBBAA`                    |
| `material.window.tint`, `.fallback`                 | color                                       |
| `material.window.tintOpacity`                       | 0 to 1                                      |
| `material.window.nativeMaterial`, `.blending`       | one of the library's choices                |
| `font.family.ui`, `font.family.code`                | a font family name, or `system`             |
| `type.*`                                            | `{ "size", "lineHeight", "weight" }`; size 11 to 32 (12 minimum for body and caption styles), line height 1.1 to 1.8 × size, weight 100 to 900 |
| `stroke.default`, `stroke.focus`                    | 0.5 to 4                                    |
| `radius.*`                                          | 0 to 20 (`radius.pill` keeps its shape)     |
| `size.control.defaultHeight`, `.compactHeight`      | 24 to 48                                    |
| `size.row.minimumHeight`                            | 24 to 56                                    |
| `size.chat.avatar`                                  | 16 to 40                                    |
| `motion.duration.*`                                 | 0 to 0.6 seconds                            |
| `motion.spring`                                     | response 0 to 0.6, damping 0.1 to 1         |
| `motion.easing`                                     | `linear`, `easeIn`, `easeOut`, `easeInOut`  |

Out-of-range numbers are clamped with a warning. Wrong types, unknown tokens
and malformed colors are errors, reported with their line number, and the file
is not saved until they are fixed. Status and data-visualization colors are
not overridable so warnings and charts read the same in every theme.

A theme whose overrides bring text or controls below the contrast targets
still loads, but its card shows a **Low contrast** badge and the editor lists
each failing pair.

## Upgrading from Classic

Classic custom themes convert once on upgrade (`ClassicThemeMigrator`), keeping
their ids. Tone and accent are matched from the theme's colors; fonts, text
sizes, corner roundness, border width, motion, code highlighting and message
avatar settings carry over. The theme that was active stays active. Classic's
built-in Light, Dark, Osaurus Light, Osaurus Dark and Neon map to the Osaurus
theme in the matching appearance; Nord, Paper and Terminal map to the presets of
the same name. The Classic files stay where they were.

## Where it lives in code

- `Models/Theme/ThemeDocument.swift`: the file format.
- `Models/Theme/ThemePresets.swift`: the built-in themes.
- `Models/Theme/ThemeLibraryStore.swift`: the library on disk.
- `Models/Theme/Generator/ThemeGenerator.swift`: tones, the accent solver,
  high contrast and readability.
- `Models/Theme/Generator/ThemeTokenPolicy.swift`: JSON validation and ranges.
- `Models/Theme/Generator/ThemeCompiler.swift`: document to design snapshot,
  plus the contrast report.
- `Models/Theme/ClassicThemeMigrator.swift`: Classic conversion.
- `Views/Settings/ThemesView.swift`, `ThemeEditorSheet.swift`: the UI.
- `Views/DesignSystem/SettingsThemeKit.swift`: the kit pieces it is built from.
