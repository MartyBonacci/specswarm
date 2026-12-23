---
description: Mentor→builder headless dispatch loop (v7.18.0). Author a slice prompt in the proven grammar, dispatch it to a headless builder in the target repo (opus-pinned, per-tree locked, group-killed on timeout, fully audited), then run the INDEPENDENT verification protocol — commit-hash check, real-diff read, targeted gates — never trusting the builder's self-report. Extracted from the Custom Cult v3 mentor pilot (~500 audited dispatches; every rule below is incident-tested).
effort: medium
args:
  - name: name
    description: Short slug for this dispatch (becomes .specswarm/conduct/runs/<ts>-<name>). Omit to get loop guidance / status.
    required: false
  - name: --prompt-file
    description: Path to the authored slice prompt. If omitted, this command walks you through authoring one first.
    required: false
  - name: --dir
    description: Alternate builder git tree (worktree lane). Default is BUILDER_DIR from .specswarm/conduct/config.
    required: false
  - name: --resume
    description: Builder session_id to resume (from a prior run's output.json) — the recovery path for died runs.
    required: false
  - name: --resume-anyway
    description: (v7.21.0) With --resume, when the dispatcher refused the resume because that session carries more than RESUME_MAX_CONTEXT tokens. Resumes anyway; the override is logged.
    required: false
  - name: --no-review
    description: (v7.21.0) Skip the fresh-context reviewer for this one dispatch.
    required: false
  - name: --full-profile
    description: (v7.21.0) Give this one builder the user's plugins and MCP servers although the config says LEAN=on.
    required: false
  - name: --timeout
    description: Wall-clock budget in seconds. Default 3600. e2e-heavy slices need ≥4500 (75 min) or a TARGETED gate set.
    required: false
  - name: --model
    description: Model for the headless builder. Default opus (pinned — headless cannot inherit the session's roaming model).
    required: false
---

# SpecSwarm Conduct — the mentor→builder dispatch loop

You are operating as a **mentor**: you make decisions, author builder prompts, and verify results. **You do not write the builder repo's application code yourself** — all repo writes route through headless builder dispatches. This separation exists because the verifier must not be the brain that wrote the code.

The loop: **author prompt → dispatch → independent verify → (spec-mentor adversarial pass) → human sighted gate**. The pilot's measured shape: ~9-10 verification commands per dispatch. That ratio is not overhead; it is the load-bearing wall.

## 0. Preconditions

```bash
CONDUCT_ROOT="$PWD/.specswarm/conduct"
if [ ! -f "$CONDUCT_ROOT/config" ]; then
  echo "❌ No conduct config. Run /ss:mentor-init first (scaffolds config + mentor kit)."
  exit 1
fi
cat "$CONDUCT_ROOT/config"
BUILDER_DIR=$(grep -E '^BUILDER_DIR=' "$CONDUCT_ROOT/config" | cut -d= -f2-)

# Tree state BEFORE dispatching — record base commit + branch; you will check
# the builder's report against these.
git -C "$BUILDER_DIR" symbolic-ref -q HEAD
git -C "$BUILDER_DIR" log --oneline -1
git -C "$BUILDER_DIR" status --short

# One builder per tree — if a lock is held, WAIT (never dispatch into a busy tree)
ls "$CONDUCT_ROOT/locks/" 2>/dev/null && cat "$CONDUCT_ROOT"/locks/*.lock 2>/dev/null
```

## 1. Author the prompt (the proven grammar)

Write the prompt to a file (e.g. `dispatch/prompts/<name>.md` or a scratch path) with these sections, in this order. Slices that skip a section earn the failure that section prevents.

1. **Header** — slice name, repo/branch, expected base commit, and verbatim: *"Single-turn run — run every gate SYNCHRONOUSLY in your turn; NEVER background a gate and await its notification (headless runs get no later turns)."*
2. **§0 PRECONDITIONS — verify, don't trust this prompt.** List the facts the builder must confirm against the tree before writing code (base commit, branch, the specific functions/files this slice builds on). *"The mentor believes them true; you prove them — if one fails, STOP and report the mismatch instead of building on sand."*
3. **THE SLICE** — one narrow, completable goal. What exists after this run that didn't before.
4. **RULINGS** — numbered decisions (D1, D2…) made *for* this slice, each with its trap called out explicitly ("TRAP: nothing may depend on X"). End with: *"decided within the blessed spec; flag disagreements, don't silently deviate."*
5. **SCOPE FENCE — what this slice is NOT.** Name adjacent work and forbid it. Emergent findings get LEDGERED in the report, not fixed.
6. **TESTS** — RED-first where a defect is claimable; name the exact suites/configs.
7. **GATES — a TARGETED set.** Name each gate command. Wide sweeps belong to YOUR verification pass, not the builder's budget.
8. **BUDGET + COMMIT DISCIPLINE** — wall-clock budget, then verbatim: *"Commit PER COMPLETED ITEM. If you near the budget: COMMIT everything verified, write an honest partial report naming exactly what is un-run, and end — never die silent, never background-and-await."* If the builder may push, name the exact leaf branch: pushes go to **the feature branch named in the header only — never to a shared branch** (`main`/`dev`/`sprint`) on the builder's own initiative. Promotion up the hierarchy is always a separate **ship dispatch** you author after the human's blessing, naming the exact merge (`<leaf> → <parent>`) — the builder executes that merge too (it is the hands for all repo writes); the blessing chain is the authorization.
9. **REPORT** — the dispatcher appends a fixed eight-line report header to every prompt by itself (VERDICT, TIP, GATES, FILES, DEVIATIONS, DECISIONS, REDS, RESIDUE — see §2), so you never write that part. In your own REPORT section require what is specific to this slice: commit hashes per item (*"a report without hashes is an unfinished report"*), gate outputs verbatim (counts, not adjectives), honest limits, and a final `DISPATCH_RESULT: <ok|blocked|partial> …` sentinel line. If decisions surfaced that need the human: 2-4 options each + recommended default, written so AskUserQuestion can present them verbatim.

## 2. Dispatch

```bash
# Run in the BACKGROUND (run_in_background: true) — a dispatch takes minutes to
# hours. You will be re-invoked when it finishes; author the next slice's
# prompt or triage the parking lot while you wait.
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/dispatch.sh" <name> --timeout <secs> < <prompt-file>
```

Exit 3 = tree busy (another dispatch holds the lock — wait, never force). The run lands in `.specswarm/conduct/runs/<ts>-<name>/` with `prompt.md`, `output.json`, `result.md`, `stderr.log`, `meta`, `exit-code`. The printed `session_id` is your `--resume` handle. Since v7.21.0 the folder also holds `brief.md` (your prompt as you wrote it), `result.builder.md` (the report alone), `dispatcher-block.md`, `review.md`, `review/`, `summary.json` and `prerun.json`.

**What the dispatcher does on every run, so nobody has to remember it (v7.19.4):**

- **Report header.** Appends the eight-line report format to the prompt. The builder's `result.md` then opens with `VERDICT:`, `TIP:`, `GATES:`, `FILES:`, `DEVIATIONS:`, `DECISIONS FOR <owner>:`, `REDS:`, `RESIDUE:`. Read those eight lines first; open the rest on a red or a doubt. `OWNER=<name>` in the config names the person in the DECISIONS line. `REPORT_HEADER=off` turns the header off.
- **Role line.** Tells the builder it is the headless builder and that the tree lock is its own dispatcher's, so a builder never reads the lock file and stands down.
- **Authentication.** With the default `BUILDER_AUTH=login`, an `ANTHROPIC_API_KEY` or `ANTHROPIC_AUTH_TOKEN` in your shell is **not** passed to the builder, and the dispatcher prints an `auth:` line saying so. The builder uses this machine's Claude Code login. If a key is how you authenticate, set `BUILDER_AUTH=api-key` in the config. (A headless run uses a key from the environment without asking; the pilot paid API rates for an hour of opus that way.)
- **Cost.** `cost_usd` is the total for the builder's session. On a `--resume` run it includes every earlier run of that session, so the dispatcher also prints `this_run_usd`, the cost of this dispatch alone.
- **Tree guards (optional).** `REQUIRE_DIR=1` refuses a dispatch that does not name its tree with `--dir`. `NEVER_BUILD_IN=/abs/tree:/abs/other` lists trees no builder may work in (for example the tree a running dev server serves).
- **Missing tools.** If `flock`, `claude` or `python3` is not on PATH, the dispatcher stops with exit 2 and says what to install, before it writes anything. Stock macOS has no `flock`: `brew install flock`.

Exit 2 = usage, config, or a missing tool (read the message; nothing was started).

**The loop around the builder (v7.21.0).** In the pilot, a rule kept in the dispatcher held and a rule kept in prose faded: the report header held in 205 of 210 runs, while "have a fresh reader check the builder's work" was followed zero times in two months. So these moved into the dispatcher too. If the helper (`lib/conduct/loop.py`) is missing or fails, the run still finishes and the report is extracted as in v7.19.4; the launch output then says that there are no facts and no review.

- **The DISPATCHER block.** `result.md` now opens with a block the builder did not write (`▼▼▼DISPATCHER … ▲▲▲END DISPATCHER`): `RUN` (exit, turns, time, this run's cost, the context the session now carries), `REVIEW`, `FACTS` and `DECISIONS`. The builder's report follows it unchanged. An empty report still leaves `result.md` empty, so the watchdog's empty-result alarm works as before; the block is then in `dispatcher-block.md`.
- **REVIEW.** After every builder that commits, a fresh reviewer with read-only tools (Read, Grep, Glob; no shell) reads the run's diff against your brief and the builder's report, and answers `pass`, `concerns` or `fail` with findings by file and line. Its full text is `review.md` in the run folder. `did-not-run` means nothing was checked for you. **A `pass` adds to your own verification in §3; it does not replace it.** The reviewer cannot re-run a gate. `REVIEW=off` in the config or `--no-review` for one run turns it off; `REVIEW_MODEL` (default `sonnet`), `REVIEW_TIMEOUT` and `REVIEW_MAX_USD` tune it.
- **FACTS.** Measured from git after the run, whatever the report says: the tip and its branch, the run's own commits and diff size, pushed or not, tree clean or not, whether the main branch moved. Lines that start with `!` need your eyes: a TIP that does not exist, test files deleted, tests skipped or focused, an env file changed, uncommitted files left behind, commits that reached the main branch, a stack-law ledger that rose, work that is on no branch any more. Lines that start with `·` are notes (new dependencies, CI or lint settings changed, a migration added). Trust these over the report.
- **DECISIONS.** Every `DECISIONS FOR <owner>:` line in a report is filed in `process/DECISIONS.md` with an id (`D-1`, `D-2`, …). The same question raised again is counted, not filed twice. A question whose slice reaches the main branch unanswered is marked "already on main" and KEEPS counting as waiting until a person closes it. Answer or drop with the command in §6.
- **STATUS.md** in the mentor directory, rewritten at the start and end of every run: whether it is safe to shut the machine down, each tree's branch, the last runs, what waits on the owner. A file of that name that the dispatcher did not write is left alone (for `DECISIONS.md` the list then lives at `.specswarm/conduct/DECISIONS.md`, and the block names that path).
- **Resume guard.** A `--resume` is refused (exit 4, nothing started, no run folder) when that session carries more than `RESUME_MAX_CONTEXT` tokens (default 400000). Dispatch fresh and put the state in the brief. `--resume-anyway` overrides and is logged. This applies to the resume recipes in §4 too.
- **Lean builders.** With `LEAN=on` the builder starts without your plugins and MCP servers and without the mentor directory's own `CLAUDE.md`. New mentor directories get `LEAN=on`. A config written before v7.21.0 has no `LEAN` line and keeps its builders as they were; the dispatcher then says so on every run, in one note, until you choose.
- **The tree's stack laws (v7.22.0).** Before every builder the dispatcher asks whether the tree's stack-law setup is still current (`lib/laws/setup.sh check`). When it is not, the launch output has a `laws:` line and FACTS carries a note. It never blocks a dispatch. The remedy is a builder with the refresh brief: `/ss:mentor-init` step 4.
- **The owner's words stay with the mentor (v7.22.0).** A mentor directory's `CLAUDE.md` that loads the owner's words file is kept out of every builder and reviewer, lean or not, `--full-profile` or not.
- **Standing rules.** A short block rides on every brief: work only in your own tree, never push the main branch unless the brief orders it, what belongs under DECISIONS, leave what is not yours alone. `STANDING_RULES=off` turns it off; a `standing-rules.md` beside the config replaces the text.
- **The time limit can stand still (off by default).** Where your briefs tell builders to take turns testing (one shared test database), set `TEST_WAIT_MAX` to the most seconds a run's limit may be held while another tree's tests run.

Exit 4 = the resume was refused because the session is too large (nothing was started).

## 3. Independent verification (NON-NEGOTIABLE)

The builder's `result.md` is a *claim*, not a fact. The pilot caught a builder that finished all work, reported "everything green," and exited with the **entire diff uncommitted** — the tell was a report listing files but no commit hashes. Verify yourself, in this order:

```bash
set -o pipefail   # FIRST. A gate piped through tail/grep without pipefail
                  # SWALLOWS its exit code — the pilot once dispatched the next
                  # slice over a RED suite because `… | tail -1` exited 0.

RUN=.specswarm/conduct/runs/<ts>-<name>
cat "$RUN/dispatcher-block.md"            # what the dispatcher measured, and the reviewer's verdict (v7.21.0)
sed -n '/^▲▲▲END DISPATCHER/,$p' "$RUN/result.md" | sed -n '2,9p'   # then the builder's eight-line header (v7.19.4)
cat "$RUN/result.md"                      # then the full claim
git -C "$BUILDER_DIR" symbolic-ref -q HEAD    # detached HEAD = restore branch FIRST
git -C "$BUILDER_DIR" log --oneline <base>..HEAD   # commits ACTUALLY landed?
git -C "$BUILDER_DIR" status --short          # uncommitted leftovers?
git -C "$BUILDER_DIR" diff --stat <base>..HEAD    # read the REAL diff, then git show the load-bearing hunks
# …then re-run the targeted gates YOURSELF in the builder tree.
```

A run is **VERIFIED** only when: commits match the report's hashes · the diff does what the report claims · your own gate run is green. Then (if the project uses the verify queue) dispatch the `ss:spec-mentor` adversarial pass on the diff — an external fresh-context read; builder self-audit PASS is structurally worthless (same brain that wrote the code).

Since v7.21.0 a reviewer has already read the diff when you start (the REVIEW line of the block). Settle every `concerns` or `fail` finding before anything merges: fix it with a follow-up dispatch, or decide it is not a defect and say why. A `!` line under FACTS is a measured fact, not an opinion: treat it the same way.

## 4. Failure modes + resume protocol (all incident-tested, all recoverable)

**Recoveries are cheap because git is the durable record** — every observed death left committed work intact in the tree.

| # | Mode | Tell | Recovery |
|---|---|---|---|
| 1 | Timeout mid-slice | exit 124, uncommitted lines, no report | Resume-dispatch (below) |
| 2 | API death mid-response | truncated result.md containing the API error text | Resume-dispatch |
| 3 | **Yield-await** | result.md is one orphan sentence "awaiting the completion notification" | Resume-dispatch; the prompt's sync clause pre-empts this |
| 4 | Zombie survives timeout | survivor-sweep WARNING in stderr.log; tree mutates after exit | Group-kill already closed the main hole; never dispatch until survivors are gone |
| 5 | **Verified-but-uncommitted clean exit** | report lists FILES but no commit hashes; `git log <base>..HEAD` empty while gates pass | Tiny commit-first dispatch (the mentor never commits the builder repo) |
| 6 | Killed mid-checkout → detached HEAD | `git symbolic-ref -q HEAD` empty; tree serves stale code, gates test the wrong tree | `git checkout <branch>` BEFORE any gate run |

**After ANY builder death, run the checklist:** `git symbolic-ref -q HEAD` (detached?) → `git status` + `git log` (uncommitted/unreported work in the tree?) → orphan-listener check on WATCH_PORTS → only then decide fresh vs resume.

**Resume prompt shape (proven repeatedly):** state the failure mode verbatim → point at the in-tree work → order a critical self-review of the half-done diff against the appended original spec → complete + commit. Include: *"commit rescued work IMMEDIATELY to put it beyond stash/reset reach"* and the budget clause. Dispatch with `--resume <session_id>` when the session is resumable, fresh otherwise.

## 5. Budget calibration

- Default 3600s fits implement-and-unit-test slices.
- **e2e-heavy slices: ≥75-minute budgets OR a targeted gate set** — the pilot had 3 consecutive timeout-deaths, all with complete implementations, all dying in the gate phase.
- Never bundle heavy gate phases with anything else (ship prep, doc sweeps) — overrun risk.
- Probe/battery scripts in prompts must require explicit `process.exit(0)` / pool `.end()` — a held DB pool keeps node alive forever and reads as a silent hang.

## 6. Status / runs

```bash
ls -t "$PWD"/.specswarm/conduct/runs/ | head -10
for r in "$PWD"/.specswarm/conduct/runs/*/; do
  [ -f "$r/exit-code" ] || { echo "RUNNING: $(basename "$r")"; continue; }
done
```

**Status surface (v7.19.0): the `ss-status` statusline plugin** — install it once (`/ss-status:install`) and the statusline itself answers "is anything running / safe to close?" in real time: `🔨 building: <name> <elapsed>` while a dispatch runs, `💀 last build DIED` on a failed run, `✓ builders idle — safe to close` otherwise. No daemon, nothing to restart after reboots. (The `/ss:watchdog` daemon can also monitor this runs directory, but that's only worth it for out-of-session scenarios; for a live mentor session the statusline is the right surface.)

**Status and decisions (v7.21.0).** Run these from the mentor directory:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/status.sh"          # rewrite STATUS.md, print the one-line answer
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/status.sh" --line   # the one line only; writes nothing
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/decide.sh" list
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/decide.sh" close <id> "<the answer, in the owner's own words where they gave them>"
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/decide.sh" drop  <id> "<why it is not a real question>"
bash "${CLAUDE_PLUGIN_ROOT}/lib/conduct/decide.sh" add   "<a question of your own for the owner>"
```

`STATUS.md` is only as fresh as the last dispatch. Run `status.sh` before you tell anyone it is safe to shut the machine down: your own gate runs start between dispatches. In a mentor directory, a session also opens with one line that begins `Conduct:` (what is running, how many decisions wait).
