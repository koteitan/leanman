[English](README.md) | [Japanese](README-ja.md)

# leanman

A Lean 4 proof-check manager for multi-agent work: one command that checks a
Lean file, picks a backend that works even inside a restricted sandbox, and
gives every job a short handle you can kill it by.

The skill itself lives in [SKILL.md](SKILL.md); the tool is
[scripts/leanman](scripts/leanman). This file explains what it is and why it
looks the way it does.

## The problem

Several agents proving Lean lemmas at the same time hit six distinct walls.

1. **`lake build` is not concurrent.** It writes into `.lake`; two of them
   racing corrupt each other. But *checking* a file writes nothing, so the two
   need different treatment rather than a blanket "don't run Lean in parallel".
2. **Silence is ambiguous.** `lean` prints nothing when a file is fine. A tool
   call whose command was cut short also returns nothing. An agent that reads
   "no output" as "proved it" reports a proof it never verified.
3. **The fast checker is unreachable from a sandbox.** `codex:rescue` runs its
   shell under seccomp that denies `socket()`, `connect()` and `bind()`, so
   nothing at all can talk to kimina-lean-server from there — not curl, not a
   Unix-domain socket, not a relay process.
4. **Killing a stuck check is dangerous.** `pkill -f lean` takes out every
   other agent's work along with the one you meant.
5. **Every project carries its own Mathlib, and a shared one is fragile.**
   Each Mathlib project holds 7–11 GB under `.lake/packages`; on one machine
   24 projects held 22 copies, 131 GiB. Linking them to one copy saves the
   space, but then a bare `lake clean` in any project — which empties the
   build directory of every package in the workspace — or a `lake update`
   destroys what all the others build against.
6. **Builds in several worktrees can take the whole machine down.** Each
   worktree is its own project with its own lock, Lake 4.30 has no `-j` and
   starts a lean for every ready module, and modules with `native_decide` can
   peak at several GB each. On 2026-11-29 three builds at once held 27.5 GB of
   RAM and 6.7 GB of swap on a 31 GB WSL machine; everything slowed 10–20
   times for two hours, then the VM stopped.

## What leanman does

- `leanman setup` is the one serial step: build the library, cache `LEAN_PATH`,
  locate a matching kimina server, record the project as the default.
- `leanman check FILE.lean` is what workers run, in parallel, from anywhere.
  It returns **0 green / 1 sorry / 2 error / 124 timeout** — a number, not a
  silence to interpret. A sorry is recognised by the kind of Lean's message
  (`hasSorry`, read from `lean --json`), not by the wording of the warning.
- It picks the backend. On Lean 4.32 and newer that is **incr**: a direct
  `lean` started from a cached snapshot of the state after the imports (~0.7s
  with all of Mathlib imported, against ~3.1s without). On older toolchains it
  is **kimina** (~0.2s) when that server is reachable *and* serves this exact
  project, otherwise a plain direct **`lean`**. The direct backends need no
  network, so a sandboxed worker runs the same command and gets the same codes.
- A direct check is bounded in time (`LEANMAN_TIMEOUT`) and in memory
  (`LEANMAN_MEMORY`); either limit stops the computation itself.
- `check` takes a shared lock, `build`/`setup` an exclusive one, so N checks
  run at full speed and none can see half-written oleans.
- Every direct check, build, setup and `leanman exec` runs in its own cgroup
  scope inside one slice capped at `LEANMAN_TOTAL_MEMORY` (70% of RAM) with
  swap off: when leanman's jobs reach it, the kernel stops one of their
  processes instead of the machine. A build also takes one of
  `LEANMAN_BUILD_SLOTS` (2) machine-wide slots, waits until
  `LEANMAN_BUILD_RESERVE` (4 GB) is free, and runs at most `-j` (4) lean
  processes, via `LEAN_NUM_THREADS` because Lake 4.30 has no `-j`. Where no
  cgroup can be made (the codex sandbox) a watchdog applies the same limits,
  and sustained memory pressure stops the largest build. A job stopped for
  memory exits 137 and says which limit it hit; a build ends within 2 s of
  its first lean stopped, instead of letting Lake go on for hours
  (`--keep-going` keeps Lake's way).
- Every job carries a **leanman-id**; `leanman ps` lists them and
  `leanman kill <id>` kills exactly one, from any directory.
- `leanman share` moves Mathlib and the packages it pins into a **read-only
  store** (`~/lean-shared/<toolchain>/<package>-<rev12>`, `chmod -R a-w`) and
  links every project at the same revision to it. Read-only is what protects
  it: a bare `lake clean`, `rm -rf` through the link or `lake update` fails
  with `permission denied` instead of deleting it, while `lake build` and
  `leanman check` write nothing there. Copies are matched by Lake's content
  hashes, and one built differently (Mathlib rebuilt locally vs. from
  `lake exe cache get`) becomes a variant, so sharing never puts a project out
  of date. `leanman clean` deletes only the project's own build; `leanman
  unshare` takes a writable copy back before a Mathlib update. `leanman build`
  and `setup` share automatically after a success and `check` notes an own
  copy (`LEANMAN_AUTO_SHARE=0` turns both off); a fresh git worktree should
  run `leanman share` before its first build, which then downloads nothing.

## Design notes

**Why the environment is the registry.** Like `isbman`, leanman injects
`LEANMAN_*` variables into each job and finds its processes by scanning
`/proc/<pid>/environ`. No daemon, no PID file that can go stale, and it works
from inside the sandbox because `/proc` reads and `kill` are permitted there.

**Why `/tmp` and not `~/.cache`.** The codex sandbox grants write access to the
workspace and `/tmp` only. Putting state in `~/.cache` would make every
sandboxed worker fail. Nothing in `LEANMAN_HOME` is precious.

**Why the `LEAN_PATH` cache exists.** `lake` costs ~1.2s of startup, and the
actual elaboration of a small proof file is ~0.09s. Caching `LEAN_PATH` and
calling `lean` directly removes most of the per-check wall time.

**Why kimina is matched against the project.** One kimina instance serves
exactly one `LEAN_SERVER_PROJECT_DIR`. Checking against the wrong project's
environment produces confident, wrong answers, so leanman uses kimina only when
the directories match, and silently prefers the slower, always-correct path
otherwise.

**Why some files are kept away from kimina.** kimina does not pass a file to
Lean as written. It takes only the leading `import` lines as the header, so an
import below a comment is rejected as misplaced; and it replaces every
`import Mathlib.X` by `import Mathlib`, which fails without a message in a
project that never built all of Mathlib. Both turn a green file into an error
(measured against a running server). leanman recognises both shapes, checks
such a file with `lean` instead, and refuses it under `--backend kimina`.

**Why the memory limits sit outside Lake.** Lake 4.30 offers no way to limit
its jobs, and a lock per project does not cover several worktrees. So the
number of lean processes is set from outside (`LEAN_NUM_THREADS` caps Lake's
own task pool: measured with 12 ready modules, 12 at once without it, 4 with
it set to 4), the number of builds by machine-wide slots, and the memory by a
cgroup, which the kernel enforces even when every user-space process is
stalled. Counting processes or builds alone is not enough — one build reached
~21 GB on its own — and memory measured as RSS is not either: it counts the
mmap'd oleans once per process and drops whatever went to swap. leanman
measures RssAnon + VmSwap.

**Why snapshots carry a manifest.** `lean --incr-load` starts a check from a
state saved by `lean --incr-header-save`, and that state points into the oleans
it was made from. Lean does not check that they are still the same files:
after a rebuild that moved objects, loading the old snapshot crashed with
SIGSEGV, and a smaller change can go unnoticed. So leanman records size, mtime
and inode of every file a snapshot depends on and compares all of them before
each load, under the shared lock that keeps a `leanman build` out. A snapshot
that fails the comparison is rebuilt; a run that dies while using one, without
blaming the file, is repeated without it.

**Why incr is preferred to kimina.** kimina answers in ~0.2s where incr takes
~0.7s, but a check inside the resident REPL cannot be timed out or killed (it
keeps running and slows every other agent), and the REPL keeps the oleans it
loaded until someone restarts it. incr is an ordinary process that reads the
disk, so every limit applies and nothing can go stale. On a toolchain that has
snapshots, `auto` therefore never uses kimina; `--backend kimina` still does.

## Measurements

On a Lean 4.33 + Mathlib project, file starting with `import Mathlib`:

| | plain `lean` | `incr` |
|---|---|---|
| one check | 3.1s | 0.7s |
| 8 concurrent checks, wall time | 5.1s | 1.9s |
| resident memory of the check | 6.7 GB | 2.4 GB |
| creating the snapshot (once per header) | — | 12–15s, 313 MB |

Taken on the pss-proof Lean project (Lean 4.30 + Mathlib), 28 cores / 31 GB:

| | |
|---|---|
| `lake env lean` (cold, via lake) | 1.81s |
| `lean` with cached `LEAN_PATH` | 1.29s |
| kimina (resident REPL) | 0.07s |
| pure elaboration of the file | 0.09s |
| 8 concurrent checks, total | 1.79s |
| marginal memory per concurrent check | ~330 MB |
| kimina probe failure inside the sandbox | 3ms |

## Relationship to upstream Lean

Compared against Lean 4.36.0-rc2 (November 2026). leanman uses what upstream
has and supplies what it does not:

| upstream | state | in leanman |
|---|---|---|
| `lean --json`, message kind `hasSorry` | since 4.8 / 4.15 | used for the verdict |
| `lean -E hasSorry` | exit 1 for a sorry and for an error alike; exit 0 before 4.31 | cannot give a three-way verdict |
| `lean -M` | enforced only at kernel check points | own watchdog on the resident set size |
| wall-clock timeout | none (`-T` counts allocations) | `LEANMAN_TIMEOUT` |
| `lean --incr-header-save` / `--incr-load` | 4.32, experimental, no validity check | the `incr` backend, with the validity check added |
| a lock between `lake build`s | `lake.lock`, disabled since 2023 | shared / exclusive lock |
| job handles, ps, kill | none | leanman-id |
| `lake check`, `lake comparator` | 4.35: kernel replay and axiom audit of a whole project | a complement, for final acceptance |
| [Lean Beam](https://github.com/leanprover/lean-beam), bundled from 4.36 | a resident language server for agents: goals, trying tactics in place | a complement, for editing files inside the project |

Two of these are worth using next to leanman rather than instead of it.
`leanman check` never looks at axioms, so a file that declares its own `axiom`
is green; `lake check` is the tool that answers "proved, and from which
axioms" for a whole project. Lean Beam serves the inner loop of one agent
editing a file in the project tree; it does not give a verdict (its
`save_ready` is true with a sorry left), needs the file inside the workspace,
and its CLI needs loopback TCP, which a socket-less sandbox does not have.

## Tests

`tests/run.sh` builds a throwaway core-only project for every installed
toolchain and runs the regression tests against it, in a private
`LEANMAN_HOME`: verdicts, text and JSON output, timeout, memory limit, kill,
and for the incr backend creation, reuse, concurrency, eviction, stale and
damaged snapshots, and for the memory limits `-j`, build slots, the reserve,
the cgroup budget, the watchdog without a cgroup, the pressure stop and
`exec` (in a cgroup slice of the test run's own). The kimina client is driven
against a small stub server,
and a worker is simulated with bubblewrap (read-only project tree, no
network). About half a minute per toolchain. A local git repository standing
in for Mathlib exercises the store: share, variants, linking before any
download, `lake clean` and `rm -rf` against the shared copy, `leanman clean`
refusals, unshare, and the unshare hint after a refused write.

## Relationship to isbman

[`isbman`](https://github.com/koteitan/isbman) is the same idea for
Isabelle/HOL, and leanman borrows its id-based reaping wholesale. The
differences come from Lean: no heap isolation is needed (a check writes
nothing into the project, so there is no store to isolate and no `gc`
subcommand), and there is more than one backend because a resident REPL exists
and is sometimes reachable, and because newer toolchains can start a check
from a snapshot.
