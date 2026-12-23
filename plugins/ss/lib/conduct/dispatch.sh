#!/usr/bin/env bash
# SpecSwarm Conduct Dispatcher (v7.18.0; v7.19.4 adds the pilot's later fixes;
# v7.21.0 adds the loop around the builder: see "The loop" below)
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
#   dispatch.sh <name> [--dir <tree>] [--resume <session_id> [--resume-anyway]]
#               [--timeout <secs>] [--model <m>] [--perm <mode>] [--config <file>]
#               [--no-review] [--review-model <m>] [--full-profile] < prompt.md
#
# The loop (v7.21.0). In the pilot, a rule kept in this script held and a rule
# kept in prose faded (the report header: 205 of 210 runs; "have a fresh reader
# check the builder's work": 0 calls in two months). So the rules moved in here:
#   1. RESUME GUARD   --resume is refused (exit 4, nothing started) when that
#                     session carries more than RESUME_MAX_CONTEXT tokens.
#                     --resume-anyway overrides and is logged.
#   2. LEAN BUILDER   with LEAN=on the builder runs without the user's plugins
#                     and MCP servers and without the mentor directory's own
#                     CLAUDE.md. --full-profile turns this off for one run.
#                     (v7.22.0: a mentor CLAUDE.md that loads the owner's words
#                     is kept out of every builder, whatever LEAN says.)
#   3. STANDING RULES lib/conduct/standing-rules.md rides on every brief.
#   4. POST-RUN       FACTS measured from git, a fresh read-only REVIEWER on the
#                     run's diff, every DECISIONS FOR <owner> line filed in
#                     process/DECISIONS.md, and one DISPATCHER block at the top
#                     of result.md. --no-review skips the reviewer for one run.
#   5. STATUS.md      in the mentor directory, rewritten at the start and end of
#                     every run: what is running, the last runs, what waits.
# All of it is additive. If lib/conduct/loop.py is missing or fails, the run
# still finishes and the builder's report is extracted as in v7.19.4: there are
# then no facts, no review and no filed questions, and the output says so.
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
#   REVIEW=on                               (v7.21.0; on | off; default on)
#   REVIEW_MODEL=sonnet  REVIEW_TIMEOUT=600  REVIEW_MAX_USD=3
#   RESUME_MAX_CONTEXT=400000               (v7.21.0; tokens; 0 = no guard)
#   LEAN=on                                 (v7.21.0; on | off; a config without the key means off)
#   EXCLUDE_CLAUDE_MD=/abs/CLAUDE.md:/abs/other/CLAUDE.md   (v7.21.0; with LEAN=on)
#   STANDING_RULES=on                       (v7.21.0; on | off; default on)
#   QUEUE=on                                (v7.21.0; on | off; the decision queue)
#   STATUS=on                               (v7.21.0; on | off; STATUS.md)
#   MAIN_BRANCH=                            (v7.21.0; when it is not origin's default branch)
#   TEST_WAIT_MAX=0  TEST_RUN_RE=           (v7.21.0; see "the time limit stands still")
#   BUSY_RE=  STATUS_SERVICES=              (v7.21.0; what STATUS.md counts as running)
# A value that makes no sense never stops a dispatch: it is reported and the
# default is used.
#
# Output dir: .specswarm/conduct/runs/<ts>-<name>/
#   {prompt.md, output.json, result.md, stderr.log, tree.txt, meta, exit-code}
#   v7.21.0 adds {brief.md, prerun.json, builder-settings.json, result.builder.md,
#   dispatcher-block.md, review.md, review/, summary.json, dispatcher.log}.
#   result.md opens with the DISPATCHER block, then the builder's report unchanged.
# The `meta` + `exit-code` files are the watchdog's completion signal.
#
# Exit codes: builder's exit (0 ok), 124 timeout, 2 usage/config/missing tool,
# 3 tree busy, 4 resume refused (the session is too large; nothing was started).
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
LIB="${PLUGIN_DIR}/lib/conduct"
LOOP="${LIB}/loop.py"
# The mentor directory: the folder that holds .specswarm/conduct.
__conduct_parent="$(dirname "$CONDUCT_ROOT")"
if [ "$(basename "$__conduct_parent")" = ".specswarm" ]; then MENTOR_DIR="$(dirname "$__conduct_parent")"; else MENTOR_DIR="$__conduct_parent"; fi

# Optional notification on terminal states (graceful no-op if lib absent)
# shellcheck disable=SC1091
[ -f "${PLUGIN_DIR}/lib/notify.sh" ] && source "${PLUGIN_DIR}/lib/notify.sh"

NAME="${1:?usage: dispatch.sh <name> [--dir tree] [--resume id [--resume-anyway]] [--timeout secs] [--model m] [--perm mode] [--no-review] [--full-profile] < prompt.md}"
shift

__cfg() {
  # __cfg KEY — read a key from the config file (empty if missing).
  # It must never fail. Under `set -e -o pipefail` a grep that finds nothing
  # ended the whole script without a word (v7.19.4 fix): a config that lacked
  # MODEL, PERM_MODE, TIMEOUT or WATCH_PORTS killed the dispatch silently, and
  # a config written by an earlier version lacks every newer key.
  [ -f "$CONFIG_FILE" ] || return 0
  { grep -a -E "^${1}=" "$CONFIG_FILE" 2>/dev/null || true; } | head -n1 | cut -d= -f2-
}

BUILDER_DIR=""
DIR_FROM_FLAG=""
RESUME=""
RESUME_ANYWAY=""
REVIEW_THIS=""
REVIEW_MODEL_FLAG=""
FULL_PROFILE=""
TIMEOUT=""
MODEL=""
PERM_MODE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dir)     BUILDER_DIR="$2"; DIR_FROM_FLAG=1; shift 2 ;;
    --resume)  RESUME="$2";      shift 2 ;;
    --resume-anyway) RESUME_ANYWAY=1; shift ;;
    --timeout) TIMEOUT="$2";     shift 2 ;;
    --model)   MODEL="$2";       shift 2 ;;
    --perm)    PERM_MODE="$2";   shift 2 ;;
    --config)  CONFIG_FILE="$2"; shift 2 ;;
    --no-review)    REVIEW_THIS=skip;       shift ;;
    --review-model) REVIEW_MODEL_FLAG="$2"; shift 2 ;;
    --full-profile) FULL_PROFILE=1;         shift ;;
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

# ── The loop's switches (v7.21.0) ────────────────────────────────────────────
# WHY the two helpers: a mistake in the config must never stop a dispatch. In
# the pilot a typo in a switch file would have ended every run before it began,
# so a value that makes no sense is reported and the default stands.
__switch() { # __switch KEY default → prints on|off
  local raw v
  raw="$(__cfg "$1")"
  v="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  case "$v" in
    on|off) printf '%s' "$v" ;;
    "")     printf '%s' "$2" ;;
    *)      echo "config: $1='${raw}' is neither on nor off; using $2" >&2; printf '%s' "$2" ;;
  esac
}
__number() { # __number KEY default → prints a whole number
  local raw
  raw="$(__cfg "$1" | tr -d '[:space:]')"
  case "$raw" in
    "") printf '%s' "$2" ;;
    *[!0-9]*) echo "config: $1='${raw}' is not a whole number; using $2" >&2; printf '%s' "$2" ;;
    *) printf '%s' "$((10#$raw))" ;;   # "0900" is nine hundred, not a broken octal number
  esac
}
REVIEW="$(__switch REVIEW on)"
QUEUE="$(__switch QUEUE on)"
STATUS="$(__switch STATUS on)"
STANDING_RULES="$(__switch STANDING_RULES on)"
# LEAN: a config written before v7.21.0 has no LEAN line, and its builders have
# always loaded the user's plugins and MCP servers. Taking those away on an
# update could break a builder that uses one, so a config WITHOUT the key means
# off, and the dispatcher says what that means on every run. New mentor
# directories get LEAN=on from the template.
LEAN_SET=""
[ -f "$CONFIG_FILE" ] && grep -a -qE '^LEAN=' "$CONFIG_FILE" 2>/dev/null && LEAN_SET=1
LEAN="$(__switch LEAN off)"
[ -n "$FULL_PROFILE" ] && LEAN=off
REVIEW_MODEL="${REVIEW_MODEL_FLAG:-$(__cfg REVIEW_MODEL)}"; REVIEW_MODEL="${REVIEW_MODEL:-sonnet}"
REVIEW_TIMEOUT="$(__number REVIEW_TIMEOUT 600)"
REVIEW_MAX_USD="$(__cfg REVIEW_MAX_USD)"
case "$REVIEW_MAX_USD" in
  ""|*[!0-9.]*|*.*.*|.) REVIEW_MAX_USD=3 ;;
esac
RESUME_MAX_CONTEXT="$(__number RESUME_MAX_CONTEXT 400000)"
TEST_WAIT_MAX="$(__number TEST_WAIT_MAX 0)"
TEST_RUN_RE="$(__cfg TEST_RUN_RE)"
MAIN_BRANCH="$(__cfg MAIN_BRANCH)"
BUSY_RE="$(__cfg BUSY_RE)"
STATUS_SERVICES="$(__cfg STATUS_SERVICES)"
EXCLUDE_CLAUDE_MD="$(__cfg EXCLUDE_CLAUDE_MD)"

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

# ── Resume guard (v7.21.0) ───────────────────────────────────────────────────
# WHY: a builder session carries its whole history on every turn. In the pilot,
# above 400K tokens a turn cost about twice as much and ran slower, 31 of 33
# dispatches in one week were resumes at a median of 571K, and one session ran
# 27 dispatches across unrelated slices. "A fresh builder per slice" was prose
# and lapsed; this is the same rule as a check. A refusal is exit 4 with nothing
# started and no run folder. It runs under the tree lock, so a busy tree is
# still exit 3 whatever else is wrong with the request. If the check itself
# cannot run, the resume is allowed.
if [ -n "$RESUME" ] && [ "$RESUME_MAX_CONTEXT" -gt 0 ]; then
  GUARD_RC=0
  if [ -f "$LOOP" ]; then
    set +e
    if [ -n "$RESUME_ANYWAY" ]; then
      python3 "$LOOP" resume-check --session="$RESUME" --max="$RESUME_MAX_CONTEXT" --name="$NAME" --root="$CONDUCT_ROOT" --override
    else
      python3 "$LOOP" resume-check --session="$RESUME" --max="$RESUME_MAX_CONTEXT" --name="$NAME" --root="$CONDUCT_ROOT"
    fi
    GUARD_RC=$?
    set -e
  else
    GUARD_RC=127
  fi
  if [ "$GUARD_RC" -eq 4 ]; then exit 4; fi
  if [ "$GUARD_RC" -ne 0 ]; then echo "resume check could not run (exit $GUARD_RC); allowing the resume" >&2; fi
fi

TS=$(date +%Y%m%d-%H%M%S)
RUN_DIR="${CONDUCT_ROOT}/runs/${TS}-${NAME}"
# We own the lock: record the holder (truncate via a fresh write; fd 9 stays the lock).
# run=<dir> (v7.21.0, last field) lets STATUS.md tell a finished run from a live
# one without ever touching the lock.
printf 'tree=%s name=%s pid=%s started=%s run=%s\n' "$BUILDER_DIR" "$NAME" "$$" "$(__now)" "$RUN_DIR" > "$LOCK_FILE"

mkdir -p "$RUN_DIR"
cat > "$RUN_DIR/prompt.md"   # prompt arrives on stdin
cp "$RUN_DIR/prompt.md" "$RUN_DIR/brief.md" 2>/dev/null || true   # the brief as the mentor wrote it; the reviewer reads this

# The owner's name as the report header and the standing rules print it.
OWNER_LABEL="$(printf '%s' "${OWNER:-the owner}" | tr -cd 'A-Za-z0-9 ._-' | tr '[:lower:]' '[:upper:]')"
[ -n "$OWNER_LABEL" ] || OWNER_LABEL="THE OWNER"

# The arguments every call of the helper carries.
LOOP_COMMON=(--owner="$OWNER" --main="$MAIN_BRANCH")

# ── Standing rules (v7.21.0) ─────────────────────────────────────────────────
# WHY: "never push main unless ordered", "what belongs under DECISIONS", "leave
# what is not yours alone" lived in a process document that no builder and no
# mentor session had opened in 30 days. They ride on every brief now. A file
# named standing-rules.md beside the config replaces the plugin's own text.
# STANDING_RULES=off sends the brief without them.
if [ "$STANDING_RULES" = "on" ]; then
  RULES_FILE="${CONDUCT_ROOT}/standing-rules.md"
  [ -f "$RULES_FILE" ] || RULES_FILE="${LIB}/standing-rules.md"
  if [ -f "$RULES_FILE" ]; then
    if [ "$REVIEW" = "on" ] && [ "$REVIEW_THIS" != "skip" ]; then __keep='\[review\]'; __drop='\[no-review\]'; else __keep='\[no-review\]'; __drop='\[review\]'; fi
    sed -e "/^${__drop}/d" -e "s/^${__keep}//" -e "s/__OWNER__/${OWNER_LABEL}/g" "$RULES_FILE" >> "$RUN_DIR/prompt.md"
  fi
fi
# A session is handed CLAUDE.md from the tree as it stands at launch. A tree
# parked on an older branch therefore gives the builder an old CLAUDE.md
# (measured in the pilot: a tree on a branch from before a rules change did not
# carry the new rules). Tell the builder to read the current one.
MAIN_REF=""
if [ -f "$LOOP" ]; then
  MAIN_REF="$(python3 "$LOOP" main-ref --tree="$BUILDER_DIR" "${LOOP_COMMON[@]}" 2>/dev/null || true)"
fi
if [ -n "$MAIN_REF" ] && [ -f "$BUILDER_DIR/CLAUDE.md" ] \
   && GIT_OPTIONAL_LOCKS=0 git -C "$BUILDER_DIR" cat-file -e "$MAIN_REF:CLAUDE.md" 2>/dev/null \
   && ! GIT_OPTIONAL_LOCKS=0 git -C "$BUILDER_DIR" diff --quiet "$MAIN_REF" -- CLAUDE.md >/dev/null 2>&1; then
  printf '\nNOTE from the conduct dispatcher: the CLAUDE.md you were given at the start is the one in this tree as it was parked, and it differs from the one on %s. Before you write code, read the current one: `git show %s:CLAUDE.md`. If your own branch changes CLAUDE.md on purpose, your branch wins.\n' "$MAIN_REF" "$MAIN_REF" >> "$RUN_DIR/prompt.md"
fi

# ── Report header (v7.19.4) ──────────────────────────────────────────────────
# WHY (pilot, 2026-09-27): reports arrived in whatever shape the builder chose,
# so the mentor read all of every report to find the five facts it needed. A
# fixed header, appended to every prompt by the script instead of remembered by
# the prompt's author, held in 205 of 210 later runs. The mentor reads the eight
# lines first and opens the rest only on a red or a doubt. REPORT_HEADER=off
# turns it off.
if [ "$REPORT_HEADER" != "off" ]; then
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

# ── Before the builder starts (v7.21.0) ──────────────────────────────────────
# Record the tree's state (the post-run facts compare against it) and show this
# run in STATUS.md. Both are safe to fail.
__status() { # __status [extra args…] — rewrite STATUS.md; never fails the run
  [ "$STATUS" = "on" ] && [ -f "$LOOP" ] || return 0
  # shellcheck disable=SC2086
  python3 "$LOOP" status --root="$CONDUCT_ROOT" --quiet --queue="$QUEUE" --busy-re="$BUSY_RE" \
    $(for __svc in $STATUS_SERVICES; do printf -- '--service=%s ' "$__svc"; done) \
    "${LOOP_COMMON[@]}" "$@" >/dev/null 2>>"$RUN_DIR/dispatcher.log" || true
}
if [ -f "$LOOP" ]; then
  python3 "$LOOP" prerun --run-dir="$RUN_DIR" --tree="$BUILDER_DIR" "${LOOP_COMMON[@]}" >/dev/null 2>>"$RUN_DIR/dispatcher.log" || true
fi
__status

ARGS=(--print --output-format json --model "$MODEL")
[ -n "$RESUME" ]    && ARGS+=(--resume "$RESUME")
[ -n "$PERM_MODE" ] && ARGS+=(--permission-mode "$PERM_MODE")

# ── Lean builder (v7.21.0) ───────────────────────────────────────────────────
# WHY: measured in the pilot, a builder was handed 37 plugins and 51 MCP
# servers, some of them connected and able to act outside the repo, while
# running with permissions bypassed. In 145 builder sessions none was ever
# called, yet every turn carried about 10K tokens of plugin listings (60K
# tokens before the brief with the full profile, under 8K lean). With
# LEAN=on a settings layer written for this run switches the user's plugins off
# for the builder only, no MCP server is started, and the mentor directory's own
# CLAUDE.md (it speaks to the mentor) is kept out. The user's own settings still
# load, so effort level and retention are unchanged.
if [ "$LEAN" = "on" ] && [ -f "$LOOP" ]; then
  LEAN_ARGS=()
  if [ -f "$MENTOR_DIR/CLAUDE.md" ]; then LEAN_ARGS+=(--exclude="$(__realpath "$MENTOR_DIR/CLAUDE.md")"); fi
  if [ -n "$EXCLUDE_CLAUDE_MD" ]; then
    __old_ifs="$IFS"
    IFS=":"
    for __md in $EXCLUDE_CLAUDE_MD; do
      IFS="$__old_ifs"
      [ -n "$__md" ] && LEAN_ARGS+=(--exclude="$__md")
    done
    IFS="$__old_ifs"
  fi
  if LEAN_LINE="$(python3 "$LOOP" lean-settings --out="$RUN_DIR/builder-settings.json" ${LEAN_ARGS[@]+"${LEAN_ARGS[@]}"} 2>>"$RUN_DIR/dispatcher.log")"; then
    ARGS+=(--settings "$RUN_DIR/builder-settings.json" --strict-mcp-config)
    printf 'lean=on\n' >> "$RUN_DIR/meta"
    echo "lean: on. ${LEAN_LINE#lean profile: }, no MCP servers. (--full-profile or LEAN=off gives the builder everything.)"
  else
    echo "lean: the settings layer could not be written; this builder runs with the full profile" | tee -a "$RUN_DIR/dispatcher.log"
  fi
else
  # The owner's words (v7.22.0). A mentor directory's CLAUDE.md that loads the
  # owner's words file is never handed to a builder, lean or not, --full-profile
  # or not: those are the owner's conversations with the mentor. (A builder does
  # not follow that import anyway, because the file lies outside its own tree;
  # this takes the header away too and does not depend on that.)
  if [ -f "$LOOP" ] && [ -f "$MENTOR_DIR/CLAUDE.md" ] && grep -q -E 'specswarm:owner-words|^[[:space:]]*@\.specswarm/mentor/owner-words\.md' "$MENTOR_DIR/CLAUDE.md" 2>/dev/null; then
    if python3 "$LOOP" lean-settings --keep-plugins --out="$RUN_DIR/builder-settings.json" --exclude="$(__realpath "$MENTOR_DIR/CLAUDE.md")" >/dev/null 2>>"$RUN_DIR/dispatcher.log"; then
      ARGS+=(--settings "$RUN_DIR/builder-settings.json")
      printf 'owner_words=kept_out\n' >> "$RUN_DIR/meta"
    else
      echo "WARNING: the settings layer that keeps the mentor directory's CLAUDE.md (it loads the owner's words) out of this builder could not be written" | tee -a "$RUN_DIR/dispatcher.log"
    fi
  fi
  if [ -z "$LEAN_SET" ] && [ -z "$FULL_PROFILE" ]; then
    echo "lean: off. This builder loads every plugin and MCP server you have, with the permissions it runs under."
    echo "      Set LEAN=on in ${CONFIG_FILE} to start builders without them (LEAN=off silences this note)."
  fi
fi

# ── Is the tree's stack-law setup still current? (v7.22.0) ───────────────────
# WHY: `/ss:init` writes the stack laws and their checks once. Whether they are
# still current (a law without a check, the owner's words changed, a dependency
# that moved a major version, a newer runner) was looked at only when someone
# remembered to run init again: in the pilot, never. The session-start hook asks
# in the mentor's own folder, where the laws do not live. So the question is
# asked here, of the tree the builder is about to work in, on every dispatch. It
# only reads, it never blocks a dispatch, and it says nothing when all is
# current or the tree has no stack laws.
LAWS_SETUP="${PLUGIN_DIR}/lib/laws/setup.sh"
if [ -f "$BUILDER_DIR/.specswarm/laws.md" ] && [ -f "$LAWS_SETUP" ]; then
  LAWS_NOTE="$(bash "$LAWS_SETUP" check --root "$BUILDER_DIR" --line 2>/dev/null | tr '\n' ' ' | sed -e 's/[[:space:]]*$//' -e 's| Run /ss:init --laws\.$| A builder deals with it: /ss:mentor-init step 4 makes the refresh brief.|' || true)"
  if [ -n "$LAWS_NOTE" ]; then
    echo "laws: ${LAWS_NOTE}"
    printf 'laws_note=%s\n' "$LAWS_NOTE" >> "$RUN_DIR/meta"
  fi
fi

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
# ── The time limit stands still while another tree tests (v7.21.0) ───────────
# WHY (pilot, 2026-12-07): the trees shared one test database, so their briefs
# told builders to take turns testing, but every tree's clock kept running. Four
# builders started together: three hit their time limits with no report, and the
# fourth never got its turn. With TEST_WAIT_MAX set, time does not count while a
# test run is alive in ANOTHER tree this mentor directory dispatches into and
# none is alive in this one, for at most TEST_WAIT_MAX seconds, so a stuck run
# still ends. It is OFF by default (0): it only makes sense where builders are
# told to take turns. It cannot see whether this builder is really waiting or is
# writing code at that moment: such a builder gets the extra time too.
# Needs /proc (Linux) or lsof (macOS) to see where a process runs; without
# either, time simply counts.
TEST_RUN_RE="${TEST_RUN_RE:-vitest run|vitest\.mjs run|playwright test|playwright/test/cli\.js test|jest|pytest|go test|cargo test|rspec|phpunit}"
# The other trees this mentor directory has sent a builder into, one per line. Read again on every
# look, so a tree first dispatched into after this run began is known too. A tree no builder was
# ever sent into is not known here, and its tests do not hold the limit.
__other_trees() {
  local lock t
  for lock in "$LOCK_DIR"/*.lock; do
    [ -f "$lock" ] || continue
    t="$(sed -n '1s/^tree=\(.*\) name=.* pid=[0-9][0-9]* started=.*$/\1/p' "$lock" 2>/dev/null)"
    if [ -n "$t" ] && [ "$t" != "$BUILDER_DIR" ]; then printf '%s\n' "$t"; fi
  done
}
# macOS keeps lsof in /usr/sbin, which is not on every PATH.
LSOF="$(command -v lsof 2>/dev/null || true)"
if [ -z "$LSOF" ] && [ -x /usr/sbin/lsof ]; then LSOF=/usr/sbin/lsof; fi
__proc_comm() {
  if [ -r "/proc/$1/comm" ]; then cat "/proc/$1/comm" 2>/dev/null
  else ps -o comm= -p "$1" 2>/dev/null | sed -e 's|.*/||' -e 's/[[:space:]]*$//'
  fi
}
__proc_args() {
  if [ -r "/proc/$1/cmdline" ]; then tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null
  else ps -o args= -p "$1" 2>/dev/null
  fi
}
__proc_cwd() {
  if [ -d "/proc/$1" ]; then readlink "/proc/$1/cwd" 2>/dev/null
  elif [ -n "$LSOF" ]; then "$LSOF" -a -d cwd -p "$1" -Fn 2>/dev/null | sed -n 's/^n//p' | head -n1
  fi
}
__others_hold_the_test_turn() {
  local pid comm args cwd other elsewhere=1 OTHER_TREES
  OTHER_TREES="$(__other_trees)"
  [ -n "$OTHER_TREES" ] || return 1
  for pid in $(pgrep -f -- "$TEST_RUN_RE" 2>/dev/null); do
    comm="$(__proc_comm "$pid")"
    # A shell or a waiter that only NAMES a test command is not a test run.
    case "$comm" in ""|bash|sh|dash|zsh|timeout|nohup|setsid|tail|grep|pgrep|xargs|tee|claude) continue ;; esac
    args="$(__proc_args "$pid")"
    case "$args" in *dispatch.sh*|claude\ *|*/claude\ *) continue ;; esac
    cwd="$(__proc_cwd "$pid")"
    [ -n "$cwd" ] || continue
    case "$cwd" in "$BUILDER_DIR"|"$BUILDER_DIR"/*) return 1 ;; esac
    while IFS= read -r other; do
      [ -n "$other" ] || continue
      case "$cwd" in "$other"|"$other"/*) elsewhere=0 ;; esac
    done <<EOF_TREES
$OTHER_TREES
EOF_TREES
  done
  return $elsewhere
}
WAITED=0
HELD=0
while kill -0 "$BUILDER_PID" 2>/dev/null && [ "$WAITED" -lt "$TIMEOUT" ]; do
  sleep "${SS_CONDUCT_POLL_SECONDS:-5}"
  if [ "$HELD" -lt "$TEST_WAIT_MAX" ] && __others_hold_the_test_turn; then
    HELD=$((HELD + ${SS_CONDUCT_POLL_SECONDS:-5}))
  else
    WAITED=$((WAITED + ${SS_CONDUCT_POLL_SECONDS:-5}))
  fi
done
[ "$TEST_WAIT_MAX" -gt 0 ] && printf 'held_for_tests=%s\n' "$HELD" >> "$RUN_DIR/meta"
if kill -0 "$BUILDER_PID" 2>/dev/null; then
  if [ "$HELD" -gt 0 ]; then
    echo "timeout after ${TIMEOUT}s (plus ${HELD}s held while another tree's tests ran) — TERM then KILL to process group $BUILDER_PID" >> "$RUN_DIR/stderr.log"
  else
  echo "timeout after ${TIMEOUT}s — TERM then KILL to process group $BUILDER_PID" >> "$RUN_DIR/stderr.log"
  fi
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
#
# ── Post-run (v7.21.0) ───────────────────────────────────────────────────────
# Still under the tree lock, and before exit-code is written, so the mentor gets
# ONE completion event with everything in it and nothing can move the tree while
# the reviewer reads it:
#   · FACTS measured from git (tip, pushed, tree clean, main moved, skipped or
#     deleted tests, a stack-law ledger that rose, new dependencies), whatever
#     the report says;
#   · a fresh-context, read-only REVIEWER on the run's diff (Read, Grep and Glob
#     only; no shell). WHY: the conduct protocol always said "have a fresh
#     reader check the builder's work", and as prose it was followed zero times
#     in two months. The mentor's own verification still stands: a `pass` adds
#     to it and does not replace it;
#   · every DECISIONS FOR <owner> line filed in process/DECISIONS.md with an id;
#   · this run's own cost and the context the session now carries.
# The result is one DISPATCHER block at the top of result.md. The builder's
# report follows it unchanged and is also kept alone in result.builder.md. If
# the helper fails, times out or is missing, the v7.19.4 extraction below runs:
# the report is kept and the run ends, without facts, review or filed questions.
POST_OK=0
if [ -f "$LOOP" ]; then
  REVIEW_MODE="$REVIEW"
  [ "$REVIEW_THIS" = "skip" ] && REVIEW_MODE=skip
  POST_ARGS=(postrun --run-dir="$RUN_DIR" --tree="$BUILDER_DIR" --name="$NAME" --exit="$EXIT" --root="$CONDUCT_ROOT"
             --resumed="$RESUME" --review="$REVIEW_MODE" --review-model="$REVIEW_MODEL" --review-timeout="$REVIEW_TIMEOUT"
             --review-max-usd="$REVIEW_MAX_USD" --resume-max="$RESUME_MAX_CONTEXT" --queue="$QUEUE"
             --withheld="$AUTH_WITHHELD" --config="$CONFIG_FILE" "${LOOP_COMMON[@]}")
  [ -f "$MENTOR_DIR/CLAUDE.md" ] && POST_ARGS+=(--exclude="$(__realpath "$MENTOR_DIR/CLAUDE.md")")
  # shellcheck source=/dev/null
  [ -f "${PLUGIN_DIR}/lib/portable.sh" ] && . "${PLUGIN_DIR}/lib/portable.sh"
  # Nothing started here may inherit the tree lock (fd 9). On a machine without
  # `timeout` (a stock Mac) the time cap keeps a `sleep` alive after this script
  # has ended, and with the lock in hand it made the next dispatch "tree busy".
  # The lock is closed inside a subshell: bash 3.2 does not apply `9>&-` written
  # on a function call to what the function starts in the background.
  set +e
  (
    exec 9>&-
    if declare -f ss_run_capped >/dev/null 2>&1; then
      ss_run_capped "$((REVIEW_TIMEOUT + 300))" python3 "$LOOP" "${POST_ARGS[@]}" 2>>"$RUN_DIR/dispatcher.log"
    else
      python3 "$LOOP" "${POST_ARGS[@]}" 2>>"$RUN_DIR/dispatcher.log"
    fi
  )
  [ $? -eq 0 ] && POST_OK=1
  set -e
fi
if [ "$POST_OK" != "1" ]; then
echo "post-run helper did not finish; plain result extraction instead (no review, no facts)" | tee -a "$RUN_DIR/dispatcher.log"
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
fi

# Watchdog completion signal — written LAST so exit-code's existence means
# "run fully finalized" (result.md already extracted).
printf 'finished_at=%s\n' "$(__now)" >> "$RUN_DIR/meta"
echo "$EXIT" > "$RUN_DIR/exit-code"
# v7.21.0: the run is final, so the tree is free now. A dispatch chained on
# exit-code is never told "tree busy". Then STATUS.md shows this run as finished
# (this dispatcher's own pid is not "running").
exec 9>&-
__status --exclude-pid="$$"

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
