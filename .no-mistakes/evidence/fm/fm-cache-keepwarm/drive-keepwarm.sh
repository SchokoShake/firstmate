#!/usr/bin/env bash
# Live driver for bin/fm-claude-keepwarm.sh, run the way Claude Code runs it:
# the exact Stop-hook command string registered in the change's tracked
# .claude/settings.json, executed with CLAUDE_PROJECT_DIR pointing at a
# disposable primary home (a plain git checkout holding a copy of the change's
# bin/, AGENTS.md and .claude/), with a Stop payload on stdin and a synthetic
# Claude Code transcript. The lock holder is a fake harness: a bash symlink
# named "claude", which is what the session-lock lib recognizes by command name.
# FM_CLAUDE_KEEPWARM_TTL (the script's documented test seam) shrinks the hour
# to 12 seconds so the derived interval/cap bounds run in real time.
# The hook command is not the last command of the fake harness shell, so bash
# forks it instead of exec-ing it in place of the lock holder (as Claude Code
# also runs a hook as a child of its own process).
# Usage: drive-keepwarm.sh <worktree> <workdir>
set -u
SRC=$1
WORK=$2
mkdir -p "$WORK"
FAKEBIN="$WORK/fakebin"; mkdir -p "$FAKEBIN"; ln -sf /bin/bash "$FAKEBIN/claude"
HOOK_CMD=$(jq -r '.hooks.Stop[].hooks[] | select(.command | test("fm-claude-keepwarm")) | .command' "$SRC/.claude/settings.json")
HOOK_ASYNC=$(jq -r '.hooks.Stop[].hooks[] | select(.command | test("fm-claude-keepwarm")) | .asyncRewake' "$SRC/.claude/settings.json")
HOOK_TIMEOUT=$(jq -r '.hooks.Stop[].hooks[] | select(.command | test("fm-claude-keepwarm")) | .timeout' "$SRC/.claude/settings.json")
echo "registered Stop command: $HOOK_CMD"
echo "registered asyncRewake=$HOOK_ASYNC timeout=$HOOK_TIMEOUT"
echo "Stop hook entries registered (same Stop array): $(jq -r '[.hooks.Stop[].hooks[].command | capture("bin/(?<s>[^ ]+)$").s] | join(", ")' "$SRC/.claude/settings.json")"

PASS=0; FAILN=0
ok() { PASS=$((PASS+1)); echo "PASS: $*"; }
bad() { FAILN=$((FAILN+1)); echo "FAIL: $*"; }

new_home() {  # <name>
  local h="$WORK/$1"
  rm -rf "$h"; mkdir -p "$h"
  cp -r "$SRC/bin" "$h/bin"; cp "$SRC/AGENTS.md" "$h/"; mkdir -p "$h/.claude"; cp "$SRC/.claude/settings.json" "$h/.claude/"
  git init -q "$h"; git -C "$h" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  mkdir -p "$h/state" "$h/config"
  printf '%s\n' "$h"
}
iso() { date -u +%Y-%m-%dT%H:%M:%S.000Z; }
req() {  # <transcript> <1h> <5m> [entrypoint]
  printf '{"isSidechain":false,"type":"assistant","entrypoint":"%s","timestamp":"%s","message":{"usage":{"cache_read_input_tokens":250000,"cache_creation":{"ephemeral_1h_input_tokens":%s,"ephemeral_5m_input_tokens":%s}}}}\n' "${4:-cli}" "$(iso)" "$2" "$3" >> "$1"
}
user_turn() { printf '{"isSidechain":false,"type":"user","entrypoint":"cli","timestamp":"%s","message":{"content":"real wake"}}\n' "$(iso)" >> "$1"; }

# Run the registered command once, as a Stop of the fake harness holding the lock.
stop_hook() {  # <home> <transcript> <out> [env...]
  local h=$1 t=$2 o=$3; shift 3
  printf '{"session_id":"sess-live","transcript_path":"%s","hook_event_name":"Stop","stop_hook_active":false}\n' "$t" \
    | env -u CLAUDECODE -u GROK_AGENT -u GROK_HOOK_EVENT CLAUDE_CODE_ENTRYPOINT=cli FM_CLAUDE_KEEPWARM_TTL=12 FM_CLAUDE_KEEPWARM_POLL=1 \
        "$@" CLAUDE_PROJECT_DIR="$h" FM_HOME="$h" HOOK_CMD="$HOOK_CMD" "$FAKEBIN/claude" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        sh -c "$HOOK_CMD"; exit $?' > "$o.stdout" 2> "$o.stderr"
}

echo; echo "== K1 idle one-hour-tier session, default interval (TTL*5/6 = 10s of a 12s hour) =="
H=$(new_home k1); T="$H/session.jsonl"; req "$T" 2199 0
s=$(date +%s); stop_hook "$H" "$T" "$WORK/k1"; rc=$?; e=$(( $(date +%s) - s ))
echo "exit=$rc elapsed=${e}s"; echo "--- stderr (delivered to the model as Stop hook feedback):"; cat "$WORK/k1.stderr"; echo "--- stdout bytes: $(wc -c < "$WORK/k1.stdout")"
echo "--- state/.claude-keepwarm.log:"; cat "$H/state/.claude-keepwarm.log"; echo "--- chain:"; cat "$H/state/.claude-keepwarm-chain"
echo "--- state files: $(cd "$H/state" && ls -A | tr '\n' ' ')"
{ [ $rc -eq 2 ] && [ $e -ge 10 ] && [ $e -le 12 ] && [ ! -s "$WORK/k1.stdout" ] && [ "$(wc -l < "$WORK/k1.stderr")" -eq 2 ] \
  && grep -q 'reply exactly "Captain, shipshape." with no tool calls' "$WORK/k1.stderr"; } && ok "K1 fired once at ~10s with the 2-line banner" || bad "K1"

echo; echo "== K2 work flowing: a real turn starts before the deadline =="
H=$(new_home k2); T="$H/session.jsonl"; req "$T" 2199 0
stop_hook "$H" "$T" "$WORK/k2" & p=$!
sleep 5; user_turn "$T"; wait $p; rc=$?
echo "exit=$rc stderr_bytes=$(wc -c < "$WORK/k2.stderr") chain=$([ -e "$H/state/.claude-keepwarm-chain" ] && echo present || echo absent) log=$(cat "$H/state/.claude-keepwarm.log" 2>/dev/null || echo none)"
{ [ $rc -eq 0 ] && [ ! -s "$WORK/k2.stderr" ] && [ ! -e "$H/state/.claude-keepwarm-chain" ]; } && ok "K2 no-op while work flows" || bad "K2"

echo; echo "== K3 cap: CAP=24s of a 12s hour at the default 10s interval -> 2 keep-warm turns, then capped =="
H=$(new_home k3); T="$H/session.jsonl"; req "$T" 2199 0
fired=0; for round in 1 2 3 4; do
  stop_hook "$H" "$T" "$WORK/k3.$round" FM_CLAUDE_KEEPWARM_CAP=24; rc=$?
  echo "round $round exit=$rc"
  [ $rc -eq 2 ] || break
  fired=$((fired+1)); req "$T" 340 0   # the keep-warm turn's own request: reads the cache, writes ~340 tokens
done
echo "--- log:"; cat "$H/state/.claude-keepwarm.log"
{ [ $fired -eq 2 ] && [ $rc -eq 0 ] && grep -q ' capped idle=' "$H/state/.claude-keepwarm.log" && [ ! -s "$WORK/k3.$round.stderr" ]; } && ok "K3 stretch stops at the cap after 2 turns" || bad "K3 fired=$fired"

echo; echo "== K4 away mode: state/.afk present at the Stop, and .afk appearing mid-sleep =="
H=$(new_home k4); T="$H/session.jsonl"; req "$T" 2199 0; : > "$H/state/.afk"
s=$(date +%s); stop_hook "$H" "$T" "$WORK/k4a"; rc=$?; e=$(( $(date +%s) - s ))
echo "afk-at-stop exit=$rc elapsed=${e}s stderr_bytes=$(wc -c < "$WORK/k4a.stderr")"
r1=$rc; e1=$e; rm -f "$H/state/.afk"
stop_hook "$H" "$T" "$WORK/k4b" & p=$!; sleep 3; : > "$H/state/.afk"; wait $p; rc=$?
echo "afk-mid-sleep exit=$rc stderr_bytes=$(wc -c < "$WORK/k4b.stderr") chain=$([ -e "$H/state/.claude-keepwarm-chain" ] && echo present || echo absent)"
{ [ $r1 -eq 0 ] && [ $e1 -le 2 ] && [ ! -s "$WORK/k4a.stderr" ] && [ $rc -eq 0 ] && [ ! -s "$WORK/k4b.stderr" ] && [ ! -e "$H/state/.claude-keepwarm-chain" ]; } && ok "K4 away mode stands down" || bad "K4"

echo; echo "== K5 config/claude-keepwarm.env: switch off written as the docs show it (comment, quotes, export) =="
for line in 'FM_CLAUDE_KEEPWARM=off # Claude prompt-cache keep-warm switch; overrides config/claude-keepwarm.env' \
            'FM_CLAUDE_KEEPWARM="off"' "export FM_CLAUDE_KEEPWARM='off'   # quiet" 'FM_CLAUDE_KEEPWARM=OFF'; do
  H=$(new_home k5); T="$H/session.jsonl"; req "$T" 2199 0; printf '%s\n' "$line" > "$H/config/claude-keepwarm.env"
  s=$(date +%s); stop_hook "$H" "$T" "$WORK/k5"; rc=$?; e=$(( $(date +%s) - s ))
  echo "line [$line] -> exit=$rc elapsed=${e}s stderr_bytes=$(wc -c < "$WORK/k5.stderr")"
  { [ $rc -eq 0 ] && [ ! -s "$WORK/k5.stderr" ] && [ $e -le 2 ]; } && ok "K5 off via [$line]" || bad "K5 [$line]"
done
H=$(new_home k5i); T="$H/session.jsonl"; req "$T" 2199 0
printf 'FM_CLAUDE_KEEPWARM=on\nFM_CLAUDE_KEEPWARM_INTERVAL="3"  # three seconds of a 12s hour\n' > "$H/config/claude-keepwarm.env"
s=$(date +%s); stop_hook "$H" "$T" "$WORK/k5i"; rc=$?; e=$(( $(date +%s) - s ))
echo "interval=3 from file -> exit=$rc elapsed=${e}s log: $(tail -n1 "$H/state/.claude-keepwarm.log")"
{ [ $rc -eq 2 ] && [ $e -ge 3 ] && [ $e -le 5 ]; } && ok "K5 interval from config file honored" || bad "K5 interval"
H=$(new_home k5e); T="$H/session.jsonl"; req "$T" 2199 0; printf 'FM_CLAUDE_KEEPWARM=off\n' > "$H/config/claude-keepwarm.env"
stop_hook "$H" "$T" "$WORK/k5e" FM_CLAUDE_KEEPWARM=on FM_CLAUDE_KEEPWARM_INTERVAL=2; rc=$?
echo "env on overrides file off -> exit=$rc"; [ $rc -eq 2 ] && ok "K5 environment overrides the file" || bad "K5 env override"
H=$(new_home k5r); T="$H/session.jsonl"; req "$T" 2199 0; printf 'FM_CLAUDE_KEEPWARM_INTERVAL=99999\nFM_CLAUDE_KEEPWARM_CAP=5\n' > "$H/config/claude-keepwarm.env"
s=$(date +%s); stop_hook "$H" "$T" "$WORK/k5r"; rc=$?; e=$(( $(date +%s) - s ))
echo "out-of-range interval and cap -> exit=$rc elapsed=${e}s log: $(tail -n1 "$H/state/.claude-keepwarm.log")"
{ [ $rc -eq 2 ] && [ $e -ge 10 ] && [ $e -le 12 ]; } && ok "K5 out-of-range values fall back to defaults (10s interval, 144s cap)" || bad "K5 range fallback"

echo; echo "== K6 non-interactive and five-minute-tier sessions stand down within seconds =="
H=$(new_home k6); T="$H/session.jsonl"; req "$T" 2199 0 sdk-cli
s=$(date +%s); stop_hook "$H" "$T" "$WORK/k6a"; rc=$?; e=$(( $(date +%s) - s ))
echo "claude -p transcript (entrypoint sdk-cli) -> exit=$rc elapsed=${e}s log: $(tail -n1 "$H/state/.claude-keepwarm.log")"
{ [ $rc -eq 0 ] && [ $e -le 2 ] && grep -q 'standdown reason=not-interactive' "$H/state/.claude-keepwarm.log"; } && ok "K6 print-mode transcript stands down" || bad "K6 sdk-cli"
s=$(date +%s); stop_hook "$H" "$T" "$WORK/k6b" CLAUDE_CODE_ENTRYPOINT=sdk-cli; rc=$?; e=$(( $(date +%s) - s ))
echo "CLAUDE_CODE_ENTRYPOINT=sdk-cli -> exit=$rc elapsed=${e}s"; { [ $rc -eq 0 ] && [ $e -le 1 ]; } && ok "K6 sdk entrypoint env exits at once" || bad "K6 env"
H=$(new_home k6c); T="$H/session.jsonl"; req "$T" 0 2199
s=$(date +%s); stop_hook "$H" "$T" "$WORK/k6c"; rc=$?; e=$(( $(date +%s) - s ))
echo "five-minute tier -> exit=$rc elapsed=${e}s log: $(tail -n1 "$H/state/.claude-keepwarm.log")"
{ [ $rc -eq 0 ] && [ $e -le 2 ] && grep -q 'standdown reason=cache-5m' "$H/state/.claude-keepwarm.log"; } && ok "K6 five-minute tier stands down" || bad "K6 5m"

echo; echo "== K7 non-Claude harnesses: the registered command is inert under Grok, and under a Cursor payload =="
H=$(new_home k7); T="$H/session.jsonl"; req "$T" 2199 0
stop_hook "$H" "$T" "$WORK/k7a" GROK_HOOK_EVENT=Stop; rc=$?
echo "GROK_HOOK_EVENT set -> exit=$rc owner=$([ -e "$H/state/.claude-keepwarm-owner" ] && echo taken || echo untouched)"
{ [ $rc -eq 0 ] && [ ! -e "$H/state/.claude-keepwarm-owner" ]; } && ok "K7 Grok inert" || bad "K7 grok"
printf '{"cursor_version":"2026.08.11","session_id":"c","transcript_path":"%s"}\n' "$T" \
  | env -u CLAUDECODE CLAUDE_CODE_ENTRYPOINT=cli FM_CLAUDE_KEEPWARM_TTL=12 CLAUDE_PROJECT_DIR="$H" FM_HOME="$H" HOOK_CMD="$HOOK_CMD" \
    "$FAKEBIN/claude" -c 'printf "%s\n" "$$" > "$FM_HOME/state/.lock"; sh -c "$HOOK_CMD"; exit $?' > "$WORK/k7b.out" 2>&1; rc=$?
echo "Cursor payload -> exit=$rc output_bytes=$(wc -c < "$WORK/k7b.out") owner=$([ -e "$H/state/.claude-keepwarm-owner" ] && echo taken || echo untouched)"
{ [ $rc -eq 0 ] && [ ! -e "$H/state/.claude-keepwarm-owner" ]; } && ok "K7 Cursor payload inert" || bad "K7 cursor"
echo "other harness registrations mentioning keepwarm: $(grep -rl 'keepwarm' "$SRC/.cursor" "$SRC/.codex" "$SRC/.grok" "$SRC/.pi" "$SRC/.opencode" 2>/dev/null | wc -l)"

echo; echo "== K8 session that does not hold the lock stays inert =="
H=$(new_home k8); T="$H/session.jsonl"; req "$T" 2199 0; echo 1 > "$H/state/.lock"
printf '{"session_id":"s","transcript_path":"%s"}\n' "$T" | env -u CLAUDECODE CLAUDE_CODE_ENTRYPOINT=cli FM_CLAUDE_KEEPWARM_TTL=12 CLAUDE_PROJECT_DIR="$H" FM_HOME="$H" HOOK_CMD="$HOOK_CMD" \
  "$FAKEBIN/claude" -c 'sh -c "$HOOK_CMD"; exit $?' > "$WORK/k8.out" 2>&1; rc=$?
echo "lock held by pid 1 -> exit=$rc owner=$([ -e "$H/state/.claude-keepwarm-owner" ] && echo taken || echo untouched)"
{ [ $rc -eq 0 ] && [ ! -e "$H/state/.claude-keepwarm-owner" ]; } && ok "K8 inert without lock" || bad "K8"

echo; echo "TOTAL pass=$PASS fail=$FAILN"
[ $FAILN -eq 0 ]
