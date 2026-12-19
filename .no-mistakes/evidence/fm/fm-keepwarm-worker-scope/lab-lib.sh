#!/usr/bin/env bash
# Throwaway firstmate fleet: real bin/ scripts of one commit, real treehouse,
# real tmux (private socket), real Claude Code, isolated HOME, fake model API.
# lab_up <source repo> <commit> <lab dir>
lab_up() {
  local src=$1 commit=$2 key=sk-ant-lab-placeholder-0000000000000000
  LAB=$3; FM=$LAB/firstmate
  mkdir -p "$LAB"/{h/.claude,bin,t}
  ln -s "$(readlink -f "$(command -v claude)")" "$LAB/bin/claude"
  ln -s "$(readlink -f "$(command -v treehouse)")" "$LAB/bin/treehouse"
  ln -s "$(readlink -f "$(command -v node)")" "$LAB/bin/node"
  python3 "$LABDIR/fake-model-api.py" "$LAB/api.jsonl" > "$LAB/port" 2> "$LAB/api.err" &
  API_PID=$!
  until [ -s "$LAB/port" ]; do sleep 0.1; done
  : > "$LAB/api.jsonl"
  jq -n --arg k "${key: -20}" --arg l "$LAB" '{hasCompletedOnboarding:true,theme:"dark",bypassPermissionsModeAccepted:true,
    customApiKeyResponses:{approved:[$k],rejected:[]},projects:{($l):{hasTrustDialogAccepted:true},($l+"/firstmate"):{hasTrustDialogAccepted:true}}}' > "$LAB/h/.claude.json"
  printf '{"skipDangerousModePermissionPrompt":true}\n' > "$LAB/h/.claude/settings.json"
  printf 'set -g default-size 180x50\nset -g history-limit 5000\n' > "$LAB/h/.tmux.conf"
  printf '[user]\nname=Lab\nemail=lab@example.invalid\n[init]\ndefaultBranch=main\n' > "$LAB/h/.gitconfig"
  ENVV=(HOME="$LAB/h" PATH="$LAB/bin:/usr/bin:/bin" TMUX_TMPDIR="$LAB/t" TERM=xterm-256color LANG=C.UTF-8 SHELL=/bin/bash USER=lab
    ANTHROPIC_BASE_URL="http://127.0.0.1:$(cat "$LAB/port")" ANTHROPIC_API_KEY="$key"
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 DISABLE_TELEMETRY=1
    FM_GATE_REFUSE_BYPASS=1 FM_BACKEND=tmux
    FM_CLAUDE_KEEPWARM_TTL=12 FM_CLAUDE_KEEPWARM_INTERVAL=3 FM_CLAUDE_KEEPWARM_POLL=1 FM_CLAUDE_KEEPWARM_CAP=${CAP:-60})
  git -c advice.detachedHead=false clone -q --no-hardlinks "$src" "$LAB/src"
  git init -q --bare -b main "$LAB/origin.git"
  git -C "$LAB/src" push -q "$LAB/origin.git" "$commit:refs/heads/main"
  git clone -q "file://$LAB/origin.git" "$FM"
  mkdir -p "$FM"/{data,state,config,projects}
  printf 'claude\n' > "$FM/config/crew-harness"; printf 'claude\n' > "$FM/config/secondmate-harness"
  git init -q -b main "$FM/projects/alpha"
  git -C "$FM/projects/alpha" -c user.name=Lab -c user.email=lab@example.invalid commit -q --allow-empty -m init
  git clone -q --bare "$FM/projects/alpha" "$LAB/alpha.git"
  git -C "$FM/projects/alpha" remote add origin "file://$LAB/alpha.git"
  printf -- '- alpha [direct-PR] - alpha project (added 2026-06-22)\n' > "$FM/data/projects.md"
}
lab() { ( cd "$FM" && env -i "${ENVV[@]}" "$@" ); }
pane() { lab tmux capture-pane -p -t "$1" -S -200 2>/dev/null | grep -v '^ *$'; }
turns() {  # <cwd> <kind> -> number of model turns a session in <cwd> got
  jq -r --arg c "$1" --arg k "$2" 'select(.cwd==$c and .kind==$k and .tools>0)|.t' "$LAB/api.jsonl" | wc -l
}
lab_down() {
  [ -z "${FM:-}" ] || lab tmux kill-server 2>/dev/null || true
  [ -z "${API_PID:-}" ] || { kill "$API_PID" 2>/dev/null; wait "$API_PID" 2>/dev/null; }
}
