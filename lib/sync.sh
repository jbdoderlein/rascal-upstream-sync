#!/usr/bin/env bash
# The container entry point. Every command the timer runs is also a
# command a human can run, with the same code path.
#
#   check [--full]                  preflight: config, tokens, clones, model, (build)
#   plan                            list pending upstream merges and the filter verdict
#   run [--dry-run] [--limit N] [--commit SHA]
#                                   process pending merges (the daily job)
#   outcomes                        refresh PR/issue states into outcomes.jsonl
#   report [--all]                  summarize the experiment log (markdown)
#   note <sha|pr-url> <text...>     attach a human note (#tags become tags)
#   login                           run rhema's onboarding to store a login
#   shell                           a shell in the container, env loaded
#
# --dry-run: the agent works, everything is logged under mode "dry", but
# nothing is pushed, no PR or issue is opened, the cursor does not move.
# --commit SHA: process that upstream merge now, whatever the cursor
# says; the cursor does not move, and the daily run will not redo it.
set -euo pipefail

SYNC_HOME=${SYNC_HOME:-$(cd "$(dirname "$0")/.." && pwd)}
STATE=${STATE:-/state}
if [ -f "${SYNC_ENV_IN:-/run/sync.env}" ]; then
  set -a; . "${SYNC_ENV_IN:-/run/sync.env}"; set +a
fi

WORK=$STATE/work
DATA=$STATE/data
PORT=$WORK/port
UP=$WORK/upstream
OUT=$WORK/out
PORT_BRANCH=${PORT_BRANCH:-main}
UPSTREAM_BRANCH=${UPSTREAM_BRANCH:-main}
MAX_STEPS=${MAX_STEPS:-300}
AGENT_TIMEOUT=${AGENT_TIMEOUT:-2h}
MAX_COMMITS_PER_RUN=${MAX_COMMITS_PER_RUN:-4}
VERIFY_CMD=${VERIFY_CMD:-cargo test --release --quiet}
VERIFY_TIMEOUT=${VERIFY_TIMEOUT:-90m}
LABEL=upstream-sync

log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "error: $*"; exit 1; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

lock() {
  mkdir -p "$STATE"
  exec 9>"$STATE/.lock"
  flock -n 9 || die "another sync is running (lock $STATE/.lock)"
}

# --- setup ------------------------------------------------------------

ensure_git_identity() {
  git config --global user.name >/dev/null || git config --global user.name "${SYNC_GIT_NAME:-rascal-upstream-sync}"
  git config --global user.email >/dev/null || git config --global user.email "${SYNC_GIT_EMAIL:-rascal-upstream-sync@users.noreply.github.com}"
  # Pushes authenticate through gh, which reads GH_TOKEN. The agent runs
  # without GH_TOKEN, so it can commit but not push.
  git config --global credential.https://github.com.helper '!gh auth git-credential'
}

ensure_clones() {
  mkdir -p "$WORK" "$OUT"
  ensure_git_identity
  if [ ! -d "$UP/.git" ]; then
    log "cloning upstream (blobless) $UPSTREAM_URL"
    git clone -q --filter=blob:none --no-checkout "$UPSTREAM_URL" "$UP"
  fi
  git -C "$UP" fetch -q origin "$UPSTREAM_BRANCH"
  if [ ! -d "$PORT/.git" ]; then
    log "cloning port $PORT_REPO"
    git clone -q "https://github.com/$PORT_REPO" "$PORT"
  fi
  git -C "$PORT" fetch -q --prune origin
}

ensure_data() {
  mkdir -p "$DATA/runs"
  if [ ! -d "$DATA/.git" ]; then
    git -C "$DATA" init -q -b main
    cp "$SYNC_HOME/lib/data-README.md" "$DATA/README.md"
    touch "$DATA/ledger.jsonl" "$DATA/outcomes.jsonl" "$DATA/baselines.jsonl" "$DATA/notes.jsonl"
    git -C "$DATA" add -A && git -C "$DATA" commit -q -m "Start the experiment log"
  fi
}

data_commit() {
  git -C "$DATA" add -A
  git -C "$DATA" diff --cached --quiet || git -C "$DATA" commit -q -m "$1"
  if [ -n "${DATA_REMOTE:-}" ]; then
    git -C "$DATA" push -q "$DATA_REMOTE" HEAD:main || log "warning: data push failed"
  fi
}

cursor() { cat "$DATA/cursor" 2>/dev/null || echo "${START_COMMIT:?set START_COMMIT}"; }

pending() {
  git -C "$UP" rev-list --first-parent --reverse "$(cursor)..origin/$UPSTREAM_BRANCH"
}

skip_specs() {
  grep -v '^[[:space:]]*#' "$SYNC_HOME/config/skip-paths.txt" | sed '/^[[:space:]]*$/d' \
    | sed 's/^/:(exclude,glob)/'
}

# Prints the files the filter does not skip (empty: skip the merge).
unskipped_files() {
  local sha=$1 specs
  mapfile -t specs < <(skip_specs)
  git -C "$UP" diff --name-only "$sha^1" "$sha" -- . "${specs[@]}"
}

pr_number() {
  sed -nE 's/.*\(#([0-9]+)\)$/\1/p; s/^Merge pull request #([0-9]+).*/\1/p' <<<"$1" | head -1
}

already_done() {
  jq -e --arg s "$1" 'select(.mode != "dry" and .upstream.sha == $s
    and (.verdict.class | IN("backend-error") | not))' "$DATA/ledger.jsonl" >/dev/null 2>&1
}

rhema_flags() {
  local f=()
  [ -n "${RHEMA_PROFILE:-}" ] && f+=(--profile "$RHEMA_PROFILE")
  [ -n "${RHEMA_MODEL:-}" ] && f+=(-m "$RHEMA_MODEL")
  [ -n "${RHEMA_THINKING:-}" ] && f+=(--thinking "$RHEMA_THINKING")
  [ ${#f[@]} -eq 0 ] || printf '%s\n' "${f[@]}"
}

agent_env() { env -u GH_TOKEN -u GITHUB_TOKEN -u GH_ENTERPRISE_TOKEN "$@"; }

# --- verification -----------------------------------------------------

# Runs VERIFY_CMD in $PORT; prints {"exit_code","duration_s","passed","failed","ignored"}.
verify() {
  local logf=$1 start rc
  start=$(date +%s)
  set +e
  (cd "$PORT" && timeout --kill-after=1m "$VERIFY_TIMEOUT" bash -c "$VERIFY_CMD") >"$logf" 2>&1
  rc=$?
  set -e
  python3 - "$logf" "$rc" "$(( $(date +%s) - start ))" <<'PY'
import json, re, sys
text = open(sys.argv[1], errors="replace").read()
p = f = i = 0
for m in re.finditer(r"test result: \w+\. (\d+) passed; (\d+) failed; (\d+) ignored", text):
    p += int(m[1]); f += int(m[2]); i += int(m[3])
print(json.dumps({"exit_code": int(sys.argv[2]), "duration_s": int(sys.argv[3]),
                  "passed": p, "failed": f, "ignored": i}))
PY
}

# The verification result of the current PORT_BRANCH head, computed once per head.
baseline() {
  local head row dir
  head=$(git -C "$PORT" rev-parse "origin/$PORT_BRANCH")
  row=$(jq -c --arg h "$head" 'select(.main_sha == $h)' "$DATA/baselines.jsonl" | tail -1)
  if [ -z "$row" ]; then
    log "baseline: verifying $PORT_BRANCH at ${head:0:10}"
    git -C "$PORT" checkout -q -f --detach "$head"
    git -C "$PORT" clean -fdq
    dir=$DATA/baselines; mkdir -p "$dir"
    row=$(verify "$dir/${head:0:10}.log" | jq -c --arg h "$head" --arg t "$(now)" \
      --arg c "$VERIFY_CMD" '{ts: $t, main_sha: $h, cmd: $c} + .')
    echo "$row" >>"$DATA/baselines.jsonl"
  fi
  echo "$row"
}

# --- one upstream merge -----------------------------------------------

render_prompt() {
  python3 - "$SYNC_HOME/agent/prompt.md" "$@" <<'PY'
import sys
text = open(sys.argv[1]).read()
for pair in sys.argv[2:]:
    k, v = pair.split("=", 1)
    text = text.replace("{{" + k + "}}", v)
print(text)
PY
}

redact() {
  python3 - "$1" <<'PY'
import os, pathlib, re, sys
secrets = {k: v for k, v in os.environ.items()
           if re.search(r"(KEY|TOKEN|SECRET|PASSWORD)", k) and len(v) >= 8}
for path in pathlib.Path(sys.argv[1]).rglob("*"):
    if not path.is_file():
        continue
    try:
        text = path.read_text()
    except (UnicodeDecodeError, OSError):
        continue
    new = text
    for k, v in secrets.items():
        new = new.replace(v, f"[REDACTED:{k}]")
    if new != text:
        path.write_text(new)
PY
}

# The upstream checkout the agent works with lives where the port's own
# scripts expect it (references/rascal, git-ignored), detached at the
# merge, so a JVM reference built there matches the moved pin. Its
# ignored build output (target/) survives between runs.
prepare_reference() {
  local sha=$1 ref=$PORT/references/rascal
  if [ ! -d "$ref/.git" ]; then
    log "cloning the JVM reference checkout into the port"
    mkdir -p "$PORT/references"
    git clone -q --filter=blob:none --no-checkout "$UPSTREAM_URL" "$ref"
  fi
  git -C "$ref" fetch -q origin "$UPSTREAM_BRANCH"
  git -C "$ref" checkout -q -f --detach "$sha"
  git -C "$ref" clean -fdq
}

# The pinned Rascal revision recorded in the port at a revision.
pin_at() {
  git -C "$PORT" show "$1:stdlib/provenance.json" 2>/dev/null | jq -r '.revision // empty'
}

# Merges between the pin and this one that the agent did not port: the
# pin moves past them, so the PR must name them.
unported_between() {
  local from=$1 to=$2 out
  [ -n "$from" ] || { echo "unknown (no pin found)"; return; }
  out=$(git -C "$UP" rev-list --first-parent "$from..$to^" 2>/dev/null \
    | jq -R . | jq -sr --slurpfile l "$DATA/ledger.jsonl" '
        . as $range
        | [$l[] | select(.mode != "dry" and (.upstream.sha | IN($range[]))
              and (.verdict.class | IN("needs-human","no-verdict","agent-error","timeout")))]
        | map("- \(.upstream.sha[0:10]) \(.upstream.subject) (\(.verdict.class)\(if .issue then ", " + .issue elif .pr then ", " + .pr else "" end))")
        | join("\n")')
  echo "${out:-none}"
}

ensure_label() {
  gh label create "$LABEL" -R "$PORT_REPO" --color 5319e7 \
    --description "Opened by the upstream sync agent" >/dev/null 2>&1 || true
}

# Returns 3 when the model backend failed: the caller stops the run and
# leaves the cursor, so the merge is retried next time.
process_one() {
  local sha=$1 mode=$2 run_dir=$3
  local short=${sha:0:10} dir subject date pr files stat branch
  dir=$run_dir/$short; mkdir -p "$dir"
  subject=$(git -C "$UP" log -1 --format=%s "$sha")
  date=$(git -C "$UP" log -1 --format=%cI "$sha")
  pr=$(pr_number "$subject")
  stat=$(git -C "$UP" diff --numstat "$sha^1" "$sha" | awk '{a+=$1; d+=$2; n++} END {printf "{\"files\":%d,\"insertions\":%d,\"deletions\":%d}", n, a, d}')
  local upstream_json
  upstream_json=$(jq -n --arg sha "$sha" --arg subject "$subject" --arg date "$date" \
    --arg pr "$pr" --argjson stat "$stat" --arg url "$UPSTREAM_URL" \
    '{sha: $sha, subject: $subject, date: $date,
      pr: (if $pr == "" then null else ($pr | tonumber) end),
      pr_url: (if $pr == "" then null else "\($url)/pull/\($pr)" end)} + $stat')

  files=$(unskipped_files "$sha")
  if [ -z "$files" ]; then
    log "$short skipped by filter: $subject"
    jq -nc --arg t "$(now)" --arg m "$mode" --argjson u "$upstream_json" --arg r "${run_dir#"$DATA"/}" \
      '{ts: $t, mode: $m, run: $r, upstream: $u, filter: "skipped",
        verdict: {class: "skipped", summary: "All changed paths match config/skip-paths.txt"}}' \
      | tee "$dir/meta.json" >>"$DATA/ledger.jsonl"
    return 0
  fi
  printf '%s\n' "$files" >"$dir/relevant-files.txt"

  log "$short agent: $subject"
  branch=sync/$short
  # Every port moves the pin, so consecutive PRs touch the same lines:
  # stack the new branch on the newest open sync PR (STACK holds its
  # branch name; empty means PORT_BRANCH).
  local base_branch=${STACK:-$PORT_BRANCH} base_ref
  if [ "$mode" = dry ] && [ -n "${STACK:-}" ]; then base_ref=$STACK; else base_ref=origin/$base_branch; fi
  git -C "$PORT" rev-parse -q --verify "$base_ref^{commit}" >/dev/null \
    || { base_branch=$PORT_BRANCH; base_ref=origin/$PORT_BRANCH; }
  git -C "$PORT" checkout -q -f -B "$branch" "$base_ref"
  git -C "$PORT" clean -fdq
  mkdir -p "$PORT/.agents/skills/upstream-sync"
  cp "$SYNC_HOME/agent/upstream-sync/SKILL.md" "$PORT/.agents/skills/upstream-sync/SKILL.md"
  grep -qx '/.agents/skills/upstream-sync/' "$PORT/.git/info/exclude" 2>/dev/null \
    || echo '/.agents/skills/upstream-sync/' >>"$PORT/.git/info/exclude"
  prepare_reference "$sha"
  rm -f "$OUT/verdict.json"
  local pin_before
  pin_before=$(pin_at HEAD)

  render_prompt \
    "SHA=$sha" "SHORT=$short" "SUBJECT=$subject" "DATE=$date" \
    "PR_URL=$(jq -r '.pr_url // "none"' <<<"$upstream_json")" \
    "UPSTREAM=$PORT/references/rascal" "PORT=$PORT" "BRANCH=$branch" "BASE=$base_branch" \
    "PIN=$pin_before" "VERDICT=$OUT/verdict.json" \
    "UNPORTED=$(unported_between "$pin_before" "$sha")" \
    "STAT=$(git -C "$UP" diff --stat=120 "$sha^1" "$sha" | tail -40)" \
    "RELEVANT=$(head -60 <<<"$files")" \
    "BODY=$(git -C "$UP" log -1 --format=%b "$sha" | head -60)" >"$dir/prompt.md"

  local start rc flags
  mapfile -t flags < <(rhema_flags)
  start=$(date +%s)
  set +e
  (cd "$PORT" && agent_env timeout --kill-after=2m "$AGENT_TIMEOUT" \
    rhema run "${flags[@]}" --workspace "$PORT" --max-steps "$MAX_STEPS" \
    --save "$dir/session.json" - <"$dir/prompt.md" >"$dir/answer.md" 2>"$dir/events.log")
  rc=$?
  set -e
  local duration=$(( $(date +%s) - start ))

  local verdict
  if [ "$rc" = 2 ]; then
    verdict='{"class":"backend-error","summary":"The model backend failed (rhema exit 2)"}'
  elif [ "$rc" = 124 ] || [ "$rc" = 137 ]; then
    verdict='{"class":"timeout","summary":"The agent exceeded AGENT_TIMEOUT"}'
  elif [ -s "$OUT/verdict.json" ] && jq -e '.class | IN("irrelevant","already-supported","ported","needs-human")' "$OUT/verdict.json" >/dev/null 2>&1; then
    verdict=$(jq -c . "$OUT/verdict.json")
  elif [ "$rc" != 0 ]; then
    verdict="{\"class\":\"agent-error\",\"summary\":\"rhema exited $rc\"}"
  else
    verdict='{"class":"no-verdict","summary":"The agent did not write a valid verdict file"}'
  fi
  [ -s "$OUT/verdict.json" ] && cp "$OUT/verdict.json" "$dir/verdict.json"

  # Uncommitted edits are kept, committed by the script, and flagged.
  local dirty=false
  if [ -n "$(git -C "$PORT" status --porcelain)" ]; then
    dirty=true
    git -C "$PORT" add -A
    git -C "$PORT" commit -q -m "Add uncommitted agent changes for upstream $short"
  fi
  local commits change head pin_after
  commits=$(git -C "$PORT" rev-list --count "$base_ref..HEAD")
  head=$(git -C "$PORT" rev-parse HEAD)
  pin_after=$(pin_at HEAD)
  git -C "$PORT" diff "$base_ref..HEAD" >"$dir/change.patch"
  [ -s "$dir/change.patch" ] || rm -f "$dir/change.patch"
  change=$(git -C "$PORT" diff --numstat "$base_ref..HEAD" | awk -v c="$commits" -v d="$dirty" -v b="$branch" -v h="$head" \
    '{a+=$1; r+=$2; n++} END {printf "{\"branch\":\"%s\",\"head\":\"%s\",\"commits\":%d,\"files\":%d,\"insertions\":%d,\"deletions\":%d,\"dirty\":%s}", b, h, c, n, a, r, d}' \
    | jq -c --arg base "$base_branch" --arg pb "$pin_before" --arg pa "$pin_after" --arg sha "$sha" \
      '. + {base: $base, pin_before: $pb, pin_after: $pa, pin_moved_to_merge: ($pa == $sha)}')

  local verify_json=null base_json=null class
  class=$(jq -r .class <<<"$verdict")
  if [ "$commits" -gt 0 ]; then
    verify_json=$(verify "$dir/verify.log")
    base_json=$(baseline)
    git -C "$PORT" checkout -q -f "$branch"
  fi

  local pr_url=null issue_url=null
  if [ "$mode" != dry ] && [ "$class" != backend-error ]; then
    ensure_label
    if [ "$commits" -gt 0 ]; then
      local draft=() body=$dir/pr-body.md
      if [ "$class" != ported ] || ! jq -e --argjson b "$base_json" \
          '.failed <= $b.failed and (.exit_code == 0 or $b.exit_code != 0)' <<<"$verify_json" >/dev/null; then
        draft=(--draft)
      fi
      {
        jq -r '.pr_body // .summary // ""' <<<"$verdict"
        printf '\n\n---\nUpstream: %s (%s)\n' "$(jq -r '.pr_url // .sha' <<<"$upstream_json")" "$sha"
        printf 'Agent verdict: `%s`\n' "$class"
        printf 'Pin: `%s` -> `%s`%s\n' "${pin_before:0:10}" "${pin_after:0:10}" \
          "$([ "$pin_after" = "$sha" ] || echo ' (NOT moved to this merge)')"
        [ "$base_branch" != "$PORT_BRANCH" ] && printf 'Stacked on `%s`: merge that PR first.\n' "$base_branch"
        printf 'Verification (`%s`): %s\n' "$VERIFY_CMD" \
          "$(jq -r '"exit \(.exit_code), \(.passed) passed, \(.failed) failed"' <<<"$verify_json")"
        printf 'Baseline on %s: %s\n' "$PORT_BRANCH" \
          "$(jq -r '"exit \(.exit_code), \(.passed) passed, \(.failed) failed"' <<<"$base_json")"
        [ "$dirty" = true ] && printf '\nNote: the agent left uncommitted changes; the script committed them.\n'
        printf '\nRun log: `%s`\n' "${dir#"$DATA"/}"
      } >"$body"
      git -C "$PORT" push -q -f origin "$branch"
      pr_url=$(gh pr create -R "$PORT_REPO" --base "$base_branch" --head "$branch" "${draft[@]}" \
        --title "Port upstream${pr:+ #$pr}: $subject" --body-file "$body" --label "$LABEL" 2>>"$dir/events.log" | tail -1)
      pr_url=$(jq -Rn --arg u "$pr_url" '$u')
      STACK=$branch
    elif [[ $class =~ ^(needs-human|no-verdict|agent-error|timeout)$ ]]; then
      local body=$dir/issue-body.md
      {
        jq -r '.issue_body // .summary // ""' <<<"$verdict"
        printf '\n\n---\nUpstream: %s (%s)\nAgent verdict: `%s`\nRun log: `%s`\n' \
          "$(jq -r '.pr_url // .sha' <<<"$upstream_json")" "$sha" "$class" "${dir#"$DATA"/}"
      } >"$body"
      issue_url=$(gh issue create -R "$PORT_REPO" --title "Upstream${pr:+ #$pr} needs review: $subject" \
        --body-file "$body" --label "$LABEL" 2>>"$dir/events.log" | tail -1)
      issue_url=$(jq -Rn --arg u "$issue_url" '$u')
    fi
  fi
  if [ "$mode" = dry ] && [ "$commits" -gt 0 ]; then STACK=$branch; fi

  local agent_json
  agent_json=$(jq -n --argjson rc "$rc" --argjson d "$duration" \
    --arg model "${RHEMA_MODEL:-}" --arg profile "${RHEMA_PROFILE:-}" --arg thinking "${RHEMA_THINKING:-}" \
    --arg version "$(rhema --version 2>/dev/null | head -1)" \
    --arg skill "$(sha256sum "$SYNC_HOME/agent/upstream-sync/SKILL.md" | cut -c1-12)" \
    --arg prompt "$(sha256sum "$SYNC_HOME/agent/prompt.md" | cut -c1-12)" \
    --slurpfile s <(jq -c '{cost_usd: (.cost_usd // null), usage: (.usage_stats // null),
        steps: ([.history[]? | select(.role == "assistant")] | length)}' "$dir/session.json" 2>/dev/null || echo '{}') \
    '{exit_code: $rc, duration_s: $d, model: $model, profile: $profile, thinking: $thinking,
      rhema: $version, skill_hash: $skill, prompt_hash: $prompt} + ($s[0] // {})')

  jq -nc --arg t "$(now)" --arg m "$mode" --arg r "${run_dir#"$DATA"/}" --argjson u "$upstream_json" \
    --argjson v "$verdict" --argjson a "$agent_json" --argjson c "$change" \
    --argjson vf "$verify_json" --argjson b "$base_json" --argjson p "$pr_url" --argjson i "$issue_url" \
    '{ts: $t, mode: $m, run: $r, upstream: $u, filter: "agent", verdict: $v, agent: $a,
      change: $c, verify: $vf, baseline: $b, pr: $p, issue: $i}' \
    | tee "$dir/meta.json" >>"$DATA/ledger.jsonl"
  redact "$dir"
  log "$short -> $class${pr_url:+ $pr_url}"
  [ "$class" = backend-error ] && return 3
  return 0
}

# --- commands ---------------------------------------------------------

cmd_check() {
  local full=false ok=true
  [ "${1:-}" = --full ] && full=true
  lock
  pass() { printf '  ok    %s\n' "$*"; }
  fail() { printf '  FAIL  %s\n' "$*"; ok=false; }
  warn() { printf '  warn  %s\n' "$*"; }
  echo "tools"
  for t in rhema git gh jq cargo python3 node; do
    command -v "$t" >/dev/null && pass "$t: $($t --version 2>&1 | head -1)" || fail "$t missing"
  done
  command -v java >/dev/null && pass "java: $(java -version 2>&1 | head -1)" || warn "no JVM (WITH_JVM=0): no reference builds"
  echo "config"
  for v in PORT_REPO UPSTREAM_URL START_COMMIT GH_TOKEN; do
    [ -n "${!v:-}" ] && pass "$v set" || fail "$v empty"
  done
  echo "github"
  if gh auth status >/dev/null 2>&1; then pass "gh authenticated"; else fail "gh auth failed (GH_TOKEN)"; fi
  local perms
  perms=$(gh api "repos/$PORT_REPO" --jq '.permissions.push' 2>/dev/null || echo error)
  [ "$perms" = true ] && pass "push access to $PORT_REPO" || fail "no push access to $PORT_REPO ($perms)"
  [ "$(gh api "repos/$PORT_REPO/branches/$PORT_BRANCH" --jq .protected 2>/dev/null)" = true ] \
    && pass "$PORT_BRANCH is protected" || warn "$PORT_BRANCH is not protected: the token could push to it"
  [ "$(gh api "repos/$PORT_REPO" --jq .delete_branch_on_merge 2>/dev/null)" = true ] \
    && pass "head branches are deleted on merge (stacked PRs retarget)" \
    || warn "enable 'Automatically delete head branches': stacked sync PRs retarget to $PORT_BRANCH only then"
  echo "clones"
  ensure_clones && pass "upstream and port fetched" || fail "clone/fetch failed"
  ensure_data
  git -C "$UP" cat-file -e "$(cursor)^{commit}" 2>/dev/null && pass "cursor $(cursor | cut -c1-10) exists upstream" || fail "cursor $(cursor) not found upstream"
  pass "$(pending | wc -l) upstream merges pending"
  echo "agent"
  local flags answer
  mapfile -t flags < <(rhema_flags)
  answer=$(cd "$OUT" && agent_env timeout 5m rhema run "${flags[@]}" --workspace "$OUT" --max-steps 3 \
    "Reply with the single word READY and nothing else." 2>"$OUT/check-events.log") || true
  grep -q READY <<<"$answer" && pass "model answers (${RHEMA_MODEL:-default model})" \
    || fail "model did not answer READY; see $OUT/check-events.log"
  if agent_env bash -c 'gh auth status' >/dev/null 2>&1; then
    fail "the agent environment can authenticate to GitHub"
  else
    pass "the agent environment has no GitHub token"
  fi
  if $full; then
    echo "build"
    git -C "$PORT" checkout -q -f --detach "origin/$PORT_BRANCH"
    local b; b=$(baseline)
    pass "baseline: $(jq -r '"exit \(.exit_code), \(.passed) passed, \(.failed) failed, \(.duration_s)s"' <<<"$b")"
    data_commit "Record a baseline"
  fi
  $ok && echo "all checks passed" || { echo "some checks failed"; return 1; }
}

cmd_plan() {
  ensure_clones; ensure_data
  local n=0 sha files
  echo "cursor: $(cursor)  (limit per run: $MAX_COMMITS_PER_RUN)"
  while read -r sha; do
    [ -n "$sha" ] || continue
    n=$((n + 1))
    files=$(unskipped_files "$sha" | wc -l)
    if already_done "$sha"; then tag=done; elif [ "$files" = 0 ]; then tag=skip; else tag="agent($files)"; fi
    printf '%3d  %s  %-10s %s\n' "$n" "${sha:0:10}" "$tag" "$(git -C "$UP" log -1 --format='%cs %s' "$sha")"
  done < <(pending)
  [ "$n" -gt 0 ] || echo "nothing pending"
}

cmd_run() {
  local mode=live limit=$MAX_COMMITS_PER_RUN only=""
  while [ $# -gt 0 ]; do
    case $1 in
      --dry-run) mode=dry ;;
      --limit) limit=$2; shift ;;
      --commit) only=$2; shift ;;
      *) die "unknown run option $1" ;;
    esac
    shift
  done
  lock; ensure_clones; ensure_data
  [ "$mode" = live ] && cmd_outcomes --no-commit || true
  local shas run_id run_dir
  if [ -n "$only" ]; then
    shas=$(git -C "$UP" rev-parse --verify "$only^{commit}") || die "unknown upstream commit $only"
    [ "$mode" = live ] && mode=manual
  else
    shas=$(pending | head -n "$limit")
  fi
  # Stack on the newest open sync PR, if any (dry runs stack only on
  # their own local branches).
  STACK=""
  if [ "$mode" != dry ]; then
    STACK=$(gh pr list -R "$PORT_REPO" --label "$LABEL" --state open --json headRefName,createdAt \
      --jq 'sort_by(.createdAt) | last | .headRefName // empty' 2>/dev/null || true)
    [ -n "$STACK" ] && log "stacking on open sync PR branch $STACK"
  fi
  run_id=$(date -u +%Y%m%dT%H%M%SZ)-$mode
  run_dir=$DATA/runs/$run_id
  mkdir -p "$run_dir"
  local processed=0 sha status=ok
  for sha in $shas; do
    if [ "$mode" != dry ] && already_done "$sha"; then
      log "${sha:0:10} already processed; advancing"
    elif process_one "$sha" "$mode" "$run_dir"; then
      processed=$((processed + 1))
    else
      status=backend-error
      log "stopping: the model backend failed; ${sha:0:10} stays pending"
      break
    fi
    [ "$mode" = live ] && echo "$sha" >"$DATA/cursor"
  done
  jq -n --arg t "$(now)" --arg m "$mode" --arg s "$status" --argjson n "$processed" \
    --arg c "$(cursor)" --argjson p "$(pending | wc -l)" \
    '{ts: $t, mode: $m, status: $s, processed: $n, cursor: $c, pending_after: $p}' >"$run_dir/run.json"
  data_commit "Run $run_id: $processed processed, $status"
  log "done: $processed processed, $(pending | wc -l) pending, log in $run_dir"
  [ "$status" = ok ]
}

# Appends a snapshot whenever a PR's or issue's state or head changed.
cmd_outcomes() {
  ensure_data
  local url kind snap last
  jq -r 'select(.mode != "dry") | (.pr // empty), (.issue // empty)' "$DATA/ledger.jsonl" | sort -u |
  while read -r url; do
    if [[ $url == */pull/* ]]; then
      kind=pr
      snap=$(gh pr view "$url" --json state,isDraft,mergedAt,closedAt,headRefOid,additions,deletions,reviews,comments \
        --jq '{state, draft: .isDraft, merged_at: .mergedAt, closed_at: .closedAt, head: .headRefOid,
               additions, deletions, reviews: (.reviews | length), comments: (.comments | length)}' 2>/dev/null) || continue
    else
      kind=issue
      snap=$(gh issue view "$url" --json state,closedAt,comments \
        --jq '{state, closed_at: .closedAt, comments: (.comments | length)}' 2>/dev/null) || continue
    fi
    last=$(jq -c --arg u "$url" 'select(.url == $u) | del(.ts, .url, .kind, .sha, .edited)' "$DATA/outcomes.jsonl" | tail -1)
    [ "$last" = "$(jq -c . <<<"$snap")" ] && continue
    jq -c --arg u "$url" --arg k "$kind" --arg t "$(now)" \
      --slurpfile l <(jq -c --arg u "$url" 'select(.pr == $u or .issue == $u) | {sha: .upstream.sha, agent_head: .change.head}' "$DATA/ledger.jsonl" | tail -1) \
      '{ts: $t, url: $u, kind: $k, sha: $l[0].sha} + .
       + (if $k == "pr" then {edited: (.head != $l[0].agent_head)} else {} end)' <<<"$snap" >>"$DATA/outcomes.jsonl"
    log "outcome: $url $(jq -r .state <<<"$snap")"
  done
  [ "${1:-}" = --no-commit ] || data_commit "Refresh outcomes"
}

cmd_note() {
  [ $# -ge 2 ] || die "usage: note <sha|pr-url> <text...>"
  ensure_data
  local ref=$1; shift
  jq -nc --arg t "$(now)" --arg r "$ref" --arg x "$*" \
    '{ts: $t, ref: $r, text: $x, tags: [$x | scan("#([A-Za-z0-9_-]+)") | .[0]]}' >>"$DATA/notes.jsonl"
  data_commit "Note on $ref"
}

cmd_report() {
  ensure_data
  local pending_n=""
  [ -d "$UP/.git" ] && pending_n=$(git -C "$UP" rev-list --first-parent --count "$(cursor)..origin/$UPSTREAM_BRANCH" 2>/dev/null || true)
  python3 "$SYNC_HOME/lib/report.py" "$DATA" --pending "${pending_n:-}" "$@"
}

main() {
  local cmd=${1:-help}; shift || true
  case $cmd in
    check) cmd_check "$@" ;;
    plan) cmd_plan ;;
    run) cmd_run "$@" ;;
    outcomes) lock; cmd_outcomes ;;
    report) cmd_report "$@" ;;
    note) cmd_note "$@" ;;
    login) exec rhema onboard ;;
    shell) cd "$STATE"; exec bash ;;
    help|-h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command $cmd (try help)" ;;
  esac
}

main "$@"
