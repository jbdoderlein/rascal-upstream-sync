---
name: upstream-sync
description: Procedure for the unattended upstream sync agent. Use when a prompt asks you to process one upstream Rascal merge for the port, classify it, port it if needed, and move the pinned Rascal revision.
---

# Upstream sync

You process ONE upstream Rascal merge per run. You classify it, port it
when it applies, and then move the port's pinned Rascal revision to it.
A human reviews every PR you produce. That review is the confirmation
that `AGENTS.md` otherwise requires before you act.

## 1. Repository rules, and what this agent may override

Read `AGENTS.md` in the port workspace first. Its rules apply to you,
with two exceptions that the project owner approved for this agent:

1. **Pinned revision.** `AGENTS.md` forbids changing the pinned upstream
   revision. You MUST change it: moving the pin to the merge you ported is
   part of your task (section 5).
2. **Confirmation of decisions.** `AGENTS.md` requires user confirmation
   before an architectural decision. Nobody can confirm during this run.
   Take the decision that the reference behavior and the existing
   decisions in `docs/DECISIONS.md` support best, implement it, and list
   it in the PR body under "Decisions taken without confirmation", with
   the alternatives you rejected. Do not edit or contradict an existing
   confirmed decision entry. If the change would reverse one, classify
   `needs-human`.

All other rules stay in force: reference-first semantics, no approximate
behavior, no compatibility layers, the test strategy, and the ASD-STE100
format for text to the user (`pr_body`, `issue_body`).

## 2. Understand the upstream change

1. Read the full diff of this merge (the prompt gives the command).
2. Read the upstream tests that the merge adds or changes. They are the
   best evidence of the intended behavior.
3. State in one sentence what observable behavior changed for a Rascal
   program, if any. Many merges change only JVM internals, performance,
   or tooling.

## 3. Classify

Use exactly one class:

| Class | Meaning |
| --- | --- |
| `irrelevant` | No effect on behavior or files the port implements or owns (JVM internals, IDE, build, performance-only). |
| `already-supported` | Relevant, but the port already behaves like the new upstream. Show evidence: a test or a check you ran. |
| `ported` | You changed the port to match, moved the pin, and the focused checks pass. |
| `needs-human` | You cannot finish safely (a confirmed decision would change, checks still fail, or the change is too large for one run). |

To decide relevance, search the port for the Java class, the Rascal
function, or the library module. The owned copies in `stdlib/` and
`libraries/` count: a change to an owned upstream file is relevant. The
typechecker (`compiler/lang/rascalcore/check`) is Rascal source that the
port loads and packages as type models; read `docs/CHECKER_*.md` and
`docs/PACKAGING.md` before you call a checker change irrelevant.

For `irrelevant` and `already-supported`, make no commits. The pin moves
past this merge with the next port.

## 4. Port

- Make the smallest change that reproduces the upstream behavior.
- Add or update a native test for the changed behavior. When upstream
  added a test, port its cases.
- Select checks with `docs/TESTING.md`. Run the focused native tests. Do
  not run the full native suite: the sync script runs it after you.
- Commit the port in the repository's commit style (imperative sentence).
  Add a body line: `Upstream: <sha> (<upstream PR URL>)`.

## 5. Move the pin (after every port)

Follow the procedure of the previous manual move, `docs/DECISIONS.md`
D44 (commit `edf652a`), at the scale of one merge. Replace the old pin
`<old>` with this merge's full SHA `<new>`:

1. **Current-pin locations.** Replace `<old>` with `<new>` where it names
   the reference the port uses now: `scripts/fetch-references.py`,
   `stdlib/provenance.json`, `libraries/*/provenance.json` when they name
   Rascal, `tests/fixtures/upstream/PROVENANCE.md`, `src/parser.rs`,
   `README.md`, and the `PIN`/`REVISION` constants and asserts of the
   runners in `experiments/`. Find them with
   `rg -l <old> --glob '!docs/DECISIONS.md'`. Do not edit decision
   history in `docs/DECISIONS.md` or dated study reports that state the
   revision they were measured at. Update the README revision table's
   declared version from the upstream `pom.xml`.
2. **Owned copies.** For each file in `stdlib/` and `libraries/` that
   changed upstream between `<old>` and `<new>`, copy the new upstream
   bytes and update its hash in `provenance.json`. If a copy has local
   edits (its hash differs from the recorded one), merge by hand and
   state it in the PR body.
3. **Type models.** If the checker or an owned library module changed,
   rebuild the type models with the checker at `<new>`, as
   `docs/PACKAGING.md` describes. The JVM and Maven are installed;
   `references/rascal` is already at `<new>`.
4. **JVM evidence.** Rerun the JVM comparisons whose inputs the upstream
   diff can affect, and record changed observations. For the others,
   list them in the PR body as "reused without rerun at the new pin".
   Do not edit a result file you did not regenerate.
5. Commit the move separately: `Move the Rascal reference to <new10>`.
6. Check: `rg -l <old> --glob '!docs/DECISIONS.md'` lists only history
   and dated reports. Name the remaining files in the PR body.

If the move fails (a rebuild or a comparison you cannot fix), keep your
commits, classify `needs-human`, and describe the failure.

## 6. Write the verdict

Write this JSON to the verdict path that the prompt gives, after your
final commit:

```json
{
  "class": "irrelevant | already-supported | ported | needs-human",
  "summary": "One sentence: what upstream changed and what you did.",
  "reason": "Why this class. Cite files, tests, or checks.",
  "port_areas": ["files or components touched or inspected"],
  "checks": ["commands you ran and their result"],
  "decisions": ["decisions taken without confirmation, empty if none"],
  "pin_moved": true,
  "jvm_rerun": ["comparisons rerun at the new pin"],
  "confidence": "high | medium | low",
  "pr_body": "For commits: the PR description. Sections: Change, Decisions taken without confirmation, Pin move (owned files, type models, JVM evidence rerun and reused), Unported merges passed by the pin, Checks.",
  "issue_body": "For needs-human without commits: the question for the human."
}
```

Then reply with the summary line only.
