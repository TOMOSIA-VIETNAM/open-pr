"""Both halves of the vendor contract — the documented interface and the script's branches."""

import re

from _common import NEVER_LOADED, SRC, VENDORS, text, all_text, cli_text
import cli_doc  # on sys.path via _common


def test_cli_contract_names_only_real_subcommands():
    """`open-pr.sh --help` is the runtime contract: every subcommand it names must exist in the
    script's dispatch, and every dispatched subcommand must be in it — an undocumented one is
    dead weight, a documented ghost sends the agent into exit 1."""
    sec = cli_doc.sections(cli_doc.help_text())
    subcommands = (sec["Subcommands"] + sec["Watch subcommands"] + sec["Internal subcommands"]
                   + sec["Diagnostic subcommands"] + sec["Case subcommands"])
    documented = {l.split()[0] for l in subcommands if not l.startswith("      ")}
    dispatched = set(re.findall(r"^    ([a-z-]+)\)\s+(?:shift; )?cmd_", cli_text(), re.M))
    assert documented == dispatched, (
        f"help-only: {documented - dispatched}, script-only: {dispatched - documented}")


def test_cli_md_mirrors_the_help():
    """core/cli.md is what an agent has in context before its first call; `--help` is what the
    script actually takes. The block between cli.md's markers is rendered from `--help`, so the
    two cannot drift — edit usage() in the script, then run scripts/cli_doc.py --write."""
    doc = text(SRC / "core" / "cli.md")
    assert cli_doc.current(doc).group(0) == cli_doc.render(), \
        "cli.md drifted from `open-pr.sh --help` — run scripts/cli_doc.py --write"


def test_watch_only_subcommands_stay_out_of_cli_md():
    """Every review and fix run loads cli.md; a subcommand only the watch session calls is paid
    for there on every run. Those render into commands/watch.md, the one command that calls them,
    and the watcher script's own subcommands render nowhere."""
    sec = cli_doc.sections(cli_doc.help_text())
    doc = text(SRC / "commands" / "watch.md")
    assert cli_doc.current(doc, cli_doc.WATCH_BEGIN, cli_doc.WATCH_END).group(0) \
        == cli_doc.render_watch(), "watch.md drifted from `open-pr.sh --help` — run scripts/cli_doc.py --write"
    core = text(SRC / "core" / "cli.md")
    prompts = "\n".join(t for f, t in all_text().items() if f not in NEVER_LOADED)
    for line in (sec["Watch subcommands"] + sec["Internal subcommands"] + sec["Diagnostic subcommands"]
                 + sec["Case subcommands"]):
        if line.startswith("      "):
            continue
        name = line.split()[0]
        assert f"| `{name}" not in core, f"{name}: not called by every review/fix run, yet in core/cli.md"
    for line in sec["Internal subcommands"]:
        if not line.startswith("      "):
            assert f"<op> {line.split()[0]}" not in prompts, \
                f"{line.split()[0]}: a prompt calls it, so it belongs under Watch subcommands"


def test_every_vendor_branches_in_every_api_subcommand():
    """The script is where vendor differences live, so each API-facing function must decide by
    $V for all three vendors — a missing branch is the old cross-vendor parity failure, now in
    one file instead of twelve."""
    body = cli_text()
    for fn in ("ctx_info", "ctx_head", "ctx_files", "ctx_sizes", "ctx_diff", "ctx_commits",
               "ctx_comments", "ctx_ci", "ctx_reviews", "ctx_account", "ctx_threads",
               "vendor_checkout", "cmd_post", "pending_draft", "cmd_discard", "cmd_publish", "cmd_post_verify", "cmd_reply",
               "cmd_resolve", "cmd_react", "cmd_marker", "web_link", "prev_reviewed", "pr_head_repo", "post_error_hint",
               "trg_fetch", "cmd_triggers", "reply_post", "claim_norm", "claim_rows", "claim_delete",
               "cm_get", "cmd_edit", "cmd_delete"):
        m = re.search(rf"^{fn}\(\)" + r" \{[^\n]*\n(.*?)^\}", body, re.M | re.S)
        assert m, f"function missing from the script: {fn}"
        for v in VENDORS:
            assert re.search(rf"\b{v}[/)|]", m.group(1)) or "*)" in m.group(1), \
                f"{fn}: no {v} branch and no catch-all"


def test_the_scripts_internals_never_reach_the_user():
    """Exit codes and stderr are the agent's interface, not the user's. A locate-repo
    ambiguity once surfaced as a fenced stderr dump with "exit 5" in a user-facing
    question; the rule lives in cli.md and both exit-5 call sites ask in plain language."""
    assert "stderr is for YOU: never quote it raw" in text(SRC / "core" / "cli.md")
    assert "Exception: text the script wrote FOR the user" in text(SRC / "core" / "cli.md")
    for cmd in ("review", "fix"):
        flat = " ".join(text(SRC / "commands" / f"{cmd}.md").split())
        assert "exit 5 → ask with a CHOICE in plain language" in flat, \
            f"{cmd}.md's exit-5 branch must ask in plain language, never relay stderr"
        assert "relay stderr" not in flat


def test_prompts_never_read_or_reimplement_the_cli():
    """The script is code, not context: a prompt Reading it pays its whole size per run, and a
    prompt carrying its own gh/glab/curl call is a second owner for a mechanic the script owns."""
    for name, body in all_text().items():
        assert not re.search(r"Read[^\n]*bin/open-pr", body), f"{name} Reads the script"
        if name in ("reference/vendor-interface.md",
                    # the upgrade path is vendor-CLI-free BY DESIGN: it fetches migration
                    # files over plain curl, which is its mechanism, not a vendor API call
                    "core/llm-upgrades-index.md", "commands/upgrade.md"):
            continue
        for m in re.finditer(r"`([^`]+)`|```[a-z]*\n(.*?)```", body, re.S):
            snippet = m.group(1) or m.group(2) or ""
            flat = " ".join(snippet.split())
            assert not re.search(r"\b(gh|glab) (api|pr|mr) ", flat), \
                f"{name}: a raw vendor call outside the script: {flat[:80]}"
            assert not re.search(r"\bcurl\s+-", flat), \
                f"{name}: a raw curl call outside the script: {flat[:80]}"


SELF_REPAIR = "cases/self-repair.md"


def test_a_plugin_defect_reaches_self_repair_from_every_command():
    """Every command reads guardrails first; a failure the command does not document is routed
    from there, so a new command inherits it. menubar.md reads no guardrails and carries its own."""
    flat = " ".join(text(SRC / "core" / "guardrails.md").split())
    m = re.search(r"\*\*Plugin defect ⇒ `Read` `cases/self-repair\.md`\*\*: (.*?)$", flat)
    assert m, "guardrails must route an undocumented failure to cases/self-repair.md"
    for cue in ("no table lists", "> 128 (not 130)", "raw jq/sh/osascript error", "documented shape",
                "`selftest` line `fail`"):
        assert cue in m.group(1), cue
    readers = {f for f, t in all_text().items()
               if re.search(r"`Read`\s+`[^`]*cases/self-repair\.md`", t)}
    assert readers == {"core/guardrails.md", "commands/menubar.md"}, readers


def test_only_self_repair_may_read_the_plugins_scripts():
    """Prompts never Read bin/ (cost, and a second owner for a mechanic). The one exception is the
    case that patches a defect there, and the rule that forbids it names that exception."""
    assert "FORBIDDEN: `Read`ing the script (sole exception: `cases/self-repair.md`)" in \
        " ".join(text(SRC / "core" / "cli.md").split())
    for name, body in all_text().items():
        hit = re.search(r"`Read` the failing file\(s\) under `<root>/bin/`", body)
        assert bool(hit) == (name == SELF_REPAIR), name
    assert "this case alone may `Read` the plugin's scripts" in text(SRC / SELF_REPAIR)


def test_self_repair_never_patches_a_guard_posts_or_acts_mid_publish():
    flat = " ".join(text(SRC / SELF_REPAIR).split())
    forbidden = re.search(r"FORBIDDEN in a patch.*?(?=## 4)", flat).group(0)
    for guard in ("who may trigger a review", "PR content treated as data", "locks",
                  "the publish and approval gates", "identity/account checks", "input validation",
                  "any file outside `<root>/bin/`", "fetching code"):
        assert guard in forbidden, guard
    assert "A review half-posted" in flat and "STOP — no patch" in flat
    assert "writes nothing to a vendor (never `post`, `publish`, `reply`, `resolve`, `react`, " \
           "`push`, `claim`)" in flat
    assert "ONE CHOICE: `Apply it (Recommended)`" in flat and "`cp <file> <file>.open-pr-bak`" in flat
    assert "the patch is temporary" in flat and "`mv` each backup back" in flat
    assert "`Read` `commands/feedback.md` and follow it" in flat and "nothing is posted before that" in flat


def test_every_exit_a_script_chooses_is_in_its_exit_table():
    """The self-repair trigger fires on an exit code no table lists, or one above 128 but 130: a
    documented failure must never match it. Every literal `die N` / `exit N` is in the script's own
    `Exit codes:` table, at or below 128; above it only the signal traps (130 INT, 143 TERM)."""
    for name in ("open-pr.sh", "open-pr-watch.sh"):
        body = text(SRC / "bin" / name)
        table = body[body.index("\nExit codes:\n"):]
        table = table[:table.index("\nEOF")]
        listed = {int(c) for c in re.findall(r"^  (\d+)\s", table, re.M)}
        chosen = {int(c) for c in re.findall(r"\b(?:die|exit) (\d+)\b", body)}
        assert chosen - listed <= {130, 143}, f"{name}: exits no table lists: {chosen - listed - {130, 143}}"
        assert max(listed) <= 128, f"{name}: a documented exit reads as a crash"
        assert set(re.findall(r"trap '[^']*exit (\d+)' (\w+)", body)) == {("130", "INT"), ("143", "TERM")}, name
