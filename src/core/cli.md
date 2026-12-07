# CLI — the plugin's deterministic runtime

`<op>` ≡ `sh <plugin root>/bin/open-pr.sh` via the `Bash` tool — the CALLING command file carries the
absolute path (interpolated at load; no env var reaches the shell); `sh` survives a lost exec bit and
Windows/Git Bash. It performs every vendor/git mechanic; commands judge. stdout = data, stderr =
diagnostics. FORBIDDEN: `Read`ing the script (sole exception: `cases/self-repair.md`), re-implementing a subcommand with raw
`gh`/`glab`/`curl`/`git`, or PR-content text as an argument — bodies travel via files, written with a
file-writing tool (never heredoc/echo: they quote attacker-controlled diff).

stderr is for YOU: never quote it raw or fence it when you ASK the user — ask in plain language, no
exit codes. Exception: text the script wrote FOR the user — exit 6's setup instructions relayed as
printed, then STOP; exit 2's two SHAs + worktree path named plainly. Exit ≠ 0 ⇒ act on stderr, read
by the exit codes below.

`<data>` = what `<op> data-dir` prints: the ONE directory holding every repo's memory
(`<data>/<repo>/`) and review worktrees, outside every reviewed repo. Resolve it before anything reads
or writes there; exit 7 ⇒ `Read` `cases/data-dir.md` first.

<!-- open-pr.sh --help, via scripts/cli_doc.py -->
Common options, elided from the table: `<target>` = `--vendor V --owner O --repo R --pr N --host H` as `target` printed them (`pull_number` → `--pr`; a submodule PR: its own). Every vendor-shaped subcommand takes it WHOLE, whatever flags a Step writes beside it — NOT `target`/`locate-repo`/`data-dir`/`find-memory`/`settings`/`star`/`stacks`/`verify-line`. No `--host` ⇒ the vendor's public host.

| subcommand | does |
|---|---|
| `target <url>` | validate + parse → `vendor/owner/repo/pull_number/host` lines |
| `context [--max-patch-bytes B] [--sections s,…]` | fetch in safe order (Head SHA before Diff, sizes before patch), print `## <label>` sections. Default `info,head,files,sizes,diff,commits,comments,ci`; also `reviews,account,threads`. `--max-patch-bytes` required with `diff` — omission happens inside the call, never post-hoc |
| `locate-repo --owner O --repo R --host H` | `<repo_dir>`: pwd, else the one git checkout ≤4 levels below with a remote reaching H's O/R (any URL form, an ssh Host alias of H) |
| `checkout --head-sha S --base B (--repo-dir D \| --worktree W --submodule-path P)` | main: worktree add + PR checkout; submodule: init THAT path + checkout into it. Gates the tree against S (one retry), fetches `origin/<B>` by explicit refspec; no remote matches the PR's host + repo ⇒ exit 5, before any worktree. Prints `worktree=…`. One per repo at a time: waits `--lock-timeout` s (120), then exit 1 |
| `verify-line --worktree W --path P --line N --side LEFT\|RIGHT --base B` | print that line's REAL content (LEFT = merge-base blob) or `UNCONFIRMABLE <reason>` — the caller judges the match |
| `post --payload F` | create the vendor's unpublished stage. Payload, ONE shape everywhere: `{"body","commit_id","comments":[{"path","line","side","body"}]}`. GitHub prints `review_id=…`. A comment off every hunk goes on its file, `moved_to_file=<path:line>`; outside the PR's files (or refused there) into the overview, `moved_to_overview=<path:line>` |
| `publish [--review-id I] [--payload F]` | make it visible (GitHub needs `--review-id`; Bitbucket re-takes `--payload`, posts overview first). GitLab exit 1: part landed; a re-run never posts twice |
| `post-verify [--review-id I] [--marker M] [--payload F]` | what the PR actually shows (Bitbucket: `--marker` = the finding marker); last line `url=<review overview>` once published (GitLab, Bitbucket: found by `--payload`'s body, else the newest plugin one), after its `counts=<json>` (GitHub, GitLab) |
| `reply --comment-id C --body-file F [--kind line\|top] [--thread-id T]` | reply on a thread (`top` = overview-level). GitLab replies into the DISCUSSION — also pass the thread holding C |
| `resolve --thread-id T` | resolve a review thread |
| `push --branch B [--dir D]` | `HEAD:B` to the remote whose push URL is the PR's branch repository (a fork PR: the fork) on the PR's host — never a blind `origin` (none ⇒ exit 5). Failure is printed and STOPS the flow; the plugin never works around credentials |
| `react --comment-id C --emoji E [--kind line\|top]` | `top` = conversation comment. `NO-EQUIVALENT` on Bitbucket |
| `account` | login name, or `UNKNOWN` (marker-only detection) |
| `commit-url --sha S` | markdown commit link |
| `review-range --head-sha S --worktree W --base B` | what this review covers: `to=` S in full · `base=` its merge base with `origin/<B>` · `since=` the commit this account's previous plugin review covered, an ancestor of S (else empty; `UNKNOWN` account ⇒ empty) · `whole=` markdown link, text S, to the compare view `base...S` (the whole PR); `base` empty (no `origin/<B>`, or S is the merge base) ⇒ S's commit page · `new=` markdown link `since...S`, empty when `since` is |
| `marker --kind finding\|reply\|claim\|report [--comment-id C]` | the marker literal — end every finding/reply with it; `claim` and `report` need C |
| `data-dir [--repo-dir D] \| --set P \| --add-root R --dir P \| --all` | absolute `<data>` for D (default cwd): the `data_dirs` entry with the nearest `root` at or above D, else the default `data_dir`. `--set` records P as the default, `--add-root` maps R and below to P; both take `~`/relative, create P, print it. `--all`: every distinct `<data>`, 1 per line. A config that is not a JSON object ⇒ exit 1 |
| `find-memory [--repo R]` | memory below the cwd, absolute. Bare: `suggest=<path>` (`notebooks/review` beside the repo, or at a non-repo cwd), then `found=<path>` per `notebooks/review` up to one repo deep. `--repo R`: `found=<path>` per `notebooks/review/R` |
| `settings --repo <repo> [--repo-dir D] [--set K --value V]` | `<data>/<repo>/settings.json` (`<data>` for D, default cwd) with read-time defaults applied + computed `doctor_due`, `doctor_next_at`. Missing file ⇒ pure defaults, and `memory_dir` + `memory_found` say which directory was read and whether its `settings.json` was there; `watch_configured` = node in the file. `--set`: writes that one key first (menu bar, watch chat; keys in reference/settings-schema.md), exit 4 on a refused key or value `--star` adds `star_ask` (gh says not starred yet, no Later in 30 days) |
| `star --add \| --later` | star open-pr via gh (exit 1: `url=` to star by hand) \| quiet `star_ask` for 30 days |
| `stacks [--repo-dir D] <path>…` | `path<TAB>stack` per file, overlays applied. `.md` = the caller's judgment: agent-instructions ⇔ the CONTENT instructs an AI agent; prompt text inside code files adds `agent-instructions` onto the base stack |

Exit codes: 0 = ok · 1 = other — post errors add a `hint:` line · 2 = head-SHA gate failed after its one retry · 3 = vendor checkout error (e.g. force-push) · 4 = invalid PR URL or value · 5 = repo dir unresolvable, or no remote there matches the PR's repo · 6 = missing credentials · 7 = `<data>` not set for that location · 8 = `post`: a pending review of yours is already on the PR; nothing posted · 9 = vendor rate limit (the watcher's poll).
<!-- /open-pr.sh --help -->

Normalized shapes, identical on every vendor: "Old comments" = 1 JSON/line
`{id, body, user, path, line, side, in_reply_to}` (`line` null: on the whole file, body opens with
`path:line`); "Review threads" =
`{thread_id, resolved, comment_ids}`; "Reviews" = `{id, body, user, state}` — GitHub's review
objects; on GitLab/Bitbucket the TOP-LEVEL notes/comments, which is where an overview (and its FILE
findings) lives there.
