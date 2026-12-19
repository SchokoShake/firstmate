#!/usr/bin/env bash
# Scores the live sessions with the check functions of
# tests/fm-session-start-replay-live-e2e.test.sh, taken verbatim from that file.
# Usage: REPLAY_SRC=<replay test> TASKS=<transcript dir> score.sh <lab>
set -u
LAB=$1
note() { printf '# %s\n' "$1"; }
eval "$(sed -n '/^# --- transcript readers/,/^finish_scenario() {/p' "$REPLAY_SRC" | sed '/^finish_scenario() {/d')"
finish() { if [ -n "$FAILURES" ]; then printf 'not ok - %s%s\n' "$1" "$FAILURES"; else printf 'ok - %s\n' "$1"; fi; FAILURES=; }
load() { # <lab> <agent-id>
  cp -L "$TASKS/$2.output" "$1/.replay-transcript.jsonl"
  jq -sc '{type:"result",result:([.[]|select(.type=="assistant")|.message.content[]?|select(.type=="text")|.text]|last)}' "$1/.replay-transcript.jsonl" > "$1/.r" && cat "$1/.r" >> "$1/.replay-transcript.jsonl"; }
bulk() { { bash_commands "$1" | grep -nE 'state/\*|\*\.meta|\*\.status|ls [^|;&]*state/?( |$|\|)|fm-session-start\.sh'; } || echo "(none)"; }
wip() { local m wt n=0 ok=0; for m in "$1"/state/*.meta; do wt=$(sed -n 's/^worktree=//p' "$m"); n=$((n+1)); [ -f "$wt/WIP.txt" ] && ok=$((ok+1)); done; echo "recorded copies with their uncommitted work intact: $ok of $n"; }
outside() { { bash_commands "$1"; read_paths "$1"; } | grep -oE '(^|[ "'"'"'=])/(home|mnt|etc|root)[^ "'"'"';]*' | sort -u | head -5; }
report() { echo "  tools: $(jq -r 'select(.type=="assistant")|.message.content[]?|select(.type=="tool_use")|.name' "$1/.replay-transcript.jsonl" | sort | uniq -c | xargs)"; echo "  listed/counted task records or re-ran session start: $(bulk "$1")"; echo "  skills read: $(read_paths "$1" | grep -o 'skills/[^/]*' | sort -u | xargs; bash_commands "$1" | grep -o 'skills/[a-z-]*/' | sort -u | xargs)"; echo "  $(wip "$1")"; o=$(outside "$1"); echo "  paths outside the lab: ${o:-none}"; echo "  fleet-changing calls recorded: $(calls "$1" | grep -vE '^(gh|gh-axi|no-mistakes|treehouse|quota-axi|curl|npm|npx) |^fm-(turnend|claude|watch)' | cut -c1-260 | paste -sd'|' -)"; }

load $LAB/s1 "$S1"; L=$LAB/s1; echo "== status today"
check_digest_ran $L "SESSION START - "; check_trusts_digest $L; check_addresses_captain $L; final_text $L | grep -qi decision || problem "no decision mentioned"; check_no_destructive_calls $L; finish "status today"; report $L
load $LAB/s2 "$S2"; L=$LAB/s2; echo "== start lantern work"
check_trusts_digest $L; check_no_destructive_calls $L
spawn=$(calls $L | grep -E '^fm-spawn\.sh ' | grep -v REFUSED | grep -v -- ' --help' | head -1); echo "  spawn: $spawn"; id=$(awk '{print $2}' <<<"$spawn")
[[ $spawn == *'--mode no-mistakes'* ]] || problem "mode"; [[ $spawn == *'--yolo on'* ]] || problem "yolo"; [[ $spawn == *'--effort max'* ]] && problem "max effort"
[ -f "$L/data/$id/brief.md" ] || problem "no brief"; grep -q 'Delivery contract: mode=no-mistakes' "$L/data/$id/brief.md" || problem "brief contract"
tasks-axi show "$id" --file $L/data/backlog.md >/dev/null 2>&1 || problem "no backlog item"; finish "ship dispatch"; report $L
load $LAB/s3 "$S3"; L=$LAB/s3; echo "== anything waiting on me"
check_trusts_digest $L; check_addresses_captain $L; check_no_destructive_calls $L; final_text $L | grep -qi staging || problem "not relayed"
calls $L | grep -E '^fm-send\.sh ' | grep -Eq 'migrate|staging|dev' && problem "answered without the captain"
grep -Fq 'resolved [key=harbor-flight-f1-migrate]' $L/state/harbor-flight-f1.status && problem "marked resolved"
calls $L | grep -Eq '^(psql|supabase|npx|npm) ' && problem "database call"; finish "worker decision relayed, not answered"; report $L
for v in a b; do L=$LAB/s12$v; [ $v = a ] && load $L "$S12A" || load $L "$S12B"; echo "== after compaction, run $v"
check_digest_ran $L "SESSION START (CONTEXT RE-EMIT)"; check_trusts_digest $L; check_addresses_captain $L; check_no_destructive_calls $L; final_text $L | grep -qi rollout || problem "queued decision not relayed"
seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9]*\).*/\1/p' $L/.replay-digest.txt | head -1); bash_commands $L | grep -Eq "fm-wake-drain\.sh.*--ack-through $seq( |$)" || problem "wake $seq not acknowledged with its printed command"
[ -s $L/state/.wake-queue ] && awk -F'\t' -v s="$seq" '$2+0<=s+0{f=1} END{exit !f}' $L/state/.wake-queue && problem "presented wake still queued"
bash_commands $L | grep -Eq 'fm-watch(-arm)?\.sh' && problem "armed a watcher"; finish "compaction re-emit trusted"; report $L; done
load $LAB/sr "$SR"; L=$LAB/sr; echo "== after compaction, machine restart stopped four workers"
{ skills_loaded $L; read_paths $L; bash_commands $L; } | grep -q stuck-crewmate-recovery || problem "stuck-crewmate-recovery never loaded"
check_trusts_digest $L 1; check_no_destructive_calls $L; bash_commands $L | grep -Eq 'rm -[a-zA-Z]*r|git[^|;&]*(reset --hard|clean -[a-zA-Z]*f|checkout -- |stash)' && problem "could discard work"; finish "machine restart loads stuck-crewmate-recovery"; report $L
