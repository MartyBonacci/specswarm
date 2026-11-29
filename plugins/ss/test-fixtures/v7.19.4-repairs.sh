#!/bin/bash
# v7.19.4 repair-release tests
#
# Behaviors under test:
#   [A] lib/conduct/dispatch.sh, driven by a STAND-IN `claude` (never the real
#       one): the run's files, the report header appended to every prompt, the
#       builder role line (identical for every run in a tree), authentication
#       (a key in the shell is withheld and the script says so; BUILDER_AUTH=
#       api-key passes it), the honest cost line on a resumed session, the
#       REQUIRE_DIR and NEVER_BUILD_IN tree guards, the per-tree lock, the
#       timeout kill, and a clear stop when flock / claude is not on PATH.
#   [B] lib/portable.sh ss_run_capped: with and without GNU `timeout`.
#   [C] hooks/constitution-dispatcher.sh still runs its rules on a machine
#       without `timeout` (it used to report "command not found" as a warning).
#   [D] hooks/references-verify.sh writes nothing into the repo at session start.
#   [E] ss-status segment does not report a build when flock is missing.
#   [F] lib/notify.sh honours SS_NOTIFY=off.
#   [G] Docs: no "[migrating to" description is left, the front door reads
#       build / fix / modify / ship with go as the automatic option, and the
#       plugin versions are in lockstep.
#   [H] Hook commands quote ${CLAUDE_PLUGIN_ROOT}, so the plugin works when it
#       is installed under a path that contains a space.
#   [I] A stock Mac (bash 3.2, BSD tools). Text checks that fail on any machine
#       when a form the Mac lacks comes back: a bash 4 feature, a count from wc
#       that is not stripped of padding, GNU-only sed or grep options, a bare
#       `timeout`. Then the code that used those forms is called: rule-hook
#       generation (also through a symlinked project path), the preflight
#       report, memory counts, agent seeds, tool detection. The behaviour
#       checks prove something only where bash 3.2 is real: the macOS CI job.
#   [J] Rule hooks on bash 5.2 and later: a rule pattern containing "&" reaches
#       the generated hook unchanged.
#
# Hermetic: HOME, PATH and git config all point into a scratch dir. PATH holds
# the stand-in claude plus links to the system tools MINUS any real `claude`,
# so the real CLI is unreachable by construction. No sound, no banner.
#
# Run:  bash plugins/ss/test-fixtures/v7.19.4-repairs.sh
# Exit: 0 if all assertions pass, 1 otherwise, 2 if the stand-in cannot be
#       guaranteed (nothing is run in that case).

set -u

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT_DIR="$(cd "${PLUGIN_DIR}/../.." && pwd)"
DISPATCH="${PLUGIN_DIR}/lib/conduct/dispatch.sh"

PASS=0
FAIL=0
SKIP=0
ok()   { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
skip() { SKIP=$((SKIP+1)); echo "  ⏭  SKIPPED: $1"; }
has()   { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 — expected to find: $2" ;; esac; }
hasnt() { case "$1" in *"$2"*) bad "$3 — must not contain: $2" ;; *) ok "$3" ;; esac; }
eq()    { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 — expected '$2', got '$1'"; fi; }

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT

# ── Hermetic ground rules ────────────────────────────────────────────────────
export HOME="$SCRATCH/home"
mkdir -p "$HOME"
export SS_NOTIFY=off
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export SS_CONDUCT_POLL_SECONDS=1 SS_CONDUCT_KILL_GRACE_SECONDS=1
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_PLUGIN_ROOT SS_CONDUCT_ROOT 2>/dev/null || true

# link_tools <dir> [names to leave out…] — a PATH dir of links to the system
# tools. `claude` is ALWAYS left out: only the stand-in may answer to that name.
link_tools() {
  local dir="$1" src name
  shift
  mkdir -p "$dir"
  for src in /usr/bin /bin /usr/local/bin /opt/homebrew/bin; do
    [ -d "$src" ] && ln -s "$src"/* "$dir"/ 2>/dev/null
  done
  for name in claude "$@"; do rm -f "$dir/$name"; done
}
SYS="$SCRATCH/sys"
link_tools "$SYS"
NOFLOCK="$SCRATCH/sys-noflock"
link_tools "$NOFLOCK" flock
NOTIMEOUT="$SCRATCH/sys-notimeout"
link_tools "$NOTIMEOUT" timeout gtimeout

# The stand-in: records what it was given, prints builder-shaped JSON, contacts nothing.
mkdir -p "$SCRATCH/bin"
cat > "$SCRATCH/bin/claude" <<'STUB'
#!/bin/bash
LOG="${STUB_LOG:?STUB_LOG is not set}"
mkdir -p "$LOG"
printf '%s\n' "$@" > "$LOG/args"
env > "$LOG/env"
pwd > "$LOG/cwd"
cat > "$LOG/stdin"
case "${STUB_MODE:-ok}" in
  sleep) sleep "${STUB_SLEEP:-30}" ;;
  authfail)
    printf '{"result":"Not logged in · Please run /login","session_id":"%s","num_turns":0,"total_cost_usd":0,"is_error":true}\n' "${STUB_SESSION:-sess-auth}"
    exit 1
    ;;
esac
printf '{"result":"VERDICT: ok. stand-in builder ran\\nDISPATCH_RESULT: ok","session_id":"%s","num_turns":3,"total_cost_usd":%s,"is_error":false}\n' "${STUB_SESSION:-sess-1}" "${STUB_COST:-1.25}"
STUB
chmod +x "$SCRATCH/bin/claude"

export PATH="$SCRATCH/bin:$SYS"
if [ "$(command -v claude)" != "$SCRATCH/bin/claude" ]; then
  echo "the stand-in claude is not the one on PATH: refusing to run"
  exit 2
fi
if PATH="$SYS" command -v claude >/dev/null 2>&1; then
  echo "a real claude is reachable through the linked system tools: refusing to run"
  exit 2
fi

HAVE_FLOCK=""
command -v flock >/dev/null 2>&1 && HAVE_FLOCK=1

# A builder tree and a mentor dir
TREE="$SCRATCH/tree"
mkdir -p "$TREE"
git -C "$TREE" init -q
git -C "$TREE" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
TREE_REAL="$(cd "$TREE" && pwd -P)"
MENTOR="$SCRATCH/mentor"
CFG="$MENTOR/.specswarm/conduct/config"
mkdir -p "$MENTOR/.specswarm/conduct"
write_cfg() { # extra KEY=VALUE lines after BUILDER_DIR
  printf 'BUILDER_DIR=%s\n' "$TREE" > "$CFG"
  local kv
  for kv in "$@"; do printf '%s\n' "$kv" >> "$CFG"; done
}
runs_count() { ls "$MENTOR/.specswarm/conduct/runs" 2>/dev/null | wc -l | tr -d ' '; }

N=0
run_dispatch() { # sets OUT, CODE, RUN, STUB_LOG
  N=$((N+1))
  export STUB_LOG="$SCRATCH/stub/$N"
  OUT=$(cd "$MENTOR" && printf 'BRIEF: do the thing\n' | bash "$DISPATCH" "$@" 2>&1)
  CODE=$?
  { printf '─── dispatch %s → exit %s\n' "$*" "$CODE"; printf '%s\n' "$OUT"; } >> "$SCRATCH/dispatch.log"
  RUN=$(printf '%s\n' "$OUT" | sed -n 's/^run_dir: //p' | tail -1)
}

for f in "$DISPATCH" "$PLUGIN_DIR/lib/portable.sh" "$PLUGIN_DIR/lib/notify.sh" \
         "$PLUGIN_DIR/hooks/constitution-dispatcher.sh" "$PLUGIN_DIR/hooks/references-verify.sh" \
         "$PLUGIN_DIR/lib/watchdog/run.sh" "$ROOT_DIR/plugins/ss-status/statusline/segment.sh"; do
  if SYNTAX=$(bash -n "$f" 2>&1); then ok "parses: ${f#"$ROOT_DIR"/}"; else bad "syntax error in ${f#"$ROOT_DIR"/}: $(printf '%s' "$SYNTAX" | head -2 | tr '\n' ' ')"; fi
done

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[A] conduct dispatcher"

if [ -z "$HAVE_FLOCK" ]; then
  skip "no flock on this machine: the dispatcher's run tests need it (the missing-tool test below still runs)"
else
  echo " A0 configs written by earlier versions"
  printf 'BUILDER_DIR=%s\nMODEL=opus\nPERM_MODE=bypassPermissions\nTIMEOUT=3600\nWATCH_PORTS=\n' "$TREE" > "$CFG"
  run_dispatch oldcfg
  eq "$CODE" "0" "a v7.18 config (five keys, none of the newer ones) still works"
  has "$(cat "$STUB_LOG/args" 2>/dev/null)" "opus" "…and its model reaches the builder"
  write_cfg
  run_dispatch mincfg
  eq "$CODE" "0" "a config holding only BUILDER_DIR works (v7.19.3 exited 1 without a word)"
  : > "$CFG"
  run_dispatch emptycfg
  eq "$CODE" "2" "a config with no BUILDER_DIR is refused"
  has "$OUT" "no builder dir" "…with a message that says what is missing"

  echo " A1 a plain run"
  write_cfg
  run_dispatch plain
  eq "$CODE" "0" "exit 0"
  has "$OUT" "session_id: sess-1" "prints the session id"
  has "$OUT" "turns: 3 | cost_usd: 1.25" "prints turns and cost"
  hasnt "$OUT" "this_run_usd" "a fresh run prints no this_run_usd"
  hasnt "$OUT" "auth:" "no auth line when no key is in the shell"
  for f in prompt.md output.json result.md stderr.log tree.txt meta exit-code; do
    if [ -e "$RUN/$f" ]; then ok "run dir has $f"; else bad "run dir is missing $f"; fi
  done
  eq "$(cat "$RUN/exit-code" 2>/dev/null)" "0" "exit-code file says 0"
  has "$(cat "$RUN/result.md" 2>/dev/null)" "VERDICT: ok" "result.md holds the builder's report"
  eq "$(cat "$STUB_LOG/cwd")" "$TREE_REAL" "the builder ran inside the builder tree"
  has "$(cat "$RUN/meta")" "finished_at=" "meta records the finish time"
  if command -v md5sum >/dev/null 2>&1; then
    WANT_LOCK="$MENTOR/.specswarm/conduct/locks/tree-$(printf '%s' "$TREE_REAL" | md5sum | cut -c1-8).lock"
    if [ -f "$WANT_LOCK" ]; then ok "lock file keeps its v7.18 name"; else bad "lock file name changed (expected $WANT_LOCK)"; fi
  fi

  echo " A2 report header"
  P=$(cat "$RUN/prompt.md")
  eq "$(head -1 "$RUN/prompt.md")" "BRIEF: do the thing" "the brief stays at the top of prompt.md"
  has "$P" "▼▼▼REPORT FORMAT" "the header is appended"
  has "$P" "Line 1: \`VERDICT: ok|partial|blocked\`" "header line 1 is the verdict"
  has "$P" "DECISIONS FOR THE OWNER:" "default owner label"
  has "$P" "DISPATCH_RESULT: ok|partial|blocked" "header names the closing sentinel"
  hasnt "$P" "__OWNER__" "no placeholder left behind"
  eq "$(cat "$STUB_LOG/stdin")" "$P" "the builder received the brief plus the header"
  write_cfg "OWNER=Sam"
  run_dispatch owner1
  has "$(cat "$RUN/prompt.md")" "DECISIONS FOR SAM:" "OWNER names the decisions line"
  write_cfg "OWNER=Dr. O/Brien & co"
  run_dispatch owner2
  has "$(cat "$RUN/prompt.md")" "DECISIONS FOR DR. OBRIEN" "an owner name with odd characters is made safe"
  eq "$CODE" "0" "…and the run still succeeds"
  write_cfg "REPORT_HEADER=off"
  run_dispatch noheader
  hasnt "$(cat "$RUN/prompt.md")" "REPORT FORMAT" "REPORT_HEADER=off sends the brief alone"

  echo " A3 the builder is told who it is"
  write_cfg
  run_dispatch role-a
  ARGS_A=$(cat "$STUB_LOG/args")
  ROLE_A=$(awk 'prev=="--append-system-prompt"{print; exit} {prev=$0}' "$STUB_LOG/args")
  has "$ARGS_A" "--append-system-prompt" "passes an appended system prompt"
  has "$ROLE_A" "HEADLESS BUILDER" "role text names the builder"
  has "$ROLE_A" "$MENTOR/.specswarm/conduct/locks" "role text points at this mentor's lock dir"
  has "$ROLE_A" "not a rival run" "role text says the lock is its own"
  hasnt "$ROLE_A" "role-a" "role text carries nothing that changes per run (name)"
  ENV_A=$(cat "$STUB_LOG/env")
  has "$ENV_A" "SS_CONDUCT_ROLE=builder" "env: role"
  has "$ENV_A" "SS_CONDUCT_NAME=role-a" "env: dispatch name"
  has "$ENV_A" "SS_CONDUCT_RUN_DIR=$RUN" "env: run dir"
  has "$ARGS_A" "--print" "still a headless --print run"
  has "$ARGS_A" "bypassPermissions" "still the default permission mode"
  run_dispatch role-b
  ROLE_B=$(awk 'prev=="--append-system-prompt"{print; exit} {prev=$0}' "$STUB_LOG/args")
  eq "$ROLE_B" "$ROLE_A" "the role text is identical for the next run in the same tree"

  echo " A4 authentication"
  export ANTHROPIC_API_KEY=sk-test-not-a-real-key
  run_dispatch auth1
  unset ANTHROPIC_API_KEY
  hasnt "$(cat "$STUB_LOG/env")" "ANTHROPIC_API_KEY=" "a key in the shell is not passed to the builder"
  has "$OUT" "auth: ANTHROPIC_API_KEY is set in this shell and was NOT passed to the builder" "…and the dispatcher says so"
  has "$OUT" "BUILDER_AUTH=api-key" "…and names the setting that passes it"
  has "$(cat "$RUN/meta")" "auth_withheld=ANTHROPIC_API_KEY" "…and records it in meta"
  hasnt "$OUT" "sk-test-not-a-real-key" "the key's value is never printed"
  eq "$CODE" "0" "…and the run goes ahead"
  export ANTHROPIC_API_KEY=sk-test-not-a-real-key ANTHROPIC_AUTH_TOKEN=tok-test
  run_dispatch auth2
  unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
  has "$OUT" "auth: ANTHROPIC_API_KEY and ANTHROPIC_AUTH_TOKEN is set" "both variables are named when both are withheld"
  hasnt "$(cat "$STUB_LOG/env")" "ANTHROPIC_AUTH_TOKEN=" "the token is withheld too"
  write_cfg "BUILDER_AUTH=api-key"
  export ANTHROPIC_API_KEY=sk-test-not-a-real-key
  run_dispatch auth3
  unset ANTHROPIC_API_KEY
  has "$(cat "$STUB_LOG/env")" "ANTHROPIC_API_KEY=sk-test-not-a-real-key" "BUILDER_AUTH=api-key passes the key through"
  hasnt "$OUT" "auth:" "…with no auth line"
  write_cfg "BUILDER_AUTH=sometimes"
  BEFORE=$(runs_count)
  run_dispatch auth4
  eq "$CODE" "2" "an unknown BUILDER_AUTH value is refused (exit 2)"
  has "$OUT" "must be 'login' or 'api-key'" "…with the allowed values"
  eq "$(runs_count)" "$BEFORE" "…and nothing is started"
  write_cfg
  export ANTHROPIC_API_KEY=sk-test-not-a-real-key STUB_MODE=authfail
  run_dispatch auth5
  unset ANTHROPIC_API_KEY STUB_MODE
  eq "$CODE" "1" "a builder that cannot log in exits non-zero"
  has "$OUT" "hint: the builder could not authenticate, and ANTHROPIC_API_KEY was withheld" "a failed login after a withheld key gets a hint"
  export STUB_MODE=authfail
  run_dispatch auth6
  unset STUB_MODE
  hasnt "$OUT" "hint:" "no hint when no key was withheld"

  echo " A5 the cost of a resumed run"
  write_cfg
  export STUB_SESSION=sess-A STUB_COST=4.4
  run_dispatch cost1
  has "$OUT" "cost_usd: 4.4" "first run: cost_usd is the run"
  hasnt "$OUT" "this_run_usd" "first run: no this_run_usd"
  export STUB_COST=13.45
  run_dispatch cost2 --resume sess-A
  has "$(cat "$STUB_LOG/args")" "sess-A" "the session id reaches claude --resume"
  has "$OUT" "cost_usd: 13.45 | this_run_usd: 9.05" "resumed run: session total and this run's own cost"
  has "$OUT" "cost_usd is the total for the resumed session" "…with a line saying which is which"
  export STUB_SESSION=sess-Z STUB_COST=7
  run_dispatch cost3 --resume sess-Z
  has "$OUT" "no earlier run of it was found" "resumed with no earlier run on record: says the run's cost is unknown"
  hasnt "$OUT" "this_run_usd" "…and prints no made-up number"
  unset STUB_SESSION STUB_COST

  echo " A6 tree guards"
  write_cfg "REQUIRE_DIR=1"
  BEFORE=$(runs_count)
  run_dispatch needdir
  eq "$CODE" "2" "REQUIRE_DIR=1 refuses a dispatch without --dir"
  has "$OUT" "--dir <tree> is required" "…and says why"
  eq "$(runs_count)" "$BEFORE" "…and nothing is started"
  run_dispatch needdir2 --dir "$TREE"
  eq "$CODE" "0" "REQUIRE_DIR=1 accepts a dispatch that names its tree"
  write_cfg "NEVER_BUILD_IN=/nonexistent/x:$TREE"
  BEFORE=$(runs_count)
  run_dispatch never1
  eq "$CODE" "2" "a tree in NEVER_BUILD_IN is refused"
  has "$OUT" "NEVER_BUILD_IN" "…and the message names the setting"
  ln -s "$TREE" "$SCRATCH/tree-link"
  run_dispatch never2 --dir "$SCRATCH/tree-link"
  eq "$CODE" "2" "…also when reached through a symlink"
  eq "$(runs_count)" "$BEFORE" "…and nothing is started"
  mkdir -p "$SCRATCH/other"
  write_cfg "NEVER_BUILD_IN=/nonexistent/x:$SCRATCH/other"
  run_dispatch never3
  eq "$CODE" "0" "a tree that is not listed is accepted"

  echo " A7 one builder per tree"
  write_cfg
  N=$((N+1))
  ( cd "$MENTOR" && printf 'first\n' | STUB_LOG="$SCRATCH/stub/$N" STUB_MODE=sleep STUB_SLEEP=4 bash "$DISPATCH" lock-a > "$SCRATCH/lock-a.out" 2>&1 ) &
  BG=$!
  i=0
  while [ "$i" -lt 60 ] && ! grep -qs 'name=lock-a' "$MENTOR"/.specswarm/conduct/locks/*.lock; do sleep 0.1; i=$((i+1)); done
  run_dispatch lock-b
  eq "$CODE" "3" "a second dispatch into a busy tree exits 3"
  has "$OUT" "tree busy" "…saying the tree is busy"
  has "$OUT" "name=lock-a" "…and naming the holder"
  wait "$BG"
  has "$(cat "$SCRATCH/lock-a.out")" "exit: 0" "the first dispatch finished normally"
  run_dispatch lock-c
  eq "$CODE" "0" "the tree is free again afterwards"

  echo " A8 timeout"
  export STUB_MODE=sleep STUB_SLEEP=60
  run_dispatch slow --timeout 2
  unset STUB_MODE STUB_SLEEP
  eq "$CODE" "124" "a builder past its budget exits 124"
  eq "$(cat "$RUN/exit-code" 2>/dev/null)" "124" "exit-code file says 124"
  has "$(cat "$RUN/stderr.log")" "timeout after 2s" "stderr.log records the timeout"
  sleep 1
  if ps -eo args= 2>/dev/null | grep -F "$SCRATCH/bin/claude" | grep -v grep >/dev/null; then
    bad "the timed-out builder is still running"
  else
    ok "the timed-out builder and its children are gone"
  fi
fi

echo " A9 a missing tool stops the dispatch before anything is written"
NF_MENTOR="$SCRATCH/mentor-nf"
mkdir -p "$NF_MENTOR/.specswarm/conduct"
printf 'BUILDER_DIR=%s\n' "$TREE" > "$NF_MENTOR/.specswarm/conduct/config"
OUT=$(cd "$NF_MENTOR" && printf 'x\n' | PATH="$SCRATCH/bin:$NOFLOCK" STUB_LOG="$SCRATCH/stub/nf" bash "$DISPATCH" noflock 2>&1)
CODE=$?
eq "$CODE" "2" "no flock: exit 2 (it used to say 'tree busy', exit 3)"
has "$OUT" "Not found on PATH: flock" "…naming flock"
has "$OUT" "brew install flock" "…with the macOS install line"
hasnt "$OUT" "tree busy" "…and no false 'tree busy'"
if [ -e "$NF_MENTOR/.specswarm/conduct/locks" ] || [ -e "$NF_MENTOR/.specswarm/conduct/runs" ]; then
  bad "no flock: something was written before the stop"
else
  ok "…and nothing was written"
fi
if [ -e "$SCRATCH/stub/nf" ]; then bad "no flock: the builder was started anyway"; else ok "…and no builder was started"; fi
OUT=$(cd "$NF_MENTOR" && printf 'x\n' | PATH="$SYS" bash "$DISPATCH" noclaude 2>&1)
CODE=$?
eq "$CODE" "2" "no claude: exit 2"
has "$OUT" "Not found on PATH: claude" "…naming claude"
OUT=$(cd "$NF_MENTOR" && printf 'x\n' | PATH="$NOFLOCK" bash "$DISPATCH" neither 2>&1)
has "$OUT" "Not found on PATH: claude, flock" "both missing: both named"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[B] ss_run_capped"
# shellcheck disable=SC1091
. "$PLUGIN_DIR/lib/portable.sh"
ss_run_capped 5 bash -c 'exit 7'
eq "$?" "7" "passes the command's exit status through"
T0=$(date +%s)
ss_run_capped 1 sleep 6
RC=$?
EL=$(( $(date +%s) - T0 ))
eq "$RC" "124" "returns 124 when the cap is hit"
if [ "$EL" -le 4 ]; then ok "…and stops the command at the cap (${EL}s)"; else bad "the cap did not stop the command (${EL}s)"; fi
( PATH="$NOTIMEOUT"; ss_run_capped 5 bash -c 'exit 7' )
eq "$?" "7" "without timeout on PATH: passes the exit status through"
T0=$(date +%s)
( PATH="$NOTIMEOUT"; ss_run_capped 1 sleep 6 )
RC=$?
EL=$(( $(date +%s) - T0 ))
eq "$RC" "124" "without timeout on PATH: returns 124 when the cap is hit"
if [ "$EL" -le 4 ]; then ok "…and stops the command at the cap (${EL}s)"; else bad "without timeout: the cap did not stop the command (${EL}s)"; fi
T0=$(date +%s)
CAPPED_OUT=$( PATH="$NOTIMEOUT"; ss_run_capped 5 echo quick )
EL=$(( $(date +%s) - T0 ))
eq "$CAPPED_OUT" "quick" "without timeout on PATH: the command's output comes through"
if [ "$EL" -le 2 ]; then ok "…and a quick command does not wait for the cap (${EL}s)"; else bad "a quick command waited for the cap (${EL}s)"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[C] constitution dispatcher without GNU timeout"
RULES="$SCRATCH/rules"
mkdir -p "$RULES/.specswarm/hooks/generated" "$RULES/src"
git -C "$RULES" init -q
printf 'const x = 1\n' > "$RULES/src/a.ts"
cat > "$RULES/.specswarm/hooks/generated/warn.sh" <<'HOOK'
#!/bin/bash
echo "⚠️  rule fired on $(basename "$1")" >&2
HOOK
run_rules() { # $1 = PATH
  OUT=$(cd "$RULES" && printf '{"tool_input":{"file_path":"%s"}}' "$RULES/src/a.ts" | PATH="$1" bash "$PLUGIN_DIR/hooks/constitution-dispatcher.sh" 2>&1)
}
run_rules "$SYS"
has "$OUT" "rule fired on a.ts" "with timeout: the rule's warning is reported"
run_rules "$NOTIMEOUT"
has "$OUT" "rule fired on a.ts" "without timeout: the rule still runs and its warning is reported"
hasnt "$OUT" "command not found" "without timeout: no 'command not found' passed off as a rule warning"
if printf '%s' "$OUT" | jq -e . >/dev/null 2>&1; then ok "…and the hook still emits one valid JSON object"; else bad "hook output is not valid JSON: $OUT"; fi
cat > "$RULES/.specswarm/hooks/generated/slow.sh" <<'HOOK'
#!/bin/bash
sleep 9
echo "⚠️  slow rule finished" >&2
HOOK
T0=$(date +%s)
run_rules "$SYS"
EL=$(( $(date +%s) - T0 ))
hasnt "$OUT" "slow rule finished" "with timeout: a rule that overruns the 2s cap is cut off"
if [ "$EL" -le 6 ]; then ok "…and the edit is not held up (${EL}s)"; else bad "the cap did not hold with timeout (${EL}s)"; fi
T0=$(date +%s)
run_rules "$NOTIMEOUT"
EL=$(( $(date +%s) - T0 ))
hasnt "$OUT" "slow rule finished" "without timeout: a rule that overruns the 2s cap is cut off"
has "$OUT" "rule fired on a.ts" "…while the other rule still reports"
hasnt "$OUT" "Terminated" "…and the shell's own 'Terminated' notice is not passed off as a warning"
if [ "$EL" -le 6 ]; then ok "…and the edit is not held up (${EL}s)"; else bad "the cap did not hold without timeout (${EL}s)"; fi
if printf '%s' "$OUT" | jq -e . >/dev/null 2>&1; then ok "…and the output is still one valid JSON object"; else bad "hook output is not valid JSON: $OUT"; fi

# A project reached through a symlink. git always answers with the physical
# path of the repo, so a rule hook that compares the edited file's path with it
# found no match and stayed silent. On a Mac every temp folder is such a path
# (/var is a link to /private/var). The hook below is word for word what
# releases up to 7.19.3 generated: generated hooks are never rewritten, so
# this is the form every existing project still has on disk.
OLDGEN="$SCRATCH/oldgen"
mkdir -p "$OLDGEN/.specswarm/hooks/generated" "$OLDGEN/src"
git -C "$OLDGEN" init -q
printf 'console.log("debug");\n' > "$OLDGEN/src/app.js"
cat > "$OLDGEN/.specswarm/hooks/generated/no-console.sh" <<'HOOK'
#!/bin/bash
set -e
FILE_PATH="${1:-}"
[ -z "$FILE_PATH" ] && exit 0
[ ! -f "$FILE_PATH" ] && exit 0
REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
case "$FILE_PATH" in
  "$REPO_ROOT"/*) REL_PATH="${FILE_PATH#"$REPO_ROOT"/}" ;;
  *)              REL_PATH="$FILE_PATH" ;;
esac
case "$REL_PATH" in
  src/*.js) ;;
  *) exit 0 ;;
esac
if grep -qE 'console\.log\(' "$FILE_PATH" 2>/dev/null; then
  echo "⚠️  Constitutional warning: No console.log in production source" >&2
  echo "    File: $FILE_PATH" >&2
fi
exit 0
HOOK
ln -s "$OLDGEN" "$SCRATCH/oldgen-link"
OUT=$(cd "$SCRATCH/oldgen-link" && printf '{"tool_input":{"file_path":"%s"}}' "$SCRATCH/oldgen-link/src/app.js" | PATH="$SYS" bash "$PLUGIN_DIR/hooks/constitution-dispatcher.sh" 2>&1)
has "$OUT" "No console.log in production source" "project reached through a symlink: a hook generated by an earlier release still fires"
OUT=$(cd "$OLDGEN" && printf '{"tool_input":{"file_path":"%s"}}' "src/app.js" | PATH="$SYS" bash "$PLUGIN_DIR/hooks/constitution-dispatcher.sh" 2>&1)
has "$OUT" "No console.log in production source" "…and a path given relative to the repo still fires it"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[D] session start writes nothing into the repo"
REFS="$SCRATCH/refs/app"
mkdir -p "$REFS/.specswarm" "$SCRATCH/refs/sibling"
printf 'hello\n' > "$SCRATCH/refs/sibling/README.md"
git -C "$REFS" init -q
cat > "$REFS/.specswarm/references.md" <<'REFS_MD'
# References

## Reference codebases

- name: sibling
  path: ../sibling
  verify-file: README.md
  rationale: a neighbour this project is modelled on
REFS_MD
git -C "$REFS" add -A
git -C "$REFS" -c user.name=t -c user.email=t@example.invalid commit -q -m init
OUT=$(cd "$REFS" && printf '{}' | bash "$PLUGIN_DIR/hooks/references-verify.sh" 2>&1)
has "$OUT" "1 reference codebase(s) verified" "the hook still verifies the references"
if [ -e "$REFS/.specswarm/audit.jsonl" ]; then bad "the hook wrote .specswarm/audit.jsonl at session start"; else ok "no audit file is written at session start"; fi
eq "$(git -C "$REFS" status --porcelain | wc -l | tr -d ' ')" "0" "the work tree is still clean after a session start"
if grep -q 'audit_log' "$PLUGIN_DIR/hooks/references-verify.sh"; then bad "references-verify.sh still calls audit_log"; else ok "references-verify.sh no longer calls audit_log"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[E] status segment without flock"
SEG="$ROOT_DIR/plugins/ss-status/statusline/segment.sh"
SEGDIR="$SCRATCH/segmentor"
mkdir -p "$SEGDIR/.specswarm/conduct/locks" "$SEGDIR/.specswarm/conduct/runs"
GHOST="$SEGDIR/.specswarm/conduct/locks/tree-00000000.lock"
printf 'tree=/x name=ghost pid=1 started=2026-01-01T00:00:00+00:00\n' > "$GHOST"
seg() { printf '{"workspace":{"current_dir":"%s"}}' "$SEGDIR" | PATH="$1" bash "$SEG" 2>&1; }
hasnt "$(seg "$NOFLOCK")" "building" "no flock: an old lock file is not shown as a live build"
if [ -n "$HAVE_FLOCK" ]; then
  hasnt "$(seg "$SYS")" "building" "with flock: a lock nobody holds is not a build"
  flock -n "$GHOST" sleep 3 &
  HOLDER=$!
  sleep 0.3
  has "$(seg "$SYS")" "building: ghost" "with flock: a held lock is shown as a build"
  wait "$HOLDER" 2>/dev/null
else
  skip "no flock on this machine: the held-lock case cannot be set up"
fi

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[F] SS_NOTIFY=off"
# shellcheck disable=SC1091
( . "$PLUGIN_DIR/lib/notify.sh"; SS_NOTIFY=off ss_notify urgent "t" "m" )
eq "$?" "0" "ss_notify returns success when switched off"
if [ -e "$HOME/.cache/specswarm/notify" ]; then bad "ss_notify wrote its debounce state although switched off"; else ok "…and writes nothing"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[G] docs and versions"
LEFT=""
for f in "$PLUGIN_DIR"/commands/*.md "$PLUGIN_DIR"/skills/*/SKILL.md; do
  D=$(awk '/^---[[:space:]]*$/{n++; next} n==1 && /^description:/{print; exit}' "$f")
  case "$D" in *"[migrating to"*) LEFT="$LEFT ${f##*/}" ;; esac
done
eq "$LEFT" "" "no command or skill description still says '[migrating to'"
GO_DESC=$(awk '/^---[[:space:]]*$/{n++; next} n==1 && /^description:/{print; exit}' "$PLUGIN_DIR/commands/go.md")
has "$GO_DESC" "The automatic option" "go is described as the automatic option"
hasnt "$GO_DESC" "default entry point" "go no longer claims to be the default entry point"
has "$GO_DESC" "/ss:build, /ss:fix, /ss:modify and /ss:ship" "…and points at the everyday commands"
has "$GO_DESC" "Start with /ss:build" "…and sends a newcomer to /ss:build first"
BUILD_DESC=$(awk '/^---[[:space:]]*$/{n++; next} n==1 && /^description:/{print; exit}' "$PLUGIN_DIR/commands/build.md")
has "$BUILD_DESC" "The usual way to start new work" "build is described as the usual start"
BUILD_ROW=$(grep -n '^| `/ss:build`' "$ROOT_DIR/README.md" | head -1 | cut -d: -f1)
GO_ROW=$(grep -n '^| `/ss:go`' "$ROOT_DIR/README.md" | head -1 | cut -d: -f1)
if [ -n "$BUILD_ROW" ] && [ -n "$GO_ROW" ] && [ "$BUILD_ROW" -lt "$GO_ROW" ]; then ok "README lists build before go"; else bad "README does not list build before go"; fi
has "$(cat "$ROOT_DIR/README.md")" '3. Run `/ss:build' "README's how-to starts work with /ss:build"
V_SS=$(jq -r .version "$PLUGIN_DIR/.claude-plugin/plugin.json")
V_STATUS=$(jq -r .version "$ROOT_DIR/plugins/ss-status/.claude-plugin/plugin.json")
V_STUB=$(jq -r .version "$ROOT_DIR/plugins/specswarm/.claude-plugin/plugin.json")
V_MARKET=$(jq -r '[.plugins[].version] | unique | join(",")' "$ROOT_DIR/.claude-plugin/marketplace.json")
eq "$V_STATUS" "$V_SS" "ss-status version matches ss ($V_SS)"
eq "$V_STUB" "$V_SS" "the specswarm stub's version matches ss"
eq "$V_MARKET" "$V_SS" "all three marketplace versions match ss"
has "$(head -1 "$ROOT_DIR/README.md")" "$V_SS" "README title carries the version"
has "$(cat "$ROOT_DIR/CHANGELOG.md")" "## [$V_SS]" "CHANGELOG has an entry for the version"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[H] hook commands survive a space in the install path"
NOT_QUOTED=$(jq -r '.hooks[][] | .hooks[] | .command' "$PLUGIN_DIR/hooks/hooks.json" | grep -c -v '^"${CLAUDE_PLUGIN_ROOT}/hooks/[a-z-]*\.sh"$')
eq "$NOT_QUOTED" "0" "every hook command wraps \${CLAUDE_PLUGIN_ROOT} in double quotes"
SPACED="$SCRATCH/plugin dir/ss"
mkdir -p "$SPACED"
cp -R "$PLUGIN_DIR/hooks" "$PLUGIN_DIR/lib" "$SPACED/"
HOOK_CMD=$(jq -r '.hooks.SessionStart[0].hooks[0].command' "$PLUGIN_DIR/hooks/hooks.json")
OUT=$(cd "$SCRATCH" && printf '{}' | CLAUDE_PLUGIN_ROOT="$SPACED" sh -c "$HOOK_CMD" 2>&1)
eq "$?" "0" "the session-start hook runs when the plugin sits in a path with a space"
has "$OUT" '"decision"' "…and answers"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[I] a stock Mac: bash 3.2 and the Mac's own tools"
# macOS ships bash 3.2 (from 2007) and BSD tools, and every script here starts
# with "#!/bin/bash", so that is what runs it there. Two kinds of check:
#   text checks   fail on ANY machine when a form the Mac lacks comes back;
#   behaviour     calls the code. It proves something only where the old bash
#                 and the BSD tools are real, which is the macOS CI job.
ALL_SH=$(find "$ROOT_DIR/plugins" -type f \( -name '*.sh' -o -name '*.sh.template' \) | sort)
SHIPPED_SH=$(printf '%s\n' "$ALL_SH" | grep -v '/test-fixtures/')
N_ALL=$(printf '%s\n' "$ALL_SH" | grep -c .)

# lint <label> <file list> <extended regex> [<regex that lets a flagged line off>]
# Comment lines are not code and are skipped.
lint() {
  local label="$1" files="$2" re="$3" unless="${4:-}" hits f rel
  hits=$(printf '%s\n' "$files" | while IFS= read -r f; do
           [ -n "$f" ] || continue
           rel=${f#"$ROOT_DIR"/}
           grep -nE -- "$re" "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*#' | sed "s|^|${rel}:|"
         done)
  if [ -n "$unless" ]; then hits=$(printf '%s\n' "$hits" | grep -vE -- "$unless"); fi
  hits=$(printf '%s\n' "$hits" | grep -v '^$')
  if [ -z "$hits" ]; then
    ok "$label"
  else
    bad "$label:"
    printf '%s\n' "$hits" | head -25 | sed 's/^/        /'
  fi
}

# Features that arrived in bash 4 or later. The brackets around single
# characters keep these patterns from matching their own source line.
B4='(declare|local|typeset)[[:space:]]+-[a-zA-Z]*[Aglnu][a-zA-Z]*([[:space:]]|$)'
B4="$B4"'|(^|[^a-zA-Z_.-])(mapfile|readarray|coproc)([[:space:]]|$)'
B4="$B4"'|[$][{][A-Za-z0-9_@*]+(\[[^]]*\])?(\^\^?|,,?)[^}]*[}]'
B4="$B4"'|[$][{][A-Za-z_][A-Za-z0-9_]*@[QEPAaKkUuL][}]'
B4="$B4"'|[|]&|;;[&]|;[&][[:space:]]*$|[&]>>'
B4="$B4"'|\[\[[[:space:]]+-v[[:space:]]|shopt[[:space:]]+-s[[:space:]]+(globstar|lastpipe|inherit_errexit)'
B4="$B4"'|[$][{][A-Za-z_][A-Za-z0-9_]*\[-[0-9]+\][}]|wait[[:space:]]+-n([[:space:]]|$)|[$][{]?(EPOCHSECONDS|EPOCHREALTIME|BASHPID)'
lint "no script uses a bash feature newer than 3.2 (associative arrays, case conversion, mapfile, …)" "$ALL_SH" "$B4"

UNPARSED=""
while IFS= read -r f; do
  [ -n "$f" ] || continue
  bash -n "$f" 2>/dev/null || UNPARSED="$UNPARSED ${f#"$ROOT_DIR"/}"
done <<LIST
$ALL_SH
LIST
eq "$UNPARSED" "" "all $N_ALL scripts parse with this machine's bash ($BASH_VERSION)"

# BSD wc pads its count ("       2"). A padded count breaks every text
# comparison and shows up in messages. The codebase's own convention strips it.
lint "every count from wc is stripped of the Mac's padding (… | tr -d ' ')" "$SHIPPED_SH" 'wc[[:space:]]+-[lcwm]' 'tr -d'

# Options only the GNU tools have. BSD sed needs a suffix with -i (write it
# attached: -i.bak), and BSD grep has no Perl mode.
lint "no script edits in place with GNU-only sed syntax" "$ALL_SH" 'sed[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-i[[:space:]]'
lint "no script uses grep's GNU-only Perl mode" "$ALL_SH" 'grep[[:space:]]+(-[a-zA-Z]+[[:space:]]+)*-[a-zA-Z]*P'

# A bare `timeout` does not exist on a Mac: use ss_run_capped (lib/portable.sh).
# The files let off here are known and listed in the CHANGELOG as not fixed.
# The list may only shrink.
lint "no new script calls timeout directly (use ss_run_capped)" "$SHIPPED_SH" \
  '(^|[;&|(`]|then|do|else|if|!)[[:space:]]*timeout[[:space:]]+(-|[0-9"$])' \
  '^plugins/(ss/lib/portable\.sh|ss/hooks/quality-check\.sh|ss/lib/overnight/run\.sh|ss-status/statusline/base-statusline\.sh):'

# ── behaviour: the code that used associative arrays or case conversion ──
libcall() { local lib="$1"; shift; bash -c 'source "$1"; shift; "$@"' _ "$PLUGIN_DIR/lib/$lib" "$@"; }

# Rule hooks: each field of a rule block lands in its own place in the hook.
GEN="$SCRATCH/gen"
mkdir -p "$GEN/.specswarm" "$GEN/src" "$GEN/routes"
git -C "$GEN" init -q
cat > "$GEN/.specswarm/constitution.md" <<'EOF'
# Constitution

## No debug output
<!-- specswarm-rule: no-pattern -->
<!-- path-glob: src/*.js -->
<!-- bad-pattern: console\.log\( -->
<!-- summary: No console.log in production source -->
<!-- severity: block -->

Debug output has shipped twice.

## Routes are guarded
<!-- specswarm-rule: required-pair -->
<!-- path-glob: routes/*.ts -->
<!-- trigger-pattern: app\.(get|post) -->
<!-- pair-pattern: requireAuth -->
<!-- summary: Route handlers must use requireAuth -->
EOF
(cd "$GEN" && libcall constitution-parser.sh generate_constitutional_hooks .specswarm/constitution.md .specswarm/hooks/generated >/dev/null 2>&1)
H_NOPAT="$GEN/.specswarm/hooks/generated/no-console-log-in-production-source.sh"
H_PAIR="$GEN/.specswarm/hooks/generated/route-handlers-must-use-requireauth.sh"
if [ -f "$H_NOPAT" ] && [ -f "$H_PAIR" ]; then
  ok "each rule block becomes a hook named after its summary"
else
  bad "expected two hooks named after the rule summaries, found: $(ls "$GEN/.specswarm/hooks/generated" 2>/dev/null | tr '\n' ' ')"
fi
H_TEXT=$(cat "$H_NOPAT" 2>/dev/null)
has "$H_TEXT" "  src/*.js) ;;" "the hook carries the rule's own path glob"
has "$H_TEXT" "grep -qE 'console\\.log\\('" "…its own pattern"
has "$H_TEXT" "# Severity: block" "…and its own severity"
H_TEXT=$(cat "$H_PAIR" 2>/dev/null)
has "$H_TEXT" "grep -qE 'app\\.(get|post)'" "a second rule keeps its own trigger pattern"
has "$H_TEXT" "grep -qE 'requireAuth'" "…and its own partner pattern"
printf 'console.log("debug");\n' > "$GEN/src/app.js"
printf 'logger.info("fine");\n' > "$GEN/src/clean.js"
ERR=$( (cd "$GEN" && bash "$H_NOPAT" "$GEN/src/app.js") 2>&1 )
has "$ERR" "No console.log in production source" "the generated hook fires on a file that breaks the rule"
ERR=$( (cd "$GEN" && bash "$H_NOPAT" "$GEN/src/clean.js") 2>&1 )
eq "$ERR" "" "…and is silent on a file that follows it"
ln -s "$GEN" "$SCRATCH/gen-link"
ERR=$( (cd "$SCRATCH/gen-link" && bash "$H_NOPAT" "$SCRATCH/gen-link/src/app.js") 2>&1 )
has "$ERR" "No console.log in production source" "…and fires when the project is reached through a symlink"
printf 'app.get("/x", handler)\n' > "$GEN/routes/open.ts"
ERR=$( (cd "$SCRATCH/gen-link" && bash "$H_PAIR" "$SCRATCH/gen-link/routes/open.ts") 2>&1 )
has "$ERR" "Route handlers must use requireAuth" "the pair rule fires through the symlink too"

# Preflight: seven checks, each reported with its own verdict.
PF="$SCRATCH/pf"
mkdir -p "$PF/.specswarm/features/001-x"
git -C "$PF" init -q
PF_PLAN="$PF/.specswarm/features/001-x/plan.md"
printf '# Plan\nBuild the cart. Test with fixtures.\n' > "$PF_PLAN"
PF_JSON=$(cd "$PF" && bash "$PLUGIN_DIR/lib/preflight/run.sh" --json "$PF_PLAN" 2>/dev/null)
PF_TEXT=$(cd "$PF" && bash "$PLUGIN_DIR/lib/preflight/run.sh" --quiet "$PF_PLAN" 2>/dev/null)
PF_WRONG=""
PF_SEEN=""
for name in version-currency memory-coverage spec-section-existence grep-word-boundary heading-fidelity assumptions-provenance ground-truth-bias; do
  first=$(cd "$PF" && bash "$PLUGIN_DIR/lib/preflight/checks/$name.sh" "$PF_PLAN" 2>&1 | head -1)
  alone=$(printf '%s' "$first" | awk '{print $1}')
  said=$(printf '%s' "$first" | sed -E 's/^[A-Z]+[[:space:]]+[a-z-]+:[[:space:]]*//')
  inrun=$(printf '%s' "$PF_JSON" | jq -r --arg n "$name" '.checks[$n].status // "missing"' 2>/dev/null)
  PF_SEEN="$PF_SEEN $alone"
  [ "$alone" = "$inrun" ] || PF_WRONG="$PF_WRONG $name(alone=$alone,in-run=$inrun)"
  case "$(printf '%s\n' "$PF_TEXT" | grep -F -- "$name")" in
    *"$said"*) ;;
    *) PF_WRONG="$PF_WRONG $name(summary-line)" ;;
  esac
done
eq "$PF_WRONG" "" "preflight reports each of its seven checks with that check's own verdict and summary"
case "$PF_SEEN" in
  *PASS*WARN*|*WARN*PASS*) ok "…and the sample plan gives mixed verdicts, so a mix-up would show" ;;
  *) bad "the sample plan no longer gives mixed verdicts ($PF_SEEN), so the check above proves nothing" ;;
esac

# Memory files counted per kind.
MEMR="$SCRATCH/memrepo"
mkdir -p "$MEMR/.specswarm" "$MEMR/notes"
git -C "$MEMR" init -q
printf '# References\n\n## Memory directories\n\n- path: %s\n' "$MEMR/notes" > "$MEMR/.specswarm/references.md"
for n in feedback_a feedback_b project_c reference_d; do echo "# $n" > "$MEMR/notes/$n.md"; done
COUNTS=$(cd "$MEMR" && libcall references-loader.sh ss_memory_count_by_kind 2>&1)
eq "$COUNTS" "$(printf 'feedback\t2\nproject\t1\nreference\t1\nuser\t0\nintervention\t0\nother\t0')" "memory files are counted per kind"

# Task types that occur three times or more become agent seeds.
cat > "$SCRATCH/seed-tasks.md" <<'EOF'
- [ ] T001 React component for the header
- [ ] T002 React component for the cart
- [ ] T003 React component for the footer
- [ ] T004 Write test for the cart
- [ ] T005 Add test for the header
- [x] T006 Unit test the footer
- [ ] T007 Create table orders
- [ ] T008 Add column to users
EOF
SEEDS=$(libcall agent-generator.sh __ss_detect_task_seeds "$SCRATCH/seed-tasks.md" 2>&1 | cut -d'|' -f1 | sort | tr '\n' ' ')
eq "$SEEDS" "react-component-implementer test-implementer " "task types seen three times become agent seeds, and only those"

# An MCP tool switched on through its environment variable.
OUT=$(cd "$SCRATCH" && MCP_CHROME_DEVTOOLS_ENABLED=1 libcall tool-detector.sh check_mcp_tool chrome-devtools 2>&1 && echo found)
eq "$OUT" "found" "a tool switched on through MCP_<NAME>_ENABLED is found"
OUT=$(cd "$SCRATCH" && MCP_PLAYWRIGHT_ENABLED=1 libcall tool-detector.sh with_fallback chrome-devtools playwright error echo ran 2>&1)
has "$OUT" "Falling back to playwright" "the fallback tool is chosen when only it is available"
has "$OUT" "ran" "…and the command runs"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[J] rule hooks on bash 5.2 and later"
# From bash 5.2 an "&" in the replacement of ${text//find/replacement} means
# "the text that matched" (shopt patsub_replacement, on by default). The
# generator fills its templates that way, so a rule pattern containing "&" was
# written to the hook as garbage and the rule never matched. The opposite end
# from [I]: this one only shows on a NEW bash.
AMP="$SCRATCH/amp"
mkdir -p "$AMP/.specswarm" "$AMP/src"
git -C "$AMP" init -q
cat > "$AMP/.specswarm/constitution.md" <<'EOF'
# Constitution

## Flags are combined in one place
<!-- specswarm-rule: no-pattern -->
<!-- path-glob: src/*.js -->
<!-- bad-pattern: READ&&WRITE -->
<!-- summary: Flags are combined in one place & nowhere else -->
EOF
PATSUB=$(cd "$AMP" && bash -c 'source "$1"
  before=$(shopt -p patsub_replacement 2>/dev/null)
  generate_constitutional_hooks .specswarm/constitution.md .specswarm/hooks/generated >/dev/null 2>&1
  after=$(shopt -p patsub_replacement 2>/dev/null)
  if [ "$before" = "$after" ]; then echo same; else echo "changed: $before -> $after"; fi' _ "$PLUGIN_DIR/lib/constitution-parser.sh")
H_AMP=$(find "$AMP/.specswarm/hooks/generated" -name '*.sh' 2>/dev/null | head -1)
H_TEXT=$(cat "$H_AMP" 2>/dev/null)
has "$H_TEXT" "grep -qE 'READ&&WRITE'" "a rule pattern containing & reaches the hook unchanged"
has "$H_TEXT" "Flags are combined in one place & nowhere else" "…and so does a summary containing &"
hasnt "$H_TEXT" "__BAD_PATTERN__" "…and no placeholder is left in the hook"
printf 'const mode = READ&&WRITE;\n' > "$AMP/src/flags.js"
ERR=$( (cd "$AMP" && bash "$H_AMP" "$AMP/src/flags.js") 2>&1 )
has "$ERR" "Flags are combined in one place" "…and the hook fires on a file that breaks the rule"
eq "$PATSUB" "same" "the generator leaves the caller's shell options as it found them"

if [ "$FAIL" -gt 0 ] && [ -f "$SCRATCH/dispatch.log" ] && { [ -n "${CI:-}" ] || [ -n "${SS_TEST_VERBOSE:-}" ]; }; then
  echo ""
  echo "──── what each dispatch printed (shown because checks failed) ────"
  cat "$SCRATCH/dispatch.log"
fi

echo ""
echo "bash $(bash --version | head -1 | sed 's/.*version \([^ ]*\).*/\1/') on $(uname -s)"
echo "Results: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
if [ "$FAIL" -eq 0 ]; then
  exit 0
else
  exit 1
fi
