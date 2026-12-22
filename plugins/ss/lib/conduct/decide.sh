#!/usr/bin/env bash
# The decision queue of a mentor directory (v7.21.0).
#
# Every `DECISIONS FOR <owner>:` line a builder writes in its report is filed by
# the conduct dispatcher with an id, in process/DECISIONS.md. This script is how
# the mentor answers them. Run it from the mentor directory (the folder that
# holds .specswarm/conduct), or set SS_CONDUCT_ROOT.
#
#   decide.sh list [--all]
#   decide.sh close <id> "<the answer, in the owner's own words where they gave them>"
#   decide.sh drop  <id> "<why it is not a real question>"
#   decide.sh add   "<a question of your own for the owner>"
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${SS_CONDUCT_ROOT:-$PWD/.specswarm/conduct}"
if [ ! -d "$ROOT" ]; then
  echo "decide.sh: no .specswarm/conduct here. Run it from the mentor directory." >&2
  exit 2
fi
cfg() { [ -f "$ROOT/config" ] || return 0; { grep -a -E "^${1}=" "$ROOT/config" 2>/dev/null || true; } | head -n1 | cut -d= -f2-; }
exec python3 "$HERE/loop.py" decisions "$@" --root="$ROOT" --owner="$(cfg OWNER)" --main="$(cfg MAIN_BRANCH)"
