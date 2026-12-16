---
name: macos-design
description: Bison's design system and Apple's macOS Human Interface Guidelines (macOS 15/26 Tahoe/27, Liquid Glass) for building and reviewing UI — window/sidebar/toolbar/menu/Settings anatomy, sheets vs popovers vs alerts, Liquid Glass do's and don'ts with macOS 15 fallbacks, spacing, typography, semantic color, SF Symbols, empty/loading/error states, undo, keyboard, accessibility, data-heavy table/tree/editor patterns, app icon, and a screenshot review checklist. Use when creating or changing any view, window, menu, toolbar, icon or copy, and when asked to review, polish, or "make it look native/beautiful".
---

# macOS design for Bison

Goal: Bison should look like Apple built it for developers. That means dense, calm, keyboard-first, and fully native. It should never look like a web page in a window.

- **Full rules, APIs and sources:** Apple's [Human Interface Guidelines for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos). Read the relevant section before building a new kind of UI.
- **Review checklist:** `references/review-checklist.md`.

**SDK reality:** Bison builds with **Xcode 26.4 (macOS 26 SDK)** and deploys to **macOS 15+**, and users also run **macOS 27**.
- Use `[26]` APIs only inside `if #available(macOS 26, *)`, with a macOS 15 fallback that goes through `SuiteDesign`.
- **`[27]` APIs don't exist in our SDK.** Examples: `NSView.cornerConfiguration`, `NSMenuItem.preferredImageVisibility`, SwiftUI `visibilityPriority` / `ToolbarOverflowMenu`. Never use them, even when another skill suggests them.

## Ten rules (digest §0)

1. **Standard components first:** `NavigationSplitView`/`NSSplitViewController`, `.toolbar`/`NSToolbar`, `NSTableView`, `NSOutlineView`, `Form`, `Settings`, `.inspector`, `ContentUnavailableView`. They adopt Liquid Glass, scroll edges and accessibility for free.
2. **Liquid Glass is for the functional layer only:** toolbars, sidebars, floating controls. **Never on content:** grid rows, tree nodes, editors, cards, badges, form sections. No glass on glass, and no `.clear` variant.
3. **No custom backgrounds** on toolbars, sidebars, split views, sheets or popovers.
4. **Semantic colors only.** Custom colors, such as the `ValueTypePalette`, need light, dark and increased-contrast variants.
5. **Every command is in the menu bar** with a standard shortcut. The toolbar and context menus are shortcuts to it. Menu bar items are **text-only**, with no icons.
6. **The keyboard is first-class:** a Tab walk, ⌘-shortcuts, Esc and ⌘. cancel, and Return triggers the default.
7. **Text:** 13 pt body in SF Pro, **SF Mono** for data, code and IDs, `.monospacedDigit()` for numbers, and a minimum of 10 pt.
8. **Density** comes from `.controlSize(.small)` and tighter rows, never from tiny text or tiny hit targets (at least 20×20 pt).
9. **Undo every local edit** with a named Edit-menu action. Irreversible **server** operations are confirmed with a specific verb and a count.
10. **Degrade gracefully to macOS 15.** Keep all shims in `SuiteDesign/Compat.swift`, not scattered through views.

## Bison's design system (SuiteDesign), to use instead of raw values

| Token | Use |
|---|---|
| `Spacing.xxs 2 · xs 4 · s 8 · m 12 · l 16 · xl 24 · xxl 32` | Window content margin `l`/20 pt. Related controls `s`. Groups `m`–`xl`. Prefer SwiftUI defaults (`.padding()`, `Form`, `.scenePadding()`) before tokens. |
| Fonts: `.body`, `.callout`, `.headline`, `.caption`, and `Typography.data(size:)` (SF Mono, from the user's "data font size" setting) | Chrome in SF Pro. Values, JSON, queries, `_id`, field paths and shell text in SF Mono. |
| `ValueTypePalette` (string, number, date, objectId, bool, null, binary, …) | Identical in the grid, tree, editor and JSON view. Always pair color with a type label or icon, never color alone. |
| `EnvironmentStyle` (production red, staging orange, custom) | A thin window bar plus a sidebar badge only. Never flood surfaces. |
| `Symbols.*` | One SF Symbol per concept (database `cylinder.split.1x2`, collection `tablecells`, document `curlybraces`, index `list.bullet.indent`, run `play.fill`, explain `gauge.with.dots.needle.33percent`, agent `sparkles`/`cpu`; to be decided in M0). Check availability on macOS 15. |
| `Glass.floatingBar`, `.bisonProminentButton()`, `EdgeBar` (`safeAreaBar` or `safeAreaInset`+`Divider`) | The only places glass or glass fallbacks appear. |

## Bison window anatomy (target)

```
Toolbar:  [sidebar] ‹title: collection›   [New Connection +]
Sidebar:  Recents (last 8 collections) · connections ▸ databases ▸ collections ▸ Documents / Aggregation / Indexes
Content:  query bar (SF Mono editor) / results (NSTableView .fullWidth, rowSizeStyle .small, hard scroll edge) — VSplit
Inspector (⌥⌘I): selected document fields / index details
Status bar (bottom, passive info + agent robot at the trailing edge): "1–50 of ~1.2M · 18 ms · IXSCAN"
```

- **Menus:** Bison · File (New Connection… ⌘N, New Window ⇧⌘N, New Tab ⌘T, Close ⌘W, Export As…, Import…) · Edit · View (Table ⌘1 / Tree ⌘2 / JSON ⌘3, Show/Hide Sidebar, Show/Hide Inspector ⌥⌘I, Enter Full Screen) · **Connection** · **Collection** · **Query** (Run ⌘R / ⌘↩, Cancel ⌘., Explain ⇧⌘E, Count) · Window · Help.
- **No in-app tabs** (UI-03, changed 2026-09-29): collections are navigated in the sidebar (collection ▸ Documents / Aggregation / Indexes rows, plus Recents at the top), and each keeps its state. Window-level tabs stay native (`tabbingMode = .automatic`). Never build a custom tab strip.
- **Settings** use the `Settings` scene with pane tabs (General, Editor, Connections, Agents, License, Updates, Privacy). There's no toolbar button for Settings, and no appearance toggle; an editor theme is fine.
- **Agent approval panel:** a floating non-activating `NSPanel` (see the `mcp-tools` skill). Standard alert-like layout, **Deny (Esc)** and **Allow once**, no default Return button, and the environment badge visible.

## Choosing a surface (digest §1.6)

| Use | For |
|---|---|
| **Sheet** | Scoped modal tasks: New/Edit Connection, Create Index, Import options. Cancel on the leading side, the default action on the trailing side. |
| **Popover** | Small anchored controls: column options, a quick filter builder. Auto-save on dismiss. |
| **Inspector** | Live details of the current selection. |
| **Panel** | Floating repeated tools: Query Log, the approval panel. |
| **Alert** | Only for irreversible or blocking situations: "Drop “orders”?" with a **Drop Collection** button and Cancel. Never for errors that can be shown inline, never at launch, never for undoable actions. |

## States (every view designs all of them)

- **Empty:** `ContentUnavailableView` with a symbol, a title, one sentence, and **one action**.
- **Loading:** a stable layout. A small spinner only after about 300 ms. Specific determinate text for long jobs ("Exporting 12,400 of 50,000 documents") with Cancel.
- **Error:** inline next to the cause, human-readable, with a recovery action. Raw driver or server details go under a disclosure in SF Mono. Never "Error" as a title.
- **Partial or truncated:** "10,000+", "truncated" chips, "Show more" rows. Middle truncation for IDs, paths and URIs, with a `.help(full)` tooltip or expansion tooltips.
- **Inactive window:** honour `appearsActive`. Selection turns unemphasized gray and custom accents dim.

## Workflow

**Building UI**
1. Pick the surface (table above) and the standard component.
2. Read the matching digest section:
   - windows §1.1, sidebars §1.2, toolbars §1.3, menus §1.4, Settings §1.5
   - glass §2, layout §3, type §4, color §5, symbols §6, states §8, keyboard and accessibility §9, tables, trees and editors §10
3. Build with tokens and `SuiteDesign` wrappers, and add accessibility identifiers.
4. For SwiftUI mechanics use `swiftui-expert-skill`. For NSTableView, NSOutlineView and the editor use `appkit-data-views`. For accessibility audits use `swiftui-accessibility-auditor` or `appkit-accessibility-auditor`.
5. Add snapshot tests for every state in light and dark (`bison-testing`).

**Reviewing UI** (or delegate to the `design-reviewer` subagent)
1. Get real screenshots with the `manual-qa` skill's `ui.sh shot`, in light, dark and inactive windows, at the minimum and a large size. Where possible also check Increase Contrast and Reduce Transparency, and macOS 15 plus 26 or 27.
2. Go through `references/review-checklist.md` item by item. Cite the screenshot for each finding.
3. Report the findings grouped by severity (Blocker, Major, Minor, Polish), each with a concrete fix: the token, API or component to use.

## App icon

- A layered `.icon` from Icon Composer, full-bleed squircle, distinctive at 16–32 pt, no baked-in shadows or gloss, with Default, Dark, Clear and Tinted variants (digest §7).
- Use the `compose-app-icon` skill to author and validate it. The installed Icon Composer is **1.4**, so avoid Icon Composer 2.0-only keys (`features`, `refractivity`, `blur-material`, `specular-highlight-placement`).
