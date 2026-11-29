#!/usr/bin/env bash
# SpecSwarm Conduct Dispatcher (v7.18.0; v7.19.4 adds the pilot's later fixes)
#
# Mentor→builder headless dispatch: sends a prompt (stdin) to a headless
# `claude --print` run inside the builder repo, capturing everything for audit.
#
# Extracted from the Custom Cult v3 mentor pilot (2026-06-10 → 2026-08-01,
# ~500 audited dispatches). Every hardening mechanism below exists because a
# real incident demanded it — the WHY comments are the incident record. Do not
# simplify them away without re-reading the failure-modes section of
# commands/conduct.md.
#
# Usage:
#   dispatch.sh <name> [--dir <tree>] [--resume <session_id>] [--timeout <secs>]
#               [--model <m>] [--perm <mode>] [--config <file>] < prompt.md
#
# Config file (default: $PWD/.specswarm/conduct/config, KEY=VALUE):
#   BUILDER_DIR=/abs/path/to/builder/repo   (required unless --dir given)
#   MODEL=opus                              (default opus)
#   PERM_MODE=bypassPermissions             (default bypassPermissions)
#   TIMEOUT=3600                            (default 3600)
#   WATCH_PORTS=3000 3100 3200              (optional; orphan-listener sweep)
#   BUILDER_AUTH=login                      (v7.19.4; login | api-key; default login)
#   REPORT_HEADER=on                        (v7.19.4; on | off; default on)
#   OWNER=                                  (v7.19.4; optional; names the DECISIONS line)
#   REQUIRE_DIR=                            (v7.19.4; 1 = every dispatch must pass --dir)
#   NEVER_BUILD_IN=/abs/tree:/abs/tree2     (v7.19.4; trees no builder may work in)
#
# Output dir: .specswarm/conduct/runs/<ts>-<name>/
#   {prompt.md, output.json, result.md, stderr.log, tree.txt, meta, exit-code}
# The `meta` + `exit-code` files are the watchdog's completion signal.
#
# Exit codes: builder's exit (0 ok), 124 timeout, 2 usage/config/missing tool,
# 3 tree busy.
set -euo pipefail

# ── Portable helpers (v7.19.4) ───────────────────────────────────────────────
# WHY: this script was written on Linux. Stock macOS has no md5sum, and older
# macOS has neither `readlink -f` nor `date -I`. Each helper prefers the GNU
# tool, so on Linux everything (lock-file names included) is byte-identical to
# v7.18, and falls back to what macOS ships.
__realpath() {
  readlink -f "$1" 2>/dev/null && return 0
  if [ -d "$1" ]; then
    ( cd "$1" && pwd -P )
  else
    ( cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$1")" )
  fi
}
__now() { date -Is 2>/dev/null || date +%Y-%m-%dT%H:%M:%S%z; }
__hash8() {
  if command -v md5sum >/dev/null 2>&1; then md5sum | cut -c1-8
  elif command -v md5 >/dev/null 2>&1; then md5 -q | cut -c1-8
  else cksum | cut -d' ' -f1 | cut -c1-8
  fi
}

PLUGIN_DIR="$(cd "$(dirname "$(__realpath "${BASH_SOURCE[0]}")")/../.." && pwd)"
CONDUCT_ROOT="${SS_CONDUCT_ROOT:-$PWD/.specswarm/conduct}"
CONFIG_FILE="${CONDUCT_ROOT}/config"

# Optional notification on terminal states (graceful no-op if lib absent)
# shellcheck disable=SC1091
[ -f "${PLUGIN_DIR}/lib/notify.sh" ] && source "${PLUGIN_DIR}/lib/notify.sh"

NAME="${1:?usage: dispatch.sh <name> [--dir tree] [--resume id] [--timeout secs] [--model m] [--perm mode] < prompt.md}"
shift

__cfg() {
  # __cfg KEY — read a key from the config file (empty if missing).
  # It must never fail. Under `set -e -o pipefail` a grep that finds nothing
  # ended the whole script without a word (v7.19.4 fix): a config that lacked
  # MODEL, PERM_MODE, TIMEOUT or WATCH_PORTS killed the dispatch silently, and
  # a config written by an earlier version lacks every newer key.
  [ -f "$CONFIG_FILE" ] || return 0
  { grep -E "^${1}=" "$CONFIG_FILE" 2>/dev/null || true; } | head -n1 | cut -d= -f2-
}

BUILDER_DIR=""
DIR_FROM_FLAG=""
RESUME=""
TIMEOUT=""
MODEL=""
PERM_MODE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dir)     BUILDER_DIR="$2"; DIR_FROM_FLAG=1; shift 2 ;;
    --resume)  RESUME="$2";      shift 2 ;;
    --timeout) TIMEOUT="$2";     shift 2 ;;
    --model)   MODEL="$2";       shift 2 ;;
    --perm)    PERM_MODE="$2";   shift 2 ;;
    --config)  CONFIG_FILE="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

# Flag > config > default. MODEL is PINNED to opus by default so the headless
# builder never inherits a session's roaming /model default (a session-only
# model alias was inaccessible headless in the pilot, 2026-06). PERM_MODE
# defaults to bypassPermissions: builders need git commit/branch/push + package
# managers + db headlessly; acceptEdits only covers file writes (gated git).
BUILDER_DIR="${BUILDER_DIR:-$(__cfg BUILDER_DIR)}"
MODEL="${MODEL:-$(__cfg MODEL)}";         MODEL="${MODEL:-opus}"
PERM_MODE="${PERM_MODE:-$(__cfg PERM_MODE)}"; PERM_MODE="${PERM_MODE:-bypassPermissions}"
TIMEOUT="${TIMEOUT:-$(__cfg TIMEOUT)}";   TIMEOUT="${TIMEOUT:-3600}"
WATCH_PORTS="$(__cfg WATCH_PORTS)"
BUILDER_AUTH="$(__cfg BUILDER_AUTH)";     BUILDER_AUTH="${BUILDER_AUTH:-login}"
REPORT_HEADER="$(__cfg REPORT_HEADER)";   REPORT_HEADER="${REPORT_HEADER:-on}"
OWNER="$(__cfg OWNER)"
REQUIRE_DIR="$(__cfg REQUIRE_DIR)"
NEVER_BUILD_IN="$(__cfg NEVER_BUILD_IN)"

case "$BUILDER_AUTH" in
  login|api-key) ;;
  *) echo "ERROR: BUILDER_AUTH in ${CONFIG_FILE} must be 'login' or 'api-key' (got '${BUILDER_AUTH}')" >&2; exit 2 ;;
esac

# ── Required tools (v7.19.4) ─────────────────────────────────────────────────
# WHY: without flock (stock macOS has none) the lock test below failed with
# "command not found", which the script read as "the lock is taken": every
# dispatch ended "ERROR: tree busy", exit 3, about a lock nobody held. Say what
# is missing and how to get it, before anything is written.
MISSING_TOOLS=""
for __tool in claude python3 flock; do
  command -v "$__tool" >/dev/null 2>&1 || MISSING_TOOLS="${MISSING_TOOLS}${MISSING_TOOLS:+, }${__tool}"
done
if [ -n "$MISSING_TOOLS" ]; then
  echo "ERROR: /ss:conduct cannot start a builder on this machine. Not found on PATH: ${MISSING_TOOLS}." >&2
  case ", ${MISSING_TOOLS}," in
    *", flock,"*)
      echo "  flock holds the per-tree lock (one builder per tree). Nothing was started." >&2
      echo "    macOS:          brew install flock" >&2
      echo "    Debian/Ubuntu:  sudo apt install util-linux" >&2
      ;;
  esac
  case ", ${MISSING_TOOLS}," in
    *", claude,"*) echo "  claude is the Claude Code command line; the builder is a headless \`claude --print\` run." >&2 ;;
  esac
  case ", ${MISSING_TOOLS}," in
    *", python3,"*) echo "  python3 reads the builder's JSON output and writes result.md." >&2 ;;
  esac
  exit 2
fi

# ── Which tree (v7.19.4 adds REQUIRE_DIR and NEVER_BUILD_IN) ─────────────────
# WHY (pilot, 2026-09-20): the default tree was also the tree a running dev
# server served. Two dispatches went out without --dir, locked that tree, and
# changed what the server showed mid-run. Projects with parallel lanes can now
# make the mistake impossible: REQUIRE_DIR=1 refuses any dispatch that does not
# name its tree, and NEVER_BUILD_IN lists trees no builder may work in. Both are
# off unless the config sets them.
if [ "$REQUIRE_DIR" = "1" ] && [ -z "$DIR_FROM_FLAG" ]; then
  echo "ERROR: --dir <tree> is required for every dispatch here (REQUIRE_DIR=1 in ${CONFIG_FILE}). Name the tree this builder may work in." >&2
  exit 2
fi
if [ -z "$BUILDER_DIR" ]; then
  echo "ERROR: no builder dir — pass --dir or set BUILDER_DIR in ${CONFIG_FILE} (run /ss:mentor-init)" >&2
  exit 2
fi
# --dir sanity: must be an existing git tree (plain repo or worktree — .git may
# be a dir or a file).
if [ ! -d "$BUILDER_DIR" ] || [ ! -e "$BUILDER_DIR/.git" ]; then
  echo "ERROR: builder dir '$BUILDER_DIR' is not an existing git tree" >&2
  exit 2
fi
BUILDER_DIR="$(__realpath "$BUILDER_DIR")"
if [ -n "$NEVER_BUILD_IN" ]; then
  __old_ifs="$IFS"
  IFS=":"
  for __tree in $NEVER_BUILD_IN; do
    IFS="$__old_ifs"
    [ -n "$__tree" ] && [ -d "$__tree" ] || continue
    if [ "$(__realpath "$__tree")" = "$BUILDER_DIR" ]; then
      echo "ERROR: '$BUILDER_DIR' is listed in NEVER_BUILD_IN (${CONFIG_FILE}): no builder may work in that tree. Dispatch into another tree with --dir." >&2
      exit 2
    fi
  done
  IFS="$__old_ifs"
fi

# ── Per-tree lock (one builder per tree, mechanically enforced) ──────────────
# WHY: two builders in one tree race each other's git state. The pilot's AM10f
# incident: a zombie builder's `git stash -u … stash pop` wiped the tree out
# from under the next dispatch mid-review. flock makes the standing rule
# structural: a second dispatch into the SAME tree fails fast, naming the holder.
LOCK_DIR="${CONDUCT_ROOT}/locks"
mkdir -p "$LOCK_DIR"
LOCK_FILE="${LOCK_DIR}/$(basename "$BUILDER_DIR")-$(printf '%s' "$BUILDER_DIR" | __hash8).lock"
exec 9>>"$LOCK_FILE"
if ! flock -n 9; then
  echo "ERROR: tree busy — another dispatch holds ${LOCK_FILE}:" >&2
  cat "$LOCK_FILE" >&2 || true
  exit 3
fi
# We own the lock: record the holder (truncate via a fresh write; fd 9 stays the lock).
printf 'tree=%s name=%s pid=%s started=%s\n' "$BUILDER_DIR" "$NAME" "$$" "$(__now)" > "$LOCK_FILE"

TS=$(date +%Y%m%d-%H%M%S)
RUN_DIR="${CONDUCT_ROOT}/runs/${TS}-${NAME}"
mkdir -p "$RUN_DIR"
cat > "$RUN_DIR/prompt.md"   # prompt arrives on stdin

# ── Report header (v7.19.4) ──────────────────────────────────────────────────
# WHY (pilot, 2026-09-27): reports arrived in whatever shape the builder chose,
# so the mentor read all of every report to find the five facts it needed. A
# fixed header, appended to every prompt by the script instead of remembered by
# the prompt's author, held in 205 of 210 later runs. The mentor reads the eight
# lines first and opens the rest only on a red or a doubt. REPORT_HEADER=off
# turns it off.
if [ "$REPORT_HEADER" != "off" ]; then
  OWNER_LABEL="$(printf '%s' "${OWNER:-the owner}" | tr -cd 'A-Za-z0-9 ._-' | tr '[:lower:]' '[:upper:]')"
  [ -n "$OWNER_LABEL" ] || OWNER_LABEL="THE OWNER"
  sed "s/__OWNER__/${OWNER_LABEL}/" >> "$RUN_DIR/prompt.md" <<'REPORT_FORMAT'

▼▼▼REPORT FORMAT (appended by the conduct dispatcher. It applies to your final message, which is saved as result.md. These eight lines come before anything else.)
Line 1: `VERDICT: ok|partial|blocked` then at most 12 words on what changed.
Line 2: `TIP: <short sha> on <branch>` (add `BASE: <short sha>` if you branched).
Line 3: `GATES:` every check you ran, each as `<name> <exit code or pass/fail counts>`, joined by ` · ` (or `none run`).
Line 4: `FILES: <n> changed (+<ins>/-<del>)` from `git diff --stat` against the base.
Line 5: `DEVIATIONS:` then at most 5 one-line bullets, only where you departed from the brief (or `none`).
Line 6: `DECISIONS FOR __OWNER__:` then at most 3 one-line bullets, each a question only that person can answer, with your recommendation (or `none`).
Line 7: `REDS:` for every check that is not green, one line: the file or test, the first line of the failure, and whether it fails when run alone (or `none`).
Line 8: `RESIDUE:` anything you left behind outside git: running servers, containers, database rows, temp files (or `none`).
Then a blank line, then the full report as you would otherwise write it. End with `DISPATCH_RESULT: ok|partial|blocked`.
▲▲▲END REPORT FORMAT
REPORT_FORMAT
fi

printf 'builder_dir: %s\n' "$BUILDER_DIR" > "$RUN_DIR/tree.txt"
{
  printf 'name=%s\n'       "$NAME"
  printf 'tree=%s\n'       "$BUILDER_DIR"
  printf 'model=%s\n'      "$MODEL"
  printf 'perm_mode=%s\n'  "$PERM_MODE"
  printf 'timeout=%s\n'    "$TIMEOUT"
  printf 'started_at=%s\n' "$(__now)"
} > "$RUN_DIR/meta"

ARGS=(--print --output-format json --model "$MODEL")
[ -n "$RESUME" ]    && ARGS+=(--resume "$RESUME")
[ -n "$PERM_MODE" ] && ARGS+=(--permission-mode "$PERM_MODE")

# ── Tell the builder who it is (v7.19.4) ─────────────────────────────────────
# WHY (pilot, 2026-08-30): the lock file names this dispatcher's pid. A builder
# whose brief mentioned the tree lock read that file, concluded "another run is
# live", and STOOD DOWN as a verifier: three dead dispatches, zero commits. The
# conduct rule "never dispatch into a busy tree" was turned against the very
# run it belonged to. The text is the same for every run in a tree ON PURPOSE:
# an appended system prompt was not refreshed when a session was resumed (seen
# on Claude Code 2.1), so nothing that changes per run (name, pid, run dir) may
# live in it. Those go in the environment, which is fresh on every run.
ARGS+=(--append-system-prompt "ROLE: you are the HEADLESS BUILDER started by the SpecSwarm conduct dispatcher. The lock file for this tree under ${LOCK_DIR} is held by YOUR OWN dispatcher: it is not a rival run. Never stand down, never verify instead of building, never dispatch another builder. Execute the brief you were given in this tree and end with a DISPATCH_RESULT line.")
export SS_CONDUCT_ROLE=builder SS_CONDUCT_NAME="$NAME" SS_CONDUCT_RUN_DIR="$RUN_DIR"

# ── Builder authentication (v7.19.4) ─────────────────────────────────────────
# WHY (pilot, 2026-08-13): the launching shell had sourced the app's .env,
# which exports ANTHROPIC_API_KEY. `claude --print` uses a key from the
# environment without asking, so an hour of opus was billed to the API account
# instead of the logged-in subscription, and nothing in the output said so.
# Default (BUILDER_AUTH=login): the builder authenticates the way an
# interactive `claude` on this machine does and never inherits a key from the
# shell, and this script SAYS SO whenever it withholds one. If the key is how
# you authenticate, set BUILDER_AUTH=api-key in the config.
AUTH_WITHHELD=""
if [ "$BUILDER_AUTH" = "login" ]; then
  [ -n "${ANTHROPIC_API_KEY:-}" ]    && AUTH_WITHHELD="ANTHROPIC_API_KEY"
  [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ] && AUTH_WITHHELD="${AUTH_WITHHELD}${AUTH_WITHHELD:+ and }ANTHROPIC_AUTH_TOKEN"
  if [ -n "$AUTH_WITHHELD" ]; then
    echo "auth: ${AUTH_WITHHELD} is set in this shell and was NOT passed to the builder (BUILDER_AUTH=login). The builder uses this machine's Claude Code login."
    echo "      If the key is how you authenticate, set BUILDER_AUTH=api-key in ${CONFIG_FILE}."
    printf 'auth_withheld=%s\n' "$AUTH_WITHHELD" >> "$RUN_DIR/meta"
  fi
  unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
fi

cd "$BUILDER_DIR"
set +e
# Run the builder as its own PROCESS-GROUP leader (set -m) so a timeout can
# reap the WHOLE tree. WHY: `timeout --signal=TERM claude` only signals the
# claude process itself; in the pilot its node children survived a timeout and
# kept mutating the repo for ~20 more minutes, racing the next dispatch on the
# same tree. Group-kill closes that hole.
set -m
claude "${ARGS[@]}" \
  < "$RUN_DIR/prompt.md" > "$RUN_DIR/output.json" 2> "$RUN_DIR/stderr.log" &
BUILDER_PID=$!
set +m
WAITED=0
while kill -0 "$BUILDER_PID" 2>/dev/null && [ "$WAITED" -lt "$TIMEOUT" ]; do
  sleep "${SS_CONDUCT_POLL_SECONDS:-5}"
  WAITED=$((WAITED + ${SS_CONDUCT_POLL_SECONDS:-5}))
done
if kill -0 "$BUILDER_PID" 2>/dev/null; then
  echo "timeout after ${TIMEOUT}s — TERM then KILL to process group $BUILDER_PID" >> "$RUN_DIR/stderr.log"
  kill -TERM -- "-$BUILDER_PID" 2>/dev/null
  sleep "${SS_CONDUCT_KILL_GRACE_SECONDS:-20}"
  kill -KILL -- "-$BUILDER_PID" 2>/dev/null
  EXIT=124
else
  wait "$BUILDER_PID"
  EXIT=$?
fi

# ── Survivor sweep ───────────────────────────────────────────────────────────
# Warn about any process still running with CWD inside THIS builder tree
# (claude children that escaped the group by making their own session — never
# auto-kill; the invoking mentor session itself would match a broad pkill).
# Exclude this script's own ancestor chain (the invoking shell quotes claude/
# dispatch paths in its cmdline and would false-positive). Escaped zombies are
# never our ancestors. Linux-only (/proc walk); skipped elsewhere.
# The scan lives in a function (v7.19.4). Written inline as `SURVIVORS=$(for …
# case … esac … done)`, the whole script failed to PARSE under bash 3.2, which
# is the bash every Mac ships: a `case` pattern's `)` inside `$( … )` ends the
# substitution there. So /ss:conduct never started on a stock Mac.
__survivors() {
  local p pid cwd_path
  for p in /proc/[0-9]*; do
    pid="${p#/proc/}"
    case "$ANCESTORS" in *" $pid "*) continue ;; esac
    cwd_path=$(readlink -f "$p/cwd" 2>/dev/null) || cwd_path=""
    case "$cwd_path" in
      "$BUILDER_DIR"*)
        # Only builder-shaped processes (headless claude + its node/tsx/vitest
        # children) — the mentor session's own shells also sit in this cwd and
        # must not trip the warning.
        grep -qaE 'claude.*(--print|[^-]-p)|vitest|tsx|node' "$p/cmdline" 2>/dev/null && echo "$pid"
        ;;
    esac
  done
  return 0
}
SURVIVORS=""
if [ -d /proc ]; then
  ANCESTORS=" $$ "
  _p=$$
  while [ "$_p" -gt 1 ]; do
    _p=$(awk '{print $4}' "/proc/$_p/stat" 2>/dev/null) || break
    [ -n "$_p" ] || break
    ANCESTORS="${ANCESTORS}${_p} "
  done
  SURVIVORS=$(__survivors)
  if [ -n "$SURVIVORS" ]; then
    echo "WARNING: processes still alive with CWD in builder tree: $SURVIVORS" | tee -a "$RUN_DIR/stderr.log"
    # shellcheck disable=SC2086
    ps -o pid,ppid,etime,cmd -p $SURVIVORS 2>/dev/null | tee -a "$RUN_DIR/stderr.log"
  fi
fi

# ── Orphan-listener sweep (v7.18.0) ──────────────────────────────────────────
# WHY: timeout-killed builders orphan their e2e webservers; the pilot found
# live listeners squatting test ports after 3 consecutive gate-phase timeouts,
# poisoning the next e2e run. Warn (never auto-kill — the port may be the
# user's own dev server).
if [ -n "$WATCH_PORTS" ]; then
  for port in $WATCH_PORTS; do
    LISTENER=""
    if command -v ss >/dev/null 2>&1; then
      LISTENER=$(ss -tlnp 2>/dev/null | grep -E ":${port}[[:space:]]" || true)
    elif command -v lsof >/dev/null 2>&1; then
      LISTENER=$(lsof -iTCP:"$port" -sTCP:LISTEN 2>/dev/null | tail -n +2 || true)
    fi
    if [ -n "$LISTENER" ]; then
      echo "WARNING: listener still on port ${port} after run:" | tee -a "$RUN_DIR/stderr.log"
      echo "$LISTENER" | tee -a "$RUN_DIR/stderr.log"
    fi
  done
fi
set -e

# ── Report extraction + the run's own cost (v7.19.4) ─────────────────────────
# WHY: `total_cost_usd` in the builder's output is the total for the SESSION.
# For a resumed session that includes every earlier run, so the old
# "cost_usd:" line overstated every resumed run, by the cost of all the runs
# before it. cost_usd still prints the number it always printed;
# a resumed run now also prints this_run_usd, the difference from the last
# total recorded for the same session under runs/.
python3 - "$RUN_DIR" "${RESUME:+resumed}" "$AUTH_WITHHELD" "$CONFIG_FILE" <<'PYEOF'
import json, sys, os
run, resumed, withheld, config = sys.argv[1], sys.argv[2] == "resumed", sys.argv[3], sys.argv[4]


def previous_session_total(run_dir, session_id):
    runs_dir = os.path.dirname(os.path.normpath(run_dir))
    me = os.path.basename(os.path.normpath(run_dir))
    try:
        names = sorted((n for n in os.listdir(runs_dir) if n < me), reverse=True)
    except OSError:
        return None
    for n in names[:4000]:
        try:
            with open(os.path.join(runs_dir, n, "output.json"), "rb") as f:
                blob = f.read()
        except OSError:
            continue
        if session_id.encode() not in blob:
            continue
        try:
            d = json.loads(blob.decode("utf-8", "replace"))
        except ValueError:
            continue
        if isinstance(d, dict) and d.get("session_id") == session_id and isinstance(d.get("total_cost_usd"), (int, float)):
            return float(d["total_cost_usd"])
    return None


try:
    d = json.load(open(os.path.join(run, "output.json")))
    text = d.get("result", "") or ""
    with open(os.path.join(run, "result.md"), "w") as f:
        f.write(text)
    session = d.get("session_id")
    total = d.get("total_cost_usd", 0) or 0
    line = "turns: %s | cost_usd: %s" % (d.get("num_turns"), round(total, 4))
    if resumed and session:
        prev = previous_session_total(run, session)
        if prev is not None and total >= prev:
            line += " | this_run_usd: %s" % round(total - prev, 4)
            line += "\n       (cost_usd is the total for the resumed session; this_run_usd is this dispatch alone)"
        else:
            line += "\n       (resumed session: cost_usd is the session total; no earlier run of it was found under runs/, so this dispatch's own cost is unknown)"
    print("session_id:", session)
    print(line)
    print("is_error:", d.get("is_error"))
    low = text.lower()
    # a builder that could not authenticate never reaches the model, so it costs nothing
    if withheld and d.get("is_error") and not total and ("not logged in" in low or "/login" in low or "invalid api key" in low):
        print("hint: the builder could not authenticate, and %s was withheld from it. If that key is how you" % withheld)
        print("      authenticate, set BUILDER_AUTH=api-key in %s and dispatch again." % config)
except Exception as e:
    print("parse-error:", e)
PYEOF

# Watchdog completion signal — written LAST so exit-code's existence means
# "run fully finalized" (result.md already extracted).
printf 'finished_at=%s\n' "$(__now)" >> "$RUN_DIR/meta"
echo "$EXIT" > "$RUN_DIR/exit-code"

if declare -f ss_notify >/dev/null 2>&1; then
  if [ "$EXIT" -eq 0 ] && [ -s "$RUN_DIR/result.md" ]; then
    ss_notify success "SpecSwarm conduct: ${NAME}" "builder run completed — verify before trusting (run: ${RUN_DIR##*/})" || true
  else
    ss_notify urgent "SpecSwarm conduct: ${NAME}" "builder run ended abnormally (exit ${EXIT}) — check the tree for uncommitted work" || true
  fi
fi

echo "exit: $EXIT"
echo "run_dir: $RUN_DIR"
exit "$EXIT"
