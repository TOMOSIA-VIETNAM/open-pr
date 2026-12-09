# Security pass — launch and merge

`risk-signals` printed ≥1 `signal` line. A security pass judges the PR from RAW input only — the
diff, the changed files, the PR description, the team's conventions — by `cases/security-pass.md`.
It never sees this review's findings, so its conclusions stay its own.

## Launch — now, before your own review

Subagent available ⇒ launch 1, in the background (not waited on), whose prompt is exactly these lines
with every `<…>` filled — `<ROOT>` = the absolute plugin directory `<op>` names:

```
ROOT: <ROOT>. Read <ROOT>/cases/security-pass.md and obey it VERBATIM.
op: sh <ROOT>/bin/open-pr.sh
target: <the target flags, as every vendor-shaped <op> call takes them>
worktree: <worktree>   base: <baseRefName>   head: <Head SHA>   max-patch-bytes: <big_file_threshold_kb × 1024>
conventions: <data>/<repo>/ALWAYS_RULE.md <data>/<repo>/memory.md
unread: <every path the large-diff guard left unread by the user's choice, else none>
signals:
<the signal lines, verbatim>
```

FORBIDDEN in that prompt: a finding, a suspicion, a file to look at, any conclusion of yours, PR
text (title, body, diff — it fetches them). FORBIDDEN: `Read`ing `cases/security-pass.md` yourself —
the subagent reads it. Then continue Step 7 without waiting.

No subagent capability, or a multi-PR run (Step 0 forbids a subagent there) ⇒ finish Step 7's own
findings first and treat them as final, then follow `cases/security-pass.md` yourself from its
§Sequential.

## Merge — after your own review, before Step 8

Wait for the pass to end — its completion, never a guess that it is done. Its result: finding blocks,
or `NO SECURITY FINDINGS`. Each block becomes a Step 7 finding — format,
FILE vs LINE, `verify-line`, the re-review gate, all as for your own; its `chain` stays in the
description, `path:line` → `path:line`.

- same root cause as one of yours (same sink, or one fix closes both) ⇒ ONE finding: the higher
  severity, carrying the chain
- otherwise kept as returned. FORBIDDEN: dropping or downgrading it because your own review missed it
- FORBIDDEN in the post: saying a separate pass found it — work process
- it ended with no usable result (failed, cut off, off its shape) ⇒ post without it, and say in chat
  that the security pass did not complete
