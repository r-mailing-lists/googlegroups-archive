#!/usr/bin/env bash
#
# Refresh the Google Groups archives.
#
# For every group directory (one with a config.json) this fetches the
# conversations that are new or have changed since the last run, when the
# group is still active, writes its monthly mbox files from the stored
# pages, re-parses it with rmail-parser, and rebuilds the top-level
# lists.tsv index.
#
# Usage: scripts/update.sh [--no-fetch] [--keep-going] [group ...]
#   --no-fetch    skip fetching; only rebuild from what is already in source/
#   --keep-going  a group that fails does not stop the others (the daily
#                 run). One that cannot be asked for anything new is built
#                 from the pages already stored. One that cannot be built,
#                 or that does not pass its own address check, is put back
#                 as it was last committed, with git: what is not committed
#                 in its directory is deleted. Each group left behind is
#                 named, and the script ends with status 3 when it went
#                 through every group and left some behind. The flag is
#                 refused (status 2) outside a git checkout, and while any
#                 of the groups holds something that is not committed.
#   group ...     limit the run to these groups (default: all of them)
#
# Environment:
#   RMAIL_PARSER  path to the rmail-parser binary (default: ./rmail-parser)
#   IMAP_USERNAME, IMAP_PASSWORD
#                 the member account and its app password (optional)
#   ALIASES       path to an aliases.json for name resolution (optional)
#   PYTHON        the Python to run scripts/gg.py with (default: python3)
#   LEFT_BEHIND   with --keep-going, a file that gets one line for each
#                 group left behind: its name, a tab and why (optional)
#   STOP_ASKING_AFTER
#                 with --keep-going, a number of seconds: once the script
#                 has run that long, the groups still to come are not asked
#                 and are built from the pages stored (optional). A Google
#                 that refuses requests makes each group it is asked about
#                 take minutes; the daily run sets this so that it still
#                 ends, and publishes, within the job's time limit.

set -euo pipefail

cd "$(dirname "$0")/.."

RMAIL_PARSER=${RMAIL_PARSER:-./rmail-parser}
ALIASES=${ALIASES:-}
PYTHON=${PYTHON:-python3}

FETCH=true
KEEP_GOING=false
NAMES=()
for arg in "$@"; do
  case "$arg" in
    --no-fetch) FETCH=false ;;
    --keep-going) KEEP_GOING=true ;;
    -*) echo "Unknown option: $arg" >&2; exit 2 ;;
    *) NAMES+=("$arg") ;;
  esac
done

if [ ${#NAMES[@]} -eq 0 ]; then
  for cfg in */config.json; do
    NAMES+=("${cfg%/config.json}")
  done
fi

# Parse <group>/raw/ into <group>/processed/ and lift the stats files next to
# it, matching the layout of the other archive repositories.
parse_group() {
  local group=$1 f log
  local aliases_args=()
  if [ -n "$ALIASES" ]; then
    aliases_args=(--aliases "$ALIASES")
  fi

  rm -rf "$group/processed"
  mkdir -p "$group/processed"
  # The parser logs one line per file it writes; only surface that on failure.
  if ! log=$("$RMAIL_PARSER" parse --input "$group/raw/" --output "$group/processed/" \
      --list "$group" ${aliases_args[@]+"${aliases_args[@]}"} 2>&1); then
    echo "$log" >&2
    echo "  $group: rmail-parser failed" >&2
    return 1
  fi

  "$PYTHON" -I scripts/gg.py urls "$group"

  for f in meta.json index.json message-order.json contributors.json; do
    mv "$group/processed/$f" "$group/$f"
  done
}

# Why a group is left behind. The run's log is public and these go into it:
# they are fixed phrases, and nothing of a message is ever added to one.
NOT_ASKED="could not be asked for anything new; built from the pages stored"
NO_TIME="was not asked, the run had no time left; built from the pages stored"
NOT_BUILT="could not be built; left as last committed"
NOT_CHECKED="did not pass the address check; left as last committed"

# alone COMMAND... -> STATUS, the command's status. Its first failure ends it
# and nothing else. It is called as a plain command, never in an "if" or
# before "||": there bash no longer stops a function at its first failure,
# and runs every command in it whatever fails.
alone() {
  set +e
  ( set -e; "$@" )
  STATUS=$?
  set -e
}

# build_group GROUP -> everything that is made from the group's stored pages.
build_group() {
  "$PYTHON" -I scripts/gg.py scrub "$1"
  "$PYTHON" -I scripts/gg.py mbox "$1"
  parse_group "$1"
}

# check_group GROUP -> the group's own address check. What the check says is
# shown only when it fails: it says in which file and field, never what.
check_group() {
  local log
  if ! log=$("$PYTHON" -I scripts/gg.py check "$1" 2>&1); then
    echo "$log" >&2
    return 1
  fi
}

# put_back GROUP -> the group's directory as it was last committed: what the
# run changed is undone and what it added is deleted, the pages it fetched
# among them, which the next run fetches again. A group that cannot be put
# back would be committed half written, so the script stops.
put_back() {
  if ! git checkout -q HEAD -- "$1" || ! git clean -fdq -- "$1"; then
    echo "  $1: could not be put back as it was last committed; stopping" >&2
    exit 1
  fi
}

# left_behind GROUP WHY -> the group is named, here and in $LEFT_BEHIND.
LEFT=0
left_behind() {
  echo "  $1: $2" >&2
  if [ -n "${LEFT_BEHIND:-}" ]; then
    printf '%s\t%s\n' "$1" "$2" >> "$LEFT_BEHIND"
  fi
  LEFT=$((LEFT + 1))
}

if [ "$KEEP_GOING" = true ]; then
  # Emptied first, so that a run that stops here leaves no names from an
  # earlier one to be read.
  if [ -n "${LEFT_BEHIND:-}" ]; then
    : > "$LEFT_BEHIND"
  fi
  case "${STOP_ASKING_AFTER:-0}" in
    *[!0-9]*)
      echo "STOP_ASKING_AFTER must be a whole number of seconds" >&2
      exit 2 ;;
  esac
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "--keep-going needs a checkout of the repository: it puts a group back with git" >&2
    exit 2
  fi
  if [ -n "$(git status --porcelain -- "${NAMES[@]}")" ]; then
    echo "--keep-going would delete what is not committed in a group it puts back; commit or stash it first" >&2
    exit 2
  fi
  # Without a parser every group would fail in turn and be left behind.
  if ! "$RMAIL_PARSER" --version >/dev/null 2>&1; then
    echo "rmail-parser cannot be run: $RMAIL_PARSER" >&2
    exit 1
  fi
fi

# A member account, when one is configured, gets each active group's new
# messages by email; their headers say which message a reply answers.
if [ "$FETCH" = true ] && [ -n "${IMAP_USERNAME:-}" ] && [ -n "${IMAP_PASSWORD:-}" ]; then
  "$PYTHON" -I scripts/gg.py mail all || echo "  the mail could not be read; carrying on without it" >&2
fi

for group in "${NAMES[@]}"; do
  if [ ! -f "$group/config.json" ]; then
    echo "No such group: $group" >&2
    exit 1
  fi
  echo "$group"
  # A group whose conversations are not listed yet only collects its mail:
  # building it from its newest pages would publish part of it as the whole.
  if [ ! -f "$group/threads.txt" ]; then
    echo "  not listed yet; only its mail is read"
    continue
  fi
  # A closed group is not asked again: its pages no longer change.
  why=""
  if [ "$FETCH" = true ] && [ "$(jq -r '.active // false' "$group/config.json")" = true ]; then
    if [ "$KEEP_GOING" = true ]; then
      if [ -n "${STOP_ASKING_AFTER:-}" ] && [ "$SECONDS" -ge "$STOP_ASKING_AFTER" ]; then
        why=$NO_TIME
      else
        alone "$PYTHON" -I scripts/gg.py recent "$group"
        if [ "$STATUS" -ne 0 ]; then
          why=$NOT_ASKED
        fi
      fi
    else
      "$PYTHON" -I scripts/gg.py recent "$group"
    fi
  fi
  if [ "$KEEP_GOING" = true ]; then
    alone build_group "$group"
    if [ "$STATUS" -ne 0 ]; then
      put_back "$group"
      why=$NOT_BUILT
    else
      alone check_group "$group"
      if [ "$STATUS" -ne 0 ]; then
        put_back "$group"
        why=$NOT_CHECKED
      fi
    fi
  else
    build_group "$group"
  fi
  # A group is named once, when it is done with.
  if [ -n "$why" ]; then
    left_behind "$group" "$why"
  fi
done

# Rebuild the index of every group from its config.json and meta.json.
{
  printf 'list\tdescription\tmessages\tthreads\tfirst_message\tlast_message\tsource_url\n'
  for cfg in */config.json; do
    # A group that has not been fetched yet has no statistics to index.
    [ -f "${cfg%/config.json}/meta.json" ] || continue
    jq -r --slurpfile meta "${cfg%/config.json}/meta.json" '
      [.list, .description, $meta[0].total_messages, $meta[0].total_threads,
       ($meta[0].first_message // ""), ($meta[0].last_message // ""), .source_url] | @tsv
    ' "$cfg"
  done
} > lists.tsv

echo "Indexed $(($(wc -l < lists.tsv) - 1)) groups in lists.tsv"

if [ "$LEFT" -gt 0 ]; then
  echo "Groups left behind: $LEFT, each named above" >&2
  exit 3
fi
