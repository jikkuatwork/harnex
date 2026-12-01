---
status: resolved
priority: P2
created: 2026-11-29
updated: 2026-12-01
tags: lanes, mcp, configuration
type: feature
issue_kind: slice
---

# Issue 103 — Fence new lanes and land against checkout leases

An unattended runner may own a checkout while other processes call Harnex.
Without a shared guard, a CLI script or MCP tool can start a worker or merge
into that checkout while the runner is using it.

- [x] Stay inert without an applicable lease declaration. Discover and verify
  leases for `.git` plus linked sibling worktrees and `.bare` plus sibling
  worktrees. Refuse an unverifiable layout only if a declaration is found;
  name the lease and holder PID if known. Ignore dead PIDs as live leases.
- [x] Refuse new CLI and MCP workers, including `reply` restarts, in the leased
  checkout. Bind the physical cwd and check only explicit directory options.
  Refuse Git `-C` with relative `--work-tree` or `--git-dir`. Admit explicit
  receipt/claims paths and recheck completion hooks. Scrub only checkout Git
  redirects and the configured holder exemption; observers use the worker's
  sanitized Git environment.
- [x] Check `land`'s target and lane worktree before committing or merging.
  Only `land` into the holder's exact checkout is exempt; unreadable leases
  never exempt. Live follow-ups, inspection and explicit discard are unchanged.
- [x] Support a stable plain-name lock in the Git common directory. Hold shared
  admission through worker creation or merge completion; exempt `land` uses
  the holder's exclusive lock. Evaluate shared declarations in either order.
  A tmux outer runner releases at inner admission or pane exit, not registration.
- [x] Skip leased worktrees during automatic cleanup. Re-admit failed-launch
  rollback and print a recovery path if refused. Record one history stream
  per fenced session; route out of leased attribution roots and resolve routed
  terminal status when local history also exists.
- [x] Cover the supported layouts, allow/refusal paths, and no-declaration
  compatibility in `test/harnex/lease_fence_test.rb`; see `docs/configuration.md`
  for configuration and holder responsibilities.

## Known limits

- The bound physical cwd does not protect later symlink swaps elsewhere (or
  replacement of the filesystem objects that make up the bound path).
- `HARNEX_STATE_DIR` must be external to leased checkouts; individual state
  writes are not fenced.
- Nested adapter verbs, positional directories and arbitrary shell commands
  are not interpreted. Only documented explicit directory options are checked.
- Preflight admits output destinations by parent directory before launch, not
  by checking each output file or re-admitting cleanup.
- Layouts other than the two supported ones are not admitted under a discovered
  declaration. Missing or broken Git links can hide another checkout's config;
  no declaration found means no fence.
- The fence does not manage leases, stop existing workers or block commands
  outside Harnex. If a lease appears after history routing, writes that can no
  longer be admitted are skipped, not redirected to a second stream.
