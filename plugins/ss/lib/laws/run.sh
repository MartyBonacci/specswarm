#!/usr/bin/env bash
# specswarm-laws-runner 1
#
# Stack laws: the owner's rules for this codebase, each with a check that
# fails when the rule is broken.
#
# /ss:init copies this file into the repo (.specswarm/laws/run.sh) so the
# checks run WITHOUT the SpecSwarm plugin: in CI, in a pre-commit hook, for a
# teammate, for a headless agent that never loaded it. Needs bash, git, grep,
# awk. Refresh it with /ss:init rather than editing it; a hand edit is kept
# and reported by the next refresh.
#
# The laws live in .specswarm/laws.md. Each law is a fenced block:
#
#   ```law
#   id: env-in-one-place
#   check: forbid
#   files: app/**/*.ts app/**/*.tsx
#   except: app/lib/env.server.ts
#   pattern: process\.env\b
#   ```
#
#   check: forbid    no line in the selected files may match `pattern`
#   check: require   every selected file must match `pattern`
#                    (with `when:`, only the files that match `when`)
#   check: command   `command` prints "<count><TAB><path>" per offending file;
#                    `proof-command` must exit 0 (the check's own test)
#
# `pattern` and `when` are extended regular expressions (grep -E). `files` and
# `except` are git ":(glob)" pathspecs: `**/` is zero or more directories and
# `*` stays inside one directory. Braces ({a,b}) are not supported and are
# refused, never silently ignored: write one glob per alternative.
#
# Ledger  .specswarm/laws/<id>.ledger   "<count><TAB><path>" lines: old sites
#         the law tolerates for now. A ledger may only shrink. A site is one
#         matching line (two matches on one line count once).
# Proof   .specswarm/laws/<id>.proof/bad/<path>    must be flagged
#         .specswarm/laws/<id>.proof/good/<path>   must not be flagged
#         The proof runs before every check, so a law that stops catching its
#         own planted mistake fails loudly instead of passing quietly.
#
# Usage:
#   run.sh [check] [<id>…]   prove every law, then compare the tree with the ledgers
#   run.sh prove [<id>…]     only the planted examples
#   run.sh freeze <id>       first ledger for a law, from the tree as it is now
#   run.sh tighten [<id>…]   lower ledgers to the tree as it is now (never raises)
#   run.sh count             old sites left per law: "<id><TAB><sites><TAB><files>"
#   run.sh list              the laws and their checks
#   Any command accepts --root <dir> to work on another repo.
#
# Exit: 0 every law holds · 1 a law is broken or cannot be trusted ·
#       2 usage error or a malformed laws file.

set -u
set -f                      # never expand a glob in this shell: git does the matching
LC_ALL=C
export LC_ALL
TAB="$(printf '\t')"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT=""
MODE="check"
IDS_WANTED=""

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      if [ $# -lt 2 ]; then echo "stack laws: --root needs a directory" >&2; exit 2; fi
      ROOT="$2"; shift 2
      ;;
    check|prove|freeze|tighten|count|list) MODE="$1"; shift ;;
    -h|--help) sed -n '2,52p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "stack laws: unknown option $1" >&2; exit 2 ;;
    *) IDS_WANTED="${IDS_WANTED}${IDS_WANTED:+ }$1"; shift ;;
  esac
done

if [ -z "$ROOT" ]; then
  ROOT="$(cd "$SELF_DIR" && git rev-parse --show-toplevel 2>/dev/null)" || ROOT=""
fi
if [ -z "$ROOT" ] || [ ! -d "$ROOT" ]; then
  echo "stack laws: not inside a git repository (or pass --root <dir>)" >&2
  exit 2
fi
ROOT="$(cd "$ROOT" && pwd -P)"
LAWS_FILE="$ROOT/.specswarm/laws.md"
LAWS_DIR="$ROOT/.specswarm/laws"
RUN_HINT="bash .specswarm/laws/run.sh"

if [ ! -f "$LAWS_FILE" ]; then
  echo "stack laws: no $LAWS_FILE (run /ss:init to state the laws)" >&2
  exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ── Read the laws ────────────────────────────────────────────────────────────
# awk turns every ```law block into "<id><TAB><key><TAB><value>" lines. Values
# are kept verbatim (a regex keeps its backslashes).
awk -v TAB="$TAB" '
  function fail(msg) { printf "stack laws: %s line %d: %s\n", FILENAME, NR, msg > "/dev/stderr"; bad = 1 }
  /^```law[[:space:]]*$/ {
    if (inlaw) fail("a law block is opened inside another one")
    inlaw = 1; start = NR; n = 0; id = ""
    next
  }
  inlaw && /^```[[:space:]]*$/ {
    inlaw = 0
    if (id == "") { fail("the law block that starts on line " start " has no id"); next }
    for (i = 1; i <= n; i++) print id TAB key[i] TAB val[i]
    next
  }
  inlaw {
    if ($0 ~ /^[[:space:]]*$/ || $0 ~ /^[[:space:]]*#/) next
    if (match($0, /^[a-z][a-z-]*:/) == 0) { fail("expected \"key: value\" inside a law block, found: " $0); next }
    k = substr($0, 1, RLENGTH - 1)
    v = substr($0, RLENGTH + 1)
    sub(/^[[:space:]]+/, "", v)
    sub(/[[:space:]]+$/, "", v)
    if (k != "id" && k != "check" && k != "files" && k != "except" && k != "pattern" && k != "when" && k != "command" && k != "proof-command") {
      fail("unknown field \"" k "\" (known: id, check, files, except, pattern, when, command, proof-command)"); next
    }
    if (v == "") { fail("field \"" k "\" is empty"); next }
    if (k == "id") {
      if (id != "") { fail("a law block has two ids"); next }
      if (v !~ /^[a-z0-9][a-z0-9-]*$/) { fail("id \"" v "\" must be lowercase letters, digits and hyphens"); next }
      id = v
      next
    }
    n++; key[n] = k; val[n] = v
  }
  END {
    if (inlaw) { printf "stack laws: %s: the law block that starts on line %d is never closed\n", FILENAME, start > "/dev/stderr"; bad = 1 }
    exit bad ? 3 : 0
  }
' "$LAWS_FILE" > "$TMP/fields"
if [ $? -ne 0 ]; then
  exit 2
fi

mkdir -p "$TMP/law"
: > "$TMP/ids"
MALFORMED=0
malformed() { echo "stack laws: law \"$1\": $2" >&2; MALFORMED=1; }

# ids, in file order (a law with no field other than id still counts)
awk '/^```law[[:space:]]*$/ {inlaw = 1; next} inlaw && /^```[[:space:]]*$/ {inlaw = 0; next}
     inlaw && /^id:/ { v = $0; sub(/^id:[[:space:]]*/, "", v); sub(/[[:space:]]+$/, "", v); print v }' "$LAWS_FILE" > "$TMP/ids.raw"
while IFS= read -r id; do
  if [ -d "$TMP/law/$id" ]; then
    malformed "$id" "is defined twice"
    continue
  fi
  mkdir -p "$TMP/law/$id"
  echo "$id" >> "$TMP/ids"
done < "$TMP/ids.raw"

while IFS="$TAB" read -r id key val; do
  [ -d "$TMP/law/$id" ] || continue
  case "$key" in
    files|except)
      for glob in $val; do printf '%s\n' "$glob" >> "$TMP/law/$id/$key"; done
      ;;
    *)
      if [ -e "$TMP/law/$id/$key" ]; then
        malformed "$id" "has \"$key\" twice"
      else
        printf '%s\n' "$val" > "$TMP/law/$id/$key"
      fi
      ;;
  esac
done < "$TMP/fields"

field() { cat "$TMP/law/$1/$2" 2>/dev/null; }   # field <id> <key>
has_field() { [ -s "$TMP/law/$1/$2" ]; }

while IFS= read -r id; do
  check="$(field "$id" check)"
  case "$check" in
    forbid|require)
      has_field "$id" files || malformed "$id" "needs \"files\" (which files the law covers)"
      has_field "$id" pattern || malformed "$id" "needs \"pattern\""
      if has_field "$id" command; then malformed "$id" "has \"command\", which only \"check: command\" uses"; fi
      ;;
    command)
      has_field "$id" command || malformed "$id" "needs \"command\""
      ;;
    "") malformed "$id" "needs \"check\" (forbid, require or command)" ;;
    *)  malformed "$id" "has check \"$check\"; it must be forbid, require or command" ;;
  esac
  if [ "$check" != "require" ] && has_field "$id" when; then
    malformed "$id" "has \"when\", which only \"check: require\" uses"
  fi
  for key in files except; do
    has_field "$id" "$key" || continue
    while IFS= read -r glob; do
      case "$glob" in
        *"{"*|*"}"*) malformed "$id" "$key \"$glob\" uses braces, which git globs do not support: write one glob per alternative" ;;
        /*)          malformed "$id" "$key \"$glob\" must be relative to the repository root" ;;
        *..*)        malformed "$id" "$key \"$glob\" must stay inside the repository" ;;
      esac
    done < "$TMP/law/$id/$key"
  done
  for key in pattern when; do
    has_field "$id" "$key" || continue
    printf '' | grep -E -e "$(field "$id" "$key")" >/dev/null 2>&1
    if [ $? -ge 2 ]; then
      malformed "$id" "\"$key\" is not a valid extended regular expression: $(field "$id" "$key")"
    fi
  done
done < "$TMP/ids"
if [ "$MALFORMED" -ne 0 ]; then
  exit 2
fi

# Which laws to work on
: > "$TMP/work"
if [ -n "$IDS_WANTED" ]; then
  for id in $IDS_WANTED; do
    if grep -qx -- "$id" "$TMP/ids"; then
      echo "$id" >> "$TMP/work"
    else
      echo "stack laws: no law \"$id\" in $LAWS_FILE" >&2
      exit 2
    fi
  done
else
  cp "$TMP/ids" "$TMP/work"
fi

# ── The check itself ─────────────────────────────────────────────────────────
# offenders <id> <root> <tree|proof>  →  "<count><TAB><path>" lines, sorted by path.
# Returns 1 when the check could not run (a command law whose command failed).
offenders() {
  local id="$1" root="$2" where="$3" check glob
  check="$(field "$id" check)"
  if [ "$check" = "command" ]; then
    ( cd "$root" && sh -c "$(field "$id" command)" ) > "$TMP/cmd.out" 2> "$TMP/cmd.err"
    if [ $? -ne 0 ]; then
      return 1
    fi
    awk -F "$TAB" 'NF >= 2 && $1 + 0 > 0 { print $1 + 0 "\t" $2 }' "$TMP/cmd.out" | sort -t "$TAB" -k2,2
    return 0
  fi

  # File selection. Only POSITIVE pathspecs go to git. git's own exclude
  # pathspecs are not safe here: `git ls-files` prunes by the include patterns'
  # common literal prefix and then matches an exclude from that offset, so an
  # exclude outside the prefix (files: migrations/*.sql, exclude: .specswarm/**)
  # matched everything and the law selected no file at all. The exceptions
  # are listed separately and subtracted.
  local specs=() listing="-c -o --exclude-standard"
  [ "$where" = "proof" ] && listing="-c"
  while IFS= read -r glob; do
    [ -n "$glob" ] && specs+=(":(glob)$glob")
  done < "$TMP/law/$id/files"
  # shellcheck disable=SC2086
  if ! git -C "$root" -c core.quotePath=false ls-files -z $listing -- "${specs[@]}" > "$TMP/selected.all" 2> "$TMP/git.err"; then
    cat "$TMP/git.err" >&2
    return 1
  fi
  : > "$TMP/selected.except"
  if has_field "$id" except; then
    specs=()
    while IFS= read -r glob; do
      [ -n "$glob" ] && specs+=(":(glob)$glob")
    done < "$TMP/law/$id/except"
    # shellcheck disable=SC2086
    if ! git -C "$root" -c core.quotePath=false ls-files -z $listing -- "${specs[@]}" > "$TMP/selected.except" 2> "$TMP/git.err"; then
      cat "$TMP/git.err" >&2
      return 1
    fi
  fi
  tr '\0' '\n' < "$TMP/selected.except" > "$TMP/selected.except.lines"
  tr '\0' '\n' < "$TMP/selected.all" \
    | awk -v except="$TMP/selected.except.lines" '
        BEGIN { while ((getline line < except) > 0) skip[line] = 1 }
        $0 == "" { next }
        ($0 in skip) { next }
        index($0, ".specswarm/") == 1 { next }
        { print }
      ' \
    | tr '\n' '\0' > "$TMP/selected"
  [ -s "$TMP/selected" ] || return 0

  if [ "$check" = "forbid" ]; then
    ( cd "$root" && xargs -0 grep -I -H -s -c -E -e "$(field "$id" pattern)" -- < "$TMP/selected" ) \
      | awk '{ i = match($0, /:[0-9]+$/); if (i) { c = substr($0, i + 1) + 0; if (c > 0) print c "\t" substr($0, 1, i - 1) } }' \
      | sort -t "$TAB" -k2,2
    return 0
  fi

  # require: every selected file (or every one that matches `when`) must match `pattern`
  if has_field "$id" when; then
    ( cd "$root" && xargs -0 grep -I -l -s -E -e "$(field "$id" when)" -- < "$TMP/selected" ) | tr '\n' '\0' > "$TMP/selected.when"
    mv "$TMP/selected.when" "$TMP/selected"
    [ -s "$TMP/selected" ] || return 0
  fi
  ( cd "$root" && xargs -0 grep -L -s -E -e "$(field "$id" pattern)" -- < "$TMP/selected" ) \
    | awk 'NF { print "1\t" $0 }' | sort -t "$TAB" -k2,2
  return 0
}

# prove <id>  →  0 when the law catches its planted mistake and leaves the good example alone.
# On failure the reason is in $PROOF_PROBLEM.
PROOF_PROBLEM=""
prove() {
  local id="$1" proof="$LAWS_DIR/$1.proof" scratch p missed="" wrong=""
  PROOF_PROBLEM=""
  if [ "$(field "$id" check)" = "command" ]; then
    if ! has_field "$id" proof-command; then
      PROOF_PROBLEM="has no proof-command (a command that exits 0 only while the check still catches a planted mistake)"
      return 1
    fi
    if ! ( cd "$ROOT" && sh -c "$(field "$id" proof-command)" ) > "$TMP/proof.out" 2>&1; then
      PROOF_PROBLEM="its proof-command failed: $(field "$id" proof-command)"
      return 1
    fi
    return 0
  fi
  if [ ! -d "$proof/bad" ] || [ -z "$(cd "$proof/bad" && find . -type f | head -1)" ]; then
    PROOF_PROBLEM="has no planted mistake. Add one at .specswarm/laws/$id.proof/bad/<a path the law covers>, and a correct example under .specswarm/laws/$id.proof/good/"
    return 1
  fi
  scratch="$TMP/proof-$id"
  rm -rf "$scratch"
  mkdir -p "$scratch"
  ( cd "$proof/bad" && find . -type f | sed 's|^\./||' | sort ) > "$TMP/bad.list"
  : > "$TMP/good.list"
  cp -R "$proof/bad/." "$scratch/"
  if [ -d "$proof/good" ]; then
    ( cd "$proof/good" && find . -type f | sed 's|^\./||' | sort ) > "$TMP/good.list"
    while IFS= read -r p; do
      if grep -qxF -- "$p" "$TMP/bad.list"; then
        PROOF_PROBLEM="has the same path under bad/ and good/ in its proof: $p"
        return 1
      fi
    done < "$TMP/good.list"
    cp -R "$proof/good/." "$scratch/"
  fi
  git -C "$scratch" init -q >/dev/null 2>&1
  git -C "$scratch" add -A -f >/dev/null 2>&1
  if ! offenders "$id" "$scratch" proof > "$TMP/proof.result"; then
    PROOF_PROBLEM="its check could not run on the planted examples"
    return 1
  fi
  cut -f2 "$TMP/proof.result" > "$TMP/proof.flagged"
  while IFS= read -r p; do
    grep -qxF -- "$p" "$TMP/proof.flagged" || missed="${missed}${missed:+, }bad/$p"
  done < "$TMP/bad.list"
  while IFS= read -r p; do
    if grep -qxF -- "$p" "$TMP/proof.flagged"; then wrong="${wrong}${wrong:+, }good/$p"; fi
  done < "$TMP/good.list"
  if [ -n "$missed" ]; then
    PROOF_PROBLEM="does not catch its own planted mistake: $missed was not flagged (check the pattern, and that \"files\" covers that path)"
    return 1
  fi
  if [ -n "$wrong" ]; then
    PROOF_PROBLEM="flags its own correct example: $wrong"
    return 1
  fi
  return 0
}

ledger_path() { printf '%s/%s.ledger' "$LAWS_DIR" "$1"; }

# compare <ledger file or /dev/null> <current file>  →  NEW / FIXED / TOTAL lines
compare() {
  awk -F "$TAB" -v ledger="$1" '
    BEGIN { while ((getline line < ledger) > 0) { n = split(line, f, "\t"); if (n >= 2 && f[1] + 0 > 0) led[f[2]] = f[1] + 0 } }
    NF >= 2 { cur[$2] = $1 + 0 }
    END {
      for (p in cur) { l = (p in led) ? led[p] : 0; tot += cur[p]; files++; if (cur[p] > l) print "NEW\t" (cur[p] - l) "\t" p }
      for (p in led) { c = (p in cur) ? cur[p] : 0; if (c < led[p]) print "FIXED\t" (led[p] - c) "\t" p }
      print "TOTAL\t" tot + 0 "\t" files + 0
    }
  ' "$2" | sort -t "$TAB" -k1,1 -k3,3
}

sum_of() { awk -F "$TAB" -v kind="$1" '$1 == kind { s += $2; n++ } END { print s + 0 " " n + 0 }' "$2"; }

# ── Commands ─────────────────────────────────────────────────────────────────
case "$MODE" in
  list)
    while IFS= read -r id; do
      if [ "$(field "$id" check)" = "command" ]; then
        printf '%s\tcommand\t%s\n' "$id" "$(field "$id" command)"
      else
        printf '%s\t%s\t%s\n' "$id" "$(field "$id" check)" "$(field "$id" pattern)"
      fi
    done < "$TMP/work"
    exit 0
    ;;

  prove)
    STATUS=0
    while IFS= read -r id; do
      if prove "$id"; then
        printf '  ok    %s  catches its planted mistake\n' "$id"
      else
        printf '  FAIL  %s  %s\n' "$id" "$PROOF_PROBLEM"
        STATUS=1
      fi
    done < "$TMP/work"
    exit "$STATUS"
    ;;

  count)
    while IFS= read -r id; do
      if offenders "$id" "$ROOT" tree > "$TMP/current"; then
        awk -F "$TAB" -v id="$id" '{ s += $1; n++ } END { print id "\t" s + 0 "\t" n + 0 }' "$TMP/current"
      else
        printf '%s\t?\t?\n' "$id"
      fi
    done < "$TMP/work"
    exit 0
    ;;

  freeze)
    if [ "$(wc -l < "$TMP/work" | tr -d ' ')" != "1" ] || [ -z "$IDS_WANTED" ]; then
      echo "stack laws: freeze takes exactly one law id: $RUN_HINT freeze <id>" >&2
      exit 2
    fi
    id="$(cat "$TMP/work")"
    if ! prove "$id"; then
      echo "stack laws: \"$id\" $PROOF_PROBLEM" >&2
      echo "            A ledger is not frozen for a law that has not proved itself." >&2
      exit 1
    fi
    if [ -e "$(ledger_path "$id")" ]; then
      echo "stack laws: \"$id\" already has a ledger. A ledger may only shrink: use \"$RUN_HINT tighten $id\"." >&2
      echo "            To start over on purpose, delete .specswarm/laws/$id.ledger yourself and freeze again." >&2
      exit 1
    fi
    if ! offenders "$id" "$ROOT" tree > "$TMP/current"; then
      echo "stack laws: the check for \"$id\" could not run:" >&2
      cat "$TMP/cmd.err" >&2 2>/dev/null
      exit 1
    fi
    mkdir -p "$LAWS_DIR"
    cp "$TMP/current" "$(ledger_path "$id")"
    awk -F "$TAB" -v id="$id" '{ s += $1; n++ } END { printf "frozen  %s  %d old site(s) in %d file(s). New code must follow the law; these may only shrink.\n", id, s + 0, n + 0 }' "$TMP/current"
    exit 0
    ;;

  tighten)
    STATUS=0
    while IFS= read -r id; do
      if ! prove "$id"; then
        printf '  FAIL  %s  %s\n' "$id" "$PROOF_PROBLEM"
        STATUS=1
        continue
      fi
      ledger="$(ledger_path "$id")"
      if [ ! -e "$ledger" ]; then
        printf '  --    %s  has no ledger, nothing to lower\n' "$id"
        continue
      fi
      if ! offenders "$id" "$ROOT" tree > "$TMP/current"; then
        printf '  FAIL  %s  its check could not run\n' "$id"
        STATUS=1
        continue
      fi
      # the new ledger: for every path already in it, the smaller of the two numbers. Nothing is added.
      awk -F "$TAB" -v current="$TMP/current" '
        BEGIN { while ((getline line < current) > 0) { n = split(line, f, "\t"); if (n >= 2) cur[f[2]] = f[1] + 0 } }
        NF >= 2 { c = ($2 in cur) ? cur[$2] : 0; keep = ($1 + 0 < c) ? $1 + 0 : c; if (keep > 0) print keep "\t" $2 }
      ' "$ledger" | sort -t "$TAB" -k2,2 > "$TMP/ledger.new"
      before="$(awk -F "$TAB" '{ s += $1 } END { print s + 0 }' "$ledger")"
      after="$(awk -F "$TAB" '{ s += $1 } END { print s + 0 }' "$TMP/ledger.new")"
      if [ "$before" = "$after" ]; then
        printf '  ok    %s  ledger already matches the tree (%s)\n' "$id" "$after"
      else
        cp "$TMP/ledger.new" "$ledger"
        printf '  ok    %s  ledger lowered from %s to %s. Commit .specswarm/laws/%s.ledger\n' "$id" "$before" "$after" "$id"
      fi
    done < "$TMP/work"
    exit "$STATUS"
    ;;
esac

# check (the default)
STATUS=0
LAWS_N="$(wc -l < "$TMP/work" | tr -d ' ')"
if [ "$LAWS_N" = "0" ]; then
  echo "stack laws: none defined in .specswarm/laws.md"
  exit 0
fi
echo "stack laws ($LAWS_N)"
while IFS= read -r id; do
  if ! prove "$id"; then
    printf '  FAIL  %s  %s\n' "$id" "$PROOF_PROBLEM"
    STATUS=1
    continue
  fi
  if ! offenders "$id" "$ROOT" tree > "$TMP/current"; then
    printf '  FAIL  %s  its check could not run: %s\n' "$id" "$(head -3 "$TMP/cmd.err" 2>/dev/null | tr '\n' ' ')"
    STATUS=1
    continue
  fi
  ledger="$(ledger_path "$id")"
  [ -e "$ledger" ] || ledger=/dev/null
  compare "$ledger" "$TMP/current" > "$TMP/diff"
  set -- $(sum_of NEW "$TMP/diff");   new_sites="$1"; new_files="$2"
  set -- $(sum_of FIXED "$TMP/diff"); fixed_sites="$1"; fixed_files="$2"
  set -- $(awk -F "$TAB" '$1 == "TOTAL" { print $2, $3 }' "$TMP/diff"); total_sites="${1:-0}"; total_files="${2:-0}"

  if [ "$new_sites" != "0" ]; then
    STATUS=1
    printf '  FAIL  %s  %s new site(s) in %s file(s):\n' "$id" "$new_sites" "$new_files"
    awk -F "$TAB" '$1 == "NEW" { printf "          +%d  %s\n", $2, $3 }' "$TMP/diff" | head -25
    if [ "$new_files" -gt 25 ]; then printf '          … and %d more file(s)\n' "$((new_files - 25))"; fi
    if [ "$ledger" = /dev/null ]; then
      printf '        This law has no ledger yet. If these are old sites to convert over time, freeze them once: %s freeze %s\n' "$RUN_HINT" "$id"
    else
      printf '        New code must follow the law. The ledger covers old sites only, and it is never raised.\n'
    fi
    continue
  fi
  if [ "$fixed_sites" != "0" ]; then
    STATUS=1
    printf '  FAIL  %s  %s site(s) were fixed in %s file(s), and the ledger still allows them.\n' "$id" "$fixed_sites" "$fixed_files"
    printf '        Lower it so they cannot come back: %s tighten %s   (then commit the ledger)\n' "$RUN_HINT" "$id"
    continue
  fi
  if [ "$total_sites" = "0" ]; then
    printf '  ok    %s  holds everywhere\n' "$id"
  else
    printf '  ok    %s  %s old site(s) left in %s file(s)\n' "$id" "$total_sites" "$total_files"
  fi
done < "$TMP/work"
exit "$STATUS"
