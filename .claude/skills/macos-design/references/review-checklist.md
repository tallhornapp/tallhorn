## 11. Design review checklist (run against screenshots of light and dark, key and inactive, macOS 15/26/27)

**Structure**
- [ ] Standard window chrome, no custom traffic lights. The title is content-specific (not "Bison"), the subtitle adds context, and the title is short.
- [ ] The sidebar has ≤2 levels, a persistent selection highlight, symbols following the accent, nothing critical at the bottom, and it can be hidden.
- [ ] The toolbar has ≤3 groups, symbols without borders, no text item touching a symbol item in one capsule, at most one tinted/prominent item on the trailing side, no empty glass capsules, and every item has a tooltip.
- [ ] Search sits top-trailing (or in the sidebar header). Nothing is drawn into the rounded bottom corners.
- [ ] The inspector is on the trailing side and toggleable. Split dividers are thin and panes have sensible minimums.
- [ ] No Settings button in the toolbar. Settings opens with ⌘, and has pane tabs, the pane name as the title, disabled zoom and minimize, and a fixed width.

**Liquid Glass and materials**
- [ ] No glass on content (rows, cells, cards, editors, badges). No glass on glass. No `.clear` variant.
- [ ] No custom backgrounds on toolbars, sidebars, sheets or popovers. The scroll edge effect is visible, not a manual divider plus opaque bar (on 26+).
- [ ] Custom floating glass is grouped in one container and has a macOS 15 material fallback that looks intentional.
- [ ] Dense tables use the hard edge effect. Only one edge style per pane.
- [ ] Custom corners near containers look concentric. No mismatched radii.

**Typography**
- [ ] Body is 13 pt SF Pro. Nothing below 10 pt. No light or thin weights.
- [ ] Data, IDs, JSON and code are in SF Mono. Numbers use monospaced digits and are right-aligned in columns.
- [ ] Title case for buttons, menus, headers and columns. Sentence case for descriptions. An ellipsis "…" on items that ask for more input. No ALL-CAPS section headers.
- [ ] Truncation is middle for paths and IDs and tail for prose, and a tooltip or inspector shows the full value. No truncated button or menu titles.

**Color and contrast**
- [ ] Only semantic or system colors. Both appearances look designed, not inverted.
- [ ] Text contrast ≥4.5:1 (≥3:1 for large or bold). Custom small text aims for 7:1.
- [ ] Accent used only for interactive or selected elements, and the UI still works with the user's accent set to graphite, red or yellow.
- [ ] Status never relies on color alone. Syntax colors are readable in dark mode and Increase Contrast.
- [ ] Inactive window: accents and selection de-emphasize (gray selection), and custom views dim.

**Controls and density**
- [ ] No clipped controls (Tahoe heights). Standard control sizes, with `.small` in inspectors and `.extraLarge` only for rare hero actions.
- [ ] Hit targets ≥20×20 pt. Spacing is consistent: about 20 pt window margins, 8 pt between related controls, 12–20 pt between groups.
- [ ] Forms: `.grouped` for settings and inspectors, `.columns` with right-aligned labels for dialogs, and label/value alignment is clean.
- [ ] No switches or checkboxes in the toolbar or status bar.

**Menus and keyboard**
- [ ] The menu bar has App/File/Edit/View/[Bison menus]/Window/Help in order. Standard items are present. Unavailable items are disabled, not hidden. Show/Hide labels reflect state.
- [ ] Every toolbar and context-menu action exists in the menu bar with a shortcut where frequent. Standard shortcuts aren't repurposed. The modifier order is ⌃⌥⇧⌘.
- [ ] Menu bar commands are text-only. Context-menu icons are all-or-none per group and use standard symbols. Context menus hide irrelevant items and show no shortcuts.
- [ ] A Tab-key walk reaches every control. Focus rings are visible on fields, and the list focus uses the selection highlight. Esc cancels sheets and popovers, and Return triggers the default.

**States and feedback**
- [ ] Empty panes use ContentUnavailableView with one action. Loading uses a spinner (small, unlabeled) or a determinate bar with specific text and Cancel.
- [ ] Errors are inline where possible. Alerts only for blocking or irreversible cases, with a specific verb button, Cancel, and no "Error" title. No alert at launch.
- [ ] Undo works and is named in the Edit menu. Irreversible server deletes are confirmed with a count.
- [ ] Sheets: one at a time, a Cancel + default pair, sized to the content.

**Accessibility**
- [ ] Icon-only controls have labels and tooltips. Table columns have headers. Tree nodes expose their expanded state.
- [ ] Reduce Motion stops repeating animations. Reduce Transparency and Increase Contrast don't break custom surfaces. Tinted/opaque glass settings still look right.

**App icon**
- [ ] A full-bleed squircle design from an Icon Composer `.icon` (no system gray plate), recognizable at 16–32 pt, with good Dark/Clear/Tinted variants and no baked-in shadows or gloss.

---

