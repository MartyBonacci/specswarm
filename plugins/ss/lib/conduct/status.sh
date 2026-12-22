#!/usr/bin/env bash
# What is running in a mentor directory, the last runs, and what waits on the
# owner (v7.21.0). Run it from the mentor directory (the folder that holds
# .specswarm/conduct), or set SS_CONDUCT_ROOT.
#
#   status.sh          rewrite STATUS.md, print the one-line answer
#   status.sh --line   print the one-line answer only (writes nothing)
#
# Run it before you tell anyone it is safe to shut the machine down: test runs
# and merges start between dispatches, and STATUS.md is only as fresh as the
# last dispatch.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${SS_CONDUCT_ROOT:-$PWD/.specswarm/conduct}"
if [ ! -d "$ROOT" ]; then
  echo "status.sh: no .specswarm/conduct here. Run it from the mentor directory." >&2
  exit 2
fi
cfg() { [ -f "$ROOT/config" ] || return 0; { grep -a -E "^${1}=" "$ROOT/config" 2>/dev/null || true; } | head -n1 | cut -d= -f2-; }
QUEUE=on
case "$(cfg QUEUE | tr '[:upper:]' '[:lower:]')" in off) QUEUE=off ;; esac
set -- "$@" --root="$ROOT" --owner="$(cfg OWNER)" --main="$(cfg MAIN_BRANCH)" --queue="$QUEUE" --busy-re="$(cfg BUSY_RE)"
for svc in $(cfg STATUS_SERVICES); do set -- "$@" --service="$svc"; done
exec python3 "$HERE/loop.py" status "$@"
