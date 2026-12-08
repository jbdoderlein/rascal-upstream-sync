#!/usr/bin/env python3
"""Summarize the experiment log as markdown.

Reads ledger.jsonl, outcomes.jsonl, baselines.jsonl, and notes.jsonl from
the data directory. Dry runs are excluded unless --all is given.
"""

import argparse
import collections
import json
import pathlib
import statistics
from datetime import datetime


def load(path):
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def ts(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00")) if value else None


def money(value):
    return f"${value:,.2f}"


def median_days(deltas):
    return f"{statistics.median(deltas) / 86400:.1f} d" if deltas else "n/a"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("data", type=pathlib.Path)
    parser.add_argument("--all", action="store_true", help="include dry runs")
    parser.add_argument("--pending", default="")
    args = parser.parse_args()

    ledger = [r for r in load(args.data / "ledger.jsonl") if args.all or r["mode"] != "dry"]
    outcomes = load(args.data / "outcomes.jsonl")
    baselines = load(args.data / "baselines.jsonl")
    notes = load(args.data / "notes.jsonl")
    latest = {}
    for row in outcomes:
        latest[row["url"]] = row

    print("# Upstream sync experiment report\n")
    if not ledger:
        print("No processed merges yet.")
        return
    first, last = ledger[0]["ts"], ledger[-1]["ts"]
    print(f"Window: {first[:10]} to {last[:10]}. Merges processed: {len(ledger)}."
          + (f" Pending now: {args.pending}." if args.pending else ""))

    print("\n## Classification\n")
    print("| Class | Merges | Agent cost | Median agent time |")
    print("| --- | ---: | ---: | ---: |")
    by_class = collections.defaultdict(list)
    for row in ledger:
        by_class[row["verdict"]["class"]].append(row)
    total_cost = 0.0
    for cls, rows in sorted(by_class.items(), key=lambda kv: -len(kv[1])):
        costs = [r.get("agent", {}).get("cost_usd") or 0 for r in rows]
        total_cost += sum(costs)
        times = [r["agent"]["duration_s"] for r in rows if r.get("agent")]
        med = f"{statistics.median(times) / 60:.0f} min" if times else "-"
        print(f"| {cls} | {len(rows)} | {money(sum(costs))} | {med} |")
    print(f"\nTotal agent cost: {money(total_cost)}.")

    prs = [r for r in ledger if r.get("pr")]
    print("\n## Pull requests\n")
    if prs:
        states = collections.Counter()
        lag, review = [], []
        for row in prs:
            out = latest.get(row["pr"], {})
            state = out.get("state", "UNKNOWN")
            if state == "MERGED":
                state = "MERGED (edited)" if out.get("edited") else "MERGED (as opened)"
                lag.append((ts(out["merged_at"]) - ts(row["upstream"]["date"])).total_seconds())
                review.append((ts(out["merged_at"]) - ts(row["ts"])).total_seconds())
            states[state] += 1
        for state, n in states.most_common():
            print(f"- {state}: {n}")
        print(f"\nMedian lag, upstream merge to port merge: {median_days(lag)}.")
        print(f"Median time from PR opened to merged: {median_days(review)}.")
        ported = by_class.get("ported", [])
        merged_ported = sum(1 for r in ported if latest.get(r.get("pr") or "", {}).get("state") == "MERGED")
        if ported:
            print(f"Ported PRs merged: {merged_ported}/{len(ported)}.")
            moved = sum(1 for r in ported if (r.get("change") or {}).get("pin_moved_to_merge"))
            print(f"Ported PRs that moved the pin to their merge: {moved}/{len(ported)}.")
        stacked = sum(1 for r in prs if (r.get("change") or {}).get("base") not in (None, "main"))
        if stacked:
            print(f"PRs stacked on an earlier sync PR: {stacked}.")
    else:
        print("No PRs yet.")

    issues = [r for r in ledger if r.get("issue")]
    if issues:
        closed = sum(1 for r in issues if latest.get(r["issue"], {}).get("state") == "CLOSED")
        print(f"\nIssues opened: {len(issues)}, closed: {closed}.")

    verified = [r for r in ledger if r.get("verify")]
    if verified:
        print("\n## Verification\n")
        regress = [r for r in verified
                   if r["verify"]["failed"] > (r.get("baseline") or {}).get("failed", 0)]
        print(f"Branches verified: {len(verified)}. With more failures than baseline: {len(regress)}.")
    if baselines:
        b = baselines[-1]
        print(f"Latest baseline ({b['main_sha'][:10]}, {b['ts'][:10]}): "
              f"{b['passed']} passed, {b['failed']} failed, exit {b['exit_code']}.")

    print("\n## By month\n")
    print("| Month | Merges | Skipped | Ported | Needs human | Failures | Cost |")
    print("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
    months = collections.defaultdict(list)
    for row in ledger:
        months[row["ts"][:7]].append(row)
    fail = {"no-verdict", "agent-error", "timeout", "backend-error"}
    for month, rows in sorted(months.items()):
        c = collections.Counter(r["verdict"]["class"] for r in rows)
        cost = sum((r.get("agent") or {}).get("cost_usd") or 0 for r in rows)
        print(f"| {month} | {len(rows)} | {c['skipped']} | {c['ported']} | {c['needs-human']} "
              f"| {sum(c[k] for k in fail)} | {money(cost)} |")

    configs = collections.Counter(
        (r["agent"].get("rhema", "?"), r["agent"].get("model") or "default",
         r["agent"].get("skill_hash", "?"))
        for r in ledger if r.get("agent"))
    if configs:
        print("\n## Agent configurations\n")
        print("| rhema | model | skill | merges |")
        print("| --- | --- | --- | ---: |")
        for (version, model, skill), n in configs.items():
            print(f"| {version} | {model} | `{skill}` | {n} |")

    if notes:
        print("\n## Note tags\n")
        tags = collections.Counter(t for n in notes for t in n.get("tags", []))
        for tag, n in tags.most_common():
            print(f"- #{tag}: {n}")


if __name__ == "__main__":
    main()
