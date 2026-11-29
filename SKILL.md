---
name: leanman
description: Check Lean 4 proof files safely from many agents at once, kill runaway checks by handle, and keep the read-only Mathlib store that projects share. ALWAYS use this instead of bare `lake build`, bare `lean file.lean`, raw curl to kimina-lean-server, `pkill -f lean`, and instead of bare `lake clean` (use `leanman clean`) or `lake update` / `lake exe cache get` in a project whose packages are shared (`leanman unshare` first). Triggers whenever you would verify a Lean file, when several agents check proofs concurrently, when a check hangs and must be killed, when a worker runs inside the codex sandbox where kimina-lean-server is unreachable, when you would clean, update or bump Mathlib / the toolchain of a project, when a build fails with "permission denied" under ~/lean-shared, when a new Mathlib project is set up, when a git worktree of a Mathlib project is created (run `leanman share` in it before the first build), when builds or checks run out of memory or swap, or when a heavy non-Lean command (a project's own checker or search) should share the memory budget (`leanman exec`). Each job gets a short leanman-id (a leanman handle, not a PID); kill it by leanman-id from anywhere.
---

[English](README.md) | [Japanese](README-ja.md)

# leanman — Lean 4 proof-check manager

`leanman` is the single command for checking Lean 4 files under concurrency,
plus precise, leanman-id-based process control. It is the Lean counterpart of
[`isbman`](https://github.com/koteitan/isbman) and follows the same model. On PATH
(`~/bin/leanman` → `~/code/leanman/scripts/leanman`).

A **leanman-id** is leanman's own short handle for a job (e.g. `04f31d`). It is
NOT a system PID.

## Roles

- **Manager** (Claude Code, full permissions): runs `leanman setup` once, owns
  every `leanman build`, kills stuck jobs with `leanman kill`.
- **Worker** (`codex:rescue` subagent, or another Claude Code): writes proof
  files in its own workspace and runs `leanman check` only. Workers never run
  `lake build` and never touch the project tree.

## Use it by default

- **Prepare (manager, once, serial)**: `leanman setup [-C PROJECT]` — runs
  `lake build`, caches `LEAN_PATH` + the `lean` binary, finds a matching
  kimina-lean-server, and records the project as the default so workers can
  just say `leanman check FILE.lean` from anywhere. `--no-build` skips the
  build when the library is already current; `--no-default` caches without
  claiming the shared default (see below); `--set-default` takes the default
  over on purpose.

  **`setup` is optional.** If every command passes `-C PROJECT`, you can skip
  it entirely: the first `check` resolves and caches `LEAN_PATH` itself
  (~1.9s), and later ones are ~1.4s. Use `setup` for the `lake build` and for
  recording a default — not because checks require it. `leanman build` leaves
  the cache refreshed, so a build never costs the next check anything.

- **Check (worker, parallel)**: `leanman check [-m MEMO] FILE.lean`. Add `-C
  PROJECT` if no default is recorded, `--json` for machine-readable output,
  `--backend incr|kimina|lean` to override the automatic choice. `-m` labels the job
  in `leanman ps` — pass it when several agents run at once.

- **Build (manager only)**: `leanman build [-m MEMO] [-j N] [--keep-going] [lake-build-args...]` —
  wraps `lake build` under an exclusive lock, in one of the machine's build
  slots, inside the memory budget, with at most N lean processes at once
  (default 4). See *Memory* below.

- **Exec**: `leanman exec [-m MEMO] [--memory MB] [--timeout D] -- CMD...` — runs
  any heavy command (a project's own checker, a search script) as a leanman
  job: inside the memory budget, listed by `ps`, stopped by `kill`.

- **List**: `leanman ps` — every running job, globally, with leanman-id, kind,
  private memory (RssAnon + VmSwap, in MB below 1 GB; the oleans a job reads
  are not counted, so it is less than RSS), state (`run`, `wait-slot`,
  `wait-mem`, `oom`), directory, memo, elapsed time and target. Before them,
  on stderr, a line about the machine's free memory, swap and memory pressure,
  and one about the budget: what the jobs use, and apart from it the page
  cache, which the kernel frees before it stops a job.

- **Kill**: `leanman kill <leanman-id>` from ANY directory. Also
  `leanman kill --all`, or `leanman kill` with no argument to kill the jobs
  started from the current project.

- **Diagnose**: `leanman doctor` — which backend would be used and why, whether
  this shell is sandboxed, whether the `LEAN_PATH` cache is fresh, whether
  this toolchain supports snapshots (and how many are cached), which
  packages are shared read-only from the store, and the memory budget and
  build limits in force.

- **Clean (manager only)**: `leanman clean [-C PROJECT]` — deletes THIS
  project's `.lake/build` and nothing else. `leanman clean PKG` cleans an
  own-copy package; mathlib and shared packages are refused (exit 3). Never use
  bare `lake clean`: it empties the build directory of every package in the
  workspace, Mathlib included.

- **Share / unshare (manager only)**: `leanman share [-C PROJECT]` links
  Mathlib and the packages it pins to the read-only store in `~/lean-shared`;
  `leanman unshare [-C PROJECT] [PKG...]` takes own, writable copies back.
  `leanman build` / `setup` share automatically after a success. **Run
  `leanman share -C <worktree>` right after every `git worktree add`, before
  the first build.** See *Shared packages* below.

## Read the exit code, never the output

```
0    green    no error, no sorry
1    sorry    compiles, but a sorry remains
2    error    Lean reported an error
3    infra    usage error, no project, no backend, refused default takeover
124  timeout  killed by LEANMAN_TIMEOUT — a runaway proof
137  killed   stopped for memory: LEANMAN_MEMORY, or the shared budget
              (`leanman: killed ...` names which; --json "reason": "memory")
143  killed   stopped by `leanman kill` (SIGTERM; 137 if it needed SIGKILL,
              130 on Ctrl-C) — reported as `killed`, not as a failed proof
```

Only 0 is green. Everything else means the file is not proved, but 124/137/143
additionally mean *nothing was decided* — the check never finished, so do not
report it as an error in the proof either. After a 137 for memory, run fewer
things at once (`leanman ps`), not a different proof.

This matters more than it looks. `lean` prints **nothing** on success, and a
tool call whose command was cut short also returns empty output. "No output"
therefore does not mean green, and an agent that reports success from silence
is reporting a proof it never verified. `leanman check` collapses that to one
number: only exit 0 is green.

A check stopped for memory exits 137 (leanman 1.0.3 and earlier exited 2), with
`leanman: killed — ...` as its last line: either it held more than
`LEANMAN_MEMORY` (default 8192 MB) of private memory, or all leanman jobs
together reached the budget and the kernel stopped this lean. Like 124, that
run decided nothing about the proof.

`--json` prints one object: `id`, `verdict`, `exit`, `backend`, `file`,
`seconds`, `millis`, and `raw` (the text a bare `lean FILE` would print). The
direct backends add `snapshot` (what the incr backend did — see below) and
`messages`: Lean's own message objects with `severity`, `kind`, `pos`, `endPos`
and `data`. Read those instead of parsing `raw`. A sorry is the message whose
`kind` is `hasSorry`; that kind, not the wording of the warning, is what
decides exit 1.

### `#print axioms` output is void unless the exit code is 0 or 1

Lean fills a **failed elaboration** with `sorryAx`, and the partially
elaborated term can drag in further axioms with it. A declaration whose proof
errored therefore reports axioms it does not use — `sorryAx`, and
`Classical.choice` alongside it — even when the file contains no `sorry`:

```
$ grep -c sorry t-ax2.lean
0
$ leanman check --json t-ax2.lean
  verdict: error / exit 2
  error : Tactic `rfl` failed: ...
  info  : 'PSS.t_c' depends on axioms: [propext, sorryAx, Classical.choice, Quot.sound]
```

Since `sorryAx > 0` is normally treated as an unconditional regression, reading
that line without checking the exit code first produces a false alarm — the
direction that teaches people to discount the check.

It is most convincing in a multi-theorem file: the declarations that *did*
elaborate print clean `[propext, Quot.sound]` lines a few rows above, so the
block reads as "this one theorem regressed and picked up choice as well". It
regressed in no way; it has simply not elaborated yet.

**Read the exit code first.** `check` tests for errors before anything else, so
exit 2 means Lean reported at least one error and **every** axiom figure in
that run is void — not only `sorryAx`. Only on exit 0 or 1 does
`#print axioms` describe the proof you actually wrote. There is no separate
error count in `--json` because the exit code already carries it; `messages`
(or `raw`) holds the full message list if you need details.

`leanman check` never looks at axioms: a file that declares its own `axiom`, or
proves by `native_decide`, is green. For the question "is the whole project
proved, and from which axioms", Lean 4.35 and newer ship `lake check`: it
builds the default targets, replays them through the kernel and fails on any
axiom outside the standard ones (exit 0 / 1 / 2; Linux with `bubblewrap`). Use
it for final acceptance, not in the inner loop — it is a whole-project build.

## Several projects on one machine

`LEANMAN_HOME` holds **one** recorded default project, shared by every agent
and every session on the box. A worker that runs a bare
`leanman check FILE.lean` — no `-C`, not inside a project tree — resolves
through it. So on a machine proving more than one project at a time:

- **Pass `-C PROJECT` in every worker prompt.** It costs one flag and removes
  the whole class of "verified against the wrong project" mistakes.
- If you are the *second* project, run `leanman setup --no-default -C PROJECT`
  (or skip `setup` altogether). Plain `setup` now refuses to repoint an
  existing different default and tells you to choose `--set-default` or
  `--no-default`, so the accident cannot happen silently — but only the
  refusal is automatic; picking the right flag is yours.
- `leanman doctor -C PROJECT` prints which project currently owns the default
  and warns when it is not the one you asked about.

`leanman ps` shows the last two path components (`trio/lean`, `git/lean`),
because Lean projects are conventionally `<name>/lean` and a bare basename
makes every project on the machine look identical.

## Hard rules

- **Never** run `lake build` from a worker agent, and never run it from more
  than one place at a time. It writes into `.lake`; concurrent writers corrupt
  each other. `leanman build` / `leanman setup` serialise it behind an
  exclusive lock — that is the only approved path.
- **Never** use `pkill -f lean` / `pkill -f lake`. A blanket kill hits every
  concurrent agent. `leanman kill <leanman-id>` (or `--all`) is the only
  approved kill path.
- **Never** run bare `lake clean`. It deletes the build outputs of EVERY
  package of the workspace, Mathlib included. Use `leanman clean`, which
  removes only the project's own `.lake/build`. Cleaning Mathlib is forbidden
  outright: its outputs come from `lake exe cache get`, a rebuild takes hours.
- **Never** run `lake update`, `lake exe cache get` or a `lean-toolchain` bump
  in a project with shared packages without `leanman unshare` first, and
  **never** `chmod` anything under `~/lean-shared`. A "permission denied" there
  is the store doing its job: the command tried to change what other projects
  build against. The fix is `leanman unshare`, not write permission.
- **Never** POST to kimina-lean-server by hand. `leanman check` picks it only
  when it is reachable AND serves this exact project; a hand-rolled curl can
  silently verify against a different project's environment.
- **Never** run a heavy command next to leanman jobs outside leanman. Run it
  as `leanman exec -- CMD`, so it counts against the same memory budget, or
  the budget cannot protect the machine from it.
- Workers do **not** edit library files that other agents import. They write
  their own proof files. When a library really must change, the manager stops
  the fan-out, runs `leanman build`, restarts kimina if one serves the project,
  and resumes.

## Shared packages: the read-only store

A Mathlib project carries 7–11 GB of Mathlib and its dependencies under
`.lake/packages`. On this machine those copies live once, in a read-only
store, and every project that pins the same revision links to them:

```
~/lean-shared/<toolchain>/<package>-<rev12>[.N]/        chmod -R a-w
<project>/.lake/packages/mathlib  ->  ~/lean-shared/leanprover-lean4-v4.30.0/mathlib-c5ea00351c28
```

`leanman doctor` shows it as `packages  9 read-only from ~/lean-shared, 2 own
copies (bmselempattern pss)`. Shared by default are Mathlib and every package
Mathlib's manifest pins (batteries, aesop, Qq, …). A project's own
dependencies that are developed alongside it (`pss`, `bmselempattern`, …) stay
writable copies unless you name them.

**Read-only is the protection, not a convention.** A bare `lake clean`, an
`rm -rf .lake/packages/mathlib/`, a `lake update` or a `lake exe cache get` run
in any project fails with `permission denied` instead of deleting or rewriting
what the other projects use. A normal `lake build` / `leanman build` / `leanman
check` writes nothing there (verified), so N agents in N projects never
contend on it.

**Variants `.2`, `.3`.** Two copies of the same Mathlib revision are not always
interchangeable: Mathlib rebuilt locally and Mathlib from `lake exe cache get`
agree on every `.olean` but not on some `.olean.private` / `.ilean`, and a
project built against one is out of date against the other (measured: its own
modules that import Mathlib need rebuilding). `share` therefore compares Lake's
content hashes (`*.hash`) and links a project only to a stored copy that agrees
with its own; a copy that agrees with none is stored as the next variant. No
project goes out of date by being shared.

| task | do |
|---|---|
| clean this project's build | `leanman clean -C P` |
| clean an own-copy dependency | `leanman clean -C P pss` |
| update Mathlib / bump the toolchain of P | `leanman unshare -C P` → `lake update` (or edit `lean-toolchain`) → `lake exe cache get` → `leanman build -C P` → `leanman share -C P` |
| a new git worktree of a Mathlib project | right after `git worktree add`, BEFORE any build or check: `leanman share -C <worktree>/<lean dir>`. `.lake/` is git-ignored but `lake-manifest.json` is tracked, so the worktree has the manifest and no packages: share links everything from the store and nothing is downloaded. Skip it and the first build clones Mathlib and fetches its cache, ~7 GB per worktree (that is how most of the old 22 copies came about) |
| a new Mathlib project | create it as usual. `leanman build` shares its Mathlib after the first successful build by itself (see *Automatic share* below). If its manifest already pins a stored revision before anything is downloaded, run `leanman share -C P` first and the download is skipped |
| `permission denied` under `~/lean-shared` during a build | the build wanted to change a shared package. Do not chmod. `leanman unshare -C P <package>` and build again; `leanman build` prints this hint itself |
| share a project's own dependency too | `leanman share -C P pss` (it then needs `unshare` before every `lake update pss`) |

`share` skips (exit 1, with the reason) a copy that is not at the manifest's
revision, has local modifications, or whose own manifest pins other
dependency revisions than the project. It takes the project's exclusive lock
and fails fast with exit 3 if a `leanman build` / `check` holds it. A whole
`.lake/packages` symlinked to another project's (the old way of sharing) is
turned into the project's own directory first, since that arrangement is
shared AND writable.

### Automatic share, and the own-copy note

- **`leanman build` and `leanman setup` share by themselves.** After a
  successful build they run `leanman share --auto`: Mathlib and the packages
  it pins are moved into the store or linked to it, exactly as `leanman
  share` would. It prints something only when it did something or could not
  (and why), and it never changes the build's exit code.
- **`leanman check` notes an own copy.** When Mathlib in the project is a
  real directory instead of a link, every check prints
  `note: mathlib here is an own 7–11 GB copy …  the manager should run:
  leanman share -C P`. A worker cannot fix that (it must not touch the
  project); report it to the manager.
- **Opt out with `LEANMAN_AUTO_SHARE=0`**: no automatic share and no note.
  For a manager that keeps an own copy on purpose for a while — e.g. while
  patching Mathlib locally. A copy with local modifications is never shared
  anyway.
- Neither helps an agent that runs bare `lake build` / `lake env` in a fresh
  worktree: that downloads before leanman is ever involved. Hence the
  worktree rule above.

A store entry no project links to any more can be deleted by hand
(`chmod -R u+w DIR && rm -rf DIR`) — check with
`find ~/proofs ~/code -type l -lname 'DIR*'` first.

## Backends

| | latency | needs network | timeout kills the work? | available |
|---|---|---|---|---|
| `incr` | ~0.7s | no | yes | Lean 4.32 and newer |
| `kimina` | ~0.2s | yes | **no** — see below | when a server serves this project |
| `lean` | the import cost: ~1.3s to ~3s | no | yes | always |

`incr` and `lean` are the same checker: a direct `lean` process reading the
oleans on disk. `incr` starts it from a snapshot of the state after the
imports, which is where nearly all of a small check's time goes (measured with
`import Mathlib` on Lean 4.33: 3.1s plain, 0.7s from the snapshot).

`codex:rescue` runs its shell under seccomp that denies `socket()`, `connect()`
and `bind()` outright, so **no** HTTP client can reach kimina from there — not
curl, not a Unix socket, not a relay. The direct backends need no network at
all, so a sandboxed worker runs the identical command and gets the identical
exit codes. Detection is free: the failed probe costs ~3ms under the sandbox.

### Choosing a backend

Default to `auto` — write plain `leanman check FILE.lean` and let it decide.
Override only for the reasons in the last table of this section.

| how | effect |
|---|---|
| `leanman check FILE.lean` | `auto` (default): `incr` when the toolchain has it; otherwise kimina when usable, else `lean` |
| `leanman check --backend incr FILE.lean` | snapshot-started `lean`; **exits 3** on a toolchain without `--incr-load` |
| `leanman check --backend lean FILE.lean` | always plain `lean`; no snapshot, and kimina is never consulted |
| `leanman check --backend kimina FILE.lean` | kimina required; **exits 3 if unreachable** instead of silently falling back |
| `LEANMAN_BACKEND=lean` | change the default for a whole agent / fan-out |
| `LEANMAN_KIMINA_URL=http://host:port/api/check` | point at a specific instance; skips the project match |

On Lean 4.32 and newer `auto` is always `incr`: it is fast enough, and unlike
kimina its checks can be timed out, killed and memory-limited, and it cannot
answer from oleans older than the ones on disk. On older toolchains `auto`
picks kimina only when **all** of these hold:

1. an endpoint is known — `LEANMAN_KIMINA_URL`, else the URL `leanman setup`
   recorded for this project, else the kimina `.env`;
2. if it came from the `.env`, that instance's `LEAN_SERVER_PROJECT_DIR` equals
   this project root — one kimina serves exactly one project, and checking
   against another project's environment yields confident, wrong answers;
3. the port answers a plain GET;
4. kimina would read this file's header the way Lean does — see *kimina does
   not check the file as written* below. If not, `auto` uses `lean` for that
   file and says why.

Otherwise it uses `lean`. To disable kimina for one project permanently,
delete `$LEANMAN_HOME/proj/<slug>/kimina.url` — but note a matching `.env`
lets it be rediscovered, so `LEANMAN_BACKEND=lean` is the reliable switch.

`--backend kimina` fails loudly on purpose. Silently degrading to `lean` would
hide the case where you believed you were checking against the resident REPL
and were not.

### When to override

| situation | use |
|---|---|
| ordinary proof iteration | `auto` (nothing to pass) |
| the proof might not terminate — unbounded `decide`, deep `simp`, recursion with no visible fuel | Lean 4.32+: nothing, `incr` is killable. Older: `--backend lean` |
| right after `leanman build`, before the manager has restarted kimina | Lean 4.32+: nothing. Older: `--backend lean` — the REPL still holds the previous oleans |
| a bulk run where kimina's ~0.2s actually matters and a wrong backend must not pass unnoticed | `--backend kimina` |
| you want the reference path, with no experimental Lean feature involved | `--backend lean` |
| worker running inside the codex sandbox | nothing — `auto` already resolves to a direct backend |

## The incr backend: header snapshots

`lean --incr-header-save` writes the state after a file's imports to disk and
`lean --incr-load` starts from it. leanman keeps one snapshot per project,
toolchain and **exact header**, creates it on first use, and reuses it for
every later check with that header. Everything after the imports is elaborated
and kernel-checked as in a plain run, so verdicts and messages are the same.

Measured on a Lean 4.33 + Mathlib project, file starting with `import Mathlib`:

| | plain `lean` | `incr` |
|---|---|---|
| one check | 3.1s | 0.7s |
| 8 concurrent checks, wall time | 5.1s | 1.9s |
| resident memory of the check | 6.7 GB | 2.4 GB |
| creating the snapshot (once) | — | 12–15s, 313 MB on disk |

The verdict line and `--json` report what happened as `snapshot`:

```
hit      a valid snapshot was used
created  none existed, or it was stale: this check made one and used it
busy     another job is creating it right now: ran without, no waiting
failed   it could not be created (retried after 10 minutes): ran without
retry    lean died while using it without reporting an error: the snapshot
         was dropped and the check run again without
off      backend lean
```

**Give every worker of a fan-out the same header lines.** Lean reuses a
snapshot only when the header — the imports plus any comment before or between
them — is identical byte for byte. A file with another import list, or another
comment above the imports, gets its own snapshot: with Mathlib that is another
~15s and ~313 MB. At most `LEANMAN_SNAP_MAX` (default 4) are kept per project,
least recently used dropped first.

**Why it is safe to rely on.** Upstream calls these flags plumbing: lean does
not check that a snapshot still matches the oleans it points into, and loading
a stale one crashes (measured: SIGSEGV after a rebuild that moved objects) or
reads other data. leanman therefore records every file a snapshot depends on
(size, mtime, inode) and re-checks all of them before each load, under the
shared lock that excludes a `leanman build`. One changed file and the snapshot
is thrown away and rebuilt — so nothing has to be restarted after a library
rebuild. And when lean exits abnormally while using a snapshot, without
blaming the file, that run is not allowed to decide: it is repeated without.

Costs to know about:

- The first check with a new header pays for the creation. That time is
  bounded by `LEANMAN_SNAP_TIMEOUT` (default 120s) and is **not** charged to
  `LEANMAN_TIMEOUT`; creation may use twice `LEANMAN_MEMORY`.
- Checking the dependency files costs ~0.1s per check on a Mathlib-sized
  import closure (52,000 files).
- Snapshots live in `LEANMAN_HOME`. Where `/tmp` is a tmpfs they occupy RAM.
- lean is started with address randomisation off, because a snapshot loads
  2–3x slower whenever its preferred address is taken (measured 0.45s against
  1.2s, about every second run). A Lean file can already run arbitrary code
  through `#eval`, so no boundary is given up.
- The flags are marked EXPERIMENTAL upstream. `LEANMAN_BACKEND=lean` switches
  the whole mechanism off. As before, final acceptance of a project rests on
  `leanman build` (plus `lake check`), not on any single check.

## The one thing a timeout cannot do on the kimina backend

`LEANMAN_TIMEOUT` and `leanman kill` reap the **client**. On the `lean` backend
that is the whole computation, so a runaway proof dies. On the `kimina` backend
the elaboration is happening inside the server's resident REPL, and dropping
the HTTP connection does not stop it — the snippet runs to completion in the
server, and while it does, every other agent's checks slow down roughly 10x
(measured: 210ms → 2833ms, recovering once the REPL is free).

So when a proof might not terminate — an unbounded `decide`, a deep `simp`, a
recursion with no obvious fuel — run it on a direct backend: `incr`, or
**`--backend lean`** where the toolchain has no snapshots. You pay ~1.1s more
per check there and get a timeout that actually kills the work. Reserve the
kimina backend for proofs you expect to converge.

On Lean 4.32 and newer `auto` never picks kimina, so this section applies only
to older toolchains and to an explicit `--backend kimina`.

## kimina does not check the file as written

kimina splits a snippet into header and body itself, and two of its rules
change the verdict. Both were measured against a running server:

- Only the leading run of blank and `import ` lines is the header. An import
  below a comment or a copyright block stays in the body, where Lean rejects
  it with `invalid 'import' command` — an error for a file that is green.
- Every `import Mathlib.X` is replaced by a single `import Mathlib`. In a
  project that never built all of Mathlib (pss-proof builds only what it
  imports) that header fails, kimina does not say so, and the body is judged
  without Mathlib: `import Mathlib.Tactic` plus an `omega` proof is green on
  `lean` and `unexpected token '+'` on kimina.

So `auto` sends such a file to `lean` instead and prints the reason, and
`--backend kimina` refuses it with exit 3. Where all of Mathlib *is* built,
the second rule works the other way and leanman cannot detect it: kimina
checks against more imports than the file names, so a file that forgot an
import can be green on kimina and still fail to compile on its own.

## Driving `codex:rescue` as a worker

Measured on codex-cli 0.147.0 with the Codex Companion plugin 1.0.6.

### Launch it from the Agent tool, not the slash command

Spawn `subagent_type: "codex:codex-rescue"` with the `Agent` tool. That
subagent declares `tools: Bash`, so it *cannot* prompt the user. The
`/codex:rescue` slash command is a different path — it holds `AskUserQuestion`
and asks "continue the existing Codex thread or start a new one?" once per
invocation whenever a resumable thread exists, so twenty rescues mean nineteen
prompts. Either way, passing `--fresh` (or `--resume`) suppresses the question,
and `--wait` / `--background` chooses whether the manager blocks.

Leave `--model` and `--effort` unset; they come from `~/.codex/config.toml`.

### What its sandbox allows

| | |
|---|---|
| `socket()` / `connect()` / `bind()` | **denied, EPERM** — kimina is unreachable by any means: no curl, no Unix socket, no relay process |
| the Lean project tree | **read-only** — the worker cannot edit it or build it |
| its cwd and `/tmp` | writable (with `--write`; read-only otherwise, cwd included) |
| `/proc/<pid>/environ`, `kill`, `setsid`, `timeout`, `flock` | allowed |
| `leanman` on `PATH` | yes — `~/bin` is on the sandbox PATH |

So a codex worker runs `leanman check` unchanged: `auto` resolves to a direct
backend, and the exit codes match a host run exactly (verified 0/1/2 on both
sides with the `lean` backend). `incr` needs nothing beyond writes to `/tmp`;
`tests/run.sh` runs it under bubblewrap with a read-only project tree and no
network, but it has not been run under the codex sandbox itself yet.
`LEANMAN_HOME` defaults into `/tmp` precisely so this works.

### Prompt template

```
Work in <WORKDIR>. The Lean project is <PROJECT> and is READ-ONLY to you:
never edit a file inside it. Do not run `lake build`, `lake env lean`, or
`lean` directly — `leanman check` is your ONLY way to verify anything.

Write your proof file as <WORKDIR>/<name>.lean. Begin it with exactly these
lines, and put nothing above them:

    <HEADER LINES, e.g. import Mathlib>

Verify it with exactly:

    leanman check -m <agent-label> -C <PROJECT> <name>.lean; echo "exit=$?"

Judge the result by the EXIT CODE, never by the output:
    0 = green (no error, no sorry)   1 = a sorry remains
    2 = Lean error                   124 = runaway, killed
`lean` prints nothing on success, so empty output on its own proves nothing.

Iterate until exit 0. Report the final file contents and the last exit code.
If you cannot reach exit 0, say so plainly — do not claim success.
```

The fixed header lines are what lets every worker share one snapshot; see
*The incr backend* above.

### Behaviour to expect

- **It will reach for `lake env lean` on its own** if the instructions leave
  room. Observed: told to verify via kimina and finding the socket blocked, it
  fell back to `lake env lean` even though the prompt forbade `lake`. Forbid
  `lake` explicitly and give it `leanman check` as the only sanctioned command,
  or its work escapes `leanman ps` and the build lock.
- **The 30s shell limit is a yield, not a kill.** A command that runs longer
  keeps running in the model's process session and it polls for the rest
  (verified: a 45s command returned its output after one poll). A ~1.3s check
  never touches this, and a long job is not truncated — but the first return
  arrives with empty stdout, which is one more reason the exit-code contract
  matters.
- **The manager can kill a sandboxed worker's runaway check.** environ scanning
  is global per user, so a job started inside the sandbox shows up in the
  manager's `leanman ps` and dies to `leanman kill <id>` (verified end to end).
- **Threads are scoped per cwd.** Codex records its thread against the
  workspace root it ran in, so `--resume` from a different directory finds
  nothing. Fix the worker's cwd across a task if you intend to resume it.
  `--resume` genuinely restores the conversation — not a summary — but state
  lives in `/tmp/codex-companion/` and is lost on reboot.
- **A stale job blocks resume.** A rescue that was interrupted leaves its
  record at `status: running`, and the next `--resume` in that workspace throws
  `Task <id> is still running`. Clear it with `/codex:cancel <id>`.

## Why parallel checks are safe

A Lean *check* writes nothing — it succeeds with the project tree mounted
read-only. Only `lake build` writes. So `check` takes a **shared** lock and
`build`/`setup` take an **exclusive** one: N checks run at full speed together,
and no check can ever observe half-written oleans. Measured: 8 concurrent
checks finish in the wall time of one.

**A build that takes minutes at near-zero CPU is lock-blocked, not slow.**
`user 0m0.5s` / `sys 0m6.9s` against 9 minutes of wall clock means the process
is waiting on lake's lock while something else holds it. Run `leanman ps`
before killing anything: SIGTERM-ing the waiter only adds contenders, and the
same work under `leanman build`'s exclusive lock finishes in seconds.

For checks, memory is a mild ceiling. Each `lean` process shows ~3.3 GB RSS,
but that is the mmap'd Mathlib olean set counted once per process; the
marginal cost is **~330 MB per concurrent check**, linear. That is why the
`LEANMAN_MEMORY` watchdog measures private memory (RssAnon + VmSwap) and not
RSS. Builds are a different matter — see *Memory*.

## Memory: budget, build slots, -j

On 2026-11-29 three `leanman build`s in three worktrees of one repository ran
at once and stopped the WSL VM: 26 lean processes held 27.5 GB of RAM and
6.7 GB of swap on a 31 GB machine. Each worktree is its own project with its
own lock; Lake 4.30 has no `-j` and starts a lean for every ready module (one
build alone held ~21 GB, modules with `native_decide` peaking at 1.5–5.9 GB);
nothing watched a build's memory; and once swap filled, everything ran 10–20
times slower until the VM died two hours later. leanman now limits four
things:

| limit | what it bounds | default | when it is reached |
|---|---|---|---|
| `-j N` / `LEANMAN_BUILD_JOBS` | lean processes inside one build | 4 | the other ready modules wait inside Lake and start as others finish |
| `LEANMAN_BUILD_SLOTS` | builds and setups at once on the machine | 2 | the next build waits (`wait-slot` in `ps`), then starts by itself |
| `LEANMAN_BUILD_RESERVE` | free memory a build needs to start | 4096 MB | the build waits (`wait-mem`), then starts by itself |
| `LEANMAN_TOTAL_MEMORY` | all leanman jobs together, swap off | 70% of RAM | the kernel stops one lean of the jobs; that job exits 137 |

Waiting jobs are ordinary jobs: `leanman ps` shows why they wait, and
`leanman kill` stops them.

**What a 137 from a build means.** A process of the build was stopped for
memory; the message names the limit. Lake on its own would go on with every
module that does not need the stopped one — for hours, on a build whose
result is already decided — so leanman stops the rest of the build within
2 s and exits 137. The library is not wrong, and modules that finished are
kept, so the rerun only does the rest; modules that were still running lose
their progress. `--keep-going` lets Lake go on instead: the stop is announced
as it happens, `ps` shows STATE `oom`, and the build exits 137 when Lake is
done. Rerun with a lower
`-j`, or once `leanman ps` shows fewer jobs. Choose `-j` from the module
peaks: with modules of up to 6 GB, `-j 2` keeps one build near 12 GB.

**How the budget works.** Every direct check, build, setup and exec runs in its
own cgroup scope, `leanman-<id>.scope`, inside `leanman.slice`, created with
`systemd-run --user` (~7 ms per job, measured). The slice has `MemoryMax` =
`LEANMAN_TOTAL_MEMORY` and `MemorySwapMax=0`. So leanman jobs can never drive
the machine into swap, and when they reach the budget the kernel stops one
of THEIR processes; the desktop, the agents and the VM keep running. Verified
on WSL2: a 1 GB allocation in a 300 MB scope was stopped in 0.7 s. The page
cache of the oleans counts against the slice too, but it is reclaimed before
anything is stopped. `LEANMAN_BUILD_MEMORY` adds a cap per build, `--memory`
one per exec.

**Where there is no cgroup** — the codex sandbox denies `socket()`, so the user
systemd cannot be reached — jobs run without a scope, and the job runner
applies `LEANMAN_TOTAL_MEMORY` and `LEANMAN_BUILD_MEMORY` itself: every 2 s it
sums the private memory of all leanman jobs and stops the largest build /
setup / exec. A build says so when it starts ("no cgroup budget here").

**Memory pressure.** In both cases, when `/proc/pressure/memory` "full" (every
task stalled on memory) stays at or above `LEANMAN_PSI_KILL` % (default 40)
for 6 s, the largest leanman build / setup / exec is stopped, and only that
one: then 30 s pass before the next such stop. This also covers memory that
non-leanman processes take. On 2026-11-29 the pressure stood at 86–96% for
about two hours before the VM stopped.

**The settings are machine-wide.** `LEANMAN_TOTAL_MEMORY` sets the slice's
limit when a job starts, so every agent should run with the same value (or
leave it at the default). `LEANMAN_TOTAL_MEMORY=0` turns budget and cgroup
off.

## Mechanism

- **leanman-id reaping.** leanman injects `LEANMAN_ID` / `LEANMAN_KIND` /
  `LEANMAN_DIR` / `LEANMAN_TARGET` / `LEANMAN_MEMO` into the job's environment;
  every child inherits them. `ps`/`kill` scan `/proc/<pid>/environ` for the
  exact `LEANMAN_ID` and act only on those PIDs. The process environment IS the
  registry — no daemon, no PID files to go stale. Only same-OS-user processes
  are inspectable, so other users are never touched. This works from inside the
  codex sandbox too (`/proc` reads and `kill` are permitted there).
- **`LEAN_PATH` caching.** Going through `lake` costs ~1.2s, most of a check's
  wall time. leanman resolves `LEAN_PATH` and the `lean` binary in a **single**
  `lake env` call (two `printenv` calls cost twice as much — 868ms vs 433ms),
  caches both per project keyed on the mtimes of `lakefile.*`,
  `lean-toolchain` and `lake-manifest.json`, and bypasses `lake` entirely
  afterwards: 1.8s → 1.4s per check. `leanman build` re-derives the cache on
  success, so the entry after a build is fresh rather than merely invalidated.
- **Verdict from message kinds.** The direct backends run `lean --json` and
  rebuild the usual text from the messages, so the output reads like a bare
  `lean FILE`. Exit 1 is decided by a message of kind `hasSorry`; the match on
  the warning's wording remains only as a second check, and as the only one on
  toolchains before 4.8, which have no `--json`.
- **Watchdog.** The check runner polls lean's private memory (RssAnon +
  VmSwap — not VmRSS, which counts every mmap'd olean again per process and
  drops what went to swap) and its run time every 10–250 ms, and returns the
  moment lean exits, so the limits add no delay to a check. Lean's own `-M`
  is consulted only inside the kernel and does not stop an elaborator that is
  eating memory.
- **Job runner.** Builds, setups and execs run under `leanman __run-job`
  inside the job: it takes the build slot (an flock in `LEANMAN_HOME/slots`,
  held until the last process of the build is gone), waits for the reserve,
  starts Lake with `LEAN_NUM_THREADS=N` — Lake 4.30 has no `-j`, but runs at
  most that many lean at once (measured: 12 ready modules, 12 at once without
  it, 4 with N=4) — and afterwards reads the scope's `memory.events` to tell a
  stop for memory from an ordinary failure.
- **State in `/tmp`.** `LEANMAN_HOME` defaults to `/tmp/leanman-<uid>` because
  the codex sandbox can write `/tmp` but not `~/.cache`. Everything there is
  regenerable; losing it costs one `leanman setup`.

## After a library rebuild

A running kimina-lean-server holds the **old** oleans in its resident REPL.
Restart it before checking against it, or snippets fail with
`Unknown identifier` — or worse, pass against stale definitions. Until it is
restarted, check with `--backend lean`, which reads oleans from disk every
time and is therefore never stale.

`leanman build` prints this reminder **only when a kimina actually serves the
project it just built**, and names that server's URL. On a machine running
several projects an unconditional reminder is worse than none: the only kimina
in sight usually belongs to somebody else's project, and restarting it breaks
their agents.

The `incr` backend needs none of this: its snapshots are checked against the
oleans before every load and rebuilt when they differ.

## Env overrides

```
LEANMAN_HOME            state dir            (default /tmp/leanman-<uid>)
LEANMAN_TIMEOUT         check timeout, secs  (default 300)
LEANMAN_BUILD_TIMEOUT   build/setup time limit, secs (default 0 = none: how long a build takes depends on the project)
LEANMAN_BACKEND         auto | incr | kimina | lean (default auto)
LEANMAN_PROJECT         project root, overrides the recorded default
LEANMAN_KIMINA_URL      force this endpoint, skipping the project match
LEANMAN_KIMINA_ENV      kimina .env to read  (default ~/proofs/pss-proof/kimina-lean-server/.env)
LEANMAN_MEMO            default memo for -m
LEANMAN_MEMORY          max private memory (RssAnon + VmSwap) of a direct check, MB (default 8192; 0 = off)
LEANMAN_TOTAL_MEMORY    MB for all leanman jobs together, swap off (default 70% of RAM; 0 = off)
LEANMAN_BUILD_JOBS      lean processes per build, as -j (default 4; 0 = Lake's own)
LEANMAN_BUILD_SLOTS     builds / setups at once on the machine (default 2; 0 = no limit)
LEANMAN_BUILD_RESERVE   MB available before a build starts (default 4096; 0 = do not wait)
LEANMAN_BUILD_MEMORY    MB cap of one build (default 0 = only the total)
LEANMAN_PSI_KILL        memory pressure %, held 6 s, that stops the largest build / exec (default 40; 0 = off)
LEANMAN_SLICE           cgroup slice of the budget (default leanman.slice; the tests use their own)
LEANMAN_SNAP_MAX        snapshots kept per project (default 4)
LEANMAN_SNAP_TIMEOUT    secs allowed for creating one snapshot (default 120)
LEANMAN_SHARED          the read-only package store (default ~/lean-shared)
LEANMAN_AUTO_SHARE      1 (default): build/setup share after a success, check notes
                        an own Mathlib copy; 0: neither
```

## What upstream Lean offers

Compared against Lean 4.36.0-rc2 (November 2026). leanman uses what exists
upstream and supplies what does not:

| upstream | state | in leanman |
|---|---|---|
| `lean --json`, message kind `hasSorry` | since 4.8 / 4.15 | used for the verdict |
| `lean -E hasSorry` | exit 1 for a sorry and for an error alike; exit 0 before 4.31 | cannot give a three-way verdict |
| `lean -M` | enforced only at kernel check points | own watchdog on the resident set size |
| wall-clock timeout | none (`-T` counts allocations) | `LEANMAN_TIMEOUT` |
| `lean --incr-header-save` / `--incr-load` | 4.32, experimental, no validity check | the `incr` backend, with the validity check added |
| a lock between `lake build`s | `lake.lock`, disabled since 2023 | shared / exclusive lock |
| job handles, ps, kill | none | leanman-id |
| `lake check`, `lake comparator` | 4.35: kernel replay and axiom audit of a whole project | a complement: use it for final acceptance |
| Lean Beam (`lean-beam`, bundled from 4.36) | a resident language server for agents: goals, trying tactics in place | a complement for editing files inside the project. Not a verdict: the file must lie inside the workspace, the CLI needs loopback TCP, and `save_ready` is true with a sorry left |

## Requirements

Linux `/proc`, bash, coreutils, `setsid`, `timeout`, `flock`, `md5sum`,
`python3`, and `lake`/`lean` on PATH. For the memory budget: cgroup v2 and a
user systemd (`systemd-run --user`) with the memory controller delegated;
without them the job watchdog stands in. Nothing project-specific is
hardcoded; the project is found by walking up to a `lakefile.lean` /
`lakefile.toml`.

`tests/run.sh` builds a throwaway project for every installed toolchain and
runs the regression tests against it (about half a minute per toolchain,
plus about a minute for the memory tests, which use a slice of their own).
