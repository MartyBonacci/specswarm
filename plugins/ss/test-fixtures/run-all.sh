#!/bin/bash
# Run every fixture suite in this folder. Exit 0 only if all of them pass.
#
# Used by CI (.github/workflows/tests.yml) and by hand before a release:
#   bash plugins/ss/test-fixtures/run-all.sh
#
# The suites are hermetic: scratch dirs only, no model calls. The conduct suite
# drives the dispatcher with a stand-in `claude` and refuses to run if the real
# one could be reached.

set -u

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SS_NOTIFY=off

# Run every suite as a clean machine would: an empty HOME and no git config of
# the person running it. A suite that only passes with your own settings
# (your git identity, your dotfiles) fails here the way it fails in CI.
CLEAN_HOME="$(mktemp -d)"
trap 'rm -rf "$CLEAN_HOME"' EXIT
export HOME="$CLEAN_HOME"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

FAILED=""
COUNT=0
for suite in "$DIR"/v*.sh; do
  [ -f "$suite" ] || continue
  COUNT=$((COUNT + 1))
  name="${suite##*/}"
  if out=$(bash "$suite" 2>&1); then
    summary=$(printf '%s\n' "$out" | grep -E 'Results:|Passed:|ALL ASSERTIONS PASSED' | tail -1 | sed 's/^[[:space:]]*//')
    echo "PASS  ${name}  ${summary}"
  else
    echo "FAIL  ${name}"
    if [ -n "${CI:-}" ] || [ -n "${SS_TEST_VERBOSE:-}" ]; then
      # in CI nobody can re-run by hand, so show everything the suite said
      echo "::group::full output of ${name}"
      printf '%s\n' "$out"
      echo "::endgroup::"
    fi
    printf '%s\n' "$out" | grep -E '❌|✗|FAIL|Results:|refusing' | head -60 | sed 's/^/      /'
    FAILED="${FAILED} ${name}"
  fi
done

echo ""
if [ "$COUNT" -eq 0 ]; then
  echo "No suites found in ${DIR}."
  exit 1
fi
if [ -z "$FAILED" ]; then
  echo "All ${COUNT} suites passed."
  exit 0
fi
echo "Failed:${FAILED}"
exit 1
