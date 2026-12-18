#!/usr/bin/env bash
# Behavior tests for the Claude prompt-cache keep-warm Stop hook
# (bin/fm-claude-keepwarm.sh).
#
# The hook runs hermetically as a child of a fake harness (a bash symlink named
# "claude") whose pid is written into the fixture home's state/.lock, against a
# synthetic Claude Code transcript. FM_CLAUDE_KEEPWARM_TTL shrinks the one-hour
# cache lifetime to seconds, so every bound the hook derives from it - interval,
# cap, continuation window, and the late-wake cutoff - is exercised for real,
# with real sleeps, in a few seconds each. No model, watcher, or fleet state is
# touched.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME and $$ expand inside the fake harness child
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Every hook run below is an interactive Claude session unless a test says
# otherwise, whatever session happens to be running this suite.
export CLAUDE_CODE_ENTRYPOINT=cli

TMP_ROOT=$(fm_test_tmproot fm-claude-keepwarm)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"

# A `date` whose epoch reads run ahead of the real clock by the number of seconds
# in $KW_CLOCK_SKEW_FILE, so a test can stand in for a machine that slept past
# the deadline. Every other `date` call passes straight through.
SKEWBIN="$TMP_ROOT/skewbin"
mkdir -p "$SKEWBIN"
REAL_DATE=$(command -v date)
cat > "$SKEWBIN/date" <<SH
#!/usr/bin/env bash
if [ "\$#" -eq 1 ] && [ "\$1" = +%s ] && [ -n "\${KW_CLOCK_SKEW_FILE:-}" ]; then
  skew=\$(cat "\$KW_CLOCK_SKEW_FILE" 2>/dev/null || printf 0)
  printf '%s\n' "\$((\$($REAL_DATE +%s) + \${skew:-0}))"
  exit 0
fi
exec $REAL_DATE "\$@"
SH
chmod +x "$SKEWBIN/date"

install_keepwarm_scripts() {
  local dir=$1 f
  mkdir -p "$dir/bin"
  for f in fm-claude-keepwarm.sh fm-primary-scope-lib.sh fm-session-lock-lib.sh \
    fm-hook-host-lib.sh fm-cursor-lib.sh; do
    cp "$ROOT/bin/$f" "$dir/bin/$f"
  done
  chmod +x "$dir/bin/fm-claude-keepwarm.sh"
}

make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/config"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_keepwarm_scripts "$dir"
  printf '%s\n' "$dir"
}

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%S.000Z
}

# One main-thread assistant entry of a session launched as <entrypoint>
# (default cli, an interactive terminal session) that wrote <tokens-1h> cache
# tokens to the one-hour tier and <tokens-5m> to the five-minute tier, stamped now.
transcript_request() {  # <transcript> <tokens-1h> <tokens-5m> [entrypoint]
  printf '{"parentUuid":null,"isSidechain":false,"type":"assistant","entrypoint":"%s","timestamp":"%s","message":{"role":"assistant","stop_reason":"end_turn","usage":{"input_tokens":2,"cache_read_input_tokens":250000,"cache_creation_input_tokens":%s,"cache_creation":{"ephemeral_1h_input_tokens":%s,"ephemeral_5m_input_tokens":%s},"output_tokens":11}}}\n' \
    "${4:-cli}" "$(now_iso)" "$(($2 + $3))" "$2" "$3" >> "$1"
}

# A new main-thread user entry stamped now: a turn started.
transcript_user_turn() {  # <transcript>
  printf '{"parentUuid":null,"isSidechain":false,"type":"user","entrypoint":"cli","timestamp":"%s","message":{"role":"user","content":"a real wake"}}\n' \
    "$(now_iso)" >> "$1"
}

# Run the hook once as a child of the fake harness that holds the home's lock.
# stdout and stderr go to <out>.stdout and <out>.stderr; returns the hook's code.
run_keepwarm() {  # <dir> <transcript> <out> [env assignment...]
  local dir=$1 transcript=$2 out=$3
  shift 3
  printf '{"session_id":"sess-kw","transcript_path":"%s","hook_event_name":"Stop","stop_hook_active":false}\n' "$transcript" \
    | env "$@" FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-keepwarm.sh"
      ' >"$out.stdout" 2>"$out.stderr"
}

# Fast clock: a twelve-second "hour" (interval range 1..11 seconds, cap range
# 12..576 seconds) and a one-second baton poll.
FAST=(FM_CLAUDE_KEEPWARM_TTL=12 FM_CLAUDE_KEEPWARM_POLL=1)

assert_no_banner() {  # <out> <msg>
  [ ! -s "$1.stdout" ] || fail "$2: the hook printed to stdout: $(cat "$1.stdout")"
  [ ! -s "$1.stderr" ] || fail "$2: the hook printed a banner: $(cat "$1.stderr")"
}

test_fires_once_after_the_interval() {
  local dir transcript out rc=0 started elapsed state_files
  dir=$(make_primary_dir "$TMP_ROOT/fires")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/fires.out"
  started=$(date +%s)
  run_keepwarm "$dir" "$transcript" "$out" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=2 || rc=$?
  elapsed=$(($(date +%s) - started))
  expect_code 2 "$rc" "an idle one-hour-tier session must get its keep-warm turn"
  [ "$elapsed" -ge 2 ] || fail "the keep-warm fired after ${elapsed}s, before its 2s interval"
  [ ! -s "$out.stdout" ] || fail "the hook printed to stdout: $(cat "$out.stdout")"
  assert_grep 'firstmate keep-warm - not a wake' "$out.stderr" "the banner does not say the turn is not a wake"
  assert_grep 'If it arrived alone, reply exactly "Captain, shipshape." with no tool calls' "$out.stderr" "the banner does not ask for the fixed reply"
  assert_grep 'anything that arrived with it is handled as usual' "$out.stderr" "the banner could displace a real wake delivered beside it"
  [ "$(wc -l < "$out.stderr" | tr -d ' ')" -eq 2 ] || fail "the banner is not exactly two lines: $(cat "$out.stderr")"
  assert_grep 'session=sess-kw ' "$dir/state/.claude-keepwarm-chain" "the firing did not record its chain"
  assert_grep ' count=1' "$dir/state/.claude-keepwarm-chain" "the first firing did not count itself"
  assert_grep ' fired count=1 ' "$dir/state/.claude-keepwarm.log" "the firing was not logged"
  state_files=$(cd "$dir/state" && find . -mindepth 1 | LC_ALL=C sort | tr '\n' ' ')
  [ "$state_files" = "./.claude-keepwarm-chain ./.claude-keepwarm-owner ./.claude-keepwarm.log ./.lock " ] \
    || fail "the keep-warm touched state beyond its own records: $state_files"
  pass "keep-warm: an idle one-hour-tier session gets one fixed two-line banner after the interval, and only its own records change"
}

test_no_op_when_work_is_flowing() {
  local dir transcript out pid rc=0
  dir=$(make_primary_dir "$TMP_ROOT/flowing")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/flowing.out"
  run_keepwarm "$dir" "$transcript" "$out" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=6 &
  pid=$!
  # Four seconds keeps the new entry's whole-second stamp clear of the hook's
  # two-second start slack even when its start crossed a second boundary.
  sleep 4
  transcript_user_turn "$transcript"
  wait "$pid" || rc=$?
  expect_code 0 "$rc" "a turn that started after the Stop must cancel the pending keep-warm"
  assert_no_banner "$out" "work was flowing"
  assert_absent "$dir/state/.claude-keepwarm-chain" "a cancelled keep-warm recorded a firing"
  pass "keep-warm: a turn that starts before the deadline cancels it silently"
}

test_newer_stop_supersedes_the_pending_keepwarm() {
  local dir transcript out rc=0
  dir=$(make_primary_dir "$TMP_ROOT/supersede")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/supersede.out"
  printf '{"session_id":"sess-kw","transcript_path":"%s"}\n' "$transcript" > "$TMP_ROOT/supersede.payload"
  env "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=3 FM_HOME="$dir" PAYLOAD="$TMP_ROOT/supersede.payload" OUT="$out" \
    "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$FM_HOME/state/.lock"
      "$FM_HOME/bin/fm-claude-keepwarm.sh" < "$PAYLOAD" > "$OUT.first.stdout" 2> "$OUT.first.stderr" &
      first=$!
      sleep 1
      "$FM_HOME/bin/fm-claude-keepwarm.sh" < "$PAYLOAD" > "$OUT.second.stdout" 2> "$OUT.second.stderr"
      second_rc=$?
      wait "$first"
      printf "%s %s\n" "$?" "$second_rc" > "$OUT.codes"
    ' || rc=$?
  expect_code 0 "$rc" "the supersession harness failed"
  [ "$(cat "$out.codes")" = "0 2" ] || fail "expected the older keep-warm to yield (0) and the newer to fire (2), got: $(cat "$out.codes")"
  assert_no_banner "$out.first" "the superseded keep-warm"
  assert_grep 'firstmate keep-warm' "$out.second.stderr" "the newest keep-warm did not fire"
  [ "$(grep -c ' fired ' "$dir/state/.claude-keepwarm.log")" -eq 1 ] || fail "more than one keep-warm fired for one idle stretch"
  pass "keep-warm: the newest Stop owns the one pending keep-warm and an older one yields"
}

test_chain_stops_at_the_cap() {
  local dir transcript out rc fired=0 round=0
  dir=$(make_primary_dir "$TMP_ROOT/cap")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/cap.out"
  # A 12s cap with a 5s interval admits firings at about 5s and 10s into the
  # stretch; the third would land past the cap. Each round stands in for the
  # keep-warm turn's own Stop, which arrives seconds after the firing.
  while [ "$round" -lt 4 ]; do
    round=$((round + 1))
    rc=0
    run_keepwarm "$dir" "$transcript" "$out.$round" "${FAST[@]}" \
      FM_CLAUDE_KEEPWARM_INTERVAL=5 FM_CLAUDE_KEEPWARM_CAP=12 || rc=$?
    [ "$rc" -eq 2 ] || break
    fired=$((fired + 1))
    transcript_request "$transcript" 300 0
  done
  expect_code 0 "$rc" "the round past the cap must stand down"
  [ "$fired" -eq 2 ] || fail "expected exactly 2 keep-warm turns inside a 12s cap at a 5s interval, got $fired"
  assert_no_banner "$out.$round" "the capped round"
  assert_grep ' capped idle=' "$dir/state/.claude-keepwarm.log" "the cap was not logged"
  assert_grep ' count=2' "$dir/state/.claude-keepwarm-chain" "the chain did not carry its count across keep-warm turns"
  pass "keep-warm: consecutive keep-warm turns form one stretch that stops at the cap"
}

test_real_activity_starts_a_new_stretch() {
  local dir transcript out rc=0 now
  dir=$(make_primary_dir "$TMP_ROOT/stretch")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/stretch.out"
  now=$(date +%s)
  # A stretch that already reached its 12s cap, but whose last keep-warm fired
  # outside the continuation window: this Stop is a real turn's, so it starts
  # over instead of inheriting the exhausted stretch.
  printf 'session=sess-kw chain_start=%s fired_at=%s count=9\n' "$((now - 500))" "$((now - 400))" \
    > "$dir/state/.claude-keepwarm-chain"
  run_keepwarm "$dir" "$transcript" "$out" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=2 \
    FM_CLAUDE_KEEPWARM_CAP=12 FM_CLAUDE_KEEPWARM_CONT_WINDOW=300 || rc=$?
  expect_code 2 "$rc" "a Stop outside the continuation window must start a new stretch"
  assert_grep ' count=1' "$dir/state/.claude-keepwarm-chain" "the new stretch did not restart its count"

  # The same exhausted stretch, but fired one second ago: this Stop is the
  # keep-warm turn's own, so the stretch continues and is already past its cap.
  now=$(date +%s)
  printf 'session=sess-kw chain_start=%s fired_at=%s count=9\n' "$((now - 11))" "$((now - 1))" \
    > "$dir/state/.claude-keepwarm-chain"
  rc=0
  run_keepwarm "$dir" "$transcript" "$out.cont" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=2 \
    FM_CLAUDE_KEEPWARM_CAP=12 FM_CLAUDE_KEEPWARM_CONT_WINDOW=300 || rc=$?
  expect_code 0 "$rc" "a keep-warm turn's own Stop must continue its stretch and honor the cap"
  assert_no_banner "$out.cont" "the continued, capped stretch"

  # A different session's record never continues this one.
  now=$(date +%s)
  printf 'session=other-session chain_start=%s fired_at=%s count=9\n' "$((now - 11))" "$((now - 1))" \
    > "$dir/state/.claude-keepwarm-chain"
  rc=0
  run_keepwarm "$dir" "$transcript" "$out.other" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=2 \
    FM_CLAUDE_KEEPWARM_CAP=12 || rc=$?
  expect_code 2 "$rc" "another session's stretch must not cap this session"
  pass "keep-warm: a real turn starts a new stretch, a keep-warm turn's own Stop continues it, and sessions never share one"
}

test_out_of_range_settings_fall_back_to_defaults() {
  local dir transcript out rc=0 now
  dir=$(make_primary_dir "$TMP_ROOT/ranges")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/ranges.out"
  now=$(date +%s)
  # With a 12s "hour" the defaults are a 10s interval and a 144s cap. A cap of
  # 99999 is out of range, so the default applies and this 140s-old stretch is
  # already past it; the logged interval shows the bad interval was replaced too.
  printf 'session=sess-kw chain_start=%s fired_at=%s count=3\n' "$((now - 140))" "$((now - 1))" \
    > "$dir/state/.claude-keepwarm-chain"
  run_keepwarm "$dir" "$transcript" "$out" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=0 \
    FM_CLAUDE_KEEPWARM_CAP=99999 || rc=$?
  expect_code 0 "$rc" "an out-of-range cap must fall back to the default and cap this stretch"
  assert_grep ' cap=144s' "$dir/state/.claude-keepwarm.log" "the out-of-range cap did not fall back to its default"
  assert_grep ' interval=10s' "$dir/state/.claude-keepwarm.log" "the out-of-range interval did not fall back to its default"
  pass "keep-warm: out-of-range interval and cap values fall back to their defaults"
}

test_config_file_sets_switch_and_interval() {
  local dir transcript out rc=0 started elapsed
  dir=$(make_primary_dir "$TMP_ROOT/config")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/config.out"
  printf 'FM_CLAUDE_KEEPWARM=off\n' > "$dir/config/claude-keepwarm.env"
  run_keepwarm "$dir" "$transcript" "$out" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 0 "$rc" "the config file switch must turn keep-warm off"
  assert_no_banner "$out" "keep-warm switched off"

  printf 'FM_CLAUDE_KEEPWARM=on\nexport FM_CLAUDE_KEEPWARM_INTERVAL=3\nFM_CLAUDE_KEEPWARM_CAP=$(touch %s/pwned)\n' "$dir" \
    > "$dir/config/claude-keepwarm.env"
  rc=0
  started=$(date +%s)
  run_keepwarm "$dir" "$transcript" "$out.on" "${FAST[@]}" || rc=$?
  elapsed=$(($(date +%s) - started))
  expect_code 2 "$rc" "the config file switch on must allow keep-warm"
  [ "$elapsed" -ge 3 ] || fail "the config file interval of 3s was not honored (fired after ${elapsed}s)"
  assert_absent "$dir/pwned" "the config file was executed instead of read by pattern"

  rc=0
  run_keepwarm "$dir" "$transcript" "$out.env" "${FAST[@]}" FM_CLAUDE_KEEPWARM=off || rc=$?
  expect_code 0 "$rc" "the environment must override the config file"
  assert_no_banner "$out.env" "keep-warm switched off by the environment"
  pass "keep-warm: config/claude-keepwarm.env sets the switch and interval by pattern, and the environment overrides it"
}

# A config line written the way the docs' environment block shows it, with a
# trailing comment, or with its value quoted, means the value written; a line
# whose quotes do not match is not a declaration and leaves the default.
test_config_file_accepts_quotes_and_trailing_comments() {
  local dir transcript out rc line n=0 now started elapsed
  dir=$(make_primary_dir "$TMP_ROOT/config-forms")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/config-forms.out"
  for line in 'FM_CLAUDE_KEEPWARM=off # Claude prompt-cache keep-warm switch' \
    'FM_CLAUDE_KEEPWARM="off"' "export FM_CLAUDE_KEEPWARM='off'   # off for now"; do
    n=$((n + 1))
    printf '%s\n' "$line" > "$dir/config/claude-keepwarm.env"
    rc=0
    run_keepwarm "$dir" "$transcript" "$out.off$n" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
    expect_code 0 "$rc" "the config line [$line] must turn keep-warm off"
    assert_no_banner "$out.off$n" "keep-warm switched off by [$line]"
  done

  printf '%s\n' 'FM_CLAUDE_KEEPWARM="off'"'" > "$dir/config/claude-keepwarm.env"
  rc=0
  run_keepwarm "$dir" "$transcript" "$out.mismatch" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 2 "$rc" "a value with mismatched quotes must leave the switch at its default, on"

  printf '%s\n' 'FM_CLAUDE_KEEPWARM_INTERVAL="3"   # seconds' > "$dir/config/claude-keepwarm.env"
  rc=0
  started=$(date +%s)
  run_keepwarm "$dir" "$transcript" "$out.interval" "${FAST[@]}" || rc=$?
  elapsed=$(($(date +%s) - started))
  expect_code 2 "$rc" "a quoted, commented interval must still allow keep-warm"
  [ "$elapsed" -ge 3 ] || fail "the quoted, commented interval of 3s was not honored (fired after ${elapsed}s)"
  assert_grep ' interval=3s' "$dir/state/.claude-keepwarm.log" "the quoted, commented interval was not the one used"

  # With a 12s "hour" the default cap is 144s, so a 140s-old stretch is capped
  # only if the configured 130s cap is the one read.
  now=$(date +%s)
  printf 'session=sess-kw chain_start=%s fired_at=%s count=3\n' "$((now - 140))" "$((now - 1))" \
    > "$dir/state/.claude-keepwarm-chain"
  printf '%s\n' "FM_CLAUDE_KEEPWARM_CAP='130' # just over two minutes" > "$dir/config/claude-keepwarm.env"
  rc=0
  run_keepwarm "$dir" "$transcript" "$out.cap" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 0 "$rc" "a quoted, commented cap must cap a stretch already past it"
  assert_grep ' cap=130s ' "$dir/state/.claude-keepwarm.log" "the quoted, commented cap was not the one used"
  pass "keep-warm: config values may be quoted and carry a trailing comment, and mismatched quotes leave the default"
}

test_stands_down_without_one_hour_cache_evidence() {
  local dir transcript out rc=0 started elapsed
  dir=$(make_primary_dir "$TMP_ROOT/tier")
  transcript="$dir/session.jsonl"
  out="$TMP_ROOT/tier.out"

  transcript_request "$transcript" 0 4100
  started=$(date +%s)
  run_keepwarm "$dir" "$transcript" "$out.5m" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=3 || rc=$?
  elapsed=$(($(date +%s) - started))
  expect_code 0 "$rc" "a five-minute-tier session must not get keep-warm turns"
  [ "$elapsed" -lt 3 ] || fail "the five-minute-tier stand-down waited ${elapsed}s instead of returning at once"
  assert_no_banner "$out.5m" "five-minute tier"
  assert_grep ' standdown reason=cache-5m' "$dir/state/.claude-keepwarm.log" "the five-minute stand-down was not logged"

  # The latest cache write decides: a later one-hour write wins over an older
  # five-minute one, and a request that wrote nothing does not erase the proof.
  transcript_request "$transcript" 2199 0
  printf '{"isSidechain":false,"type":"assistant","timestamp":"%s","message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":0}}}}\n' \
    "$(now_iso)" >> "$transcript"
  printf '{"isSidechain":true,"type":"assistant","timestamp":"%s","message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":0,"ephemeral_5m_input_tokens":900}}}}\n' \
    "$(now_iso)" >> "$transcript"
  rc=0
  run_keepwarm "$dir" "$transcript" "$out.1h" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 2 "$rc" "the latest main-thread cache write was on the one-hour tier"

  : > "$dir/state/.claude-keepwarm.log"
  printf '{"isSidechain":false,"type":"user","entrypoint":"cli","timestamp":"%s","message":{"content":"x"}}\n' "$(now_iso)" > "$transcript.empty"
  rc=0
  run_keepwarm "$dir" "$transcript.empty" "$out.none" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 0 "$rc" "a transcript with no cache write proves no tier"
  assert_grep ' standdown reason=cache-tier-unproven' "$dir/state/.claude-keepwarm.log" "the unproven-tier stand-down was not logged"
  rc=0
  run_keepwarm "$dir" "$transcript.empty" "$out.none2" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  [ "$(grep -c ' standdown ' "$dir/state/.claude-keepwarm.log")" -eq 1 ] \
    || fail "a repeated identical stand-down wrote another log line"

  rc=0
  run_keepwarm "$dir" "$dir/no-such-transcript.jsonl" "$out.missing" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 0 "$rc" "an unreadable transcript proves no tier"
  assert_grep ' standdown reason=transcript-unreadable' "$dir/state/.claude-keepwarm.log" "the unreadable-transcript stand-down was not logged"
  pass "keep-warm: only a session whose latest main-thread cache write is on the one-hour tier is kept warm"
}

# A print-mode or SDK session (claude -p) waits for every pending asyncRewake
# hook before it exits, so a keep-warm there would hold a finished run open for
# most of an hour. Only the transcript's own launch mark proves an interactive
# session: the environment variable can be inherited from a parent session.
test_stands_down_outside_an_interactive_session() {
  local dir transcript out rc=0 started elapsed
  dir=$(make_primary_dir "$TMP_ROOT/print-mode")
  transcript="$dir/session.jsonl"
  out="$TMP_ROOT/print-mode.out"

  transcript_request "$transcript" 2199 0 sdk-cli
  run_keepwarm "$dir" "$transcript" "$out.env" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=3 \
    CLAUDE_CODE_ENTRYPOINT=sdk-cli || rc=$?
  expect_code 0 "$rc" "a print-mode session must not get keep-warm turns"
  assert_no_banner "$out.env" "print mode named by the environment"
  assert_absent "$dir/state/.claude-keepwarm-owner" "a print-mode session took the keep-warm baton"

  started=$(date +%s)
  rc=0
  run_keepwarm "$dir" "$transcript" "$out.inherited" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=3 \
    CLAUDE_CODE_ENTRYPOINT=cli || rc=$?
  elapsed=$(($(date +%s) - started))
  expect_code 0 "$rc" "a print-mode transcript must win over an inherited interactive environment"
  [ "$elapsed" -lt 3 ] || fail "the print-mode stand-down waited ${elapsed}s, which would hold a claude -p run open"
  assert_no_banner "$out.inherited" "print mode with an inherited interactive environment"
  assert_grep ' standdown reason=not-interactive' "$dir/state/.claude-keepwarm.log" "the print-mode stand-down was not logged"

  printf '{"isSidechain":false,"type":"assistant","timestamp":"%s","message":{"usage":{"cache_creation":{"ephemeral_1h_input_tokens":2199,"ephemeral_5m_input_tokens":0}}}}\n' \
    "$(now_iso)" > "$transcript.unmarked"
  rc=0
  run_keepwarm "$dir" "$transcript.unmarked" "$out.unmarked" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 0 "$rc" "a transcript without a launch mark proves no interactive session"
  assert_no_banner "$out.unmarked" "unmarked transcript"

  transcript_request "$transcript" 2199 0 cli
  rc=0
  printf '{"session_id":"sess-kw","transcript_path":"%s"}\n' "$transcript" \
    | env -u CLAUDE_CODE_ENTRYPOINT "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-keepwarm.sh"
      ' >"$out.control.stdout" 2>"$out.control.stderr" || rc=$?
  expect_code 2 "$rc" "control: an interactive transcript mark alone must allow the keep-warm"
  pass "keep-warm: print-mode and unmarked sessions stand down at once; only an interactive transcript mark allows it"
}

test_inert_in_away_mode() {
  local dir transcript out pid rc=0
  dir=$(make_primary_dir "$TMP_ROOT/afk")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/afk.out"
  : > "$dir/state/.afk"
  run_keepwarm "$dir" "$transcript" "$out" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 0 "$rc" "away mode owns supervision, so keep-warm must stand down"
  assert_no_banner "$out" "away mode"

  rm -f "$dir/state/.afk"
  run_keepwarm "$dir" "$transcript" "$out.mid" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=4 &
  pid=$!
  sleep 1
  : > "$dir/state/.afk"
  rc=0
  wait "$pid" || rc=$?
  expect_code 0 "$rc" "away mode that starts mid-sleep must cancel the pending keep-warm"
  assert_no_banner "$out.mid" "away mode started mid-sleep"
  pass "keep-warm: inert while away mode owns supervision, including when it starts mid-sleep"
}

test_late_wakeup_after_the_lifetime_does_not_fire() {
  local dir transcript out pid rc=0
  dir=$(make_primary_dir "$TMP_ROOT/late")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/late.out"
  printf '0\n' > "$TMP_ROOT/late.skew"
  run_keepwarm "$dir" "$transcript" "$out" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=2 \
    KW_CLOCK_SKEW_FILE="$TMP_ROOT/late.skew" PATH="$SKEWBIN:$PATH" &
  pid=$!
  sleep 1
  # The machine "slept": the next clock read is past the 12s lifetime.
  printf '30\n' > "$TMP_ROOT/late.skew"
  wait "$pid" || rc=$?
  expect_code 0 "$rc" "a keep-warm woken after the cache lifetime must not fire"
  assert_no_banner "$out" "late wake-up"
  assert_grep ' expired late=' "$dir/state/.claude-keepwarm.log" "the late wake-up was not logged"
  pass "keep-warm: a wake-up after the cache lifetime has passed does not fire, because the cache is already cold"
}

test_inert_without_lock_ownership_or_outside_a_primary() {
  local dir transcript out rc=0 base child
  dir=$(make_primary_dir "$TMP_ROOT/lock")
  transcript="$dir/session.jsonl"
  transcript_request "$transcript" 2199 0
  out="$TMP_ROOT/lock.out"
  printf '{"session_id":"sess-kw","transcript_path":"%s"}\n' "$transcript" \
    | env "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "1" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-keepwarm.sh"
      ' >"$out.stdout" 2>"$out.stderr" || rc=$?
  expect_code 0 "$rc" "a session that does not hold the lock must stay inert"
  assert_no_banner "$out" "lock held elsewhere"
  assert_absent "$dir/state/.claude-keepwarm-owner" "a session without the lock took the keep-warm baton"

  base=$(make_primary_dir "$TMP_ROOT/worktree-base")
  child="$TMP_ROOT/worktree-child"
  fm_git_worktree "$base" "$child" fm/keepwarm-test-branch
  mkdir -p "$child/state"
  : > "$child/AGENTS.md"
  install_keepwarm_scripts "$child"
  transcript_request "$child/session.jsonl" 2199 0
  rc=0
  run_keepwarm "$child" "$child/session.jsonl" "$out.child" "${FAST[@]}" FM_CLAUDE_KEEPWARM_INTERVAL=1 || rc=$?
  expect_code 0 "$rc" "a crew worktree must stay inert"
  assert_no_banner "$out.child" "crew worktree"
  assert_absent "$child/state/.claude-keepwarm-owner" "a crew worktree took the keep-warm baton"
  pass "keep-warm: inert without lock ownership and in a crew worktree"
}

test_fires_once_after_the_interval
test_no_op_when_work_is_flowing
test_newer_stop_supersedes_the_pending_keepwarm
test_chain_stops_at_the_cap
test_real_activity_starts_a_new_stretch
test_out_of_range_settings_fall_back_to_defaults
test_config_file_sets_switch_and_interval
test_config_file_accepts_quotes_and_trailing_comments
test_stands_down_without_one_hour_cache_evidence
test_stands_down_outside_an_interactive_session
test_inert_in_away_mode
test_late_wakeup_after_the_lifetime_does_not_fire
test_inert_without_lock_ownership_or_outside_a_primary
