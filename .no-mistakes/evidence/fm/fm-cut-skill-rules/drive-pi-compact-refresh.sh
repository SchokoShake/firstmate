#!/usr/bin/env bash
# Drives the real bin/fm-session-start.sh in a throwaway Pi firstmate home:
# a true startup on the BASE AGENTS.md records the instruction baseline, then the
# TARGET AGENTS.md lands (as /updatefirstmate would fast-forward it), and the next
# Pi compaction must re-emit the complete current AGENTS.md with the new rules.
# Reuses the repo's own session-start world builders (fake toolchain / fake ps)
# from tests/fm-session-start.test.sh, without running that file's tests.
# Usage: drive-pi-compact-refresh.sh <worktree> <base-sha> <target-sha> <out-file>
set -u
WT=$1 BASE=$2 TARGET=$3 OUT=$4
SCR=$(mktemp -d /tmp/fm-pi-refresh-drive.XXXXXX)
first=$(grep -n '^test_[a-z0-9_]*$' "$WT/tests/fm-session-start.test.sh" | head -1 | cut -d: -f1)
head -n $((first - 1)) "$WT/tests/fm-session-start.test.sh" \
  | sed "s#\$(dirname \"\${BASH_SOURCE\[0\]}\")#$WT/tests#g" > "$SCR/helpers.sh"
# shellcheck disable=SC1091
. "$SCR/helpers.sh"
FM_TEST_CLEANUP_DIRS+=("$SCR")

rec=$(new_world s4-pi-refresh)
IFS='|' read -r root home fakebin <<<"$rec"
make_fake_toolchain "$fakebin"
make_fake_ps_harness "$fakebin" pi
git -C "$WT" show "$BASE:AGENTS.md" > "$root/AGENTS.md"

startup=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup)
printf '%s\n' "$startup" | grep -q "SESSION START - $home" || { echo "FAIL: startup digest missing"; exit 1; }
echo "startup: baseline file = $(tr '\n' ' ' < "$home/state/.session-start-agents-baseline")"
echo "startup: base AGENTS.md sha256 = $(sha256sum "$root/AGENTS.md" | cut -d' ' -f1)"

# The update lands: the home's AGENTS.md fast-forwards to the target.
git -C "$WT" show "$TARGET:AGENTS.md" > "$root/AGENTS.md"
echo "landed: target AGENTS.md sha256 = $(sha256sum "$root/AGENTS.md" | cut -d' ' -f1)"

compact=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
printf '%s\n' "$compact" > "$OUT"
echo "compact digest saved to $OUT ($(printf '%s\n' "$compact" | wc -l) lines)"

check() {  # <label> <expect: present|absent> <fixed string>
  if printf '%s\n' "$compact" | grep -Fqx -- "$3"; then got=present; else got=absent; fi
  [ "$got" = "$2" ] && r=PASS || r=FAIL
  echo "$r: $1 ($2)"
  [ "$r" = PASS ]
}
rc=0
target_line() { git -C "$WT" show "$TARGET:AGENTS.md" | grep -F -- "$1" | head -1; }
base_line() { git -C "$WT" show "$BASE:AGENTS.md" | grep -F -- "$1" | head -1; }
check "refresh header emitted" present "CURRENT AGENTS.md - INSTRUCTION REFRESH" || rc=1
check "rule 1 (in-context skill counts as loaded) delivered verbatim" present "$(target_line 'A skill whose text is already in context')" || rc=1
check "rule 2 (no large reference skill in primary) delivered verbatim" present "$(target_line 'Never invoke a large general reference skill')" || rc=1
check "trimmed section 12 trigger keeps the projects/ boundary" present "$(target_line 'When the captain invokes `/updatefirstmate`')" || rc=1
check "'## Maintaining this file' heading delivered" present "## Maintaining this file" || rc=1
check "Maintaining pointer at firstmate-coding-guidelines delivered" present "$(target_line '`firstmate-coding-guidelines` owns what belongs here')" || rc=1
check "removed section 12 sentence no longer delivered" absent "$(base_line 'Only `AGENTS.md`, `bin/`, and `.agents/skills/` are loaded')" || rc=1
check "removed Maintaining sentence no longer delivered" absent "$(base_line 'Prefer rewriting or pruning existing entries')" || rc=1
# Order: rules sit at the top of section 13, before its first skill bullet.
s13=$(printf '%s\n' "$compact" | grep -n '^## 13\. Agent-only reference skills$' | head -1 | cut -d: -f1)
r1=$(printf '%s\n' "$compact" | grep -n '^A skill whose text is already in context' | head -1 | cut -d: -f1)
r2=$(printf '%s\n' "$compact" | grep -n '^Never invoke a large general reference skill' | head -1 | cut -d: -f1)
b1=$(printf '%s\n' "$compact" | grep -n '^- `bootstrap-diagnostics` - ' | head -1 | cut -d: -f1)
if [ -n "$s13" ] && [ "$s13" -lt "$r1" ] && [ "$r1" -lt "$r2" ] && [ "$r2" -lt "$b1" ]; then
  echo "PASS: rules sit at the top of section 13 (header line $s13 < rule1 $r1 < rule2 $r2 < first bullet $b1)"
else
  echo "FAIL: rule placement in section 13 (s13=$s13 r1=$r1 r2=$r2 b1=$b1)"; rc=1
fi
# Byte-exact: the delivered contract is the whole landed file.
hdr=$(printf '%s\n' "$compact" | grep -n '^CURRENT AGENTS.md - INSTRUCTION REFRESH$' | head -1 | cut -d: -f1)
start=$(printf '%s\n' "$compact" | awk -v h="$hdr" 'NR>h && /^# Firstmate$/ {print NR; exit}')
printf '%s\n' "$compact" | tail -n +"$start" | head -n "$(git -C "$WT" show "$TARGET:AGENTS.md" | wc -l)" > "$SCR/delivered.md"
if cmp -s "$SCR/delivered.md" <(git -C "$WT" show "$TARGET:AGENTS.md"); then
  echo "PASS: delivered contract is byte-identical to the target AGENTS.md ($(wc -c < "$SCR/delivered.md") bytes)"
else
  echo "FAIL: delivered contract differs from target AGENTS.md"; rc=1
fi
echo "driver result: rc=$rc"
exit "$rc"
