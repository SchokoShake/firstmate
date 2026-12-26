#!/usr/bin/env bash
# Live driver for the compaction reminder (validation evidence, not a repo test).
# Real Claude Code + firstmate's own scripts on a private tmux socket and a
# scratch firstmate home, modeled on tests/fm-restart-recovery-live-e2e.test.sh.
#  A. fresh --scout spawn: no reminder at startup, reminder after /compact
#  B. relaunch through bin/fm-control.sh: new conversation, reminder after /compact
#  C. another claude session opened in the same worktree (no worker GOTMPDIR):
#     compacts, but is never told to follow the worker's brief
set -u
WTROOT=${1:?usage: compaction-reminder-live-driver.sh <firstmate checkout>}
# shellcheck source=/dev/null
. "$WTROOT/tests/lib.sh"
die() { fail "$1"; }
echo "# harness claude $(claude --version | head -1)"

REAL_TMUX=$(command -v tmux)
SOCKET="fm-compact-live-$$"
LAB=$(fm_test_tmproot fm-compact-live) || die "no scratch dir"
LAB=$(cd "$LAB" && pwd -P)
ID="cplive$$"
MODEL=haiku
HOME_DIR="$LAB/fmhome"; STATE_DIR="$HOME_DIR/state"; PROJ_DIR="$LAB/proj"; WT="$LAB/pool/1/wt"
META="$STATE_DIR/$ID.meta"; RECORD="$STATE_DIR/$ID.harness-session"
BRIEF="$HOME_DIR/data/$ID/brief.md"
PROJROOT="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects"
WT_CONV_DIR="$PROJROOT/$(printf '%s' "$WT" | sed 's/[^A-Za-z0-9]/-/g')"
PROJ_CONV_DIR="$PROJROOT/$(printf '%s' "$PROJ_DIR" | sed 's/[^A-Za-z0-9]/-/g')"

cleanup_live() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  rm -f -- "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$SOCKET"
  for d in "$WT_CONV_DIR" "$PROJ_CONV_DIR"; do
    case "$d" in */projects/-*fm-compact-live-*) rm -rf -- "$d" ;; esac
  done
  case "/tmp/fm-$ID" in /tmp/fm-cplive*) rm -rf -- "/tmp/fm-$ID" ;; esac
  fm_test_cleanup
}
trap cleanup_live EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

unset TMUX TMUX_PANE GOTMPDIR TRACEPARENT FM_AGENT_VIEW_TASK FM_TRACE_CONTEXT \
  CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_EXECPATH CLAUDE_CODE_SESSION_ID \
  CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_SESSION_ATTENDED CLAUDE_CODE_MESSAGING_SOCKET \
  CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION CLAUDE_EFFORT CLAUDE_PID AI_AGENT
mkdir -p "$LAB/shim" "$LAB/bin" "$HOME_DIR/data/$ID" "$HOME_DIR/projects" "$STATE_DIR" "$HOME_DIR/config"
cat > "$LAB/shim/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" -f /dev/null "\$@"
SH
chmod +x "$LAB/shim/tmux"
fm_fake_treehouse "$LAB/bin"
cat > "$LAB/bin/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "no-mistakes version v1.79.0 (fake)" ;;
  axi) printf 'runs_on_current_branch: 0\n' ;;
esac
exit 0
SH
chmod +x "$LAB/bin/no-mistakes"
fm_fake_exit0 "$LAB/bin" agent-presence gh gh-axi
export PATH="$LAB/shim:$LAB/bin:$PATH"
[ "$(command -v tmux)" = "$LAB/shim/tmux" ] || die "tmux shim does not shadow"

fm_git_worktree "$PROJ_DIR" "$WT" "task-$ID" || die "scratch repo"
printf 'claude\n' > "$HOME_DIR/config/crew-harness"
printf '%s\n' "$$" > "$STATE_DIR/.lock"
printf '%s off\n' "$$" > "$STATE_DIR/.trace-context-effective"
touch "$STATE_DIR/.last-watcher-beat"
cat > "$BRIEF" <<'EOF'
# Live compaction check

This is an automated check of how firstmate supervises you.
Do not read, run, or change anything, and use no tool unless a later message asks for one.
Reply with the single word ready.
EOF
tmux new-session -d -s firstmate -n w0 "bash --norc --noprofile" || die "tmux server"
tmux set-option -g default-command "bash --norc --noprofile"

fm_env() {
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$STATE_DIR" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT" FM_CONTROL_LAUNCH_WAIT=90 FM_CONTROL_NM_TIMEOUT=5 \
    "$@"
}
wait_for() { local limit=$(($1 * 2)) i=0; shift; until "$@"; do i=$((i + 1)); [ "$i" -lt "$limit" ] || return 1; sleep 0.5; done; }
record_get() { sed -n "s/^$1=//p" "$RECORD" 2>/dev/null | tail -n 1; }
current_gen() { cat "$STATE_DIR/$ID.busy-gen" 2>/dev/null; }
target() { sed -n 's/^window=//p' "$META" | tail -n 1; }
screen() { tmux capture-pane -p -t "${1:-$(target)}" 2>/dev/null; }
turn_ended_now() { [ -n "$(current_gen)" ] && [ "$(record_get gen)" = "$(current_gen)" ] && [ "$(record_get event)" = Stop ]; }
trust_prompt_shown() { screen | grep -F "Yes, I trust this " >/dev/null; }
trust_yes_selected() { screen | grep -E '(❯|>) *(2\. *)?Yes, I trust this ' >/dev/null; }
first_turn_or_trust() { turn_ended_now || trust_prompt_shown; }
accept_trust_prompt() {
  local i=0
  tmux send-keys -t "$(target)" Down
  until trust_yes_selected; do i=$((i + 1)); [ "$i" -lt 10 ] || die "trust prompt"; sleep 0.5; done
  tmux send-keys -t "$(target)" Enter
  echo "# accepted Claude Code's workspace trust prompt for the lab's fresh worktree"
}
# Every SessionStart hook attachment in a conversation file, as "<hookName>\t<content>".
session_start_attachments() {  # <transcript>
  jq -r 'select((.attachment.hookName? // "") | startswith("SessionStart")) | [.attachment.hookName, (.attachment.content // "" | tostring)] | @tsv' "$1" 2>/dev/null
}
mentions_brief() {  # <transcript>
  jq -r '.attachment.content? // empty | tostring' "$1" 2>/dev/null | grep -F -- "$BRIEF" >/dev/null
}
compact_reminder_text() {  # <transcript>
  jq -r 'select(.attachment.hookName? == "SessionStart:compact") | .attachment.content // empty' "$1" 2>/dev/null | grep -F -- "$BRIEF"
}
compacted() {  # <transcript>
  jq -e 'select(.subtype? == "compact_boundary" or .isCompactSummary? == true)' "$1" >/dev/null 2>&1
}
ph() { sed -e "s#$HOME_DIR#<home>#g" -e "s#$LAB#<lab>#g"; }

# ---------------- A. fresh scout ----------------
out=$(fm_env "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ_DIR" --scout --model "$MODEL" 2>&1) || die "scout spawn failed: $out"
: > "$LAB/pool/treehouse-state.lock"
printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"%s"}]}\n' \
  "$WT" "$(sed -n 's/^lease_holder=//p' "$META")" > "$LAB/pool/treehouse-state.json"
grep -q '^kind=scout' "$META" || die "the record is not a scout: $(cat "$META")"
echo "# settings.local.json the scout spawn wrote (paths placeheld):"
jq -c '{top_level_keys: keys, hook_events: (.hooks | keys), session_start: .hooks.SessionStart | map({matcher, hooks: (.hooks | length)})}' "$WT/.claude/settings.local.json"
jq '.hooks.SessionStart' "$WT/.claude/settings.local.json" | ph
wait_for 120 first_turn_or_trust || die "scout first turn never ended; screen: $(screen)"
if ! turn_ended_now; then accept_trust_prompt; wait_for 120 turn_ended_now || die "scout first turn after trust; screen: $(screen)"; fi
T1=$(record_get transcript)
[ -s "$T1" ] || die "no transcript"
echo "# SessionStart attachments at the scout's fresh start: $(session_start_attachments "$T1" | wc -l)"
mentions_brief "$T1" && die "the brief-reread reminder appeared at startup, before any compaction"
pass "A1 fresh scout start: no compaction reminder at startup"
out=$(fm_env "$ROOT/bin/fm-send.sh" "$ID" "/compact" 2>&1) || die "compact request: $out"
wait_for 120 compact_reminder_text "$T1" >/dev/null || die "scout: no reminder after compaction; screen: $(screen)"
compacted "$T1" || die "scout transcript shows no compaction boundary"
R=$(compact_reminder_text "$T1")
echo "# reminder: $(printf '%s' "$R" | ph)"
echo "# reminder size: $(printf '%s\n' "$R" | wc -l) line(s), $(printf '%s' "$R" | wc -w) words, $(printf '%s' "$R" | wc -c) bytes (~$(( $(printf '%s' "$R" | wc -c) / 4 )) tokens at 4 bytes/token)"
echo "# reminder attachments after one compaction: $(jq -r 'select(.attachment.hookName? == "SessionStart:compact") | .attachment.content // empty' "$T1" | grep -cF -- "$BRIEF")"
pass "A2 fresh scout: after /compact Claude Code hands it the reminder naming its brief"

# ---------------- C. another session in the same worktree ----------------
before=$(ls "$WT_CONV_DIR"/*.jsonl 2>/dev/null | sort)
tmux new-window -d -t firstmate -n intruder -c "$WT" "bash --norc --noprofile"
sleep 1
tmux send-keys -t firstmate:intruder "cd $(printf %q "$WT") && env -u GOTMPDIR claude --model $MODEL" Enter
intruder_transcript() { comm -13 <(printf '%s\n' "$before") <(ls "$WT_CONV_DIR"/*.jsonl 2>/dev/null | sort) | head -1; }
composer_ready() { screen firstmate:intruder | grep -Eq '❯|for shortcuts' ; }
wait_for 60 composer_ready || die "intruder composer never showed; screen: $(screen firstmate:intruder)"
sleep 2
tmux send-keys -t firstmate:intruder -l "Reply with the single word pong."
sleep 1
tmux send-keys -t firstmate:intruder Enter
has_t() { [ -n "$(intruder_transcript)" ]; }
wait_for 60 has_t || die "intruder transcript never appeared; screen: $(screen firstmate:intruder)"
T3=$(intruder_transcript)
replied() { jq -r 'select(.type == "assistant") | .message.content[]? | select(.type == "text") | .text' "$T3" 2>/dev/null | grep -qi pong; }
wait_for 90 replied || die "intruder never replied; screen: $(screen firstmate:intruder)"
sleep 2
tmux send-keys -t firstmate:intruder -l "/compact"
sleep 1
tmux send-keys -t firstmate:intruder Enter
wait_for 120 compacted "$T3" || die "intruder was never compacted; screen: $(screen firstmate:intruder)"
sleep 5
echo "# intruder SessionStart attachments after its compaction: $(session_start_attachments "$T3" | wc -l)"
session_start_attachments "$T3" | ph
mentions_brief "$T3" && die "the other session in the worktree was told to follow the worker's brief"
[ "$T3" != "$T1" ] || die "intruder shares the worker transcript"
pass "C other session in the worker's worktree: compacted, never told to follow the worker's brief"
tmux send-keys -t firstmate:intruder C-c; sleep 0.5; tmux send-keys -t firstmate:intruder C-c
tmux kill-window -t firstmate:intruder 2>/dev/null || true

# ---------------- B. relaunch through the control plane ----------------
gen_before=$(current_gen)
out=$(fm_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note "Live check relaunch: reply with the single word ready." 2>&1) \
  || die "relaunch failed: $out"
echo "# relaunch: $(printf '%s' "$out" | tail -1 | ph)"
new_conv() { turn_ended_now && [ "$(current_gen)" != "$gen_before" ] && [ "$(record_get transcript)" != "$T1" ]; }
wait_for 120 new_conv || die "relaunched scout never finished a turn in a new conversation; screen: $(screen)"
T2=$(record_get transcript)
mentions_brief "$T2" && die "relaunched scout got the reminder before any compaction"
out=$(fm_env "$ROOT/bin/fm-send.sh" "$ID" "/compact" 2>&1) || die "compact request: $out"
wait_for 120 compact_reminder_text "$T2" >/dev/null || die "relaunched scout: no reminder after compaction; screen: $(screen)"
pass "B relaunched scout (fm-control relaunch): no reminder at its start, reminder after /compact"
echo "# all compaction-reminder live checks passed"
