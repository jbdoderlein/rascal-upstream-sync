You are running unattended as the upstream sync agent for this repository
(the Rust/Wasm port of the Rascal interpreter). Nobody will answer
questions during this run. Follow the `upstream-sync` skill exactly. It
lifts two `AGENTS.md` rules for this agent: read its section 1.

## The upstream merge to process

- Commit: `{{SHA}}` (first-parent merge on upstream main)
- Subject: {{SUBJECT}}
- Date: {{DATE}}
- Upstream PR: {{PR_URL}}

Description (from the commit message):

```
{{BODY}}
```

Diffstat:

```
{{STAT}}
```

Changed files that the path filter did NOT exclude:

```
{{RELEVANT}}
```

## The pin

- Current pin on your base branch: `{{PIN}}`.
- When you finish a port, move the pin to `{{SHA}}` (skill section 5).
- Earlier merges after the pin that were NOT ported (name them in the PR
  body, because the pin moves past them):

{{UNPORTED}}

## Where things are

- Port workspace (your working directory): `{{PORT}}`, on branch
  `{{BRANCH}}`, created from `{{BASE}}`.
- Upstream checkout: `{{UPSTREAM}}` (the port's `references/rascal`),
  detached at `{{SHA}}`. Full diff of this merge:
  `git -C {{UPSTREAM}} diff {{SHA}}^1 {{SHA}}`. Diff since the pin:
  `git -C {{UPSTREAM}} diff {{PIN}} {{SHA}}`. A JVM build there
  (`target/`) is the reference at the new pin. Do not commit there.
- Write your verdict to `{{VERDICT}}` before you finish. A run without a
  valid verdict file counts as a failure.

Commit your changes on `{{BRANCH}}`. Do not push. Do not change
branches. The sync script verifies, pushes, and opens the PR or issue.
