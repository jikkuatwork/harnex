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

- [x] Declare leases in repo config and read them from the Git common directory.
  Dead PIDs are ignored; an unreadable lease protects the main checkout.
- [x] Refuse CLI and MCP launches and land operations before changes, checking
  lexical and physical paths and the computed location of new worktrees.
- [x] Allow an exact checkout-valued environment exemption. Leave follow-ups,
  inspection, and discard alone.
- [x] Cover the refusal and allow paths in `test/harnex/lease_fence_test.rb` and
  document the contract in `docs/configuration.md`.

The fence checks admission, not lock acquisition. It does not manage lease
files, stop running workers, or block commands outside Harnex.
