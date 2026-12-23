#!/bin/bash
# v7.22.0 mentor setup tests
#
# Behaviors under test:
#   [A] lib/mentor/words.py build: what counts as "the owner typed it", the
#       append-only archive, the prompt history as a second source, the budget,
#       masking of credentials, incremental and concurrent runs.
#   [B] words.py link / unlink: the CLAUDE.md block, an existing CLAUDE.md kept,
#       .gitignore inside a git repo, refusal when the mentor directory is the
#       builder tree.
#   [C] words.py health: the one line, and each thing that makes it say NEEDS A LOOK.
#   [D] hooks: mentor-words-hook.sh prints nothing and never fails, and does
#       nothing outside a mentor directory with WORDS=on; the session-start
#       hook's "Mentor memory" line and its line about the builder tree's laws.
#   [E] dispatch.sh: a CLAUDE.md that loads the owner's words is kept out of
#       every builder; the `laws:` line before a dispatch.
#   [F] scaffold.sh: the first run, what it notices, and a second run that
#       changes no line of the owner's.
#   [G] laws-brief.sh: the brief that has a builder write the checks.
#   [H] the shipped texts agree with the code.
#
# Hermetic: HOME, PATH and git config point into a scratch dir. No model call:
# the dispatcher tests use a stand-in `claude`, and refuse to run if the real
# one could be reached.
#
# Run:  bash plugins/ss/test-fixtures/v7.22-mentor-setup.sh
# Exit: 0 if all assertions pass, 1 otherwise, 2 if the stand-in cannot be guaranteed.

set -u

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT_DIR="$(cd "${PLUGIN_DIR}/../.." && pwd)"
WORDS="${PLUGIN_DIR}/lib/mentor/words.py"
SCAFFOLD="${PLUGIN_DIR}/lib/conduct/scaffold.sh"
DISPATCH="${PLUGIN_DIR}/lib/conduct/dispatch.sh"
LAWS_BRIEF="${PLUGIN_DIR}/lib/conduct/laws-brief.sh"
LAWS_SETUP="${PLUGIN_DIR}/lib/laws/setup.sh"
WORDS_HOOK="${PLUGIN_DIR}/hooks/mentor-words-hook.sh"
START_HOOK="${PLUGIN_DIR}/hooks/orientation-hook.sh"

PASS=0; FAIL=0; SKIP=0
ok()    { PASS=$((PASS+1)); }
bad()   { FAIL=$((FAIL+1)); echo "  ❌ $*"; }
skip()  { SKIP=$((SKIP+1)); echo "  ⏭  SKIPPED: $1"; }
has()   { if grep -qF -- "$2" "$1" 2>/dev/null; then ok; else bad "expected in $(basename "$1"): $2"; fi; }
hasnt() { if [ ! -f "$1" ]; then bad "the file to look in is not there: $1"; elif grep -qF -- "$2" "$1" 2>/dev/null; then bad "did not expect in $(basename "$1"): $2"; else ok; fi; }
hass()  { case "$1" in *"$2"*) ok ;; *) bad "${3:-text}: expected to find: $2 — got: $(printf '%s' "$1" | head -c 300)" ;; esac; }
hasnts() { case "$1" in *"$2"*) bad "${3:-text}: must not contain: $2" ;; *) ok ;; esac; }
eq()    { if [[ "$1" == "$2" ]]; then ok; else bad "${3:-value}: expected '$2', got '$1'"; fi; }

SCRATCH=$(mktemp -d)
T="$(cd "$SCRATCH" && pwd -P)"
trap 'rm -rf "$SCRATCH"' EXIT

# ── Hermetic ground rules ────────────────────────────────────────────────────
export HOME="$T/home"
mkdir -p "$HOME"
export SS_NOTIFY=off PYTHONDONTWRITEBYTECODE=1 SS_CONDUCT_STATUS_OWN_ONLY=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.invalid
export SS_CONDUCT_POLL_SECONDS=1 SS_CONDUCT_KILL_GRACE_SECONDS=1
unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_PLUGIN_ROOT CLAUDE_PROJECT_DIR CLAUDE_CONFIG_DIR SS_CONDUCT_ROOT SS_CONDUCT_NO_PROC 2>/dev/null || true
NOBUSY="no-such-test-run-$$"

SYS="$T/sys"
mkdir -p "$SYS" "$T/bin"
for src in /usr/bin /bin /usr/local/bin /opt/homebrew/bin; do
  [ -d "$src" ] && ln -s "$src"/* "$SYS"/ 2>/dev/null
done
rm -f "$SYS/claude"
cat > "$T/bin/claude" <<'STUB'
#!/usr/bin/env python3
"""Stand-in for the `claude` CLI: records what it was given and answers like a builder that changed nothing."""
import json, os, sys
argv = sys.argv[1:]
sys.stdin.read()
log = os.environ.get("STUB_LOG")
if log:
    with open(log, "a") as f:
        f.write(json.dumps({"argv": argv, "cwd": os.getcwd()}) + "\n")
sys.stdout.write(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "VERDICT: ok. stand-in\nDISPATCH_RESULT: ok\n",
                             "session_id": "11111111-2222-3333-4444-555555555555", "num_turns": 2, "total_cost_usd": 0.5}))
STUB
chmod +x "$T/bin/claude"
export PATH="$T/bin:$SYS"
if [ "$(command -v claude)" != "$T/bin/claude" ]; then echo "the stand-in claude is not the one on PATH: refusing to run"; exit 2; fi
if PATH="$SYS" command -v claude >/dev/null 2>&1; then echo "a real claude is reachable through the linked system tools: refusing to run"; exit 2; fi
if ! command -v python3 >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1; then
  skip "python3 or git is not on this machine"
  echo ""; echo "Results: 0 passed, 0 failed, 1 skipped"; exit 0
fi
for f in "$SCAFFOLD" "$LAWS_BRIEF" "$WORDS_HOOK" "$START_HOOK" "$DISPATCH"; do
  if SYNTAX=$(bash -n "$f" 2>&1); then ok; else bad "syntax error in ${f#"$ROOT_DIR"/}: $SYNTAX"; fi
done

slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
words() { python3 "$WORDS" "$@"; }
info()  { python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$1/.specswarm/mentor/build.json" "$2"; }
# say <file> <iso time> <text> [extra json fields]: one message as the owner types it
say() {
  python3 - "$@" <<'PY'
import json, sys
path, ts, text = sys.argv[1:4]
o = {"type": "user", "timestamp": ts, "sessionId": "s-1", "message": {"role": "user", "content": text}}
if len(sys.argv) > 4:
    o.update(json.loads(sys.argv[4]))
open(path, "a").write(json.dumps(o) + "\n")
PY
}
long() { python3 -c 'import sys; print((sys.argv[1] + " ") * int(sys.argv[2]))' "$1" "${2:-30}"; }

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[A] the words file"
M="$T/a/mentor"; mkdir -p "$M"
PD="$HOME/.claude/projects/$(slug "$M")"; mkdir -p "$PD"
C="$PD/aaaaaaaa-0000-0000-0000-000000000001.jsonl"
say "$C" "2026-11-01T10:00:00.000Z" "a short one"
say "$C" "2026-11-01T10:05:00.000Z" "$(long "The badge needs another name because riders read pro as a paid tier." 12)"
python3 - "$C" <<'PY'
import json, sys
def w(o): open(sys.argv[1], "a").write(json.dumps(o) + "\n")
base = {"type": "user", "sessionId": "s-1"}
w(dict(base, timestamp="2026-11-02T09:00:00.000Z", message={"role": "user", "content": [
    {"type": "text", "text": "My key is sk-abcdefghijklmnopqrstuvwxyz012345. " + "We cap at ten because the shop builds ten boards a week. " * 12},
    {"type": "tool_result", "tool_use_id": "x", "content": "TOOLOUTPUT " * 200}]}))
w(dict(base, timestamp="2026-11-02T09:01:00.000Z", message={"role": "user", "content": "<system-reminder>" + "REMINDERONLY " * 100 + "</system-reminder>"}))
w(dict(base, timestamp="2026-11-02T09:02:00.000Z", isCompactSummary=True, message={"role": "user", "content": "COMPACTSUMMARY " * 100}))
w(dict(base, timestamp="2026-11-02T09:03:00.000Z", isMeta=True, message={"role": "user", "content": "METAMESSAGE " * 100}))
w(dict(base, timestamp="2026-11-02T09:04:00.000Z", isSidechain=True, message={"role": "user", "content": "SIDECHAIN " * 100}))
w(dict(base, timestamp="2026-11-02T09:05:00.000Z", message={"role": "user", "content": "Grüße: 価格は据え置きです。 " * 40 + "<system-reminder>RIDEALONG</system-reminder>"}))
w({"type": "assistant", "timestamp": "2026-11-02T09:06:00.000Z", "message": {"role": "assistant", "content": [{"type": "text", "text": "ASSISTANTTEXT " * 100}]}})
w(dict(base, timestamp="2026-11-02T09:07:00.000Z", message={"role": "user", "content": "[Request interrupted by user]" + " x" * 400}))
# turns a program sent: a headless run started in this folder, and a notice written by the harness
w(dict(base, timestamp="2026-11-02T09:08:00.000Z", entrypoint="sdk-cli", promptSource="sdk", turnOrigin="sdk", message={"role": "user", "content": "HEADLESSPROMPT " * 100}))
w(dict(base, timestamp="2026-11-02T09:09:00.000Z", entrypoint="cli", promptSource="system", turnOrigin="task_notification", message={"role": "user", "content": "HARNESSNOTICE " * 100}))
w(dict(base, timestamp="2026-11-02T09:10:00.000Z", entrypoint="cli", turnOrigin="scheduled_wakeup", message={"role": "user", "content": "WAKEUPTEXT " * 100}))
open(sys.argv[1], "a").write("{this line is not json\n")
PY
words build --quiet --root "$M" --owner "Pat Lee"; eq "$?" 0 "build exits 0"
W="$M/.specswarm/mentor/owner-words.md"
has "$W" "# What Pat Lee has typed to you"
has "$W" "These are Pat Lee's longer messages"
has "$W" "The badge needs another name because riders read pro as a paid tier."
has "$W" "We cap at ten because the shop builds ten boards a week."
has "$W" "Grüße: 価格は据え置きです。"
for noise in "a short one" "TOOLOUTPUT" "REMINDERONLY" "COMPACTSUMMARY" "METAMESSAGE" "SIDECHAIN" "RIDEALONG" "ASSISTANTTEXT" "Request interrupted" "HEADLESSPROMPT" "HARNESSNOTICE" "WAKEUPTEXT"; do hasnt "$W" "$noise"; done
hasnt "$W" "sk-abcdefghijklmnopqrstuvwxyz012345"
has "$W" "My key is [masked: looked like a credential]."
hasnt "$M/.specswarm/mentor/archive/messages.jsonl" "sk-abcdefghijklmnopqrstuvwxyz012345"
has "$M/.specswarm/mentor/archive/messages.jsonl" "My key is [masked: looked like a credential]."
eq "$(info "$M" words_messages) $(info "$M" archive_messages) $(info "$M" masked_credentials) $(info "$M" words_left_out)" "3 4 1 0" "three long messages of four typed, one credential masked"
eq "$(grep -c '^\[20' "$W")" 3 "each message carries its date"
eq "$(awk '/^~~~~$/ { getline; print; exit }' "$W" | grep -c 'The badge')" 1 "oldest first"
eq "$(grep -c '^~~~~$' "$W")" 6 "each message sits between two lines of tildes"
# incremental: a new message is added once; a line still being written is left for the next run
say "$C" "2026-11-03T08:00:00.000Z" "$(long "Ship the booth first, the phone flow can wait until spring." 12)" '{"entrypoint": "cli", "promptSource": "typed", "turnOrigin": "human"}'
printf '{"type":"user","timestamp":"2026-11-03T08:05:00.000Z","sessionId":"s-1","message":{"role":"user","content":"HALFWRITTEN ' >> "$C"
words build --quiet --root "$M" --owner "Pat Lee"
eq "$(info "$M" added_this_run) $(info "$M" words_messages)" "1 4" "one new message"
hasnt "$W" "HALFWRITTEN"
python3 -c 'import sys; open(sys.argv[1], "a").write(("still typing " * 60) + "\"}}\n")' "$C"
words build --quiet --root "$M" --owner "Pat Lee"
has "$W" "HALFWRITTEN still typing"
words build --quiet --root "$M" --owner "Pat Lee"
eq "$(info "$M" added_this_run)" 0 "a run with nothing new adds nothing"
eq "$(python3 -c 'import json,sys; k=[json.loads(l)["key"] for l in open(sys.argv[1])]; print(len(k)==len(set(k)), len(k))' "$M/.specswarm/mentor/archive/messages.jsonl")" "True 6" "no message is archived twice"
# the archive outlives the conversation file, and the prompt history fills in for a file that is gone
rm -f "$C"
python3 - "$HOME/.claude/history.jsonl" "$M" <<'PY'
import json, sys
path, project = sys.argv[1:3]
rows = [
    {"display": "From the history only: " + "keep the old price through the season. " * 20, "timestamp": 1793000000000, "project": project, "sessionId": "gone-session"},
    {"display": "ANOTHERPROJECT " * 60, "timestamp": 1793000001000, "project": "/somewhere/else", "sessionId": "x"},
]
open(path, "a").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
words build --quiet --root "$M" --owner "Pat Lee"
has "$W" "The badge needs another name"
has "$W" "From the history only: keep the old price through the season."
hasnt "$W" "ANOTHERPROJECT"
eq "$(info "$M" words_messages)" 6 "five from the deleted conversation file, one from the history"
# a session whose conversation file IS on disk is not read from the history as well
C2="$PD/bbbbbbbb-0000-0000-0000-000000000002.jsonl"
say "$C2" "2026-11-05T10:00:00.000Z" "$(long "In the conversation file and in the history both." 15)"
python3 -c 'import json,sys; open(sys.argv[1],"a").write(json.dumps({"display": "In the conversation file and in the history both. " * 15, "timestamp": 1793100000000, "project": sys.argv[2], "sessionId": "bbbbbbbb-0000-0000-0000-000000000002"}) + "\n")' "$HOME/.claude/history.jsonl" "$M"
words build --quiet --root "$M" --owner "Pat Lee"
eq "$(grep -c 'In the conversation file and in the history both' "$W")" 1 "not taken twice"
# the budget: the newest are kept whole, and the file says where the rest are
words build --quiet --root "$M" --owner "Pat Lee" --max-tokens 1200
has "$W" "In the conversation file and in the history both."
hasnt "$W" "The badge needs another name"
has "$W" "longer message(s) are NOT shown here: they did not fit the budget of about 1K tokens"
has "$W" "The ones left out are dated from 2026-"
has "$W" ".specswarm/mentor/archive/messages.jsonl"
LEFT="$(info "$M" words_left_out)"; if [ "$LEFT" -ge 3 ] 2>/dev/null; then ok; else bad "words_left_out is '$LEFT', expected 3 or more"; fi
has "$M/.specswarm/mentor/archive/messages.jsonl" "The badge needs another name"
words build --quiet --root "$M" --owner "Pat Lee" --max-tokens 0
eq "$(info "$M" words_left_out)" 0 "0 means no budget"
# a message larger than the whole budget is left out; smaller, older ones still fit
say "$C2" "2026-11-06T10:00:00.000Z" "$(long "A very long paste that is newer than everything else." 400)"
words build --quiet --root "$M" --owner "Pat Lee" --max-tokens 3000
hasnt "$W" "A very long paste"
has "$W" "From the history only"
# the shortest message that counts
words build --quiet --root "$M" --owner "Pat Lee" --min-chars 5 --max-tokens 0
has "$W" "a short one"
words build --quiet --root "$M" --owner "" --max-tokens 0
has "$W" "# What the owner has typed to you"
# five builds at once: one archive, no duplicate, a whole file
rm -rf "$M/.specswarm/mentor"
( for i in 1 2 3 4 5; do words build --quiet --root "$M" --owner "Pat Lee" & done; wait )
eq "$(python3 -c 'import json,sys; k=[json.loads(l)["key"] for l in open(sys.argv[1])]; print(len(k)==len(set(k)))' "$M/.specswarm/mentor/archive/messages.jsonl")" "True" "five runs at once archive nothing twice"
eq "$(tail -1 "$W")" "</owner_messages>" "the words file is whole"
# a mentor directory reached through a symlink: its conversations are found under either name
REAL="$T/a/real-place"; mkdir -p "$REAL"; ln -s "$REAL" "$T/a/linked"
PDL="$HOME/.claude/projects/$(slug "$T/a/linked")"; mkdir -p "$PDL"
say "$PDL/cccccccc-0000-0000-0000-000000000003.jsonl" "2026-11-07T10:00:00.000Z" "$(long "Typed in a folder that was opened through a link." 15)"
( cd "$T/a/linked" && words build --quiet --owner "Pat Lee" )
has "$REAL/.specswarm/mentor/owner-words.md" "Typed in a folder that was opened through a link."
# a broken state file or archive line never stops a build
echo "not json" > "$M/.specswarm/mentor/archive/state.json"; echo "garbage" >> "$M/.specswarm/mentor/archive/messages.jsonl"
words build --quiet --root "$M" --owner "Pat Lee"; eq "$?" 0 "a broken state file is read past"
has "$W" "From the history only"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[B] the CLAUDE.md block"
M="$T/b/mentor"; mkdir -p "$M"
OUT="$(words link --root "$M" --owner "Pat Lee")"
hass "$OUT" "created CLAUDE.md with the block that loads the words file" "link in an empty folder"
has "$M/CLAUDE.md" "@.specswarm/mentor/owner-words.md"
has "$M/CLAUDE.md" "below is Pat Lee's own side of your conversations"
has "$M/CLAUDE.md" "you are a builder: nothing here is for you"
eq "$(grep -c '^@' "$M/CLAUDE.md")" 1 "one import line, at the start of its line"
OUT="$(words link --root "$M" --owner "Pat Lee")"
hass "$OUT" "already loads the words file" "link twice"
eq "$(grep -c 'specswarm:owner-words' "$M/CLAUDE.md")" 2 "still one block (an opening and a closing mark)"
OUT="$(words unlink --root "$M")"
hass "$OUT" "removed the block from CLAUDE.md" "unlink"
hasnt "$M/CLAUDE.md" "owner-words"
[ -f "$M/.specswarm/mentor/owner-words.md" ] && ok || bad "unlink must leave the words file"
# an existing CLAUDE.md is kept, byte for byte, with the block added after it
M="$T/b/existing"; mkdir -p "$M"; printf '# Our notes\n\nRule one: be kind.\n' > "$M/CLAUDE.md"; cp "$M/CLAUDE.md" "$T/b/before.md"
OUT="$(words link --root "$M" --owner "Sam")"
hass "$OUT" "added the block that loads the words file to the end of the existing CLAUDE.md" "link into an existing file"
eq "$(head -c "$(wc -c < "$T/b/before.md" | tr -d ' ')" "$M/CLAUDE.md" | cmp -s - "$T/b/before.md" && echo same)" same "what was there is unchanged"
words unlink --root "$M" >/dev/null
eq "$(cmp -s "$M/CLAUDE.md" "$T/b/before.md" && echo same)" same "link then unlink gives the file back as it was"
# inside a git repository the words are kept out of git
M="$T/b/gitmentor"; mkdir -p "$M"; git init -q "$M"; printf 'node_modules/\n' > "$M/.gitignore"
OUT="$(words link --root "$M" --owner "Sam")"
hass "$OUT" "added .specswarm/mentor/ to .gitignore" "link in a git repository"
has "$M/.gitignore" "node_modules/"
has "$M/.gitignore" ".specswarm/mentor/"
words link --root "$M" --owner "Sam" >/dev/null
eq "$(grep -c '^\.specswarm/mentor/$' "$M/.gitignore")" 1 "the ignore line is added once"
eq "$(git -C "$M" check-ignore -q .specswarm/mentor/owner-words.md && echo ignored)" ignored "git ignores the words file"
# the mentor directory is the builder tree: refuse, change nothing
M="$T/b/same"; mkdir -p "$M"
OUT="$(words link --root "$M" --owner "Sam" --builder "$M" 2>&1)"; eq "$?" 2 "link refuses when the mentor directory is the builder tree"
hass "$OUT" "the words would load into every builder" "the refusal says why"
[ ! -e "$M/CLAUDE.md" ] && [ ! -e "$M/.specswarm" ] && ok || bad "a refused link must write nothing"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[C] the health line"
M="$T/c/mentor"; mkdir -p "$M"
OUT="$(words health --root "$M" --owner "Pat Lee")"; eq "$?" 1 "health exits 1 when something needs a look"
hass "$OUT" "Mentor memory: Pat Lee's words: no words file yet." "no words file"
hass "$OUT" "NEEDS A LOOK: the words file has not been built" "says what to do"
hass "$OUT" "Tell Pat Lee at the start of your next reply." "asks the mentor to tell the owner"
words link --root "$M" --owner "Pat Lee" >/dev/null; words build --quiet --root "$M" --owner "Pat Lee"
OUT="$(words health --root "$M" --owner "Pat Lee")"; eq "$?" 0 "health exits 0 when all is in place"
eq "$OUT" "Mentor memory: Pat Lee's words: nothing long enough yet (messages of 500 characters or more are kept)." "an empty but healthy setup"
PD="$HOME/.claude/projects/$(slug "$M")"; mkdir -p "$PD"; C="$PD/dddddddd-0000-0000-0000-000000000004.jsonl"
say "$C" "2026-11-01T10:00:00.000Z" "$(long "First reason, long enough to keep." 30)"
say "$C" "2026-11-02T10:00:00.000Z" "$(long "Second reason, long enough to keep." 30)"
words build --quiet --root "$M" --owner "Pat Lee"
OUT="$(words health --root "$M" --owner "Pat Lee")"
hass "$OUT" "Mentor memory: Pat Lee's words: 2 message(s), about 8" "counts (a small file is given in tokens, not as 0K or 1K)"
hasnts "$OUT" "NEEDS A LOOK" "nothing to look at"
words build --quiet --root "$M" --owner "Pat Lee" --max-tokens 500
hass "$(words health --root "$M" --owner "Pat Lee")" "Pat Lee's words: none of the 2 longer message(s) fits the budget; they are in the archive." "a budget nothing fits is said, not called empty"
words build --quiet --root "$M" --owner "Pat Lee"
words unlink --root "$M" >/dev/null
OUT="$(words health --root "$M" --owner "Pat Lee")"
hass "$OUT" "NEEDS A LOOK: CLAUDE.md here does not load the words file, so you do not have it" "the block is gone"
words link --root "$M" --owner "Pat Lee" >/dev/null
mkdir -p "$M/app"
python3 -c 'import json,sys; json.dump({"projects": {sys.argv[2] + "/app": {"hasClaudeMdExternalIncludesApproved": True}, "/elsewhere/app": {"hasClaudeMdExternalIncludesApproved": True}}}, open(sys.argv[1], "w"))' "$HOME/.claude.json" "$M"
OUT="$(words health --root "$M" --owner "Pat Lee")"
hass "$OUT" "a tree below this folder is approved to load files from outside itself, so a session there receives the words file: $M/app" "a builder tree that would load the words"
hasnts "$OUT" "/elsewhere/app" "another project's approval is not ours to report"
rm -f "$HOME/.claude.json"
git init -q "$M"
OUT="$(words health --root "$M" --owner "Pat Lee")"
hass "$OUT" "inside a git repository and .specswarm/mentor/ is not ignored" "the words could be committed"
printf '.specswarm/mentor/\n' > "$M/.gitignore"
hasnts "$(words health --root "$M" --owner "Pat Lee")" "NEEDS A LOOK" "ignored: fine again"
# the size of the conversation itself, when it is large
BIG="$T/c/big.jsonl"
python3 -c 'import json,sys; open(sys.argv[1],"w").write(json.dumps({"type":"assistant","message":{"model":"m","usage":{"input_tokens":10,"cache_read_input_tokens":701990,"output_tokens":0}}})+"\n")' "$BIG"
hass "$(words health --root "$M" --owner "Pat Lee" --transcript "$BIG")" "This conversation now carries about 702K tokens, and every turn reads all of them again." "a large conversation is said"
python3 -c 'import json,sys; open(sys.argv[1],"w").write(json.dumps({"type":"assistant","message":{"model":"m","usage":{"input_tokens":10,"cache_read_input_tokens":90000,"output_tokens":0}}})+"\n")' "$BIG"
hasnts "$(words health --root "$M" --owner "Pat Lee" --transcript "$BIG")" "This conversation now carries" "a small one is not"
hasnts "$(words health --root "$M" --owner "Pat Lee" --transcript "$T/c/missing.jsonl")" "This conversation" "a transcript that is not there is no error"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[D] hooks"
JQ=""; command -v jq >/dev/null 2>&1 && JQ=1
if [ -n "$JQ" ]; then
  eq "$(jq -r '[.hooks.Stop[].hooks[].command, .hooks.PreCompact[].hooks[].command] | map(select(test("mentor-words-hook"))) | length' "$PLUGIN_DIR/hooks/hooks.json")" 2 "the words hook is wired for Stop and for PreCompact"
else
  skip "[D] no jq: hooks.json and the session-start hook cannot be checked"
fi
# Claude Code runs a hook's file itself, not through `bash`: a hook file that is not executable fails
# with "Permission denied" at every event, silently for the user. (Every test below calls the hook
# through bash, which would hide that. A real session found it.)
HOOK_FILES="$(python3 -c 'import json,sys,re
d=json.load(open(sys.argv[1]))
for groups in d["hooks"].values():
    for g in groups:
        for h in g.get("hooks", []):
            m=re.match(r"^\"\$\{CLAUDE_PLUGIN_ROOT\}/(hooks/[A-Za-z0-9._-]+\.sh)\"", h.get("command", ""))
            print(m.group(1) if m else "UNREADABLE:" + h.get("command", ""))' "$PLUGIN_DIR/hooks/hooks.json" | sort -u)"
eq "$(printf '%s\n' "$HOOK_FILES" | grep -c 'mentor-words-hook.sh')" 1 "the words hook is among the hook commands"
for hf in $HOOK_FILES; do
  if [ -f "$PLUGIN_DIR/$hf" ] && [ -x "$PLUGIN_DIR/$hf" ]; then ok; else bad "hooks.json names $hf, which is missing or not executable"; fi
done
snap() { ( cd "$1" && find . -type f | sort | xargs cksum 2>/dev/null | cksum ); }
# outside a mentor directory, and in one without WORDS=on: nothing printed, nothing written, exit 0
PLAIN="$T/d/plain"; mkdir -p "$PLAIN"; echo x > "$PLAIN/file"; B="$(snap "$PLAIN")"
OUT="$(cd "$PLAIN" && printf '{}' | bash "$WORDS_HOOK" 2>&1)"; eq "$?|$OUT" "0|" "the words hook is silent outside a mentor directory"
eq "$(snap "$PLAIN")" "$B" "…and writes nothing there"
OLD="$T/d/old"; mkdir -p "$OLD/.specswarm/conduct"; printf 'BUILDER_DIR=/nowhere\nOWNER=Sam\n' > "$OLD/.specswarm/conduct/config"; B="$(snap "$OLD")"
OUT="$(printf '{}' | CLAUDE_PROJECT_DIR="$OLD" bash "$WORDS_HOOK" 2>&1)"; eq "$?|$OUT" "0|" "the words hook is silent in a mentor directory whose config has no WORDS line"
eq "$(snap "$OLD")" "$B" "…and writes nothing there"
printf 'WORDS=off\n' >> "$OLD/.specswarm/conduct/config"; B="$(snap "$OLD")"
printf '{}' | CLAUDE_PROJECT_DIR="$OLD" bash "$WORDS_HOOK" >/dev/null 2>&1; eq "$(snap "$OLD")" "$B" "WORDS=off: nothing is written"
# WORDS=on: the file is built with the config's owner and limits, and still nothing is printed
ON="$T/d/on"; mkdir -p "$ON/.specswarm/conduct" "$ON/app"; git init -q "$ON/app"; git -C "$ON/app" commit -q --allow-empty -m one
printf 'BUILDER_DIR=%s\nOWNER=Sam\nWORDS=on\nWORDS_MIN_CHARS=20\nWORDS_MAX_TOKENS=nonsense\nBUSY_RE=%s\n' "$ON/app" "$NOBUSY" > "$ON/.specswarm/conduct/config"
PD="$HOME/.claude/projects/$(slug "$ON")"; mkdir -p "$PD"
say "$PD/eeeeeeee-0000-0000-0000-000000000005.jsonl" "2026-11-01T10:00:00.000Z" "Twenty characters and a few more."
OUT="$(printf '{"hook_event_name":"PreCompact"}' | CLAUDE_PROJECT_DIR="$ON" bash "$WORDS_HOOK" 2>&1)"; eq "$?|$OUT" "0|" "the words hook prints nothing when it builds"
has "$ON/.specswarm/mentor/owner-words.md" "# What Sam has typed to you"
has "$ON/.specswarm/mentor/owner-words.md" "Twenty characters and a few more."
eq "$(info "$ON" max_tokens)" 40000 "a limit that is not a number falls back to the default"
# a machine without python3: every other tool is there, the hook does nothing and still exits 0
mkdir -p "$T/nopy"; ln -s "$SYS"/* "$T/nopy"/ 2>/dev/null; rm -f "$T/nopy"/python3*
B="$(snap "$ON/.specswarm/mentor")"; say "$PD/eeeeeeee-0000-0000-0000-000000000005.jsonl" "2026-11-01T11:00:00.000Z" "Typed while python3 was away, long enough."
OUT="$(printf '{}' | CLAUDE_PROJECT_DIR="$ON" PATH="$T/nopy" "$SYS/bash" "$WORDS_HOOK" 2>&1)"; eq "$?|$OUT" "0|" "without python3 the hook does nothing and still exits 0"
eq "$(snap "$ON/.specswarm/mentor")" "$B" "…and leaves the words file as it was"
printf '{}' | CLAUDE_PROJECT_DIR="$ON" bash "$WORDS_HOOK" >/dev/null 2>&1
has "$ON/.specswarm/mentor/owner-words.md" "Typed while python3 was away, long enough."
# the session-start hook
if [ -n "$JQ" ]; then
  words link --root "$ON" --owner "Sam" >/dev/null
  MSG="$(cd "$ON" && printf '{"transcript_path":"%s"}' "$T/c/missing.jsonl" | bash "$START_HOOK" 2>/dev/null | jq -r '.systemMessage')"
  hass "$MSG" "Conduct: nothing running" "the conduct line is still there"
  hass "$MSG" "Mentor memory: Sam's words: 2 message(s)" "the mentor memory line"
  hasnts "$MSG" "NEEDS A LOOK" "a healthy mentor directory"
  hasnts "$MSG" "builder tree" "a builder tree without stack laws is not mentioned"
  CTX="$(cd "$ON" && printf '{}' | bash "$START_HOOK" 2>/dev/null | jq -r '.hookSpecificOutput.additionalContext')"
  hass "$CTX" "Mentor memory: Sam's words" "the line reaches the model too"
  # the builder tree's stack laws need a look: the mentor is told, and told what to do about it
  bash "$LAWS_SETUP" install --root "$ON/app" >/dev/null 2>&1
  printf '\n## Forms use the schema\n\n> Every form is parsed with the schema, never by hand.\n' >> "$ON/app/.specswarm/laws.md"
  MSG="$(cd "$ON" && printf '{}' | bash "$START_HOOK" 2>/dev/null | jq -r '.systemMessage')"
  hass "$MSG" "In the builder tree app: Stack laws need a look: the law \"Forms use the schema\" has no check yet. Send a builder with the refresh brief (/ss:mentor-init, step 4)." "the builder tree's laws at session start"
  hasnts "$MSG" "Run /ss:init --laws" "the remedy is a builder, not /ss:init in the mentor directory"
  # the session-start hook writes only under .specswarm/mentor/
  B="$( cd "$ON" && find . -type f -not -path './.specswarm/mentor/*' -not -path './app/.git/*' | sort | xargs cksum | cksum )"
  ( cd "$ON" && printf '{}' | bash "$START_HOOK" >/dev/null 2>&1 )
  eq "$( cd "$ON" && find . -type f -not -path './.specswarm/mentor/*' -not -path './app/.git/*' | sort | xargs cksum | cksum )" "$B" "the session-start hook writes nothing outside .specswarm/mentor/"
  # an older mentor directory and a plain folder get exactly what they got before
  MSG="$(cd "$OLD" && printf '{}' | bash "$START_HOOK" 2>/dev/null | jq -r '.systemMessage')"
  hasnts "$MSG" "Mentor memory" "no mentor memory line while WORDS is off"
  eq "$(cd "$PLAIN" && printf '{}' | bash "$START_HOOK" 2>/dev/null)" '{"decision": "approve"}' "the session-start hook is silent outside a mentor directory"
  eq "$(cd "$PLAIN" && bash "$START_HOOK" </dev/null 2>/dev/null)" '{"decision": "approve"}' "…also with nothing on its input"
fi

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[E] the dispatcher"
if ! command -v flock >/dev/null 2>&1; then
  skip "[E] no flock on this machine: the dispatcher cannot run"
else
  E="$T/e"; mkdir -p "$E/mentor/.specswarm/conduct"; ME="$E/mentor"
  git init -q --bare "$E/origin.git"; git -C "$E/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$E/origin.git" "$ME/app" 2>/dev/null
  ( cd "$ME/app" && git checkout -q -B main && echo 'x' > f.txt && git add -A && git commit -q -m seed && git push -q origin main )
  econf() { { local kv; for kv in "$@"; do printf '%s\n' "$kv"; done; printf 'BUILDER_DIR=%s\nOWNER=Sam\nBUSY_RE=%s\n' "$ME/app" "$NOBUSY"; } > "$ME/.specswarm/conduct/config"; }
  go() { local name="$1"; shift; : > "$E/stub.log"; LAUNCH="$E/launch-$name.log"; ( cd "$ME" && printf 'BRIEF: change nothing\n' | STUB_LOG="$E/stub.log" bash "$DISPATCH" "$name" "$@" ) > "$LAUNCH" 2>&1; RC=$?; RUN="$(ls -d "$ME"/.specswarm/conduct/runs/*-"$name" 2>/dev/null | tail -1)"; }
  argv_has() { python3 -c 'import json,sys; a=json.loads(open(sys.argv[1]).readline())["argv"]; print(sys.argv[2] in a)' "$E/stub.log" "$1"; }
  settings() { python3 -c 'import json,sys; a=json.loads(open(sys.argv[1]).readline())["argv"]; print(json.dumps(json.load(open(a[a.index("--settings")+1])), sort_keys=True))' "$E/stub.log"; }
  # LEAN off, and the mentor directory's CLAUDE.md is an ordinary one: the builder is started exactly as before
  econf 'LEAN=off'; printf '# shared notes for everything below this folder\n' > "$ME/CLAUDE.md"
  go e1
  eq "$RC $(argv_has --settings) $(argv_has --strict-mcp-config)" "0 False False" "an ordinary CLAUDE.md with LEAN off: no settings layer"
  hasnt "$RUN/meta" "owner_words"
  # …but one that loads the owner's words is kept out, and plugins and MCP servers are not touched
  words link --root "$ME" --owner "Sam" >/dev/null
  go e2
  eq "$RC $(argv_has --settings) $(argv_has --strict-mcp-config)" "0 True False" "the words: a settings layer, and MCP servers left alone"
  eq "$(settings)" "{\"claudeMdExcludes\": [\"$ME/CLAUDE.md\"]}" "the layer holds the exclusion and nothing else"
  has "$RUN/meta" "owner_words=kept_out"
  hasnt "$RUN/meta" "lean=on"
  # --full-profile gives a builder everything except the owner's words
  econf 'LEAN=on'
  go e3 --full-profile
  eq "$(argv_has --settings) $(argv_has --strict-mcp-config)" "True False" "--full-profile still keeps the words out"
  eq "$(settings)" "{\"claudeMdExcludes\": [\"$ME/CLAUDE.md\"]}" "…with a layer that holds only the exclusion"
  # lean: as in v7.21.0, the mentor directory's CLAUDE.md is excluded with the plugins
  go e4
  eq "$(argv_has --settings) $(argv_has --strict-mcp-config)" "True True" "lean builders as before"
  hass "$(settings)" "\"claudeMdExcludes\": [\"$ME/CLAUDE.md\"]" "the lean layer excludes it too"
  # a config from before v7.22.0 (no WORDS line) in a directory without the block: nothing new happens
  words unlink --root "$ME" >/dev/null; printf 'BUILDER_DIR=%s\nLEAN=off\nBUSY_RE=%s\n' "$ME/app" "$NOBUSY" > "$ME/.specswarm/conduct/config"
  go e5
  eq "$RC $(argv_has --settings)" "0 False" "an older mentor directory dispatches as it did"
  hasnt "$LAUNCH" "laws:"
  # the tree's stack-law setup needs a look: said before the builder starts, and under FACTS after it
  bash "$LAWS_SETUP" install --root "$ME/app" >/dev/null 2>&1
  ( cd "$ME/app" && git add -A && git commit -q -m "laws" && git push -q origin main )
  go e6
  hasnt "$LAUNCH" "laws:"
  printf '\n## Forms use the schema\n\n> Every form is parsed with the schema, never by hand.\n' >> "$ME/app/.specswarm/laws.md"
  ( cd "$ME/app" && git add -A && git commit -q -m "a law without a check" && git push -q origin main )
  go e7
  eq "$RC" 0 "a setup that needs a look never blocks a dispatch"
  has "$LAUNCH" "laws: Stack laws need a look: the law \"Forms use the schema\" has no check yet. A builder deals with it: /ss:mentor-init step 4 makes the refresh brief."
  has "$RUN/meta" "laws_note=Stack laws need a look"
  has "$RUN/result.md" "· before this run, the tree's stack-law setup needed a look: Stack laws need a look: the law \"Forms use the schema\" has no check yet."
fi

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[F] the scaffold"
F="$T/f"; mkdir -p "$F/m1"
git init -q "$F/m1/app"; ( cd "$F/m1/app" && git checkout -q -B main && echo x > f && echo 'KEY=1' > .env && echo 'KEY=' > .env.example && echo y > notes.md && git add f && git commit -q -m one )
OUT="$(cd "$F/m1" && bash "$SCAFFOLD" --project-name "Board Shop" --builder-dir ./app --owner "Pat Lee" 2>&1)"; eq "$?" 0 "first run exits 0"
C="$F/m1/.specswarm/conduct/config"
hass "$OUT" "Mentor scaffold for 'Board Shop'" "first run headline"
hass "$OUT" "owner:        Pat Lee" "the owner is reported"
for key in "OWNER=Pat Lee" "WORDS=on" "LEAN=on" "REVIEW=on" "WORDS_MIN_CHARS=500" "WORDS_MAX_TOKENS=40000" "BUILDER_DIR=$F/m1/app"; do eq "$(grep -c "^${key}\$" "$C")" 1 "config has ${key}"; done
has "$F/m1/CLAUDE.md" "@.specswarm/mentor/owner-words.md"
has "$F/m1/CLAUDE.md" "Pat Lee's own side of your conversations"
[ -f "$F/m1/.specswarm/mentor/owner-words.md" ] && ok || bad "the first run builds the words file"
has "$F/m1/MENTOR-KICKOFF.md" "kickoff template: v7.22.0"
has "$F/m1/MENTOR-KICKOFF.md" "Board Shop"
has "$F/m1/.specswarm/conduct/.kit" "specswarm $(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PLUGIN_DIR/.claude-plugin/plugin.json" | head -n1)"
hass "$OUT" "The builder tree holds .env. Builders run with full permissions and can read it." "a .env is noticed"
hasnts "$OUT" ".env.example" "an example file is not"
hass "$OUT" "3 path(s) in the builder tree are not committed." "uncommitted paths are noticed"
hass "$OUT" "The builder repo has no remote." "no remote is noticed"
hass "$OUT" "The builder repo has no stack laws yet" "no stack laws is noticed"
# a name that would break a sed or a KEY=VALUE line
mkdir -p "$F/m2"; git init -q "$F/m2/app"; git -C "$F/m2/app" commit -q --allow-empty -m one
OUT="$(cd "$F/m2" && bash "$SCAFFOLD" --project-name "X" --builder-dir ./app --owner 'Pat | & \ "Lee"' 2>&1)"; eq "$?" 0 "an owner name with odd characters does not break the scaffold"
eq "$(grep -c '^OWNER=Pat    "Lee"$' "$F/m2/.specswarm/conduct/config")" 1 "the name is kept to one plain line"
has "$F/m2/CLAUDE.md" "@.specswarm/mentor/owner-words.md"
# a project name with characters sed treats specially comes out as it went in
mkdir -p "$F/m6"; git init -q "$F/m6/app"; git -C "$F/m6/app" commit -q --allow-empty -m one
( cd "$F/m6" && bash "$SCAFFOLD" --project-name 'R&D | Tools \ 2' --builder-dir ./app --owner Sam >/dev/null 2>&1 )
has "$F/m6/MENTOR-KICKOFF.md" 'R&D | Tools \ 2'
hasnt "$F/m6/MENTOR-KICKOFF.md" "{{PROJECT_NAME}}"
# --words off: no words file, no CLAUDE.md
mkdir -p "$F/m3"; git init -q "$F/m3/app"; git -C "$F/m3/app" commit -q --allow-empty -m one
( cd "$F/m3" && bash "$SCAFFOLD" --project-name "X" --builder-dir ./app --owner Sam --words off --lean off >/dev/null 2>&1 )
eq "$(grep -c '^WORDS=off$' "$F/m3/.specswarm/conduct/config") $(grep -c '^LEAN=off$' "$F/m3/.specswarm/conduct/config")" "1 1" "--words off and --lean off reach the config"
[ ! -e "$F/m3/CLAUDE.md" ] && [ ! -e "$F/m3/.specswarm/mentor" ] && ok || bad "--words off must create neither CLAUDE.md nor .specswarm/mentor"
# an existing CLAUDE.md is kept
mkdir -p "$F/m4"; git init -q "$F/m4/app"; git -C "$F/m4/app" commit -q --allow-empty -m one; printf '# Ours\n\nkeep me\n' > "$F/m4/CLAUDE.md"
( cd "$F/m4" && bash "$SCAFFOLD" --project-name "X" --builder-dir ./app --owner Sam >/dev/null 2>&1 )
eq "$(head -3 "$F/m4/CLAUDE.md" | tr '\n' '|')" "# Ours||keep me|" "an existing CLAUDE.md keeps its own text"
has "$F/m4/CLAUDE.md" "@.specswarm/mentor/owner-words.md"
# the mentor directory is the builder tree: the words are switched off, and said so
mkdir -p "$F/m5"; git init -q "$F/m5"; git -C "$F/m5" commit -q --allow-empty -m one
OUT="$(cd "$F/m5" && bash "$SCAFFOLD" --project-name "X" --builder-dir . --owner Sam 2>&1)"
hass "$OUT" "The owner's words are OFF: the mentor directory is also the builder tree" "same tree: the words are off"
eq "$(grep -c '^WORDS=off$' "$F/m5/.specswarm/conduct/config")" 1 "…in the config too"
[ ! -e "$F/m5/CLAUDE.md" ] && ok || bad "same tree: CLAUDE.md must not be created"
# a SECOND run on a mentor directory made by v7.19.4: nothing of the owner's changes
mkdir -p "$F/old/.specswarm/conduct" "$F/old/process"; git init -q "$F/old/app"; git -C "$F/old/app" commit -q --allow-empty -m one
printf '# my own config notes\nBUILDER_DIR=%s\nMODEL=sonnet\nPERM_MODE=bypassPermissions\nTIMEOUT=1234\nWATCH_PORTS=3000\nBUILDER_AUTH=login\nREPORT_HEADER=on\nOWNER=\nREQUIRE_DIR=\nNEVER_BUILD_IN=\n' "$F/old/app" > "$F/old/.specswarm/conduct/config"
cp "$F/old/.specswarm/conduct/config" "$F/before.config"
printf 'my own kickoff, edited by hand\n' > "$F/old/MENTOR-KICKOFF.md"; printf 'my boundary\n' > "$F/old/process/escalation-boundary.md"
OUT="$(cd "$F/old" && bash "$SCAFFOLD" --project-name "Old One" --builder-dir ./app --owner "Pat Lee" 2>&1)"; eq "$?" 0 "second run exits 0"
C="$F/old/.specswarm/conduct/config"
hass "$OUT" "already set up: no file and no setting of yours was replaced" "second run headline"
hass "$OUT" "config:  filled in OWNER, which was empty" "an empty OWNER is filled, and said"
hass "$OUT" "appended settings your config did not have:" "what was appended"
hass "$OUT" "NOT set, because they change what builders or the mentor are given: LEAN, WORDS. Ask the owner, then run again with --lean on|off --words on|off" "what waits for the owner"
eq "$(grep -c '^LEAN=' "$C") $(grep -c '^WORDS=' "$C")" "0 0" "LEAN and WORDS are not decided for the owner"
for key in "MODEL=sonnet" "TIMEOUT=1234" "WATCH_PORTS=3000" "REVIEW=on" "QUEUE=on" "RESUME_MAX_CONTEXT=400000" "WORDS_MIN_CHARS=500" "OWNER=Pat Lee"; do eq "$(grep -c "^${key}\$" "$C")" 1 "second run: ${key}"; done
eq "$(grep -c '^MODEL=' "$C") $(grep -c '^TIMEOUT=' "$C")" "1 1" "a setting the config had is not written twice"
grep -v '^OWNER=' "$F/before.config" > "$F/before.rest"; head -n "$(wc -l < "$F/before.rest" | tr -d ' ')" <(grep -v '^OWNER=' "$C") > "$F/after.rest"
eq "$(cmp -s "$F/before.rest" "$F/after.rest" && echo same)" same "every other line of the owner's stands as it was, in its place"
has "$C" "# After every builder that commits, a fresh read-only reviewer reads the run's"
eq "$(cat "$F/old/MENTOR-KICKOFF.md")" "my own kickoff, edited by hand" "the owner's kickoff is untouched"
has "$F/old/MENTOR-KICKOFF.md.new" "kickoff template: v7.22.0"
has "$F/old/MENTOR-KICKOFF.md.new" "Old One"
hass "$OUT" "kickoff: yours is not the current template. The current one was written to MENTOR-KICKOFF.md.new" "the kickoff is offered beside the owner's"
hass "$OUT" "To stop this offer, put the comment <!-- kickoff template: v7.22.0 --> anywhere in your MENTOR-KICKOFF.md." "…with the way to stop the offer"
eq "$(cat "$F/old/process/escalation-boundary.md")" "my boundary" "other files of the owner's are untouched"
[ ! -e "$F/old/CLAUDE.md" ] && [ ! -e "$F/old/.specswarm/mentor" ] && ok || bad "the words must stay off until the owner says"
# …then with the owner's answers
OUT="$(cd "$F/old" && bash "$SCAFFOLD" --project-name "Old One" --builder-dir ./app --lean off --words on 2>&1)"
eq "$(grep -c '^LEAN=off$' "$C") $(grep -c '^WORDS=on$' "$C")" "1 1" "the owner's answers are appended"
has "$F/old/CLAUDE.md" "Pat Lee's own side of your conversations"
hass "$OUT" "appended settings your config did not have: LEAN, WORDS" "…and reported"
cp "$C" "$F/after.config"
OUT="$(cd "$F/old" && bash "$SCAFFOLD" --project-name "Old One" --builder-dir ./app --owner "Somebody Else" --lean on --words off 2>&1)"
hass "$OUT" "config:  has every current setting" "a third run has nothing to add"
hass "$OUT" "The config already names Pat Lee as the owner. It was not changed to Somebody Else" "a second name never replaces the owner"
hass "$OUT" "owner:        Pat Lee" "the owner reported is the config's"
eq "$(cmp -s "$C" "$F/after.config" && echo same)" same "a setting that is there is never changed by a later run"
# a current mentor directory gets no .new beside its kickoff
OUT="$(cd "$F/m1" && bash "$SCAFFOLD" --project-name "Board Shop" --builder-dir ./app 2>&1)"
[ ! -e "$F/m1/MENTOR-KICKOFF.md.new" ] && ok || bad "a current kickoff needs no .new"
hass "$OUT" "config:  has every current setting" "a current config needs nothing"
# bad arguments
OUT="$(cd "$F/m1" && bash "$SCAFFOLD" --project-name "X" --builder-dir ./app --words maybe 2>&1)"; eq "$?" 2 "--words takes on or off"
OUT="$(cd "$F/m1" && bash "$SCAFFOLD" --project-name "X" --builder-dir ./nowhere 2>&1)"; eq "$?" 2 "the builder dir must be a git tree"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[G] the stack-law brief"
G="$F/m1"; mkdir -p "$G/process"
OUT="$(cd "$G" && bash "$LAWS_BRIEF" 2>&1)"; eq "$?" 2 "no laws file and no --refresh is an error"
: > "$G/process/empty.md"
OUT="$(cd "$G" && bash "$LAWS_BRIEF" --laws-file process/empty.md 2>&1)"; eq "$?" 2 "an empty laws file is an error"
printf '## Forms\n\n> Every form is parsed with the schema, never by hand. {{BRANCH}} and $HOME and `ticks` stay as I typed them.\n\n## Money\n\n> Prices are whole cents & never floats | ever.\n' > "$G/process/stack-laws-in-the-owners-words.md"
OUT="$(cd "$G" && bash "$LAWS_BRIEF" --laws-file process/stack-laws-in-the-owners-words.md 2>&1)"; eq "$?" 0 "the brief is written"
BR="$G/dispatch/prompts/laws-setup.md"
hass "$OUT" "wrote $BR" "where it was written"
hass "$OUT" "bash \"$PLUGIN_DIR/lib/conduct/dispatch.sh\" laws-setup --dir \"$F/m1/app\" --timeout 3300 < \"$BR\"" "how to dispatch it"
has "$BR" "# laws-setup: state the owner's stack laws and write their checks"
has "$BR" "- Tree: \`$F/m1/app\`"
has "$BR" "- Branch: create \`chore/laws-setup\` from the main branch as it is now, and do all your work on it. This repository has no remote: do not push. Commit on the branch and stop there."
has "$BR" "    > Every form is parsed with the schema, never by hand. {{BRANCH}} and \$HOME and \`ticks\` stay as I typed them."
has "$BR" "    > Prices are whole cents & never floats | ever."
has "$BR" "\`$G/process/stack-laws-in-the-owners-words.md\` exists, is not empty"
has "$BR" "Read \`$PLUGIN_DIR/commands/init.md\` from the line \`<!-- ========== STACK LAWS\` to the line \`<!-- ========== END STACK LAWS ========== -->\`"
has "$BR" "use \`$PLUGIN_DIR\`"
has "$BR" "45 minutes."
has "$BR" "Never take a law from the code."
eq "$(grep -o '{{[A-Z_]*}}' "$BR" | sort -u | tr '\n' ' ')" "{{BRANCH}} " "no placeholder is left, and the owner's own braces are theirs"
# what the brief points at is really there
eq "$(grep -c '^<!-- ========== STACK LAWS' "$PLUGIN_DIR/commands/init.md") $(grep -c '^<!-- ========== END STACK LAWS ========== -->' "$PLUGIN_DIR/commands/init.md")" "1 1" "init.md has the two lines the brief names"
has "$PLUGIN_DIR/commands/init.md" "**If you are a headless builder**"
OUT="$(cd "$G" && bash "$LAWS_BRIEF" --laws-file process/stack-laws-in-the-owners-words.md --name 'bad name' 2>&1)"; eq "$?" 2 "a slice name with a space is refused"
OUT="$(cd "$G" && bash "$LAWS_BRIEF" --laws-file process/stack-laws-in-the-owners-words.md --name laws2 --minutes 20 --out "$T/g-out.md" 2>&1)"; eq "$?" 0 "--name, --minutes and --out"
has "$T/g-out.md" "# laws2: state the owner's stack laws"
has "$T/g-out.md" "20 minutes."
git init -q --bare "$T/g-origin.git"; git -C "$G/app" remote add origin "$T/g-origin.git"
( cd "$G" && bash "$LAWS_BRIEF" --laws-file process/stack-laws-in-the-owners-words.md --out "$T/g-remote.md" >/dev/null 2>&1 )
has "$T/g-remote.md" "Push that branch when the gates pass. Never push the main branch."
hasnt "$T/g-remote.md" "do not push"
# --refresh
OUT="$(cd "$G" && bash "$LAWS_BRIEF" --refresh 2>&1)"; eq "$?" 2 "nothing to refresh in a tree without stack laws"
hass "$OUT" "has no .specswarm/laws.md" "…and it says so"
bash "$LAWS_SETUP" install --root "$G/app" >/dev/null 2>&1
OUT="$(cd "$G" && bash "$LAWS_BRIEF" --refresh 2>&1)"; eq "$?" 0 "a current setup"
hass "$OUT" "is current. Nothing to do, no brief written." "…writes no brief"
[ -z "$(ls "$G/dispatch/prompts" | grep refresh)" ] && ok || bad "no brief for a current setup"
printf '\n## Forms use the schema\n\n> Every form is parsed with the schema, never by hand.\n' >> "$G/app/.specswarm/laws.md"
OUT="$(cd "$G" && bash "$LAWS_BRIEF" --refresh --name laws-refresh 2>&1)"; eq "$?" 0 "a setup that needs a look"
RB="$G/dispatch/prompts/laws-refresh.md"
has "$RB" "# laws-refresh: bring the stack-law setup up to date"
has "$RB" "      - the law \"Forms use the schema\" has no check yet"
has "$RB" "No law is added or reworded in this run"
eq "$(grep -c '{{' "$RB")" 0 "no placeholder is left in the refresh brief"
OUT="$(cd "$T" && bash "$LAWS_BRIEF" --refresh 2>&1)"; eq "$?" 2 "outside a mentor directory it asks for the tree"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[R] found by an independent review (none of these was caught by the sections above)"
RV="$T/r"; mkdir -p "$RV"
# -- a message that cannot be written as UTF-8 (half an emoji) must not stop this build or the next
M="$RV/sur"; mkdir -p "$M"; PD="$HOME/.claude/projects/$(slug "$M")"; mkdir -p "$PD"; C="$PD/s.jsonl"
printf '%s\n' '{"type":"user","timestamp":"2026-11-01T10:00:00.000Z","sessionId":"s","message":{"role":"user","content":"Half an emoji \ud83d sits here. '"$(long "The rest of the message is long enough to keep." 14)"'"}}' > "$C"
words build --quiet --root "$M" --owner Pat 2>"$RV/err"; eq "$?" 0 "a lone surrogate does not fail the build"
say "$C" "2026-11-02T10:00:00.000Z" "$(long "Typed after the odd one, and it must arrive." 14)"
words build --quiet --root "$M" --owner Pat; has "$M/.specswarm/mentor/owner-words.md" "Typed after the odd one, and it must arrive."
has "$M/.specswarm/mentor/owner-words.md" "Half an emoji"
# -- a build that fails is seen: the health line says so, the hook stays silent, the log holds no message text
words link --root "$M" --owner Pat >/dev/null
say "$C" "2026-11-03T10:00:00.000Z" "$(long "SECRETPLAN typed just before the build broke." 14)"
rm -f "$M/.specswarm/mentor/owner-words.md"; mkdir "$M/.specswarm/mentor/owner-words.md"      # the words file cannot be written
mkdir -p "$M/.specswarm/conduct"; printf 'WORDS=on\nOWNER=Pat\n' > "$M/.specswarm/conduct/config"
OUT="$(printf '{}' | CLAUDE_PROJECT_DIR="$M" bash "$WORDS_HOOK" 2>&1)"; eq "$?|$OUT" "0|" "a failing build: the hook is still silent and exits 0"
has "$M/.specswarm/mentor/hook.log" "words.py failed:"
hasnt "$M/.specswarm/mentor/hook.log" "SECRETPLAN"
rmdir "$M/.specswarm/mentor/owner-words.md"; echo placeholder > "$M/.specswarm/mentor/owner-words.md"
OUT="$(words health --root "$M" --owner Pat)"; eq "$?" 1 "health exits 1 after a failed build"
hass "$OUT" "NEEDS A LOOK: the last build of the words file failed (" "the health line says the build failed"
printf '{}' | CLAUDE_PROJECT_DIR="$M" bash "$WORDS_HOOK" >/dev/null 2>&1
hasnts "$(words health --root "$M" --owner Pat)" "NEEDS A LOOK" "a build that works clears it"
has "$M/.specswarm/mentor/owner-words.md" "SECRETPLAN typed just before the build broke."
# -- an owner whose name begins with a dash
printf 'WORDS=on\nOWNER=-Pat-\n' > "$M/.specswarm/conduct/config"; : > "$M/.specswarm/mentor/hook.log"
printf '{}' | CLAUDE_PROJECT_DIR="$M" bash "$WORDS_HOOK" >/dev/null 2>&1
has "$M/.specswarm/mentor/owner-words.md" "# What -Pat- has typed to you"
eq "$(wc -c < "$M/.specswarm/mentor/hook.log" | tr -d ' ')" 0 "…and nothing in the log"
# -- what the owner typed is for the owner
eq "$(ls -ld "$M/.specswarm/mentor" | cut -c1-10) $(ls -l "$M/.specswarm/mentor/archive/messages.jsonl" | cut -c1-10) $(ls -l "$M/.specswarm/mentor/owner-words.md" | cut -c1-10)" "drwx------ -rw------- -rw-------" "the words, the archive and their folder are readable by the owner only"
# -- another build holds the lock: this one leaves within seconds, without an error
python3 - "$M/.specswarm/mentor/archive/.lock" <<'PY' &
import fcntl, sys, time
f = open(sys.argv[1], "w"); fcntl.flock(f, fcntl.LOCK_EX); time.sleep(8)
PY
HOLDER=$!; sleep 1; T0=$(date +%s); words build --quiet --root "$M" --owner Pat; RC=$?; T1=$(date +%s); kill "$HOLDER" 2>/dev/null; wait "$HOLDER" 2>/dev/null
eq "$RC" 0 "a held lock is not an error"; if [ $((T1 - T0)) -le 6 ]; then ok; else bad "a held lock cost $((T1 - T0)) seconds"; fi
# -- messages the owner typed that were dropped
M="$RV/typed"; mkdir -p "$M"; PD="$HOME/.claude/projects/$(slug "$M")"; mkdir -p "$PD"; C="$PD/s.jsonl"
say "$C" "2026-11-01T10:00:00.000Z" "Caveat: the numbers below are from staging. $(long "Do not quote them to a customer." 20)"
say "$C" "2026-11-01T10:01:00.000Z" "<system-reminder>a note from the harness</system-reminder>$(long "REMINDERFIRST and then my own words follow." 14)"
say "$C" "2026-11-01T10:02:00.000Z" "Caveat: The messages below were generated by the user while running local commands. $(long "HARNESSCAVEAT" 60)"
# one field at a time: each of these alone marks a turn a program sent
say "$C" "2026-11-01T10:03:00.000Z" "$(long "ONLYENTRYPOINT" 60)" '{"entrypoint": "sdk-ts"}'
say "$C" "2026-11-01T10:04:00.000Z" "$(long "ONLYPROMPTSDK" 60)" '{"promptSource": "sdk"}'
say "$C" "2026-11-01T10:05:00.000Z" "$(long "ONLYPROMPTSYSTEM" 60)" '{"promptSource": "system"}'
say "$C" "2026-11-01T10:06:00.000Z" "$(long "ONLYORIGIN" 60)" '{"turnOrigin": "task_notification"}'
say "$C" "2026-11-01T10:07:00.000Z" "$(long "QUEUEDWHILEBUSY typed while a turn was running." 14)" '{"entrypoint": "cli", "promptSource": "queued", "turnOrigin": "human"}'
# typed in ANOTHER folder whose path gives the same project folder name (a/b-c and a/b/c)
mkdir -p "$RV/other"
say "$C" "2026-11-01T10:08:00.000Z" "$(long "OTHERFOLDER" 60)" "{\"cwd\": \"$RV/other\"}"
mkdir -p "$M/below"; say "$C" "2026-11-01T10:09:00.000Z" "$(long "FROMBELOW typed after the session moved into a subfolder." 12)" "{\"cwd\": \"$M/below\"}"
# things Claude Code would act on if they stood in the file as plain text
say "$C" "2026-11-01T10:10:00.000Z" "Read @~/notes/pricing-plan.md and @/etc/hostname before you answer. $(long "ATMENTION kept as typed." 25)"
say "$C" "2026-11-01T10:11:00.000Z" "$(printf 'A message with its own fence:\n~~~~~\ncode here\n~~~~~\n%s' "$(long "OWNFENCE kept whole." 30)")"
words build --quiet --root "$M" --owner Pat --max-tokens 0; W="$M/.specswarm/mentor/owner-words.md"
has "$W" "Caveat: the numbers below are from staging."
has "$W" "REMINDERFIRST and then my own words follow."
hasnt "$W" "a note from the harness"
has "$W" "QUEUEDWHILEBUSY"; has "$W" "FROMBELOW"
for gone in HARNESSCAVEAT ONLYENTRYPOINT ONLYPROMPTSDK ONLYPROMPTSYSTEM ONLYORIGIN OTHERFOLDER; do hasnt "$W" "$gone"; done
has "$W" "Read @~/notes/pricing-plan.md and @/etc/hostname before you answer."
# every line that holds an @path lies inside a fenced block (Claude Code loads `@path` lines outside one as files)
eq "$(awk '/^~~~~+$/ { if (!open) { open = 1; fence = $0 } else if ($0 == fence) open = 0; next } !open && /(^|[[:space:]])@[^[:space:]]/ { n++ } END { print n + 0 }' "$W")" 0 "no @path stands outside a fence"
eq "$(grep -c '^~~~~~~$' "$W")" 2 "a message that holds a line of five tildes gets a fence of six"
# -- credential shapes: masked in the words file AND in the archive; plain prose is left alone
M="$RV/mask"; mkdir -p "$M"; PD="$HOME/.claude/projects/$(slug "$M")"; mkdir -p "$PD"; C="$PD/s.jsonl"
say "$C" "2026-11-01T10:00:00.000Z" "db postgres://shop:hunter2secret@db.example.invalid/prod and AWS_SECRET_ACCESS_KEY=abcdEFGH1234ijklMNOP5678qrstUVWX9012yzAB and a JWT eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U and ghs_abcdefghijklmnopqrstuvwxyz0123456789 and sk_test_abcdefghijklmnop1234 and shpat_abcdefghijklmnopqrstuvwxyz012345 and npm_abcdefghijklmnopqrstuvwxyz0123456789 and glpat-abcdefghij1234567890 and Authorization: Bearer abcdefghijklmnop1234567890 and password: Tr0ub4dor&3x. The secret: nobody reads the manual, and the token of our thanks is a sticker. $(long "Plain words stay." 20)"
words build --quiet --root "$M" --owner Pat; W="$M/.specswarm/mentor/owner-words.md"
for leak in hunter2secret abcdEFGH1234ijklMNOP5678 eyJhbGciOiJIUzI1NiJ9 ghs_abcdefgh sk_test_abcdefgh shpat_abcdefgh npm_abcdefgh glpat-abcdefgh abcdefghijklmnop1234567890 Tr0ub4dor; do
  hasnt "$W" "$leak"; hasnt "$M/.specswarm/mentor/archive/messages.jsonl" "$leak"
done
has "$W" "postgres://shop:[masked: looked like a credential]@db.example.invalid/prod"
has "$W" "The secret: nobody reads the manual, and the token of our thanks is a sticker."
# -- the budget: one pasted log must not push the rulings out; other scripts are not counted as Latin
M="$RV/budget"; mkdir -p "$M"; PD="$HOME/.claude/projects/$(slug "$M")"; mkdir -p "$PD"; C="$PD/s.jsonl"
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do say "$C" "2026-11-${i}T10:00:00.000Z" "RULING$i $(long "a ruling with its reason, about two thousand characters long." 32)"; done
say "$C" "2026-11-20T10:00:00.000Z" "PASTEDLOG $(long "a log line that was pasted in one piece and is very long indeed" 1600)"
words build --quiet --root "$M" --owner Pat --max-tokens 40000; W="$M/.specswarm/mentor/owner-words.md"
eq "$(grep -c '^RULING' "$W") $(grep -c PASTEDLOG "$W") $(info "$M" words_left_out)" "12 0 1" "twelve rulings stay, the one huge paste is left out"
has "$W" "one message may take a quarter of the budget at most"
python3 - "$WORDS" <<'PY' && ok || bad "tokens_of counts other scripts like Latin text"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("words", sys.argv[1]); w = importlib.util.module_from_spec(spec); spec.loader.exec_module(w)
latin, cjk = "a ruling " * 100, "価格は据え置きです。" * 90
sys.exit(0 if w.tokens_of(cjk) >= len(cjk) * 0.9 and w.tokens_of(latin) < len(latin) / 2.5 else 1)
PY
# -- CLAUDE.md is the owner's file: byte for byte, whatever it looks like
faithful() {   # faithful <label> : link then unlink must give $RV/cm/CLAUDE.md back exactly
  cp -p "$RV/cm/CLAUDE.md" "$RV/cm.before" 2>/dev/null || cp "$RV/cm/CLAUDE.md" "$RV/cm.before"
  words link --root "$RV/cm" --owner Pat >/dev/null 2>&1; grep -q '^@\.specswarm/mentor/owner-words\.md' "$RV/cm/CLAUDE.md" && ok || bad "$1: link did not add the import line"
  head -c "$(wc -c < "$RV/cm.before" | tr -d ' ')" "$RV/cm/CLAUDE.md" | cmp -s - "$RV/cm.before" && ok || bad "$1: link changed bytes that were there"
  words unlink --root "$RV/cm" >/dev/null 2>&1; cmp -s "$RV/cm/CLAUDE.md" "$RV/cm.before" && ok || bad "$1: link then unlink did not give the file back byte for byte"
}
mkdir -p "$RV/cm"
printf '# Notes\r\n\r\nRule one.\r\n' > "$RV/cm/CLAUDE.md"; faithful "CRLF line endings"
words link --root "$RV/cm" --owner Pat >/dev/null; eq "$(tr -d '\r' < "$RV/cm/CLAUDE.md" | wc -l | tr -d ' ') $(grep -c "$(printf '\r')\$" "$RV/cm/CLAUDE.md")" "$(wc -l < "$RV/cm/CLAUDE.md" | tr -d ' ') $(wc -l < "$RV/cm/CLAUDE.md" | tr -d ' ')" "the block is written with the file's own line endings"; words unlink --root "$RV/cm" >/dev/null
printf '# Jos\351 keeps notes in Latin-1\n' > "$RV/cm/CLAUDE.md"; faithful "bytes that are not UTF-8"
printf '# No newline at the end' > "$RV/cm/CLAUDE.md"; faithful "no trailing newline"
printf '# Private\n' > "$RV/cm/CLAUDE.md"; chmod 600 "$RV/cm/CLAUDE.md"; faithful "mode 600"
eq "$(ls -l "$RV/cm/CLAUDE.md" | cut -c1-10)" "-rw-------" "the file keeps its permissions"
rm -f "$RV/cm/CLAUDE.md"; printf '# Agents\n' > "$RV/cm/AGENTS.md"; ln -s AGENTS.md "$RV/cm/CLAUDE.md"
words link --root "$RV/cm" --owner Pat >/dev/null
[ -L "$RV/cm/CLAUDE.md" ] && ok || bad "a CLAUDE.md that is a symlink was replaced by a file"
has "$RV/cm/AGENTS.md" "@.specswarm/mentor/owner-words.md"
words unlink --root "$RV/cm" >/dev/null; eq "$(cat "$RV/cm/AGENTS.md")" "# Agents" "…and unlink takes it out of the file the link points at"
rm -f "$RV/cm/CLAUDE.md" "$RV/cm/AGENTS.md"; printf '# Locked\n' > "$RV/cm/CLAUDE.md"; chmod 444 "$RV/cm/CLAUDE.md"
if [ "$(id -u)" != 0 ]; then
  OUT="$(words link --root "$RV/cm" --owner Pat 2>&1)"; eq "$?" 1 "a read-only CLAUDE.md: link says it could not, exit 1"
  hass "$OUT" "CLAUDE.md is read-only. CLAUDE.md was not changed, so the words file is not loaded." "…in plain words"
  eq "$(cat "$RV/cm/CLAUDE.md") $(ls -l "$RV/cm/CLAUDE.md" | cut -c1-10)" "# Locked -r--r--r--" "…and the file is as it was"
else skip "running as root: a read-only file cannot be tested"; fi
chmod 644 "$RV/cm/CLAUDE.md"
# -- an opening mark whose closing mark was deleted must never cost the text below it
printf '# Mine\n\n%s\n\n## My own notes\n\nNever deploy on Friday.\n' '<!-- specswarm:owner-words (added by /ss:mentor-init. Remove this whole block to stop loading the file.) -->' > "$RV/cm/CLAUDE.md"
words link --root "$RV/cm" --owner Pat >/dev/null; words unlink --root "$RV/cm" >/dev/null
has "$RV/cm/CLAUDE.md" "Never deploy on Friday."
hasnt "$RV/cm/CLAUDE.md" "@.specswarm/mentor/owner-words.md"
# -- the marks are there but the import line was taken out: health and link must agree, and link must mend it
printf '# Mine\n' > "$RV/cm/CLAUDE.md"; words link --root "$RV/cm" --owner Pat >/dev/null; words build --quiet --root "$RV/cm" --owner Pat
grep -v '^@' "$RV/cm/CLAUDE.md" > "$RV/cm.tmp"; cat "$RV/cm.tmp" > "$RV/cm/CLAUDE.md"
hass "$(words health --root "$RV/cm" --owner Pat)" "CLAUDE.md here does not load the words file" "marks without the import line: health says not loaded"
OUT="$(words link --root "$RV/cm" --owner Pat)"; hass "$OUT" "put the line that loads the words file back into the marked block" "…and link mends it"
eq "$(grep -c '^@\.specswarm/mentor/owner-words\.md$' "$RV/cm/CLAUDE.md") $(grep -c 'specswarm:owner-words' "$RV/cm/CLAUDE.md")" "1 2" "one import line, one block"
hasnts "$(words health --root "$RV/cm" --owner Pat)" "NEEDS A LOOK" "…and health agrees"
# -- the import line without the marks is still a file that loads the words
printf '# Mine\n\n@.specswarm/mentor/owner-words.md\n' > "$RV/cm/CLAUDE.md"
hasnts "$(words health --root "$RV/cm" --owner Pat)" "does not load" "an import line of the owner's own counts as loading"
hass "$(words link --root "$RV/cm" --owner Pat)" "already loads the words file (through a line of your own" "link adds no second import"
hass "$(words unlink --root "$RV/cm")" "Remove that line yourself: nothing was changed." "unlink does not touch a line it did not write"
if command -v flock >/dev/null 2>&1; then
  cp "$RV/cm/CLAUDE.md" "$ME/CLAUDE.md"; printf 'BUILDER_DIR=%s\nLEAN=off\nBUSY_RE=%s\n' "$ME/app" "$NOBUSY" > "$ME/.specswarm/conduct/config"
  go r1; eq "$(argv_has --settings)" "True" "the dispatcher keeps that CLAUDE.md out of a builder too"
fi
# -- a words file git already tracks: said plainly, and the ignore line is not added again and again
M="$RV/tracked"; mkdir -p "$M"; git init -q "$M"; words link --root "$M" --owner Pat >/dev/null; words build --quiet --root "$M" --owner Pat
git -C "$M" add -f .specswarm/mentor/owner-words.md; git -C "$M" commit -q -m "by mistake"
OUT="$(words link --root "$M" --owner Pat; words link --root "$M" --owner Pat)"
hass "$OUT" "WARNING: git already tracks the words file here." "link warns"
eq "$(grep -c '^\.specswarm/mentor/$' "$M/.gitignore")" 1 "the ignore line stays single"
hass "$(words health --root "$M" --owner Pat)" "git tracks the words file in this repository" "health says what is true and what to run"
# -- the conversation's size is not reported from before a compaction
python3 -c 'import json,sys
rows=[{"type":"assistant","message":{"model":"m","usage":{"input_tokens":10,"cache_read_input_tokens":915000,"output_tokens":0}}},{"type":"system","subtype":"compact_boundary"},{"type":"user","isCompactSummary":True,"message":{"role":"user","content":"summary"}}]
open(sys.argv[1],"w").write("\n".join(json.dumps(r) for r in rows)+"\n")' "$RV/compacted.jsonl"
hasnts "$(words health --root "$RV/cm" --owner Pat --transcript "$RV/compacted.jsonl")" "This conversation now carries" "no size is claimed right after a compaction"
# -- what counts as a running dispatcher
python3 - "$PLUGIN_DIR/lib/conduct/loop.py" <<'PY' && ok || bad "runs_dispatcher: a real dispatcher was missed, or a mention was counted"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("loop", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
yes = ["bash /p/lib/conduct/dispatch.sh a --dir /t", "/bin/bash -x /p/conduct/dispatch.sh a", "bash --norc /p/conduct/dispatch.sh a", "bash -o pipefail /p/conduct/dispatch.sh a", "bash /my plugins/ss/lib/conduct/dispatch.sh a", "sh ./conduct/dispatch.sh"]
no = ["bash -c cd /x && edit plugins/ss/lib/conduct/dispatch.sh", "vim /p/conduct/dispatch.sh", "grep x /p/conduct/dispatch.sh", "bash -lc 'bash /p/conduct/dispatch.sh a'", "bash other.sh | tee /p/conduct/dispatch.sh.log", "bash /p/conduct/dispatch.sh.bak a"]
sys.exit(0 if all(m.runs_dispatcher(c) for c in yes) and not any(m.runs_dispatcher(c) for c in no) else 1)
PY
# -- a second run tells the truth about what it did not do
S2="$RV/second"; mkdir -p "$S2"; git init -q "$S2/app"; git -C "$S2/app" commit -q --allow-empty -m one; git init -q "$S2/other"; git -C "$S2/other" commit -q --allow-empty -m one
( cd "$S2" && bash "$SCAFFOLD" --project-name "Two" --builder-dir ./app --owner Pat >/dev/null 2>&1 )
OUT="$(cd "$S2" && bash "$SCAFFOLD" --project-name "Two" --builder-dir ./other --words off --lean off 2>&1)"
hass "$OUT" "The config names $S2/app as the builder tree, not $S2/other. It was not changed" "another --builder-dir is not silently reported as the tree"
hass "$OUT" "The config already says WORDS=on. --words off did not change it" "--words that changes nothing is said"
hass "$OUT" "The config already says LEAN=on. --lean off did not change it" "--lean that changes nothing is said"
# the owner took the block out, as the block itself says to: a later run does not put it back
words unlink --root "$S2" >/dev/null; cp "$S2/CLAUDE.md" "$RV/claude.before"
OUT="$(cd "$S2" && bash "$SCAFFOLD" --project-name "Two" --builder-dir ./app 2>&1)"
eq "$(cmp -s "$S2/CLAUDE.md" "$RV/claude.before" && echo same)" same "a block the owner removed is not put back by a later run"
hass "$OUT" "The config says WORDS=on, but CLAUDE.md here does not load the words file" "…and the run says how to load it or stop collecting"
OUT="$(cd "$S2" && bash "$SCAFFOLD" --project-name "Two" --builder-dir ./app --words on 2>&1)"
has "$S2/CLAUDE.md" "@.specswarm/mentor/owner-words.md"
# an old config: blank lines after an empty OWNER= stay, CRLF stays, a merged kickoff offer is not overwritten
S3="$RV/third"; mkdir -p "$S3/.specswarm/conduct"; git init -q "$S3/app"; git -C "$S3/app" commit -q --allow-empty -m one
printf 'BUILDER_DIR=%s\r\nOWNER=\r\n\r\n\r\n# my note\r\nMODEL=sonnet\r\n' "$S3/app" > "$S3/.specswarm/conduct/config"; echo "my kickoff" > "$S3/MENTOR-KICKOFF.md"
( cd "$S3" && bash "$SCAFFOLD" --project-name "Three" --builder-dir ./app --owner Pat >/dev/null 2>&1 )
eq "$(head -6 "$S3/.specswarm/conduct/config" | od -c | tr -s ' ' | cut -d' ' -f2- | tr -d '\n ' )" "$(printf 'BUILDER_DIR=%s\r\nOWNER=Pat\r\n\r\n\r\n# my note\r\nMODEL=sonnet\r\n' "$S3/app" | od -c | tr -s ' ' | cut -d' ' -f2- | tr -d '\n ')" "the old lines stand, blank lines and CRLF included, with only OWNER filled"
eq "$(grep -c "$(printf '\r')\$" "$S3/.specswarm/conduct/config")" "$(wc -l < "$S3/.specswarm/conduct/config" | tr -d ' ')" "appended settings use the file's own line endings"
echo "what I merged by hand" > "$S3/MENTOR-KICKOFF.md.new"
OUT="$(cd "$S3" && bash "$SCAFFOLD" --project-name "Three" --builder-dir ./app 2>&1)"
eq "$(cat "$S3/MENTOR-KICKOFF.md.new")" "what I merged by hand" "an existing MENTOR-KICKOFF.md.new is left as it is"
echo '<!-- kickoff template: v7.22.0 -->' >> "$S3/MENTOR-KICKOFF.md"; rm -f "$S3/MENTOR-KICKOFF.md.new"
OUT="$(cd "$S3" && bash "$SCAFFOLD" --project-name "Three" --builder-dir ./app 2>&1)"
[ ! -e "$S3/MENTOR-KICKOFF.md.new" ] && ok || bad "the comment that stops the kickoff offer did not stop it"
hasnts "$OUT" "kickoff:" "…and nothing is said about the kickoff any more"
# -- the mentor directory is the builder tree: one line about its stack laws, not two with two remedies
if [ -n "$JQ" ]; then
  bash "$LAWS_SETUP" install --root "$F/m5" >/dev/null 2>&1
  printf '\n## Forms use the schema\n\n> Every form is parsed with the schema, never by hand.\n' >> "$F/m5/.specswarm/laws.md"
  MSG="$(cd "$F/m5" && printf '{}' | bash "$START_HOOK" 2>/dev/null | jq -r '.systemMessage')"
  eq "$(printf '%s' "$MSG" | grep -o 'Stack laws need a look' | wc -l | tr -d ' ')" 1 "same tree: the stack laws are mentioned once"
fi
# -- the brief
BG="$RV/brief"; mkdir -p "$BG/process"; git init -q "$BG/app"; git -C "$BG/app" commit -q --allow-empty -m one
( cd "$BG" && bash "$SCAFFOLD" --project-name "B" --builder-dir ./app --owner "Pat Lee" >/dev/null 2>&1 )
printf '## Forms\n\n> Use the schema.\n' > "$BG/process/laws.md"
OUT="$(cd "$BG" && bash "$LAWS_BRIEF" --laws-file process/laws.md --minutes 08 2>&1)"; eq "$?" 0 "--minutes 08 is eight minutes, not an error"
has "$BG/dispatch/prompts/laws-setup.md" "8 minutes."
has "$BG/dispatch/prompts/laws-setup.md" "the owner is Pat Lee, and the words were recorded on $(date +%Y-%m-%d)."
has "$BG/dispatch/prompts/laws-setup.md" "this brief tells you to make that one edit to the project's lint, test or CI step"
# refresh: the builder must read the list BEFORE anything re-stamps, and must leave the owner's lines standing
bash "$LAWS_SETUP" install --root "$BG/app" >/dev/null 2>&1
printf '\n## Forms use the schema\n\n> Every form is parsed with the schema, never by hand.\n' >> "$BG/app/.specswarm/laws.md"
OUT="$(cd "$BG" && bash "$LAWS_BRIEF" --refresh 2>&1)"; RB="$(ls "$BG"/dispatch/prompts/laws-refresh-*.md 2>/dev/null | head -1)"
[ -n "$RB" ] && ok || bad "a refresh brief gets a dated name of its own, so a second one does not overwrite the first"
has "$RB" "Do NOT begin with \`setup.sh install\`"
has "$RB" "If the list holds one of those: leave the stamp alone."
hasnt "$RB" "start at L1"
# …because this is what install does to the list (the reason for the rule above)
BEFORE="$(bash "$LAWS_SETUP" check --root "$BG/app" 2>&1 | grep -c 'no check yet')"; eq "$BEFORE" 1 "check lists the law without a check"
# a tree the config protects: no brief is written for it
sed -i.bak "s|^NEVER_BUILD_IN=.*|NEVER_BUILD_IN=/somewhere/else:$BG/app|" "$BG/.specswarm/conduct/config"; rm -f "$BG"/dispatch/prompts/*
OUT="$(cd "$BG" && bash "$LAWS_BRIEF" --laws-file process/laws.md 2>&1)"; eq "$?" 2 "a tree under NEVER_BUILD_IN gets no brief"
hass "$OUT" "is listed under NEVER_BUILD_IN in the config, so no builder may work there." "…and it says to name a worktree"
[ -z "$(ls "$BG/dispatch/prompts" 2>/dev/null)" ] && ok || bad "a brief was written for a protected tree"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[H] the shipped texts agree with the code"
TPL="$PLUGIN_DIR/templates/mentor/conduct-config.template"
for key in WORDS WORDS_MIN_CHARS WORDS_MAX_TOKENS LEAN REVIEW OWNER; do eq "$(grep -c "^${key}=" "$TPL")" 1 "the config template has ${key}"; done
has "$PLUGIN_DIR/templates/mentor/mentor-kickoff.template.md" "kickoff template: v7.22.0"
has "$PLUGIN_DIR/templates/mentor/mentor-kickoff.template.md" ".specswarm/mentor/owner-words.md"
for ph in SLICE TITLE BUILDER_DIR BRANCH PUSH_LINE PRECONDITION PLUGIN_DIR SLICE_TEXT BUDGET_MINUTES; do has "$PLUGIN_DIR/templates/mentor/laws-brief.template.md" "{{${ph}}}"; done
MI="$PLUGIN_DIR/commands/mentor-init.md"
has "$MI" 'lib/conduct/laws-brief.sh" --laws-file process/stack-laws-in-the-owners-words.md'
has "$MI" 'lib/conduct/laws-brief.sh" --refresh'
has "$MI" 'lib/mentor/words.py" unlink'
has "$MI" "--lean on|off"
has "$PLUGIN_DIR/commands/conduct.md" "The owner's words stay with the mentor (v7.22.0)"
has "$ROOT_DIR/CHANGELOG.md" "## [$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PLUGIN_DIR/.claude-plugin/plugin.json" | head -n1)]"
# the words script runs on the Python a stock Mac ships (3.9): nothing newer than that in its syntax
for py in "$WORDS" "$PLUGIN_DIR/lib/conduct/loop.py"; do
  if python3 -c 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read(), feature_version=(3, 9))' "$py" 2>/dev/null; then ok; else bad "${py#"$ROOT_DIR"/} uses syntax newer than Python 3.9"; fi
done

echo ""
echo "Results: $PASS passed, $FAIL failed, $SKIP skipped"
[ "$FAIL" -eq 0 ]
