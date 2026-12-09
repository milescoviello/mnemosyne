# AGENTS.md

**Reread this file often and never drop a rule from it.** This repository is public: write everything (code,
comments, docs, commits, issues, PRs) as neutral project text for any reader. No personal names, private hosts or
IPs, tokens, local setup details, or "you" addressed to a maintainer.

mnemosyne (`mn`) is a terminal browser for Claude Code session history. See [README.md](README.md).

## Check before every push

`tools/check.sh` (rustfmt, clippy `-D warnings`, tests, release build, shell wrapper and installer selftests, plan
smoke test) must pass. CI runs the same steps.

## Rules

- Never publish a real session. Screenshots and demos come from `tools/demo-corpus.py`'s invented corpus only.
- `meta.json` (favourites, tags, notes) is the only state that cannot be rebuilt: write it atomically and keep its
  generations. `index.db` stays a disposable cache.
- Never put a second client on a transcript that already has one.
- Everything drawn reaches a terminal: strip escape sequences from transcript text, notes and tags.
- The binary prints its plan on stdout for the shell wrappers; keep that machine-readable (`tools/plan-smoke.py`).
- Search changes are measured with `tools/search-eval.py`; a change that loses precision is not merged.

## Code

- Every function does what it says or returns a clear error. No fake success, no silent fallback.
- Short functions and files, clear names, comments only where useful. No dead code. No TODOs: open an issue.
- Every fixed bug gets a regression test.

## GitHub workflow

- An issue for every task and bug. One branch per topic, one PR per branch with `Fixes #N`.
- Label every issue and PR (type, area, priority p0-p2) and put it in a milestone.
- Conventional Commits for commits and PR titles. PR body: What, Tested, checklist.
- Merge your own PR once CI passes and the diff review is clean.
- Docs change in the same commit as the code. Few, short markdown files; notes and logs go in the PR or issue.
- Author `milescoviello`. No emojis.
