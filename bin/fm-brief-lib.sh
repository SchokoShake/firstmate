#!/usr/bin/env bash
# Shared ship/scout brief format and fresh-launch check.
# .brief-launch lives with the brief so teardown cannot make it fresh again.
# Only a successful scaffold arms it, and both a collision and publication of
# the task record close it. A relaunch, or fm-spawn's deliberate --redispatch of
# a recorded task, reuses the saved brief instead.

FM_REQUEST_HEADING="## Captain's request and accepted behaviour"
FM_NOTES_HEADING="## Firstmate's interpretation"

fm_brief_record() {  # <brief> <kind and id | closed>
  local ticket=${1%/*}/.brief-launch tmp
  tmp=$(mktemp "$ticket.XXXXXX") || return 1
  printf '%s\n' "$2" > "$tmp" && mv -f "$tmp" "$ticket"
}

fm_brief_check() {  # <brief> <kind> <id> <saved: relaunch or redispatch>
  local brief=$1 ticket=${1%/*}/.brief-launch kind=$2 id=$3 relaunch=$4 fresh=0
  local data=${1%/*/*} file
  if [ "$relaunch" = 0 ]; then
    if [ -e "$ticket" ] || [ -L "$ticket" ]; then
      if [ ! -f "$ticket" ] || [ -L "$ticket" ] || [ "$(cat "$ticket")" != "$kind $id" ]; then
        echo "error: stale brief or wrong task kind for $id; use a new task id for new work, or relaunch or --redispatch the recorded task" >&2
        return 1
      fi
      fresh=1
    else
      # Pre-existing briefs have no launch record. Check for an already
      # completed task even when the caller skipped scaffolding altogether.
      for file in "$data/backlog.md" "$data/done-archive.md"; do
        if [ -f "$file" ] && ! awk -v id="$id" '/^- \[x\] / && $3 == id { exit 1 }' "$file"; then
          echo "error: stale brief for completed task $id in $file; choose a fresh task id" >&2
          return 1
        fi
      done
    fi
  fi

  # Older briefs have just # Task, or free-form text. Their Herdr warning
  # mentions the marker inline, so only a standalone slot is unresolved.
  awk -v request="$FM_REQUEST_HEADING" -v notes="$FM_NOTES_HEADING" -v fresh="$fresh" -v resume="$relaunch" '
    { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
    !length { next }
    $0 == "{TASK}" { slot=1 }
    !body && $0 == "# Task" { task=NR; next }
    !body && $0 == request { captain=NR; requests++; next }
    !body && $0 == notes { coordinator=NR; interpretations++; next }
    /^# (Herdr |Setup$|Rules$|Definition of done$)/ { body=1 }
    !body && !coordinator { text=NR }
    END {
      if (slot) error="unfilled {TASK}"
      else if (fresh || captain || coordinator) {
        if (requests!=1 || interpretations!=1 || !(task && task<captain && captain<coordinator)) error="missing, duplicate or misplaced request or interpretation section"
        else if (text<=captain) error="empty request"
        else if (!fresh && !resume) error="stale brief without a fresh scaffold"
      } else if (text<=task) error="empty request"
      if (error) { print "error: " FILENAME ": " error; exit 1 }
    }
  ' "$brief" >&2
}
