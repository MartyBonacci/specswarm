# {{SLICE}}: {{TITLE}}

- Tree: `{{BUILDER_DIR}}`
- Branch: create `{{BRANCH}}` from the main branch as it is now, and do all your work on it. {{PUSH_LINE}}

Single-turn run — run every command SYNCHRONOUSLY in your turn; NEVER background a command and await its notification (headless runs get no later turns).

## Why this job exists

The owner of this codebase has rules for how it is written. Rules kept only in prose are not read at the moment a mistake is made, so each rule becomes a **stack law**: the owner's words, plus a check in the repo that fails when the rule is broken. The mentor recorded the owner's words. You write and prove the checks. You are a headless builder: there is nobody to ask.

## §0 PRECONDITIONS — verify, don't trust this brief

If one fails, STOP and report the mismatch.

1. `git status --short` shows no change to a tracked file. Untracked files that are already there are not yours: leave them alone.
2. {{PRECONDITION}}
3. `{{PLUGIN_DIR}}/lib/laws/setup.sh` and `{{PLUGIN_DIR}}/commands/init.md` exist and you can read them.

## THE SLICE

{{SLICE_TEXT}}

**How.** The procedure is written down once, in the plugin, and you follow it from there:

- Read `{{PLUGIN_DIR}}/commands/init.md` from the line `<!-- ========== STACK LAWS` to the line `<!-- ========== END STACK LAWS ========== -->`. That is Step 6.9.
- You do not have the plugin loaded, so wherever that text says `${CLAUDE_PLUGIN_ROOT}`, use `{{PLUGIN_DIR}}`, and where it says to run `/ss:init --laws`, do the steps yourself.
- Follow its paragraph **"If you are a headless builder"**: L1, then L3 to L6, then L9, unless THE SLICE above gives another order. Go through the two scripts it names. Do not hand-write a ledger or a stamp.
- Where a law's section wants who said it and when: the owner is {{OWNER}}, and the words were recorded on {{TODAY}}.

## RULINGS

- **The owner's words are not yours to change.** Copy each law's words exactly as they stand in the file named above. Do not invent a law, reword one, merge two, or drop one. If a law cannot be checked by a pattern or a command, state it without a check, as Step 6.9 describes, and say so in your report.
- **Never take a law from the code.** The code holds both the pattern the owner wants and the one they are leaving.
- **A ledger may only shrink.** Freeze the old sites the procedure finds. Do not fix them in this run, and never raise a count.
- **Where you may write.** Inside `.specswarm/`, and in the one place that makes the project run the check (L6): this brief tells you to make that one edit to the project's lint, test or CI step, and no other edit to a gate. A law that needs a command (`check: command`) keeps its script under `.specswarm/laws/` too. Do not edit `CLAUDE.md` or application code.
- **Questions.** Do not guess. Put the most important ones (three at most) under the decisions line of your report, each with your recommendation, and list any others in the body of the report under "More questions".

Decided for this slice; flag disagreements, don't silently deviate.

## GATES — run each yourself, synchronously, and paste its last lines

1. `bash .specswarm/laws/run.sh prove` exits 0: every law's check is flagged by its planted mistake and passes its good example.
2. `bash .specswarm/laws/run.sh` exits 0 on the tree as you leave it.
3. `bash {{PLUGIN_DIR}}/lib/laws/setup.sh check --root .` prints nothing, or only what you list in your report as left for the owner.
4. The project's own lint and test commands, if it has them, still pass.

## BUDGET + COMMIT

{{BUDGET_MINUTES}} minutes. Commit `.specswarm/laws.md` and `.specswarm/laws/` together, with what wires the check in. If you near the budget: commit everything verified, write an honest partial report naming exactly what is not done, and end.

## REPORT

After the fixed header, in this order: each law by its name, whether it has a check, and its count of old sites; anything `setup.sh check` still prints; what runs the check (lint, test, CI), or that nothing does; the commit hashes.
