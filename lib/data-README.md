# Upstream sync experiment log

Written by rascal-upstream-sync. Append-only: each run is one commit.

| File | One line per |
| --- | --- |
| `cursor` | The last upstream merge the live runs handled. |
| `ledger.jsonl` | Processed upstream merge: filter, verdict, agent cost and version, change, verification, PR or issue. `mode` is `live`, `manual`, or `dry`. |
| `outcomes.jsonl` | Change of state of a PR or issue (open, merged, closed). `edited` is true when the merged head differs from the agent's head. |
| `baselines.jsonl` | Verification of a port `main` head. |
| `notes.jsonl` | Human note (`bin/sync note`), with its `#tags`. |
| `runs/<run>/<sha>/` | Prompt, saved rhema session, tool events, answer, verdict, patch, verification log. |
