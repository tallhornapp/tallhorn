# Quality dimensions

Score every string on these nine. Tag each finding with the dimension(s) it violates.

1. **Faithfulness.** The meaning matches the spec in `source-strings.md`: same action, same object, same scope ("this connection", "once", "for 5 minutes"). Adding or dropping a qualifier that changes what's true is 🔴 Critical.
2. **Naturalness.** Reads as if a native-speaking developer wrote it. No calques, no word-for-word syntax, no English word order.
3. **Register.** Polite/formal by default; Apple's own register for that language's macOS UI. Consistent within the locale (never mixing du and Sie).
4. **Tone.** Matches the spec's tone: neutral for labels, instructional for guidance, warning for destructive or production contexts, reassuring only where the spec says so. No enthusiasm the source doesn't have.
5. **Length.** Fits the slot's budget (voice cheat sheet). Column headers and buttons that overflow are 🔴 when they'd truncate a meaningful word, 🟡 otherwise.
6. **Terminology.** Apple's localized terms for system UI; one consistent rendering per database concept; MongoDB syntax, BSON types and product names untouched.
7. **Data safety and precision.** Read-only, production, secrets and agent-permission statements are categorical; destructive actions name the operation and object exactly. A weakened claim or a softened destructive verb is 🔴 Critical.
8. **Placeholders and format.** Every `%@`/`%lld`/`%lf`/positional specifier present, correctly typed, placed where the grammar needs it; `^[…](inflect: true)`, `\n`, `…` and Markdown kept. Broken placeholders are 🔴 Critical (`make strings` also refuses them).
9. **Consistency.** The same concept, verb and capitalization style across the locale (e.g. "Drop" is always the same verb; "collection" is always the same noun; button titles all follow the same case rule).

## Severity

- 🔴 **Critical**: wrong meaning, weakened data-safety claim, mislabeled destructive action, broken placeholder, UI-breaking overflow, missing key.
- 🟡 **Quality**: unnatural phrasing, wrong register, inconsistent term, awkward length.
- 🟢 **Polish**: a slightly better word, punctuation, rhythm.
