#!/usr/bin/env bash
# usage: codex_drive.sh <tree-root> <ship|secondmate> <api-port> <out-dir>
# Builds a codex launch with that tree's real fm-spawn.sh (fake tmux pane,
# disposable home/worktree), then types that exact launch line into a private
# real tmux server running the real codex CLI with an isolated CODEX_HOME that
# holds an untrusted user hook, in a directory whose project .codex/hooks.json
# holds another. Codex talks to a local fake Responses API.
set -u
TREE=$1 KIND=$2 PORT=$3 OUT=$4
mkdir -p "$OUT"
eval "$(sed -n '1,/^assert_meta_profile()/p' "$TREE/tests/fm-spawn-dispatch-profile.test.sh" | sed '$d' | sed "s#\$(dirname \"\${BASH_SOURCE\[0\]}\")#$TREE/tests#")"
id=codex-live-$KIND
rec=$(make_spawn_case "codex-live-$KIND" codex "$id")
read_case_record "$rec"
if [ "$KIND" = ship ]; then
  out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR"); st=$?
  RUN_DIR=$WT_DIR
else
  sm="$CASE_DIR/secondmate-home"; make_seeded_secondmate_home "$sm" "$id"
  out=$(run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$sm" --secondmate); st=$?
  RUN_DIR=$sm
fi
echo "spawn exit=$st"; printf '%s\n' "$out" | tail -2
launch=$(grep -E '(^| )codex ' "$LAUNCH_LOG" | tail -1)
printf '%s\n' "$launch" > "$OUT/launch-line.txt"
TURNEND="$HOME_DIR/state/$id.turn-ended"
CH="$CASE_DIR/codex-home"; mkdir -p "$CH" "$RUN_DIR/.codex"
MARK="$CASE_DIR/hook-ran"
RUN_REAL=$(cd "$RUN_DIR" && pwd -P)
cat > "$CH/config.toml" <<EOF
model = "gpt-5"
model_provider = "fakeprov"
check_for_update_on_startup = false
[model_providers.fakeprov]
name = "fakeprov"
base_url = "http://127.0.0.1:$PORT/v1"
wire_api = "responses"
env_key = "FAKE_OPENAI_KEY"
[projects."$RUN_REAL"]
trust_level = "trusted"
EOF
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo user-session-start >> %s"}]}],"Stop":[{"hooks":[{"type":"command","command":"echo user-stop >> %s"}]}]}}\n' "$MARK" "$MARK" > "$CH/hooks.json"
printf '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo project-session-start >> %s"}]}]}}\n' "$MARK" > "$RUN_DIR/.codex/hooks.json"
cp "$CH/config.toml" "$OUT/codex-home-config.toml"; cp "$CH/hooks.json" "$OUT/codex-home-hooks.json"; cp "$RUN_DIR/.codex/hooks.json" "$OUT/project-hooks.json"
shim="$CASE_DIR/shim"; mkdir -p "$shim"; printf '#!/bin/sh\nexit 0\n' > "$shim/agent-presence"; chmod +x "$shim/agent-presence"
SOCK="nmcx-$KIND-$$"
tmux -L "$SOCK" -f /dev/null new-session -d -s w -x 160 -y 45 -c "$RUN_DIR" \
  env -i PATH="$shim:~/.local/lib/nodejs/current/bin:~/.local/bin:/usr/bin:/bin" HOME="$CASE_DIR" \
  CODEX_HOME="$CH" FAKE_OPENAI_KEY=local-fake-not-a-key TERM=xterm-256color bash --noprofile --norc
sleep 1
tmux -L "$SOCK" send-keys -t w -l "$launch"; tmux -L "$SOCK" send-keys -t w Enter
saw_review=0
for i in $(seq 1 40); do
  sleep 1
  tmux -L "$SOCK" capture-pane -p -t w > "$OUT/pane-$(printf %02d $i).txt"
  grep -q 'Hooks need review' "$OUT/pane-$(printf %02d $i).txt" && saw_review=1
  if [ "$KIND" = ship ] && [ -e "$TURNEND" ] && [ "$i" -ge 8 ]; then break; fi
  if [ "$KIND" = secondmate ] && [ "$saw_review" = 1 ] && [ "$i" -ge 8 ]; then break; fi
done
tmux -L "$SOCK" capture-pane -p -t w > "$OUT/pane-final.txt"
if [ -n "${SHOW_WARN:-}" ]; then tmux -L "$SOCK" send-keys -t w F2; sleep 2; tmux -L "$SOCK" capture-pane -p -t w > "$OUT/pane-warnings.txt"; tmux -L "$SOCK" send-keys -t w Right; sleep 1; tmux -L "$SOCK" capture-pane -p -t w > "$OUT/pane-warnings-2.txt"; fi
echo "saw 'Hooks need review'=$saw_review"
echo "turn-ended file present=$([ -e "$TURNEND" ] && echo yes || echo no)"
echo "hook marker: $([ -e "$MARK" ] && tr '\n' ' ' < "$MARK" || echo 'none (no hook ran)')"
tmux -L "$SOCK" kill-server
