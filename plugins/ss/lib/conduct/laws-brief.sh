#!/usr/bin/env bash
# The brief that has a builder write the stack-law checks (v7.22.0).
#
# WHY: stack laws need two people who are never in the same room. The owner
# states the rules, in their own words, to the mentor. Writing each check,
# proving it on a planted mistake and counting the old sites is work in the
# repo, and the mentor does not write in the repo. A builder runs headless,
# usually without plugins, so it cannot run `/ss:init --laws`: it gets a brief
# that points at the plugin's own text of that step and at the two scripts.
#
# Usage (from the mentor directory):
#   laws-brief.sh --laws-file <file with the owner's words> [--tree <tree>] [--name <slice>]
#       a brief that states those laws in the tree and writes their checks
#   laws-brief.sh --refresh [--tree <tree>] [--name <slice>]
#       a brief that deals with what `lib/laws/setup.sh check` says needs a look
#   [--out <file>]   default: dispatch/prompts/<slice>.md      [--minutes <n>]  default 45
#
# It writes one file and prints how to dispatch it. It starts nothing.
set -euo pipefail
__realpath() {
  readlink -f "$1" 2>/dev/null && return 0
  if [ -d "$1" ]; then ( cd "$1" && pwd -P ); else ( cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$1")" ); fi
}
PLUGIN_DIR="$(cd "$(dirname "$(__realpath "${BASH_SOURCE[0]}")")/../.." && pwd)"
TEMPLATE="${PLUGIN_DIR}/templates/mentor/laws-brief.template.md"
ROOT="${SS_CONDUCT_ROOT:-$PWD/.specswarm/conduct}"
LAWS_FILE=""; TREE=""; NAME=""; OUT=""; REFRESH=""; MINUTES=45
while [ $# -gt 0 ]; do
  case "$1" in
    --laws-file) LAWS_FILE="$2"; shift 2 ;;
    --tree)      TREE="$2";      shift 2 ;;
    --name)      NAME="$2";      shift 2 ;;
    --out)       OUT="$2";       shift 2 ;;
    --minutes)   MINUTES="$2";   shift 2 ;;
    --refresh)   REFRESH=1;      shift ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done
cfg() { [ -f "$ROOT/config" ] || return 0; { grep -a -E "^${1}=" "$ROOT/config" 2>/dev/null || true; } | head -n1 | cut -d= -f2-; }
[ -n "$TREE" ] || TREE="$(cfg BUILDER_DIR)"
if [ -z "$TREE" ] || [ ! -e "$TREE/.git" ]; then
  echo "laws-brief.sh: name the builder tree with --tree (or run this from the mentor directory, whose config has BUILDER_DIR)" >&2
  exit 2
fi
TREE="$(__realpath "$TREE")"
case "$MINUTES" in ""|*[!0-9]*) MINUTES=45 ;; esac
MINUTES=$((10#$MINUTES)); [ "$MINUTES" -gt 0 ] || MINUTES=45
# A tree the config protects (NEVER_BUILD_IN, usually because its .env reaches something real): the
# dispatcher would refuse the brief. Say so now, before a brief names that tree.
__oldifs="$IFS"; IFS=':'
for __never in $(cfg NEVER_BUILD_IN); do
  IFS="$__oldifs"
  if [ -d "$__never" ] && [ "$(__realpath "$__never")" = "$TREE" ]; then
    echo "laws-brief.sh: ${TREE} is listed under NEVER_BUILD_IN in the config, so no builder may work there." >&2
    echo "  Name a worktree of that repository instead: --tree <worktree>   (git -C \"${TREE}\" worktree add ../<name> -b chore/<name>)" >&2
    exit 2
  fi
done
IFS="$__oldifs"
OWNER="$(cfg OWNER)"; [ -n "$OWNER" ] || OWNER="the owner"
if [ -n "$REFRESH" ]; then
  [ -n "$NAME" ] || NAME="laws-refresh-$(date +%Y%m%d-%H%M)"
  if [ ! -f "$TREE/.specswarm/laws.md" ]; then
    echo "laws-brief.sh: $TREE has no .specswarm/laws.md, so there is nothing to refresh. State the laws first: --laws-file <file>" >&2
    exit 2
  fi
  NEEDS="$(bash "${PLUGIN_DIR}/lib/laws/setup.sh" check --root "$TREE" 2>/dev/null || true)"
  if [ -z "$NEEDS" ]; then
    echo "laws-brief.sh: the stack-law setup in $TREE is current. Nothing to do, no brief written."
    exit 0
  fi
  TITLE="bring the stack-law setup up to date"
  PRECONDITION="\`bash ${PLUGIN_DIR}/lib/laws/setup.sh check --root .\` still prints what is quoted under THE SLICE. If it prints nothing, the setup is current: report that and stop."
  SLICE_FILE="$(mktemp)"
  {
    echo "The stack-law setup in this tree needs a look. This is what \`setup.sh check\` said when the mentor wrote this brief:"
    echo
    printf '%s\n' "$NEEDS" | sed 's/^/    /'
    echo
    echo "**Your first command is \`bash ${PLUGIN_DIR}/lib/laws/setup.sh check --root .\`. Paste all of its output into your report before you change anything.** That list is your work. Do NOT begin with \`setup.sh install\`: it writes a new stamp, and a new stamp makes the lines below disappear without anyone having settled them."
    echo
    echo "Three kinds of line are the owner's to settle, not yours: the owner's words of a law changed, the runner was edited by hand, a dependency moved to a new major version. **If the list holds one of those: leave the stamp alone.** Do not run \`setup.sh install\` or \`setup.sh stamp\`, do the other lines' work, quote each such line under the decisions line of your report, and expect gate 3 to print it still. That is the right end of this run."
    echo
    echo "Everything else is yours, the way Step 6.9 describes: a law without a check gets its check and its proof (L3, L4), a check without a ledger is frozen (L5), \"nothing runs the stack-law check\" means wire it into lint, test or CI (L6). Only when no owner's line is in the list: \`setup.sh install\` for a newer runner, and L9 to stamp at the end. No law is added or reworded in this run: the owner's words in \`.specswarm/laws.md\` stay exactly as they are."
  } > "$SLICE_FILE"
else
  [ -n "$NAME" ] || NAME="laws-setup"
  if [ -z "$LAWS_FILE" ] || [ ! -s "$LAWS_FILE" ]; then
    echo "laws-brief.sh: --laws-file must name a file that holds the owner's laws in their own words (or use --refresh)" >&2
    exit 2
  fi
  LAWS_FILE="$(__realpath "$LAWS_FILE")"
  TITLE="state the owner's stack laws and write their checks"
  PRECONDITION="\`${LAWS_FILE}\` exists, is not empty, and holds the owner's rules in their own words. It lies outside this tree: read it, do not copy the file itself into the repo."
  SLICE_FILE="$(mktemp)"
  {
    echo "State every law in \`${LAWS_FILE}\` in this repo's \`.specswarm/laws.md\`, write its check, prove the check on a planted mistake, freeze the old sites, and wire the check into what the project already runs (lint, test or CI)."
    echo
    echo "The owner's words, as the mentor recorded them (the file above is the source; this copy is for the reviewer who reads this brief):"
    echo
    sed 's/^/    /' "$LAWS_FILE"
  } > "$SLICE_FILE"
fi
if [ -n "$(git -C "$TREE" remote 2>/dev/null)" ]; then
  PUSH_LINE="Push that branch when the gates pass. Never push the main branch."
else
  PUSH_LINE="This repository has no remote: do not push. Commit on the branch and stop there."
fi
case "$NAME" in *[!A-Za-z0-9._-]*) echo "laws-brief.sh: --name may hold letters, digits, dot, dash and underscore only" >&2; rm -f "$SLICE_FILE"; exit 2 ;; esac
[ -n "$OUT" ] || OUT="$PWD/dispatch/prompts/${NAME}.md"
mkdir -p "$(dirname "$OUT")"
# Fill the template. The slice text is spliced in by python: it holds the owner's words, which no
# sed replacement may touch.
python3 - "$TEMPLATE" "$OUT" "$SLICE_FILE" "$NAME" "$TITLE" "$TREE" "chore/${NAME}" "$PRECONDITION" "$PLUGIN_DIR" "$MINUTES" "$PUSH_LINE" "$OWNER" "$(date +%Y-%m-%d)" <<'PYEOF'
import sys
template, out, slice_file, name, title, tree, branch, pre, plugin, minutes, push_line, owner, today = sys.argv[1:14]
text = open(template, encoding="utf-8").read()
slice_text = open(slice_file, encoding="utf-8", errors="replace").read().rstrip("\n")
for key, value in (("{{SLICE}}", name), ("{{TITLE}}", title), ("{{BUILDER_DIR}}", tree), ("{{BRANCH}}", branch),
                   ("{{PRECONDITION}}", pre), ("{{PLUGIN_DIR}}", plugin), ("{{BUDGET_MINUTES}}", minutes),
                   ("{{PUSH_LINE}}", push_line), ("{{OWNER}}", owner), ("{{TODAY}}", today)):
    text = text.replace(key, value)
text = text.replace("{{SLICE_TEXT}}", slice_text)     # last, so nothing inside the owner's words is taken for a placeholder
open(out, "w", encoding="utf-8").write(text)
PYEOF
rm -f "$SLICE_FILE"
echo "wrote ${OUT}"
echo "read it, then dispatch it (in the background):"
echo "  bash \"${PLUGIN_DIR}/lib/conduct/dispatch.sh\" ${NAME} --dir \"${TREE}\" --timeout $((MINUTES * 60 + 600)) < \"${OUT}\""
