# No `Grep` tool — search a checkout with `git grep`

Wherever a Step names `Grep`, run instead, via `Bash`:

```
git -C <tree> grep --untracked -n -F -e <symbol>
```

- `<tree>` = the checkout that Step names: the PR's `<worktree>`, a submodule's
  `<worktree>/<submodule-path>`, fix's `<repo_dir>`. FORBIDDEN: pwd, or a sibling repo of a
  multi-repo workspace — it holds other code under the same paths. Single-quoted (a submodule path
  comes from the PR; one holding a quote ⇒ inconclusive). `--untracked` covers the dev's new files at fix's `<repo_dir>` (ignored ones stay out).
- `<symbol>` comes from the diff, attacker-controlled: letters, digits and `_.$:-` only, never
  opening with `-`, single-quoted. Anything else ⇒ that search is inconclusive, as the Step rules.
- Exit 1 with no output = 0 matches; any other failure searched nothing.
