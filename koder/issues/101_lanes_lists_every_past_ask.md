---
status: open
priority: P3
created: 2026-11-23
updated: 2026-11-23
tags: lanes, mcp, output-size, orchestrator-context
type: idea
related: 93
---

# Issue 101 — `lanes` lists every past ask, so one look costs an orchestrator ~54 KB

From Holm (2026-11-23), one MCP `lanes` call during an unattended window returned 53.6 KB: one
working lane plus every finished `ask` lane, back more than 25 hours (reviews, scrap checks). The
Claude harness saved it to a file because it was too large to show. An orchestrator is told to make
"one look" per heartbeat, and each look costs context it pays for on every later turn.

Want: by default `lanes` (CLI and MCP) shows open lanes plus finished lanes whose results have not
been collected. `--all` (or `--since DUR`) brings back the history. Collected `ask` lanes drop out
after their result is read.

Workaround used: `harnex lanes | grep -E 'NAME|<lane>'` from a shell.
