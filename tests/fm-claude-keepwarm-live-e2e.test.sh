#!/usr/bin/env bash
# Opt-in credentialed Claude live regression for the prompt-cache keep-warm
# (bin/fm-claude-keepwarm.sh), run through its real tracked Stop registration.
#
# The keep-warm's verdicts come from things Claude Code emits, so this proves
# them against the installed Claude Code rather than a stub:
#   1. interactive, one-hour tier: the Stop payload carries the session id and
#      transcript path; the transcript carries the launch mark, cache-write tier,
#      and timestamps the hook reads; every exit-2 notice starts a turn that
#      reads the cache instead of rewriting it and answers with the fixed reply
#      and no tool call; a run longer than Claude Code's consecutive Stop-block
#      cap is never cut short by it; and the run stops at the keep-warm's own cap.
#   2. interactive, five-minute tier: the hook stands down at once.
#   3. print mode (claude -p), one-hour tier: the hook stands down at once, so
#      the run exits instead of waiting on it.
# Each phase forces its cache tier through Claude Code's own TTL controls, so
# the result does not depend on how this machine's account is billed.
#
# The test seams shrink the one-hour lifetime to seconds: a small model, a few
# dozen tiny turns, a few cents. The project and FM_HOME are isolated, no MCP
# server or user setting loads, inherited FM_*, CLAUDE*, and TMUX* variables are
# cleared, and tmux runs on a private socket. Claude keeps using its existing
# authentication and records the lab sessions where it records any session.
#
#   FM_CLAUDE_KEEPWARM_LIVE_E2E=1 tests/fm-claude-keepwarm-live-e2e.test.sh
#
# FM_CLAUDE_KEEPWARM_LIVE_MODEL picks the model (default haiku), and
# FM_CLAUDE_KEEPWARM_LIVE_KEEP_LAB=1 keeps the lab for inspection.
set -u

if [ "${FM_CLAUDE_KEEPWARM_LIVE_E2E:-0}" != 1 ]; then
  echo "skip: set FM_CLAUDE_KEEPWARM_LIVE_E2E=1 to run the Claude prompt-cache keep-warm live regression"
  exit 0
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}
note() { printf '# %s\n' "$1"; }

command -v claude >/dev/null 2>&1 || fail "claude not found; this regression needs the installed Claude Code"
for tool in jq git tmux timeout; do
  command -v "$tool" >/dev/null 2>&1 || fail "$tool not found"
done
CLAUDE_VERSION=$(claude --version 2>/dev/null | head -n 1)
MODEL=${FM_CLAUDE_KEEPWARM_LIVE_MODEL:-haiku}
[ -n "$CLAUDE_VERSION" ] || fail "claude --version printed nothing"
note "claude $CLAUDE_VERSION; model $MODEL"

UNSET_ARGS=(-u FM_HOME)
while IFS= read -r name; do
  UNSET_ARGS+=(-u "$name")
done < <(compgen -e | grep -E '^(FM_|CLAUDE|TMUX)' | grep -vx CLAUDE_CONFIG_DIR)

LAB="$ROOT/.claude-keepwarm-live-e2e.$$"
PROJECT="$LAB/project"
SOCKET="fm-keepwarm-live-$$"
SEAMS=(FM_CLAUDE_KEEPWARM_TTL=12 FM_CLAUDE_KEEPWARM_INTERVAL=2 FM_CLAUDE_KEEPWARM_CAP=120
  FM_CLAUDE_KEEPWARM_POLL=1 CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false)
PROMPT='Reply with exactly READY and nothing else.'
cleanup() {
  env "${UNSET_ARGS[@]}" tmux -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  if [ "${FM_CLAUDE_KEEPWARM_LIVE_KEEP_LAB:-0}" = 1 ]; then
    note "lab kept at $LAB"
  else
    rm -rf "$LAB"
  fi
}
trap cleanup EXIT INT TERM

mkdir -p "$LAB"
# A git clone carries only committed state, so copy the working-tree surfaces
# under test, as the other Claude live regressions do.
git clone -q "$ROOT" "$PROJECT" || fail "could not clone the lab project"
cp -R "$ROOT/bin/." "$PROJECT/bin/"
# A one-line project memory, so nothing but the notice itself tells the model
# what a keep-warm turn wants. The primary scope only needs the file to exist.
rm -f "$PROJECT/CLAUDE.md"
printf '# Keep-warm lab\n\nA disposable test project. Follow each message exactly.\n' > "$PROJECT/AGENTS.md"
ln -s AGENTS.md "$PROJECT/CLAUDE.md"

# The lab settings carry the keep-warm entry exactly as tracked, plus one
# lab-only session-open hook: it records the payload and acquires the session
# lock through the real bin/fm-lock.sh, as session start does in a real home.
ENTRY=$(jq -c '[.hooks.Stop[]?.hooks[]? | select((.command // "") | contains("bin/fm-claude-keepwarm.sh"))]' \
  "$ROOT/.claude/settings.json") || fail "could not read the tracked .claude/settings.json"
[ "$(printf '%s' "$ENTRY" | jq 'length')" = 1 ] \
  || fail "expected exactly one tracked keep-warm Stop entry, found: $ENTRY"
cat > "$PROJECT/bin/lab-session-open.sh" <<'SH'
#!/usr/bin/env bash
cat > "$FM_HOME/state/session-open.json"
printf '%s\n' "${CLAUDE_CODE_ENTRYPOINT-}" > "$FM_HOME/state/session-open.entrypoint"
exec "$CLAUDE_PROJECT_DIR"/bin/fm-lock.sh >/dev/null
SH
chmod +x "$PROJECT/bin/lab-session-open.sh"
jq -n --argjson stop "$ENTRY" '{
  hooks: {
    SessionStart: [{hooks: [{type: "command", command: "\"$CLAUDE_PROJECT_DIR\"/bin/lab-session-open.sh"}]}],
    Stop: [{hooks: $stop}]
  }
}' > "$PROJECT/.claude/settings.json" || fail "could not write the lab settings"

lab_tmux() { env "${UNSET_ARGS[@]}" tmux -L "$SOCKET" "$@"; }
capture() { lab_tmux capture-pane -p -t "$1" -S -400 2>/dev/null || true; }
send_line() {  # <session> <text>
  lab_tmux send-keys -t "$1" -l "$2"
  sleep 2
  lab_tmux send-keys -t "$1" Enter
}

# Prints the transcript path the session-open hook recorded for this phase.
session_transcript() {  # <phase>
  local path
  [ -s "$HOME_DIR/state/session-open.json" ] \
    || fail "phase $1: the session-open hook never ran, so the lab could not take its session lock"
  path=$(jq -r '.transcript_path // empty' "$HOME_DIR/state/session-open.json")
  [ -n "$path" ] && [ -f "$path" ] \
    || fail "phase $1: claude $CLAUDE_VERSION gave no readable transcript_path in its hook payload"
  printf '%s\n' "$path"
}

# interactive_phase <name> <ttl-env> <log-pattern> <seconds>: one isolated home
# and one interactive session in a private tmux pane, sent one prompt, then
# watched until the keep-warm log shows <log-pattern> or <seconds> pass.
interactive_phase() {
  local name=$1 ttl=$2 until=$3 limit=$4 session="kw-$1" n=0 e pane
  local env_args=()
  HOME_DIR="$LAB/$name-home"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config"
  for e in FM_HOME="$HOME_DIR" "$ttl" "${SEAMS[@]}"; do
    env_args+=(-e "$e")
  done
  lab_tmux new-session -d -s "$session" -c "$PROJECT" -x 200 -y 50 "${env_args[@]}" \
    "claude --model $MODEL --effort low --setting-sources project --strict-mcp-config" \
    || fail "phase $name: could not start an interactive claude $CLAUDE_VERSION session"
  # A folder Claude has not seen asks for trust before any hook fires. Claude
  # Code preselects "No, exit" there, so the trusting choice is a Down to
  # "Yes, I trust this folder" and then Enter (harness-adapters owns this fact);
  # the loop waits for the recorded open either way.
  while [ "$n" -lt 60 ] && [ ! -s "$HOME_DIR/state/session-open.json" ]; do
    pane=$(capture "$session")
    if printf '%s\n' "$pane" | grep -q '❯ *Yes, I trust'; then
      lab_tmux send-keys -t "$session" Enter
      sleep 3
    elif printf '%s\n' "$pane" | grep -q 'Yes, I trust'; then
      lab_tmux send-keys -t "$session" Down
      sleep 1
      continue
    fi
    sleep 2
    n=$((n + 1))
  done
  [ -s "$HOME_DIR/state/session-open.json" ] \
    || { capture "$session" >&2; fail "phase $name: the interactive session fired no session-open hook"; }
  sleep 5
  send_line "$session" "$PROMPT"
  n=0
  while [ "$n" -lt "$limit" ] && ! grep -q -- "$until" "$HOME_DIR/state/.claude-keepwarm.log" 2>/dev/null; do
    sleep 1
    n=$((n + 1))
  done
  grep -q -- "$until" "$HOME_DIR/state/.claude-keepwarm.log" 2>/dev/null \
    || { capture "$session" >&2; fail "phase $name: no '$until' within ${limit}s, log: $(cat "$HOME_DIR/state/.claude-keepwarm.log" 2>/dev/null)"; }
  # Let a turn already under way finish before the session goes away.
  sleep 10
  lab_tmux kill-session -t "$session" >/dev/null 2>&1 || true
  SESSION_TRANSCRIPT=$(session_transcript "$name")
}

# The main-thread cache-write tier totals of a transcript, as "<1h> <5m>".
tier_totals() {
  jq -R -r 'fromjson? | select(.type == "assistant" and .isSidechain != true)
    | .message.usage.cache_creation? // empty
    | "\(.ephemeral_1h_input_tokens // 0) \(.ephemeral_5m_input_tokens // 0)"' "$1" \
    | awk '{h += $1; m += $2} END {printf "%d %d\n", h, m}'
}

# The distinct launch marks on a transcript's main-thread assistant entries.
launch_marks() {
  jq -R -r 'fromjson? | select(.type == "assistant" and .isSidechain != true) | .entrypoint // "none"' "$1" \
    | sort -u | tr '\n' ' '
}

# --- 1: interactive, one-hour tier ---------------------------------------------
interactive_phase onehour CLAUDE_CODE_PROMPT_CACHE_TTL=1h ' capped ' 240
LOG="$HOME_DIR/state/.claude-keepwarm.log"
[ "$(launch_marks "$SESSION_TRANSCRIPT")" = "cli " ] \
  || fail "phase onehour: claude $CLAUDE_VERSION marked the interactive session's entries '$(launch_marks "$SESSION_TRANSCRIPT")', not cli"
read -r ONE_H FIVE_M <<EOF
$(tier_totals "$SESSION_TRANSCRIPT")
EOF
[ "$ONE_H" -gt 0 ] && [ "$FIVE_M" -eq 0 ] \
  || fail "phase onehour: claude $CLAUDE_VERSION did not record one-hour cache writes in the transcript (1h=$ONE_H 5m=$FIVE_M)"
FIRED=$(grep -c ' fired count=' "$LOG" || true)
[ "$FIRED" -ge 10 ] \
  || fail "phase onehour: expected more keep-warm turns than Claude Code's 9-block print-mode cap, got $FIRED, log: $(cat "$LOG")"
[ "$(grep -c ' capped ' "$LOG" || true)" = 1 ] || fail "phase onehour: the run did not stop at the cap exactly once, log: $(cat "$LOG")"
! grep -q ' standdown ' "$LOG" || fail "phase onehour: the keep-warm stood down in an interactive one-hour session, log: $(cat "$LOG")"
! grep -q 'consecutive times' "$SESSION_TRANSCRIPT" \
  || fail "phase onehour: claude $CLAUDE_VERSION cut the keep-warm run short with its consecutive Stop-block override"

# Every keep-warm notice delivered, and the turn each one started.
TURNS="$LAB/onehour.turns.json"
jq -R -s '
  [split("\n")[] | fromjson? | select(type == "object" and .isSidechain != true and .isMeta != true
    and (.type == "user" or .type == "assistant"))] as $e
  | [range(0; $e | length) | select($e[.].type == "user"
      and (($e[.].message.content | tostring) | contains("firstmate keep-warm")))] as $starts
  | [$starts[] as $s
      | ([range($s + 1; $e | length) | select($e[.].type == "user"
          and (($e[.].message.content | tostring) | contains("tool_result") | not))] | first // ($e | length)) as $end
      | [$e[($s + 1):$end][] | select(.type == "assistant")] as $replies
      | {
          tools: [$replies[].message.content[]? | select(type == "object" and .type == "tool_use") | .name],
          text: ([$replies[].message.content[]? | select(type == "object" and .type == "text") | .text] | join(" ")),
          read: ([$replies[].message.usage.cache_read_input_tokens // 0] | max // 0),
          written: ([$replies[].message.usage.cache_creation_input_tokens // 0] | max // 0)
        }]' "$SESSION_TRANSCRIPT" > "$TURNS" || fail "phase onehour: could not read the keep-warm turns from the transcript"
DELIVERED=$(jq 'length' "$TURNS")
[ "$DELIVERED" = "$FIRED" ] \
  || fail "phase onehour: $FIRED keep-warm turns fired but claude $CLAUDE_VERSION delivered $DELIVERED notices"
jq -e 'all(.[]; (.tools | length) == 0)' "$TURNS" >/dev/null \
  || fail "phase onehour: a keep-warm turn called a tool on $MODEL: $(jq -c '.' "$TURNS")"
jq -e 'all(.[]; .text | test("shipshape"; "i"))' "$TURNS" >/dev/null \
  || fail "phase onehour: a keep-warm turn did not give the fixed reply on $MODEL: $(jq -c '[.[].text]' "$TURNS")"
jq -e 'all(.[]; .read > 0 and .written * 4 < .read)' "$TURNS" >/dev/null \
  || fail "phase onehour: a keep-warm turn rewrote the cache instead of reading it: $(jq -c '[.[] | {read, written}]' "$TURNS")"
note "interactive one-hour tier: $FIRED keep-warm turns, then capped; cache read/written per turn: $(jq -r '[.[] | "\(.read)/\(.written)"] | join(" ")' "$TURNS"); replies: $(jq -r '[.[].text] | unique | join(" | ")' "$TURNS")"

# --- 2: interactive, five-minute tier --------------------------------------------
interactive_phase fivemin FORCE_PROMPT_CACHING_5M=1 ' standdown reason=cache-5m' 120
LOG="$HOME_DIR/state/.claude-keepwarm.log"
read -r ONE_H FIVE_M <<EOF
$(tier_totals "$SESSION_TRANSCRIPT")
EOF
[ "$FIVE_M" -gt 0 ] && [ "$ONE_H" -eq 0 ] \
  || fail "phase fivemin: claude $CLAUDE_VERSION did not record five-minute cache writes in the transcript (1h=$ONE_H 5m=$FIVE_M)"
! grep -q ' fired ' "$LOG" || fail "phase fivemin: a keep-warm turn fired on the five-minute tier"
! grep -q 'firstmate keep-warm' "$SESSION_TRANSCRIPT" || fail "phase fivemin: a keep-warm notice reached the session on the five-minute tier"
note "interactive five-minute tier: stood down with no keep-warm turn"

# --- 3: print mode, one-hour tier --------------------------------------------------
# print_phase <name> [env...]: one isolated home and one claude -p run, which
# must stand down at once and exit rather than wait on the keep-warm.
print_phase() {
  local name=$1 started rc=0 elapsed seen gate
  shift
  HOME_DIR="$LAB/$name-home"
  mkdir -p "$HOME_DIR/state" "$HOME_DIR/config"
  started=$(date +%s)
  (
    cd "$PROJECT" || exit 1
    env "${UNSET_ARGS[@]}" FM_HOME="$HOME_DIR" CLAUDE_CODE_PROMPT_CACHE_TTL=1h "${SEAMS[@]}" "$@" \
      timeout 300 claude -p "$PROMPT" --model "$MODEL" --effort low --setting-sources project \
        --strict-mcp-config --output-format stream-json --verbose < /dev/null
  ) > "$LAB/$name.stream.jsonl" 2>&1 || rc=$?
  elapsed=$(($(date +%s) - started))
  [ "$rc" -eq 0 ] || fail "phase $name: claude $CLAUDE_VERSION -p exited $rc: $(tail -c 2000 "$LAB/$name.stream.jsonl")"
  SESSION_TRANSCRIPT=$(session_transcript "$name")
  case " $(launch_marks "$SESSION_TRANSCRIPT")" in
    *" cli "*) fail "phase $name: claude $CLAUDE_VERSION marked a print-mode session as interactive" ;;
  esac
  ! grep -q 'firstmate keep-warm' "$LAB/$name.stream.jsonl" || fail "phase $name: a keep-warm notice reached a print-mode session"
  ! grep -q ' fired ' "$HOME_DIR/state/.claude-keepwarm.log" 2>/dev/null || fail "phase $name: a keep-warm turn fired in print mode"
  [ "$elapsed" -lt 120 ] || fail "phase $name: the print-mode run took ${elapsed}s, so something held it open"
  seen=$(cat "$HOME_DIR/state/session-open.entrypoint" 2>/dev/null)
  if [ "$seen" = cli ]; then
    grep -q ' standdown reason=not-interactive' "$HOME_DIR/state/.claude-keepwarm.log" 2>/dev/null \
      || fail "phase $name: hooks saw CLAUDE_CODE_ENTRYPOINT=cli in print mode and the transcript gate did not stand down"
    gate="transcript launch mark"
  else
    [ ! -e "$HOME_DIR/state/.claude-keepwarm-owner" ] \
      || fail "phase $name: with CLAUDE_CODE_ENTRYPOINT=${seen:-unset} the keep-warm still started waiting"
    gate="CLAUDE_CODE_ENTRYPOINT=${seen:-unset}"
  fi
  note "print mode ($name): transcript marks $(launch_marks "$SESSION_TRANSCRIPT")- stood down by the $gate; the run exited after ${elapsed}s"
}
print_phase print
# A claude -p started from inside an interactive session inherits its variable.
print_phase print-inherited CLAUDE_CODE_ENTRYPOINT=cli

printf 'ok - Claude %s on %s: the keep-warm read the real Stop payload and transcript, kept an interactive one-hour cache warm with %s no-tool turns that read it, past the 9-block cap and up to its own cap, and stood down on the five-minute tier and in print mode\n' \
  "$CLAUDE_VERSION" "$MODEL" "$FIRED"
