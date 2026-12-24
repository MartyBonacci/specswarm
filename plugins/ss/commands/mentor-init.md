---
description: Set up a mentor directory for the mentor→builder operating pattern, or bring an existing one up to date (v7.18.0; v7.22.0 adds the owner's words, the stack laws through a builder, and the second run). Stamps out MENTOR-KICKOFF.md (the standing role), process/escalation-boundary.md (three-lane human-escalation model), process/PARKING-LOT.md (verbatim idea capture), the conduct dispatch config, and a SessionStart hook that injects the mentor role every session — making the role structural instead of a paste ritual. Companion to /ss:conduct.
effort: low
args:
  - name: project_name
    description: Human-readable project name for the kickoff (e.g. "Custom Cult v3"). Asked interactively if omitted.
    required: false
  - name: --builder-dir
    description: Path to the builder git repo (typically a subdirectory of the mentor directory). Asked interactively if omitted.
    required: false
  - name: --owner
    description: (v7.22.0) The name of the person who answers the builders' questions. Asked if omitted.
    required: false
---

# SpecSwarm Mentor Init

Sets up the current directory as a **mentor directory** — the home of a mentor instance that drives a headless builder via `/ss:conduct`, and never writes the builder repo's application code itself.

The layout this creates (proven in the Custom Cult v3 pilot, ~500 dispatches):

```
<mentor-dir>/
├── CLAUDE.md                  # v7.22.0: one marked block that loads the owner's words (an existing file is kept)
├── MENTOR-KICKOFF.md          # the standing role — SessionStart hook injects it every session
├── process/
│   ├── escalation-boundary.md # what self-resolves vs subagent-verifies vs goes to the human
│   ├── PARKING-LOT.md         # verbatim idea capture — the human never holds a mental note
│   └── DECISIONS.md           # v7.21.0: written by the dispatcher once a builder asks a question
├── dispatch/prompts/          # your authored slice prompts live here
├── STATUS.md                  # v7.21.0: written by the dispatcher on the first run (what is running, what waits)
├── .specswarm/mentor/         # v7.22.0: owner-words.md (the owner's messages, word for word) and its append-only archive
├── .specswarm/conduct/
│   ├── config                 # BUILDER_DIR, MODEL, TIMEOUT, WATCH_PORTS; v7.21.0: REVIEW, LEAN, QUEUE and the rest of the loop's switches
│   ├── runs/                  # every dispatch's audit trail
│   └── locks/                 # one-builder-per-tree, mechanically enforced
└── .claude/
    ├── settings.json          # SessionStart hook wired (merged, never clobbered)
    └── hooks/mentor-role.sh   # cats MENTOR-KICKOFF.md into session context
```

## Steps

Run this in the directory that is to be (or already is) the mentor directory. It is safe to run again at any time: nothing of the owner's is ever overwritten, and a second run is how an older mentor directory learns what newer versions added.

### 1. Resolve inputs

If `project_name`, `--builder-dir` or `--owner` was not provided, ask the user (AskUserQuestion or plain prompt). The builder dir must be an existing git repo, typically the project checked out *inside* this mentor directory (e.g. `./my-app`). If the intended builder repo doesn't exist yet, stop and have the user clone or create it first. The owner is the person who answers the builders' questions: their name goes on the `DECISIONS FOR …` line of every report.

If `.specswarm/conduct/config` already exists here, this is a **second run**. Read the config first. Ask only about what it does not say (see step 2).

### 2. Run the scaffold

```bash
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/scaffold.sh" \
  --project-name "<project_name>" \
  --builder-dir "<builder-dir>" \
  --owner "<owner>"
```

- **First run.** It creates what is missing and prints what it noticed about the builder tree. `--words off` leaves the owner's words out (step 3 says what they are); the default is on.
- **Second run.** It appends the settings the current template has and the config lacks, each with its comment, and changes no existing line. Two settings change what builders or the mentor are given, so it appends them only when told which way, and prints `NOT set` for them otherwise. Ask the owner, then run it again with the answers:
  - `--lean on|off`. On: builders start without the owner's plugins and MCP servers (recommended: a builder runs with permissions bypassed). Off: builders keep them, for a project whose builders use one.
  - `--words on|off`. Step 3.
- If it says the kickoff is not the current template's, it has written the current one to `MENTOR-KICKOFF.md.new`. Show the owner the difference and merge what they want. Never replace their file.

**Read what it printed under `noticed:` to the owner, and act on each line before the first dispatch.** They are things that cost a real project a run:

- *The builder tree holds a `.env`.* Ask what it reaches. If it reaches a real database or holds live keys: add that tree to `NEVER_BUILD_IN` in the config, create a worktree for builders (`git -C <repo> worktree add ../<name> -b <branch>`), give it a `.env` that reaches local services only, and say "tests use a test database only" in every brief.
- *Paths that are not committed.* A builder in a worktree sees only what is committed. If the spec you will brief from is among them, get it committed first (a builder commits it, or the owner does).
- *No remote.* Do not order a push in a brief.
- *No stack laws yet.* Step 4.

### 3. The owner's words (v7.22.0)

**Why.** A mentor session runs for weeks. When Claude Code summarizes it, the owner's rulings survive as one-line labels and the reasons behind them are lost. In the pilot, a mentor that had been summarized many times was asked six questions that turned on its owner's earlier rulings, and made the owner's call in four. A fresh mentor that started with the owner's own messages loaded made all six and gave the date and the reason for each. (One run each, with the whole file loaded. A file of only the longest messages kept the rulings and lost reasons, which is why the line is at 500 characters.)

**What it is.** With `WORDS=on`:

- `.specswarm/mentor/owner-words.md` holds the owner's longer messages to the mentor in this directory (500 characters or more), word for word, dated, oldest first. No model writes it and nothing is summarized. Text that looks like a credential is masked before it is stored (common shapes only: it is a seat belt, not a guarantee).
- This directory's `CLAUDE.md` gets one marked block that imports that file (an existing `CLAUDE.md` is kept, and the block is added at its end). So the mentor has the words at every start and gets them back after every compaction.
- The plugin's hooks rebuild the file after every turn and before every compaction. An append-only archive beside it keeps every message, so the words outlive the conversation files Claude Code deletes after 30 days.
- A session in this directory opens with one line that begins `Mentor memory:`. If that line says `NEEDS A LOOK`, tell the owner at once.

**Tell the owner, in these words or your own:**

- The file holds what they typed to the mentor. It stays on this machine, under `.specswarm/mentor/`. If this directory is inside a git repository, that folder is added to `.gitignore`.
- Builders never receive it: the dispatcher keeps this directory's `CLAUDE.md` out of every builder.
- The file has a budget (`WORDS_MAX_TOKENS`, 40000 by default, about a fifth of a 200K context). When the messages no longer fit, the newest are kept and the file says where the rest are. With a larger context window they can raise it.
- To switch it off: `WORDS=off` in the config, and `python3 "${CLAUDE_PLUGIN_ROOT}/lib/mentor/words.py" unlink` takes the block out of `CLAUDE.md`. Removing the block by hand also stops the loading; a later run of this command does not put it back unless it is told `--words on`.
- The archive (`.specswarm/mentor/archive/messages.jsonl`) keeps every message they typed in this directory, also after Claude Code has deleted the conversation itself. To take a message out for good, delete its line from that file; the next turn rebuilds the words file without it. To take everything out, delete `.specswarm/mentor/`.
- What is not in the file: short replies ("yes", "option 2"), and anything typed through a program other than Claude Code's own terminal or app (turns that arrive through an SDK are taken as sent by a program).

The words cannot be used when the mentor directory is itself the builder tree (its `CLAUDE.md` is then the builders' own). The scaffold switches them off and says so.

### 4. Stack laws: the owner states them, a builder writes the checks (v7.22.0)

**Why here.** A stack law is a rule in the owner's own words plus a check in the repo that fails when the rule is broken (`/ss:init` Step 6.9). It takes two parties who are never in the same room: the owner, who talks to you, and someone who writes in the repo, which you do not. A builder runs headless and usually without plugins, so it cannot run `/ss:init --laws` and has nobody to ask.

**If the builder repo has no `.specswarm/laws.md`:**

1. Ask the owner, in plain conversation, not as multiple choice: *"What rules do you find yourself repeating to every developer or agent on this codebase? Write each one the way you would say it."* You may suggest rules you noticed, marked as yours, for them to accept, reword or reject. **Never take a law from the code**: it holds both the pattern the owner wants and the one they are leaving.
2. Write their answers, word for word, to `process/stack-laws-in-the-owners-words.md`: one `## ` heading per law (a short name), their words under it as a quote. Read the file back to them and change what they correct. If they have no rules to state now, skip this step and say that it can be run later.
3. Make the brief, read it, and dispatch it with the owner's go:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/laws-brief.sh" --laws-file process/stack-laws-in-the-owners-words.md
```

4. Verify the run as `/ss:conduct` §3 says, and in particular: the owner's words in `.specswarm/laws.md` are exactly the ones in your file; `bash .specswarm/laws/run.sh prove` and `bash .specswarm/laws/run.sh` pass when YOU run them in the builder's tree; `bash "${CLAUDE_PLUGIN_ROOT}/lib/laws/setup.sh" check --root <tree>` prints nothing. Bring the builder's questions and each law's count of old sites to the owner.

**If it has stack laws, and a session-start line or a dispatch says the setup "needs a look"** (a law without a check, the owner's words changed, a dependency that moved a major version, a newer runner): that is a builder job too. Three kinds of line are the owner's to settle (their words changed, the runner was edited by hand, a dependency moved a major version): the brief tells the builder to leave those standing and bring them back as questions, so ask the owner, and send the builder again once they have answered. A law the owner chose to leave without a check keeps its line: that is a true statement, not a job. Otherwise send it before the next feature:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/laws-brief.sh" --refresh
```

Nobody has to remember to ask: the dispatcher asks on every dispatch (`laws:` in its output, and a line under FACTS), and a session in this directory asks at its start.

### 5. Review with the owner, then hand off

Walk them through what was created, then tell them:
   - **Edit `MENTOR-KICKOFF.md`** to taste. It is the live role text, read by the hook on every session start.
   - **Confirm the Standing Authorizations** in `process/escalation-boundary.md` (who may push what, and who merges: that is their call, not yours).
   - **Set `WATCH_PORTS`** in `.specswarm/conduct/config` if the project runs dev or e2e webservers, and look at the loop's switches below it (v7.21.0).
   - **Restart the Claude Code session** in this directory so the hooks fire and `CLAUDE.md` loads. From then on, every session opens already knowing it is the mentor.
   - First dispatch: `/ss:conduct` (it walks the prompt grammar).
   - Recommended: install the **`ss-status` plugin** from this marketplace and run `/ss-status:install` once. The statusline then shows background-builder state in real time (`🔨 building` / `✓ safe to close`).

## Why the hook matters

Role drift was the pilot's most persistent meta-problem: after every `/clear`, softer signals (memory, handoff files) kept getting out-weighed by the default "implement directly" instinct, forcing a manual kickoff paste as "the strongest signal." The SessionStart hook makes the role load-bearing infrastructure instead of human ceremony — the strongest signal, delivered automatically, every time.
