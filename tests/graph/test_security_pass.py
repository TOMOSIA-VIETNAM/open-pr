"""The security pass: gated by a deterministic signal, isolated from the review it runs beside,
merged into that review's one post, and runnable without a subagent.

These pin the prompt text that carries each property; whether an agent obeys it takes a live run."""

import re

from _common import SRC, text

REVIEW = SRC / "commands" / "review.md"
LAUNCH = SRC / "cases" / "security-launch.md"
PASS = SRC / "cases" / "security-pass.md"


def step(body, n):
    m = re.search(rf"^## Step {n} .*?(?=^## Step )", body, re.M | re.S)
    assert m, f"Step {n} missing from review.md"
    return m.group(0)


def section(body, heading):
    m = re.search(rf"^## {heading}.*?(?=^## |\Z)", body, re.M | re.S)
    assert m, f"section {heading!r} missing"
    return m.group(0)


def test_the_pass_runs_only_on_a_signal_after_the_large_diff_guard():
    """The trigger is the script's, so a PR with no signal costs nothing beyond one call; the guard
    may STOP the run, so the pass launches after it and before the review's own findings exist."""
    s7 = step(text(REVIEW), 7)
    gate = s7.index("<op> risk-signals --worktree <worktree> --base <baseRefName> --head-sha <Head SHA>")
    assert s7.index("Large-diff guard") < gate < s7.index("**Overview items**")
    assert re.search(r"prints ≥1 `signal` line → `Read` `cases/security-launch.md` NOW, before your own review\. No output →\s+skip\.", s7)
    assert "security-pass.md" not in text(REVIEW), "the review loads the launcher only; the pass's own file is the subagent's"


def test_the_subagent_gets_identifiers_never_the_reviews_findings():
    """Isolation by construction: the handoff names where the raw input lives, and the pass
    fetches it itself — nothing the reviewing agent concluded can reach it."""
    launch = section(text(LAUNCH), "Launch")
    handoff = re.search(r"```\n(ROOT: .*?)```", launch, re.S).group(1)
    assert "Read <ROOT>/cases/security-pass.md and obey it VERBATIM." in handoff
    for field in ("target:", "worktree:", "base:", "head:", "max-patch-bytes:", "conventions:", "signals:"):
        assert field in handoff, field
    placeholders = set(re.findall(r"<([^<>]+)>", handoff))
    assert not {p for p in placeholders if re.search(r"finding|title|body|(?<!large-)diff|suspic|conclu", p, re.I)}, placeholders
    assert re.search(r"FORBIDDEN in that prompt: a finding, a suspicion, a file to look at, any conclusion of yours, PR\s+text", launch)
    assert "in the background (not waited on)" in launch and "continue Step 7 without waiting" in launch


def test_the_pass_reads_raw_input_only():
    raw = section(text(PASS), "Raw input")
    calls = re.findall(r"`(<op> [^`]+)`", raw)
    assert calls == [
        "<op> risk-signals --worktree <worktree> --base <base> --head-sha <head> --patch --max-patch-bytes <M> --skip-list <worktree>/.review-skipped.md",
        "<op> context <target> --sections info",
    ]
    assert "finding" not in raw.lower()


def test_every_finding_carries_a_chain_or_is_not_a_must_or_should_fix():
    body = text(PASS)
    assert "FORBIDDEN: 🔴/🟠 without the full chain." in body
    assert "| sink proven, a link unprovable from the worktree" in body and "📝 NOTE naming that link" in body
    assert "chain: <source path:line> → <hop path:line> → <sink path:line>" in section(body, "Return")
    for excluded in ("DoS", "rate limiting", "ReDoS", "theoretical race", "outdated dependency versions",
                     "test-only files", "log spoofing", "SSRF controlling only the path", "missing audit logs"):
        assert excluded in body, excluded


def test_findings_merge_into_the_reviews_single_post():
    """The pass never posts; its blocks become ordinary findings before formatting, so Step 9 still
    posts exactly one review."""
    pass_body, launch = text(PASS), text(LAUNCH)
    assert "Read-only: FORBIDDEN posting, writing a file" in pass_body
    for op in ("post", "publish", "reply", "comment"):
        assert f"<op> {op}" not in pass_body + launch, op
    merge = section(launch, "Merge")
    assert merge.startswith("## Merge — after your own review, before Step 8")
    assert "Each block becomes a Step 7 finding" in merge
    assert "ONE finding: the higher\n  severity, carrying the chain" in merge
    assert "FORBIDDEN: dropping or downgrading it because your own review missed it" in merge
    assert "exactly 1 review / 1 batch for the main PR, never split" in step(text(REVIEW), 9)


def test_without_a_subagent_the_pass_runs_after_the_review_on_raw_input():
    launch = section(text(LAUNCH), "Launch")
    assert re.search(r"No subagent capability, or a multi-PR run \(Step 0 forbids a subagent there\) ⇒ finish Step 7's own\s+"
                     r"findings first and treat them as final, then follow `cases/security-pass.md` yourself from its\s+"
                     r"§Sequential\.", launch)
    seq = section(text(PASS), "Sequential")
    assert "fetch nothing\nagain" in seq, "the diff is already in context: a refetch is the stall rule's case"
    assert "FORBIDDEN: skipping a sink because your review already\nflagged or cleared it, or borrowing its reasoning" in seq
    assert "merge\nper `cases/security-launch.md` §Merge" in seq


def test_merge_waits_for_the_pass_to_end_before_posting_without_it():
    """The pass runs in the background; reaching Merge before it ends must not post without it —
    only a pass that ENDED without a usable result is posted around."""
    merge = section(text(LAUNCH), "Merge")
    assert "Wait for the pass to end — its completion, never a guess that it is done." in merge
    assert re.search(r"it ended with no usable result \(failed, cut off, off its shape\) ⇒ post without it", merge)


def test_the_pass_leaves_unread_what_the_large_diff_guard_left_unread():
    """A user who declined a peek at an oversized file declined it for the whole review: the
    pass's patch call drops every path the review's skipped-files record lists, and the pass never
    reads one."""
    pass_body = text(PASS)
    assert "--skip-list <worktree>/.review-skipped.md`" in section(pass_body, "Raw input")
    assert "A path `skipped` as left unread by the review is out of scope: FORBIDDEN `Read`ing it." in pass_body
    assert "a path the large-diff guard left unread stays unread" in section(pass_body, "Sequential")


def test_left_lines_come_from_the_base_side_of_the_patch():
    """A hunk header names where the hunk starts on the base side, not each removed line."""
    ret = section(text(PASS), "Return")
    assert re.search(r"A LEFT one \(a removed line\) is counted in `## Patch`:\s+its hunk header's base start plus the "
                     r"context and removed lines above it in that hunk\. Merge\s+confirms both with `verify-line`\.", ret)
