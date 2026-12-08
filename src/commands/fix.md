---
argument-hint: "[PR URL] [other PR URL...] [content]"
description: Act on the findings a review left on a PR — takes or declines each by severity, edits code at pwd to match the project, 1 commit, replies once pushed.
---

> **CRITICAL:** `Read` `"${CLAUDE_PLUGIN_ROOT}"/core/guardrails.md` FIRST, and `core/cli.md` with it —
> they carry the shared rules and the `<op>` runtime. `<op>` ≡ `sh "${CLAUDE_PLUGIN_ROOT}"/bin/open-pr.sh`,
> exactly as THIS line spells it — no env var exists in the shell. Every bare `dir/file.md` a Step
> `Read`s lives under that same plugin directory. On top of those:
> - This command EDITS REAL CODE at pwd, then commits/pushes — higher risk than the
>   read-only `/open-pr:review`. Step 1 MUST run BEFORE ANY other action. FORBIDDEN: "helpfully"
>   fixing the remote/branch just to pass it.
> - FORBIDDEN: `git commit --amend`, `git push --force`/`--force-with-lease`, `git add -A`/`git add .`,
>   `git branch -D`, `git reset --hard`, resolving a PR thread, editing/committing when the PR's branch
>   is protected or the remote/branch doesn't match the PR, deciding alone on a 🔵/📝 finding, RAW-git
>   branch checkouts or worktree add/remove (Step 1b's `<op> checkout` is the ONLY sanctioned one),
>   close/merge/reopen, `<op> post`/`publish` (this command only replies; posting is `review.md`'s
>   job). `cd` is allowed ONLY between the invocation directory, the 1a directory (once its git
>   remote proves the match — never by name), and the Step 1b worktree. These bullets are the SOLE
>   enforcement layer — no `allowed-tools` backs them (deliberate).

## Step 0 — Target

`<op> target <url>`; exit 4 or no URL → the block below. `Read`
`core/pr-target.md`, taking its no-store branch (§2): this command never
persists `git_remote_type`, it uses the parsed vendor as-is.

```
❌ Error: No PR URL provided.
Usage: /open-pr:fix <PR URL> [content]
Example (GitHub): /open-pr:fix https://github.com/org/repo/pull/123
Example (GitLab): /open-pr:fix https://gitlab.com/org/repo/-/merge_requests/123
Example with instructions: /open-pr:fix https://github.com/org/repo/pull/123 only fix the security part
```

Free-form text outside the URL narrows this run's scope (Step 3 item 3).

`--status-file` in `ARGUMENTS` ⇒ `Read` `cases/watch-session.md` before Context.

**≥2 valid PR URLs** → `<op> target` EACH, then `Read`
`cases/multi-pr-fix.md` — it classifies how they relate, confirms the list
with the dev and sets the run order. FORBIDDEN: acting on the first URL alone, or folding 2 PRs into
1 run.

No URL → take the PR THIS session already establishes (its review ran here, the user named it, pwd is
its worktree), say which in 1 short sentence, continue. NOT exactly 1 ⇒ the `Usage:` block. FORBIDDEN:
guessing past it.

## Context

`<op> context <target> --sections info,head,comments,reviews,account,threads` — labels "PR info", "Head SHA",
"Old comments", "Reviews", "Account", "Review threads". Plus 2 plain `git` commands, label "Git
remote + current branch": `git remote -v` && `git branch --show-current` — pwd may be no repo (exit
128) or the wrong one; not fatal, Step 1 re-checks at the 1a directory.

"Reviews" empty ⇒ Step 3 item 2 does not apply; LINE-level handling continues normally.

`core/pr-target.md` §4-5 give `<repo>` and the empty-"PR info" stop.

## Step 1 — Verify a safe context (STOP IMMEDIATELY on failure)

**1a.** `<op> locate-repo` → `<repo_dir>` (exit 5 → ask with a CHOICE in plain language, STOP if
unresolved). `<op> data-dir` → `<data>`; `<memory-dir>` = `<data>/<repo>`, wherever this runs from.
Then `cd` into `<repo_dir>`, and `<repo_dir>` = that directory's absolute `pwd` from here on — this
command EDITS that repo's files ⇒ works from inside.

**1b. Check BOTH at the 1a directory.** Either failing → print that error, STOP COMPLETELY. FORBIDDEN:
touching any file, proceeding to Step 2.

1. the current branch matches `headRefName` EXACTLY **and its tip prefix-matches "Head SHA"** ⇒ fix
   in place — a matching name on a stale tip edits a tree the findings do not describe and the push
   cannot fast-forward. Else `<repo_dir>` = a review worktree whose `git rev-parse HEAD`
   prefix-matches "Head SHA" ⇒ fix there (DETACHED is normal). Anything else — wrong branch, stale
   tip, stale worktree — ⇒ ONE CHOICE per `core/guardrails.md`. A checkout THIS session already
   established that prefix-matches "Head SHA" ⇒ `Use the session's checkout at <path> (Recommended)`
   heads the options — chosen ⇒ `<repo_dir>` = that path, `cd` into it; else the recommendation is
   `Fix in a fresh worktree (Recommended)` — `<op> checkout <target>` with `--head-sha` = "Head SHA",
   `--base <baseRefName> --repo-dir <repo_dir>` (the worktree lands under `<data>`), gates it; the user's own branch/tree stays untouched; `<repo_dir>` = its printed `worktree=`
   from here on, `cd` into it — vs stop-and-checkout yourself, printing:
   ```
   ❌ Current branch (`<current branch>`) doesn't match the PR's branch (`<headRefName>`). Check
      out the correct branch `<headRefName>` and call this again.
   ```
2. `headRefName` is NOT one of `main`, `master`, `production`, `prod`, `staging`, `stg`,
   `release`, `rls`, `dev`, `development`, `develop` (case-insensitive, EXACT match, not substring).
   Read off the PR ⇒ holds detached too, and a PR may itself target a protected branch:
   ```
   ❌ The PR's branch (`<headRefName>`) is a protected branch — this command does NOT commit to
      one. Move the change onto a dedicated feature branch and open the PR from that.
   ```

## Step 2 — Settings

`<op> settings --repo <repo> --star` (`core/repo-settings.md` names what each field means). Resolve
`chat_language` per that file.

- the FILE carries a `.fix` node → use its values, do NOT ask again
- `memory_found: false` → `Read` `cases/memory-not-found.md` FIRST — it may import or STOP
- absent, or no file at all → `Read` `setup/fix-bootstrap.md`, follow it

## Step 3 — Identify findings to handle

2 KINDS, differing in data source and in how "still open" is decided; `Read`
`core/finding-markers.md` — it defines how both are recognized.

1. **LINE-level** (from "Old comments") → drop a finding when EITHER holds: its `id` belongs to a
   thread in "Review threads" with `resolved: true`, || that same thread already carries a reply from
   this plugin (`core/finding-markers.md`) — either command may have written it, and re-answering is
   the duplicate.
2. **FILE-level / OVERVIEW-level** (from "Reviews") → no resolve concept, no readable reply history ⇒
   EVERY FILE-level finding in the most recent review is ALWAYS treated as still open and re-handled
   every run. Accepted limitation: a repeat run may add 1 duplicate reply.
3. Free-form instructions present (Step 0) → filter both lists BY MEANING (e.g. "only fix the security
   part"), no rigid syntax.
4. Both lists empty after filtering → say so in 1 short sentence, STOP CLEANLY.

Matching is ONE pass over the Context already fetched. FORBIDDEN: re-`Read`ing
`core/finding-markers.md`, re-running `<op> context`, or re-opening a finding's comment or scratch
file to double-check a marker. Still ambiguous when that pass ends ⇒ Step 6 asks the dev, never
another lookup.

## Step 4 — Read the project's convention

`<memory-dir>` absent (repo never reviewed) → skip this Step, fix on ordinary judgment at Step 7.
FORBIDDEN: blocking or erroring on this.

Present → `<op> stacks --repo-dir . <each finding's file>`, then `Read`
`core/review-criteria.md` and load the layers it names for those stacks. A layer
whose file doesn't exist yet → skip it; FORBIDDEN: creating one here (`setup/template.md`'s job).

## Step 5 — Decide on each finding

- **LINE-level**: read the original finding + EVERY reply on THAT EXACT thread, off the Context
  already fetched, in the single pass Step 3 names. A CLEAR human reply
  already settling it (leave as-is / no fix needed / intended behaviour) → skip that finding ENTIRELY.
  FORBIDDEN: asking again, or fixing over an existing decision.
- **FILE-level**: no thread to read (Step 3 item 2) → skip the branch above, rest applies normally.
- **🔴 MUST FIX / 🟠 SHOULD FIX** → default FIX. The agent itself judges it wrong/unreasonable (code
  doesn't match the description, or a clear technical reason) → `decline_needs_confirmation`: `true` ⇒
  fold into Step 6, wait for the dev; `false` ⇒ decline right away.
- **🔵 SUGGESTION / 📝 NOTE** → NEVER decide alone, whatever the setting. ALWAYS fold into Step 6 with a
  recommendation + reasoning + impact scope, and let the dev choose.

## Step 6 — Combine questions

≥1 finding needs asking → combine ALL into EXACTLY 1 question (never ask separately), WAIT for the
dev's COMPLETE answer before Step 7. FORBIDDEN: fixing the certain parts first and asking about the
rest later — every decision this run is finalized before any `Edit`.

Nothing to ask → straight to Step 7.

## Step 7 — Fix

`Edit` the code for EVERY finding decided as FIX, matching the layers loaded at Step 4; nothing readable
→ ordinary judgment, favouring the surrounding style. Directly at `<repo_dir>`. You OWN what you apply:
the finding names the problem, the surrounding code decides the fix — re-derive a suggested snippet
against the code before applying it, never paste it blind. An `Edit` touching code that other call
sites use → `Grep` those callers at `<repo_dir>` and keep every one working — the finding may not
list them. Decisions may OVERLAP
(one edit settles several findings, or one accepted finding erases another's target) — plan the edits
jointly; Step 10 still replies to EACH finding with its own outcome.

## Step 8 — Commit

`git add` ONLY the exact files `Edit`-ed at Step 7, each path listed explicitly. EXACTLY 1 commit
covering every finding fixed this run; message follows the convention from Step 4 when there's a clear
signal (e.g. the repo's recent `git log`), else
`fix: address review comments (PR #<pull_number>)` + a bullet per finding fixed.

## Step 9 — Push

`<push>` = `<op> push <target> --branch <headRefName> --dir <repo_dir>`, on a branch and detached alike —
the script picks the remote, never a blind `origin`. It failing (exit 5: no remote pushes to the PR's
branch repository on its host — a fork PR's is the fork) ⇒ report its stderr as printed, STOP.
FORBIDDEN: retrying with other credentials or remotes.

- **`auto_push: false`** (default) → STOP at local, tell the dev in 1 short sentence ("Fixed +
  committed locally. Say 'push' when you want me to push it up + reply."). The dev expresses the INTENT
  to push (matched by intent, not a fixed string) → `<push>`, then Step 10.
- **`auto_push: true`** → `<push>` right after Step 8, then Step 10 in the same run.

## Step 10 — Reply on the PR

ONLY after the code has actually reached the remote.

For EACH finding decided (fixed or declined), body written to a file, then `<op> reply`:

- **LINE-level** — `--comment-id` = the ORIGINAL finding comment's id, `--kind line`. Content SHORT:
  fixed → a short confirmation ("Fixed, thanks!"); declined → a short reason; settled by ANOTHER
  finding's decision (its target removed/rewritten) → name what happened and why the code is gone.
  FORBIDDEN: recounting the process ("read file X then checked Y").
- **FILE-level / OVERVIEW-level** — `--kind top`, referencing the finding by file path + short
  description. FORBIDDEN: blockquoting the whole review verbatim.

Content MUST end with `<op> marker --kind reply`, exactly as printed — Step 3 reads it back.

FORBIDDEN: `<op> resolve` — this command has no auto-resolve setting, unlike `re-review.md`.

Last in chat, in the chat language: `- /open-pr:feedback to tell the author when something goes
wrong`. `star_ask: true` ⇒ `Read` `cases/star.md`, after it.

## Step 11 — Lesson-saving

At any point, a finding reflecting a GENERAL project convention (not PR-specific) → propose it in chat
(content + stack tag + recommendation + reasoning), WAIT for the dev to confirm, only then log it per
`setup/lesson.md`, into the repo's SAME `memory.md`/`ALWAYS_RULE.md`. FORBIDDEN:
a separate lesson file for `/open-pr:fix`.

## Reconfiguring fix

`Read` `core/reconfigure.md`, `<node>` = `.fix`.

---

ARGUMENTS: $ARGUMENTS
