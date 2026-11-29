#!/bin/bash
# SpecSwarm portable helpers (v7.19.4)
#
# ss_run_capped <seconds> <command> [args...]
#   Run a command with a hard time cap. The exit status is the command's own,
#   or 124 when the cap was hit (the GNU `timeout` convention).
#
# WHY: `timeout` is GNU coreutils. Stock macOS does not ship it (Homebrew's
# coreutils installs it as `gtimeout`). Before this helper, a caller written as
# `timeout N cmd || true` did nothing at all on a Mac, and a caller that
# captured stderr reported "timeout: command not found" as if the command had
# said it.
#
# On a machine with `timeout` (or `gtimeout`) this is a plain pass-through. The
# last-resort path runs the command as a background job in its own process
# group; do not rely on the command reading stdin there.

ss_run_capped() {
  local secs="$1"
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
    return $?
  fi
  if command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$secs" "$@"
    return $?
  fi
  # Last resort: no timeout binary. Job control (set -m) gives the command its
  # own process group, so the cap can end the command AND whatever it started.
  # Ending only the command left its children running, and a child that still
  # held the caller's pipe kept the caller waiting until it finished by itself.
  local had_monitor=""
  case "$-" in *m*) had_monitor=1 ;; esac
  set -m
  "$@" &
  local pid=$!
  [ -n "$had_monitor" ] || set +m
  # The killer's own output is detached so it never holds a caller's pipe open.
  ( sleep "$secs"; kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  local killer=$!
  local rc=0
  wait "$pid" 2>/dev/null || rc=$?
  kill "$killer" 2>/dev/null || true   # stand the killer down if it has not fired
  wait "$killer" 2>/dev/null || true
  # 143 = ended by TERM, which is how the cap ends a command: report it the
  # way `timeout` does.
  if [ "$rc" -eq 143 ]; then rc=124; fi
  return "$rc"
}
