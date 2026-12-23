#!/usr/bin/env bash
# SpecSwarm Mentor Scaffold (v7.18.0; v7.22.0 adds the owner, the owner's words,
# what it noticed about the builder tree, and a second run that brings an
# existing mentor directory up to date)
#
# Stamps out a mentor directory: the kickoff role file, escalation boundary,
# parking lot, conduct config, and the SessionStart hook that makes the mentor
# role structural (not a paste-after-every-/clear ritual).
#
# Usage:
#   scaffold.sh --project-name <name> --builder-dir <path> [--owner <name>]
#               [--words on|off] [--lean on|off] [--target <dir>]
#
#   --owner   who answers the builders' questions. It names the "DECISIONS FOR"
#             line of every report, STATUS.md and the words file.
#   --words   on (default): keep the owner's longer messages to the mentor, word
#             for word, in .specswarm/mentor/owner-words.md, and load that file
#             through the mentor directory's CLAUDE.md. off: do not.
#   --lean    on (default on a first run): builders start without the owner's
#             plugins and MCP servers. On a second run it is used only for a
#             config that has no LEAN line.
#
# It never overwrites. The first run creates what is missing. A SECOND run in a
# directory that is already a mentor directory changes no line of yours either:
#   - settings the current template has and your config lacks are appended, each
#     with its comment. LEAN and WORDS change what builders and the mentor are
#     given, so they are appended only when --lean / --words say which way;
#   - if your MENTOR-KICKOFF.md is not the current template's, the current one is
#     written beside it as MENTOR-KICKOFF.md.new for you to compare.
set -euo pipefail

__realpath() {
  readlink -f "$1" 2>/dev/null && return 0
  if [ -d "$1" ]; then ( cd "$1" && pwd -P ); else ( cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd -P)" "$(basename "$1")" ); fi
}
PLUGIN_DIR="$(cd "$(dirname "$(__realpath "${BASH_SOURCE[0]}")")/../.." && pwd)"
TEMPLATES="${PLUGIN_DIR}/templates/mentor"
WORDS_PY="${PLUGIN_DIR}/lib/mentor/words.py"

PROJECT_NAME=""
BUILDER_DIR=""
OWNER=""
WORDS=""
LEAN=""
TARGET="$PWD"
while [ $# -gt 0 ]; do
  case "$1" in
    --project-name) PROJECT_NAME="$2"; shift 2 ;;
    --builder-dir)  BUILDER_DIR="$2";  shift 2 ;;
    --owner)        OWNER="$2";        shift 2 ;;
    --words)        WORDS="$2";        shift 2 ;;
    --lean)         LEAN="$2";         shift 2 ;;
    --target)       TARGET="$2";       shift 2 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$PROJECT_NAME" ] || [ -z "$BUILDER_DIR" ]; then
  echo "usage: scaffold.sh --project-name <name> --builder-dir <path> [--owner <name>] [--words on|off] [--lean on|off] [--target <dir>]" >&2
  exit 2
fi
for __v in "$WORDS" "$LEAN"; do
  case "$__v" in ""|on|off) ;; *) echo "ERROR: --words and --lean take on or off (got '$__v')" >&2; exit 2 ;; esac
done
if [ ! -d "$BUILDER_DIR" ] || [ ! -e "$BUILDER_DIR/.git" ]; then
  echo "ERROR: --builder-dir '$BUILDER_DIR' is not an existing git tree" >&2
  exit 2
fi
BUILDER_DIR="$(__realpath "$BUILDER_DIR")"
mkdir -p "$TARGET"
TARGET="$(__realpath "$TARGET")"
CONFIG="${TARGET}/.specswarm/conduct/config"
SECOND_RUN=""
[ -f "$CONFIG" ] && SECOND_RUN=1
# The owner's name goes into file contents through sed and into a KEY=VALUE line: keep it to one plain line.
OWNER="$(printf '%s' "$OWNER" | tr -d '\n\r&|\\' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
SAME_TREE=""
[ "$BUILDER_DIR" = "$TARGET" ] && SAME_TREE=1

CREATED=""
KEPT=""
NOTES=""
note() { NOTES="${NOTES}$1
"; }

# A project name or a path goes into sed's replacement: "R&D" must come out as "R&D".
__esc() { printf '%s' "$1" | sed -e 's/[&|\\]/\\&/g'; }

# __stamp <template> <dest> — instantiate a template unless dest exists
__stamp() {
  local tpl="$1" dest="$2"
  if [ -e "$dest" ]; then
    KEPT="${KEPT}${dest}
"
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  sed -e "s|{{PROJECT_NAME}}|$(__esc "$PROJECT_NAME")|g" \
      -e "s|{{BUILDER_DIR}}|$(__esc "$BUILDER_DIR")|g" \
      "$tpl" > "$dest"
  CREATED="${CREATED}${dest}
"
}

__stamp "${TEMPLATES}/mentor-kickoff.template.md"      "${TARGET}/MENTOR-KICKOFF.md"
__stamp "${TEMPLATES}/escalation-boundary.template.md" "${TARGET}/process/escalation-boundary.md"
__stamp "${TEMPLATES}/parking-lot.template.md"         "${TARGET}/process/PARKING-LOT.md"
__stamp "${TEMPLATES}/conduct-config.template"         "$CONFIG"
__stamp "${TEMPLATES}/mentor-role-hook.template.sh"    "${TARGET}/.claude/hooks/mentor-role.sh"
chmod +x "${TARGET}/.claude/hooks/mentor-role.sh" 2>/dev/null || true

mkdir -p "${TARGET}/.specswarm/conduct/runs" "${TARGET}/.specswarm/conduct/locks" \
         "${TARGET}/dispatch/prompts"

# ── The config: the owner, the words switch, and (second run) newer settings ─
# First run: the fresh config gets the owner's name and the words switch.
# Second run: no line of yours that says something is changed (an OWNER= with
# nothing after it is filled in, and reported). Settings the template has and your
# config lacks are appended with their comments. LEAN and WORDS are appended
# only when the caller said which way.
if [ -z "$SECOND_RUN" ] && [ -z "$WORDS" ]; then WORDS=on; fi
if [ -n "$SAME_TREE" ] && [ "$WORDS" = "on" ]; then
  WORDS=off
  note "The owner's words are OFF: the mentor directory is also the builder tree, so its CLAUDE.md is the builders' own and the words would load into every builder. Keep the builder repo in a folder below the mentor directory to use them."
fi
CONFIG_RESULT=$(python3 - "$CONFIG" "${TEMPLATES}/conduct-config.template" "${SECOND_RUN:-0}" "$OWNER" "$WORDS" "$LEAN" "$BUILDER_DIR" <<'PYEOF'
import re, sys
config, template, second, owner, words, lean, builder = sys.argv[1:8]
key_re = re.compile(r"^([A-Z][A-Z0-9_]*)=(.*)$")
text = open(config, encoding="utf-8", errors="surrogateescape", newline="").read()   # every byte and line ending is kept
nl = "\r\n" if "\r\n" in text else "\n"
have = set(m.group(1) for m in (key_re.match(l) for l in text.splitlines()) if m)
if second != "1":
    # a fresh copy of the template: fill in what the caller gave
    out = []
    for line in text.splitlines():
        m = key_re.match(line)
        if m and m.group(1) == "OWNER" and owner:
            line = "OWNER=" + owner
        elif m and m.group(1) == "WORDS" and words:
            line = "WORDS=" + words
        elif m and m.group(1) == "LEAN" and lean:
            line = "LEAN=" + lean
        out.append(line)
    open(config, "w", encoding="utf-8", errors="surrogateescape").write("\n".join(out) + "\n")
    print("fresh")
    sys.exit(0)
# second run: collect each template key with the comment block above it
blocks, pending = [], []
for line in open(template, encoding="utf-8").read().splitlines():
    m = key_re.match(line)
    if m:
        blocks.append((m.group(1), m.group(2), pending))
        pending = []
    elif line.startswith("#") or not line.strip():
        pending.append(line)
    else:
        pending = []
added, waiting, tail, filled = [], [], [], []
choices = {"LEAN": lean, "WORDS": words}
for key, value, comment in blocks:
    if key in have:
        continue
    if key in choices:
        if not choices[key]:
            waiting.append(key)
            continue
        value = choices[key]
    elif key == "BUILDER_DIR":
        value = builder
    elif key == "OWNER":
        value = owner
    while comment and not comment[0].strip():
        comment = comment[1:]
    tail += [""] + comment + ["%s=%s" % (key, value)]
    added.append(key)
if owner and "OWNER" in have and re.search(r"(?m)^OWNER=[ \t]*(?=\r?$)", text):
    text = re.sub(r"(?m)^OWNER=[ \t]*(?=\r?$)", lambda m: "OWNER=" + owner, text, count=1)   # an empty value says nothing yet
    filled.append("OWNER")
if tail or filled:
    if tail:
        text = text + ("" if text.endswith("\n") or not text else nl) + nl + "# ── added by /ss:mentor-init on a later run: settings newer than this file ──" + nl.join(tail) + nl
    open(config, "w", encoding="utf-8", errors="surrogateescape", newline="").write(text)
print("added:%s|filled:%s|waiting:%s" % (",".join(added), ",".join(filled), ",".join(waiting)))
PYEOF
) || CONFIG_RESULT="error"
cfg() { { grep -a -E "^${1}=" "$CONFIG" 2>/dev/null || true; } | head -n1 | cut -d= -f2-; }
# The config is the one place that says who the owner is. A name given here never replaces one that is there.
CFG_OWNER="$(cfg OWNER)"
if [ -n "$OWNER" ] && [ -n "$CFG_OWNER" ] && [ "$OWNER" != "$CFG_OWNER" ]; then
  note "The config already names ${CFG_OWNER} as the owner. It was not changed to ${OWNER}: edit the OWNER line in .specswarm/conduct/config if it should be."
fi
[ -n "$CFG_OWNER" ] && OWNER="$CFG_OWNER"
if [ -n "$SECOND_RUN" ]; then
  CFG_TREE="$(cfg BUILDER_DIR)"
  if [ -n "$CFG_TREE" ] && [ "$CFG_TREE" != "$BUILDER_DIR" ]; then
    note "The config names ${CFG_TREE} as the builder tree, not ${BUILDER_DIR}. It was not changed: edit the BUILDER_DIR line in .specswarm/conduct/config if it should be. What is noticed below is about ${BUILDER_DIR}."
  fi
  for __kv in "WORDS:$WORDS:--words" "LEAN:$LEAN:--lean"; do
    __k="${__kv%%:*}"; __rest="${__kv#*:}"; __want="${__rest%%:*}"; __flag="${__rest#*:}"
    __is="$(cfg "$__k" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    if [ -n "$__want" ] && [ -n "$__is" ] && [ "$__is" != "$__want" ]; then
      note "The config already says ${__k}=${__is}. ${__flag} ${__want} did not change it: edit that line in .specswarm/conduct/config if it should be."
    fi
  done
fi

# ── Wire the SessionStart hook into .claude/settings.json ────────────────────
# Merge, never clobber: python3 preserves whatever hooks/settings already exist
# and is a no-op if our hook command is already registered.
SETTINGS="${TARGET}/.claude/settings.json"
HOOK_RESULT=$(python3 - "$SETTINGS" <<'PYEOF'
import json, os, sys
path = sys.argv[1]
cmd = "$CLAUDE_PROJECT_DIR/.claude/hooks/mentor-role.sh"
data = {}
if os.path.exists(path):
    try:
        with open(path) as f:
            data = json.load(f)
    except Exception:
        print("unparseable")   # never risk clobbering a hand-edited file
        sys.exit(0)
hooks = data.setdefault("hooks", {})
entries = hooks.setdefault("SessionStart", [])
for e in entries:
    for h in e.get("hooks", []):
        if h.get("command") == cmd:
            print("already-wired")
            sys.exit(0)
entries.append({"hooks": [{"type": "command", "command": cmd}]})
with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
print("wired")
PYEOF
)

# ── The owner's words (v7.22.0) ──────────────────────────────────────────────
# WHY: when a long mentor session is summarized, the owner's rulings survive as
# labels and the reasons are lost. The words file is the owner's own side of the
# conversation, word for word, loaded through the mentor directory's CLAUDE.md.
# The plugin's hooks keep it current; here it is only switched on.
# The block goes into CLAUDE.md on a first run, or when this run was told `--words on`. A block the
# owner took out is never put back by a later run that was not asked to: the block itself says
# "remove this whole block to stop loading the file".
WORDS_RESULT=""
if [ "$(cfg WORDS | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" = "on" ] && [ -f "$WORDS_PY" ]; then
  if [ -z "$SECOND_RUN" ] || [ "$WORDS" = "on" ]; then
    if WORDS_RESULT=$(python3 "$WORDS_PY" link --root="$TARGET" --owner="$OWNER" --builder="$BUILDER_DIR" 2>&1); then
      python3 "$WORDS_PY" build --quiet --root="$TARGET" --owner="$OWNER" >/dev/null 2>&1 || true
    fi
  elif ! grep -q -E '^[[:space:]]*@\.specswarm/mentor/owner-words\.md' "$TARGET/CLAUDE.md" 2>/dev/null; then
    note "The config says WORDS=on, but CLAUDE.md here does not load the words file, so the mentor does not have it. To load it, run this again with --words on. To stop collecting, set WORDS=off in .specswarm/conduct/config."
  fi
fi

# ── A second run: is the kickoff the current template's? ─────────────────────
KICKOFF_NEW=""
if [ -n "$SECOND_RUN" ] && [ -f "${TARGET}/MENTOR-KICKOFF.md" ]; then
  if grep -q 'kickoff template: v7.22.0' "${TARGET}/MENTOR-KICKOFF.md" 2>/dev/null; then
    :
  elif [ -e "${TARGET}/MENTOR-KICKOFF.md.new" ]; then
    KICKOFF_NEW=there
  else
    sed -e "s|{{PROJECT_NAME}}|$(__esc "$PROJECT_NAME")|g" -e "s|{{BUILDER_DIR}}|$(__esc "$BUILDER_DIR")|g" \
        "${TEMPLATES}/mentor-kickoff.template.md" > "${TARGET}/MENTOR-KICKOFF.md.new"
    KICKOFF_NEW=1
  fi
fi

# ── What the builder tree looks like today ───────────────────────────────────
# Each of these cost a real run something: a builder in a worktree could not see
# a spec that was never committed; a tree's .env reached the owner's real
# database; a brief ordered a push in a repo that had no remote.
ENV_FILES=$(cd "$BUILDER_DIR" && ls -a 2>/dev/null | grep -E '^\.env(\..*)?$' | grep -v -E '\.(example|sample|template|dist)$' | tr '\n' ' ' | sed -e 's/[[:space:]]*$//' || true)
if [ -n "$ENV_FILES" ]; then
  note "The builder tree holds ${ENV_FILES}. Builders run with full permissions and can read it. If it reaches a real database or holds live keys: keep builders out of that tree (NEVER_BUILD_IN in the config) and give each worktree its own local-only .env. Tell every brief that tests use a test database only."
fi
DIRTY=$(git -C "$BUILDER_DIR" status --porcelain 2>/dev/null | wc -l | tr -d ' ' || true)
if [ "${DIRTY:-0}" != "0" ]; then
  note "${DIRTY} path(s) in the builder tree are not committed. A builder that works in a worktree or on a fresh branch sees only what is committed: commit a spec before you brief from it."
fi
if [ -z "$(git -C "$BUILDER_DIR" remote 2>/dev/null)" ]; then
  note "The builder repo has no remote. Do not order a push in a brief until it has one."
fi
if [ ! -f "$BUILDER_DIR/.specswarm/laws.md" ]; then
  note "The builder repo has no stack laws yet (the owner's rules for the codebase, each with a check that fails when the rule is broken). /ss:mentor-init step 4 states them with the owner and has a builder write the checks."
fi

# ── Report ───────────────────────────────────────────────────────────────────
PLUGIN_VERSION=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${PLUGIN_DIR}/.claude-plugin/plugin.json" 2>/dev/null | head -n1)
printf 'specswarm %s\nwritten %s\n' "${PLUGIN_VERSION:-unknown}" "$(date +%Y-%m-%d)" > "${TARGET}/.specswarm/conduct/.kit" 2>/dev/null || true

if [ -n "$SECOND_RUN" ]; then
  echo "Mentor directory '${PROJECT_NAME}' → ${TARGET} (already set up: no file and no setting of yours was replaced)"
else
  echo "Mentor scaffold for '${PROJECT_NAME}' → ${TARGET}"
fi
echo "  builder tree: ${BUILDER_DIR}"
[ -n "$OWNER" ] && echo "  owner:        ${OWNER}"
printf '%s' "$CREATED" | while IFS= read -r f; do if [ -n "$f" ]; then echo "  created: ${f#"$TARGET"/}"; fi; done
printf '%s' "$KEPT"    | while IFS= read -r f; do if [ -n "$f" ]; then echo "  kept:    ${f#"$TARGET"/} (existing, untouched)"; fi; done
case "$HOOK_RESULT" in
  wired)         echo "  hook:    SessionStart mentor-role hook wired into .claude/settings.json" ;;
  already-wired) echo "  hook:    SessionStart mentor-role hook already wired" ;;
  unparseable)   echo "  hook:    ⚠️  .claude/settings.json exists but is not valid JSON — add this hook manually:"
                 echo '           {"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"$CLAUDE_PROJECT_DIR/.claude/hooks/mentor-role.sh"}]}]}}' ;;
esac
case "$CONFIG_RESULT" in
  fresh|"") ;;
  error) echo "  config:  ⚠️  the config could not be read or updated; nothing in it was changed" ;;
  *)
    __added="${CONFIG_RESULT#added:}"; __added="${__added%%|*}"
    __filled="${CONFIG_RESULT#*filled:}"; __filled="${__filled%%|*}"
    __waiting="${CONFIG_RESULT##*waiting:}"
    [ -n "$__filled" ]  && echo "  config:  filled in ${__filled}, which was empty"
    [ -n "$__added" ]   && echo "  config:  appended settings your config did not have: $(printf '%s' "$__added" | sed 's/,/, /g') (each with its comment, at the end of the file)"
    [ -n "$__waiting" ] && echo "  config:  NOT set, because they change what builders or the mentor are given: $(printf '%s' "$__waiting" | sed 's/,/, /g'). Ask the owner, then run again with $(printf '%s' "$__waiting" | tr ',' '\n' | sed -e 's/^LEAN$/--lean on|off/' -e 's/^WORDS$/--words on|off/' | tr '\n' ' ' | sed 's/ $//')"
    [ -z "$__added" ] && [ -z "$__filled" ] && [ -z "$__waiting" ] && echo "  config:  has every current setting"
    ;;
esac
if [ -n "$WORDS_RESULT" ]; then printf '%s\n' "$WORDS_RESULT" | head -n 4 | sed 's/^/  words:   /'; fi
if [ "$KICKOFF_NEW" = "1" ]; then
  echo "  kickoff: yours is not the current template. The current one was written to MENTOR-KICKOFF.md.new: compare (diff MENTOR-KICKOFF.md MENTOR-KICKOFF.md.new), take what you want, delete the .new file."
  echo "           To stop this offer, put the comment <!-- kickoff template: v7.22.0 --> anywhere in your MENTOR-KICKOFF.md."
elif [ "$KICKOFF_NEW" = "there" ]; then
  echo "  kickoff: yours is not the current template, and MENTOR-KICKOFF.md.new from an earlier run is still there (left as it is)."
  echo "           To stop this offer, put the comment <!-- kickoff template: v7.22.0 --> anywhere in your MENTOR-KICKOFF.md."
fi
if [ -n "$NOTES" ]; then
  echo "  noticed:"
  printf '%s' "$NOTES" | while IFS= read -r n; do if [ -n "$n" ]; then echo "    - ${n}"; fi; done
fi
exit 0
