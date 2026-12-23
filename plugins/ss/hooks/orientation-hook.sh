#!/bin/bash
# SpecSwarm SessionStart Orientation Hook
# Surfaces a one-line context primer when a Claude session opens in a SpecSwarm-managed repo.
# Silent on non-SpecSwarm repos — never noisy, never blocks.

set -e

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
STATE_FILE="${REPO_ROOT}/.specswarm/build-loop.state"

# Stack laws (v7.20.0). One line when the stack-law setup needs a look, nothing
# when it is current, and no work at all in a repo that has no laws. This only
# reads: a session-start hook never writes into the repo.
LAWS_LINE=""
if [ -f "${REPO_ROOT}/.specswarm/laws.md" ]; then
  LAWS_SETUP="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/laws/setup.sh"
  if [ -f "$LAWS_SETUP" ]; then
    LAWS_LINE=$(bash "$LAWS_SETUP" check --root "$REPO_ROOT" --line 2>/dev/null || true)
  fi
fi

# Conduct (v7.21.0). In a mentor directory (the folder that holds
# .specswarm/conduct): one line on what is running there and what waits on the
# owner. It only reads: `status.sh --line` writes nothing.
CONDUCT_LINE=""
CONDUCT_FOUND=""
for CONDUCT_HOME in "$PWD" "$REPO_ROOT"; do
  if [ -f "${CONDUCT_HOME}/.specswarm/conduct/config" ]; then
    CONDUCT_FOUND=1
    CONDUCT_STATUS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/lib/conduct/status.sh"
    if [ -f "$CONDUCT_STATUS" ]; then
      CONDUCT_LINE=$(cd "$CONDUCT_HOME" && bash "$CONDUCT_STATUS" --line 2>/dev/null || true)
    fi
    break
  fi
done
[ -n "$CONDUCT_FOUND" ] || CONDUCT_HOME=""
if [ -n "$CONDUCT_LINE" ]; then
  if [ -n "$LAWS_LINE" ]; then LAWS_LINE="${LAWS_LINE} ${CONDUCT_LINE}"; else LAWS_LINE="$CONDUCT_LINE"; fi
fi

# Mentor directory (v7.22.0). Two more lines there, both read-only except that the
# owner's words file is brought up to date first (it lives under .specswarm/mentor/):
#   - "Mentor memory: …": the state of the owner's words file, when the config says WORDS=on
#   - "Stack laws in <tree>: …": whether the builder tree's stack-law setup needs a look.
#     The laws live in the builder's repo, not here, so the line above (for this folder) is silent.
if [ -n "$CONDUCT_HOME" ] && [ -f "${CONDUCT_HOME}/.specswarm/conduct/config" ]; then
  MENTOR_CFG="${CONDUCT_HOME}/.specswarm/conduct/config"
  mcfg() { { grep -a -E "^${1}=" "$MENTOR_CFG" 2>/dev/null || true; } | head -n1 | cut -d= -f2-; }
  SS_PLUGIN="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  MENTOR_LINES=""
  case "$(mcfg WORDS | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')" in
    on)
      if [ -f "$SS_PLUGIN/lib/mentor/words.py" ] && command -v python3 >/dev/null 2>&1; then
        TRANSCRIPT=""
        if [ ! -t 0 ]; then
          HOOK_INPUT=$(cat 2>/dev/null || true)
          TRANSCRIPT=$(printf '%s' "$HOOK_INPUT" | jq -r '.transcript_path // empty' 2>/dev/null || true)
        fi
        CLAUDE_PROJECT_DIR="$CONDUCT_HOME" bash "$SS_PLUGIN/hooks/mentor-words-hook.sh" </dev/null >/dev/null 2>&1 || true
        MENTOR_LINES=$(python3 "$SS_PLUGIN/lib/mentor/words.py" health --line --root="$CONDUCT_HOME" --owner="$(mcfg OWNER)" --transcript="$TRANSCRIPT" 2>/dev/null || true)
      fi
      ;;
  esac
  BUILDER_TREE="$(mcfg BUILDER_DIR)"
  # (when the builder tree IS this folder, the line near the top of this hook has already said it)
  if [ -n "$BUILDER_TREE" ] && [ -d "$BUILDER_TREE" ] && [ "$(cd "$BUILDER_TREE" 2>/dev/null && pwd -P)" != "$(cd "$CONDUCT_HOME" 2>/dev/null && pwd -P)" ] \
     && [ -f "$BUILDER_TREE/.specswarm/laws.md" ] && [ -f "$SS_PLUGIN/lib/laws/setup.sh" ]; then
    # for a mentor the remedy is a builder with the refresh brief, not /ss:init in this folder
    TREE_LAWS=$(bash "$SS_PLUGIN/lib/laws/setup.sh" check --root "$BUILDER_TREE" --line 2>/dev/null | sed -e 's| Run /ss:init --laws\.$| Send a builder with the refresh brief (/ss:mentor-init, step 4).|' || true)
    if [ -n "$TREE_LAWS" ]; then
      MENTOR_LINES="${MENTOR_LINES}${MENTOR_LINES:+ }In the builder tree $(basename "$BUILDER_TREE"): ${TREE_LAWS}"
    fi
  fi
  if [ -n "$MENTOR_LINES" ]; then
    if [ -n "$LAWS_LINE" ]; then LAWS_LINE="${LAWS_LINE} ${MENTOR_LINES}"; else LAWS_LINE="$MENTOR_LINES"; fi
  fi
fi

# emit <message>: the message goes to the person; the stack-law line and the
# conduct line also go to the model, so that whoever starts work in this session
# knows about them.
emit() {
  if [ -z "$1" ]; then
    echo '{"decision": "approve"}'
  elif [ -n "$LAWS_LINE" ]; then
    jq -n -c --arg msg "$1" --arg ctx "$LAWS_LINE" \
      '{decision: "approve", systemMessage: $msg, hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $ctx}}'
  else
    jq -n -c --arg msg "$1" '{decision: "approve", systemMessage: $msg}'
  fi
}

# No active build state: only the stack-law line, if there is one
if [ ! -f "$STATE_FILE" ]; then
  emit "$LAWS_LINE"
  exit 0
fi

# Read state — silent approve if file is corrupt
FEATURE_DESC=$(jq -r '.feature_description // ""' "$STATE_FILE" 2>/dev/null || echo "")
PHASE=$(jq -r '.current_phase // ""' "$STATE_FILE" 2>/dev/null || echo "")
FEATURE_NUM=$(jq -r '.feature_num // ""' "$STATE_FILE" 2>/dev/null || echo "")
ACTIVE=$(jq -r '.active // false' "$STATE_FILE" 2>/dev/null || echo "false")
BRANCH=$(jq -r '.branch_name // ""' "$STATE_FILE" 2>/dev/null || echo "")

if [ -z "$FEATURE_DESC" ] && [ -z "$PHASE" ]; then
  emit "$LAWS_LINE"
  exit 0
fi

# Try to find the feature directory and read tasks.md to surface last/next task
LAST_TASK=""
NEXT_TASK=""
if [ -n "$FEATURE_NUM" ]; then
  FEATURES_DIR="${REPO_ROOT}/.specswarm/features"
  FEATURE_DIR=""
  if [ -d "$FEATURES_DIR" ]; then
    FEATURE_DIR=$(find "$FEATURES_DIR" -maxdepth 1 -type d -name "${FEATURE_NUM}-*" 2>/dev/null | head -n 1)
  fi
  if [ -n "$FEATURE_DIR" ] && [ -f "$FEATURE_DIR/tasks.md" ]; then
    # Last completed task: most recent line matching "[x]"
    LAST_TASK=$(grep -E '^\s*-\s*\[x\]' "$FEATURE_DIR/tasks.md" 2>/dev/null | tail -n 1 | sed -E 's/^\s*-\s*\[x\]\s*//' | head -c 80)
    # Next pending task: first line matching "[ ]"
    NEXT_TASK=$(grep -E '^\s*-\s*\[ \]' "$FEATURE_DIR/tasks.md" 2>/dev/null | head -n 1 | sed -E 's/^\s*-\s*\[ \]\s*//' | head -c 80)
  fi
fi

# Build the orientation message — keep it to one line
MSG="🔄 SpecSwarm:"
[ -n "$FEATURE_DESC" ] && MSG="$MSG ${FEATURE_DESC:0:60}"
[ -n "$PHASE" ] && MSG="$MSG (phase: $PHASE)"
if [ "$ACTIVE" = "true" ]; then
  MSG="$MSG [active]"
fi
[ -n "$BRANCH" ] && MSG="$MSG • branch: $BRANCH"
[ -n "$LAST_TASK" ] && MSG="$MSG • last: \"$LAST_TASK\""
[ -n "$NEXT_TASK" ] && MSG="$MSG • next: \"$NEXT_TASK\""

if [ -n "$LAWS_LINE" ]; then
  MSG="$MSG"$'\n'"$LAWS_LINE"
fi

# Emit JSON safely with jq
emit "$MSG"

exit 0
