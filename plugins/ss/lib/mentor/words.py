#!/usr/bin/env python3
"""The owner's words file of a mentor directory. Added in v7.22.0.

WHY. A mentor session is long. When Claude Code summarizes it, the owner's rulings survive as
one-line labels and the reasons behind them are lost. In the pilot, a mentor asked about six of its
owner's rulings after a compaction named them and could not say why they were made. With the owner's
own longer messages loaded word for word, it gave all six with their dates and reasons.

WHAT IT DOES
  1. Reads this mentor directory's conversation files and the prompt history of Claude Code.
  2. Keeps an append-only archive of every message the owner typed here
     (.specswarm/mentor/archive/messages.jsonl). The archive only ever gains, so the words survive
     when Claude Code deletes an old conversation file (it does after 30 days by default).
  3. Renders the longer messages, word for word and dated, oldest first, into
     .specswarm/mentor/owner-words.md. The mentor directory's CLAUDE.md imports that file, so the
     mentor holds it at every start and gets it back after every compaction.

No model is involved anywhere. Nothing is rewritten or summarized. A message is kept whole or left
out whole.

Subcommands
  build    update the archive and the words file (run by the plugin's hooks; safe by hand)
  health   one line on the state of all this (what the session-start hook prints)
  link     put the block that loads the words file into the mentor directory's CLAUDE.md
  unlink   take that block out again
"""
import argparse
import datetime
import fcntl
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import time

DEFAULT_MIN_CHARS = 500
DEFAULT_MAX_TOKENS = 40000
CHARS_PER_TOKEN = 3.1            # a rough measure, good enough for a budget
MARK_OPEN = "<!-- specswarm:owner-words (added by /ss:mentor-init. Remove this whole block to stop loading the file.) -->"
MARK_CLOSE = "<!-- /specswarm:owner-words -->"
MARK_RE = re.compile(r"<!-- specswarm:owner-words\b.*?<!-- /specswarm:owner-words -->\n?", re.S)
WORDS_REL = ".specswarm/mentor/owner-words.md"

# Text that arrives in a "user" slot but that the owner did not type: command echoes, harness
# reminders, task notices, interrupt markers, shell-mode input, hook output, a summary of an
# earlier conversation.
NOISE = re.compile(
    r"^\s*(<command-name>|<command-message>|<local-command|<system-reminder>|<task-notification>|"
    r"\[Request interrupted|\[SYSTEM NOTIFICATION|<bash-|Caveat:|<user-prompt-submit-hook>|"
    r"This session is being continued from a previous conversation)"
)
REMINDER = re.compile(r"<system-reminder>.*?</system-reminder>", re.S)

# Things that look like credentials are masked in the rendered file. (The archive keeps the
# original text, as the conversation files themselves do.) This catches common shapes only: it is
# a seat belt, not a guarantee.
SECRET = re.compile(
    r"(sk-[A-Za-z0-9_\-]{20,}|sk_live_[A-Za-z0-9]{16,}|rk_live_[A-Za-z0-9]{16,}|whsec_[A-Za-z0-9]{16,}|"
    r"ghp_[A-Za-z0-9]{30,}|gho_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|AKIA[0-9A-Z]{16}|"
    r"xox[baprs]-[A-Za-z0-9\-]{10,}|AIza[0-9A-Za-z_\-]{30,}|"
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----|-----BEGIN [A-Z ]*PRIVATE KEY-----)",
    re.S,
)


# ───────────────────────────── paths ─────────────────────────────

class Place:
    """Where everything lives for one mentor directory."""

    def __init__(self, root):
        self.given = os.path.abspath(root)
        self.root = os.path.realpath(root)
        self.mdir = os.path.join(self.root, ".specswarm", "mentor")
        self.archive_dir = os.path.join(self.mdir, "archive")
        self.archive = os.path.join(self.archive_dir, "messages.jsonl")
        self.state = os.path.join(self.archive_dir, "state.json")
        self.lock = os.path.join(self.archive_dir, ".lock")
        self.words = os.path.join(self.root, WORDS_REL)
        self.info = os.path.join(self.mdir, "build.json")
        self.claude_md = os.path.join(self.root, "CLAUDE.md")
        home = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.path.expanduser("~"), ".claude")
        self.claude_home = home
        self.history = os.path.join(home, "history.jsonl")
        # Claude Code names a project's folder after its path, with every character that is not a
        # letter or a digit turned into a dash. The path may be the one that was typed or the real one.
        # A folder opened through a symlink has a third name: the one the shell holds in $PWD
        # (the system call for "where am I" only ever gives the real one).
        self.paths = []
        typed = os.environ.get("PWD") or ""
        if not (typed.startswith(os.sep) and os.path.realpath(typed) == self.root):
            typed = self.root
        for p in (self.root, self.given, os.path.normpath(typed)):
            if p not in self.paths:
                self.paths.append(p)
        # Claude Code's own state file: beside ~/.claude by default, inside the config folder when one is set
        self.claude_json = os.path.join(home if os.environ.get("CLAUDE_CONFIG_DIR") else os.path.expanduser("~"), ".claude.json")
        self.project_dirs = [os.path.join(home, "projects", re.sub(r"[^A-Za-z0-9]", "-", p)) for p in self.paths]


def load_json(path, default):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return default


def write_atomic(path, text):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(text)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)


def owner_name(name):
    return (name or "").strip() or "the owner"


def possessive(name):
    return name + ("'" if name.endswith("s") else "'s")


def local_stamp(iso):
    try:
        dt = datetime.datetime.fromisoformat(iso.replace("Z", "+00:00")).astimezone()
        return dt.strftime("%Y-%m-%d %H:%M")
    except ValueError:
        return iso[:16].replace("T", " ")


def iso_from_ms(ms):
    return datetime.datetime.fromtimestamp(ms / 1000, tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def key_of(ts, text):
    return hashlib.sha1((ts + "\n" + text).encode("utf-8", "replace")).hexdigest()


# ───────────────────────────── reading the sources ─────────────────────────────

def complete_lines(path, offset):
    """Yield (line_bytes, new_offset) for each complete line after offset."""
    with open(path, "rb") as fh:
        fh.seek(offset)
        while True:
            line = fh.readline()
            if not line or not line.endswith(b"\n"):
                return  # end of file, or a line still being written
            offset += len(line)
            yield line, offset


def clean(text):
    """The owner's text without the harness reminders that can ride along in the same block."""
    return REMINDER.sub("", text or "").strip()


def typed_by_a_person(o):
    """False for a turn that a program sent: a headless run started in this folder (`claude -p`, an
    SDK), or a notice the harness wrote into the conversation. Newer versions of Claude Code say where
    a turn came from; a record without those fields is taken as typed, and NOISE sorts out the rest."""
    if str(o.get("entrypoint") or "").startswith("sdk"):
        return False
    if o.get("promptSource") in ("sdk", "system"):
        return False
    origin = o.get("turnOrigin")
    return origin is None or origin == "human"


def scan_transcript(path, start, found):
    """Collect what the owner typed from one conversation file. Returns the new offset."""
    offset = start
    sid_fallback = os.path.basename(path)[:-6]
    for line, offset in complete_lines(path, start):
        if b'"user"' not in line:
            continue
        try:
            o = json.loads(line)
        except Exception:
            continue
        if not isinstance(o, dict) or o.get("type") != "user" or o.get("isSidechain") or o.get("isMeta") or o.get("isCompactSummary"):
            continue
        if not typed_by_a_person(o):
            continue
        ts = o.get("timestamp")
        if not isinstance(ts, str) or not ts:
            continue
        content = (o.get("message") or {}).get("content")
        if isinstance(content, str):
            texts = [content]
        elif isinstance(content, list):
            texts = [b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text"]
        else:
            texts = []
        for text in texts:
            if not isinstance(text, str) or NOISE.match(text):
                continue
            text = clean(text)
            if text and not NOISE.match(text):
                found.append({"ts": ts, "text": text, "source": "conversation", "sid": o.get("sessionId") or sid_fallback})
    return offset


def scan_history(place, start, sids_on_disk, found):
    """Collect typed prompts from the prompt history for sessions whose conversation file is gone."""
    offset = start
    if not os.path.exists(place.history):
        return offset
    for line, offset in complete_lines(place.history, start):
        try:
            o = json.loads(line)
        except Exception:
            continue
        if not isinstance(o, dict) or o.get("project") not in place.paths:
            continue
        sid = o.get("sessionId")
        if sid and sid in sids_on_disk:
            continue  # the conversation file is the fuller source for that session
        text = o.get("display") or ""
        ms = o.get("timestamp")
        if not isinstance(text, str) or not text.strip() or not isinstance(ms, (int, float)) or NOISE.match(text):
            continue
        found.append({"ts": iso_from_ms(ms), "text": text.strip(), "source": "history", "sid": sid})
    return offset


# ───────────────────────────── the words file ─────────────────────────────

def choose(messages, min_chars, max_tokens):
    """The messages that go into the words file: the longer ones, newest first until the budget is
    full. A message is taken whole or not at all. Returns (chosen oldest first, left out)."""
    long_ones = [m for m in messages if len(m["text"]) >= min_chars]
    if not max_tokens or max_tokens <= 0:
        return long_ones, []
    budget = int(max_tokens * CHARS_PER_TOKEN)
    chosen, left = [], []
    for m in reversed(long_ones):
        cost = len(m["text"]) + 24
        if cost <= budget:
            budget -= cost
            chosen.append(m)
        else:
            left.append(m)
    chosen.reverse()
    left.reverse()
    return chosen, left


def render(place, messages, owner, min_chars, max_tokens):
    chosen, left = choose(messages, min_chars, max_tokens)
    who = owner_name(owner)
    masked = 0
    parts = [
        "# What %s has typed to you" % who,
        "",
        "These are %s longer messages to the mentor in this folder (%d characters or more), word for word, oldest "
        "first, each with its date and time. Your own replies are not included. They hold the reasons behind the "
        "rulings. When a question is new, look here for what was already said before you propose an answer. When "
        "you brief a builder, carry the reason, not only the rule." % (possessive(who), min_chars),
    ]
    if left:
        parts += [
            "",
            "%d longer message(s) did not fit the budget of about %dK tokens and are NOT shown here (the oldest, and "
            "any single message larger than what was left). They are in `%s`, one JSON object per line with `ts` "
            "and `text`: search that file when you need something older. `WORDS_MAX_TOKENS` in "
            "`.specswarm/conduct/config` sets the budget." % (len(left), max_tokens // 1000, os.path.relpath(place.archive, place.root)),
        ]
    parts += ["", "<owner_messages>"]
    for m in chosen:
        text, n = SECRET.subn("[masked: looked like a credential]", m["text"])
        masked += n
        parts.append("[%s] %s\n" % (local_stamp(m["ts"]), text.strip()))
    parts.append("</owner_messages>")
    return "\n".join(parts) + "\n", chosen, left, masked


def cmd_build(a):
    place = Place(a.root)
    os.makedirs(place.archive_dir, exist_ok=True)
    lock = open(place.lock, "w")
    fcntl.flock(lock, fcntl.LOCK_EX)   # two hooks, or two sessions, may run at the same moment
    started = time.time()

    state = {} if a.full else load_json(place.state, {})
    if not isinstance(state, dict):
        state = {}
    tstate = state.get("conversations", {}) if isinstance(state.get("conversations"), dict) else {}
    transcripts = []
    for d in place.project_dirs:
        for p in sorted(glob.glob(os.path.join(d, "*.jsonl"))):
            if p not in transcripts:
                transcripts.append(p)
    sids_on_disk = {os.path.basename(p)[:-6] for p in transcripts}

    found = []
    for path in transcripts:
        try:
            size = os.path.getsize(path)
            saved = (tstate.get(path) or {}).get("offset", 0)
            if not isinstance(saved, int) or saved > size:
                saved = 0  # the file was replaced or cut short: read it again
            tstate[path] = {"offset": scan_transcript(path, saved, found), "size": size}
        except OSError:
            continue

    hsaved = state.get("history_offset", 0)
    try:
        if not isinstance(hsaved, int) or (os.path.exists(place.history) and hsaved > os.path.getsize(place.history)):
            hsaved = 0
        history_offset = scan_history(place, hsaved, sids_on_disk, found)
    except OSError:
        history_offset = hsaved

    # Merge into the archive. It is append-only: a message is added once and never removed.
    archive = {}
    if os.path.exists(place.archive):
        with open(place.archive, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    m = json.loads(line)
                    if isinstance(m.get("text"), str) and isinstance(m.get("ts"), str):
                        archive[m["key"]] = m
                except Exception:
                    continue
    added = 0
    if found:
        with open(place.archive, "a", encoding="utf-8") as fh:
            for m in found:
                k = key_of(m["ts"], m["text"])
                if k in archive:
                    continue
                m["key"] = k
                archive[k] = m
                fh.write(json.dumps(m, ensure_ascii=False) + "\n")
                added += 1
            fh.flush()
            os.fsync(fh.fileno())
    write_atomic(place.state, json.dumps({"conversations": tstate, "history_offset": history_offset}, indent=1))

    messages = sorted(archive.values(), key=lambda m: m["ts"])
    text, chosen, left, masked = render(place, messages, a.owner, a.min_chars, a.max_tokens)
    old = ""
    try:
        with open(place.words, encoding="utf-8") as fh:
            old = fh.read()
    except OSError:
        pass
    if text != old:
        write_atomic(place.words, text)
    info = {
        "built_at": datetime.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M"),
        "built_at_epoch": int(time.time()),
        "seconds": round(time.time() - started, 2),
        "archive_messages": len(messages),
        "added_this_run": added,
        "newest_message": local_stamp(messages[-1]["ts"]) if messages else None,
        "conversation_files": len(transcripts),
        "min_chars": a.min_chars,
        "max_tokens": a.max_tokens,
        "words_messages": len(chosen),
        "words_left_out": len(left),
        "words_chars": len(text),
        "words_tokens_estimate": int(len(text) / CHARS_PER_TOKEN),
        "masked_credentials": masked,
        "owner": owner_name(a.owner),
    }
    write_atomic(place.info, json.dumps(info, indent=1) + "\n")
    if not a.quiet:
        print(json.dumps(info, indent=1))
    return 0


# ───────────────────────────── CLAUDE.md ─────────────────────────────

def block_text(owner):
    who = owner_name(owner)
    return "\n".join([
        MARK_OPEN,
        "This part is for the mentor session that runs in this folder. If your working directory is a tree below "
        "this folder, you are a builder: nothing here is for you. Follow your brief.",
        "",
        "Mentor: below is %s own side of your conversations, word for word. The SpecSwarm plugin rebuilds the file "
        "after every turn and just before every compaction, so it stays with you when the conversation is "
        "summarized. It holds the reasons behind the rulings. When a question is new, check what was already said "
        "there before you propose an answer. When you brief a builder, carry the reason, not only the rule." % possessive(who),
        "",
        "@" + WORDS_REL,
        MARK_CLOSE,
        "",
    ])


def git(root, *args):
    try:
        p = subprocess.run(["git", "-C", root] + list(args), capture_output=True, text=True, timeout=10)
        return p.returncode, p.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return 127, ""


def cmd_link(a):
    place = Place(a.root)
    if a.builder and os.path.realpath(a.builder) == place.root:
        sys.stderr.write("owner's words: the mentor directory is also the builder tree, so its CLAUDE.md is the builders' own and the "
                         "words would load into every builder. Nothing was changed. Keep the builder repo in a folder below the mentor directory.\n")
        return 2
    os.makedirs(place.mdir, exist_ok=True)
    if not os.path.exists(place.words):
        write_atomic(place.words, "# What %s has typed to you\n\nNothing long enough yet.\n" % owner_name(a.owner))
    existing = ""
    if os.path.exists(place.claude_md):
        with open(place.claude_md, encoding="utf-8", errors="replace") as fh:
            existing = fh.read()
    if MARK_RE.search(existing):
        print("CLAUDE.md already loads the words file")
    elif existing:
        write_atomic(place.claude_md, existing.rstrip("\n") + "\n\n" + block_text(a.owner))
        print("added the block that loads the words file to the end of the existing CLAUDE.md (nothing else in it was changed)")
    else:
        write_atomic(place.claude_md, "# %s (mentor directory)\n\n" % os.path.basename(place.root) + block_text(a.owner))
        print("created CLAUDE.md with the block that loads the words file")
    # the words hold everything the owner typed: they must not be committed by accident
    rc, top = git(place.root, "rev-parse", "--show-toplevel")
    if rc == 0 and top:
        rc, _ = git(place.root, "check-ignore", "-q", WORDS_REL)
        if rc != 0:
            gi = os.path.join(place.root, ".gitignore")
            old = ""
            if os.path.exists(gi):
                with open(gi, encoding="utf-8", errors="replace") as fh:
                    old = fh.read()
            write_atomic(gi, (old.rstrip("\n") + "\n" if old else "") + "# the owner's own messages to the mentor (SpecSwarm): never commit them\n.specswarm/mentor/\n")
            print("this folder is inside a git repository: added .specswarm/mentor/ to .gitignore so the words are not committed")
    return 0


def cmd_unlink(a):
    place = Place(a.root)
    if not os.path.exists(place.claude_md):
        print("there is no CLAUDE.md here")
        return 0
    with open(place.claude_md, encoding="utf-8", errors="replace") as fh:
        existing = fh.read()
    if not MARK_RE.search(existing):
        print("CLAUDE.md does not load the words file")
        return 0
    write_atomic(place.claude_md, MARK_RE.sub("", existing).rstrip("\n") + "\n")
    print("removed the block from CLAUDE.md. The words file and the archive are still in .specswarm/mentor/")
    return 0


# ───────────────────────────── health ─────────────────────────────

def last_context_tokens(path):
    """How much conversation the next turn of this session would carry, or None."""
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as fh:
            if size > 4_000_000:
                fh.seek(size - 4_000_000)
                fh.readline()
            data = fh.read()
    except OSError:
        return None
    for raw in reversed(data.splitlines()):
        if b'"usage"' not in raw or b'"assistant"' not in raw:
            continue
        try:
            o = json.loads(raw)
        except ValueError:
            continue
        if not isinstance(o, dict) or o.get("type") != "assistant" or o.get("isSidechain"):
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
    return None


def kilo(n):
    return "%dK" % round(n / 1000.0)


def cmd_health(a):
    place = Place(a.root)
    who = owner_name(a.owner)
    info = load_json(place.info, {})
    if not isinstance(info, dict):
        info = {}
    bad = []
    n, left, tok = info.get("words_messages"), info.get("words_left_out") or 0, info.get("words_tokens_estimate") or 0
    if not os.path.exists(place.words) or n is None:
        words = "%s words: no words file yet" % possessive(who)
        bad.append("the words file has not been built (the plugin's hooks build it; `/ss:mentor-init` sets it up)")
    elif n == 0:
        words = "%s words: nothing long enough yet (messages of %s characters or more are kept)" % (possessive(who), info.get("min_chars", DEFAULT_MIN_CHARS))
    else:
        words = "%s words: %d message(s), about %s tokens" % (possessive(who), n, kilo(tok))
        if left:
            words += "; %d more did not fit the budget and are in the archive" % left
    existing = ""
    try:
        with open(place.claude_md, encoding="utf-8", errors="replace") as fh:
            existing = fh.read()
    except OSError:
        pass
    block = MARK_RE.search(existing)
    if not block or ("@" + WORDS_REL) not in block.group(0):
        bad.append("CLAUDE.md here does not load the words file, so you do not have it (`/ss:mentor-init` adds the block)")
    # A builder must never receive the words. It does not by default: a session in a tree below
    # this folder does not follow a link to a file outside its own folder, and the dispatcher
    # keeps this CLAUDE.md out of builders. That changes if "external imports" were approved.
    cj = load_json(place.claude_json, {})
    try:
        leaks = [k for k, v in (cj.get("projects") or {}).items()
                 if isinstance(v, dict) and v.get("hasClaudeMdExternalIncludesApproved") and any(k.startswith(p + os.sep) for p in place.paths)]
    except AttributeError:
        leaks = []
    if leaks:
        bad.append("a tree below this folder is approved to load files from outside itself, so a session there receives the words file: %s" % ", ".join(sorted(leaks)[:3]))
    rc, top = git(place.root, "rev-parse", "--show-toplevel")
    if rc == 0 and top and os.path.exists(place.words):
        rc, _ = git(place.root, "check-ignore", "-q", WORDS_REL)
        if rc != 0:
            bad.append("this folder is inside a git repository and .specswarm/mentor/ is not ignored: the words could be committed and pushed")
    line = "Mentor memory: " + words + "."
    if a.transcript:
        ctx = last_context_tokens(a.transcript)
        if ctx and a.context_note and ctx > a.context_note:
            line += " This conversation now carries about %s tokens, and every turn reads all of them again." % kilo(ctx)
    if bad:
        line += " NEEDS A LOOK: " + "; ".join(bad) + ". Tell %s at the start of your next reply." % who
    print(line)
    return 1 if bad else 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="words.py", description="The owner's words file of a mentor directory.")
    sub = ap.add_subparsers(dest="cmd", required=True)
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--root", default=os.getcwd(), help="the mentor directory (default: here)")
    common.add_argument("--owner", default="", help="who the owner is (the config's OWNER)")

    p = sub.add_parser("build", parents=[common])
    p.add_argument("--min-chars", type=int, default=DEFAULT_MIN_CHARS, help="shortest message that goes into the words file")
    p.add_argument("--max-tokens", type=int, default=DEFAULT_MAX_TOKENS, help="budget of the words file in tokens, roughly (0 = no budget)")
    p.add_argument("--full", action="store_true", help="read every source again from its start")
    p.add_argument("--quiet", action="store_true", help="print nothing (used by hooks)")
    p.set_defaults(fn=cmd_build)

    p = sub.add_parser("health", parents=[common])
    p.add_argument("--line", action="store_true", help="accepted for symmetry: the report is always one line")
    p.add_argument("--transcript", default="", help="this session's conversation file, to say how large it has grown")
    p.add_argument("--context-note", type=int, default=400000, help="mention the conversation's size above this many tokens (0 = never)")
    p.set_defaults(fn=cmd_health)

    p = sub.add_parser("link", parents=[common])
    p.add_argument("--builder", default="", help="the builder tree, to refuse when it is this same folder")
    p.set_defaults(fn=cmd_link)

    p = sub.add_parser("unlink", parents=[common])
    p.set_defaults(fn=cmd_unlink)

    a = ap.parse_args(argv)
    return a.fn(a)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # a hook calls this: report and fail, never leave a half-written file
        sys.stderr.write("words.py failed: %r\n" % (exc,))
        sys.exit(1)
