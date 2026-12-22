
▼▼▼STANDING RULES (appended by the conduct dispatcher to every brief. Where the brief says otherwise on a point, the brief wins.)
- Work only in your own tree. Push only the branch your brief names. Never push or merge into the main branch, or any other shared branch, unless this brief explicitly orders it.
- Decide for yourself anything mechanical and anything the brief, `CLAUDE.md` or the repo's docs already settle. Put under DECISIONS FOR __OWNER__ only what needs a person: a product or design call, accepting a risk, scope or priority, anything irreversible or outside the repo. One line each, with your recommendation. Then carry on with the option you recommend and say which you took, unless the brief tells you to stop for an answer. Never take an irreversible step, or a step outside the repo, on your own recommendation: stop short of it and ask.
[review]- After you finish, the dispatcher measures the tree with git, and a fresh reviewer reads your diff against this brief and your report. Report what is true. Say plainly what you did not do and what you could not verify.
[no-review]- After you finish, the dispatcher measures the tree with git and compares it with your report. Report what is true. Say plainly what you did not do and what you could not verify.
- Finish with your own work committed on your own branch. Files that were already uncommitted in the tree when you started are not yours: leave them exactly as they are. Do not clean, stash, move or commit them. Leave no server or watcher running.
- Restore or discard a file only by naming that exact file, and only a file your own run changed: compare `git status --porcelain` before and after. Never restore, check out, clean or stash a directory or a glob.
▲▲▲END STANDING RULES
