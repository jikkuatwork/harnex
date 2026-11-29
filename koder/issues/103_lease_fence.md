---
status: resolved
priority: P2
created: 2026-11-29
updated: 2026-11-29
tags: lanes, mcp, configuration
type: feature
issue_kind: slice
---

# Issue 103 — Fence new lanes and land against checkout leases

An unattended runner may own a checkout while other processes call Harnex.
Without a shared guard, a CLI script or MCP tool can start a worker or merge
into that checkout while the runner is using it.

- [x] Declare leases in repo config and find the Git common directory without
  inherited Git redirects. A broken discovery fails closed; dead PIDs are
  ignored and an unreadable lease protects the main checkout.
- [x] Refuse launches through CLI and MCP, including `reply` when restarting a
  worker. Check lexical and physical paths, new worktree layouts and adapter
  project directories. Run completion hooks in the admitted worker directory.
- [x] Check containment for both `land`'s target and the lane worktree before
  committing or merging. Exempt only `land` into the holder's own checkout;
  strip exemption variables from workers. Follow-ups to a live worker,
  inspection, and discard do not pass through admission.
- [x] Support an optional plain-name `lock` in the Git common directory.
  A holder uses an exclusive flock on a stable lock file; Harnex uses
  non-blocking shared admission through worker creation or merge completion.
- [x] Cover refusal and allow paths in `test/harnex/lease_fence_test.rb` and
  document lock scope and holder responsibilities in `docs/configuration.md`.

The fence does not manage holder leases, stop running workers, or block
commands outside Harnex.
