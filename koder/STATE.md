# Harnex State

Updated: 2026-11-30 | 09:31 PM | IST

Thin session handoff. History: `CHANGELOG.md`; release evidence:
`koder/releases/`; implementation detail: linked issues/plans.

## Past

- **Latest session: the site footer drops its "A Holm app" badge** (`6bd4262`); rebuilt
  and deployed (harnex.zyt.app generation 8, verified live). Logged #102 (`10cde05`; that
  commit also carries 14 lease-fence dispatch rows, since `.harnex/` is gitignored and the
  separate telemetry commit did not run).
- **0.30.2 published** (RubyGems, tag `v0.30.2`, GitHub, site), fixes #99: on macOS `ask`
  and `wait --timeout` failed with EPERM (`kill(-pgid)` on a zombie-only group). Record:
  `koder/releases/0.30.2.md`.
- **0.30.1 published**, fixes #93: settled lanes read `done`/`failed`, never `running`; Pi
  refusals settle as `policy_refusal`, Pi's no-details error as
  `provider_error_unexplained`. Record: `koder/releases/0.30.1.md`. Open: Pi drops OpenAI's
  trailing `error` event, so refusals still arrive as the no-details error.
- **0.30.0 published**, fixes Holm's lane friction #89–#92 (bare-layout lane namespace,
  `lanes.worktree_path`/`lanes.branch` templates, honest in-place footers, interjected
  sends in results). Record: `koder/releases/0.30.0.md`.
- **Earlier:** 0.29.x put the `gpt` agent in the gem and launched https://harnex.zyt.app;
  #87 agent smoothness on 0.22.0–0.28.0 (plan `koder/plans/39_agent_smoothness.md`, evals
  `evals/agents/run`); #86 slices 1–2.

## Present

- **Local = public = 0.30.2** (RubyGems, tag `v0.30.2`, https://harnex.zyt.app), installed
  on Holm's VM and M4 host. `main` is ahead of `origin` (#101, #102, footer, this state);
  not pushed.
- **Unlanded branch `lease-fence`** (worktree `../harnex-lease-fence`, clean, 6 commits
  ahead of `main`): checkout leases — new lanes are fenced and `land` checks leases;
  directory arguments are fenced across all worker adapters. Its lanes were accepted on
  2026-11-29, but it has no issue or CHANGELOG entry and has not been reviewed here.
- **Site CLI docs leak the builder's paths:** `site/build.rb` renders `harnex mcp` help
  (expanded `~/.pi/agent/mcp.json`) and `harnex preflight --task-root` (`Dir.tmpdir`, from
  `lib/harnex/commands/preflight.rb:57`) with machine paths — this VM's now, a Mac's
  before. Not logged as an issue yet.
- **macOS works from 0.30.2** (#99). The suite still has 19 macOS-only failures, all test
  portability (`/var` vs `/private/var`, `/proc`): #100. Linux: 861 runs, 0 failures.
- **Publishing over non-interactive ssh:** run `bin/gem-push` inside `zsh -ic`.
  `GEM_HOST_API_KEY` and `~/commands/otp` load only in interactive shells; without them it
  fails with `otp: command not found`, then a 401.
- **Owner direction:**
  - harnex work follows Holm's lane usage (Holm Issue 1050); fold what it surfaces into
    harnex issues;
  - exclusively Pi + GPT models; run `pi update` before Pi-adapter work;
  - every release is published and installed immediately, with the site (full CLAUDE.md
    checklist).
- **Holm:** runs `"policy": "reject"` (Holm `35e126858`), which needs ≥0.29.1; it picks up
  a new version only after `/mcp` reconnects harnex or the session restarts.
- **pi repo:** last seen in sync with `origin/master`, except an uncommitted
  `.pi/skills/feedback/references/01_usage.md` change that is not harnex's.
- **Site:** after a docs change, run `ruby site/build.rb`, then
  `holm @zyt app deploy site/app --spec-v1 --host harnex.zyt.app --force`.
  - Feedback project `6jyd3ya4`: the form's logo is `site/app/web/icon-512.png`;
    re-upload it if the mark changes.
  - The launcher button still shows the feedback app's bubble mark (patching
    `site/src/assets/feedback.js` was offered, not done).
- **MCP is registered:** Claude Code at user scope (RubyGems wrapper `.../bin/harnex mcp`);
  Pi in `~/.pi/agent/mcp.json` (exposure direct); `harnex doctor` reports `integrations`.
- **Claude Code facts:** agent types and MCP servers load at session start; a main-session
  MCP call auto-backgrounds after 2 minutes; headless `claude -p` stops background work
  after 10 idle minutes (`CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=0` lifts it); background
  results reach the parent XML-escaped.
- **Repo skills drift:** `koder-pattern drift` reports the `open`/`close` skills need a
  merge and `close/bin/scratch-invariant.sh` is missing; `koder-pattern upgrade` fixes it.

## Future (suggested order)

1. **Review and land `lease-fence`**; give it an issue and a CHANGELOG entry, then decide
   whether it ships as 0.31.0.
2. **#101** (`lanes` lists every past ask, 54 KB per look) and **#102** (a follow-up to a
   read-only lane fails once `land` removed its worktree) — fresh friction from Holm.
3. **#100:** make the suite green on macOS.
4. **Site path leak:** render `~`/tmp-dir placeholders in the CLI docs, rebuild, deploy.
5. #92's optional ask: refuse a direct `send` to a lane another session owns.
6. **#86 slice 3 rest:** automatic capacity retry/fallback for `delegate` and `run`
   (with #59/#82).
7. **Eval follow-ups:** an Opus-supervisor round; worktree bootstrap for repos that need
   `.env` or dependencies; rerun `evals/agents/run` after any agent-facing change.
8. **Site follow-ups:** Safari, Firefox, installed on a phone; the link preview in a real
   unfurler (Slack, X, iMessage).
9. **#97 remote host lanes** (`--on HOST`, MCP `host`, `fetch`/`land` round-trip; pairs
   with #95 lane caps). **#98 first:** over non-interactive ssh the second lane dies with
   `duplicate session: harnex` (`run.rb` picks new-window by `$TMUX` alone).
10. **#96 dispatch work-item metadata flags** — a downstream process review waits on it.
11. #41 Slice C (`docs/public_api.md`), #78 pane time markers, #17, #16 (macOS), #59.
