---
name: write-adr
description: Record an architecture decision for Bison as an ADR in docs/adr/ (numbered, status, context, decision, alternatives, consequences), and keep ARCHITECTURE.md's ADR table in sync. Use when a change picks between real alternatives (a dependency, a framework, a data format, a protocol, a security model, a build/distribution approach), reverses an earlier decision, or when the user says "record this decision" / "write an ADR".
---

# Write an ADR

1. Find the next number: `ls docs/adr/ | sort | tail -1`. Files are `NNNN-kebab-title.md`. The initial set, 0001–0013, is listed in `docs/ARCHITECTURE.md` §15. Create any of those that don't exist yet before adding new ones.
2. Write the file with this template. Keep it to about one page; link to research instead of repeating it.

```markdown
# NNNN. <Decision as a short imperative sentence>

- Status: Proposed | Accepted | Superseded by NNNN | Deprecated
- Date: YYYY-MM-DD
- Deciders: <user>, Claude
- Related: SPEC <IDs>, ARCHITECTURE §x, RESEARCH §y, spike S<n>

## Context
What forces are at play: requirements, constraints, facts measured in spikes (with numbers).

## Decision
What we will do, stated precisely enough that code review can check it.

## Alternatives considered
| Option | Pros | Cons | Why not |
|---|---|---|---|

## Consequences
Positive, negative, and follow-ups (new tasks, tests, monitoring, when to revisit).
```

3. Add or update the row in `docs/ARCHITECTURE.md` §15. If the decision changes a rule agents must follow, update `CLAUDE.md` too.
4. **Superseding:** never edit the decision of an Accepted ADR. Write a new ADR, and set the old one's status to "Superseded by NNNN".
5. Mark it **Proposed** until the user agrees, then **Accepted**.
