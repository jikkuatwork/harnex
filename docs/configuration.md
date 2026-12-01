# Repository Configuration

Harnex has one optional repository configuration file:

```text
<git-root>/.harnex/config.json
```

It is resolved with the same git-root rule as the canonical dispatch stream.
Non-git launches use the global dispatch stream and do not invent a global
configuration file. An absent file is valid. An explicitly present malformed
file fails before agent spawn so policy is never silently ignored.

## Phase allowlist

Repositories can normalize queue/work phase names:

```json
{
  "phase": {
    "allowlist": [
      "plan-write",
      "plan-review",
      "plan-fix",
      "test-suite",
      "implement",
      "code-review",
      "code-fix",
      "mapping",
      "triage",
      "docs"
    ],
    "policy": "reject"
  }
}
```

The effective value is the first-class `harnex run --phase TEXT` value, or
`--meta.phase` when no first-class override is supplied.

- No `phase` configuration: any phase passes.
- Allowlisted phase: dispatches silently.
- `policy: "warn"`: prints a warning and dispatches.
- `policy: "reject"`: exits non-zero before spawn and writes no dispatch row.
- Harnex's own phases always pass: `preflight` (the `harnex preflight` probe)
  and the lane phases `delegate` and `ask`. A lane runs under its kind's
  phase unless `harnex delegate --phase NAME` (or `harnex ask --phase NAME`)
  names a work phase, which the allowlist then checks.

The allowlist must be an array of non-empty strings. Policy must be `warn` or
`reject`.

## Lane worktrees

`harnex delegate --worktree NAME` creates `.harnex/worktrees/NAME` on branch
`harnex/NAME`. Repositories that keep worktrees elsewhere can set templates:

```json
{
  "lanes": {
    "worktree_path": "../night-{mm}{dd}_{name}",
    "branch": "night/{mm}{dd}_{name}"
  }
}
```

- Placeholders: `{name}` (the lane), `{yyyy}`, `{mm}`, `{dd}` (the day the
  lane starts). Each template must contain `{name}`.
- `worktree_path` is relative to the main checkout; `branch` must be a valid
  branch name.
- Either key may be left out to keep its default. `land` and `discard` follow
  each lane's recorded path and branch, so changing the templates does not
  strand lanes already started. See [Lanes](lanes.md).

## Leases

An unattended runner that owns a checkout can declare lease files in
`.harnex/config.json`:

```json
{
  "leases": [
    {"file": "runner.lease", "exempt_env": "RUNNER_CHECKOUT", "lock": "runner.lock"}
  ]
}
```

`file` is a plain filename (not a path, `.` or `..`). Harnex looks for it
in the absolute Git common directory (`git rev-parse --git-common-dir`),
which is shared by linked worktrees. Put the declaration in the main checkout
so it also applies when launching from a linked worktree without its own
config. Harnex verifies that Git identifies the declaring checkout as its own
toplevel; a Git marker without a discoverable owning repository causes a
refusal even if there is no local lease declaration. Caller Git environment
redirects are removed from discovery, workers, version probes, and hooks.

The holder writes a JSON object such as `{"checkout":"/path/to/checkout","pid":1234}`.
`checkout` must be absolute. The lease is live while its positive integer PID
exists (`kill(0, pid)`; permission denied still counts as live). If `pid` is
omitted, the lease stays live until the file is removed. A missing file or a
dead PID does not block anything. A present file that cannot be read or parsed
as a valid lease blocks the main checkout instead and is reported as unreadable.

While a lease is live, Harnex refuses `run`, `delegate`, `ask` (including
read-only asks), and `reply` that would restart a worker if their pane, worker,
or adapter project directory is inside the leased checkout. For a worktree
lane, this includes its computed location from `lanes.worktree_path`. Harnex
uses the admitted physical paths to create worktrees and start panes or
workers, so retargeting the original symlink cannot move the operation.
For every adapter, Harnex also checks child arguments and option values
(including `--option=value` and `-Cdirectory`) that name existing directories,
not files. Relative directories follow cwd-changing options in order. Harnex
passes the admitted physical paths or refuses an ambiguous binding.
Explicit receipt and claims destinations are checked before launch. A sibling
lane skips automatic cleanup of leased worktrees and uses the global dispatch
stream (`harnex history --global`) if its attribution checkout is leased.
Completion hooks use the worker directory, not the attribution root, and
are checked again immediately before spawning. A refused hook is skipped
and logged without changing the worker's result.
`land` checks both the merge checkout and the lane worktree where it may
commit leftovers. The checks use lexical and symlink-resolved paths and
run before lane state, worktrees, branches, panes, or merges are changed.
CLI and MCP share the checks. `reply` to a live worker, `send`, inspection,
stopping, and `discard` are unchanged.

Optional `exempt_env` must match `[A-Z_][A-Z0-9_]*`. If it resolves to the
leased checkout in a readable live lease, it permits only `land` **into that
checkout**, not a merge into a nested repository or a launch. An unreadable
lease never grants an exemption. Harnex removes declared exemption variables
from pane and worker environments, even when the lease is absent.

### Coordinating admission with a lock

Optional `lock` is a second plain filename in the Git common directory. Use
one stable lock file per protected checkout; neither side should remove or
replace the lock file. The holder takes an exclusive `flock` **before** using
the checkout or changing the lease. Harnex takes a non-blocking shared lock
before checking the live lease and holds it through worker startup, hook
spawn, or the merge. For tmux, the outer runner releases its lock once the
pane's runner has checked admission itself or has exited; it does not wait
for worker registration. Harnex refuses if the exclusive lock is held,
except for the holder's exempt `land`, which uses the holder's existing
exclusive lock and does not take a shared one. Child programs do not inherit
lock handles.

The lock covers the checkout containing the declaration if the lease file is
absent. To lock a different checkout, declare the entry there or leave its
stable `checkout` in the lease file (with a dead PID when inactive) so Harnex
can route the lock before the holder publishes a live lease. Do not move a
lock's scope as part of acquisition. Work outside that checkout does not take
its lock. Without a `leases` declaration, there is no fence.

## Events, output, and receipt retention

Per-session event JSONL, output transcripts, and generated proof receipts live
under Harnex's local state directory and are not the durable dispatch stream:

```text
~/.local/state/harnex/events/
~/.local/state/harnex/output/
~/.local/state/harnex/receipts/
```

Defaults apply independently to each directory:

- maximum age: 45 days;
- maximum total size: 1 GiB.

Override them in repo configuration:

```json
{
  "retention": {
    "events": {
      "max_age_days": 45,
      "max_bytes": 1073741824
    },
    "output": {
      "max_age_days": 45,
      "max_bytes": 1073741824
    },
    "receipts": {
      "max_age_days": 45,
      "max_bytes": 1073741824
    }
  }
}
```

Environment variables take precedence:

```text
HARNEX_EVENTS_MAX_AGE_DAYS
HARNEX_EVENTS_MAX_BYTES
HARNEX_OUTPUT_MAX_AGE_DAYS
HARNEX_OUTPUT_MAX_BYTES
HARNEX_RECEIPTS_MAX_AGE_DAYS
HARNEX_RECEIPTS_MAX_BYTES
```

Limits must be positive integers. Harnex deletes only regular files directly
owned by the `events`, `output`, and `receipts` directories: expired files first, then the
oldest unprotected files until the size cap is met. It never follows paths
outside those directories. Files for the current session, live registry PIDs,
and alive uncompleted dispatch-start rows are protected. If protected files
alone exceed a cap, Harnex reports the directory over cap rather than deleting
them.

A bounded prune runs opportunistically when a dispatch starts. Inspect or force
the same policy with `doctor`:

```bash
harnex doctor                    # sizes, limits, and last-prune status
harnex doctor --prune --dry-run  # preview bounded candidate paths, do not delete
harnex doctor --prune            # apply now
```

`--dry-run` is valid only with `--prune`. Manual prune bypasses the automatic
cadence but preserves the same live/current safety rules.

Set `HARNEX_STATE_DIR` before launching Harnex when tests or isolated automation
need a disposable local-state root.
