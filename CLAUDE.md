# CLAUDE.md — SpecSwarm

## Overview

SpecSwarm is a Claude Code plugin providing spec-driven development workflows: Build, Modify, Fix, Ship. As of v6.0.0, all functionality lives in the `ss` plugin and is invoked via `/ss:*` commands (23 visible + 11 internal/hidden = 34 total — v7.1.0 `/ss:preflight`, v7.2.0 `/ss:notify`, v7.3.0 `/ss:intervention`, v7.4.0 `/ss:verify`, v7.5.0 `/ss:retrospective`, v7.6.0 `/ss:decisions`, v7.8.0 `/ss:dry-run`, v7.9.0 `/ss:watchdog`, v7.10.0 `/ss:overnight`, v7.18.0 `/ss:conduct` + `/ss:mentor-init`). v7.11.0 hardens the verification loop (WARN-on-zero preflight gates, canonical-checkbox `/ss:tasks`, verify-queue drain in `/ss:implement`, ship verify-queue precondition, decision-miner prior-commitments input). v7.12.0 collapses the verify-queue Stop hook into a per-feature summary when pending > `SPECSWARM_VERIFY_QUEUE_LIST_MAX` (default 8), so large queues stop flooding the conversation. v7.13.0 (AUTO-MAGIC epic Phase 2 — see `docs/designs/automagic-epic-plan.md`) adds the taste model (`lib/taste.sh`, memory corpus as distilled-rulings store with `check-type:` frontmatter, accreting from decisions/clarify/verify answers) and assume-first clarify (three-way gap ladder, structured provenance-cited `## Assumptions` ledger, batched fork questions, `assumptions-provenance` preflight check). v7.14.0 adds blocking per-slice build+lint gates (`SPECSWARM_SLICE_GATES`, real `test-framework-detector.sh`/`quality-gates.sh`), verify-time diff screeners (geometry/roundtrip/fixture-shape/test-globs → spec-mentor clauses), and the NEEDS-SIGHTED queue state that blocks `/ss:ship` until human sighted sign-off (`/ss:verify --sighted` or ship-time batch). v7.15.0 closes the distiller loop (deterministic rulings auto-generate edit-time hooks via embedded `specswarm-rule` blocks; spec-mentor receives judgment taste rules in its bundle) and hardens headless runs (sync/budget clauses in every dispatch, work-tree-aware failure classification, one-shot auto-resume — `lib/overnight/resilience.sh`). v7.16.0 adds `/ss:bakeoff` (calibration loop: N candidates → contact sheet → verdict → pinned winner + distilled ruling), `[DECIDED-BY-DATA: metric, review-when]` fork-deferral markers (tracked by metrics + watchdog), and the `ground-truth-bias` preflight check (7th). v7.17.0 caps the epic with `/ss:go` — one command walking the full ladder via `hooks/go-loop-hook.sh` + `.specswarm/go-loop.state`, pausing only at 4 human touchpoints (assumptions review, decision sheet, sighted gates, ship blessing); `/ss:build` untouched. v7.18.0 extracts the proven mentor→builder loop (four-minds pilot: ~500 audited dispatches) into `/ss:conduct` (hardened headless dispatch via `lib/conduct/dispatch.sh` — per-tree flock, process-group timeout kill, survivor + orphan-listener sweeps, opus-pinned, audited runs at `.specswarm/conduct/runs/` — plus the independent-verification protocol and six failure-mode resume recipes), `/ss:mentor-init` (mentor-directory scaffold from `templates/mentor/` with a SessionStart role hook), and watchdog conduct-run monitoring (auto-enabled when `.specswarm/conduct/` exists). v7.19.4 is a repair release: the nine leftover "[migrating to" descriptions, the front door stated as `/ss:init` then build/fix/modify/ship with `/ss:go` as the automatic option, no audit write at session start, the pilot's later conduct fixes (`BUILDER_AUTH`, report header, role line, per-run cost, `REQUIRE_DIR`/`NEVER_BUILD_IN`, missing-tool stop), `lib/portable.sh` for machines without GNU `timeout`, and CI that runs `plugins/ss/test-fixtures/run-all.sh`. v7.20.0 makes stack laws the centre of `/ss:init` (Step 6.9, `/ss:init --laws`): the owner's rules in their own words in `.specswarm/laws.md`, each with a check run by a vendored, plugin-free runner (`lib/laws/run.sh` copied to `.specswarm/laws/run.sh`), a ledger of old sites that may only shrink, a planted-mistake proof that runs before every check, and `lib/laws/setup.sh check`, which the SessionStart orientation hook runs to say in one line when the setup needs a look. v7.21.0 moves the checking into the conduct dispatcher (`lib/conduct/loop.py`: FACTS measured from git, a fresh read-only reviewer, the decision queue, `STATUS.md`, the resume guard, lean builders). v7.22.0 finishes mentor setup: the owner's words file (`lib/mentor/words.py`, kept current by `hooks/mentor-words-hook.sh` on Stop and PreCompact, loaded through the mentor directory's `CLAUDE.md`, never given to a builder), stack laws through a builder (`lib/conduct/laws-brief.sh`, and a "needs a look" line from the dispatcher and the session start), and a `/ss:mentor-init` that can be run again without replacing anything. Includes 10 natural-language skills, 6 multi-agent orchestration agents with v7.7.0 explicit model assignments (5 on opus, 1 on haiku), and the `.specswarm/` per-project state directory (directory name preserves the SpecSwarm brand).

The legacy `specswarm` plugin remains as a deprecation stub (no commands/skills/hooks) so users who installed it see a clear migration message. Slated for full removal in v7.0.0.

## Subagent Model Specialization (v7.7.0)

Each subagent's `model:` frontmatter is set explicitly based on the cognitive workload of its job. This overrides Claude Code's default of inheriting the parent session's model — because an agent's model affinity is a *design property*, not a user preference.

| Agent | Model | Why |
|---|---|---|
| `orchestrator` | `opus` | Multi-task dependency analysis with `maxTurns: 50`; reasoning depth matters |
| `spec-mentor` | `opus` | Adversarial verification — false PASS on real DRIFT is the bug class to prevent |
| `chunk-retrospective` | `opus` | Synthesis + classification + concise writing of memory entries that compound |
| `decision-miner` | `opus` | Triage scanner candidates (high recall, low precision); rejection requires judgment |
| `task-router` | `haiku` | Pure keyword pattern-match against a fixed rule table; speed/cost dominates |

**Cost implications by parent-session model:**
- Parent on opus → marginal decrease (task-router cheaper, judgment agents same)
- Parent on sonnet → judgment agents go up, task-router down — net depends on which agents fire most often during your chunks
- Parent on haiku → judgment agents go up substantially; this is the scenario where v7.7.0 spends real money to recover quality

**To override** for cost-control or experimentation, edit the `model:` line in any `plugins/ss/agents/*.md` file. Use shorthand (`opus`/`sonnet`/`haiku`) for forward-compatibility with future Claude model releases.

## Development

### Plugin Validation (required before commits)

```bash
claude plugin validate plugins/ss/
claude plugin validate plugins/specswarm/   # deprecation stub
```

Run this after any change to command/skill/agent frontmatter or plugin.json. It catches YAML typos that would silently fail at runtime.

### Version Bumping

Four files must be bumped in sync (lockstep across all marketplace plugins):
1. `plugins/ss/.claude-plugin/plugin.json` — `version`
2. `plugins/ss-status/.claude-plugin/plugin.json` — `version` (v7.19.0+)
3. `plugins/specswarm/.claude-plugin/plugin.json` — `version` (kept in sync even though it's a stub)
4. `.claude-plugin/marketplace.json` — all three `plugins[].version` entries

### Testing After Changes

0. Run the fixture suites: `bash plugins/ss/test-fixtures/run-all.sh` (hermetic, no model calls; CI runs the same script on every push, on Linux and on macOS, and both must pass)

**Scripts must run on a stock Mac: bash 3.2 and BSD tools.** The scripts start with `#!/bin/bash`, and on macOS that is bash 3.2 from 2007. So: no associative arrays (`declare -A`), no `${var^^}` / `${var,,}`, no `mapfile`; strip every count from `wc` with `| tr -d ' '` (BSD pads it); write `sed -i.bak` (suffix attached), never a bare `sed -i`; no `grep -P`; no bare `timeout` (use `ss_run_capped` from `lib/portable.sh`). Section [I] of `test-fixtures/v7.19.4-repairs.sh` fails on any machine when one of these comes back, and the macOS CI job runs everything under the real thing.

1. Restart Claude Code (skill prompts are cached per session)
2. Run `/skills` to verify all 10 `ss-*` skills appear
3. Test a low-effort command (`/ss:status`) vs high-effort (`/ss:build`)

## Project Structure

```
plugins/ss/
├── commands/        # 34 slash commands (23 visible + 11 internal/hidden)
│                    # v7.1.0: /ss:preflight     v7.2.0: /ss:notify
│                    # v7.3.0: /ss:intervention  v7.4.0: /ss:verify
│                    # v7.5.0: /ss:retrospective v7.6.0: /ss:decisions
│                    # v7.8.0: /ss:dry-run       v7.9.0: /ss:watchdog
│                    # v7.10.0: /ss:overnight    v7.16.0: /ss:bakeoff
│                    # v7.17.0: /ss:go (the automatic option)
│                    # v7.18.0: /ss:conduct + /ss:mentor-init (four-minds extraction)
├── skills/          # 10 ss-* skills (ss-build, ss-fix, ss-init, ss-metrics, ss-modify, ss-release, ss-rollback, ss-ship, ss-status, ss-upgrade)
├── agents/          # 6 agents (v7.7.0: explicit model assignments)
│                    # — orchestrator         [opus]   multi-task dependency analysis
│                    # — task-router          [haiku]  keyword routing (mechanical)
│                    # — spec-mentor          [opus]   adversarial verification (v7.4.0)
│                    # — chunk-retrospective  [opus]   memory synthesis (v7.5.0)
│                    # — decision-miner       [opus]   decision polishing (v7.6.0)
│                    # — dry-run-simulator    [opus]   pre-commit prediction (v7.8.0)
├── hooks/           # SessionStart orientation, Setup auto-init,
│                    # PostToolUse (quality + constitution dispatcher + tasks-completion-detector [v7.4.0]),
│                    # Stop (loop control + verify-queue-prompt [v7.4.0] + mentor-words-hook [v7.22.0]),
│                    # PreCompact (mentor-words-hook [v7.22.0]: it must print NOTHING, a PreCompact hook's
│                    # output is taken as instructions for the summary)
├── lib/             # Shared shell helpers (audit-logger, agent-generator, constitution-parser, orchestrator-utils, …)
│   ├── notify.sh        # v7.2.0: ss_notify with notifier-plugin → notify-send → osascript → bell fallbacks
│   ├── intervention.sh  # v7.3.0: ss_intervention_* helpers (reused by v7.5.0 retrospective)
│   ├── preflight/       # v7.1.0: deterministic checks (run.sh + checks/*.sh + package-manager-detector.sh)
│   ├── verify/          # v7.4.0: adversarial verification (queue.sh, task-context.sh, detect-completion.sh)
│   ├── decisions/       # v7.6.0: decision pre-batching scanner (scan-plan.sh)
│   ├── conduct/         # v7.18.0: mentor→builder dispatch (dispatch.sh) + mentor scaffold (scaffold.sh)
│   │                    # v7.21.0: loop.py (facts, reviewer, decision queue, STATUS.md, resume guard, lean settings),
│   │                    #          review-prompt.md, standing-rules.md, decide.sh, status.sh
│   │                    # v7.22.0: laws-brief.sh (the brief that has a builder write the stack-law checks);
│   │                    #          scaffold.sh takes --owner/--words/--lean and can be run again
│   ├── mentor/          # v7.22.0: words.py — the owner's words file of a mentor directory (build, link, unlink, health).
│   │                    #          No model call. Must run on Python 3.9 (what a stock Mac ships).
│   ├── laws/            # v7.20.0: stack laws — run.sh (vendored into user repos; must stay plugin-free) + setup.sh (install/stamp/check)
│   └── portable.sh      # v7.19.4: ss_run_capped (a time cap that works without GNU timeout)
├── rules/           # Project-level rule references (specswarm-active-build, specswarm-feature-branch)
├── templates/       # Spec/plan/task templates, agent template, constitutional-hook templates
│                    # v7.3.0 adds intervention.template.md
│                    # v7.18.0 adds mentor/ (kickoff, escalation-boundary, parking-lot, conduct-config, role hook)
└── .claude-plugin/  # plugin.json (name: "ss", version: matches marketplace.json)

plugins/ss-status/   # v7.19.0: separate statusline plugin (install independently)
├── commands/        # /ss-status:install (one-time, wraps existing statusline), /ss-status:uninstall
├── statusline/      # base-statusline.sh (rich default), segment.sh (builder status), wrapper.sh (compose + cache)
├── lib/install.sh   # deterministic installer/uninstaller (~/.claude/ss-status/, settings.json statusLine + refreshInterval)
└── .claude-plugin/  # plugin.json (version in lockstep)

plugins/specswarm/
└── .claude-plugin/
    └── plugin.json  # DEPRECATION STUB — points users to ss@specswarm-marketplace
```

## Recommended Project-Level Rules

When using SpecSwarm in a project, consider adding these rules to `.claude/rules/`:

**`.claude/rules/specswarm-active-build.md`** (glob: `.specswarm/build-loop.state`):
- Check build state before starting new builds
- Don't create new feature branches during active builds

**`.claude/rules/specswarm-feature-branch.md`** (glob: `.specswarm/features/**`):
- Reference spec.md and plan.md when editing feature files
- Follow tasks.md task breakdown, mark tasks complete when done

(The rule template files now live in `plugins/ss/rules/` and can be copied into a user repo's `.claude/rules/` to enable.)
