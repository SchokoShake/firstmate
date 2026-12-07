#!/usr/bin/env bash
# Live driver 2: real fm-bootstrap.sh (detect-only, no network), real
# fm-claude-accounts.sh list/check/quota (real quota-axi), and share, all in a
# scratch home with HOME pointed at a scratch folder. No real login is read.
set -u
ROOT=${ROOT:?}; EVID=${EVID:?}
LAB=$(mktemp -d /tmp/fm-acct-live2.XXXXXX); LAB=$(cd "$LAB" && pwd -P)
trap 'rm -rf -- "$LAB"' EXIT
OUT="$EVID/live2-transcript.txt"; : > "$OUT"; RES="$EVID/live2-results.txt"; : > "$RES"
ok()  { printf 'PASS %s\n' "$1" | tee -a "$RES"; }
bad() { printf 'FAIL %s\n' "$1" | tee -a "$RES"; }
log() { printf '%s\n' "$*" >> "$OUT"; }
unset CLAUDE_CONFIG_DIR CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_SECURESTORAGE_CONFIG_DIR QUOTA_AXI_CLAUDE_PROFILES
export HOME="$LAB/fakehome"; mkdir -p "$HOME/.claude"
H="$LAB/fmhome"; mkdir -p "$H/config" "$LAB/acct/work" "$LAB/acct/spare"
printf 'manual\n' > "$H/config/backlog-backend"
boot() {  # <label> <dispatch-json or ''> <registry or ->
  rm -f "$H/config/crew-dispatch.json" "$H/config/claude-accounts"
  [ -z "$2" ] || printf '%s\n' "$2" > "$H/config/crew-dispatch.json"
  [ "$3" = - ] || printf '%s\n' "$3" > "$H/config/claude-accounts"
  B=$(env FM_HOME="$H" FM_ROOT_OVERRIDE="$H" FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
      "$ROOT/bin/fm-bootstrap.sh" 2>&1 | grep '^CREW_DISPATCH' || true)
  log "## bootstrap [$1]"; log "crew-dispatch.json: ${2:-<none>}"; log "claude-accounts: $(printf '%s' "$3" | tr '\n' ';')"; log "CREW_DISPATCH lines: ${B:-<none>}"; log ""
}
REG=$(printf 'work %s\nspare %s' "$LAB/acct/work" "$LAB/acct/spare")
boot valid '{"rules":[{"when":"big feature","use":[{"harness":"claude","model":"claude-opus-5","effort":"high","account":"work"},{"harness":"claude","model":"claude-opus-5","effort":"high","account":"spare"},{"harness":"claude"}]}],"default":{"harness":"claude"}}' "$REG"
[ -z "$B" ] && ok "S1a bootstrap: valid account fields resolving through config/claude-accounts are silent" || bad "S1a: $B"
boot omitted '{"default":{"harness":"claude","model":"claude-opus-5"}}' -
[ -z "$B" ] && ok "S1b bootstrap: a profile without account and no registry stays silent (today's behaviour)" || bad "S1b: $B"
boot unknown '{"rules":[{"when":"x","use":{"harness":"claude","account":"nope"}}]}' "$REG"
[ "$B" = "CREW_DISPATCH: invalid config/crew-dispatch.json - unknown account: nope (not listed in config/claude-accounts)" ] && ok "S1c bootstrap reports an unknown account" || bad "S1c: $B"
boot malformed '{"rules":[{"when":"x","use":{"harness":"claude","account":["work"]}}]}' "$REG"
[ "$B" = "CREW_DISPATCH: invalid config/crew-dispatch.json - use profile account must be a non-empty string when present" ] && ok "S1d bootstrap reports a malformed (non-string) account" || bad "S1d: $B"
boot nonclaude '{"default":[{"harness":"codex","account":"work"}]}' "$REG"
[ "$B" = "CREW_DISPATCH: invalid config/crew-dispatch.json - account applies only to claude profiles: codex:work" ] && ok "S1e bootstrap reports an account on a non-claude profile" || bad "S1e: $B"
boot noregistry '{"default":{"harness":"claude","account":"work"}}' -
[[ "$B" == *"account work named but config/claude-accounts is absent"* ]] && ok "S1f bootstrap reports an account named without config/claude-accounts (the inherited-home case)" || bad "S1f: $B"
boot missingfolder '{"default":{"harness":"claude","account":"work"}}' "$(printf 'work %s\ngone %s' "$LAB/acct/work" "$LAB/acct/gone")"
[[ "$B" == *"invalid config/claude-accounts - line 2: account 'gone' folder does not exist"* ]] && ok "S1g bootstrap reports a listed login folder missing on this host" || bad "S1g: $B"
boot defaultfolder '' "work $HOME/.claude"
[[ "$B" == *"is the default login folder"* ]] && ok "S1h bootstrap refuses ~/.claude as a named account folder" || bad "S1h: $B"

# ---- S2 quota derivation ----
printf '%s\n' "$REG" > "$H/config/claude-accounts"
rm -f "$H/config/crew-dispatch.json"
L=$(env FM_HOME="$H" FM_ROOT_OVERRIDE="$H" "$ROOT/bin/fm-claude-accounts.sh" list); log "## list"; log "$L"; log ""
mkdir -p "$LAB/shim"; REALQ=$(command -v quota-axi)
cat > "$LAB/shim/quota-axi" <<SH
#!/usr/bin/env bash
printf 'QUOTA_AXI_CLAUDE_PROFILES=%s\n' "\${QUOTA_AXI_CLAUDE_PROFILES-<unset>}" >> "$LAB/quota-env.log"
exec "$REALQ" "\$@"
SH
chmod +x "$LAB/shim/quota-axi"
Q=$(env PATH="$LAB/shim:$PATH" FM_HOME="$H" FM_ROOT_OVERRIDE="$H" timeout 120 "$ROOT/bin/fm-claude-accounts.sh" quota --json --full 2>"$LAB/quota.err"); qrc=$?
log "## fm-claude-accounts.sh quota --json --full (exit $qrc)"; log "env seen by quota-axi: $(cat "$LAB/quota-env.log")"; log "stderr: $(cat "$LAB/quota.err")"
printf '%s\n' "$Q" > "$EVID/live2-quota-full.json"
paths=$(printf '%s' "$Q" | jq -r '[.. | objects | select(has("accountLocator")) | .accountLocator.path? // empty] | unique | .[]' 2>/dev/null)
log "claude rows' accountLocator.path values:"; log "$paths"; log ""
exp="$LAB/acct/work:$LAB/acct/spare"
if [ "$(cat "$LAB/quota-env.log")" = "QUOTA_AXI_CLAUDE_PROFILES=$exp" ] && printf '%s\n' "$paths" | grep -qx "$LAB/acct/work" && printf '%s\n' "$paths" | grep -qx "$LAB/acct/spare"; then
  ok "S2a quota read: QUOTA_AXI_CLAUDE_PROFILES derived from config/claude-accounts in file order; real quota-axi $(quota-axi --version) returns a row per subscription folder (accountLocator.path)"
else bad "S2a quota: env=$(cat "$LAB/quota-env.log") paths=$paths rc=$qrc"; fi
: > "$LAB/quota-env.log"
printf 'work relative/x\n' > "$H/config/claude-accounts"
env PATH="$LAB/shim:$PATH" FM_HOME="$H" FM_ROOT_OVERRIDE="$H" "$ROOT/bin/fm-claude-accounts.sh" quota --json >/dev/null 2>"$LAB/q2.err"; q2=$?
log "## quota with malformed registry (exit $q2): $(cat "$LAB/q2.err")"
[ "$q2" -eq 2 ] && [ ! -s "$LAB/quota-env.log" ] && ok "S2b quota refuses (exit 2) on a malformed registry without reading quota" || bad "S2b q2=$q2 $(cat "$LAB/quota-env.log")"
rm -f "$H/config/claude-accounts"
env PATH="$LAB/shim:$PATH" FM_HOME="$H" FM_ROOT_OVERRIDE="$H" timeout 120 "$ROOT/bin/fm-claude-accounts.sh" quota --json >/dev/null 2>&1; q3=$?
log "## quota with no registry (exit $q3): $(cat "$LAB/quota-env.log")"
[ "$(cat "$LAB/quota-env.log")" = "QUOTA_AXI_CLAUDE_PROFILES=<unset>" ] && ok "S2c with no config/claude-accounts quota-axi runs with the environment unchanged" || bad "S2c $(cat "$LAB/quota-env.log")"

# ---- S10 share ----
SRC="$LAB/own"; REALDOT="$LAB/dotfiles/claude"
mkdir -p "$REALDOT/skills/no-mistakes" "$REALDOT/skills/other" "$REALDOT/skills/synced/x" "$REALDOT/plugins/cache" "$REALDOT/commands" "$REALDOT/agents" "$REALDOT/projects/p1"
ln -s "$REALDOT" "$SRC"   # source folder itself a symlink (cd -P case)
echo '{}' > "$REALDOT/settings.json"; echo 'mem' > "$LAB/dotfiles/CLAUDE.md"; ln -s ../CLAUDE.md "$REALDOT/CLAUDE.md"
mkdir -p "$LAB/CLAUDE.md.decoy"; echo decoy > "$LAB/CLAUDE.md"   # the wrong, lexical target
echo 'FAKE-SECRET' > "$REALDOT/.credentials.json"; echo '{"fake":1}' > "$REALDOT/.claude.json"; echo h > "$REALDOT/history.jsonl"
chmod 000 "$REALDOT/.credentials.json"
printf 'second %s\n' "$LAB/acct/second" > "$H/config/claude-accounts"
S=$(env FM_HOME="$H" FM_ROOT_OVERRIDE="$H" CLAUDE_CONFIG_DIR="$SRC" "$ROOT/bin/fm-claude-accounts.sh" share second 2>&1); src=$?
log "## share second (exit $src), source $SRC -> $REALDOT"; log "$S"; log ""
log "## resulting account folder"; log "$(cd "$LAB/acct/second" && ls -la . skills | sed "s#$LAB#<LAB>#g")"; log "mode: $(stat -c %a "$LAB/acct/second")"
S2=$(env FM_HOME="$H" FM_ROOT_OVERRIDE="$H" CLAUDE_CONFIG_DIR="$SRC" "$ROOT/bin/fm-claude-accounts.sh" share second 2>&1)
log "## share second, re-run"; log "$S2"; log ""
chmod 600 "$REALDOT/.credentials.json"
D="$LAB/acct/second"
if [ "$src" -eq 0 ] && [ "$(readlink "$D/CLAUDE.md")" = "$LAB/dotfiles/CLAUDE.md" ] && [ -L "$D/settings.json" ] && [ -L "$D/plugins" ] && [ -L "$D/commands" ] \
  && [ -L "$D/skills/no-mistakes" ] && [ -L "$D/skills/other" ] && [ ! -e "$D/skills/synced" ] && [ ! -e "$D/.credentials.json" ] && [ ! -e "$D/.claude.json" ] \
  && [ ! -e "$D/history.jsonl" ] && [ ! -e "$D/projects" ] && [ "$(stat -c %a "$D")" = 700 ] && [[ "$S" == *"next, if this folder has no login yet: CLAUDE_CONFIG_DIR="* ]] \
  && [[ "$S2" != *linked* ]]; then
  ok "S10 share links settings/CLAUDE.md/commands/agents/plugins and each skill (not synced), never credentials/.claude.json/history/projects; folder 0700; CLAUDE.md resolves physically through a symlinked source; idempotent re-run; prints the one login step"
else bad "S10 share: rc=$src"; fi
echo done >> "$RES"
