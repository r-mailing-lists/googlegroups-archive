#!/usr/bin/env bash
# Tests for scripts/update.sh. Run with: bash scripts/update_test.sh
#
# The script is run for real, in a temporary git repository that is this one
# in small: four groups of one conversation each. Two stand-ins take the
# place of what the script reaches outside: the parser, and gg.py's "recent",
# which would ask Google. Nothing here uses the network.
#
# The script under test is copied into the temporary repository and run from
# there, because it works in the directory above itself. No git command and
# no update.sh is ever run on this repository.
#
#   UPDATE_SH  the script to test (default: the update.sh beside this file)
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

for tool in git jq python3; do
  command -v "$tool" >/dev/null || { echo "FAIL  $tool is needed and was not found; nothing was run"; exit 1; }
done

# What the caller has set must not reach the script, nor their git settings
# the temporary repository (a hook, a signing key).
unset RMAIL_PARSER PYTHON ALIASES LEFT_BEHIND RUN_ROOT IMAP_USERNAME IMAP_PASSWORD
unset FAIL_FETCH PARTIAL_FETCH SLOW_FETCH FAIL_MBOX FAIL_BUILD FAIL_ADDRESS FAIL_GIT STOP_ASKING_AFTER
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# Everything below is made in a temporary directory, which is deleted at the
# end. Without one the test stops here: an empty name would stand for the
# directory the test was run from. The path is taken as git gives it, since on
# a Mac the temporary directory is behind a link.
TMP="$(mktemp -d)" || TMP=""
if [ -n "$TMP" ] && [ -d "$TMP" ]; then
  TMP="$(cd "$TMP" && pwd -P)" || TMP=""
fi
if [ -z "$TMP" ] || [ ! -d "$TMP" ] || [ "$TMP" = "$(pwd -P)" ]; then
  echo "FAIL  no temporary directory could be made; nothing was run"
  exit 1
fi
trap 'rm -rf "$TMP"' EXIT
ROOT="$TMP/repo"
TOOLS="$TMP/tools"
mkdir -p "$ROOT/scripts" "$TOOLS"

fail=0
pass() { echo "PASS  $1"; }
bad()  { echo "FAIL  $1"; fail=1; }
# eq DESC GOT WANT
eq() { if [ "$2" = "$3" ]; then pass "$1"; else bad "$1: expected '$3' got '$2'"; fi; }

# --- the stand-ins ------------------------------------------------------------

# conversation THREAD DAY -> a stored conversation of one message.
conversation() {
  cat <<JSON
{
 "thread": "$1",
 "subject": "Hello",
 "messages_listed": 1,
 "last_activity": "2020-09-${2}T12:26:40Z",
 "messages": [
  {
   "id": "M1",
   "from": "Al",
   "author": "0123456789abcdef",
   "date": "2020-09-${2}T12:26:40Z",
   "subject": "Hello",
   "parts": [[1, "<div>Hi</div>"]]
  }
 ]
}
JSON
}
conversation T1 13 > "$TOOLS/T1.json"
conversation T2 14 > "$TOOLS/T2.json"

# The parser. It writes one message for each message of the group's mbox
# files, so what it writes follows what the group holds. A group named in
# FAIL_BUILD is left half written; one named in FAIL_ADDRESS gets a sender
# with a whole address, which only the parser's output then holds.
cat > "$TOOLS/rmail-parser" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = --version ]; then echo "rmail-parser 0.0.0"; exit 0; fi
[ "${1:-}" = parse ] || { echo "stand-in parser: unknown command ${1:-}" >&2; exit 2; }
shift
input="" output="" list=""
while [ $# -gt 0 ]; do
  case "$1" in
    --input) input=$2; shift 2 ;;
    --output) output=$2; shift 2 ;;
    --list) list=$2; shift 2 ;;
    --aliases) shift 2 ;;
    *) shift ;;
  esac
done
named() { case " $1 " in *" $list "*) return 0 ;; esac; return 1; }
if named "${FAIL_BUILD:-}"; then
  echo '{}' > "$output/partial.json"
  echo "stand-in parser: $list cannot be parsed" >&2
  exit 1
fi
n=$(cat "$input"/*.mbox | grep -c '^From ' || true)
name="Al"
if named "${FAIL_ADDRESS:-}"; then name="Al Smith <al.smith@example.org>"; fi
jq -n --arg list "$list" --arg name "$name" --argjson n "$n" '
  {month: "2020-09",
   messages: [range(0; $n) | {message_id: "<m\(.)@\($list).groups.google.com>",
                              from_name: (if . == 0 then $name else "Al" end),
                              body_plain: "Hi", body_snippet: "Hi"}]}' > "$output/2020-09.json"
jq -n --argjson n "$n" '
  {total_messages: $n, total_threads: $n,
   first_message: "2020-09-13T12:26:40Z", last_message: "2020-09-14T12:26:40Z"}' > "$output/meta.json"
for f in index.json message-order.json contributors.json; do echo '[]' > "$output/$f"; done
STUB

# Python, for everything but "recent". Asked what is new, a group gets a
# second conversation. A group named in FAIL_FETCH cannot be asked; for one
# named in PARTIAL_FETCH the asking fails after the conversation has arrived,
# and one named in SLOW_FETCH takes four seconds to ask.
# For a group named in FAIL_MBOX the months cannot be written, which is a
# build that fails at a step before its last.
cat > "$TOOLS/python" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
named() { case " $1 " in *" $2 "*) return 0 ;; esac; return 1; }
if [ "${1:-}" = -I ] && [ "${2:-}" = scripts/gg.py ]; then
  group=${4:-}
  case "${3:-}" in
    recent)
      if named "${SLOW_FETCH:-}" "$group"; then sleep 4; fi
      if named "${FAIL_FETCH:-}" "$group"; then echo "stand-in: $group cannot be asked" >&2; exit 1; fi
      cp "$(dirname "$0")/T2.json" "$group/source/T2.json"
      echo T2 >> "$group/threads.txt"
      if named "${PARTIAL_FETCH:-}" "$group"; then echo "stand-in: asking $group failed partway" >&2; exit 1; fi
      exit 0 ;;
    mbox)
      if named "${FAIL_MBOX:-}" "$group"; then echo "stand-in: the months of $group cannot be written" >&2; exit 1; fi ;;
  esac
fi
exec python3 "$@"
STUB

# git, as the script finds it. With FAIL_GIT set it cannot put a group back.
cat > "$TOOLS/git" <<STUB
#!/usr/bin/env bash
if [ -n "\${FAIL_GIT:-}" ] && [ "\${1:-}" = checkout ]; then
  echo "stand-in git: checkout fails" >&2
  exit 1
fi
exec "$(command -v git)" "\$@"
STUB
chmod +x "$TOOLS/rmail-parser" "$TOOLS/python" "$TOOLS/git"

# --- the temporary repository -------------------------------------------------

cp "$DIR/gg.py" "$ROOT/scripts/gg.py"
cp "${UPDATE_SH:-$DIR/update.sh}" "$ROOT/scripts/update.sh"
chmod +x "$ROOT/scripts/update.sh"

for group in alpha bravo charlie delta; do
  mkdir -p "$ROOT/$group/source"
  jq -n --arg list "$group" '
    {list: $list, description: "A test group",
     source_url: "https://groups.google.com/g/\($list)",
     archive_type: "monthly", active: true}' > "$ROOT/$group/config.json"
  echo T1 > "$ROOT/$group/threads.txt"
  cp "$TOOLS/T1.json" "$ROOT/$group/source/T1.json"
done

# run_update ARGS... -> STATUS and OUT (what the script printed, both streams).
# A caller's RMAIL_PARSER wins over the stand-in, and RUN_ROOT names another
# copy of the repository to run in. The script finds the stand-in git first;
# the git commands of this test are not run through it.
run_update() {
  OUT="$(RMAIL_PARSER="${RMAIL_PARSER:-$TOOLS/rmail-parser}" PYTHON="$TOOLS/python" PATH="$TOOLS:$PATH" \
         "${RUN_ROOT:-$ROOT}/scripts/update.sh" "$@" 2>&1)"
  STATUS=$?
}

# reset_tree -> the temporary repository as it was committed. It deletes
# whatever is not committed, so it first makes sure of where it is.
reset_tree() {
  local top
  top="$(cd "$ROOT" && git rev-parse --show-toplevel 2>/dev/null)"
  if [ "$top" != "$ROOT" ]; then
    echo "FAIL  $ROOT is not a git repository of its own; stopped before anything was deleted"
    exit 1
  fi
  (cd "$ROOT" && git checkout -q HEAD -- . && git clean -fdq)
}

# changed GROUP -> yes when the group differs from what is committed.
changed() {
  if [ -n "$(cd "$ROOT" && git status --porcelain -- "$1")" ]; then echo yes; else echo no; fi
}

# rows -> lists.tsv as name=messages, in the file's order.
rows() {
  awk -F'\t' 'NR > 1 { printf "%s%s=%s", sep, $1, $3; sep = " " }' "$ROOT/lists.tsv"
}

# What is committed is the four groups as the script builds them.
(cd "$ROOT" && git init -q . && git config user.name "update_test" && git config user.email "update_test@example.invalid")
run_update --no-fetch
if [ "$STATUS" -ne 0 ]; then
  echo "FAIL  the four groups could not be built to start from; nothing else was run"
  echo "$OUT"
  exit 1
fi
(cd "$ROOT" && git add -A && git commit -q -m "four groups, as built")
eq "the groups to start from are committed" "$(rows) $(cd "$ROOT" && git status --porcelain)" "alpha=1 bravo=1 charlie=1 delta=1 "

# --- without --keep-going: the first failure stops the script -----------------

run_update
eq "no failure: status" "$STATUS" 0
eq "no failure: every group took its new conversation" "$(rows)" "alpha=2 bravo=2 charlie=2 delta=2"

reset_tree; FAIL_BUILD=bravo run_update
eq "a group that cannot be built stops the script" "$STATUS" 1
eq "the group after it was not reached" "$(changed charlie)" no

reset_tree; FAIL_FETCH=bravo run_update
eq "a group that cannot be asked stops the script" "$STATUS" 1
eq "the group after it was not reached" "$(changed charlie)" no

reset_tree; run_update --no-fetch
eq "--no-fetch: status" "$STATUS" 0
eq "--no-fetch: nothing is asked" "$(rows)" "alpha=1 bravo=1 charlie=1 delta=1"
eq "--no-fetch: the tree is as committed" "$(cd "$ROOT" && git status --porcelain)" ""

# --- with --keep-going: a group that cannot be asked ---------------------------

LEFT="$TMP/left.tsv"
NOT_ASKED="could not be asked for anything new; built from the pages stored"

reset_tree; FAIL_FETCH=bravo LEFT_BEHIND="$LEFT" run_update --keep-going
eq "one group cannot be asked: status" "$STATUS" 3
eq "the others took their new conversation" "$(rows)" "alpha=2 bravo=1 charlie=2 delta=2"
eq "it was built from its stored pages" "$(changed bravo)" no
eq "it is named with the reason" "$(cat "$LEFT")" "bravo"$'\t'"$NOT_ASKED"

# What had arrived when the asking failed is built and stays: such a group
# is not put back.
reset_tree; PARTIAL_FETCH=bravo LEFT_BEHIND="$LEFT" run_update --keep-going
eq "asking fails partway: status" "$STATUS" 3
eq "asking fails partway: what arrived is built and stays" "$(rows) $(changed bravo)" "alpha=2 bravo=2 charlie=2 delta=2 yes"
eq "asking fails partway: it is named as not asked" "$(cat "$LEFT")" "bravo"$'\t'"$NOT_ASKED"

reset_tree; FAIL_FETCH=bravo run_update --keep-going
case "$OUT" in
  *"  bravo: $NOT_ASKED"*) pass "named on stderr without LEFT_BEHIND" ;;
  *) bad "named on stderr without LEFT_BEHIND" ;;
esac

reset_tree; LEFT_BEHIND="$LEFT" run_update --keep-going
eq "nothing fails: status" "$STATUS" 0
eq "nothing fails: the file is empty" "$(wc -c < "$LEFT" | tr -d ' ')" 0
eq "nothing fails: every group took its new conversation" "$(rows)" "alpha=2 bravo=2 charlie=2 delta=2"
case "$OUT" in
  *"no whole address"*) bad "nothing fails: a group that passes its check adds no line to the log" ;;
  *) pass "nothing fails: a group that passes its check adds no line to the log" ;;
esac

reset_tree; FAIL_FETCH="alpha bravo charlie delta" LEFT_BEHIND="$LEFT" run_update --keep-going
eq "every group cannot be asked: status" "$STATUS" 3
eq "every group cannot be asked: nothing changed" "$(cd "$ROOT" && git status --porcelain)" ""
eq "every group cannot be asked: each is named" "$(wc -l < "$LEFT" | tr -d ' ')" 4

# The flag puts a group back with git, which deletes what is not committed
# there. It is refused where that would lose something, or cannot be done.
reset_tree; echo T9 >> "$ROOT/alpha/threads.txt"; LEFT_BEHIND="$LEFT" run_update --keep-going
eq "uncommitted work in a group: refused" "$STATUS" 2
eq "uncommitted work in a group: untouched" "$(tail -n 1 "$ROOT/alpha/threads.txt")" T9
case "$OUT" in
  *"not committed"*) pass "uncommitted work in a group: says why" ;;
  *) bad "uncommitted work in a group: says why" ;;
esac
eq "uncommitted work in a group: no group is named" "$(wc -c < "$LEFT" | tr -d ' ')" 0

reset_tree; RMAIL_PARSER=/nonexistent/rmail-parser LEFT_BEHIND="$LEFT" run_update --keep-going
eq "a parser that cannot run: one stop" "$STATUS" 1
eq "a parser that cannot run: nothing touched" "$(cd "$ROOT" && git status --porcelain)" ""
eq "a parser that cannot run: no group is named" "$(wc -c < "$LEFT" | tr -d ' ')" 0

reset_tree
NOGIT="$TMP/nogit"
mkdir "$NOGIT" && cp -R "$ROOT"/alpha "$ROOT"/bravo "$ROOT"/scripts "$ROOT"/lists.tsv "$NOGIT"/
RUN_ROOT="$NOGIT" LEFT_BEHIND="$LEFT" run_update --keep-going
eq "not a checkout: refused" "$STATUS" 2
case "$OUT" in
  *"needs a checkout"*) pass "not a checkout: says why" ;;
  *) bad "not a checkout: says why" ;;
esac

# --- with --keep-going: asking stops when the run's time is up -----------------
#
# A Google that refuses requests makes each group it is asked about take
# minutes. The run must still end in time to publish what it has.

NO_TIME="was not asked, the run had no time left; built from the pages stored"

reset_tree; STOP_ASKING_AFTER=0 LEFT_BEHIND="$LEFT" run_update --keep-going
eq "no time to ask: status" "$STATUS" 3
eq "no time to ask: nothing changed" "$(cd "$ROOT" && git status --porcelain)" ""
eq "no time to ask: every group is named with the reason" \
  "$(cut -f2 "$LEFT" | sort | uniq -c | tr -s ' ')" " 4 $NO_TIME"

# Asking alpha takes four seconds, and there are two.
reset_tree; SLOW_FETCH=alpha STOP_ASKING_AFTER=2 LEFT_BEHIND="$LEFT" run_update --keep-going
eq "time runs out partway: status" "$STATUS" 3
eq "time runs out partway: the group asked in time is updated" "$(rows)" "alpha=2 bravo=1 charlie=1 delta=1"
eq "time runs out partway: the groups after it are named" "$(cut -f1 "$LEFT" | tr '\n' ' ')" "bravo charlie delta "

reset_tree; STOP_ASKING_AFTER=3600 LEFT_BEHIND="$LEFT" run_update --keep-going
eq "time to spare: status" "$STATUS" 0
eq "time to spare: every group is asked" "$(rows)" "alpha=2 bravo=2 charlie=2 delta=2"

reset_tree; STOP_ASKING_AFTER=soon LEFT_BEHIND="$LEFT" run_update --keep-going
eq "a time that is not a number of seconds: refused" "$STATUS" 2
case "$OUT" in
  *"whole number of seconds"*) pass "a time that is not a number of seconds: says why" ;;
  *) bad "a time that is not a number of seconds: says why" ;;
esac

# --- with --keep-going: a group that cannot be built or checked ---------------

NOT_BUILT="could not be built; left as last committed"
NOT_CHECKED="did not pass the address check; left as last committed"

reset_tree; FAIL_FETCH=bravo FAIL_BUILD=charlie FAIL_ADDRESS=delta LEFT_BEHIND="$LEFT" run_update --keep-going
eq "three kinds of failure: status" "$STATUS" 3
case "$OUT" in
  *"Groups left behind: 3"*) pass "the script ends by saying how many it left behind" ;;
  *) bad "the script ends by saying how many it left behind" ;;
esac
eq "only the group that is well moved on" "$(rows)" "alpha=2 bravo=1 charlie=1 delta=1"
eq "the group that is well changed" "$(changed alpha)" yes
eq "the group that could not be built is as committed" "$(changed charlie)" no
eq "the group with an address is as committed" "$(changed delta)" no
eq "each is named once, in order" "$(cat "$LEFT")" \
  "$(printf '%s\t%s\n%s\t%s\n%s\t%s' bravo "$NOT_ASKED" charlie "$NOT_BUILT" delta "$NOT_CHECKED")"
eq "the tree passes the check over every group" \
  "$(cd "$ROOT" && python3 -I scripts/gg.py check all >/dev/null 2>&1; echo $?)" 0
case "$OUT" in
  *al.smith*) bad "the address is not printed" ;;
  *) pass "the address is not printed" ;;
esac
case "$OUT" in
  *"delta/processed/2020-09.json: 1 whole addresses (from_name 1)"*) pass "where the address is, is printed" ;;
  *) bad "where the address is, is printed" ;;
esac

# The parser says itself when it fails. A step before it does not, and is
# caught only where a failure still ends the group's commands at once.
reset_tree; FAIL_MBOX=charlie LEFT_BEHIND="$LEFT" run_update --keep-going
eq "a build that fails before its last step: status" "$STATUS" 3
eq "a build that fails before its last step: the group is as committed" "$(changed charlie)" no
eq "a build that fails before its last step: it is named" "$(cat "$LEFT")" "charlie"$'\t'"$NOT_BUILT"
eq "a build that fails before its last step: the others moved on" "$(rows)" "alpha=2 bravo=2 charlie=1 delta=2"

reset_tree; FAIL_FETCH=charlie FAIL_BUILD=charlie LEFT_BEHIND="$LEFT" run_update --keep-going
eq "failing twice: one line, the later reason" "$(cat "$LEFT")" "charlie"$'\t'"$NOT_BUILT"

# A group that cannot be put back would be committed half written.
reset_tree; FAIL_BUILD=charlie FAIL_GIT=1 LEFT_BEHIND="$LEFT" run_update --keep-going
eq "git fails while putting back: the script stops" "$STATUS" 1
case "$OUT" in
  *"charlie: could not be put back"*) pass "git fails while putting back: says so" ;;
  *) bad "git fails while putting back: says so" ;;
esac
eq "git fails while putting back: the group after it was not reached" "$(changed delta)" no

# --- the daily workflow's own steps --------------------------------------------
#
# The two steps that deal with what the script left behind are cut out of the
# workflow and run as the runner runs them (bash -e), the first against a
# stand-in for the script.

WORKFLOW="$DIR/../.github/workflows/update.yml"

# step NAME -> the script of the workflow's step of that name: the lines of
# its "run: |" block, without the block's indent.
step() {
  awk -v name="$1" '
    $0 == "      - name: " name { in_step = 1; next }
    in_step && !in_run && /^      - / { exit }
    in_step && !in_run && /^        run: \|[[:space:]]*$/ { in_run = 1; next }
    in_run {
      if ($0 ~ /^[[:space:]]*$/) { print ""; next }
      if (match($0, /^ */) && RLENGTH < 10) exit
      print substr($0, 11)
    }
  ' "$WORKFLOW"
}

STEPS="$TMP/steps"
mkdir -p "$STEPS/scripts" "$STEPS/temp"
STUB_ARGS="$STEPS/args"
cat > "$STEPS/scripts/update.sh" <<STUB
#!/usr/bin/env bash
echo "\$* \${LEFT_BEHIND:-} \${STOP_ASKING_AFTER:-}" > "$STUB_ARGS"
exit "\${STUB_STATUS:-0}"
STUB
chmod +x "$STEPS/scripts/update.sh"
step "Fetch and parse all groups" > "$STEPS/fetch.sh"
step "Report the groups left behind" > "$STEPS/report.sh"
# On a runner these two are set; here they must not be the runner's own.
export RUNNER_TEMP="$STEPS/temp" GITHUB_STEP_SUMMARY="$STEPS/summary.md"

# run_step fetch|report -> the step's script, run as the runner runs it.
run_step() { (cd "$STEPS" && bash -e "$STEPS/$1.sh"); }

eq "the fetch step was found in the workflow" "$(if [ -s "$STEPS/fetch.sh" ]; then echo yes; else echo no; fi)" yes
eq "the report step was found in the workflow" "$(if [ -s "$STEPS/report.sh" ]; then echo yes; else echo no; fi)" yes

for s in 0 3; do
  eq "the fetch step carries on after status $s" "$(STUB_STATUS=$s run_step fetch >/dev/null 2>&1; echo $?)" 0
done
for s in 1 2; do
  eq "the fetch step stops after status $s" "$(STUB_STATUS=$s run_step fetch >/dev/null 2>&1; echo $?)" "$s"
done
eq "the fetch step passes the flag, the file the report step reads, and the time there is for asking" \
  "$(cat "$STUB_ARGS" 2>/dev/null)" "--keep-going $RUNNER_TEMP/left-behind.tsv 3000"

# When asking stops, the rest is still to do: building the groups not yet
# reached, the check over the whole tree, the push and its tries.
job_minutes="$(awk '/^    timeout-minutes:/ { print $2; exit }' "$WORKFLOW")"
asking="$(awk -F= '/export STOP_ASKING_AFTER=/ { print $2; exit }' "$STEPS/fetch.sh")"
eq "asking stops at least half an hour before the job's limit" \
  "$(if [ $((${asking:-0} + 1800)) -le $((${job_minutes:-0} * 60)) ]; then echo yes; else echo no; fi)" yes

printf '%s\t%s\n%s\t%s\n' bravo "$NOT_BUILT" charlie "$NOT_CHECKED" > "$RUNNER_TEMP/left-behind.tsv"
rm -f "$GITHUB_STEP_SUMMARY"
eq "the report step fails the run" "$(run_step report > "$STEPS/report.out" 2>&1; echo $?)" 1
eq "it puts an error on the run for each group" "$(cat "$STEPS/report.out")" \
  "$(printf '::error title=%s::%s %s\n::error title=%s::%s %s' bravo bravo "$NOT_BUILT" charlie charlie "$NOT_CHECKED")"
# shellcheck disable=SC2016 # the backticks are the summary's own, around a name
eq "it writes each into the run's summary" "$(cat "$GITHUB_STEP_SUMMARY" 2>/dev/null)" \
  "$(printf -- '- `%s` %s\n- `%s` %s' bravo "$NOT_BUILT" charlie "$NOT_CHECKED")"

: > "$RUNNER_TEMP/left-behind.tsv"
eq "nothing left behind: the report step passes" "$(run_step report 2>&1; echo $?)" 0
rm "$RUNNER_TEMP/left-behind.tsv"
eq "no file: the report step passes" "$(run_step report 2>&1; echo $?)" 0

# --- this test itself -----------------------------------------------------------
#
# It deletes its temporary directory when it ends. Without one it must stop
# at once: left to go on, it took the directory it was run from for its own.
# A copy of it is run in a directory inside the temporary one, with a mktemp
# that fails.

if [ -z "${UPDATE_TEST_NESTED:-}" ]; then
  SELF="$TMP/self"
  mkdir -p "$SELF/scripts" "$SELF/bin"
  cp "$DIR/gg.py" "$DIR/update.sh" "$DIR/update_test.sh" "$SELF/scripts/"
  printf '#!/bin/sh\nexit 1\n' > "$SELF/bin/mktemp"
  chmod +x "$SELF/bin/mktemp"
  touch "$SELF/keep"
  eq "without a temporary directory the test stops before it runs anything" \
    "$(cd "$SELF" && UPDATE_TEST_NESTED=1 PATH="$SELF/bin:$PATH" bash scripts/update_test.sh 2>&1; echo "status $?")" \
    "$(printf '%s\n%s' "FAIL  no temporary directory could be made; nothing was run" "status 1")"
  eq "without a temporary directory the test deletes nothing" \
    "$(if [ -e "$SELF/keep" ]; then echo kept; else echo gone; fi)" kept
fi

if [ "$fail" -ne 0 ]; then
  echo "Some checks failed"
  exit 1
fi
echo "All checks passed"
