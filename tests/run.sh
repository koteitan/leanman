#!/usr/bin/env bash
# leanman regression tests.
#
# Builds a throwaway core-only Lean project per toolchain and exercises the
# CLI against it. Nothing outside a temp directory is touched: LEANMAN_HOME is
# private to the run, so the recorded default project, the locks and the
# snapshots of real projects are never seen.
#
#   tests/run.sh                       # every installed leanprover/lean4 toolchain
#   tests/run.sh leanprover/lean4:v4.33.1
#   KEEP=1 tests/run.sh                # keep the temp directory for inspection
#
# Needs elan, lake, python3; uses bwrap when present. About half a minute per
# toolchain.

set -u

HERE=$(cd "$(dirname "$0")" && pwd)
LM="${LEANMAN_UNDER_TEST:-$HERE/../scripts/leanman}"
[ -x "$LM" ] || { echo "not executable: $LM" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/leanman-test.XXXXXX")
cleanup() { [ -n "${KEEP:-}" ] && echo "kept: $TMP" || rm -rf "$TMP"; }
trap cleanup EXIT

export LEANMAN_KIMINA_ENV=/nonexistent/kimina.env
unset LEANMAN_PROJECT LEANMAN_BACKEND LEANMAN_KIMINA_URL LEANMAN_MEMO \
      LEANMAN_TIMEOUT LEANMAN_MEMORY LEANMAN_SNAP_MAX LEANMAN_SNAP_TIMEOUT \
      LEANMAN_TOTAL_MEMORY LEANMAN_BUILD_JOBS LEANMAN_BUILD_SLOTS LEANMAN_BUILD_RESERVE \
      LEANMAN_BUILD_MEMORY LEANMAN_PSI_KILL LEANMAN_PSI_FILE LEAN_NUM_THREADS
# A slice of this run's own: no dash, so it is not nested in the real
# leanman.slice, and nothing here changes the budget other jobs live in.
export LEANMAN_SLICE="lmtest$$.slice"

pass=0; fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; [ -n "${2:-}" ] && printf '        %s\n' "$2"; return 0; }

# run CMD... ; sets OUT (stdout), ERR (stderr), RC
run() { OUT=$("$@" 2>"$TMP/stderr"); RC=$?; ERR=$(cat "$TMP/stderr"); }
tail_err() { printf '%s' "$ERR" | tail -4 | tr '\n' ' ' | cut -c1-300; }

# expect_rc NAME WANT CMD...
expect_rc() {
  local name="$1" want="$2"; shift 2
  run "$@"
  if [ "$RC" = "$want" ]; then ok "$name"; else bad "$name" "exit $RC, wanted $want :: $(tail_err)"; fi
}
# jget EXPR  (reads JSON from $OUT, evaluates EXPR with d = the object)
jget() { printf '%s' "$OUT" | python3 -c 'import json,sys
d = json.loads(sys.stdin.read())
print(eval(sys.argv[1], {"d": d}))' "$1" 2>/dev/null; }
# expect_json NAME EXPR WANT   (against the JSON already in $OUT)
expect_json() {
  local got; got=$(jget "$2")
  if [ "$got" = "$3" ]; then ok "$1"; else bad "$1" "$2 = '$got', wanted '$3'"; fi
}
# Milliseconds of a clock that NTP does not step: /proc/uptime (10 ms steps).
# `date` is the wall clock — it jumped back 2.5 s once right after a reboot.
now_ms() { local u _; read -r u _ < /proc/uptime; u=${u/./}; echo $((10#$u * 10)); }
has_cap() { case " $CAPS " in *" $1 "*) return 0 ;; esac; return 1; }

write_fixture() {  # $1 = project dir, $2 = toolchain
  mkdir -p "$1/Fx"
  printf '%s\n' "$2" > "$1/lean-toolchain"
  cat > "$1/lakefile.toml" <<'EOF'
name = "fx"
defaultTargets = ["Fx"]

[[lean_lib]]
name = "Fx"
EOF
  printf 'import Fx.Basic\n' > "$1/Fx.lean"
  printf 'def Fx.foo : Nat := 1\n\ntheorem Fx.foo_eq : Fx.foo = 1 := rfl\n' > "$1/Fx/Basic.lean"
}

write_workers() {  # $1 = worker dir (outside the project, like a real worker)
  mkdir -p "$1"
  printf 'theorem t_ok : 1 + 1 = 2 := rfl\n' > "$1/ok.lean"
  printf 'theorem t_sorry : 1 + 1 = 2 := by sorry\n' > "$1/sorry.lean"
  printf 'theorem t_err : 1 + 1 = 3 := rfl\n' > "$1/err.lean"
  printf 'theorem t_a : 1 + 1 = 2 := rfl\n\ntheorem t_b : 2 + 2 = 4 := by sorry\n\n#check t_a\n\ndef x : Nat := "no"\n' > "$1/mixed.lean"
  printf 'import Fx\n\ntheorem t_one : Fx.foo = 1 := rfl\n' > "$1/fx_one.lean"
  printf 'import Fx\n\ntheorem t_two : Fx.foo = 2 := rfl\n' > "$1/fx_two.lean"
  printf -- '-- a leading comment\nimport Fx.Basic\n\ntheorem t_c : Fx.foo = Fx.foo := rfl\n' > "$1/fx_comment.lean"
  printf 'import Fx.Basic\nimport Init.Data.List.Basic\n\ntheorem t_d : [1].length = 1 := rfl\n' > "$1/fx_two_imports.lean"
  printf 'import Fx.NoSuchModule\n\ntheorem t_e : True := trivial\n' > "$1/bad_import.lean"
  printf 'import Mathlib.Tactic\n\ntheorem t_m : True := trivial\n' > "$1/mathlib_part.lean"
  printf 'partial def spin (n : Nat) : Nat := spin (n + 1)\n\n#eval spin 0\n' > "$1/spin.lean"
  printf 'partial def grow (acc : Array Nat) (n : Nat) : Nat :=\n  if n = 0 then acc.size else grow (acc.push n) (n - 1)\n\n#eval grow #[] 4000000000\n' > "$1/grow.lean"
}

test_toolchain() {
  local tc="$1" tag; tag=$(printf '%s' "$tc" | tr -c 'A-Za-z0-9._' '-')
  local P="$TMP/$tag/proj" W="$TMP/$tag/work"
  export LEANMAN_HOME="$TMP/$tag/home"
  mkdir -p "$LEANMAN_HOME"
  write_fixture "$P" "$tc"; write_workers "$W"
  echo "== $tc"

  # ---- setup / doctor -------------------------------------------------------
  expect_rc "setup builds the fixture" 0 "$LM" setup -C "$P"
  run "$LM" doctor -C "$P"
  [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q "project  *$P" && ok "doctor reports the project" \
    || bad "doctor reports the project" "$OUT"
  local LB; LB=$(cat "$LEANMAN_HOME"/proj/*/leanbin 2>/dev/null | head -1)
  local LP; LP=$(cat "$LEANMAN_HOME"/proj/*/leanpath 2>/dev/null | head -1)
  CAPS=""
  "$LB" --help 2>&1 | grep -q -- '--json' && CAPS="$CAPS json"
  "$LB" --help 2>&1 | grep -q -- '--incr-load' && CAPS="$CAPS incr"
  echo "   lean capabilities:${CAPS:- (none)}"

  # ---- verdicts by exit code ------------------------------------------------
  local b
  for b in lean auto; do
    expect_rc "[$b] green  -> 0" 0 "$LM" check --backend "$b" "$W/ok.lean"
    expect_rc "[$b] sorry  -> 1" 1 "$LM" check --backend "$b" "$W/sorry.lean"
    expect_rc "[$b] error  -> 2" 2 "$LM" check --backend "$b" "$W/err.lean"
    expect_rc "[$b] error wins over sorry -> 2" 2 "$LM" check --backend "$b" "$W/mixed.lean"
    expect_rc "[$b] project import, true statement -> 0" 0 "$LM" check --backend "$b" "$W/fx_one.lean"
    expect_rc "[$b] project import, false statement -> 2" 2 "$LM" check --backend "$b" "$W/fx_two.lean"
    expect_rc "[$b] unknown import -> 2" 2 "$LM" check --backend "$b" "$W/bad_import.lean"
  done
  expect_rc "missing file -> 3" 3 "$LM" check "$W/nope.lean"
  expect_rc "unknown backend -> 3" 3 "$LM" check --backend bogus "$W/ok.lean"

  # ---- output is what lean itself prints -------------------------------------
  local f want
  for f in ok sorry err mixed fx_two; do
    want=$(LEAN_PATH="$LP" "$LB" "$W/$f.lean" 2>&1)
    run "$LM" check --backend lean "$W/$f.lean"
    if [ "$OUT" = "$want" ]; then ok "text output equals plain lean ($f)"
    else bad "text output equals plain lean ($f)" "got: $(printf '%s' "$OUT" | head -3 | tr '\n' '|') want: $(printf '%s' "$want" | head -3 | tr '\n' '|')"; fi
  done

  # ---- --json -----------------------------------------------------------------
  run "$LM" check --backend lean --json "$W/sorry.lean"
  expect_json "json: verdict of a sorry file" 'd["verdict"]' sorry
  expect_json "json: exit of a sorry file" 'd["exit"]' 1
  expect_json "json: raw carries the lean text" '"declaration uses" in d["raw"]' True
  if has_cap json; then
    expect_json "json: structured message has kind hasSorry" \
      'any(m.get("kind") == "hasSorry" for m in d["messages"])' True
    run "$LM" check --backend lean --json "$W/mixed.lean"
    expect_json "json: messages keep severity and position" \
      'sorted({(m["severity"], m["pos"]["line"]) for m in d["messages"]})' \
      "[('error', 7), ('information', 5), ('warning', 3)]"
  fi

  # ---- timeout, memory limit, kill -------------------------------------------
  local t0 t1 id bg rc
  t0=$(now_ms)
  expect_rc "runaway proof -> 124" 124 env LEANMAN_TIMEOUT=3 "$LM" check --backend lean "$W/spin.lean"
  t1=$(now_ms)
  [ $((t1 - t0)) -lt 12000 ] && ok "timeout returns promptly ($((t1 - t0)) ms)" \
    || bad "timeout returns promptly" "$((t1 - t0)) ms"
  run env LEANMAN_TIMEOUT=30 LEANMAN_MEMORY=700 "$LM" check --backend lean "$W/grow.lean"
  if [ "$RC" = 137 ] && printf '%s' "$OUT" | grep -q 'LEANMAN_MEMORY'; then ok "memory limit kills the check -> 137"
  else bad "memory limit kills the check -> 137" "exit $RC :: $(printf '%s' "$OUT" | tail -2 | tr '\n' ' ') $(tail_err)"; fi
  expect_rc "memory limit 0 disables the watchdog" 0 env LEANMAN_MEMORY=0 "$LM" check --backend lean "$W/ok.lean"

  LEANMAN_TIMEOUT=120 "$LM" check --backend lean -m "killme-$$" "$W/spin.lean" >/dev/null 2>&1 &
  bg=$!; id=""
  for _ in $(seq 1 100); do
    id=$("$LM" ps 2>/dev/null | awk -v m="killme-$$" '$8 == m {print $1}')
    [ -n "$id" ] && break; sleep 0.1
  done
  if [ -n "$id" ]; then
    ok "ps lists the running job"
    "$LM" kill "$id" >/dev/null 2>&1
    wait "$bg"; rc=$?
    case "$rc" in 143|137) ok "kill by leanman-id -> $rc" ;; *) bad "kill by leanman-id" "exit $rc" ;; esac
    "$LM" ps 2>/dev/null | grep -q "killme-$$" && bad "nothing left after kill" || ok "nothing left after kill"
  else
    bad "ps lists the running job"; kill "$bg" 2>/dev/null; wait "$bg" 2>/dev/null
  fi

  # ---- no fixed per-check delay ----------------------------------------------
  local best=999999 d
  for _ in 1 2 3; do
    t0=$(now_ms); "$LM" check --backend lean "$W/ok.lean" >/dev/null 2>&1; t1=$(now_ms)
    d=$((t1 - t0)); [ "$d" -lt "$best" ] && best=$d
  done
  [ "$best" -lt 1000 ] && ok "a trivial check takes under 1 s (best of 3: $best ms)" \
    || bad "a trivial check takes under 1 s" "best of 3: $best ms"

  # ---- incr backend ------------------------------------------------------------
  if has_cap incr; then
    test_incr "$P" "$W"
  else
    expect_rc "incr backend refused on a toolchain without --incr-load -> 3" 3 \
      "$LM" check --backend incr "$W/ok.lean"
    run "$LM" check --json "$W/ok.lean"
    expect_json "auto falls back to lean" 'd["backend"]' lean
  fi

  # ---- kimina client, against the stub ------------------------------------------
  if [ -n "$STUB_URL" ]; then
    expect_rc "[kimina] green -> 0" 0 env LEANMAN_KIMINA_URL="$STUB_URL" "$LM" check --backend kimina "$W/ok.lean"
    expect_rc "[kimina] sorry -> 1" 1 env LEANMAN_KIMINA_URL="$STUB_URL" "$LM" check --backend kimina "$W/sorry.lean"
    expect_rc "[kimina] error -> 2" 2 env LEANMAN_KIMINA_URL="$STUB_URL" "$LM" check --backend kimina "$W/err.lean"
    run env LEANMAN_KIMINA_URL="$STUB_URL" "$LM" check --json "$W/ok.lean"
    if has_cap incr; then
      expect_json "auto prefers incr to a reachable kimina" 'd["backend"]' incr
    else
      expect_json "auto picks a reachable kimina" 'd["backend"]' kimina
    fi
    # kimina does not check a file as written (comment above the imports;
    # Mathlib.* rewritten to all of Mathlib). The stub would call these green.
    expect_rc "[kimina] refuses a file with a comment above its imports -> 3" 3 \
      env LEANMAN_KIMINA_URL="$STUB_URL" "$LM" check --backend kimina "$W/fx_comment.lean"
    run env LEANMAN_KIMINA_URL="$STUB_URL" "$LM" check --json "$W/fx_comment.lean"
    expect_json "auto keeps that file away from kimina" '(d["exit"], d["backend"] != "kimina")' "(0, True)"
    expect_rc "[kimina] refuses Mathlib.* imports without a full Mathlib build -> 3" 3 \
      env LEANMAN_KIMINA_URL="$STUB_URL" "$LM" check --backend kimina "$W/mathlib_part.lean"
    run env LEANMAN_KIMINA_URL="$STUB_URL" "$LM" check --json "$W/mathlib_part.lean"
    expect_json "auto keeps that file away from kimina too" '(d["exit"], d["backend"] != "kimina")' "(2, True)"
    expect_rc "[kimina] unreachable and required -> 3" 3 \
      env LEANMAN_KIMINA_URL=http://127.0.0.1:9/api/check "$LM" check --backend kimina "$W/ok.lean"
    run env LEANMAN_KIMINA_URL=http://127.0.0.1:9/api/check "$LM" check --json "$W/ok.lean"
    expect_json "auto with an unreachable kimina still decides" \
      '(d["exit"], d["backend"] in ("incr", "lean"))' "(0, True)"
  fi

  # ---- as a sandboxed worker: read-only project tree, no network ---------------
  if [ -n "$HAVE_BWRAP" ]; then
    sb() {
      bwrap --ro-bind / / --dev /dev --proc /proc --unshare-net \
        --bind "$LEANMAN_HOME" "$LEANMAN_HOME" --bind "$W" "$W" "$@"
    }
    rm -rf "$LEANMAN_HOME"/proj/*/snap
    expect_rc "[read-only tree, no network] green -> 0" 0 sb "$LM" check "$W/fx_one.lean"
    expect_rc "[read-only tree, no network] sorry -> 1" 1 sb "$LM" check "$W/sorry.lean"
    expect_rc "[read-only tree, no network] error -> 2" 2 sb "$LM" check "$W/fx_two.lean"
    if has_cap incr; then
      run sb "$LM" check --json "$W/fx_one.lean"
      expect_json "[read-only tree, no network] snapshot made inside is reused" \
        '(d["exit"], d["backend"], d["snapshot"])' "(0, 'incr', 'hit')"
      run "$LM" check --json "$W/fx_one.lean"
      expect_json "... and by a check outside the sandbox" '(d["exit"], d["snapshot"])' "(0, 'hit')"
    fi
  fi

  # ---- build -------------------------------------------------------------------
  expect_rc "build under the exclusive lock" 0 "$LM" build -C "$P"
}

snap_count() { find "$LEANMAN_HOME"/proj/*/snap -mindepth 2 -maxdepth 2 -name manifest.json 2>/dev/null | wc -l | tr -d ' '; }

test_incr() {
  local P="$1" W="$2" i
  run "$LM" check --json "$W/ok.lean"
  expect_json "auto picks incr when the toolchain has it" 'd["backend"]' incr

  run "$LM" check --backend lean --json "$W/ok.lean"
  expect_json "backend lean never uses a snapshot" 'd.get("snapshot")' off

  rm -rf "$LEANMAN_HOME"/proj/*/snap
  run "$LM" check --backend incr --json "$W/fx_one.lean"
  expect_json "incr: first check creates the snapshot" 'd["snapshot"]' created
  expect_json "incr: first check is green" 'd["exit"]' 0
  run "$LM" check --backend incr --json "$W/fx_one.lean"
  expect_json "incr: second check hits the snapshot" 'd["snapshot"]' hit
  expect_json "incr: second check is green" 'd["exit"]' 0
  run "$LM" check --backend incr --json "$W/fx_two.lean"
  expect_json "incr: same header, other file hits" 'd["snapshot"]' hit
  expect_json "incr: false statement is an error" 'd["exit"]' 2

  expect_rc "incr: sorry -> 1" 1 "$LM" check --backend incr "$W/sorry.lean"
  expect_rc "incr: error -> 2" 2 "$LM" check --backend incr "$W/err.lean"
  expect_rc "incr: green -> 0" 0 "$LM" check --backend incr "$W/ok.lean"
  run "$LM" check --backend incr --json "$W/sorry.lean"
  expect_json "incr: sorry file hits and reports hasSorry" \
    '(d["snapshot"], any(m.get("kind") == "hasSorry" for m in d["messages"]))' "('hit', True)"

  run "$LM" check --backend incr --json "$W/fx_comment.lean"
  expect_json "incr: a different header gets its own snapshot" 'd["snapshot"]' created
  expect_json "incr: ... and is green" 'd["exit"]' 0
  expect_rc "incr: unknown import -> 2" 2 "$LM" check --backend incr "$W/bad_import.lean"
  expect_rc "incr: unknown import -> 2 again (no snapshot to reuse)" 2 "$LM" check --backend incr "$W/bad_import.lean"

  local want f LB LP
  LB=$(cat "$LEANMAN_HOME"/proj/*/leanbin | head -1); LP=$(cat "$LEANMAN_HOME"/proj/*/leanpath | head -1)
  for f in mixed fx_two sorry; do
    want=$(LEAN_PATH="$LP" "$LB" "$W/$f.lean" 2>&1)
    run "$LM" check --backend incr "$W/$f.lean"
    [ "$OUT" = "$want" ] && ok "incr: text output equals plain lean ($f)" \
      || bad "incr: text output equals plain lean ($f)" "got: $(printf '%s' "$OUT" | head -3 | tr '\n' '|')"
  done

  expect_rc "incr: runaway proof -> 124" 124 env LEANMAN_TIMEOUT=3 "$LM" check --backend incr "$W/spin.lean"
  run env LEANMAN_TIMEOUT=30 LEANMAN_MEMORY=700 "$LM" check --backend incr "$W/grow.lean"
  [ "$RC" = 137 ] && printf '%s' "$OUT" | grep -q 'LEANMAN_MEMORY' && ok "incr: memory limit kills the check -> 137" \
    || bad "incr: memory limit kills the check -> 137" "exit $RC"

  # a truncated snapshot file must be noticed, not loaded
  local s; s=$(find "$LEANMAN_HOME"/proj/*/snap -name s.snap | head -1)
  : > "$s"
  run "$LM" check --backend incr --json "$W/fx_one.lean"
  expect_json "incr: damaged snapshot is rebuilt, verdict unaffected" \
    '(d["exit"], d["snapshot"] in ("created", "hit"))' "(0, True)"

  # garbage that keeps size, mtime and inode gets past the manifest. The run
  # that loads it dies without blaming the file; that must not become a verdict
  for s in $(find "$LEANMAN_HOME"/proj/*/snap -name s.snap); do
    python3 - "$s" <<'EOF'
import os, sys
p = sys.argv[1]
st = os.stat(p)
with open(p, "r+b") as f:
    f.write(b"\xff" * min(st.st_size, 1 << 20))
os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
EOF
  done
  run env LEANMAN_TIMEOUT=60 "$LM" check --backend incr --json "$W/fx_one.lean"
  expect_json "incr: a snapshot that fails to load is dropped and the check redone" \
    '(d["exit"], d["snapshot"])' "(0, 'retry')"
  run env LEANMAN_TIMEOUT=60 "$LM" check --backend incr --json "$W/fx_two.lean"
  expect_json "incr: ... same for a file with an error" '(d["exit"], d["snapshot"] in ("retry", "created"))' "(2, True)"

  # concurrent first use: nobody waits, nobody fails
  rm -rf "$LEANMAN_HOME"/proj/*/snap
  local pids="" allok=1
  for i in 1 2 3 4 5 6; do
    "$LM" check --backend incr --json "$W/fx_two_imports.lean" > "$TMP/par.$i" 2>/dev/null &
    pids="$pids $!"
  done
  for i in $pids; do wait "$i" || allok=0; done
  [ "$allok" = 1 ] && ok "incr: 6 concurrent first checks are all green" || bad "incr: 6 concurrent first checks are all green"
  local created; created=$(cat "$TMP"/par.* | grep -c '"snapshot": "created"')
  [ "$created" = 1 ] && ok "incr: exactly one of them created the snapshot" \
    || bad "incr: exactly one of them created the snapshot" "created=$created: $(cat "$TMP"/par.* | grep -o '"snapshot": "[a-z]*"' | tr '\n' ' ')"
  run "$LM" check --backend incr --json "$W/fx_two_imports.lean"
  expect_json "incr: afterwards it hits" 'd["snapshot"]' hit

  # LRU bound on the number of snapshots kept per project
  rm -rf "$LEANMAN_HOME"/proj/*/snap
  for f in ok fx_one fx_comment fx_two_imports; do
    LEANMAN_SNAP_MAX=2 "$LM" check --backend incr "$W/$f.lean" >/dev/null 2>&1
  done
  [ "$(snap_count)" -le 2 ] && ok "incr: LEANMAN_SNAP_MAX bounds the cache ($(snap_count) kept)" \
    || bad "incr: LEANMAN_SNAP_MAX bounds the cache" "$(snap_count) kept"

  # a build that changes nothing leaves the snapshot usable
  "$LM" check --backend incr "$W/fx_one.lean" >/dev/null 2>&1
  expect_rc "incr: leanman build with nothing to do" 0 "$LM" build -C "$P"
  run "$LM" check --backend incr --json "$W/fx_one.lean"
  expect_json "incr: snapshot survives a no-op build" 'd["snapshot"]' hit

  # a library rebuild through leanman: the old snapshot is refused and replaced
  printf 'def Fx.pad1 : Nat := 10\n\ndef Fx.pad2 : String := "padding that moves every later object"\n\ndef Fx.foo : Nat := 2\n\ntheorem Fx.foo_eq : Fx.foo = 2 := rfl\n' > "$P/Fx/Basic.lean"
  expect_rc "incr: leanman build after a library change" 0 "$LM" build -C "$P"
  run "$LM" check --backend incr --json "$W/fx_one.lean"
  expect_json "incr: old statement now fails, from a fresh snapshot" \
    '(d["exit"], d["snapshot"])' "(2, 'created')"
  expect_rc "incr: new statement now holds -> 0" 0 "$LM" check --backend incr "$W/fx_two.lean"

  # a rebuild that bypasses leanman leaves a stale snapshot behind; loading it
  # crashes lean, so leanman has to notice from the files alone
  run "$LM" check --backend incr --json "$W/fx_two.lean"
  expect_json "incr: snapshot in place before the outside rebuild" 'd["snapshot"]' hit
  printf 'def Fx.pad0 : List Nat := [1, 2, 3, 4, 5, 6, 7, 8]\n\ndef Fx.foo : Nat := 1\n\ntheorem Fx.foo_eq : Fx.foo = 1 := rfl\n' > "$P/Fx/Basic.lean"
  ( cd "$P" && lake build >/dev/null 2>&1 ) || bad "outside rebuild of the fixture"
  run "$LM" check --backend incr --json "$W/fx_one.lean"
  expect_json "incr: stale snapshot detected after an outside rebuild" \
    '(d["exit"], d["snapshot"])' "(0, 'created')"
  expect_rc "incr: and the other statement fails again -> 2" 2 "$LM" check --backend incr "$W/fx_two.lean"

  run "$LM" doctor -C "$P"
  printf '%s' "$OUT" | grep -qi 'snapshot' && ok "doctor reports snapshot support" || bad "doctor reports snapshot support" "$OUT"
}

# A stand-in for kimina-lean-server, just enough to drive leanman's client: it
# answers POST /api/check from the text of the snippet. Bound to 127.0.0.1 on a
# port the OS picks; skipped where sockets are not allowed.
STUB_URL=""; STUB_PID=""
python3 - "$TMP/stub.port" >/dev/null 2>&1 <<'EOF' &
import http.server, json, sys

class Stub(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        size = int(self.headers.get("Content-Length", 0))
        code = json.loads(self.rfile.read(size))["snippets"][0]["code"]
        pos = {"pos": {"line": 1, "column": 8}, "endPos": {"line": 1, "column": 15}}
        msgs, sorries = [], []
        if "sorry" in code:
            msgs.append(dict(pos, severity="warning", data="declaration uses 'sorry'"))
            sorries.append(pos)
        if "= 3" in code:
            msgs.append(dict(pos, severity="error", data="type mismatch"))
        body = json.dumps({"results": [{"id": "leanman", "time": 0.01, "response": {
            "messages": msgs, "sorries": sorries, "env": 0}}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

server = http.server.HTTPServer(("127.0.0.1", 0), Stub)
with open(sys.argv[1], "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
EOF
STUB_PID=$!
for _ in $(seq 1 30); do [ -s "$TMP/stub.port" ] && break; sleep 0.1; done
if [ -s "$TMP/stub.port" ]; then
  STUB_URL="http://127.0.0.1:$(cat "$TMP/stub.port")/api/check"
else
  echo "note: kimina stub could not listen; kimina client tests skipped"
fi
cleanup() {
  [ -n "$STUB_PID" ] && kill "$STUB_PID" 2>/dev/null
  systemctl --user stop "$LEANMAN_SLICE" >/dev/null 2>&1
  systemctl --user revert "$LEANMAN_SLICE" >/dev/null 2>&1
  # the share tests leave a read-only store behind
  [ -n "${KEEP:-}" ] && echo "kept: $TMP" || { chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"; }
}

# ---- memory: budget, build slots, reserve, -j, watchdog, exec ---------------
# The 2026-11-29 incident: three builds in three worktrees, Lake starting a lean
# per ready module, nothing watching a build's memory, and the WSL VM stopped.
# Every test here runs in the private slice $LEANMAN_SLICE, so the budget of
# the real leanman.slice is never touched.
write_sleepers() {  # $1 = project dir, $2 = toolchain, $3 = modules, $4 = ms each
  mkdir -p "$1/Sl"
  printf '%s\n' "$2" > "$1/lean-toolchain"
  printf 'name = "sl"\ndefaultTargets = ["Sl"]\n\n[[lean_lib]]\nname = "Sl"\n' > "$1/lakefile.toml"
  : > "$1/Sl.lean"
  local i
  for i in $(seq 1 "$3"); do
    printf '#eval IO.sleep %s\ndef Sl.m%s : Nat := %s\n' "$4" "$i" "$i" > "$1/Sl/M$i.lean"
    echo "import Sl.M$i" >> "$1/Sl.lean"
  done
}

# 40 MB more every 200 ms, up to 2.4 GB if nothing stops it
HOG_LEAN='def hog : Nat → Array (Array Nat) → IO Nat
  | 0, acc => pure acc.size
  | n+1, acc => do
    IO.sleep 200
    hog n (acc.push (Array.replicate 5000000 n))

#eval hog 60 #[]'

# a hog next to a module that sleeps 20 s: does the build wait for the sleeper?
write_mix() {  # $1 = project dir, $2 = toolchain, $3 = ms the Slow module sleeps (20000)
  mkdir -p "$1/Mix"
  printf '%s\n' "$2" > "$1/lean-toolchain"
  printf 'name = "mix"\ndefaultTargets = ["Mix"]\n\n[[lean_lib]]\nname = "Mix"\n' > "$1/lakefile.toml"
  printf 'import Mix.Big\nimport Mix.Slow\n' > "$1/Mix.lean"
  printf '%s\n' "$HOG_LEAN" > "$1/Mix/Big.lean"
  printf '#eval IO.sleep %s\ndef Mix.slow : Nat := 1\n' "${3:-20000}" > "$1/Mix/Slow.lean"
}

write_hog() {  # $1 = project dir, $2 = toolchain
  mkdir -p "$1/Hog"
  printf '%s\n' "$2" > "$1/lean-toolchain"
  printf 'name = "hog"\ndefaultTargets = ["Hog"]\n\n[[lean_lib]]\nname = "Hog"\n' > "$1/lakefile.toml"
  printf 'import Hog.Big\n' > "$1/Hog.lean"
  printf '%s\n' "$HOG_LEAN" > "$1/Hog/Big.lean"
}

# Run a build in the background and report the most lean processes seen at once.
max_parallel() {  # $1 = project, then leanman build args; sets RC and MAXP
  local proj="$1" n bp; shift
  ( cd "$proj" && lake clean >/dev/null 2>&1 )
  MAXP=0
  "$LM" build -C "$proj" "$@" >/dev/null 2>&1 &
  bp=$!
  while kill -0 "$bp" 2>/dev/null; do
    n=$(pgrep -f "$proj/Sl/M[0-9]+\.lean" | wc -l)
    [ "$n" -gt "$MAXP" ] && MAXP=$n
    sleep 0.1
  done
  wait "$bp"; RC=$?
}

ps_field() {  # $1 = memo, $2 = column -> that column of the job with that memo
  "$LM" ps 2>/dev/null | awk -v m="$1" -v c="$2" '$8 == m {print $c}'
}

wait_for_memo() {  # $1 = memo; echo its leanman-id once it shows in ps
  local id="" _
  for _ in $(seq 1 100); do
    id=$(ps_field "$1" 1)
    [ -n "$id" ] && break
    sleep 0.1
  done
  printf '%s\n' "$id"
}

test_memory() {
  local tc="$1" M="$TMP/memory"
  export LEANMAN_HOME="$M/home"
  mkdir -p "$LEANMAN_HOME" "$M/w" "$M/fakebin"
  echo "== memory ($tc, slice $LEANMAN_SLICE)"
  write_sleepers "$M/sl" "$tc" 8 1500
  write_sleepers "$M/sl2" "$tc" 4 1500
  write_hog "$M/hog" "$tc"
  write_mix "$M/mix" "$tc"
  write_mix "$M/mixlong" "$tc" 60000
  printf '%s\n' "$HOG_LEAN" > "$M/w/hog.lean"
  printf 'theorem t_ok : 1 + 1 = 2 := rfl\n' > "$M/w/ok.lean"
  # stands in for the codex sandbox, where no user bus can be reached
  printf '#!/bin/sh\necho "Failed to connect to bus: Operation not permitted" >&2\nexit 1\n' > "$M/fakebin/systemd-run"
  chmod +x "$M/fakebin/systemd-run"
  local CG=""
  systemd-run --user --scope --quiet --collect --slice="$LEANMAN_SLICE" true 2>/dev/null && CG=1
  [ -n "$CG" ] || echo "   note: no user systemd here; cgroup tests skipped"

  # -j: Lake 4.30 has no -j; leanman gives it LEAN_NUM_THREADS
  max_parallel "$M/sl" -j 2
  [ "$RC" = 0 ] && [ "$MAXP" -le 2 ] && [ "$MAXP" -ge 1 ] && ok "-j 2: at most 2 lean at once ($MAXP seen), build green" \
    || bad "-j 2: at most 2 lean at once" "exit $RC, $MAXP seen"
  LEANMAN_BUILD_JOBS=3 max_parallel "$M/sl"
  [ "$RC" = 0 ] && [ "$MAXP" -le 3 ] && ok "LEANMAN_BUILD_JOBS=3: at most 3 lean at once ($MAXP seen)" \
    || bad "LEANMAN_BUILD_JOBS=3: at most 3 lean at once" "exit $RC, $MAXP seen"
  max_parallel "$M/sl" -j 0
  [ "$RC" = 0 ] && [ "$MAXP" -ge 5 ] && ok "-j 0: Lake's own parallelism ($MAXP seen)" \
    || bad "-j 0: Lake's own parallelism" "exit $RC, $MAXP seen"
  expect_rc "-j with a non-number -> 3" 3 "$LM" build -C "$M/sl" -j many

  # build slots, machine-wide: a second build waits, then runs by itself
  ( cd "$M/sl" && lake clean >/dev/null 2>&1 ); ( cd "$M/sl2" && lake clean >/dev/null 2>&1 )
  local a b ra rb st t0 ta tb
  t0=$(now_ms)
  LEANMAN_BUILD_SLOTS=1 "$LM" build -C "$M/sl" -j 8 -m slotA >/dev/null 2>&1 & a=$!
  wait_for_memo slotA >/dev/null
  LEANMAN_BUILD_SLOTS=1 "$LM" build -C "$M/sl2" -j 8 -m slotB >/dev/null 2>&1 & b=$!
  wait_for_memo slotB >/dev/null; sleep 0.5
  st=$(ps_field slotB 6)
  [ "$st" = wait-slot ] && ok "LEANMAN_BUILD_SLOTS=1: the second build waits (wait-slot)" \
    || bad "LEANMAN_BUILD_SLOTS=1: the second build waits" "state '$st'"
  "$LM" ps 2>/dev/null | grep -q 'build slots of this machine are taken' \
    && ok "ps says why it waits" || bad "ps says why it waits"
  wait "$a"; ra=$?; ta=$(now_ms)
  wait "$b"; rb=$?; tb=$(now_ms)
  [ "$ra" = 0 ] && [ "$rb" = 0 ] && [ "$tb" -gt "$ta" ] && ok "both builds green, the second after the first" \
    || bad "both builds green, the second after the first" "A $ra at $((ta - t0)) ms, B $rb at $((tb - t0)) ms"

  # reserve: a build waits for memory, shows it, and dies to leanman kill
  local id w
  LEANMAN_BUILD_RESERVE=999999999 "$LM" build -C "$M/sl" -m waitmem >/dev/null 2>&1 & w=$!
  id=$(wait_for_memo waitmem); sleep 1
  st=$(ps_field waitmem 6)
  [ "$st" = wait-mem ] && ok "LEANMAN_BUILD_RESERVE: the build waits for memory (wait-mem)" \
    || bad "LEANMAN_BUILD_RESERVE: the build waits for memory" "state '$st'"
  "$LM" kill "$id" >/dev/null 2>&1
  wait "$w"; RC=$?
  case "$RC" in 143|137) ok "a waiting build dies to leanman kill ($RC)" ;; *) bad "a waiting build dies to leanman kill" "exit $RC" ;; esac

  # the budget, enforced by the kernel through the slice
  if [ -n "$CG" ]; then
    run env LEANMAN_TOTAL_MEMORY=600 "$LM" build -C "$M/hog"
    [ "$RC" = 137 ] && printf '%s' "$OUT$ERR" | grep -q 'all leanman jobs together reached 600 MB' \
      && ok "[cgroup] build over LEANMAN_TOTAL_MEMORY -> 137, with the reason" \
      || bad "[cgroup] build over LEANMAN_TOTAL_MEMORY -> 137" "exit $RC :: $(printf '%s' "$OUT$ERR" | grep killed | head -1)"
    printf '%s' "$OUT$ERR" | grep -q 'rerun with a lower -j' && ok "[cgroup] ... and says what to do" \
      || bad "[cgroup] ... and says what to do"
    run env LEANMAN_BUILD_MEMORY=500 "$LM" build -C "$M/hog"
    [ "$RC" = 137 ] && printf '%s' "$OUT$ERR" | grep -q 'its own limit of 500 MB (LEANMAN_BUILD_MEMORY)' \
      && ok "[cgroup] build over LEANMAN_BUILD_MEMORY -> 137" \
      || bad "[cgroup] build over LEANMAN_BUILD_MEMORY -> 137" "exit $RC"
    # the first lean stopped for memory ends the build at once, not after the
    # 60 s module. How long the kernel takes to stop the hog varies (4-16 s
    # measured), so the bound is far from both. --keep-going lets Lake finish
    # the other modules first.
    local tb0 tb1 kg st
    tb0=$(now_ms)
    run env LEANMAN_TOTAL_MEMORY=600 "$LM" build -C "$M/mixlong" -j 2
    tb1=$(now_ms)
    [ "$RC" = 137 ] && [ $((tb1 - tb0)) -lt 40000 ] \
      && printf '%s' "$OUT$ERR" | grep -q 'leanman stopped the rest of the build' \
      && ! printf '%s' "$OUT$ERR" | grep -q 'Built Mix.Slow' \
      && ok "[cgroup] the first lean stopped for memory ends the build at once ($((tb1 - tb0)) ms)" \
      || bad "[cgroup] the first lean stopped for memory ends the build at once" "exit $RC after $((tb1 - tb0)) ms"
    ( cd "$M/mix" && lake clean >/dev/null 2>&1 )
    tb0=$(now_ms)
    LEANMAN_TOTAL_MEMORY=600 "$LM" build -C "$M/mix" -j 2 --keep-going -m keepgo > "$M/kg.out" 2>&1 & kg=$!
    st=""
    for _ in $(seq 1 150); do
      st=$(ps_field keepgo 6); [ "$st" = oom ] && break; sleep 0.2
    done
    [ "$st" = oom ] && ok "[cgroup] --keep-going: ps shows STATE oom while Lake goes on" \
      || bad "[cgroup] --keep-going: ps shows STATE oom while Lake goes on" "state '$st'"
    wait "$kg"; RC=$?; tb1=$(now_ms)
    [ "$RC" = 137 ] && [ $((tb1 - tb0)) -ge 20000 ] && grep -q 'Built Mix.Slow' "$M/kg.out" \
      && grep -q 'Lake goes on with the modules' "$M/kg.out" \
      && ok "[cgroup] --keep-going: the other module is built, then exit 137 ($((tb1 - tb0)) ms)" \
      || bad "[cgroup] --keep-going: the other module is built, then exit 137" "exit $RC after $((tb1 - tb0)) ms"
    run env LEANMAN_TOTAL_MEMORY=600 LEANMAN_MEMORY=0 "$LM" check -C "$M/hog" --json "$M/w/hog.lean"
    expect_json "[cgroup] check over the budget -> killed / 137 / memory" \
      '(d["verdict"], d["exit"], d.get("reason"))' "('killed', 137, 'memory')"
    run "$LM" exec --memory 300 -- python3 -c 'x = bytearray(1 << 30); print("not stopped")'
    [ "$RC" = 137 ] && ! printf '%s' "$OUT" | grep -q 'not stopped' && ok "[cgroup] exec --memory 300 -> 137" \
      || bad "[cgroup] exec --memory 300 -> 137" "exit $RC"
  fi

  # the same limits where there is no cgroup: the job watchdog
  run env PATH="$M/fakebin:$PATH" LEANMAN_TOTAL_MEMORY=600 "$LM" build -C "$M/hog"
  [ "$RC" = 137 ] && printf '%s' "$OUT$ERR" | grep -q 'more than 600 MB (LEANMAN_TOTAL_MEMORY)' \
    && ok "[no cgroup] watchdog stops a build over LEANMAN_TOTAL_MEMORY -> 137" \
    || bad "[no cgroup] watchdog stops a build over LEANMAN_TOTAL_MEMORY -> 137" "exit $RC :: $(printf '%s' "$OUT$ERR" | grep -E 'killed|cgroup' | head -2 | tr '\n' ' ')"
  printf '%s' "$OUT$ERR" | grep -q 'no cgroup budget here' && ok "[no cgroup] the build says it has no cgroup" \
    || bad "[no cgroup] the build says it has no cgroup"
  run env PATH="$M/fakebin:$PATH" LEANMAN_BUILD_MEMORY=500 "$LM" build -C "$M/hog"
  [ "$RC" = 137 ] && printf '%s' "$OUT$ERR" | grep -q '(LEANMAN_BUILD_MEMORY)' \
    && ok "[no cgroup] watchdog stops a build over LEANMAN_BUILD_MEMORY -> 137" \
    || bad "[no cgroup] watchdog stops a build over LEANMAN_BUILD_MEMORY -> 137" "exit $RC"
  expect_rc "[no cgroup] checks still work" 0 env PATH="$M/fakebin:$PATH" "$LM" check -C "$M/sl" "$M/w/ok.lean"
  expect_rc "[no cgroup] builds still work" 0 env PATH="$M/fakebin:$PATH" "$LM" build -C "$M/sl"
  run env LEANMAN_TOTAL_MEMORY=0 "$LM" doctor -C "$M/sl"
  printf '%s' "$OUT" | grep -q 'memory budget  off' && ok "LEANMAN_TOTAL_MEMORY=0 turns the budget off (doctor)" \
    || bad "LEANMAN_TOTAL_MEMORY=0 turns the budget off (doctor)" "$(printf '%s' "$OUT" | grep 'memory budget')"

  # memory pressure: the largest build / exec is stopped after 6 s
  printf 'some avg10=95.00 avg60=0.00 avg300=0.00 total=1\nfull avg10=95.00 avg60=0.00 avg300=0.00 total=1\n' > "$M/psi"
  local t1
  t0=$(now_ms)
  run env LEANMAN_PSI_FILE="$M/psi" "$LM" exec -- sleep 30
  t1=$(now_ms)
  [ "$RC" = 137 ] && printf '%s' "$ERR" | grep -q 'running out of memory' && [ $((t1 - t0)) -ge 6000 ] \
    && [ $((t1 - t0)) -lt 15000 ] && ok "pressure >= LEANMAN_PSI_KILL for 6 s stops the exec ($((t1 - t0)) ms)" \
    || bad "pressure >= LEANMAN_PSI_KILL for 6 s stops the exec" "exit $RC after $((t1 - t0)) ms"
  rm -f "$LEANMAN_HOME/watchdog.last"
  run env LEANMAN_PSI_FILE="$M/psi" LEANMAN_PSI_KILL=0 "$LM" exec -- sleep 8
  [ "$RC" = 0 ] && ok "LEANMAN_PSI_KILL=0 turns the pressure stop off" \
    || bad "LEANMAN_PSI_KILL=0 turns the pressure stop off" "exit $RC"

  # exec: exit status, timeout, ps, kill
  run "$LM" exec -- python3 -c 'import sys; print("out"); sys.exit(7)'
  [ "$RC" = 7 ] && [ "$OUT" = out ] && ok "exec passes the command's status (7) and output" \
    || bad "exec passes the command's status and output" "exit $RC, out '$OUT'"
  expect_rc "exec --timeout 1 -> 124" 124 "$LM" exec --timeout 1 -- sleep 5
  expect_rc "exec without a command -> 3" 3 "$LM" exec --
  "$LM" exec -m "execps-$$" -- sleep 30 >/dev/null 2>&1 & w=$!
  id=$(wait_for_memo "execps-$$")
  [ -n "$id" ] && [ "$(ps_field "execps-$$" 2)" = exec ] && ok "exec shows in ps as kind exec" \
    || bad "exec shows in ps as kind exec"
  "$LM" kill "$id" >/dev/null 2>&1
  wait "$w"; RC=$?
  case "$RC" in 143|137) ok "exec dies to leanman kill ($RC)" ;; *) bad "exec dies to leanman kill" "exit $RC" ;; esac

  # ps: MEM and STATE, and a line about the machine
  run "$LM" ps
  printf '%s' "$ERR" | grep -q '^machine: .* available' && ok "ps prints a line about the machine" \
    || bad "ps prints a line about the machine" "$ERR"
  if [ -n "$CG" ]; then
    printf '%s' "$ERR" | grep -q '^leanman budget: .* GB used by jobs, plus .* GB page cache' \
      && ok "[cgroup] ps shows the jobs' memory apart from the page cache" \
      || bad "[cgroup] ps shows the jobs' memory apart from the page cache" "$ERR"
  fi

  # ps MEM: in MB below 1 GB, and never empty while a job's short children
  # come and go (a process that ends during the scan made it empty before)
  local mem et_ bad_rows=0 i
  "$LM" exec -m "mb50-$$" -- python3 -c 'import time; b = b"x" * (50 << 20); time.sleep(30)' >/dev/null 2>&1 & w=$!
  "$LM" exec -m "churn-$$" -- bash -c 'while :; do sleep 0.05; done' >/dev/null 2>&1 & w2=$!
  wait_for_memo "churn-$$" >/dev/null; wait_for_memo "mb50-$$" >/dev/null; sleep 1
  mem=$(ps_field "mb50-$$" 5)
  case "$mem" in
    *M) [ "${mem%M}" -ge 45 ] && [ "${mem%M}" -le 150 ] && ok "ps MEM is in MB below 1 GB ($mem for 50 MB)" \
          || bad "ps MEM is in MB below 1 GB" "'$mem' for 50 MB" ;;
    *) bad "ps MEM is in MB below 1 GB" "'$mem' for 50 MB" ;;
  esac
  for i in $(seq 1 15); do
    mem=$(ps_field "churn-$$" 5); et_=$(ps_field "churn-$$" 4)
    printf '%s' "$mem" | grep -Eq '^[0-9.]+[MG]$' && printf '%s' "$et_" | grep -Eq '^[0-9]+s$' \
      || bad_rows=$((bad_rows + 1))
  done
  [ "$bad_rows" = 0 ] && ok "ps MEM and ELAPSED stay filled while children come and go (15 looks)" \
    || bad "ps MEM and ELAPSED stay filled while children come and go" "$bad_rows of 15 rows without them"
  "$LM" kill "$(ps_field "mb50-$$" 1)" >/dev/null 2>&1; "$LM" kill "$(ps_field "churn-$$" 1)" >/dev/null 2>&1
  wait "$w" "$w2" 2>/dev/null

  # a build has no time limit unless LEANMAN_BUILD_TIMEOUT asks for one
  local tid tpids w2 e d
  ( cd "$M/mix" && lake clean >/dev/null 2>&1 )
  "$LM" build -C "$M/mix" -m "notmo-$$" Mix.Slow >/dev/null 2>&1 & w=$!
  tid=$(wait_for_memo "notmo-$$"); sleep 1
  tpids=$(for e in /proc/[0-9]*/environ; do
            { tr '\0' '\n' < "$e"; } 2>/dev/null | grep -qx "LEANMAN_ID=$tid" || continue
            d=${e%/environ}; [ "$(cat "$d/comm" 2>/dev/null)" = timeout ] && echo "${d#/proc/}"
          done)
  [ -n "$tid" ] && [ -z "$tpids" ] && ok "a build runs without a time limit by default" \
    || bad "a build runs without a time limit by default" "id '$tid', timeout pids '$tpids'"
  "$LM" kill "$tid" >/dev/null 2>&1; wait "$w" 2>/dev/null
  ( cd "$M/mix" && lake clean >/dev/null 2>&1 )
  t0=$(now_ms)
  run env LEANMAN_BUILD_TIMEOUT=3 "$LM" build -C "$M/mix" Mix.Slow
  t1=$(now_ms)
  [ "$RC" = 124 ] && [ $((t1 - t0)) -lt 18000 ] && printf '%s' "$ERR" | grep -q 'TIMED OUT after 3s' \
    && ok "LEANMAN_BUILD_TIMEOUT=3 stops a build -> 124 ($((t1 - t0)) ms)" \
    || bad "LEANMAN_BUILD_TIMEOUT=3 stops a build -> 124" "exit $RC after $((t1 - t0)) ms"
}

# ---- share / unshare / clean: the read-only package store -----------------
# A local git repository stands in for Mathlib: two projects require it, share
# it, and every destructive command is run against the shared copy.
test_shared() {
  local tc="$1" tag; tag=$(printf '%s' "$tc" | tr -c 'A-Za-z0-9._' '-')
  local B="$TMP/$tag/shared-test" D P1 P2 P3 n0 n1 entry p
  D="$B/deprepo"; P1="$B/p1"; P2="$B/p2"; P3="$B/p3"
  export LEANMAN_HOME="$B/home" LEANMAN_SHARED="$B/store"
  mkdir -p "$LEANMAN_HOME" "$D"
  echo "== share / unshare / clean ($tc)"

  printf '%s\n' "$tc" > "$D/lean-toolchain"
  printf 'name = "dep"\n\n[[lean_lib]]\nname = "Dep"\n' > "$D/lakefile.toml"
  printf 'def Dep.v : Nat := 7\n' > "$D/Dep.lean"
  ( cd "$D" && git init -q -b main && git add -A \
      && git -c user.name=t -c user.email=t@t commit -q -m dep ) || { bad "dep repo" "git failed"; return; }
  for p in "$P1" "$P2"; do
    mkdir -p "$p"
    printf '%s\n' "$tc" > "$p/lean-toolchain"
    printf 'name = "pr"\ndefaultTargets = ["Pr"]\n\n[[require]]\nname = "dep"\ngit = "%s"\nrev = "main"\n\n[[lean_lib]]\nname = "Pr"\n' "$D" > "$p/lakefile.toml"
    printf 'import Dep\n\ntheorem pr_v : Dep.v = 7 := rfl\n' > "$p/Pr.lean"
    expect_rc "build $(basename "$p") with its own dep copy" 0 "$LM" build -C "$p"
  done

  expect_rc "share moves the first copy into the store" 0 "$LM" share -C "$P1" dep
  entry=$(readlink "$P1/.lake/packages/dep")
  [ -d "$entry" ] && case "$entry" in "$LEANMAN_SHARED"/*) true ;; *) false ;; esac \
    && ok "p1 dep is a link into the store" || bad "p1 dep is a link into the store" "$entry"
  [ ! -w "$entry" ] && [ ! -w "$entry/.lake/build" ] && ok "store entry is read-only" \
    || bad "store entry is read-only"
  expect_rc "share links the second project" 0 "$LM" share -C "$P2" dep
  [ "$(readlink "$P2/.lake/packages/dep")" = "$entry" ] && ok "p2 links the same entry" \
    || bad "p2 links the same entry" "$(readlink "$P2/.lake/packages/dep")"
  run "$LM" share -C "$P2" dep
  [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q 'already shared' && ok "share is idempotent" \
    || bad "share is idempotent" "$OUT"

  n0=$(find "$entry" | wc -l)
  : > "$B/marker"; sleep 1
  expect_rc "build against the read-only store" 0 "$LM" build -C "$P1"
  [ -z "$(find "$entry" -newer "$B/marker" | head -1)" ] && ok "a build writes nothing into the store" \
    || bad "a build writes nothing into the store" "$(find "$entry" -newer "$B/marker" | head -3)"

  ( cd "$P2" && lake clean >/dev/null 2>&1 )
  n1=$(find "$entry" | wc -l)
  [ "$n0" = "$n1" ] && ok "bare lake clean cannot empty the store" \
    || bad "bare lake clean cannot empty the store" "$n0 -> $n1"
  rm -rf "$P2/.lake/packages/dep/" 2>/dev/null
  n1=$(find "$entry" | wc -l)
  [ "$n0" = "$n1" ] && ok "rm -rf through the link cannot empty the store" \
    || bad "rm -rf through the link cannot empty the store" "$n0 -> $n1"

  expect_rc "clean refuses a shared package" 3 "$LM" clean -C "$P1" dep
  expect_rc "clean refuses mathlib" 3 "$LM" clean -C "$P1" mathlib
  expect_rc "clean removes the project's own build" 0 "$LM" clean -C "$P1"
  [ ! -e "$P1/.lake/build" ] && [ "$(find "$entry" | wc -l)" = "$n0" ] \
    && ok "clean left the store alone" || bad "clean left the store alone"
  expect_rc "rebuild after clean" 0 "$LM" build -C "$P1"

  expect_rc "share refuses when no package is named and there is no mathlib" 3 "$LM" share -C "$P2"
  expect_rc "unshare takes an own copy" 0 "$LM" unshare -C "$P2" dep
  [ -d "$P2/.lake/packages/dep" ] && [ ! -L "$P2/.lake/packages/dep" ] && [ -w "$P2/.lake/packages/dep" ] \
    && ok "unshared copy is a writable directory" || bad "unshared copy is a writable directory"
  expect_rc "build with the unshared copy" 0 "$LM" build -C "$P2"
  expect_rc "share again after unshare" 0 "$LM" share -C "$P2" dep
  [ "$(readlink "$P2/.lake/packages/dep")" = "$entry" ] && ok "re-shared onto the same entry" \
    || bad "re-shared onto the same entry"
  run "$LM" doctor -C "$P2"
  printf '%s' "$OUT" | grep -q 'packages  *1 read-only' && ok "doctor counts the shared package" \
    || bad "doctor counts the shared package" "$(printf '%s' "$OUT" | grep packages)"

  # a copy whose Lake hashes differ (built differently) becomes a variant
  local P4="$B/p4" h
  mkdir -p "$P4"
  cp "$P2/lean-toolchain" "$P2/lakefile.toml" "$P2/Pr.lean" "$P4/"
  expect_rc "build p4 with its own dep copy" 0 "$LM" build -C "$P4"
  h=$(find "$P4/.lake/packages/dep/.lake/build" -name 'Dep.olean.hash' | head -1)
  if [ -n "$h" ]; then
    printf '0123456789abcdef' > "$h"
    expect_rc "share stores a differently built copy" 0 "$LM" share -C "$P4" dep
    [ "$(readlink "$P4/.lake/packages/dep")" = "$entry.2" ] && [ ! -w "$entry.2" ] \
      && ok "it became read-only variant .2" || bad "it became read-only variant .2" "$(readlink "$P4/.lake/packages/dep")"
    [ "$(readlink "$P2/.lake/packages/dep")" = "$entry" ] && ok "other projects keep the first copy" \
      || bad "other projects keep the first copy"
  else
    bad "p4 has Dep.olean.hash" "no hash file under $P4/.lake/packages/dep"
  fi

  # a new project that has downloaded nothing yet links the store directly
  local P5="$B/p5"
  mkdir -p "$P5"
  cp "$P2/lean-toolchain" "$P2/lakefile.toml" "$P2/lake-manifest.json" "$P2/Pr.lean" "$P5/"
  expect_rc "share links a project that downloaded nothing" 0 "$LM" share -C "$P5" dep
  [ "$(readlink "$P5/.lake/packages/dep")" = "$entry" ] && ok "p5 links the store without a copy" \
    || bad "p5 links the store without a copy" "$(readlink "$P5/.lake/packages/dep" 2>&1)"
  expect_rc "build p5 against the store" 0 "$LM" build -C "$P5"

  # a package in a subdirectory of its repository (manifest subDir, like pss):
  # its outputs are .lake/packages/<name>/<subDir>/.lake/build
  local D2="$B/subrepo" P6="$B/p6" P7="$B/p7" sentry
  mkdir -p "$D2/lean"
  printf '%s\n' "$tc" > "$D2/lean/lean-toolchain"
  printf 'name = "sub"\n\n[[lean_lib]]\nname = "Sub"\n' > "$D2/lean/lakefile.toml"
  printf 'def Sub.v : Nat := 3\n' > "$D2/lean/Sub.lean"
  ( cd "$D2" && git init -q -b main && git add -A \
      && git -c user.name=t -c user.email=t@t commit -q -m sub ) || { bad "sub repo" "git failed"; return; }
  for p in "$P6" "$P7"; do
    mkdir -p "$p"
    printf '%s\n' "$tc" > "$p/lean-toolchain"
    printf 'name = "ps"\ndefaultTargets = ["Ps"]\n\n[[require]]\nname = "sub"\ngit = "%s"\nrev = "main"\nsubDir = "lean"\n\n[[lean_lib]]\nname = "Ps"\n' "$D2" > "$p/lakefile.toml"
    printf 'import Sub\n\ntheorem ps_v : Sub.v = 3 := rfl\n' > "$p/Ps.lean"
    expect_rc "build $(basename "$p") with a subDir dependency" 0 "$LM" build -C "$p"
  done
  if [ -d "$P6/.lake/packages/sub/lean/.lake/build" ]; then
    expect_rc "clean a subDir package" 0 "$LM" clean -C "$P6" sub
    [ ! -e "$P6/.lake/packages/sub/lean/.lake/build" ] && [ -d "$P6/.lake/build" ] \
      && ok "it removed sub/lean/.lake/build and nothing else" \
      || bad "it removed sub/lean/.lake/build and nothing else"
    expect_rc "rebuild after cleaning the subDir package" 0 "$LM" build -C "$P6"
    expect_rc "share a subDir package" 0 "$LM" share -C "$P6" sub
    sentry=$(readlink "$P6/.lake/packages/sub")
    h=$(find "$P7/.lake/packages/sub/lean/.lake/build" -name 'Sub.olean.hash' | head -1)
    [ -n "$h" ] && printf '0123456789abcdef' > "$h"
    expect_rc "share compares a subDir package's own build" 0 "$LM" share -C "$P7" sub
    [ "$(readlink "$P7/.lake/packages/sub")" = "$sentry.2" ] \
      && ok "a differing subDir build becomes a variant" \
      || bad "a differing subDir build becomes a variant" "$(readlink "$P7/.lake/packages/sub")"
  else
    bad "subDir fixture builds under sub/lean/.lake/build" "$(ls "$P6/.lake/packages/sub" 2>&1)"
  fi

  # a whole .lake/packages linked to another project's: shared AND writable
  mkdir -p "$P3/.lake"
  cp "$P2/lean-toolchain" "$P2/lakefile.toml" "$P2/lake-manifest.json" "$P2/Pr.lean" "$P3/"
  ln -s "$P1/.lake/packages" "$P3/.lake/packages"
  expect_rc "share gives a linked packages dir its own directory" 0 "$LM" share -C "$P3" dep
  [ -d "$P3/.lake/packages" ] && [ ! -L "$P3/.lake/packages" ] \
    && [ "$(readlink "$P3/.lake/packages/dep")" = "$entry" ] \
    && ok "p3 has its own packages dir linking the store" \
    || bad "p3 has its own packages dir linking the store"
  expect_rc "build p3" 0 "$LM" build -C "$P3"

  # auto-share: a local package NAMED mathlib stands in for Mathlib here
  local DM="$B/mathlibrepo" P8="$B/p8" P9="$B/p9" W="$B/work" mentry
  mkdir -p "$DM" "$W"
  printf '%s\n' "$tc" > "$DM/lean-toolchain"
  printf 'name = "mathlib"\n\n[[lean_lib]]\nname = "Mathlib"\n' > "$DM/lakefile.toml"
  printf 'def Mathlib.v : Nat := 5\n' > "$DM/Mathlib.lean"
  ( cd "$DM" && git init -q -b main && git add -A \
      && git -c user.name=t -c user.email=t@t commit -q -m m ) || { bad "mathlib repo" "git failed"; return; }
  for p in "$P8" "$P9"; do
    mkdir -p "$p"
    printf '%s\n' "$tc" > "$p/lean-toolchain"
    printf 'name = "pm"\ndefaultTargets = ["Pm"]\n\n[[require]]\nname = "mathlib"\ngit = "%s"\nrev = "main"\n\n[[lean_lib]]\nname = "Pm"\n' "$DM" > "$p/lakefile.toml"
    printf 'import Mathlib\n\ntheorem pm_v : Mathlib.v = 5 := rfl\n' > "$p/Pm.lean"
  done
  printf 'import Mathlib\n\ntheorem w_v : Mathlib.v = 5 := rfl\n' > "$W/m.lean"
  expect_rc "build with LEANMAN_AUTO_SHARE=0" 0 env LEANMAN_AUTO_SHARE=0 "$LM" build -C "$P8"
  [ -d "$P8/.lake/packages/mathlib" ] && [ ! -L "$P8/.lake/packages/mathlib" ] \
    && ok "opting out keeps the own copy" || bad "opting out keeps the own copy"
  run env LEANMAN_AUTO_SHARE=0 "$LM" check -C "$P8" "$W/m.lean"
  [ "$RC" = 0 ] && ! printf '%s' "$ERR" | grep -q 'own 7' && ok "opting out silences the check notice" \
    || bad "opting out silences the check notice" "exit $RC :: $(tail_err)"
  run "$LM" check -C "$P8" "$W/m.lean"
  [ "$RC" = 0 ] && printf '%s' "$ERR" | grep -q "leanman share -C $P8" && ok "check notes an own mathlib copy" \
    || bad "check notes an own mathlib copy" "exit $RC :: $(tail_err)"
  run "$LM" build -C "$P8"
  [ "$RC" = 0 ] && [ -L "$P8/.lake/packages/mathlib" ] && printf '%s' "$ERR" | grep -q 'auto-share' \
    && ok "build shares mathlib by default" || bad "build shares mathlib by default" "exit $RC :: $(tail_err)"
  mentry=$(readlink "$P8/.lake/packages/mathlib")
  run "$LM" check -C "$P8" "$W/m.lean"
  [ "$RC" = 0 ] && ! printf '%s' "$ERR" | grep -q 'own 7' && ok "no notice once shared" \
    || bad "no notice once shared" "exit $RC :: $(tail_err)"
  expect_rc "build a second project" 0 "$LM" build -C "$P9"
  [ "$(readlink "$P9/.lake/packages/mathlib")" = "$mentry" ] && ok "its build links the same entry" \
    || bad "its build links the same entry" "$(readlink "$P9/.lake/packages/mathlib")"
  run "$LM" build -C "$P9"
  [ "$RC" = 0 ] && ! printf '%s' "$ERR" | grep -q 'auto-share' && ok "nothing to share: build stays quiet" \
    || bad "nothing to share: build stays quiet" "exit $RC :: $(tail_err)"

  # the unshare hint appears for a write the store refused, and only then
  printf 'theorem pr_bad : Dep.v = 8 := rfl\n' >> "$P1/Pr.lean"
  run "$LM" build -C "$P1"
  [ "$RC" != 0 ] && ! printf '%s' "$ERR" | grep -q 'leanman unshare' \
    && ok "an ordinary build error gets no unshare hint" \
    || bad "an ordinary build error gets no unshare hint" "exit $RC :: $(tail_err)"
  printf 'import Dep\n\ntheorem pr_v : Dep.v = 7 := rfl\n' > "$P1/Pr.lean"
  chmod -R u+w "$entry"; printf '\ndef Dep.w : Nat := 8\n' >> "$entry/Dep.lean"; chmod -R a-w "$entry"
  run "$LM" build -C "$P1"
  [ "$RC" != 0 ] && printf '%s' "$ERR" | grep -q 'leanman unshare' \
    && ok "a write refused by the store gets the unshare hint" \
    || bad "a write refused by the store gets the unshare hint" "exit $RC :: $(tail_err)"
  unset LEANMAN_SHARED
}

HAVE_BWRAP=""
bwrap --ro-bind / / --dev /dev --proc /proc true 2>/dev/null && HAVE_BWRAP=1
[ -n "$HAVE_BWRAP" ] || echo "note: bwrap unavailable; sandboxed-worker tests skipped"

if [ "$#" -gt 0 ]; then
  TOOLCHAINS=("$@")
else
  mapfile -t TOOLCHAINS < <(elan toolchain list 2>/dev/null | awk '{print $1}' | grep -E '^leanprover/lean4:v[0-9]')
fi
[ "${#TOOLCHAINS[@]}" -gt 0 ] || { echo "no toolchains to test" >&2; exit 2; }

echo "leanman under test: $LM ($("$LM" version))"
for tc in "${TOOLCHAINS[@]}"; do test_toolchain "$tc"; done
test_shared "${TOOLCHAINS[0]}"
test_memory "${TOOLCHAINS[0]}"

echo
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
