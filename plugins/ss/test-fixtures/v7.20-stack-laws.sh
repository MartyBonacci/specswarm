#!/bin/bash
# v7.20.0 stack-law runner tests (lib/laws/run.sh)
#
# A stack law is a rule in the owner's words plus a check that fails when the
# rule is broken. These tests use SYNTHETIC repos (TypeScript-shaped, SQL,
# Python, Go) that share nothing with any real project.
#
# Behaviors under test:
#   [A] Reading .specswarm/laws.md: law blocks, and every malformed form is
#       refused with exit 2 (unknown field, braces in a glob, bad regex, …).
#       A typo must never turn a law into a silent no-op.
#   [B] Proof: a law with no planted mistake cannot be trusted; a law whose
#       pattern or file glob stops catching its planted mistake fails; a law
#       that flags its own correct example fails.
#   [C] Ledger: no ledger means every existing site is new; freeze records
#       them once; the ledger only shrinks (a fixed site demands `tighten`,
#       `tighten` never raises, a second freeze is refused).
#   [D] File selection: `**/` covers zero directories too, untracked files are
#       seen, ignored files are not, odd file names are attributed correctly.
#   [E] check: require (with and without `when`) and check: command.
#   [F] The runner works when vendored into the repo and called from anywhere.
#
# Run:  bash plugins/ss/test-fixtures/v7.20-stack-laws.sh
# Exit: 0 if all assertions pass, 1 otherwise.

set -u

PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNNER="${PLUGIN_DIR}/lib/laws/run.sh"

PASS=0
FAIL=0
ok()    { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad()   { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
has()   { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 — expected to find: $2
        in: $(printf '%s' "$1" | head -12)" ;; esac; }
hasnt() { case "$1" in *"$2"*) bad "$3 — must not contain: $2" ;; *) ok "$3" ;; esac; }
eq()    { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 — expected '$2', got '$1'"; fi; }

SCRATCH=$(mktemp -d)
trap 'rm -rf "$SCRATCH"' EXIT
export HOME="$SCRATCH/home"
mkdir -p "$HOME"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
TAB="$(printf '\t')"

REPO="$SCRATCH/shop"
LAWS="$REPO/.specswarm/laws"
run() { OUT=$(bash "$RUNNER" --root "$REPO" "$@" 2>&1); CODE=$?; }
commit() { git -C "$REPO" add -A && git -C "$REPO" -c user.name=t -c user.email=t@example.invalid commit -q -m "${1:-wip}"; }
put() { mkdir -p "$(dirname "$REPO/$1")"; printf '%s\n' "$2" > "$REPO/$1"; }

new_repo() {
  rm -rf "$REPO"
  mkdir -p "$REPO/.specswarm"
  git -C "$REPO" init -q
  put app/routes/a.ts 'const key = process.env.KEY'
  put app/routes/deep/b.ts 'const a = process.env.A
const b = process.env.B'
  put app/top.ts 'export const port = process.env.PORT'
  put app/lib/env.server.ts 'export const env = { key: process.env.KEY, port: process.env.PORT }'
  put app/routes/clean.ts 'import { env } from "../lib/env.server"'
  put docs/notes.md 'process.env is read in app/lib/env.server.ts only'
}
env_law() { # optional $1 replaces the pattern, $2 replaces the files line
  cat > "$REPO/.specswarm/laws.md" <<EOF
# Stack laws

## The environment is read in one place

> "Types come from one schema. Nothing reads the environment by hand."
> — the owner, 2026-01-01

\`\`\`law
id: env-in-one-place
check: forbid
files: ${2:-app/**/*.ts}
except: app/lib/env.server.ts
pattern: ${1:-process\\.env\\b}
\`\`\`
EOF
}
env_proof() {
  mkdir -p "$LAWS/env-in-one-place.proof/bad/app/routes" "$LAWS/env-in-one-place.proof/good/app/lib" "$LAWS/env-in-one-place.proof/good/app/routes"
  printf 'const k = process.env.SECRET\n' > "$LAWS/env-in-one-place.proof/bad/app/routes/planted.ts"
  printf 'export const env = process.env\n' > "$LAWS/env-in-one-place.proof/good/app/lib/env.server.ts"
  printf 'import { env } from "../lib/env.server"\n' > "$LAWS/env-in-one-place.proof/good/app/routes/fine.ts"
}

if bash -n "$RUNNER" 2>/dev/null; then ok "the runner parses"; else bad "syntax error in the runner"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[A] reading the laws file"
new_repo
env_law
env_proof
run list
eq "$CODE" "0" "list exits 0"
has "$OUT" "env-in-one-place${TAB}forbid${TAB}process\\.env\\b" "list shows the law, its check and its pattern verbatim"

rm "$REPO/.specswarm/laws.md"
run
eq "$CODE" "2" "no laws file: exit 2"
has "$OUT" "/ss:init" "…and says how to get one"
printf '# Stack laws\n\nNothing yet.\n' > "$REPO/.specswarm/laws.md"
run
eq "$CODE" "0" "a laws file with no law blocks: exit 0"
has "$OUT" "none defined" "…and says so"

malformed() { # $1 = law block body, $2 = expected message fragment, $3 = label
  printf '# Stack laws\n\n```law\n%s\n```\n' "$1" > "$REPO/.specswarm/laws.md"
  run
  if [ "$CODE" = "2" ]; then ok "$3: refused with exit 2"; else bad "$3: expected exit 2, got $CODE — $OUT"; fi
  has "$OUT" "$2" "…and the message names the problem"
}
malformed 'id: x
check: forbid
files: app/**/*.ts
pattren: foo' 'unknown field "pattren"' "a misspelled field"
malformed 'id: x
check: forbid
files: app/**/*.{ts,tsx}
pattern: foo' 'uses braces' "braces in a glob"
malformed 'id: x
check: forbid
files: app/**/*.ts
pattern: foo(' 'not a valid extended regular expression' "a broken regular expression"
malformed 'id: x
files: app/**/*.ts
pattern: foo' 'needs "check"' "a law with no check"
malformed 'id: x
check: sometimes
files: app/**/*.ts
pattern: foo' 'must be forbid, require or command' "an unknown check"
malformed 'id: x
check: forbid
pattern: foo' 'needs "files"' "a pattern law with no files"
malformed 'id: x
check: forbid
files: app/**/*.ts' 'needs "pattern"' "a pattern law with no pattern"
malformed 'check: forbid
files: app/**/*.ts
pattern: foo' 'has no id' "a law with no id"
malformed 'id: Bad Id
check: forbid
files: app/**/*.ts
pattern: foo' 'lowercase letters, digits and hyphens' "an id with capitals and spaces"
malformed 'id: x
check: forbid
files: /etc/**
pattern: foo' 'relative to the repository root' "an absolute glob"
malformed 'id: x
check: forbid
files: ../other/**
pattern: foo' 'stay inside the repository' "a glob that leaves the repo"
malformed 'id: x
check: command
command: true
when: foo' 'only "check: require" uses' "a field that the check does not use"
malformed 'id: x
check: forbid
files: app/**/*.ts
pattern: foo
pattern: bar' 'has "pattern" twice' "a field given twice"
printf '# Stack laws\n\n```law\nid: x\ncheck: forbid\nfiles: a/**\npattern: foo\n```\n\n```law\nid: x\ncheck: forbid\nfiles: b/**\npattern: bar\n```\n' > "$REPO/.specswarm/laws.md"
run
eq "$CODE" "2" "two laws with the same id: exit 2"
has "$OUT" "defined twice" "…and the message names the problem"
printf '# Stack laws\n\n```law\nid: x\ncheck: forbid\nfiles: a/**\npattern: foo\n' > "$REPO/.specswarm/laws.md"
run
eq "$CODE" "2" "a law block that is never closed: exit 2"
has "$OUT" "never closed" "…and the message names the problem"
OUT=$(bash "$RUNNER" --root 2>&1); CODE=$?
eq "$CODE" "2" "--root with no directory: exit 2, no hang"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[B] a law must prove itself"
new_repo
env_law
run
eq "$CODE" "1" "a law with no planted mistake fails the check"
has "$OUT" "FAIL  env-in-one-place  has no planted mistake" "…and says what to add"
env_proof
run prove
eq "$CODE" "0" "with a planted mistake and a correct example, the proof passes"
has "$OUT" "ok    env-in-one-place  catches its planted mistake" "…and says so"

env_law 'process\.environment\b'
run
eq "$CODE" "1" "a pattern edited so that it matches nothing: the check FAILS"
has "$OUT" "does not catch its own planted mistake: bad/app/routes/planted.ts" "…naming the planted file it missed"
hasnt "$OUT" "holds everywhere" "…instead of reporting that the law holds"

env_law 'process\.env\b' 'app/lib/**/*.ts'
run
eq "$CODE" "1" "a file glob edited so that it no longer covers the code: the check FAILS"
has "$OUT" "does not catch its own planted mistake" "…for the same reason"

cat > "$REPO/.specswarm/laws.md" <<'EOF'
```law
id: env-in-one-place
check: forbid
files: app/**/*.ts
pattern: process\.env\b
```
EOF
run
eq "$CODE" "1" "an exception removed so the law flags its own correct example: the check FAILS"
has "$OUT" "flags its own correct example: good/app/lib/env.server.ts" "…naming the example"

env_law
mkdir -p "$LAWS/env-in-one-place.proof/good/app/routes"
cp "$LAWS/env-in-one-place.proof/bad/app/routes/planted.ts" "$LAWS/env-in-one-place.proof/good/app/routes/planted.ts"
run prove
eq "$CODE" "1" "the same path under bad/ and good/ is refused"
has "$OUT" "same path under bad/ and good/" "…and says so"
rm "$LAWS/env-in-one-place.proof/good/app/routes/planted.ts"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[C] the ledger"
new_repo
env_law
env_proof
commit init
run
eq "$CODE" "1" "no ledger: every existing site is new"
has "$OUT" "4 new site(s) in 3 file(s)" "…counted (2 + 1 + 1, the excepted file left out)"
has "$OUT" "freeze env-in-one-place" "…with the command that records old sites"
hasnt "$OUT" "docs/notes.md" "a file outside the law's globs is not counted"
hasnt "$OUT" "app/lib/env.server.ts" "the excepted file is not counted"

run freeze env-in-one-place
eq "$CODE" "0" "freeze writes the first ledger"
has "$OUT" "4 old site(s) in 3 file(s)" "…and reports what it froze"
eq "$(cat "$LAWS/env-in-one-place.ledger")" "1${TAB}app/routes/a.ts
2${TAB}app/routes/deep/b.ts
1${TAB}app/top.ts" "the ledger lists each file with its count, sorted"
run
eq "$CODE" "0" "with the ledger, the check passes"
has "$OUT" "ok    env-in-one-place  4 old site(s) left in 3 file(s)" "…and shows what is left"

run freeze env-in-one-place
eq "$CODE" "1" "a second freeze is refused"
has "$OUT" "may only shrink" "…because a ledger may only shrink"

put app/routes/new.ts 'const n = process.env.NEW'
run
eq "$CODE" "1" "a new file that breaks the law fails the check"
has "$OUT" "+1  app/routes/new.ts" "…naming the file"
has "$OUT" "never raised" "…and saying the ledger is not the way out"
rm "$REPO/app/routes/new.ts"
put app/routes/a.ts 'const key = process.env.KEY
const more = process.env.MORE'
run
eq "$CODE" "1" "one more site in a file that is already in the ledger fails the check"
has "$OUT" "+1  app/routes/a.ts" "…showing only the surplus"
run tighten
has "$(cat "$LAWS/env-in-one-place.ledger")" "1${TAB}app/routes/a.ts" "tighten does not raise a number"
run
eq "$CODE" "1" "…so the check still fails after tighten"
put app/routes/a.ts 'const key = process.env.KEY'

put app/routes/deep/b.ts 'import { env } from "../../lib/env.server"
const b = process.env.B'
run
eq "$CODE" "1" "a fixed site fails the check until the ledger is lowered"
has "$OUT" "1 site(s) were fixed in 1 file(s)" "…saying how many were fixed"
has "$OUT" "tighten env-in-one-place" "…with the command that lowers it"
run tighten env-in-one-place
eq "$CODE" "0" "tighten lowers the ledger"
has "$OUT" "lowered from 4 to 3" "…and reports the change"
run
eq "$CODE" "0" "the check passes again"
has "$OUT" "3 old site(s) left in 3 file(s)" "…with the lower count"

git -C "$REPO" rm -q -f app/top.ts
run
eq "$CODE" "1" "a deleted file that was in the ledger counts as fixed"
run tighten
eq "$(grep -c 'app/top.ts' "$LAWS/env-in-one-place.ledger")" "0" "…and tighten removes its line"
put app/routes/a.ts 'import { env } from "../lib/env.server"'
put app/routes/deep/b.ts 'import { env } from "../../lib/env.server"'
run tighten
run
eq "$CODE" "0" "with every site converted the check passes"
has "$OUT" "ok    env-in-one-place  holds everywhere" "…and says the law holds everywhere"
eq "$(wc -c < "$LAWS/env-in-one-place.ledger" | tr -d ' ')" "0" "…with an empty ledger"

run count
eq "$OUT" "env-in-one-place${TAB}0${TAB}0" "count prints id, sites and files"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[D] which files a law covers"
new_repo
env_law
env_proof
commit init
run
has "$OUT" "+1  app/top.ts" "\`app/**/*.ts\` covers a file directly inside app/ (zero directories)"
has "$OUT" "+2  app/routes/deep/b.ts" "…and a file two directories down"
run freeze env-in-one-place
put app/routes/untracked.ts 'const u = process.env.U'
run
has "$OUT" "+1  app/routes/untracked.ts" "a new file is seen before it is added to git"
rm "$REPO/app/routes/untracked.ts"
printf 'generated/\n' > "$REPO/.gitignore"
put app/generated/out.ts 'const g = process.env.G'
run
eq "$CODE" "0" "a file git ignores is not checked"
put "app/routes/with space.ts" 'const s = process.env.S'
put "app/routes/odd:name.ts" 'const o = process.env.O
const p = process.env.P'
run
has "$OUT" "+1  app/routes/with space.ts" "a file name with a space is attributed correctly"
has "$OUT" "+2  app/routes/odd:name.ts" "a file name with a colon is attributed correctly"
rm "$REPO/app/routes/with space.ts" "$REPO/app/routes/odd:name.ts"
mkdir -p "$REPO/.specswarm/notes"
printf 'const x = process.env.X\n' > "$REPO/.specswarm/notes/example.ts"
run
eq "$CODE" "0" "nothing under .specswarm/ is ever checked (the planted mistakes live there)"

# Regression: git's own exclude pathspecs dropped EVERY file when the include
# glob had a longer fixed prefix than the exclude (migrations/*.sql with any
# exception elsewhere). The law then "held everywhere" while checking nothing.
new_repo
put migrations/001.sql 'drop table users;'
put migrations/keep/002.sql 'drop table keep;'
put zz/other.sql 'drop table other;'
put server/jobs/clean.py 'cursor.execute("drop table tmp")'
cat > "$REPO/.specswarm/laws.md" <<'EOF'
```law
id: no-drops
check: forbid
files: migrations/*.sql server/jobs/**/*.py
except: zz/other.sql server/jobs/allowed.py
pattern: drop table
```
EOF
mkdir -p "$LAWS/no-drops.proof/bad/migrations" "$LAWS/no-drops.proof/good/migrations"
printf 'drop table planted;\n' > "$LAWS/no-drops.proof/bad/migrations/900.sql"
printf 'create table fine (id int);\n' > "$LAWS/no-drops.proof/good/migrations/901.sql"
commit init
run
eq "$CODE" "1" "an include glob with a long fixed prefix still selects its files when exceptions lie elsewhere"
has "$OUT" "+1  migrations/001.sql" "…the file under the first include glob is checked"
has "$OUT" "+1  server/jobs/clean.py" "…and so is the file under the second include glob"
hasnt "$OUT" "migrations/keep/002.sql" "a single \`*\` does not reach into a subdirectory"
hasnt "$OUT" "zz/other.sql" "a file outside the include globs stays out"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[E] require and command checks"
new_repo
put migrations/001_users.sql '-- reviewed-by: dba
create table users (id int);'
put migrations/002_orders.sql 'create table orders (id int);'
put server/routes/public.py 'def health(): return "ok"'
put server/routes/admin.py '@app.post("/admin")
def admin(): pass'
put server/routes/billing.py '@require_auth
@app.post("/billing")
def billing(): pass'
cat > "$REPO/.specswarm/laws.md" <<'EOF'
# Stack laws

```law
id: migrations-reviewed
check: require
files: migrations/*.sql
pattern: ^-- reviewed-by:
```

```law
id: writes-need-auth
check: require
files: server/routes/**/*.py
when: @app\.(post|put|delete)\(
pattern: @require_auth
```
EOF
mkdir -p "$LAWS/migrations-reviewed.proof/bad/migrations" "$LAWS/migrations-reviewed.proof/good/migrations"
printf 'create table t (id int);\n' > "$LAWS/migrations-reviewed.proof/bad/migrations/900_bad.sql"
printf -- '-- reviewed-by: someone\ncreate table t (id int);\n' > "$LAWS/migrations-reviewed.proof/good/migrations/901_good.sql"
mkdir -p "$LAWS/writes-need-auth.proof/bad/server/routes" "$LAWS/writes-need-auth.proof/good/server/routes"
printf '@app.post("/x")\ndef x(): pass\n' > "$LAWS/writes-need-auth.proof/bad/server/routes/bad.py"
printf '@require_auth\n@app.post("/x")\ndef x(): pass\n' > "$LAWS/writes-need-auth.proof/good/server/routes/good.py"
printf 'def read_only(): pass\n' > "$LAWS/writes-need-auth.proof/good/server/routes/reader.py"
commit init
run prove
eq "$CODE" "0" "both require laws prove themselves"
run
eq "$CODE" "1" "require: files that lack the pattern are new sites"
has "$OUT" "+1  migrations/002_orders.sql" "require: the file without the marker is named"
hasnt "$OUT" "migrations/001_users.sql" "require: the file with the marker is not"
has "$OUT" "+1  server/routes/admin.py" "require + when: a writing route without the guard is named"
hasnt "$OUT" "server/routes/public.py" "require + when: a file the \`when\` does not match is left alone"
hasnt "$OUT" "server/routes/billing.py" "require + when: a guarded route passes"
run freeze migrations-reviewed
run freeze writes-need-auth
run
eq "$CODE" "0" "require laws pass once their old sites are frozen"
put migrations/003_new.sql 'create table n (id int);'
run migrations-reviewed
eq "$CODE" "1" "require: a new file without the marker fails"
has "$OUT" "+1  migrations/003_new.sql" "…and is named"
hasnt "$OUT" "writes-need-auth" "naming a law runs only that law"

new_repo
put cmd/main.go 'package main'
cat > "$REPO/tools-count.sh" <<'EOF'
#!/bin/sh
# a project's own checker: prints "<count><TAB><path>"
printf '3\tcmd/main.go\n'
printf '0\tcmd/clean.go\n'
EOF
cat > "$REPO/.specswarm/laws.md" <<'EOF'
```law
id: errors-are-wrapped
check: command
command: sh tools-count.sh
proof-command: test -f tools-count.sh
```
EOF
commit init
run
eq "$CODE" "1" "command: the sites the project's own checker reports are new"
has "$OUT" "+3  cmd/main.go" "command: counts and paths come through"
hasnt "$OUT" "cmd/clean.go" "command: a zero count is not a site"
run freeze errors-are-wrapped
run
eq "$CODE" "0" "command: passes once frozen"
has "$OUT" "3 old site(s) left in 1 file(s)" "…with the count"
rm "$REPO/tools-count.sh"
run
eq "$CODE" "1" "command: a proof-command that fails means the law cannot be trusted"
has "$OUT" "its proof-command failed" "…and says so"
printf '#!/bin/sh\nexit 3\n' > "$REPO/tools-count.sh"
run
eq "$CODE" "1" "command: a checker that fails is not read as 'no sites'"
has "$OUT" "its check could not run" "…and says so"
cat > "$REPO/.specswarm/laws.md" <<'EOF'
```law
id: errors-are-wrapped
check: command
command: sh tools-count.sh
```
EOF
run
eq "$CODE" "1" "command: no proof-command, no trust"
has "$OUT" "has no proof-command" "…and says what is missing"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[F] vendored into the repo"
new_repo
env_law
env_proof
mkdir -p "$LAWS"
cp "$RUNNER" "$LAWS/run.sh"
commit init
OUT=$(cd "$REPO/app/routes/deep" && bash ../../../.specswarm/laws/run.sh 2>&1); CODE=$?
eq "$CODE" "1" "the vendored runner finds the repo from a subdirectory"
has "$OUT" "4 new site(s) in 3 file(s)" "…and checks the whole repo, not the current directory"
OUT=$(cd "$SCRATCH" && bash "$LAWS/run.sh" freeze env-in-one-place 2>&1); CODE=$?
eq "$CODE" "0" "…and works when called from outside the repo"
OUT=$(cd "$REPO" && bash .specswarm/laws/run.sh 2>&1); CODE=$?
eq "$CODE" "0" "the vendored runner passes on the frozen repo"
OUT=$(cd "$REPO" && PATH="/usr/bin:/bin" bash .specswarm/laws/run.sh --help 2>&1)
has "$OUT" "run.sh freeze <id>" "--help prints the usage"
if grep -q 'CLAUDE_PLUGIN_ROOT\|plugins/ss' "$RUNNER"; then bad "the runner refers to the plugin, so it would not run without it"; else ok "the runner refers to nothing outside the repo"; fi

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[G] install and stamp (lib/laws/setup.sh)"
SETUP="${PLUGIN_DIR}/lib/laws/setup.sh"
setup() { OUT=$(bash "$SETUP" "$@" --root "$REPO" 2>&1); CODE=$?; }
PKG_V7='{"name":"shop","scripts":{"lint":"eslint ."},"dependencies":{"react-router":"^7.18.2","react":"19.2.6"},"devDependencies":{"vitest":"~3.1.0"}}'
PKG_V7_WIRED='{"name":"shop","scripts":{"lint":"eslint . && bash .specswarm/laws/run.sh"},"dependencies":{"react-router":"^7.18.2","react":"19.2.6"},"devDependencies":{"vitest":"~3.1.0"}}'
PKG_V8_WIRED='{"name":"shop","scripts":{"lint":"eslint . && bash .specswarm/laws/run.sh"},"dependencies":{"react-router":"^8.5.3","react":"19.2.7"},"devDependencies":{"vitest":"~3.1.0"}}'
if bash -n "$SETUP" 2>/dev/null; then ok "setup.sh parses"; else bad "syntax error in setup.sh"; fi
new_repo
put package.json "$PKG_V7"
commit init
setup check
eq "$CODE" "3" "check in a repo with no stack laws: exit 3"
eq "$OUT" "" "…and silent"
setup install
eq "$CODE" "0" "install exits 0"
has "$OUT" "installed  .specswarm/laws/run.sh" "install copies the runner in"
has "$OUT" "created    .specswarm/laws.md" "…and creates the laws file"
if cmp -s "$RUNNER" "$LAWS/run.sh"; then ok "the installed runner is the plugin's runner"; else bad "the installed runner differs from the plugin's"; fi
STAMP_TEXT=$(cat "$LAWS/.stamp")
has "$STAMP_TEXT" "specswarm $(jq -r .version "$PLUGIN_DIR/.claude-plugin/plugin.json")" "the stamp records the plugin version"
has "$STAMP_TEXT" "dep react-router 7" "the stamp records dependency majors"
has "$STAMP_TEXT" "dep vitest 3" "…dev dependencies too"
OUT=$(cd "$REPO" && bash .specswarm/laws/run.sh 2>&1); CODE=$?
eq "$CODE" "0" "the fresh install runs (no laws yet)"
setup install
has "$OUT" "current    .specswarm/laws/run.sh" "a second install changes nothing"
hasnt "$OUT" "created" "…and does not recreate the laws file"
setup check
eq "$CODE" "0" "right after install, nothing needs attention"
eq "$OUT" "" "…and check is silent"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[H] is the setup still current? (setup.sh check)"
{
  printf '\n## The environment is read in one place\n\n'
  printf '> "Nothing reads the environment by hand."\n> — the owner, 2026-01-01\n\n'
  printf '```law\nid: env-in-one-place\ncheck: forbid\nfiles: app/**/*.ts\nexcept: app/lib/env.server.ts\npattern: process\\.env\\b\n```\n'
} >> "$REPO/.specswarm/laws.md"
env_proof
BEFORE=$(git -C "$REPO" status --porcelain)
setup check
eq "$CODE" "1" "a law added after the stamp needs attention"
has "$OUT" "law env-in-one-place was added since the setup was stamped" "…named"
has "$OUT" "nothing runs the stack-law check" "…and a check that no gate runs is reported"
eq "$(git -C "$REPO" status --porcelain)" "$BEFORE" "check writes nothing"
setup check --line
has "$OUT" "Stack laws need a look (2 things):" "--line gives one line with the count"
has "$OUT" "Run /ss:init --laws." "…and the command that fixes it"
eq "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" "1" "…on exactly one line"
setup stamp
setup check
eq "$CODE" "1" "after stamping, the unwired check is still reported"
hasnt "$OUT" "was added" "…but the law is no longer new"
put package.json "$PKG_V7_WIRED"
setup check
eq "$CODE" "0" "once a script runs the check, the setup is current"
eq "$OUT" "" "…and check says nothing"

sed -i.bak 's/Nothing reads the environment by hand\./Environment variables should be centralised./' "$REPO/.specswarm/laws.md" && rm "$REPO/.specswarm/laws.md.bak"
setup check
eq "$CODE" "1" "rewording the owner's words is noticed"
has "$OUT" "the owner's words for law env-in-one-place changed since they were stamped" "…and reported as such"
sed -i.bak 's/Environment variables should be centralised\./Nothing reads the environment by hand./' "$REPO/.specswarm/laws.md" && rm "$REPO/.specswarm/laws.md.bak"
setup check
eq "$CODE" "0" "restoring the words clears it"
sed -i.bak 's|^except: app/lib/env.server.ts$|except: app/lib/env.server.ts app/legacy/**|' "$REPO/.specswarm/laws.md" && rm "$REPO/.specswarm/laws.md.bak"
setup check
has "$OUT" "the check for law env-in-one-place changed since it was stamped" "widening a law's exceptions is noticed"
setup stamp

printf '\n## One styling system\n\n> "I prefer that the project uses the same patterns throughout."\n> — the owner, 2026-01-02\n' >> "$REPO/.specswarm/laws.md"
setup check
has "$OUT" 'the law "One styling system" has no check yet' "a law stated without a check is reported"
printf '\n## No console output\n\n```law\nid: no-console\ncheck: forbid\nfiles: app/**/*.ts\npattern: console\\.log\n```\n' >> "$REPO/.specswarm/laws.md"
setup check
has "$OUT" "law no-console has a check but not the owner's words above it" "a check with no words above it is reported"
setup stamp
cp "$REPO/.specswarm/laws.md" "$SCRATCH/laws.full"
awk '/^## No console output/ {skip = 1} !skip {print}' "$SCRATCH/laws.full" > "$REPO/.specswarm/laws.md"
setup check
has "$OUT" "law no-console was removed since the setup was stamped" "a law removed after the stamp is reported"
setup stamp

put package.json "$PKG_V8_WIRED"
setup check
eq "$CODE" "1" "a dependency that moved a major version is noticed"
has "$OUT" "react-router went from 7 to 8 since the laws were written" "…named with both versions"
hasnt "$OUT" "react went from" "a patch bump is not reported"
setup stamp

printf '\n# a local tweak\n' >> "$LAWS/run.sh"
setup check
has "$OUT" "the check runner was edited since it was installed" "a hand-edited runner is reported"
setup install
has "$OUT" "it was NOT replaced" "install keeps a hand-edited runner"
if [ -f "$LAWS/run.sh.new" ]; then ok "…and puts the plugin's version beside it"; else bad "run.sh.new was not written"; fi
has "$(tail -1 "$LAWS/run.sh")" "a local tweak" "…leaving the edit in place"
rm "$LAWS/run.sh.new"
cp "$RUNNER" "$LAWS/run.sh"
setup stamp

# back to one complete law, so that the next checks start from "current"
cp "$REPO/.specswarm/laws.md" "$SCRATCH/laws.full"
awk '/^## One styling system/ {skip = 1} !skip {print}' "$SCRATCH/laws.full" > "$REPO/.specswarm/laws.md"
setup stamp
setup check
eq "$CODE" "0" "with the unfinished law removed and the setup stamped, it is current again"

# a later plugin release with a changed runner
NEWER="$SCRATCH/newer-plugin"
mkdir -p "$NEWER/lib/laws" "$NEWER/.claude-plugin"
cp "$RUNNER" "$SETUP" "$NEWER/lib/laws/"
printf '\n# improved in a later release\n' >> "$NEWER/lib/laws/run.sh"
printf '{\n  "name": "ss",\n  "version": "99.0.0"\n}\n' > "$NEWER/.claude-plugin/plugin.json"
OUT=$(bash "$NEWER/lib/laws/setup.sh" check --root "$REPO" 2>&1); CODE=$?
eq "$CODE" "1" "a plugin release with a changed runner makes the setup stale"
has "$OUT" "SpecSwarm 99.0.0 has a newer check runner than this repo" "…and says which release"
OUT=$(bash "$NEWER/lib/laws/setup.sh" install --root "$REPO" 2>&1)
has "$OUT" "updated    .specswarm/laws/run.sh" "install replaces a runner nobody edited"
has "$(tail -1 "$LAWS/run.sh")" "improved in a later release" "…with the newer one"
OUT=$(bash "$NEWER/lib/laws/setup.sh" check --root "$REPO" 2>&1); CODE=$?
eq "$CODE" "0" "…after which the setup is current for the newer plugin"
setup check
eq "$CODE" "0" "a teammate still on the older plugin is not told to go backwards"

# ═════════════════════════════════════════════════════════════════════════════
echo ""
echo "[I] session start (hooks/orientation-hook.sh)"
HOOK="${PLUGIN_DIR}/hooks/orientation-hook.sh"
hook() { OUT=$(cd "$REPO" && printf '{}' | bash "$HOOK" 2>&1); CODE=$?; }
new_repo
put package.json "$PKG_V7"
commit init
hook
eq "$OUT" '{"decision": "approve"}' "a repo with no stack laws: the hook says nothing"
setup install
hook
eq "$OUT" '{"decision": "approve"}' "a current setup: the hook says nothing"
{
  printf '\n## The environment is read in one place\n\n> "Nothing reads the environment by hand."\n\n'
  printf '```law\nid: env-in-one-place\ncheck: forbid\nfiles: app/**/*.ts\nexcept: app/lib/env.server.ts\npattern: process\\.env\\b\n```\n'
} >> "$REPO/.specswarm/laws.md"
commit laws
BEFORE=$(git -C "$REPO" status --porcelain)
hook
if printf '%s' "$OUT" | jq -e . >/dev/null 2>&1; then ok "a stale setup: the hook emits one valid JSON object"; else bad "hook output is not valid JSON: $OUT"; fi
has "$(printf '%s' "$OUT" | jq -r '.systemMessage')" "Stack laws need a look" "…with a line for the person"
has "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.additionalContext')" "/ss:init --laws" "…and the same line for the model, with the command to run"
eq "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.hookEventName')" "SessionStart" "…tagged as session-start context"
eq "$(git -C "$REPO" status --porcelain)" "$BEFORE" "the hook writes nothing into the repo"
printf '{"active": true, "feature_description": "checkout flow", "current_phase": "implement"}\n' > "$REPO/.specswarm/build-loop.state"
hook
MSG=$(printf '%s' "$OUT" | jq -r '.systemMessage')
has "$MSG" "checkout flow" "during a build the usual orientation line is still there"
has "$MSG" "Stack laws need a look" "…with the stack-law line after it"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
if [ "$FAIL" -eq 0 ]; then
  exit 0
else
  exit 1
fi
