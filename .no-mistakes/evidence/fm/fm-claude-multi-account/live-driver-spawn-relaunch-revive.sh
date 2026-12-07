#!/usr/bin/env bash
# Live driver: runs firstmate's real fm-spawn.sh / fm-control.sh on a PRIVATE
# tmux server (-L socket) in a scratch firstmate home, with fake Claude login
# folders and a stand-in `claude` that only records which login folder and
# which login variables (set/unset, never values) it was started with.
# Never touches ~/.claude: HOME is a scratch folder for every process here.
set -u
ROOT=${ROOT:?}
EVID=${EVID:?}
. "$ROOT/tests/lib.sh"
trap - EXIT INT TERM

REAL_TMUX=$(command -v tmux)
LAB=$(mktemp -d /tmp/fm-acct-live.XXXXXX)
LAB=$(cd "$LAB" && pwd -P)
SOCKET="fm-acct-live-$$"
HOME_DIR="$LAB/fmhome"; STATE_DIR="$HOME_DIR/state"
PROJ_DIR="$LAB/proj"; WT="$LAB/pool/1/wt"; WT2="$LAB/pool/2/wt"; CUR_WT="$WT"
FAKEHOME="$LAB/fakehome"; OWN="$LAB/own-login"
LOGINS="$LAB/logins"; CLAUDE_LOG="$LAB/claude-launches.log"
RESULTS="$EVID/live-results.txt"; : > "$RESULTS"
TRANSCRIPT="$EVID/live-transcript.txt"; : > "$TRANSCRIPT"
echo "LAB=$LAB" >> "$TRANSCRIPT"

cleanup() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  rm -f -- "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$SOCKET"
  [ "${KEEP_LAB:-0}" = 1 ] || rm -rf -- "$LAB"
}
trap cleanup EXIT

ok()  { printf 'PASS %s\n' "$1" | tee -a "$RESULTS"; }
bad() { printf 'FAIL %s\n' "$1" | tee -a "$RESULTS"; }
log() { printf '%s\n' "$*" >> "$TRANSCRIPT"; }
run() {  # logs the command and its output
  local out rc
  log "\$ $*"
  out=$("$@" 2>&1); rc=$?
  log "$out"; log "[exit $rc]"; log ""
  RUN_OUT=$out; RUN_RC=$rc
}

unset TMUX TMUX_PANE GOTMPDIR TRACEPARENT FM_AGENT_VIEW_TASK FM_TRACE_CONTEXT HERDR_ENV \
  CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_EXECPATH CLAUDE_CODE_SESSION_ID \
  CLAUDE_CODE_CHILD_SESSION CLAUDE_CODE_SESSION_ATTENDED CLAUDE_CODE_MESSAGING_SOCKET \
  CLAUDE_CODE_MESSAGING_TOKEN CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION CLAUDE_EFFORT CLAUDE_PID AI_AGENT \
  CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_SECURESTORAGE_CONFIG_DIR CLAUDE_CONFIG_DIR

mkdir -p "$LAB/shim" "$LAB/bin" "$HOME_DIR/projects" "$STATE_DIR" "$HOME_DIR/config" \
  "$FAKEHOME" "$OWN" "$LOGINS/work" "$LOGINS/spare" "$LAB/pool"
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
# Stand-in claude: #!/bin/bash so its process name is `claude` (the tmux
# liveness classifier sees an agent). Records only the folder and whether each
# login variable is set; it never prints a value of a login variable.
cat > "$LAB/bin/claude" <<SH
#!/bin/bash
v() { if [ -n "\${!1+x}" ]; then printf '%s=set' "\$1"; else printf '%s=unset' "\$1"; fi; }
line="launch pid=\$\$ cwd=\$PWD CLAUDE_CONFIG_DIR=\${CLAUDE_CONFIG_DIR:-<unset>} \$(v CLAUDE_CODE_OAUTH_TOKEN) \$(v ANTHROPIC_API_KEY) \$(v ANTHROPIC_AUTH_TOKEN) \$(v CLAUDE_SECURESTORAGE_CONFIG_DIR) args1=\${1:-} \${2:-} \${3:-}"
printf '%s\n' "\$line" >> "$CLAUDE_LOG"
echo "FAKE-CLAUDE running; login folder: \${CLAUDE_CONFIG_DIR:-<unset: ~/.claude>}"
echo "\$(v CLAUDE_CODE_OAUTH_TOKEN) \$(v ANTHROPIC_API_KEY)"
while IFS= read -r l; do case "\$l" in */exit*) echo bye; exit 0 ;; esac; done
SH
chmod +x "$LAB/bin/claude"
export PATH="$LAB/shim:$LAB/bin:$PATH"
export HOME="$FAKEHOME"
[ "$(command -v tmux)" = "$LAB/shim/tmux" ] || { echo "shim not first"; exit 1; }

fm_git_worktree "$PROJ_DIR" "$WT" "task-acct" >/dev/null 2>&1 || { echo "repo setup failed"; exit 1; }
mkdir -p "$LAB/pool/2"; git -C "$PROJ_DIR" worktree add --quiet -b task-acct2 "$WT2" >/dev/null 2>&1 || { echo "wt2 failed"; exit 1; }
printf 'claude\n' > "$HOME_DIR/config/crew-harness"
printf 'tmux\n' > "$HOME_DIR/config/backend" 2>/dev/null || true
printf '%s\n' "$$" > "$STATE_DIR/.lock"
printf '%s off\n' "$$" > "$STATE_DIR/.trace-context-effective"
touch "$STATE_DIR/.last-watcher-beat"
printf 'work %s\nspare %s\n' "$LOGINS/work" "$LOGINS/spare" > "$HOME_DIR/config/claude-accounts"

# The terminal server carries firstmate's inherited login variables (fake
# values), exactly what a named subscription's launch must clear.
env CLAUDE_CODE_OAUTH_TOKEN=fake-not-a-token ANTHROPIC_API_KEY=fake-not-a-key \
  tmux new-session -d -s firstmate -n w0 -x 200 -y 50 "bash --norc --noprofile" || { echo "tmux failed"; exit 1; }
tmux set-option -g default-command "bash --norc --noprofile"

fm_env() {
  env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_BACKEND=tmux \
    FM_STATE_OVERRIDE="$STATE_DIR" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$CUR_WT" FM_CONTROL_LAUNCH_WAIT=30 FM_CONTROL_NM_TIMEOUT=5 \
    CLAUDE_CONFIG_DIR="$OWN" "$@"
}
brief() { mkdir -p "$HOME_DIR/data/$1"; printf 'brief for %s\n' "$1" > "$HOME_DIR/data/$1/brief.md"; }
lease() {  # rewrites the pool state from every task record
  local f entries='' w h n
  : > "$LAB/pool/treehouse-state.lock"
  for f in "$STATE_DIR"/*.meta; do
    [ -f "$f" ] || continue
    w=$(sed -n 's/^worktree=//p' "$f" | tail -n1); h=$(sed -n 's/^lease_holder=//p' "$f" | tail -n1)
    n=$(basename "$(dirname "$w")")
    entries="${entries:+$entries,}{\"name\":\"$n\",\"path\":\"$w\",\"leased\":true,\"lease_holder\":\"$h\"}"
  done
  printf '{"worktrees":[%s]}\n' "$entries" > "$LAB/pool/treehouse-state.json"
}
target() { sed -n 's/^window=//p' "$STATE_DIR/$1.meta" | tail -n 1; }
screen() { tmux capture-pane -p -t "$(target "$1")" 2>/dev/null; }
launches() { wc -l < "$CLAUDE_LOG" 2>/dev/null || echo 0; }
wait_launch() {  # <count>
  local i=0; until [ "$(launches)" -ge "$1" ]; do i=$((i+1)); [ "$i" -lt 60 ] || return 1; sleep 0.5; done
}
last_launch() { tail -n 1 "$CLAUDE_LOG"; }
snap() {  # <label> <id>
  { echo "=== tmux screen: $1 ==="; screen "$2"; echo; } >> "$EVID/live-screens.txt"
}
: > "$EVID/live-screens.txt"
: > "$CLAUDE_LOG"

# ---------------- S3: spawn on a named subscription ----------------
ID=acct-live-a1
brief "$ID"
run fm_env "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJ_DIR" --mode no-mistakes --yolo off --account work
spawn_out=$RUN_OUT; spawn_rc=$RUN_RC
if [ "$spawn_rc" -eq 0 ] && wait_launch 1; then
  lease "$ID"
  sleep 1; snap "spawn --account work" "$ID"
  L=$(last_launch); log "claude saw: $L"
  log "meta:"; log "$(grep -E '^(harness|account|account_dir|window)=' "$STATE_DIR/$ID.meta")"
  if [[ "$L" == *"CLAUDE_CONFIG_DIR=$LOGINS/work "* && "$L" == *"CLAUDE_CODE_OAUTH_TOKEN=unset ANTHROPIC_API_KEY=unset"* ]] \
    && grep -qx "account=work" "$STATE_DIR/$ID.meta" && grep -qx "account_dir=$LOGINS/work" "$STATE_DIR/$ID.meta" \
    && [[ "$spawn_out" == *" account=work"* ]]; then
    ok "S3 spawn --account work: claude runs in the work folder, inherited login vars cleared, record keeps account=work"
  else bad "S3 spawn --account work: $L"; fi
else bad "S3 spawn --account work failed rc=$spawn_rc: $spawn_out"; fi

# ---------------- S5: relaunch keeps the recorded subscription, even after the registry moves the name ----------------
printf 'work %s\nspare %s\n' "$LOGINS/spare" "$LOGINS/work" > "$LAB/claude-accounts.swapped"
cp "$HOME_DIR/config/claude-accounts" "$LAB/claude-accounts.orig"
printf 'work %s\nspare %s\n' "$LOGINS/work-moved" "$LOGINS/spare" > "$HOME_DIR/config/claude-accounts"
mkdir -p "$LOGINS/work-moved"
n=$(launches)
run fm_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note "live check: relaunch keeps its login"
rel_out=$RUN_OUT; rel_rc=$RUN_RC
if [ "$rel_rc" -eq 0 ] && wait_launch $((n+1)); then
  sleep 1; snap "relaunch (no --account), registry since repointed 'work'" "$ID"
  L=$(last_launch); log "claude saw: $L"
  if [[ "$L" == *"CLAUDE_CONFIG_DIR=$LOGINS/work "* && "$L" == *"CLAUDE_CODE_OAUTH_TOKEN=unset"* && "$rel_out" == *" account=work "* ]] \
    && grep -qx "account_dir=$LOGINS/work" "$STATE_DIR/$ID.meta"; then
    ok "S5 relaunch keeps the exact recorded work folder (registry repointed 'work' meanwhile) and reports account=work"
  else bad "S5 relaunch: $L / $rel_out"; fi
else bad "S5 relaunch failed rc=$rel_rc: $rel_out"; fi
cp "$LAB/claude-accounts.orig" "$HOME_DIR/config/claude-accounts"

# ---------------- S6: relaunch --account spare moves; --account to codex refuses before stopping ----------------
n=$(launches)
run fm_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --account spare --note "live check: move to spare"
if [ "$RUN_RC" -eq 0 ] && wait_launch $((n+1)); then
  L=$(last_launch); log "claude saw: $L"
  if [[ "$L" == *"CLAUDE_CONFIG_DIR=$LOGINS/spare "* && "$L" == *"CLAUDE_CODE_OAUTH_TOKEN=unset"* && "$RUN_OUT" == *" account=spare "* ]] \
    && grep -qx "account=spare" "$STATE_DIR/$ID.meta" && grep -qx "account_dir=$LOGINS/spare" "$STATE_DIR/$ID.meta"; then
    ok "S6a relaunch --account spare moves the worker to the spare folder and records account=spare"
  else bad "S6a relaunch --account spare: $L"; fi
else bad "S6a relaunch --account spare rc=$RUN_RC: $RUN_OUT"; fi
n=$(launches)
run fm_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --account nope --note "x"
r1=$RUN_RC; o1=$RUN_OUT
run fm_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --harness codex --account spare --note "x"
r2=$RUN_RC; o2=$RUN_OUT
sleep 1
state=$(tmux display-message -p -t "$(target "$ID")" '#{pane_current_command}')
if [ "$r1" -ne 0 ] && [[ "$o1" == *"unknown account 'nope'"* ]] && [ "$r2" -ne 0 ] && [[ "$o2" == *"cannot apply to harness 'codex'"* ]] \
  && [ "$(launches)" -eq "$n" ] && grep -qx "account=spare" "$STATE_DIR/$ID.meta"; then
  ok "S6b relaunch --account nope / --harness codex --account refuse; the running worker is untouched (no new launch, pane cmd=$state)"
else bad "S6b relaunch refusals: r1=$r1 r2=$r2 launches $(launches) vs $n / $o1 / $o2"; fi

# ---------------- S7: revive keeps the subscription ----------------
tmux send-keys -t "$(target "$ID")" -l "/exit"; tmux send-keys -t "$(target "$ID")" Enter
sleep 2
n=$(launches)
run fm_env "$ROOT/bin/fm-control.sh" revive "$ID"
rev_out=$RUN_OUT; rev_rc=$RUN_RC
if [ "$rev_rc" -eq 0 ] && wait_launch $((n+1)); then
  sleep 1; snap "revive after the agent exited" "$ID"
  L=$(last_launch); log "claude saw: $L"
  if [[ "$L" == *"CLAUDE_CONFIG_DIR=$LOGINS/spare "* && "$L" == *"CLAUDE_CODE_OAUTH_TOKEN=unset"* && "$rev_out" == *" account=spare "* ]]; then
    ok "S7 revive brings the worker back on its recorded subscription (spare folder, login vars cleared, report account=spare)"
  else bad "S7 revive: $L / $rev_out"; fi
else bad "S7 revive rc=$rev_rc: $rev_out"; fi

# ---------------- S8: recorded folder gone -> relaunch and revive refuse before touching the agent ----------------
REC_DIR=$(sed -n 's/^account_dir=//p' "$STATE_DIR/$ID.meta" | tail -n1)
log "S8: moving recorded login folder $REC_DIR away"
mv "$REC_DIR" "$REC_DIR.away"
n=$(launches)
run fm_env "$ROOT/bin/fm-control.sh" "$ID" relaunch --note "x"
r1=$RUN_RC; o1=$RUN_OUT
alive=$(tmux display-message -p -t "$(target "$ID")" '#{pane_current_command}')
tmux send-keys -t "$(target "$ID")" -l "/exit"; tmux send-keys -t "$(target "$ID")" Enter
sleep 2
run fm_env "$ROOT/bin/fm-control.sh" revive "$ID"
r2=$RUN_RC; o2=$RUN_OUT
if [ "$r1" -ne 0 ] && [[ "$o1" == *"no longer exists; pass --account <name>"* ]] \
  && [ "$r2" -ne 0 ] && [[ "$o2" == *"no longer exists; a revive stays on the login its conversations live in"* ]] \
  && [ "$(launches)" -eq "$n" ]; then
  ok "S8 gone login folder: relaunch refuses with the --account hint while the agent keeps running (pane cmd before exit=$alive); revive refuses with the restore-or-respawn hint; nothing launched"
else bad "S8 gone folder: r1=$r1 r2=$r2 / $o1 / $o2"; fi
mv "$REC_DIR.away" "$REC_DIR"

# ---------------- S4: spawn without --account is unchanged ----------------
tmux kill-window -t "$(target "$ID")" 2>/dev/null || true
ID2=acct-live-b2
brief "$ID2"
CUR_WT="$WT2"
n=$(launches)
run fm_env "$ROOT/bin/fm-spawn.sh" "$ID2" "$PROJ_DIR" --mode no-mistakes --yolo off
o=$RUN_OUT
if [ "$RUN_RC" -eq 0 ] && wait_launch $((n+1)); then
  lease "$ID2"; sleep 1; snap "spawn without --account" "$ID2"
  L=$(last_launch); log "claude saw: $L"
  if [[ "$L" == *"CLAUDE_CONFIG_DIR=$OWN "* && "$L" == *"CLAUDE_CODE_OAUTH_TOKEN=set ANTHROPIC_API_KEY=set"* ]] \
    && ! grep -q '^account' "$STATE_DIR/$ID2.meta" && [[ "$o" != *"account="* ]]; then
    ok "S4 spawn without --account: claude gets firstmate's own forwarded folder, inherited env untouched, no account lines in the record"
  else bad "S4 no-account spawn: $L"; fi
  n=$(launches)
  run fm_env "$ROOT/bin/fm-control.sh" "$ID2" relaunch --note "plain relaunch"
  if [ "$RUN_RC" -eq 0 ] && wait_launch $((n+1)) && [[ "$(last_launch)" == *"CLAUDE_CONFIG_DIR=$OWN "* ]] && ! grep -q '^account' "$STATE_DIR/$ID2.meta"; then
    ok "S4b relaunch of a default-login worker stays on firstmate's own folder with no account record"
  else bad "S4b default relaunch: $RUN_OUT / $(last_launch)"; fi
  tmux kill-window -t "$(target "$ID2")" 2>/dev/null || true
else bad "S4 no-account spawn rc=$RUN_RC: $o"; fi

# ---------------- S9: spawn refusals leave nothing behind ----------------
ID3=acct-live-c3
brief "$ID3"
before_windows=$(tmux list-windows -t firstmate -F '#{window_name}' | sort | tr '\n' ' ')
n=$(launches)
run fm_env "$ROOT/bin/fm-spawn.sh" "$ID3" "$PROJ_DIR" --mode no-mistakes --yolo off --account nope
a=$RUN_RC; ao=$RUN_OUT
run fm_env "$ROOT/bin/fm-spawn.sh" "$ID3" "$PROJ_DIR" --mode no-mistakes --yolo off --harness codex --account work
b=$RUN_RC; bo=$RUN_OUT
after_windows=$(tmux list-windows -t firstmate -F '#{window_name}' | sort | tr '\n' ' ')
if [ "$a" -ne 0 ] && [[ "$ao" == *"unknown account 'nope'"* ]] && [ "$b" -ne 0 ] && [[ "$bo" == *"applies only to the claude harness"* ]] \
  && [ ! -e "$STATE_DIR/$ID3.meta" ] && [ "$before_windows" = "$after_windows" ] && [ "$(launches)" -eq "$n" ]; then
  ok "S9 spawn refuses an unknown account and an account on codex; no record, no tmux window, no launch"
else bad "S9 refusals: a=$a b=$b windows '$before_windows' -> '$after_windows' / $ao / $bo"; fi

cp "$CLAUDE_LOG" "$EVID/live-claude-launches.log"
for f in "$STATE_DIR"/acct-live-a1.meta; do { echo "=== $f (selected keys) ==="; grep -E '^(harness|kind|model|effort|account|account_dir|window|backend)=' "$f"; } >> "$EVID/live-meta.txt"; done
ls "$STATE_DIR" >> "$TRANSCRIPT"
for j in "$STATE_DIR"/*relaunch* "$STATE_DIR"/*control*; do [ -f "$j" ] && { echo "=== $j ==="; grep -E '^(phase|from_account|to_account|verb|from_harness|to_harness)=' "$j"; } >> "$EVID/live-meta.txt"; done
echo "done" >> "$RESULTS"
