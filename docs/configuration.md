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
    {"file": "runner.lease", "exempt_env": "RUNNER_CHECKOUT"}
  ]
}
```

`file` is a plain filename (not a path, `.` or `..`). Harnex looks for it
in the absolute Git common directory (`git rev-parse --git-common-dir`),
which is shared by linked worktrees. Put the declaration in the main checkout
so it also applies when launching from a linked worktree without its own
config. `exempt_env` is optional and must match `[A-Z_][A-Z0-9_]*`.

The holder writes a JSON object such as `{"checkout":"/path/to/checkout","pid":1234}`.
`checkout` must be absolute. The lease is live while its positive integer PID
exists (`kill(0, pid)`; permission denied still counts as live). If `pid` is
omitted, the lease stays live until the file is removed. A missing file or a
dead PID does not block anything. A present file that cannot be read or parsed
as a valid lease blocks the main checkout instead and is reported as unreadable.

While a lease is live, Harnex refuses `run`, `delegate`, and `ask` (including
read-only asks) aimed at that checkout or a subdirectory. For a worktree lane,
the computed worktree path is what matters, including any `lanes.worktree_path`
template. `land` is refused if its merge target is the leased checkout.
Harnex checks both lexical paths and symlink-resolved paths before creating a
worktree, branch, or pane, or starting a merge. CLI and MCP calls use the same
checks. Follow-ups (`reply`, `send`), inspection, stopping, and `discard`
are unchanged.

When the configured environment variable resolves to the leased checkout
itself (not a subdirectory), Harnex allows the holder's call. Harnex only
checks leases; the holder is responsible for creating, updating, and removing
the file. Without a `leases` declaration, there is no fence.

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
