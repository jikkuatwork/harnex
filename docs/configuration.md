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

`file` is a plain filename (not a path, `.` or `..`) in the Git common
directory shared by the worktrees. Supported layouts are a normal checkout
with a `.git` directory plus linked sibling worktrees, and a `.bare` Git
repository plus sibling worktrees. Put the declaration in the main checkout
(the checkout of the bare repo's `HEAD` branch in the `.bare` layout) so
linked worktrees can discover it without their own config. If Harnex finds
a declaration but cannot verify the layout, it refuses, naming the lease
and the holder PID if known. **Without an applicable declaration, the fence
does not change launch arguments, Git environment, history, or receipts.**

The holder writes a JSON object such as `{"checkout":"/path/to/checkout","pid":1234}`.
`checkout` must be absolute. The lease is live while its positive integer PID
exists (`kill(0, pid)`; permission denied counts as live). If `pid` is omitted,
the lease stays live until the file is removed. A missing file or dead PID
alone does not block admission. An unreadable or invalid file protects the
main checkout instead and never grants a holder exemption.

A live lease refuses CLI and MCP launches whose physical worker cwd is in the
leased checkout: `run`, `delegate`, `ask` (even read-only), and `reply` when
restarting a worker. This includes the computed worktree destination and
explicit directory options `-C`, `--cwd`, `--cwd=`, and OpenCode's `--dir`.
Harnex uses the admitted physical cwd and does not rewrite unrelated tokens.
For Git, `-C` combined with relative `--work-tree` or `--git-dir` is refused
under a declaration. Explicit receipt and claims paths are checked, and
completion hooks are re-admitted before spawning. `land` checks both the
merge target and the lane worktree (which may still need a commit). Live
follow-ups, `send`, inspection, stopping, and explicit `discard` are unchanged.

Sibling worktrees remain usable. Automatic cleanup skips leased worktrees;
a failed `delegate` launch rechecks before rollback and prints the recovery
path if it keeps the worktree. A session attributed to a leased checkout
records its chosen dispatch stream: if repo-local history would write into
that checkout, both rows go to `harnex history --global`, and terminal status
can find the routed end row even if repo-local history exists.

Only under a declaration, Harnex removes `GIT_DIR`, `GIT_WORK_TREE`,
`GIT_INDEX_FILE`, `GIT_COMMON_DIR`, and injected `GIT_CONFIG_*` entries that
set `core.worktree`. Workers and receipt/commit observers use the same Git
environment; other Git config, including `safe.directory`, credentials, SSH
and author settings, is preserved.

Optional `exempt_env` must match `[A-Z_][A-Z0-9_]*`. Set a dedicated variable
whose value resolves to the checkout in a readable live lease. This permits
only `land` **into that exact checkout**, not a launch or a merge into a
nested repository. Harnex strips the configured exemption from workers under
the declaration.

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

### Known limits

- Harnex binds the resolved cwd at launch but does not guard later symlink
  swaps elsewhere or pin the filesystem objects behind that path.
- `HARNEX_STATE_DIR` must be outside all leased checkouts. Harnex does not
  admit each write under its state root.
- Nested adapter verbs, arbitrary positional paths, shell commands and other
  sources of a tool's working directory are not interpreted by the fence.
- Preflight admits output destinations by parent directory before launch; it
  does not check each output file or re-admit cleanup.
- Other Git layouts (including separate Git dirs and arbitrary bare repos)
  are unsupported under a declaration. Broken metadata can hide a declaration
  stored in another checkout; a Git marker alone is not a reason to refuse.
- A lease does not stop existing workers or fence commands outside Harnex.
  If a lease appears after a session chose its history stream, Harnex skips
  writes it can no longer admit rather than splitting the stream.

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
