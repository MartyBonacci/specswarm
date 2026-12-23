#!/bin/bash
# SpecSwarm mentor words hook (v7.22.0): Stop and PreCompact.
#
# In a mentor directory whose config says WORDS=on, this brings the owner's
# words file up to date (lib/mentor/words.py build): after every turn, so a new
# session starts with it current, and just before a compaction, because Claude
# Code re-reads CLAUDE.md and what it imports right after one.
#
# It prints NOTHING: text printed by a PreCompact hook is taken as instructions
# for the summary. It always exits 0: a hook that fails here could hold up a
# turn or a compaction. No model is involved; a run takes a few hundredths of a
# second. Anywhere that is not such a mentor directory it does nothing at all.
ROOT="${CLAUDE_PROJECT_DIR:-$PWD}"
CONFIG="$ROOT/.specswarm/conduct/config"
[ -f "$CONFIG" ] || exit 0
cfg() { { grep -a -E "^${1}=" "$CONFIG" 2>/dev/null || true; } | head -n1 | cut -d= -f2-; }
case "$(cfg WORDS | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in on) ;; *) exit 0 ;; esac
command -v python3 >/dev/null 2>&1 || exit 0
PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORDS="$PLUGIN_DIR/lib/mentor/words.py"
[ -f "$WORDS" ] || exit 0
MIN="$(cfg WORDS_MIN_CHARS | tr -d '[:space:]')"; case "$MIN" in ""|*[!0-9]*) MIN=500 ;; esac
MAX="$(cfg WORDS_MAX_TOKENS | tr -d '[:space:]')"; case "$MAX" in ""|*[!0-9]*) MAX=40000 ;; esac
# shellcheck source=/dev/null
[ -f "$PLUGIN_DIR/lib/portable.sh" ] && . "$PLUGIN_DIR/lib/portable.sh"
mkdir -p "$ROOT/.specswarm/mentor" 2>/dev/null || exit 0
LOG="$ROOT/.specswarm/mentor/hook.log"
# the log only ever holds failures; if it has grown large, something fails on every turn: start it again
if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" | tr -d ' ')" -gt 200000 ] 2>/dev/null; then : > "$LOG"; fi
{
  if declare -f ss_run_capped >/dev/null 2>&1; then
    ss_run_capped 20 python3 "$WORDS" build --quiet --root "$ROOT" --owner "$(cfg OWNER)" --min-chars "$MIN" --max-tokens "$MAX"
  else
    python3 "$WORDS" build --quiet --root "$ROOT" --owner "$(cfg OWNER)" --min-chars "$MIN" --max-tokens "$MAX"
  fi
} </dev/null >/dev/null 2>>"$LOG" || true
exit 0
