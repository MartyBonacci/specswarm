#!/usr/bin/env bash
# SpecSwarm stack laws: install, stamp, and "is the setup still current?"
#
# Usage:
#   setup.sh install [--root <dir>]   copy the check runner into the repo (or refresh it),
#                                     create .specswarm/laws.md if missing, write the stamp
#   setup.sh stamp   [--root <dir>]   record the setup as it is now
#   setup.sh check   [--root <dir>] [--line]
#                                     compare the repo with its stamp. Prints what needs
#                                     attention (or one line with --line; nothing when current).
#
# `check` reads and never writes. It is what makes a refresh need no remembering:
# the session-start hook runs it, and anything else that starts work can too.
#
# Exit: install/stamp 0 ok, 2 error. check: 0 current, 1 needs attention,
#       3 this repo has no stack laws.
#
# The stamp (.specswarm/laws/.stamp) records, as plain "key value" lines:
#   specswarm <plugin version>        runner <sha256 of run.sh as installed>
#   law <id> <sha of its block> <sha of the owner's words above it>
#   dep <name> <major version>        (package.json and go.mod)

set -u
set -f
LC_ALL=C
export LC_ALL

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PLUGIN_RUNNER="$SELF_DIR/run.sh"
PLUGIN_JSON="$SELF_DIR/../../.claude-plugin/plugin.json"

MODE="${1:-}"
[ $# -gt 0 ] && shift
ROOT=""
LINE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      if [ $# -lt 2 ]; then echo "stack laws: --root needs a directory" >&2; exit 2; fi
      ROOT="$2"; shift 2
      ;;
    --line) LINE=1; shift ;;
    *) echo "stack laws: unknown argument $1" >&2; exit 2 ;;
  esac
done
case "$MODE" in
  install|stamp|check) ;;
  *) echo "usage: setup.sh install|stamp|check [--root <dir>] [--line]" >&2; exit 2 ;;
esac

if [ -z "$ROOT" ]; then
  ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || ROOT=""
fi
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then
  [ "$MODE" = "check" ] && exit 3
  echo "stack laws: not inside a git repository (or pass --root <dir>)" >&2
  exit 2
fi
ROOT="$(cd "$ROOT" && pwd -P)"
LAWS_FILE="$ROOT/.specswarm/laws.md"
LAWS_DIR="$ROOT/.specswarm/laws"
RUNNER="$LAWS_DIR/run.sh"
STAMP="$LAWS_DIR/.stamp"

sha_of() { # sha256 of a file, or of stdin when no argument
  if command -v sha256sum >/dev/null 2>&1; then
    if [ $# -gt 0 ]; then sha256sum "$1" | cut -d' ' -f1; else sha256sum | cut -d' ' -f1; fi
  elif command -v shasum >/dev/null 2>&1; then
    if [ $# -gt 0 ]; then shasum -a 256 "$1" | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
  else
    if [ $# -gt 0 ]; then cksum "$1" | cut -d' ' -f1; else cksum | cut -d' ' -f1; fi
  fi
}

plugin_version() {
  if [ -f "$PLUGIN_JSON" ]; then
    sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PLUGIN_JSON" | head -1
  fi
}

version_newer() { # version_newer A B: true when A is a later x.y.z than B
  awk -v a="$1" -v b="$2" 'BEGIN { split(a, x, "."); split(b, y, "."); for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 1 }'
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Every "## " section of laws.md, as: <id or -><TAB><heading><TAB><has words: 1|0>
# and, per section, the files $TMP/words.<n> (its blockquote) and $TMP/block.<n> (its law block).
scan_laws() {
  : > "$TMP/sections"
  [ -f "$LAWS_FILE" ] || return 0
  awk -v dir="$TMP" '
    function flush() {
      if (n == 0) return
      printf "%s\t%s\t%s\t%d\n", (id == "" ? "-" : id), heading, (words ? 1 : 0), n >> (dir "/sections")
    }
    BEGIN { n = 1; heading = "(above the first heading)"; top = 1 }
    /^## / { flush(); n++; heading = substr($0, 4); id = ""; words = 0; inlaw = 0; top = 0; next }
    /^```law[[:space:]]*$/ { inlaw = 1; next }
    inlaw && /^```[[:space:]]*$/ { inlaw = 0; next }
    inlaw {
      print > (dir "/block." n)
      if ($0 ~ /^id:/) { v = $0; sub(/^id:[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v); id = v }
      next
    }
    /^>/ { if (top && id == "") next; words = 1; print > (dir "/words." n) }
    END { flush() }
  ' "$LAWS_FILE"
}

dep_lines() { # "dep <name> <major>" for the manifests we can read without guessing
  if [ -f "$ROOT/package.json" ] && command -v jq >/dev/null 2>&1; then
    jq -r '((.dependencies // {}) + (.devDependencies // {})) | to_entries[] | "\(.key) \(.value)"' "$ROOT/package.json" 2>/dev/null \
      | sed -n 's/^\([^ ]*\) [^0-9]*\([0-9][0-9]*\).*/dep \1 \2/p' | sort
  fi
  if [ -f "$ROOT/go.mod" ]; then
    sed -n 's/^[[:space:]]*\(require[[:space:]]\{1,\}\)\{0,1\}\([^[:space:]]\{1,\}\)[[:space:]]\{1,\}v\([0-9][0-9]*\)\..*/dep \2 \3/p' "$ROOT/go.mod" | sort
  fi
}

write_stamp() {
  scan_laws
  {
    echo "# Written by /ss:init. It records the stack-law setup as it was last reviewed, so that"
    echo "# a session start can tell when a refresh is due. Commit it with the laws."
    echo "specswarm $(plugin_version)"
    echo "runner $(sha_of "$RUNNER")"
    while IFS="$(printf '\t')" read -r id heading words n; do
      [ "$id" = "-" ] && continue
      w="-"
      [ -f "$TMP/words.$n" ] && w="$(sha_of "$TMP/words.$n")"
      echo "law $id $(sha_of "$TMP/block.$n") $w"
    done < "$TMP/sections"
    dep_lines
  } > "$STAMP"
}

case "$MODE" in
  install)
    if [ ! -f "$PLUGIN_RUNNER" ]; then
      echo "stack laws: the plugin's runner is missing at $PLUGIN_RUNNER" >&2
      exit 2
    fi
    mkdir -p "$LAWS_DIR"
    if [ ! -f "$RUNNER" ]; then
      cp "$PLUGIN_RUNNER" "$RUNNER"
      chmod +x "$RUNNER" 2>/dev/null
      echo "installed  .specswarm/laws/run.sh (the check runner; it needs no plugin to run)"
    elif cmp -s "$PLUGIN_RUNNER" "$RUNNER"; then
      echo "current    .specswarm/laws/run.sh"
    else
      stamped="$(sed -n 's/^runner //p' "$STAMP" 2>/dev/null | head -1)"
      if [ -n "$stamped" ] && [ "$stamped" = "$(sha_of "$RUNNER")" ]; then
        cp "$PLUGIN_RUNNER" "$RUNNER"
        echo "updated    .specswarm/laws/run.sh to the plugin's version (it had not been edited since it was installed)"
      else
        cp "$PLUGIN_RUNNER" "$RUNNER.new"
        echo "kept       .specswarm/laws/run.sh: it was edited by hand since it was installed, so it was NOT replaced."
        echo "           The plugin's version is beside it as run.sh.new. Compare them, keep the one you want, delete the other."
      fi
    fi
    if [ ! -f "$LAWS_FILE" ]; then
      cat > "$LAWS_FILE" <<'EOF'
# Stack laws

The owner's rules for this codebase. Each law has a check that fails when the rule is broken.

Run them all: `bash .specswarm/laws/run.sh`

How a law is written: the owner's words first, exactly as they said them, then the check.
`bash .specswarm/laws/run.sh --help` explains the fields. Add or change laws with `/ss:init --laws`.
EOF
      echo "created    .specswarm/laws.md"
    fi
    write_stamp
    echo "stamped    .specswarm/laws/.stamp"
    exit 0
    ;;

  stamp)
    if [ ! -f "$RUNNER" ]; then
      echo "stack laws: no .specswarm/laws/run.sh here. Run: setup.sh install" >&2
      exit 2
    fi
    write_stamp
    echo "stamped    .specswarm/laws/.stamp"
    exit 0
    ;;
esac

# ── check ────────────────────────────────────────────────────────────────────
if [ ! -f "$LAWS_FILE" ]; then
  exit 3
fi
: > "$TMP/problems"
problem() { printf '%s\n' "$1" >> "$TMP/problems"; }

scan_laws
LAWS_WITH_CHECK=0
while IFS="$(printf '\t')" read -r id heading words n; do
  if [ "$id" = "-" ]; then
    if [ "$words" = "1" ]; then problem "the law \"$heading\" has no check yet"; fi
    continue
  fi
  LAWS_WITH_CHECK=$((LAWS_WITH_CHECK + 1))
  if [ "$words" != "1" ]; then problem "law $id has a check but not the owner's words above it"; fi
done < "$TMP/sections"

if [ ! -f "$RUNNER" ]; then
  problem "the check runner .specswarm/laws/run.sh is missing"
elif [ ! -f "$STAMP" ]; then
  problem "the setup was never stamped"
else
  # runner: edited by hand, or older than the plugin's
  stamped_runner="$(sed -n 's/^runner //p' "$STAMP" | head -1)"
  if [ "$stamped_runner" != "$(sha_of "$RUNNER")" ]; then
    problem "the check runner was edited since it was installed"
  elif [ -f "$PLUGIN_RUNNER" ] && ! cmp -s "$PLUGIN_RUNNER" "$RUNNER"; then
    stamped_by="$(sed -n 's/^specswarm //p' "$STAMP" | head -1)"
    if version_newer "$stamped_by" "$(plugin_version)"; then
      :   # stamped by a later SpecSwarm than the one running here: this repo is ahead of us
    else
      problem "SpecSwarm $(plugin_version) has a newer check runner than this repo (stamped with ${stamped_by:-an unknown version})"
    fi
  fi
  # laws: added, removed, changed, or the owner's words changed
  while IFS="$(printf '\t')" read -r id heading words n; do
    [ "$id" = "-" ] && continue
    line="$(grep "^law $id " "$STAMP" | head -1)"
    if [ -z "$line" ]; then
      problem "law $id was added since the setup was stamped"
      continue
    fi
    set -- $line
    block_then="${3:-}"; words_then="${4:-}"
    words_now="-"
    [ -f "$TMP/words.$n" ] && words_now="$(sha_of "$TMP/words.$n")"
    if [ "$words_then" != "$words_now" ]; then
      problem "the owner's words for law $id changed since they were stamped"
    elif [ "$block_then" != "$(sha_of "$TMP/block.$n")" ]; then
      problem "the check for law $id changed since it was stamped"
    fi
  done < "$TMP/sections"
  sed -n 's/^law \([^ ]*\) .*/\1/p' "$STAMP" | while IFS= read -r id; do
    grep -q "^$id$(printf '\t')" "$TMP/sections" || printf '%s\n' "law $id was removed since the setup was stamped" >> "$TMP/problems"
  done
  # dependencies: a major version that moved
  dep_lines > "$TMP/deps.now"
  grep '^dep ' "$STAMP" > "$TMP/deps.then" 2>/dev/null
  if [ -s "$TMP/deps.then" ] && [ -s "$TMP/deps.now" ]; then
    awk -v now="$TMP/deps.now" '
      BEGIN { while ((getline line < now) > 0) { split(line, f, " "); cur[f[2]] = f[3] } }
      ($2 in cur) && cur[$2] != $3 { printf "%s went from %s to %s since the laws were written: check that they still say what you mean\n", $2, $3, cur[$2] }
    ' "$TMP/deps.then" >> "$TMP/problems"
  fi
fi

# is the check part of anything that runs?
if [ "$LAWS_WITH_CHECK" -gt 0 ]; then
  WIRED=""
  for f in package.json Makefile makefile GNUmakefile justfile Justfile Taskfile.yml lefthook.yml .lefthook.yml .pre-commit-config.yaml .gitlab-ci.yml; do
    if [ -f "$ROOT/$f" ] && grep -q 'laws/run\.sh' "$ROOT/$f" 2>/dev/null; then WIRED=1; fi
  done
  for d in .github/workflows .husky .circleci scripts; do
    if [ -d "$ROOT/$d" ] && grep -rqs 'laws/run\.sh' "$ROOT/$d" 2>/dev/null; then WIRED=1; fi
  done
  if [ -z "$WIRED" ]; then
    problem "nothing runs the stack-law check: add \`bash .specswarm/laws/run.sh\` to your lint, test or CI step"
  fi
fi

COUNT="$(wc -l < "$TMP/problems" | tr -d ' ')"
if [ "$COUNT" = "0" ]; then
  exit 0
fi
if [ -n "$LINE" ]; then
  first="$(head -1 "$TMP/problems")"
  if [ "$COUNT" = "1" ]; then
    printf 'Stack laws need a look: %s. Run /ss:init --laws.\n' "$first"
  else
    printf 'Stack laws need a look (%s things): %s; and %s more. Run /ss:init --laws.\n' "$COUNT" "$first" "$((COUNT - 1))"
  fi
else
  echo "Stack laws: $COUNT thing(s) need a look."
  sed 's/^/  - /' "$TMP/problems"
  echo "Review and re-stamp with /ss:init --laws."
fi
exit 1
