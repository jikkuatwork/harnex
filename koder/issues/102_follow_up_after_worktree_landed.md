---
status: open
priority: P3
created: 2026-11-27
updated: 2026-11-27
tags: ask, reply, cwd, worktree, land
type: bug
---

# Issue 102 — A follow-up to a read-only lane fails once its worktree has been landed

## What happened (2026-11-27)

A Holm session ran an astra review as a read-only `ask` with `cwd:` set to a sol lane's worktree
(`../night-1127_jobs-s00-rev8`). The supervisor then landed that lane, and `harnex land` removed
the worktree. A later follow-up to the same review lane (to review the next revision, now on
master) failed before starting:

```
harnex: invalid argument: --cwd must be an existing directory: /home/kodeman/Projects/holmhq/holm/night-1127_jobs-s00-rev8
```

The reviewer's context (two rounds) was lost, so a fresh `ask` had to start without it.

## Why it matters

"Review in the lane's worktree, land, then keep reviewing on master" is the normal review loop.
`land` removing the worktree is correct; the follow-up then has nowhere to run.

## Proposed

Choose one:
- `reply` takes `--cwd` (or `cwd:` in the gpt-agent header) to re-home a read-only lane;
- when a read-only lane's recorded cwd is gone, `reply` falls back to the worktree's main
  checkout, and says so in the footer.

Either way, the error names the fix.

## Acceptance

- [ ] A read-only lane whose cwd was removed by `land` can take a follow-up in a named
  directory, keeping its context.
