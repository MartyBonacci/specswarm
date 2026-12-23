#!/usr/bin/env python3
"""loop.py: helper for the conduct dispatcher (lib/conduct/dispatch.sh). Added in v7.21.0.

It grew in the pilot the dispatcher itself came from, where rules kept in the script held and rules
kept in prose faded. Everything here is additive and safe to fail: if any part breaks, dispatch.sh
falls back to what it did before and the builder's result is untouched. Nothing here writes into a
builder tree.

Subcommands
  prerun         record the tree's state just before the builder starts
  lean-settings  write the settings layer that keeps builders and reviewers lean
  resume-check   refuse to resume a builder whose context is over the limit (exit 4)
  postrun        measured facts, fresh-context review, decision queue, DISPATCHER block
  status         what is running, the last runs, what waits on the owner (writes STATUS.md)
  decisions      list / add / close / drop entries in the decision queue
"""
import argparse
import datetime
import fcntl
import glob
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import time

NOISE_PATHS = (".specswarm/audit.jsonl",)
LOCKFILE_NAMES = ("pnpm-lock.yaml", "package-lock.json", "yarn.lock", "bun.lock", "Cargo.lock", "poetry.lock", "uv.lock",
                  "Pipfile.lock", "Gemfile.lock", "composer.lock", "go.sum")
LOCKFILE_EXCLUDES = [":(exclude,glob)**/" + n for n in LOCKFILE_NAMES] + [":(exclude,glob)**/*.snap"]
# Per-language markers for the scan of ADDED lines: (extensions, a skipped or focused test, a lint or type
# check switched off). They produce notes and flags for a person to look at. They judge nothing.
LANG_MARKERS = (
    ((".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".mts", ".cts", ".vue", ".svelte"),
     r"\b(?:describe|it|test)(?:\.describe)?\.(?:skip|only|fixme)\b|\bx(?:it|describe|test)\s*\(",
     r"eslint-disable|@ts-ignore|@ts-nocheck|@ts-expect-error|biome-ignore"),
    ((".py",),
     r"@pytest\.mark\.(?:skip|skipif|xfail)\b|@(?:unittest\.)?skip(?:If|Unless)?\b|\bpytest\.skip\(",
     r"#\s*noqa\b|#\s*type:\s*ignore|#\s*pylint:\s*disable"),
    ((".go",), r"\bt\.Skip(?:f|Now)?\(", r"//\s*nolint"),
    ((".rs",), r"#\[ignore", r"#!?\[allow\("),
    ((".rb",), r"\bx(?:it|describe|context|specify)\b|^\+\s*(?:skip|pending)\b", r"rubocop:disable"),
    ((".java", ".kt", ".kts"), r"@(?:Disabled|Ignore)\b", r"@Suppress(?:Warnings)?\b"),
    ((".cs",), r"\[(?:Ignore|Fact\(Skip|Theory\(Skip)", r"#pragma warning disable"),
    ((".php",), r"markTestSkipped|markTestIncomplete", r"phpcs:ignore|@phpstan-ignore"),
)
LANG_BY_EXT = {}
for _exts, _skip, _escape in LANG_MARKERS:
    for _e in _exts:
        LANG_BY_EXT[_e] = (re.compile(_skip), re.compile(_escape))
TEST_FILE_RE = re.compile(
    r"(?:^|/)(?:[^/]+\.(?:test|spec)\.[cm]?[jt]sx?|test_[^/]+\.py|[^/]+_test\.(?:py|go|rb|exs?)|[^/]+_spec\.rb"
    r"|[^/]+Tests?\.(?:java|kt|cs|php|swift))$|(?:^|/)tests/[^/]+\.rs$")
LINT_CONFIG_RE = re.compile(
    r"(?:^|/)(?:eslint\.config\.[cm]?[jt]s|\.eslintrc(?:\.[a-z]+)?|\.eslintignore|biome\.jsonc?|tsconfig(?:\.[^/]+)?\.json"
    r"|ruff\.toml|\.ruff\.toml|\.flake8|mypy\.ini|\.pylintrc|\.rubocop\.yml|\.golangci\.ya?ml|clippy\.toml|phpstan\.neon(?:\.dist)?)$")
MIGRATION_RE = re.compile(r"(?:^|/)(?:migrations?|migrate|drizzle|alembic/versions|db/migrate)/[^/]+$")
CI_RE = re.compile(r"^(?:\.github/workflows/|\.circleci/|\.gitlab-ci\.yml$|azure-pipelines\.yml$|bitbucket-pipelines\.yml$|Jenkinsfile$)")
DEP_FILE_RE = re.compile(
    r"(?:^|/)(?:requirements[^/]*\.txt|pyproject\.toml|Pipfile|go\.mod|Cargo\.toml|Gemfile|composer\.json|pom\.xml"
    r"|build\.gradle(?:\.kts)?|[^/]+\.csproj)$")
ENV_FILE_RE = re.compile(r"(^|/)\.env(\.[^/]*)?$")
ENV_FILE_OK_RE = re.compile(r"\.(example|sample|template|dist)$")
SHA_RE = re.compile(r"\b[0-9a-f]{7,40}\b")
HEADER_KEYS_RE = re.compile(r"[`*]*(REDS|RESIDUE|VERDICT|TIP|BASE|GATES|FILES|DEVIATIONS|DISPATCH_RESULT)\b")
# A test run that is alive on this machine: the word must be a command or one of its arguments, never part
# of a longer name or path (so "vscode-jest" and "pytest-language-server" do not count).
BUSY_DEFAULT = (r"(?:^|[\s/])(?:playwright test|@playwright/test/cli\.js test|vitest run|vitest\.mjs run|jest|pytest|cypress run"
                r"|go test|cargo test|rspec|phpunit)(?:\s|$)")
BLOCK_OPEN = "▼▼▼DISPATCHER (measured by the conduct dispatcher after the builder finished; the builder did not write this block)"
BLOCK_CLOSE = "▲▲▲END DISPATCHER"
GIT_ENV = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0")
OPT = {"owner": "", "main": "", "decide_cmd": ""}   # set once from the command line in main()


def owner():
    """The person who answers the builder's questions, as the config names them."""
    return OPT["owner"].strip() or "the owner"


# ───────────────────────────── small helpers ─────────────────────────────

def now_iso():
    return datetime.datetime.now().astimezone().isoformat(timespec="seconds")


def run(cmd, cwd=None, timeout=20, env=None):
    """Run a command; never raises. Returns (rc, stdout, stderr)."""
    try:
        p = subprocess.run(cmd, cwd=cwd, timeout=timeout, capture_output=True, text=True, errors="replace", env=env)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except (OSError, ValueError) as e:
        return 127, "", str(e)


def git(tree, *args, timeout=20):
    rc, out, _ = run(["git", "-C", tree, *args], timeout=timeout, env=GIT_ENV)
    return rc, out.rstrip()   # right side only: `git status --porcelain` lines can begin with a space


def read_text(path, default=""):
    try:
        with open(path, "r", errors="replace") as f:
            return f.read()
    except OSError:
        return default


def read_json(path, default=None):
    try:
        with open(path, "r", errors="replace") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_atomic(path, text):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w") as f:
        f.write(text)
    os.replace(tmp, path)


OURS_MARK = "Written by the SpecSwarm conduct dispatcher"


def write_ours(path, text):
    """Write a file this tool owns. A file already there that this tool did not write is left alone."""
    if os.path.exists(path) and OURS_MARK not in read_text(path)[:600]:
        sys.stderr.write("not overwriting %s: it exists and was not written by the conduct dispatcher\n" % path)
        return False
    write_atomic(path, text)
    return True


def claude_home():
    return os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.path.expanduser("~"), ".claude")


def default_root():
    return os.environ.get("SS_CONDUCT_ROOT") or os.path.join(os.getcwd(), ".specswarm", "conduct")


def workspace_of(root):
    """The mentor directory: the folder that holds .specswarm/conduct."""
    parent = os.path.dirname(os.path.abspath(root))
    return os.path.dirname(parent) if os.path.basename(parent) == ".specswarm" else parent


_MAIN_CACHE = {}


def main_ref(tree):
    """The branch finished work is merged into, as (ref name, sha): the config's MAIN_BRANCH if it names a
    real ref, else what origin calls its default branch, else origin/main, origin/master, main, master.
    (None, None) when the tree has none of them."""
    if tree in _MAIN_CACHE:
        return _MAIN_CACHE[tree]
    cands = []
    hint = OPT["main"].strip()
    if hint:
        cands += [hint] if hint.startswith("origin/") else ["origin/" + hint, hint]
    rc, out = git(tree, "symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD")
    if rc == 0 and out:
        cands.append(out)
    cands += ["origin/main", "origin/master", "main", "master"]
    found = (None, None)
    for c in cands:
        rc, sha = git(tree, "rev-parse", "-q", "--verify", c + "^{commit}")
        if rc == 0 and sha:
            found = (c, sha)
            break
    _MAIN_CACHE[tree] = found
    return found


def main_sha(tree):
    """The main branch's commit right now (never from the cache: a run can move it)."""
    name = main_ref(tree)[0]
    if not name:
        return None
    rc, sha = git(tree, "rev-parse", "-q", "--verify", name + "^{commit}")
    return sha if rc == 0 and sha else None


def main_label(tree):
    """The main branch's plain name: "main" for origin/main."""
    name = main_ref(tree)[0] or "main"
    return name[len("origin/"):] if name.startswith("origin/") else name


def k(n):
    return "%dK" % round(n / 1000.0) if n is not None else "unknown"


def money(x):
    return "$%.2f" % x if x is not None else "$?"


def dur(seconds):
    if seconds is None:
        return "?"
    seconds = int(max(0, seconds))
    return "%dm%02ds" % (seconds // 60, seconds % 60)


def one_line(s, limit=220):
    s = " ".join((s or "").split())
    # the block must never look like the builder's own header to a grep
    s = re.sub(r"(?i)verdict\s*:", "verdict =", s)
    s = re.sub(r"(?i)dispatch_result", "dispatch-result", s)
    return s if len(s) <= limit else s[: limit - 1] + "…"


def parse_kv_file(path):
    out = {}
    for ln in read_text(path).splitlines():
        if "=" in ln:
            key, val = ln.split("=", 1)
            out[key.strip()] = val.strip()
    return out


# ───────────────────────────── session context ─────────────────────────────

def find_transcript(session_id):
    if not session_id or not re.fullmatch(r"[0-9a-fA-F-]{8,64}", session_id):
        return None
    hits = glob.glob(os.path.join(claude_home(), "projects", "*", session_id + ".jsonl"))
    return max(hits, key=os.path.getmtime) if hits else None


def last_context_tokens(path):
    """Size of the conversation the next turn would carry: the last main-chain assistant turn's
    input side (fresh + cached) plus what it wrote. None if it cannot be read."""
    try:
        size = os.path.getsize(path)
    except OSError:
        return None
    for span in (4_000_000, 32_000_000, None):
        try:
            with open(path, "rb") as f:
                if span is not None and size > span:
                    f.seek(size - span)
                    f.readline()
                data = f.read()
        except OSError:
            return None
        for raw in reversed(data.splitlines()):
            if b'"usage"' not in raw or b'"assistant"' not in raw:
                continue
            try:
                o = json.loads(raw)
            except ValueError:
                continue
            if o.get("type") != "assistant" or o.get("isSidechain"):
                continue
            msg = o.get("message") or {}
            if msg.get("model") == "<synthetic>":
                continue
            u = msg.get("usage") or {}
            total = 0
            for key in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"):
                try:
                    total += int(u.get(key) or 0)
                except (TypeError, ValueError):
                    pass
            if total > 0:
                return total
        if span is None or size <= span:
            break
    return None


def session_context(session_id):
    path = find_transcript(session_id)
    return last_context_tokens(path) if path else None


# ───────────────────────────── resume guard ─────────────────────────────

def append_jsonl(path, obj):
    try:
        with open(path, "a") as f:
            f.write(json.dumps(obj, ensure_ascii=False) + "\n")
    except OSError:
        pass


def cmd_resume_check(a):
    root = a.root or default_root()
    ctx = session_context(a.session)
    rec = {"ts": now_iso(), "name": a.name, "session": a.session, "context": ctx, "max": a.max}
    sid = a.session[:8]
    if ctx is None:
        rec["action"] = "unknown"
        append_jsonl(os.path.join(root, "guard.jsonl"), rec)
        print("resume check: no conversation file found for session %s, so its size is unknown. Allowing the resume." % sid)
        return 0
    if ctx <= a.max:
        rec["action"] = "allowed"
        append_jsonl(os.path.join(root, "guard.jsonl"), rec)
        print("resume check: session %s carries %s tokens (limit %s). OK." % (sid, k(ctx), k(a.max)))
        return 0
    if a.override:
        rec["action"] = "override"
        append_jsonl(os.path.join(root, "guard.jsonl"), rec)
        print("RESUME OVERRIDE (logged): session %s carries %s tokens, over the %s limit. Resuming anyway because --resume-anyway was given." % (sid, k(ctx), k(a.max)))
        return 0
    rec["action"] = "refused"
    append_jsonl(os.path.join(root, "guard.jsonl"), rec)
    sys.stderr.write(
        "REFUSED: session %s carries %s tokens of context. The limit for a resume is %s.\n"
        "WHY: in the pilot, a builder turn above 400K cost about twice as much and ran slower.\n"
        "DO THIS: dispatch FRESH (no --resume). Put in the brief what the builder needs to carry on: the branch, the tip sha, what is done, what remains.\n"
        "OVERRIDE: add --resume-anyway if this continuation is worth the cost. It is logged.\n"
        "Nothing was started. No run folder was made.\n" % (sid, k(ctx), k(a.max))
    )
    return 4


# ───────────────────────────── lean settings ─────────────────────────────

def cmd_lean_settings(a):
    layer = {}
    user = read_json(os.path.join(claude_home(), "settings.json"), {}) or {}
    plugins = user.get("enabledPlugins") or {}
    if not a.keep_plugins and isinstance(plugins, dict):
        off = {name: False for name, on in plugins.items() if on}
        if off:
            layer["enabledPlugins"] = off
    excludes = [e for e in (a.exclude or []) if e]
    if excludes:
        layer["claudeMdExcludes"] = excludes
    if a.no_hooks:   # the reviewer's layer: no hooks (so no turn sound), and no reading of secret files
        layer["disableAllHooks"] = True
        layer["permissions"] = {"deny": ["Read(**/.env)", "Read(**/.env.*)"]}
    write_atomic(a.out, json.dumps(layer, indent=2) + "\n")
    if not getattr(a, "quiet", False):
        print("lean profile: %d plugins off, %d instruction files excluded%s" % (len(layer.get("enabledPlugins", {})), len(excludes), ", hooks off" if a.no_hooks else ""))
    return 0


# ───────────────────────────── prerun ─────────────────────────────

def dirty_paths(tree):
    rc, out = git(tree, "status", "--porcelain", "--untracked-files=normal", timeout=60)
    if rc != 0:
        return None
    paths = []
    for ln in out.splitlines():
        if len(ln) < 4:
            continue
        p = ln[3:].strip().strip('"')      # two status columns, one space, then the path
        if " -> " in p:
            p = p.split(" -> ", 1)[1]
        if p and p not in NOISE_PATHS:
            paths.append(p)
    return paths


def path_signature(tree, rel):
    """What an uncommitted path holds right now: a content hash for a file, a word for anything else."""
    full = os.path.join(tree, rel)
    try:
        if os.path.islink(full):
            return "link:" + os.readlink(full)
        if os.path.isdir(full):
            return "dir"
        if not os.path.exists(full):
            return "missing"
        if os.path.getsize(full) > 20_000_000:
            return "size:%d" % os.path.getsize(full)
        h = hashlib.sha1()
        with open(full, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        return h.hexdigest()
    except OSError:
        return "unreadable"


def cmd_prerun(a):
    tree = a.tree
    pre = {"ts": now_iso(), "epoch": int(time.time()), "tree": tree}
    rc, head = git(tree, "rev-parse", "HEAD")
    pre["pre_head"] = head if rc == 0 else None
    rc, br = git(tree, "symbolic-ref", "-q", "--short", "HEAD")
    pre["pre_branch"] = br if rc == 0 and br else "(detached)"
    pre["main_ref"] = main_ref(tree)[0]
    pre["pre_main"] = main_sha(tree)
    pre["pre_dirty"] = dirty_paths(tree)
    pre["pre_dirty_sig"] = {p: path_signature(tree, p) for p in (pre["pre_dirty"] or [])[:400]}
    pre["pre_reflog_top"] = reflog_top(tree)
    write_atomic(os.path.join(a.run_dir, "prerun.json"), json.dumps(pre, indent=2) + "\n")
    return 0


# ───────────────────────────── report parsing ─────────────────────────────

BULLET_RE = re.compile(r"^(?:[-*•·]|\d{1,2}[.)])\s+")
HEADER_LINE_RE = re.compile(r"^[`*#> ]*(REDS|RESIDUE|VERDICT|TIP|BASE|GATES|FILES|DEVIATIONS|DISPATCH_RESULT)\b[`* ]*:")
NONE_RE = re.compile(r"^(none|n/?a|nothing|nil|no decisions?)\b", re.I)


def is_none_text(s):
    """True when a DECISIONS line says there is nothing to decide."""
    t = BULLET_RE.sub("", s.strip().strip("`").strip()).strip("`* ").strip()
    if not re.search(r"\w", t):                              # "—", "-", "…" (a question in any script has letters)
        return True
    if re.fullmatch(r"[\(\[]?\s*(none|n/?a|nothing|nil)\.?\s*[\)\]]?", t, re.I):
        return True
    if not NONE_RE.match(t) or "?" in t or len(t) >= 120:
        return False
    if re.search(r"\b(but|however|except|though|although|unless)\b", t, re.I):
        return False
    # "none. The brief settled everything." is nothing to decide. A longer sentence after the word is
    # something the builder wants read ("N/A for the code; the key rotation needs your sign-off").
    rest = NONE_RE.sub("", t, count=1)
    return len(re.findall(r"\w+", rest)) <= 6


def parse_report(text):
    rep = {"verdict": None, "verdict_line": None, "tip": None, "tip_candidates": [], "branch": None, "base": None, "files": None, "decisions": [], "decisions_cut": 0, "result": None}
    lines = text.splitlines()
    head = lines[:120]
    for ln in head:
        s = ln.strip().lstrip("`*#> ").strip()
        m = re.match(r"VERDICT:\s*`?([A-Za-z]+)", s)
        if m and rep["verdict"] is None:
            rep["verdict"] = m.group(1).lower()
            rep["verdict_line"] = s[:200]
        m = re.match(r"TIP:\s*(.*)", s)
        if m and not rep["tip_candidates"]:
            tip_part = re.split(r"\bBASE:", m.group(1))[0]
            rep["tip_candidates"] = SHA_RE.findall(tip_part)[:6]   # a branch such as feat/20261128 also looks like a sha
            rep["tip"] = rep["tip_candidates"][0] if rep["tip_candidates"] else None
            bm = re.search(r"\bon\s+`?([^\s`,;)]+)", tip_part)
            rep["branch"] = bm.group(1) if bm else None
        m = re.search(r"\bBASE:\s*`?([0-9a-f]{7,40})\b", s)   # on its own line, or after the tip on line 2
        if m and rep["base"] is None:
            rep["base"] = m.group(1)
        m = re.match(r"FILES:\s*`?(\d+)", s)
        if m and rep["files"] is None:
            rep["files"] = int(m.group(1))
    for i, ln in enumerate(lines):                    # anywhere in the report, not only in its first lines
        s = ln.strip().lstrip("`*#> ").strip()
        if not re.match(r"DECISIONS(?:\s+FOR\b[^:]*)?\s*[`*]*\s*:", s, re.I):   # whoever the header names, or nobody
            continue
        items = []
        rest = s.split(":", 1)[1].strip().strip("`*").strip() if ":" in s else ""
        if rest:
            items.append(BULLET_RE.sub("", rest))
        j, end, after_blank = i + 1, min(len(lines), i + 40), False
        while j < end:
            t = lines[j].strip()
            if not t:
                # blank lines are skipped while the header still continues below them
                nxt = next((lines[x].strip() for x in range(j + 1, end) if lines[x].strip()), "")
                still_in_header = any(HEADER_LINE_RE.match(lines[x].strip()) for x in range(j + 1, min(len(lines), j + 25)))
                if still_in_header and not HEADER_LINE_RE.match(nxt):
                    j, after_blank = j + 1, True            # REDS or RESIDUE still follow, so this blank line is inside the header
                    continue
                if not items and j == i + 1 and BULLET_RE.match(nxt) and "?" in nxt:
                    j, after_blank = j + 1, True            # DECISIONS is the last header line: a question right under it is still a decision
                    continue
                break                                       # otherwise a blank line ends the header, and the report's own text follows
            if BULLET_RE.match(t):
                items.append(BULLET_RE.sub("", t))
            elif HEADER_LINE_RE.match(t):
                break
            elif items and after_blank:
                break                                       # plain text after a blank line is not a wrapped decision line
            elif items:
                items[-1] += " " + t
            else:
                items.append(t)
            after_blank = False
            j += 1
        asked = [x for x in (it.strip().strip("`").strip() for it in items) if x and not is_none_text(x)]
        rep["decisions"], rep["decisions_cut"] = asked[:30], max(0, len(asked) - 30)
        break
    found = re.findall(r"DISPATCH_RESULT:\s*`?(\w+)", text)
    rep["result"] = found[-1].lower() if found else None
    return rep


# ───────────────────────────── facts ─────────────────────────────

def is_ancestor(tree, a, b):
    if not a or not b:
        return False
    rc, _ = git(tree, "merge-base", "--is-ancestor", a, b)
    return rc == 0


def merge_base(tree, a, b):
    if not a or not b:
        return None
    rc, out = git(tree, "merge-base", a, b)
    return out if rc == 0 and out else None


def json_at(tree, rev, path):
    rc, out = git(tree, "show", "%s:%s" % (rev, path), timeout=20)
    if rc != 0:
        return None
    try:
        return json.loads(out)
    except ValueError:
        return None


def ledger_cells(text):
    """A stack-law ledger (.specswarm/laws/<id>.ledger: "<count><TAB><path>" lines) as {path: count}.
    None when the text is not there."""
    if text is None:
        return None
    cells = {}
    for ln in text.splitlines():
        parts = ln.split("\t", 1)
        if len(parts) == 2 and parts[0].strip().isdigit() and parts[1].strip():
            cells[parts[1].strip()] = int(parts[0].strip())
    return cells


def ledger_at(tree, rev, path):
    rc, out = git(tree, "show", "%s:%s" % (rev, path), timeout=20)
    return ledger_cells(out) if rc == 0 else None


def reflog_creates(msg):
    """Does this HEAD reflog entry record a commit this worktree made (as opposed to a move)?
    Decided on the ACTION, the part before the first ': '. What follows is the commit's own subject
    and may say anything ("feat: checkout total shows tax")."""
    action, sep, subject = (msg or "").strip().partition(": ")
    a, sub = action.strip().lower(), (subject if sep else "").strip().lower()
    if a == "commit" or a.startswith("commit (") or a in ("cherry-pick", "revert", "am") or a.startswith(("cherry-pick ", "revert ")):
        return True
    if a.startswith(("rebase", "pull")):                   # "rebase (pick)", "rebase -i (squash)", "pull --rebase origin main (pick)"
        step = re.search(r"\(([a-z-]+)\)\s*$", a)
        if step:
            return step.group(1) in ("pick", "reword", "squash", "fixup", "edit", "continue")
        if sub.startswith("merge made by"):                # "pull origin main: Merge made by the 'ort' strategy."
            return True
        return a == "rebase" and not sub.startswith(("checkout ", "returning to", "fast-forward", "aborting", "updating"))
    if a.startswith("merge"):
        return sub.startswith("merge made by")
    return False


def reflog_top(tree):
    """The newest HEAD reflog entry as [sha, unix time, what], or None."""
    rc, out = git(tree, "reflog", "show", "--date=unix", "--format=%H%x09%gd%x09%gs", "-n", "1", "HEAD", timeout=30)
    parts = (out.splitlines() or [""])[0].split("\t", 2) if rc == 0 else []
    m = re.search(r"@\{(\d+)\}", parts[1]) if len(parts) == 3 else None
    return [parts[0], int(m.group(1)), parts[2]] if m else None


def reflog_since(tree, epoch, pre_top):
    """This worktree's own HEAD history since the run began, newest first: [(sha, unix time, what)].
    Everything above the entry that was on top before the run (pre_top) belongs to the run, whatever its
    timestamp says, so nothing done in the lane just before the dispatch is charged to the builder and a
    commit with a doctored date is not lost. Without pre_top, timestamps decide. None when unreadable."""
    rc, out = git(tree, "reflog", "show", "--date=unix", "--format=%H%x09%gd%x09%gs", "-n", "3000", "HEAD", timeout=30)
    if rc != 0:
        return None
    rows = []
    for ln in out.splitlines():
        parts = ln.split("\t", 2)
        if len(parts) < 3:
            continue
        m = re.search(r"@\{(\d+)\}", parts[1])
        if not m:
            return None                      # selectors are not timestamps: do not guess
        rows.append((parts[0], int(m.group(1)), parts[2]))
    if pre_top:
        want = (pre_top[0], pre_top[1], pre_top[2])
        for i, row in enumerate(rows):
            if row == want:
                return rows[:i]
    return [row for row in rows if row[1] >= epoch]


def run_commits(tree, pre, head):
    """The commits this worktree made during the run, newest first, read from its own reflog.
    Returns (list, capped) or None when the reflog cannot be trusted (unreadable, wiped, or it does not end at HEAD)."""
    epoch = pre.get("epoch")
    if not isinstance(epoch, int):
        return None
    top = reflog_top(tree)
    if top is None and pre.get("pre_reflog_top") is None and head == pre.get("pre_head"):
        return [], False                     # a lane whose HEAD has never moved: no entries, and nothing happened
    if top is None or top[0] != head:
        return None                          # an intact reflog always ends where HEAD is
    entries = reflog_since(tree, epoch, pre.get("pre_reflog_top"))
    if entries is None:
        return None
    created, seen = [], set()
    for sha, _ts, msg in entries:
        if reflog_creates(msg) and sha not in seen:
            seen.add(sha)
            created.append(sha)
    return created, len(entries) >= 3000   # the reflog listing itself stops at 3000 entries


def brief_orders_push(brief_text, label="main"):
    """True when the brief tells the builder to push something other than the main branch."""
    text = brief_text or ""
    main_words = r"\b(?:main|%s)\b" % re.escape(label or "main")
    for m in re.finditer(r"(?i)\bpush(?:es|ed|ing)?\b", text):
        before = re.split(r"[.!;:\n]", text[max(0, m.start() - 18) : m.start()])[-1].lower()   # only the same sentence
        after = re.split(r"[.!;\n]", text[m.end() : m.end() + 30])[0].lower()
        if re.search(r"\b(not|never|no)\b|n't\b", before):
            continue
        if re.search(main_words, after):
            continue
        return True
    return False


def diff_numbers(tree, a, b, f):
    rc, n = git(tree, "rev-list", "--count", "%s..%s" % (a, b))
    f["range_commits"] = int(n) if rc == 0 and n.isdigit() else 0
    rc, ss = git(tree, "diff", "--shortstat", a, b, timeout=60)
    for key, pat in (("files", r"(\d+) files? changed"), ("ins", r"(\d+) insertions?"), ("dels", r"(\d+) deletions?")):
        m = re.search(pat, ss or "")
        f[key] = int(m.group(1)) if m else 0


def collect_facts(tree, pre, rep, brief_text):
    f = {"ok": False, "flags": [], "notes": [], "range": None, "commits": 0}
    rc, head = git(tree, "rev-parse", "HEAD")
    if rc != 0 or not head:
        f["notes"].append("git could not read the tree, so nothing was measured")
        return f
    f["ok"] = True
    f["head"] = head
    rc, br = git(tree, "symbolic-ref", "-q", "--short", "HEAD")
    head_branch = br if rc == 0 and br else "(detached)"

    pre_head, pre_main = pre.get("pre_head"), pre.get("pre_main")
    mname, mlabel = main_ref(tree)[0] or "main", main_label(tree)
    f["main_label"] = mlabel if main_ref(tree)[0] else None
    post_main = main_sha(tree)
    base_main = post_main or pre_main
    f["main_moved"] = bool(pre_main and post_main and pre_main != post_main)

    epoch = pre.get("epoch") if isinstance(pre.get("epoch"), int) else None
    info = run_commits(tree, pre, head)
    f["measured_by"] = "reflog" if info is not None else "ancestry"
    tip, rng, own = head, None, []

    if info is not None:
        created, capped = info
        created_set = set(created)
        # commits made during the run somewhere else (a sub-agent's worktree) and brought into this lane's HEAD
        excl = [x for x in (pre_head, pre_main, post_main) if x]
        rc, out = git(tree, "log", "--format=%H %ct", "-n", "3000", head, *(["--not"] + excl if excl else []), timeout=60)
        head_new = []
        for ln in (out.splitlines() if rc == 0 else []):
            parts = ln.split()
            if len(parts) == 2 and parts[1].isdigit():
                head_new.append((parts[0], int(parts[1])))
        brought = [sha for sha, ct in head_new if sha not in created_set and epoch is not None and ct >= epoch]
        own_all = created_set | set(brought)
        if capped:
            f["notes"].append("this tree's reflog holds 3000 or more entries from this run; the oldest may be missing from the count")

        survives = None
        if own_all:
            in_head = [sha for sha, _ in head_new if sha in own_all]
            if head in own_all:
                survives = head                            # the usual ending: HEAD is the run's last commit
            elif in_head:
                survives = in_head[0]
            else:
                for c in created[:40]:                     # the lane was parked elsewhere: the newest commit a branch still holds
                    rc, out = git(tree, "for-each-ref", "--contains", c, "--count=1", "--format=%(refname)", timeout=60)
                    if rc == 0 and out.strip():
                        survives = c
                        break
        if own_all and survives is None:
            f["flags"].append("%d commit(s) were made during the run and none is in HEAD or on any branch now (reset, abandoned, or made on a detached HEAD). The newest is %s. Nothing was reviewed" % (len(own_all), (created[0] if created else sorted(own_all)[0])[:8]))
            if post_main:
                loose = [c for c in created[:150] if is_ancestor(tree, c, post_main)]
                if loose:
                    f["flags"].append("%s now contains %d commit(s) made in this run (%s). Unless the brief ordered it, this builder put them there" % (mname, len(loose), ", ".join(c[:8] for c in loose[:3])))
        elif survives is not None:
            tip = survives
            rc, out = git(tree, "rev-list", "-n", "5000", tip, timeout=60)
            reach = set(out.splitlines()) if rc == 0 else {tip}
            own = [c for c in own_all if c in reach]
            dropped = [c for c in created if c not in reach]
            own_set = set(own)
            rc, out = git(tree, "rev-list", "--first-parent", "-n", "1000", tip, timeout=60)
            parent = next((c for c in (out.splitlines() if rc == 0 else []) if c not in own_set), None)
            mb_tip = merge_base(tree, tip, base_main)
            mb_parent = merge_base(tree, parent, base_main) if parent else None
            # every commit the run made is tested, not only those under the tip: a builder can squash-merge or
            # cherry-pick onto main, push it, and end back on its own branch
            on_main = [c for c in (created[:150] + [b for b in brought if b not in created_set][:50]) if post_main and is_ancestor(tree, c, post_main)]
            if parent is None:
                f["notes"].append("the run's commits have no earlier commit under them, so there is no diff to measure")
            elif any(c in own_set for c in on_main) or base_main is None or mb_tip is None or mb_parent == mb_tip:
                rng = (parent, tip)
                f["continuation"] = bool(base_main and mb_tip and parent != mb_tip and not any(c in own_set for c in on_main))
            else:
                rng = (mb_tip, tip)                        # main was merged in during the run: parent..tip would hold main's changes
                f["notes"].append("%s was merged into the branch during the run, so the measured diff is the whole branch against %s" % (mlabel, mlabel))
            f["commits"] = len(own)
            if on_main:
                f["flags"].append("%s now contains %d commit(s) made in this run (%s). Unless the brief ordered it, this builder put them there" % (mname, len(on_main), ", ".join(c[:8] for c in on_main[:3])))
            if dropped:
                f["notes"].append("%d commit(s) made during the run are not part of its last commit (amended, rebased or reset away)" % len(dropped))
            n_brought = len([c for c in brought if c in own_set])
            if n_brought:
                f["notes"].append("%d of the run's commit(s) were made outside this tree (another worktree) and brought in" % n_brought)
            if head != tip:
                f["notes"].append("the tree's HEAD is now %s on %s; the run's last commit is %s" % (head[:8], head_branch, tip[:8]))
        if not own_all:
            f["notes"].append("the builder made no new commit in this run")
            if pre_head and head != pre_head:
                f["notes"].append("HEAD moved from %s to %s without a new commit (a checkout, pull or reset)" % (pre_head[:8], head[:8]))
    else:
        # no trustworthy reflog: fall back to ancestry. Weaker: it cannot tell this run's commits from ones it checked out.
        f["notes"].append("this tree's reflog could not be used (unreadable, wiped, or it does not end at HEAD), so the run's commits were inferred from ancestry")
        slice_base = merge_base(tree, head, base_main)
        has_slice = bool(slice_base) and slice_base != head
        if pre_head and pre_head == head:
            rng = None
        elif (pre_head and has_slice and is_ancestor(tree, pre_head, head) and not is_ancestor(tree, pre_head, slice_base)
              and merge_base(tree, pre_head, base_main) == slice_base):
            rng = (pre_head, head)
            f["continuation"] = True
        elif has_slice:
            rng = (slice_base, head)
        elif pre_head and base_main is None and is_ancestor(tree, pre_head, head):
            rng = (pre_head, head)
        if rng:
            rc, n = git(tree, "rev-list", "--count", "%s..%s" % rng)
            f["commits"] = int(n) if rc == 0 and n.isdigit() else 0
        else:
            f["notes"].append("the builder made no new commit in this run")

    if f["main_moved"] and not any(" now contains " in x and "made in this run" in x for x in f["flags"]):
        f["notes"].append("%s moved from %s to %s during the run" % (mname, pre_main[:8], post_main[:8]))

    f["tip"] = tip
    if tip == head:
        f["branch"] = head_branch
    else:
        rc, out = git(tree, "branch", "--points-at", tip, "--format=%(refname:short)", timeout=20)
        f["branch"] = (out.splitlines() or ["(no branch)"])[0] if rc == 0 else "(no branch)"
    f["range"] = rng

    # what the report claims about the tip: the first sha-looking word on its TIP line that is a real commit
    cands = rep.get("tip_candidates") or ([rep["tip"]] if rep.get("tip") else [])
    if cands:
        resolved = None
        for c in cands:
            rc, full = git(tree, "rev-parse", "-q", "--verify", c + "^{commit}")
            if rc == 0 and full:
                resolved = full
                break
        if resolved is None:
            f["flags"].append("the report's TIP line names %s, and no such commit exists in this tree" % " / ".join(cands[:3]))
        elif resolved != tip:
            f["notes"].append("the report's tip %s is not the run's last commit (%s)" % (resolved[:8], tip[:8]))

    if rng:
        a, b = rng
        diff_numbers(tree, a, b, f)
        if rep.get("files") is not None and f["files"] and rep["files"] != f["files"]:
            f["notes"].append("the report says %d files changed; the measured diff has %d" % (rep["files"], f["files"]))
        scan_diff(tree, a, b, f)

    # work that was in the lane before the run, is on no branch now, and whose changes are not in the run's result.
    # (An ordinary rebase or amend also orphans the old commit, but keeps its changes: that is not a loss.)
    if pre_head and pre_head != head and not is_ancestor(tree, pre_head, tip) and not is_ancestor(tree, pre_head, head):
        rc, out = git(tree, "branch", "-a", "--contains", pre_head, "--format=%(refname)", timeout=60)
        if rc == 0 and not [x for x in out.splitlines() if x.strip()]:
            mb_pre = merge_base(tree, pre_head, base_main)
            mb_now = merge_base(tree, tip, base_main)
            if mb_pre and mb_now:
                rc, out = git(tree, "diff", "--name-only", "--no-renames", mb_pre, pre_head, timeout=60)
                was = [x for x in out.splitlines() if x][:300] if rc == 0 else []
                kept = set()
                if was:
                    rc, out = git(tree, "diff", "--name-only", "--no-renames", mb_now, tip, "--", *was, timeout=60)
                    kept = set(out.splitlines()) if rc == 0 else set(was)
                gone = [x for x in was if x not in kept]
                if gone:
                    rc, out = git(tree, "diff", "--name-only", "--no-renames", pre_head, tip, "--", *gone, timeout=60)
                    if rc == 0:
                        gone = [x for x in gone if x in set(out.splitlines())]   # same content at both ends: nothing was lost
                if gone:
                    f["flags"].append("the commit this tree was on before the run (%s) is on no branch any more, and its changes to %d file(s) are not in the run's result: %s" % (
                        pre_head[:8], len(gone), ", ".join(gone[:3])))

    # pushed?
    rc, out = git(tree, "branch", "-r", "--contains", tip, "--format=%(refname)", timeout=60)
    remotes = [x[len("refs/remotes/"):] for x in out.splitlines() if x.startswith("refs/remotes/") and not x.endswith("/HEAD")] if rc == 0 else []
    f["pushed"] = remotes
    if not remotes and f["commits"] and brief_orders_push(brief_text, mlabel):
        f["flags"].append("the run's last commit %s is on no remote branch, and the brief orders a push" % tip[:8])

    # tree left clean?
    dirty = dirty_paths(tree)
    before = set(pre.get("pre_dirty") or [])
    if dirty is None:
        f["notes"].append("git status could not be read")
        f["dirty"] = None
    else:
        new_dirty = [p for p in dirty if p not in before]
        f["dirty"] = new_dirty
        if new_dirty:
            shown = ", ".join(new_dirty[:4]) + (" (+%d more)" % (len(new_dirty) - 4) if len(new_dirty) > 4 else "")
            f["flags"].append("uncommitted changes left in the tree: %s" % shown)
        old = [p for p in dirty if p in before]
        f["dirty_old"] = len(old)
        if old:
            f["notes"].append("%d path(s) were already uncommitted before the run" % len(old))
        # what was uncommitted before the run is not the builder's: say so when it changed or is gone
        sig = pre.get("pre_dirty_sig") or {}
        changed_old = [p for p in old if p in sig and sig[p] not in ("dir", "unreadable") and path_signature(tree, p) != sig[p]]
        gone_old = sorted(p for p in before if p not in dirty)
        if changed_old:
            f["flags"].append("%d file(s) that were already uncommitted before the run were changed during it: %s" % (len(changed_old), ", ".join(changed_old[:4])))
        if gone_old:
            f["flags"].append("%d path(s) that were uncommitted before the run are not any more (committed, restored or deleted): %s" % (len(gone_old), ", ".join(gone_old[:4])))
    return f


def scan_diff(tree, a, b, f):
    """Deterministic risk markers from the run's diff. Notes and flags only; no judgment."""
    rc, ns = git(tree, "diff", "--name-status", "-M", a, b, timeout=60)
    changed = []                                            # (status letter, path now)
    for ln in (ns or "").splitlines():
        parts = ln.split("\t")
        if len(parts) >= 2:
            changed.append((parts[0][:1], parts[-1]))      # a rename (R) or copy (C) lists old then new: keep the new path
    f["changed"] = [p for _, p in changed][:400]

    deleted_tests = [p for st, p in changed if st == "D" and TEST_FILE_RE.search(p)]
    if deleted_tests:
        f["flags"].append("test files deleted: %s" % ", ".join(deleted_tests[:4]))
    env_files = [p for _, p in changed if ENV_FILE_RE.search(p) and not ENV_FILE_OK_RE.search(p)]
    if env_files:
        f["flags"].append("env files changed: %s" % ", ".join(env_files[:4]))
    workflows = [p for _, p in changed if CI_RE.search(p)]
    if workflows:
        f["notes"].append("CI configuration changed: %s" % ", ".join(workflows[:3]))
    migrations = [p for st, p in changed if st == "A" and MIGRATION_RE.search(p)]
    if migrations:
        f["notes"].append("%d migration(s) added" % len(migrations))
    lint_machinery = [p for _, p in changed if LINT_CONFIG_RE.search(p)]
    if lint_machinery:
        f["notes"].append("lint or type-check settings changed: %s" % ", ".join(lint_machinery[:4]))

    # added lines: skipped tests, and lint or type checks switched off
    rc, diff = git(tree, "diff", "--unified=0", "--no-color", "--no-renames", a, b, "--", ".", *LOCKFILE_EXCLUDES, timeout=120)
    cur, markers, skips, escapes, prev = None, None, [], [], ""
    for ln in (diff or "").splitlines():
        # a file header is "+++ " right after a "--- " line. An added source line can itself begin "++ ".
        if ln.startswith("+++ ") and prev.startswith("--- "):
            cur = ln[6:].rstrip("\t") if ln.startswith("+++ b/") else None   # git ends a path that holds a space with a tab
            markers = LANG_BY_EXT.get(os.path.splitext(cur)[1].lower()) if cur else None
            prev = ln
            continue
        prev = ln
        if not ln.startswith("+") or not markers:
            continue
        if markers[0].search(ln):
            skips.append(cur)
        if markers[1].search(ln):
            escapes.append(cur)
    if skips:
        f["flags"].append("%d added line(s) skip or focus a test: %s" % (len(skips), ", ".join(sorted(set(skips))[:3])))
    if escapes:
        f["notes"].append("%d added line(s) switch off a lint or type check: %s" % (len(escapes), ", ".join(sorted(set(escapes))[:3])))

    # stack laws (.specswarm/laws.md and .specswarm/laws/): a ledger counts the old sites a law still
    # tolerates, per file. Every entry may only shrink (a total can hide one entry rising while another falls).
    laws_touched = [p for _, p in changed if p == ".specswarm/laws.md" or (p.startswith(".specswarm/laws/") and not p.endswith(".ledger"))]
    if laws_touched:
        f["notes"].append("stack laws or their checks changed: %s" % ", ".join(laws_touched[:4]))
    for st, path in changed:
        if not (path.startswith(".specswarm/laws/") and path.endswith(".ledger")):
            continue
        law = os.path.basename(path)[: -len(".ledger")]
        if st == "D":
            f["flags"].append("stack-law ledger %s was deleted. A ledger may only shrink; starting one over is %s's decision to make" % (law, owner()))
            continue
        new_cells = ledger_at(tree, b, path)
        old_cells = ledger_at(tree, a, path)
        if new_cells is None:
            continue
        new_total = sum(new_cells.values())
        if old_cells is None:
            f["notes"].append("new stack-law ledger %s: %d old sites" % (law, new_total))
            continue
        old_total = sum(old_cells.values())
        rose = sorted((key, old_cells.get(key, 0), n) for key, n in new_cells.items() if n > old_cells.get(key, 0))
        if rose:
            path0, was, now = rose[0]
            f["flags"].append("stack-law ledger %s ROSE in %d entr%s (%s %d to %d); total %d to %d. A ledger may only shrink; raising it is %s's decision to make" % (
                law, len(rose), "y" if len(rose) == 1 else "ies", path0, was, now, old_total, new_total, owner()))
        elif new_total < old_total:
            f["notes"].append("stack-law ledger %s fell from %d to %d" % (law, old_total, new_total))

    # dependencies: new ones by name where the file is JSON, otherwise the file that changed
    added = []
    for path in [p for st, p in changed if st != "D" and os.path.basename(p) == "package.json"][:6]:
        old_pkg, new_pkg = json_at(tree, a, path) or {}, json_at(tree, b, path) or {}
        if not isinstance(old_pkg, dict) or not isinstance(new_pkg, dict):
            continue
        for sect in ("dependencies", "devDependencies", "optionalDependencies", "peerDependencies"):
            o, n = old_pkg.get(sect) or {}, new_pkg.get(sect) or {}
            if isinstance(o, dict) and isinstance(n, dict):
                added += [name for name in n if name not in o]
    if added:
        f["notes"].append("new dependencies in package.json: %s" % ", ".join(sorted(set(added))[:8]))
    dep_files = [p for st, p in changed if st != "D" and DEP_FILE_RE.search(p)]
    if dep_files:
        f["notes"].append("dependency files changed: %s" % ", ".join(dep_files[:4]))


def facts_lines(f):
    if not f.get("ok"):
        return ["FACTS: not measured"]
    bits = ["tip %s on %s" % (f["tip"][:8], one_line(str(f.get("branch")), 120))]
    if f.get("range"):
        bits.append("%d commit(s), %d file(s), +%d/-%d%s" % (f.get("commits", 0), f.get("files", 0), f.get("ins", 0), f.get("dels", 0), " since the last run" if f.get("continuation") else ""))
    else:
        bits.append("no new commits")
    bits.append("pushed to %s" % ", ".join(f["pushed"][:2]) if f.get("pushed") else "not pushed")
    if f.get("dirty") is not None:
        bits.append("tree NOT clean" if f["dirty"] else ("nothing new uncommitted" if f.get("dirty_old") else "tree clean"))
    if f.get("main_label"):
        bits.append("%s moved" % f["main_label"] if f.get("main_moved") else "%s unchanged" % f["main_label"])
    out = ["FACTS: " + one_line(" · ".join(bits), 700)]   # branch names are text from outside
    for fl in f.get("flags", []):
        out.append("  ! " + one_line(fl, 300))
    for nt in f.get("notes", []):
        out.append("  · " + one_line(nt, 300))
    return out


# ───────────────────────────── review ─────────────────────────────

_child = {"proc": None}


def _kill_child(sig=signal.SIGTERM):
    p = _child.get("proc")
    if p is not None and p.poll() is None:
        try:
            os.killpg(p.pid, sig)
        except OSError:
            pass


def _on_term(signum, frame):
    _kill_child(signal.SIGTERM)
    raise KeyboardInterrupt()


def strip_appended_blocks(prompt_text):
    """The brief as the mentor wrote it: without the blocks the dispatcher appends."""
    cut = len(prompt_text)
    for marker in ("\n▼▼▼STANDING RULES", "\nNOTE from the conduct dispatcher:", "\n▼▼▼REPORT FORMAT"):
        i = prompt_text.find(marker)
        if i != -1:
            cut = min(cut, i)
    return prompt_text[:cut].rstrip() + "\n"


def run_review(a, tree, facts, rep, report_text, lib_dir):
    """Fresh-context, read-only review of the run's diff. Returns a dict; never raises."""
    rv = {"ran": False, "verdict": "did-not-run", "reason": None, "summary": None, "cost": None, "turns": None, "seconds": None, "model": a.review_model}
    rdir = os.path.join(a.run_dir, "review")
    try:
        os.makedirs(rdir, exist_ok=True)
        rng = facts.get("range")
        base, tip = rng
        brief = read_text(os.path.join(a.run_dir, "brief.md")) or strip_appended_blocks(read_text(os.path.join(a.run_dir, "prompt.md")))
        write_atomic(os.path.join(rdir, "brief.md"), brief)
        write_atomic(os.path.join(rdir, "report.md"), report_text or "(the builder returned no report)\n")
        write_atomic(os.path.join(rdir, "facts.txt"), "\n".join(facts_lines(facts)) + "\n")
        rc, stat = git(tree, "diff", "--stat=160", "--no-color", base, tip, timeout=60)
        write_atomic(os.path.join(rdir, "diffstat.txt"), (stat or "") + "\n")
        rc, log = git(tree, "log", "--no-color", "--format=%h %ad %s", "--date=format:%m-%d %H:%M", "%s..%s" % (base, tip), timeout=30)
        write_atomic(os.path.join(rdir, "commits.txt"), (log or "") + "\n")
        rc, diff = git(tree, "diff", "--no-color", "--no-renames", base, tip, "--", ".", *LOCKFILE_EXCLUDES, timeout=180)
        if rc != 0 or not diff.strip():
            rv["reason"] = "the diff is empty or could not be read"
            return rv
        diff_lines = diff.count("\n") + 1
        write_atomic(os.path.join(rdir, "diff.patch"), diff + "\n")

        template = read_text(os.path.join(lib_dir, "review-prompt.md"))
        if not template.strip():
            rv["reason"] = "review-prompt.md is missing"
            return rv
        report_head = "\n".join((report_text or "").splitlines()[:80])
        prompt = (template
                  .replace("{{BRIEF}}", brief.strip())
                  .replace("{{REPORT_HEAD}}", report_head.strip() or "(no report)")
                  .replace("{{FACTS}}", "\n".join(facts_lines(facts)))
                  .replace("{{REVIEW_DIR}}", rdir)
                  .replace("{{DIFF_LINES}}", str(diff_lines))
                  .replace("{{RANGE}}", "%s..%s" % (base[:10], tip[:10]))
                  .replace("{{RANGE_KIND}}", "only what this run added on top of the earlier work on this branch" if facts.get("continuation") else "everything on this branch that is not on %s" % (facts.get("main_label") or "the main branch"))
                  .replace("{{CONTINUATION_NOTE}}", ("- This run continued a branch that earlier runs started, and the diff holds only what this run added. Something the brief asks for may already be in the tree from an earlier run. Before you call a deliverable missing, look for it in the tree at the tip.") if facts.get("continuation") else "- The diff holds the whole branch, so everything the brief asks for should be in it.")
                  .replace("{{TREE}}", tree))
        write_atomic(os.path.join(rdir, "prompt.md"), prompt)

        settings = os.path.join(rdir, "settings.json")
        cmd_lean_settings(argparse.Namespace(out=settings, exclude=a.exclude or [], no_hooks=True, keep_plugins=False, quiet=True))
        cmd = ["claude", "--print", "--output-format", "json", "--model", a.review_model,
               "--tools", "Read,Grep,Glob", "--permission-mode", "dontAsk",
               "--settings", settings, "--strict-mcp-config", "--add-dir", rdir,
               "--append-system-prompt", "ROLE: you are a read-only REVIEWER for one finished builder run. You cannot change anything. Follow the reply format in the prompt exactly."]
        if a.review_max_usd and float(a.review_max_usd) > 0:
            cmd[cmd.index("--strict-mcp-config"):cmd.index("--strict-mcp-config")] = ["--max-budget-usd", str(a.review_max_usd)]
        # The reviewer authenticates the way the builder did: dispatch.sh has already removed a key from this
        # environment unless the config says BUILDER_AUTH=api-key.
        env = dict(os.environ)
        env["SS_CONDUCT_ROLE"] = "reviewer"
        env.pop("SS_CONDUCT_NAME", None)
        started = time.time()
        with open(os.path.join(rdir, "prompt.md"), "rb") as fin, open(os.path.join(rdir, "output.json"), "wb") as fout, open(os.path.join(rdir, "stderr.log"), "wb") as ferr:
            proc = subprocess.Popen(cmd, cwd=tree, stdin=fin, stdout=fout, stderr=ferr, start_new_session=True, env=env)
            _child["proc"] = proc
            try:
                proc.wait(timeout=a.review_timeout)
            except subprocess.TimeoutExpired:
                _kill_child(signal.SIGTERM)
                try:
                    proc.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    _kill_child(signal.SIGKILL)
                    proc.wait(timeout=10)
                rv["reason"] = "the reviewer ran past its %ds limit and was stopped" % a.review_timeout
                rv["seconds"] = time.time() - started
                return rv
            finally:
                _child["proc"] = None
        rv["seconds"] = time.time() - started
        out = read_json(os.path.join(rdir, "output.json"))
        if not isinstance(out, dict):
            rv["reason"] = "the reviewer returned nothing readable (exit %s)" % proc.returncode
            return rv
        rv["cost"] = out.get("total_cost_usd")
        rv["turns"] = out.get("num_turns")
        rv["session"] = out.get("session_id")
        text = out.get("result") or ""
        write_atomic(os.path.join(a.run_dir, "review.md"), text + "\n")
        if out.get("is_error"):
            # say what the reviewer itself said (for example that its login expired), not the bare field
            # "success" that an errored run can still carry in `subtype`
            said = one_line(text, 110) or str(out.get("terminal_reason") or out.get("subtype") or "no message")
            rv["reason"] = "the reviewer stopped with an error: %s" % said
            return rv
        m = None
        for ln in text.splitlines()[:25]:
            m = re.match(r"\s*[`*#> ]*REVIEW:\s*[`*]*\s*(pass|concerns|fail)\b[`*]*\s*[-—–:·,.]*\s*(.*)", ln, re.I)
            if m:
                break
        if not m:
            rv["reason"] = "the reviewer's reply has no REVIEW: line"
            return rv
        rv["ran"] = True
        rv["verdict"] = m.group(1).lower()
        if rv["verdict"] == "pass" and re.match(r"\s*([/|]|(with|w/|but|though|although|except)\b)", m.group(2), re.I):
            rv["verdict"] = "concerns"                     # "pass with concerns", "pass/concerns": never read as a clean pass
        rv["summary"] = one_line(m.group(2), 160)
        counts = {"high": 0, "medium": 0, "low": 0}
        for ln in text.splitlines():
            fm = re.match(r"\s*[-*•]\s*\[(high|medium|low)\]", ln, re.I)
            if fm:
                counts[fm.group(1).lower()] += 1
        rv["findings"] = counts
        return rv
    except KeyboardInterrupt:
        rv["reason"] = "the dispatcher was interrupted during the review"
        return rv
    except Exception as e:  # fail open: a broken review never costs the builder's result
        rv["reason"] = "the review step crashed: %s: %s" % (type(e).__name__, e)
        return rv


def review_line(rv, run_dir):
    if rv.get("ran"):
        c = rv.get("findings") or {}
        found = ", ".join("%d %s" % (c[s], s) for s in ("high", "medium", "low") if c.get(s)) or "no findings"
        return "REVIEW: %s · %s · %s · %s, %s turns, %s, %s · full text: %s" % (
            rv["verdict"], rv.get("summary") or "(no summary)", found, rv.get("model"), rv.get("turns"), money(rv.get("cost")), dur(rv.get("seconds")), os.path.join(run_dir, "review.md"))
    return "REVIEW: did-not-run · %s · read the diff yourself" % one_line(rv.get("reason") or "unknown reason", 200)


# ───────────────────────────── decision queue ─────────────────────────────

class Queue:
    """Append-only event log folded into state. One writer at a time (flock)."""

    def __init__(self, root):
        self.root = root
        self.path = os.path.join(root, "decisions.jsonl")
        self.lock_path = os.path.join(root, "decisions.lock")
        self.md_path = os.path.join(workspace_of(root), "process", "DECISIONS.md")
        # a file of that name that someone else wrote is never overwritten: the list then lives beside the config
        if os.path.exists(self.md_path) and OURS_MARK not in read_text(self.md_path)[:600]:
            self.md_path = os.path.join(root, "DECISIONS.md")

    def _events(self):
        evs = []
        for ln in read_text(self.path).splitlines():
            try:
                evs.append(json.loads(ln))
            except ValueError:
                continue
        return evs

    @staticmethod
    def fold(evs):
        items = {}
        for e in evs:
            if not isinstance(e, dict) or not isinstance(e.get("id"), int) or isinstance(e.get("id"), bool):
                continue                                   # a damaged line never takes the queue down
            ev, i = e.get("ev"), e.get("id")
            if ev == "add":
                if not isinstance(e.get("text"), str):
                    continue
                items[i] = dict(e, status="open", seen=1)
            elif i in items:
                if ev in ("seen", "reopen"):
                    items[i]["seen"] += 1
                    items[i]["last_run"] = e.get("run")
                    if ev == "reopen":
                        items[i]["status"] = "open"
                        items[i]["tip"] = e.get("tip")      # None when the asking run made no commit: then it cannot be swept as shipped
                        if e.get("tree"):
                            items[i]["tree"] = e["tree"]
                    else:
                        for key in ("tip", "tree"):
                            if e.get(key):
                                items[i][key] = e[key]
                elif ev == "shipped":
                    # The slice reached main while the question was open. That is a note, never an answer:
                    # the question keeps counting as waiting until a person closes or drops it.
                    if items[i]["status"] == "open" and not items[i].get("on_main"):
                        items[i]["on_main"] = e.get("ts") or "yes"
                elif ev in ("close", "drop"):
                    items[i]["status"] = {"close": "answered", "drop": "dropped"}[ev]
                    items[i]["answer"] = e.get("answer")
                    items[i]["closed_ts"] = e.get("ts")
                    items[i]["by"] = e.get("by")
        return items

    def state(self):
        return self.fold(self._events())

    def _with_lock(self, fn):
        os.makedirs(self.root, exist_ok=True)
        with open(self.lock_path, "a") as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            try:
                return fn()
            finally:
                fcntl.flock(lk, fcntl.LOCK_UN)

    @staticmethod
    def norm(text):
        return re.sub(r"[\W_]+", " ", text.lower()).strip()   # letters and digits of any script

    def _append(self, obj):
        """Append one event. Unlike append_jsonl this RAISES when the store cannot be written: a question
        that was not stored must never be reported as filed."""
        with open(self.path, "a") as f:
            f.write(json.dumps(obj, ensure_ascii=False) + "\n")

    def add_many(self, texts, slice_name, run, tree, tip):
        """File decision lines. Returns {"new": ids, "again": ids still open, "reopened": ids, "answered": ids}.
        The same question is never filed twice: an open one is counted again (listed under "reopened" when
        its slice had already reached main unanswered), and one that was answered or dropped is only
        reported back."""
        def work():
            items = self.state()
            by_norm = {}
            for i, it in items.items():
                by_norm.setdefault(self.norm(it["text"]), []).append(i)
            nxt = max(items.keys(), default=0) + 1
            res = {"new": [], "again": [], "reopened": [], "answered": []}
            for t in texts:
                t = " ".join(t.split())[:600]              # stored and compared at the same length
                if not t:
                    continue
                n = self.norm(t)
                if n in by_norm:
                    i = max(by_norm[n])
                    it = items.get(i) or {"status": "open"}
                    kind = ("reopened" if it.get("on_main") else "again") if it["status"] == "open" else "answered"
                    self._append({"ev": "reopen" if kind == "reopened" else "seen", "id": i, "ts": now_iso(), "run": run, "tip": tip, "tree": tree})
                    if i not in res[kind]:
                        res[kind].append(i)
                    continue
                self._append({"ev": "add", "id": nxt, "ts": now_iso(), "slice": slice_name, "run": run, "tree": tree, "tip": tip, "text": t})
                by_norm[n] = [nxt]
                res["new"].append(nxt)
                nxt += 1
            return res
        return self._with_lock(work)

    def mark(self, ev, ident, answer, by):
        def work():
            items = self.state()
            if ident not in items:
                return False
            self._append({"ev": ev, "id": ident, "ts": now_iso(), "answer": answer, "by": by})
            return True
        return self._with_lock(work)

    def sweep_shipped(self):
        """An open question whose slice is already on main is marked 'already on main': the builder's own
        choice is in the code for now. It stays open and keeps counting as waiting until a person closes or
        drops it. (In the pilot it first stopped counting. A mentor often merges before the owner has answered,
        so that emptied the list of exactly the questions nobody had seen.)"""
        def work():
            n = 0
            for i, it in self.state().items():
                tree, tip = it.get("tree"), it.get("tip")
                if it["status"] != "open" or it.get("on_main") or not tree or not tip or not os.path.isdir(tree):
                    continue
                main = main_sha(tree)
                if main and is_ancestor(tree, tip, main):
                    self._append({"ev": "shipped", "id": i, "ts": now_iso(), "answer": None, "by": "dispatcher"})
                    n += 1
            return n
        try:
            return self._with_lock(work)
        except OSError:
            return 0

    def render(self):
        items = self.state()
        def cell(s):
            return " ".join(str(s or "").split()).replace("|", "\\|")
        open_items = sorted((it for it in items.values() if it["status"] == "open"), key=lambda it: it["id"])
        on_main = [it for it in open_items if it.get("on_main")]
        def mark(it):
            om = str(it.get("on_main") or "")
            return "no" if not om else ("since %s" % om[:10] if re.match(r"\d{4}-\d\d-\d\d", om) else "yes")
        done = sorted((it for it in items.values() if it["status"] in ("answered", "dropped")), key=lambda it: it.get("closed_ts") or "", reverse=True)[:30]
        decide = OPT["decide_cmd"] or "decide.sh"
        if not items and not os.path.exists(self.md_path):
            return items                                   # nothing was ever asked: do not create the file
        L = ["# Decisions waiting on %s" % owner(), "",
             "%s on %s. Do not edit by hand: the next run rewrites this file." % (OURS_MARK, now_iso()),
             "Every `DECISIONS FOR ...` line a builder writes in its report lands here with an id.", "",
             "- Answer one: `%s close <id> \"<the answer, in %s's own words where they gave them>\"`" % (decide, owner()),
             "- Not a real question: `%s drop <id> \"<why>\"`" % decide,
             "- Add one yourself: `%s add \"<the question>\"`" % decide, "",
             "## Open (%d)" % len(open_items), ""]
        if open_items:
            L += ["| id | since | slice | times raised | already on main | question |", "|---|---|---|---|---|---|"]
            for it in open_items:
                L.append("| D-%d | %s | %s | %d | %s | %s |" % (it["id"], (it.get("ts") or "")[:10], cell(it.get("slice")), it.get("seen", 1), mark(it), cell(it.get("text"))))
            if on_main:
                L += ["", "Already on main (%d): the slice was merged while the question was still open, so the builder's own choice is in the code for now. The question still needs an answer. It stays in this list until someone closes or drops it." % len(on_main)]
        else:
            L.append("Nothing is waiting.")
        L += ["", "## Answered or dropped (last %d)" % len(done), ""]
        if done:
            L += ["| id | closed | slice | question | answer |", "|---|---|---|---|---|"]
            for it in done:
                L.append("| D-%d | %s | %s | %s | %s%s |" % (it["id"], (it.get("closed_ts") or "")[:10], cell(it.get("slice")), cell(it.get("text")), "(dropped) " if it["status"] == "dropped" else "", cell(it.get("answer"))))
        else:
            L.append("None yet.")
        try:
            os.makedirs(os.path.dirname(self.md_path), exist_ok=True)
            write_ours(self.md_path, "\n".join(L) + "\n")
        except OSError:
            pass
        return items

    def open_summary(self):
        items = self.state()
        open_items = [it for it in items.values() if it["status"] == "open"]
        oldest = min((it.get("ts") or "" for it in open_items), default="")
        days = None
        if oldest:
            try:
                days = (datetime.datetime.now().astimezone() - datetime.datetime.fromisoformat(oldest)).days
            except ValueError:
                days = None
        return len(open_items), days

    def on_main_count(self):
        return sum(1 for it in self.state().values() if it["status"] == "open" and it.get("on_main"))


def cmd_decisions(a):
    q = Queue(a.root or default_root())
    if a.action == "list":
        q.sweep_shipped()
        items = q.render()
        rows = [it for it in items.values() if a.all or it["status"] == "open"]
        if not rows:
            print("Nothing is waiting on %s." % owner())
        for it in sorted(rows, key=lambda it: it["id"]):
            st = it["status"] + (", already on main" if it["status"] == "open" and it.get("on_main") else "")
            print("D-%d [%s] %s (%s): %s" % (it["id"], st, (it.get("ts") or "")[:10], it.get("slice"), it.get("text")))
        return 0
    if a.action == "add":
        text = " ".join(a.words).strip()
        if not text:
            sys.stderr.write("give the question in quotes\n")
            return 2
        res = q.add_many([text], a.slice or "mentor", None, None, None)
        q.render()
        if res["new"]:
            print("added D-%d" % res["new"][0])
        elif res["again"] or res["reopened"]:
            print("already open as D-%d" % (res["again"] + res["reopened"])[0])
        else:
            print("already answered as D-%d (see process/DECISIONS.md)" % res["answered"][0])
        return 0
    if a.action in ("close", "drop"):
        if not a.words:
            sys.stderr.write("usage: decide.sh %s <id> \"<text>\"\n" % a.action)
            return 2
        m = re.fullmatch(r"[Dd]?-?(\d+)", a.words[0])
        text = " ".join(a.words[1:]).strip()
        if not m or not text:
            sys.stderr.write("usage: decide.sh %s <id> \"<text>\"\n" % a.action)
            return 2
        ok = q.mark(a.action, int(m.group(1)), text, a.by or "mentor")
        q.render()
        print(("%s D-%s" % ("answered" if a.action == "close" else "dropped", m.group(1))) if ok else "no such id: D-%s" % m.group(1))
        return 0 if ok else 1
    return 2


# ───────────────────────────── postrun ─────────────────────────────

def previous_session_total(root, run_dir, session_id):
    """total_cost_usd is cumulative per session, so a resumed run's own cost is a difference."""
    runs_dir = os.path.join(root, "runs")
    me = os.path.basename(os.path.normpath(run_dir))
    try:
        names = sorted((n for n in os.listdir(runs_dir) if n < me), reverse=True)
    except OSError:
        return None
    for n in names[:4000]:
        path = os.path.join(runs_dir, n, "output.json")
        try:
            with open(path, "rb") as f:
                blob = f.read()
        except OSError:
            continue
        if session_id.encode() not in blob:
            continue
        try:
            d = json.loads(blob.decode("utf-8", "replace"))
        except ValueError:
            continue
        if d.get("session_id") == session_id and isinstance(d.get("total_cost_usd"), (int, float)):
            return float(d["total_cost_usd"])
    return None


def cmd_postrun(a):
    root = a.root or default_root()
    lib_dir = os.path.dirname(os.path.abspath(__file__))
    signal.signal(signal.SIGTERM, _on_term)
    summary = {"name": a.name, "run": os.path.basename(os.path.normpath(a.run_dir)), "tree": a.tree, "exit": a.exit, "ts": now_iso(), "errors": []}
    out = read_json(os.path.join(a.run_dir, "output.json"))
    if not isinstance(out, dict):
        print("parse-error: output.json is missing or not JSON")
        out = {}
    text = out.get("result") or ""
    write_atomic(os.path.join(a.run_dir, "result.builder.md"), text)
    write_atomic(os.path.join(a.run_dir, "result.md"), text)  # in place early: if anything below dies, the old contract holds

    session = out.get("session_id")
    total = out.get("total_cost_usd") if isinstance(out.get("total_cost_usd"), (int, float)) else None
    run_cost, resumed_from = total, None
    try:
        if a.resumed and session and total is not None:
            prev = previous_session_total(root, a.run_dir, session)
            if prev is not None and total >= prev:
                run_cost, resumed_from = total - prev, prev
    except Exception as e:
        summary["errors"].append("cost: %s" % e)
    ctx = None
    try:
        ctx = session_context(session) if session else None
    except Exception as e:
        summary["errors"].append("context: %s" % e)

    # the lines the launch output has carried since v7.19.4, word for word
    print("session_id:", session)
    line = "turns: %s | cost_usd: %s" % (out.get("num_turns"), round(total or 0, 4))
    if a.resumed and session:
        if resumed_from is not None:
            line += " | this_run_usd: %s" % round(run_cost, 4)
            line += "\n       (cost_usd is the total for the resumed session; this_run_usd is this dispatch alone)"
        else:
            line += "\n       (resumed session: cost_usd is the session total; no earlier run of it was found under runs/, so this dispatch's own cost is unknown)"
    print(line)
    print("is_error:", out.get("is_error"))
    low = text.lower()
    # a builder that could not authenticate never reaches the model, so it costs nothing
    if a.withheld and out.get("is_error") and not total and ("not logged in" in low or "/login" in low or "invalid api key" in low):
        print("hint: the builder could not authenticate, and %s was withheld from it. If that key is how you" % a.withheld)
        print("      authenticate, set BUILDER_AUTH=api-key in %s and dispatch again." % (a.config or "the config"))

    pre = read_json(os.path.join(a.run_dir, "prerun.json"), {}) or {}
    meta = parse_kv_file(os.path.join(a.run_dir, "meta"))
    seconds = None
    try:
        if pre.get("epoch"):
            seconds = time.time() - int(pre["epoch"])
    except (TypeError, ValueError):
        seconds = None
    rep = parse_report(text)
    brief = read_text(os.path.join(a.run_dir, "brief.md")) or strip_appended_blocks(read_text(os.path.join(a.run_dir, "prompt.md")))

    facts = {"ok": False, "flags": [], "notes": []}
    try:
        facts = collect_facts(a.tree, pre, rep, brief)
    except Exception as e:
        summary["errors"].append("facts: %s: %s" % (type(e).__name__, e))
    if meta.get("laws_note") and facts.get("ok"):
        # asked by dispatch.sh before the builder started (lib/laws/setup.sh check)
        facts.setdefault("notes", []).append("before this run, the tree's stack-law setup needed a look: %s" % meta["laws_note"])

    # review
    rv = {"ran": False, "verdict": "did-not-run", "reason": None}
    review_wanted = (a.review == "on")
    if not review_wanted:
        rv["verdict"], rv["reason"] = "off", ("switched off for this run (--no-review)" if a.review == "skip" else "switched off in the config (REVIEW=off)")
    elif str(a.exit) == "124":
        rv["verdict"], rv["reason"] = "skipped", "the builder timed out, so there is no finished work to review"
    elif not facts.get("range") or not facts.get("commits"):
        rv["verdict"], rv["reason"] = "skipped", "the builder made no new commit"
    else:
        rv = run_review(a, a.tree, facts, rep, text, lib_dir)

    # decisions
    filed, open_n, open_days = {"new": [], "again": [], "reopened": [], "answered": []}, None, None
    if a.queue == "on":
        try:
            q = Queue(root)
            if rep["decisions"]:
                # a tip is stored only when this run made commits: a question from a run that committed nothing
                # (a blocked builder) must stay open, and its tree's HEAD is usually already on main
                filed = q.add_many(rep["decisions"], a.name, summary["run"], a.tree, facts.get("tip") if facts.get("commits") else None)
            q.sweep_shipped()
            q.render()
            open_n, open_days = q.open_summary()
        except Exception as e:
            summary["errors"].append("queue: the builder's questions could NOT be filed (%s: %s). Read them in the report" % (type(e).__name__, e))

    # the block
    turns = out.get("num_turns")
    run_bits = [one_line(a.name, 120), "exit %s" % a.exit, "%s turns" % ("?" if turns is None else turns), dur(seconds)]
    if resumed_from is not None:
        run_bits.append("cost this run %s (session total %s)" % (money(run_cost), money(total)))
    else:
        run_bits.append("cost %s" % money(total))
    run_bits.append("context at end %s" % k(ctx))
    if a.resumed:
        run_bits.append("resumed %s" % a.resumed[:8])
    if ctx is not None and a.resume_max and ctx > a.resume_max:
        run_bits.append("OVER the %s resume limit: the next dispatch must be fresh" % k(a.resume_max))
    block = [BLOCK_OPEN, "RUN: " + " · ".join(run_bits)]
    if rv["verdict"] in ("off", "skipped"):
        block.append("REVIEW: %s · %s" % (rv["verdict"], rv["reason"]))
    else:
        block.append(review_line(rv, a.run_dir))
    block += facts_lines(facts)
    if a.queue == "on":
        dpath = Queue(root).md_path
        if rep.get("decisions_cut"):
            block.append("  ! %d more question(s) in the report were not filed (30 is the most for one run). Read the report" % rep["decisions_cut"])
        if any(filed.values()):
            ds = lambda ids: ", ".join("D-%d" % i for i in ids)
            bits = ["%d new%s" % (len(filed["new"]), " (%s)" % ds(filed["new"]) if filed["new"] else "")]
            if filed["again"]:
                bits.append("raised again: %s" % ds(filed["again"]))
            if filed["reopened"]:
                bits.append("asked again after the slice reached main unanswered: %s" % ds(filed["reopened"]))
            if filed["answered"]:
                bits.append("already answered, and the builder is still asking: %s" % ds(filed["answered"]))
            block.append("DECISIONS: %s · %s open in all · %s" % (" · ".join(bits), open_n, dpath))
        elif open_n:
            block.append("DECISIONS: none new · %d open in all%s · %s" % (open_n, " (oldest %d days)" % open_days if open_days else "", dpath))
        else:
            block.append("DECISIONS: none new · none open")
    if "▼▼▼DISPATCHER" in text or "▲▲▲END DISPATCHER" in text:
        block.append("  ! the builder's report contains text that imitates this block. Only this first block, above the builder's report, was written by the dispatcher")
    for err in summary["errors"]:
        block.append("  ! dispatcher step failed and was skipped: " + one_line(err, 200))
    block.append(BLOCK_CLOSE)
    block_text = "\n".join(block) + "\n"
    try:
        write_atomic(os.path.join(a.run_dir, "dispatcher-block.md"), block_text)
        if text.strip():
            write_atomic(os.path.join(a.run_dir, "result.md"), block_text + text)
        else:
            # an empty report stays an empty result.md: the watchdog's "exit 0, EMPTY result.md" alarm keys on exactly that
            print("result: EMPTY. The builder returned no report. The dispatcher's block is in", os.path.join(a.run_dir, "dispatcher-block.md"))
    except OSError as e:
        summary["errors"].append("block: %s" % e)

    summary.update({
        "session": session, "turns": out.get("num_turns"), "is_error": out.get("is_error"), "seconds": seconds,
        "cost_run": run_cost, "cost_session_total": total, "context_end": ctx, "resumed": a.resumed or None,
        "model": meta.get("model"), "builder_verdict": rep.get("verdict"), "builder_result": rep.get("result"),
        "review": {key: rv.get(key) for key in ("verdict", "reason", "summary", "cost", "turns", "seconds", "model", "findings", "session")},
        "facts": {key: facts.get(key) for key in ("ok", "tip", "head", "branch", "commits", "files", "ins", "dels", "pushed", "dirty", "main_moved", "main_label", "flags", "notes", "continuation", "measured_by")},
        "decisions": filed,
    })
    try:
        write_atomic(os.path.join(a.run_dir, "summary.json"), json.dumps(summary, indent=2, ensure_ascii=False) + "\n")
    except (OSError, TypeError, ValueError):
        pass
    print("review:", rv["verdict"] + ((" (" + one_line(rv.get("reason") or "", 120) + ")") if not rv.get("ran") else ""))
    if facts.get("flags"):
        print("flags:", len(facts["flags"]))
    return 0


# ───────────────────────────── status ─────────────────────────────

_PROCS = {"list": None, "ok": True}


def list_processes():
    """[(pid, command line)] for every process this user can see: /proc where the system has it (Linux),
    otherwise `ps` (macOS). Read once per call of this tool. Sets _PROCS["ok"] False when neither works."""
    if _PROCS["list"] is not None:
        return _PROCS["list"]
    out = []
    if os.path.isdir("/proc/self") and not os.environ.get("SS_CONDUCT_NO_PROC"):
        for p in glob.glob("/proc/[0-9]*"):
            try:
                with open(p + "/cmdline", "rb") as f:
                    cmd = f.read().replace(b"\0", b" ").decode("utf-8", "replace").strip()
            except OSError:
                continue
            if cmd:
                out.append((int(p[6:]), cmd))
    else:
        text = ""
        for cmd in (["ps", "-A", "-ww", "-o", "pid=", "-o", "args="], ["ps", "-e", "-o", "pid=", "-o", "args="]):
            rc, text, _ = run(cmd, timeout=10)
            if rc == 0 and text.strip():
                break
            text = ""
        if not text:
            _PROCS["ok"] = False
        for ln in text.splitlines():
            parts = ln.strip().split(None, 1)
            if len(parts) == 2 and parts[0].isdigit():
                out.append((int(parts[0]), parts[1].strip()))
    _PROCS["list"] = out
    return out


def proc_cmdline(pid):
    pid = int(pid)
    for p, cmd in list_processes():
        if p == pid:
            return cmd
    return ""


def running_dispatches(root, exclude_pid=None):
    out = []
    for path in sorted(glob.glob(os.path.join(root, "locks", "*.lock"))):
        line = read_text(path).strip().splitlines()
        if not line:
            continue
        kv = lock_fields(line[0])
        pid = kv.get("pid")
        if not pid or not pid.isdigit() or (exclude_pid and pid == str(exclude_pid)):
            continue
        if "dispatch.sh" not in proc_cmdline(pid):
            continue
        if kv.get("run") and os.path.exists(os.path.join(kv["run"], "exit-code")):
            continue                                       # its run is final; the dispatcher is only tidying up
        since = None
        try:
            # macOS `date` writes the zone as -0700; Python before 3.11 reads only -07:00
            started = re.sub(r"([+-]\d\d)(\d\d)$", r"\1:\2", kv.get("started", ""))
            since = (datetime.datetime.now().astimezone() - datetime.datetime.fromisoformat(started)).total_seconds()
        except (ValueError, TypeError):
            pass
        out.append({"tree": kv.get("tree"), "name": kv.get("name"), "pid": int(pid), "seconds": since})
    return out


def lock_fields(line):
    """A lock file's line: `tree=<path> name=<n> pid=<p> started=<t> run=<dir>`. Paths may hold spaces, so the
    line is cut at the field names, not at every space."""
    kv = {}
    m = re.match(r"tree=(.*?) name=(.*?) pid=(\d+) started=(\S*)(?: run=(.*))?$", line.strip())
    if m:
        kv = {"tree": m.group(1), "name": m.group(2), "pid": m.group(3), "started": m.group(4)}
        if m.group(5):
            kv["run"] = m.group(5)
    return kv


HEADLESS_RE = re.compile(r"(?:^|[\s/])claude\s(?:.*\s)?(?:--print|-p)(?:\s|$)")


def orphan_runs(root, live):
    """Runs whose dispatcher is gone and that never wrote exit-code: the builder may still be alive."""
    out, live_pids = [], set(r["pid"] for r in live)
    for path in sorted(glob.glob(os.path.join(root, "locks", "*.lock"))):
        line = read_text(path).strip().splitlines()
        kv = lock_fields(line[0]) if line else {}
        pid, rundir = kv.get("pid"), kv.get("run")
        if not pid or not rundir or int(pid) in live_pids or not os.path.isdir(rundir):
            continue
        if not os.path.exists(os.path.join(rundir, "exit-code")):
            out.append(kv.get("name") or os.path.basename(rundir))
    return out


# A shell that RUNS the dispatcher: `bash [options] …/conduct/dispatch.sh <name> …`. A command line that
# only mentions the path (an editor, a grep, a `bash -c "…"` whose text holds it) is not one.
SHELL_RE = re.compile(r"^(?:\S*/)?(?:ba)?sh\s+(.*)$", re.S)


def runs_dispatcher(cmd):
    m = SHELL_RE.match(cmd or "")
    if not m:
        return False
    rest = m.group(1)
    while rest.startswith("-") or rest.startswith("+"):        # the shell's own options
        opt, _, rest = rest.partition(" ")
        rest = rest.lstrip()
        if opt.startswith("-") and not opt.startswith("--") and "c" in opt:
            return False                                         # -c: the rest is text to run, not a script
        if opt in ("-o", "+o", "-O", "+O", "--rcfile", "--init-file"):
            _, _, rest = rest.partition(" ")                     # an option that takes a word
            rest = rest.lstrip()
    script, found, after = rest.partition("conduct/dispatch.sh")
    # the script is the first word (its path may hold spaces, but nothing a shell would act on)
    return bool(found) and (after == "" or after[0].isspace()) and not re.search(r"[;|&<>$`\"']", script)


def other_dispatchers(live, exclude_pid=None):
    """Conduct dispatchers on this machine that are not this mentor directory's own runs."""
    if os.environ.get("SS_CONDUCT_STATUS_OWN_ONLY"):       # the fixture suite: a real dispatch on this machine must not change what it sees
        return []
    mine = set(r["pid"] for r in live)
    me = os.getpid()
    return [(pid, cmd[:110]) for pid, cmd in list_processes()
            if runs_dispatcher(cmd) and pid not in mine and pid != me and str(pid) != str(exclude_pid or "")]


def shorten(cmd, limit=200):
    """A long command line with its middle cut out: the end names what is being run."""
    return cmd if len(cmd) <= limit else cmd[:70] + " … " + cmd[-(limit - 73):]


def busy_processes(busy_re):
    out = []
    me = os.getpid()
    try:
        pat = re.compile(busy_re or BUSY_DEFAULT)
    except re.error:
        pat = re.compile(BUSY_DEFAULT)
    for pid, cmd in list_processes():
        if pid == me:
            continue
        if pat.search(cmd) and "loop.py" not in cmd and not cmd.startswith(("grep", "pgrep", "rg ")):
            out.append((pid, shorten(cmd)))
    return out


def recent_runs(root, n):
    runs_dir = os.path.join(root, "runs")
    try:
        names = sorted(os.listdir(runs_dir), reverse=True)[:n]
    except OSError:
        return []
    rows = []
    for name in names:
        d = os.path.join(runs_dir, name)
        s = read_json(os.path.join(d, "summary.json"))
        meta = parse_kv_file(os.path.join(d, "meta"))
        exit_code = read_text(os.path.join(d, "exit-code")).strip() or None
        row = {"run": name, "slice": meta.get("name") or name[16:], "lane": os.path.basename(meta.get("tree", "")), "exit": exit_code, "finished": exit_code is not None}
        if isinstance(s, dict):
            row.update({"verdict": s.get("builder_verdict"), "review": (s.get("review") or {}).get("verdict"), "cost": s.get("cost_run"), "seconds": s.get("seconds"),
                        "flags": len((s.get("facts") or {}).get("flags") or []), "resumed": bool(s.get("resumed")), "context": s.get("context_end")})
        else:
            first = read_text(os.path.join(d, "result.md"))[:400]
            m = re.search(r"VERDICT:\s*`?([A-Za-z]+)", first)
            row.update({"verdict": m.group(1).lower() if m else None, "review": None, "cost": None, "seconds": None, "flags": None, "resumed": None, "context": None})
        rows.append(row)
    return rows


def cmd_status(a):
    root = a.root or default_root()
    ws = workspace_of(root)
    live = running_dispatches(root, a.exclude_pid)
    busy = busy_processes(a.busy_re)
    procs_ok = _PROCS["ok"]
    # A builder of THIS mentor directory carries the path of its lock folder in its role line, so one that
    # outlived its dispatcher can be told from any other headless claude on the machine.
    lock_dir = os.path.join(os.path.abspath(root), "locks")
    headless = [pid for pid, cmd in list_processes() if lock_dir in cmd and HEADLESS_RE.search(cmd)]
    orphans = orphan_runs(root, live) if headless else []
    others = other_dispatchers(live, a.exclude_pid) if not a.exclude_pid else []
    services = []
    for svc in (a.service or []):
        rc, out, _ = run(["systemctl", "--user", "is-active", svc], timeout=5)
        if out.strip() in ("active", "activating"):
            services.append(svc)
    q = Queue(root)
    try:
        if not a.line and a.queue == "on":
            q.sweep_shipped()
            q.render()
        open_n, open_days = q.open_summary()
    except Exception:
        open_n, open_days = 0, None
    try:
        on_main_n = q.on_main_count()
    except Exception:
        on_main_n = 0
    safe = not live and not busy and not services and procs_ok and not orphans and not others
    parts = []
    if live:
        parts.append("%d builder(s) running: %s" % (len(live), ", ".join("%s in %s for %s" % (r["name"], os.path.basename(r["tree"] or "?"), dur(r["seconds"])) for r in live)))
    if orphans:
        parts.append("%s ended without an exit code and a builder of this mentor directory is still alive: it may still be running" % ", ".join(orphans[:3]))
    if others:
        parts.append("%d conduct dispatcher process(es) of another mentor directory running" % len(others))
    if busy:
        parts.append("%d test or gate process(es) running" % len(busy))
    if not procs_ok:
        parts.append("the process list could not be read on this machine, so test runs were not looked for")
    if services:
        parts.append("service active: %s" % ", ".join(services))
    notes = (["oldest %d days" % open_days] if open_days else []) + (["%d already on main" % on_main_n] if on_main_n else [])
    who = owner()
    waiting = "%d decision(s) waiting on %s%s" % (open_n, who, " (%s)" % ", ".join(notes) if notes else "") if open_n else "no decisions waiting on %s" % who
    rows = recent_runs(root, 12 if not a.line else 1)
    last = ""
    for r in rows:
        if r["finished"]:
            last = " Last run: %s, builder said %s, review %s." % (r["slice"], r.get("verdict") or "?", r.get("review") or "not run")
            break
    line = "Conduct: %s; %s.%s" % ("nothing running, safe to shut down" if safe else "; ".join(parts) + ", NOT safe to shut down", waiting, last)
    if a.line:
        print(line)
        return 0

    L = ["# Conduct status", "", "%s at %s (at the start and end of every run). Do not edit by hand." % (OURS_MARK, now_iso()), "",
         "**Safe to shut down: %s**" % ("yes. No builder or reviewer of any mentor directory is running, and no test run on this machine." if safe else "NO."), ""]
    if not safe:
        for prt in parts:
            L.append("- " + prt)
        for pid, cmd in busy[:6]:
            L.append("  - pid %d: `%s`" % (pid, cmd.replace("`", "'")))
        L.append("")
    waiting_short = ("%d decision(s)%s. See `process/DECISIONS.md`." % (open_n, " (%s)" % ", ".join(notes) if notes else "")) if open_n else "nothing."
    L += ["**Waiting on %s:** %s" % (who, waiting_short), "", "## Trees", ""]
    trees = {}
    for path in sorted(glob.glob(os.path.join(root, "locks", "*.lock"))):
        ln = read_text(path).strip().splitlines()
        kv = lock_fields(ln[0]) if ln else {}
        if kv.get("tree") and os.path.isdir(kv["tree"]):
            trees[kv["tree"]] = kv
    if trees:
        L += ["| tree | branch | tip | state |", "|---|---|---|---|"]
        for tree in sorted(trees):
            rc, br = git(tree, "symbolic-ref", "-q", "--short", "HEAD", timeout=5)
            rc2, tip = git(tree, "rev-parse", "--short=8", "HEAD", timeout=5)
            holder = next((r for r in live if r["tree"] == tree), None)
            state = "BUSY: %s for %s" % (holder["name"], dur(holder["seconds"])) if holder else "free"
            L.append("| %s | %s | %s | %s |" % (os.path.basename(tree), br if rc == 0 and br else "(detached)", tip if rc2 == 0 else "?", state))
    else:
        L.append("No tree has been dispatched into yet.")
    L += ["", "## Last %d runs" % len(rows), "", "| run | tree | exit | builder said | review | flags | cost | time | context at end |", "|---|---|---|---|---|---|---|---|---|"]
    for r in rows:
        L.append("| %s | %s | %s | %s | %s | %s | %s | %s | %s |" % (
            r["run"], r["lane"] or "", r["exit"] if r["finished"] else "running", r.get("verdict") or "", r.get("review") or "",
            "" if r.get("flags") is None else r["flags"], money(r["cost"]) if r.get("cost") is not None else "", dur(r["seconds"]) if r.get("seconds") else "",
            (k(r["context"]) + (" (resumed)" if r.get("resumed") else "")) if r.get("context") else ""))
    # the week, from the guard log and the summaries
    cutoff = (datetime.datetime.now().astimezone() - datetime.timedelta(days=7)).isoformat()
    guard = []
    for x in read_text(os.path.join(root, "guard.jsonl")).splitlines():
        try:
            g = json.loads(x)
        except ValueError:
            continue
        if isinstance(g, dict) and (g.get("ts") or "") >= cutoff:
            guard.append(g)
    refused = sum(1 for g in guard if g.get("action") == "refused")
    overrides = sum(1 for g in guard if g.get("action") == "override")
    L += ["", "## Last 7 days", "", "- Resumes refused for size: %d. Overrides with `--resume-anyway`: %d." % (refused, overrides)]
    week = []
    try:
        cut_name = (datetime.datetime.now() - datetime.timedelta(days=7)).strftime("%Y%m%d-%H%M%S")
        for name in sorted(os.listdir(os.path.join(root, "runs")), reverse=True):
            if name[:15] < cut_name:
                break
            s = read_json(os.path.join(root, "runs", name, "summary.json"))
            if isinstance(s, dict):
                week.append(s)
    except OSError:
        pass
    if week:
        verdicts = {}
        for s in week:
            v = (s.get("review") or {}).get("verdict") or "none"
            verdicts[v] = verdicts.get(v, 0) + 1
        cost = sum(s.get("cost_run") or 0 for s in week) + sum(((s.get("review") or {}).get("cost") or 0) for s in week)
        L.append("- Runs: %d. Reviews: %s." % (len(week), ", ".join("%s %d" % (v, n) for v, n in sorted(verdicts.items()))))
        L.append("- Cost at list price, builders plus reviewers: %s." % money(cost))
    try:
        write_ours(os.path.join(ws, "STATUS.md"), "\n".join(L) + "\n")
    except OSError as e:
        sys.stderr.write("status: could not write STATUS.md: %s\n" % e)
        return 1
    if not a.quiet:
        print(line)
    return 0


# ───────────────────────────── main ─────────────────────────────

def main(argv=None):
    ap = argparse.ArgumentParser(prog="loop.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--owner", default="", help="who answers the builder's questions (the config's OWNER)")
    common.add_argument("--main", default="", help="the main branch, when it is not origin's default (the config's MAIN_BRANCH)")

    p = sub.add_parser("prerun", parents=[common])
    p.add_argument("--run-dir", required=True)
    p.add_argument("--tree", required=True)
    p.set_defaults(fn=cmd_prerun)

    p = sub.add_parser("lean-settings", parents=[common])
    p.add_argument("--out", required=True)
    p.add_argument("--exclude", action="append")
    p.add_argument("--no-hooks", action="store_true")
    p.add_argument("--keep-plugins", action="store_true")
    p.set_defaults(fn=cmd_lean_settings)

    p = sub.add_parser("resume-check", parents=[common])
    p.add_argument("--session", required=True)
    p.add_argument("--max", type=int, default=400000)
    p.add_argument("--name", default="")
    p.add_argument("--root")
    p.add_argument("--override", action="store_true")
    p.set_defaults(fn=cmd_resume_check)

    p = sub.add_parser("postrun", parents=[common])
    p.add_argument("--run-dir", required=True)
    p.add_argument("--tree", required=True)
    p.add_argument("--name", required=True)
    p.add_argument("--exit", default="0")
    p.add_argument("--root")
    p.add_argument("--resumed", default="")
    p.add_argument("--review", choices=("on", "off", "skip"), default="on")
    p.add_argument("--review-model", default="sonnet")
    p.add_argument("--review-timeout", type=int, default=600)
    p.add_argument("--review-max-usd", default="3")
    p.add_argument("--resume-max", type=int, default=400000)
    p.add_argument("--queue", choices=("on", "off"), default="on")
    p.add_argument("--exclude", action="append")
    p.add_argument("--withheld", default="", help="the key dispatch.sh kept from the builder, if any")
    p.add_argument("--config", default="", help="the config file, for messages")
    p.set_defaults(fn=cmd_postrun)

    p = sub.add_parser("status", parents=[common])
    p.add_argument("--root")
    p.add_argument("--line", action="store_true", help="print one line and write nothing")
    p.add_argument("--quiet", action="store_true")
    p.add_argument("--exclude-pid")
    p.add_argument("--queue", choices=("on", "off"), default="on")
    p.add_argument("--service", action="append")
    p.add_argument("--busy-re", default="", help="what counts as a running test or gate (the config's BUSY_RE)")
    p.set_defaults(fn=cmd_status)

    p = sub.add_parser("decisions", parents=[common])
    p.add_argument("action", choices=("list", "add", "close", "drop"))
    p.add_argument("words", nargs="*")
    p.add_argument("--root")
    p.add_argument("--all", action="store_true")
    p.add_argument("--slice")
    p.add_argument("--by")
    p.set_defaults(fn=cmd_decisions)

    p = sub.add_parser("main-ref", parents=[common])
    p.add_argument("--tree", required=True)
    p.set_defaults(fn=lambda a: print(main_ref(a.tree)[0] or "") or 0)

    a = ap.parse_args(argv)
    OPT["owner"], OPT["main"] = a.owner or "", a.main or ""
    OPT["decide_cmd"] = "bash \"%s\"" % os.path.join(os.path.dirname(os.path.abspath(__file__)), "decide.sh")
    return a.fn(a)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
