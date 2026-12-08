# rascal-upstream-sync

An experiment: a daily, unattended [rhema](https://github.com/vhaudiquet/rhema)
agent keeps [rascal-wasm-interpreter](https://github.com/jbdoderlein/rascal-wasm-interpreter)
in step with upstream [Rascal](https://github.com/usethesource/rascal), and
logs enough to judge, after six months, whether that works.

## How it works

The script does the bookkeeping. The agent makes the decisions about one
upstream merge at a time.

```
systemd timer (daily) ──► bin/sync run ──► docker run --rm rascal-sync
                                             │
  for each new first-parent merge on upstream main (max N per day):
    1. path filter (config/skip-paths.txt) ── all paths skipped? ─► ledger: skipped
    2. branch sync/<sha> from main, or stacked on the newest open sync PR
       references/rascal checked out at the merge
    3. rhema run (skill: agent/upstream-sync/SKILL.md)
         classify: irrelevant | already-supported | ported | needs-human
         ported ─► port + tests + move the pin to this merge (D44 procedure)
         writes a verdict JSON
    4. script: VERIFY_CMD on the branch, baseline on main
    5. commits ─► push + PR (draft if checks regress or not "ported")
       needs-human, no commits ─► issue
    6. ledger row, run files, cursor advance, commit to the data repository
```

The unit of work is one **first-parent merge** (one upstream PR, about 18
per week). Per-merge runs give a clean cost and an outcome per change.

### The pin, and the AGENTS.md override

The port's `AGENTS.md` forbids moving the pinned Rascal revision and
requires confirmation before architectural decisions. The skill lifts
both rules for this agent:

- After each port it **moves the pin** to that merge, following D44's
  procedure: current-pin locations, owned `stdlib/`/`libraries/` copies
  with their hashes, type models when the checker or library changed,
  and a rerun of the affected JVM comparisons. Decision history and
  dated reports keep the old SHA.
- It **takes decisions itself** and lists them in the PR under
  "Decisions taken without confirmation". Your PR review is the
  confirmation. It still stops at `needs-human` rather than reverse a
  confirmed decision.

So the port's own rules match what the agent does, add a decision entry
to the port, for example:

> **D4x. Upstream sync agent.** Status: confirmed by the user on <date>.
> The upstream sync agent (rascal-upstream-sync) moves the pinned Rascal
> revision to each merge it ports, by the D44 procedure, and takes
> implementation decisions without prior confirmation. It lists them in
> its PR. A merged sync PR confirms its decisions.

Two consequences:

- **Stacked PRs.** Every sync PR changes the same pin lines, so a new
  branch builds on the newest *open* sync PR (`--base` is that branch).
  Merge them in order. Enable "Automatically delete head branches" so
  GitHub retargets the next PR to `main` after each merge. Close a PR
  and the next run starts from `main` again.
- **The pin moves past skipped work.** `irrelevant` and
  `already-supported` merges make no PR. The next port's pin move covers
  them. A `needs-human` merge also gets passed; the PR body lists it
  under "Unported merges passed by the pin".

### Security

`rhema run` approves every command (`AllowAll`). The container is the
boundary: a fresh container per run, the repository mounted read-only.
The agent process runs **without `GH_TOKEN`**, so it can commit but
cannot push; only the script pushes. Use a fine-grained token scoped to
the port repository, and protect `main`. The agent does see the model
API key. The script redacts the values of `*KEY*`/`*TOKEN*` variables
from run logs before it commits them.

## Setup on the server

```sh
git clone <this repo> /opt/rascal-upstream-sync && cd /opt/rascal-upstream-sync
cp config/sync.env.example sync.env && $EDITOR sync.env   # GH_TOKEN, model key, SYNC_STATE_DIR
bin/sync build                  # rhema from a pinned tag + Rust/wasm, JDK 17, Maven, gh
bin/sync login                  # optional: store a rhema login instead of an env key
bin/sync check                  # preflight (see below)
bin/sync check --full           # + build the port and record a baseline
bin/sync plan                   # what is pending, what the filter skips
bin/sync run --dry-run --limit 1   # one real agent run: logged, nothing pushed
```

When the dry runs look right, try one live merge, then enable the timer:

```sh
bin/sync run --commit <sha>     # live, one merge, does not move the cursor
sudo cp systemd/rascal-sync.* /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now rascal-sync.timer
```

The cursor starts at `START_COMMIT`, the port's pin (`01991b1c25`).
Upstream has already merged about 18 PRs since then: that backlog is the
first real material for the experiment. `MAX_COMMITS_PER_RUN` limits
how many merges one run handles.

## Manual trigger

The timer runs `bin/sync run`. A human runs the same command:

| Command | Effect |
| --- | --- |
| `bin/sync check [--full]` | Tools, config, GitHub token and push access, branch protection, clones, cursor, a model round trip, and that the agent environment has no GitHub token. `--full` also verifies the port. |
| `bin/sync plan` | Pending merges with the filter verdict (`skip`, `agent(n files)`, `done`). |
| `bin/sync run` | The daily job. |
| `bin/sync run --dry-run [--limit N]` | The agent works and everything is logged with mode `dry`. No push, PR, issue, or cursor move. Dry runs stack only on their own branches. |
| `bin/sync run --commit SHA` | Process one merge now (mode `manual`). The cursor does not move, and a later run does not redo it. Add `--dry-run` to keep it local. |
| `bin/sync outcomes` | Refresh PR and issue states (`run` does this first). |
| `bin/sync report` | Markdown summary. `--all` includes dry runs. |
| `bin/sync note <sha or url> <text>` | Record a review note; `#tags` become tags. |
| `bin/sync shell` | A shell in the container, to inspect `/state`. |

Scripts, prompt, skill and filter are mounted from this checkout, so an
edit applies to the next run without a rebuild. The ledger records a
hash of the prompt and the skill, so changes to them are visible in the
data.

## The experiment log

`$SYNC_STATE_DIR/data` is a git repository with one commit per run (set
`DATA_REMOTE` to push it). See `lib/data-README.md` for the files. The
main dataset is `ledger.jsonl`, one row per upstream merge:

- the upstream merge: SHA, PR, date, size, filter result;
- the verdict: class, reason, decisions, confidence;
- the agent: rhema version, model, thinking, steps, cost, duration, exit code;
- the change: base, commits, size, pin before and after;
- verification on the branch, and the baseline on `main`;
- the PR or issue URL.

`outcomes.jsonl` adds what you did with each PR: merged, closed, and
whether you edited it before the merge (`edited`). Use
`bin/sync note` while you review to tag failure modes (`#wrong-triage`,
`#bad-pin-move`, `#semantics`). Tagging them later is much harder.

Metrics `bin/sync report` gives: classes and cost per class, PR
acceptance and edits, lag from upstream merge to port merge, pin moves,
regressions against the baseline, a month-by-month table, and the
configurations used (rhema, model, skill hash).

Record your review time somewhere too, even roughly (a `#review-15m`
tag works). It is the real cost of the system.

## Tuning knobs

- `config/skip-paths.txt`: keep it conservative. A wrong skip leaves no
  trace; a wrong triage costs one cheap run. Look at the skipped rows
  in the report from time to time.
- `RHEMA_MODEL`, `RHEMA_THINKING`, `MAX_STEPS`, `AGENT_TIMEOUT`.
- `VERIFY_CMD`: the full native suite by default. The agent runs only
  focused checks, as `docs/TESTING.md` requires.
- `RHEMA_REF`: the harness version. Change it rarely. Every bump shows
  up in the configurations table.
