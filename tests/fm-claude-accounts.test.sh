#!/usr/bin/env bash
# Behavior tests for bin/fm-claude-accounts.sh: the config/claude-accounts
# format and validation, the quota read derived from it, and the share helper.
# Name resolution is exercised through its consumer, bin/fm-spawn.sh --account
# (tests/fm-spawn-dispatch-profile.test.sh). Every login folder here is an
# empty fake under a private temporary root, HOME points at a fake too, and
# quota-axi is a stub, so nothing reads or touches a real Claude login.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ACCOUNTS="$ROOT/bin/fm-claude-accounts.sh"
TMP_ROOT=$(fm_test_tmproot fm-claude-accounts)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)

# new_case <name>: a case root with a fake HOME (holding the default ~/.claude),
# an empty config folder, and a stub quota-axi on its own PATH directory. The
# stub reports version FM_TEST_QUOTA_AXI_VERSION, by default 0.1.61, the first
# quota-axi release that reports a lane per QUOTA_AXI_CLAUDE_PROFILES folder.
new_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/.claude" "$dir/config" "$dir/bin"
  cat > "$dir/bin/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1-}" = --version ]; then
  printf '%s\n' "${FM_TEST_QUOTA_AXI_VERSION:-0.1.61}"
  exit 0
fi
printf 'QUOTA_AXI_CLAUDE_PROFILES=%s\n' "${QUOTA_AXI_CLAUDE_PROFILES-<unset>}"
printf 'args=%s\n' "$*"
SH
  chmod +x "$dir/bin/quota-axi"
  printf '%s\n' "$dir"
}

run_accounts() {  # <case-dir> <args...>
  local dir=$1
  shift
  env -u CLAUDE_CONFIG_DIR -u QUOTA_AXI_CLAUDE_PROFILES HOME="$dir/home" \
    FM_CONFIG_OVERRIDE="$dir/config" PATH="$dir/bin:$PATH" "$ACCOUNTS" "$@" 2>&1
}

write_registry() {  # <case-dir> <body>
  printf '%s\n' "$2" > "$1/config/claude-accounts"
}

test_valid_registry_lists_and_checks() {
  local dir out rc
  dir=$(new_case valid)
  mkdir -p "$dir/logins/work" "$dir/logins/spare"
  write_registry "$dir" "# named subscriptions

work $dir/logins/work
  spare	$dir/logins/spare
later $dir/logins/later"
  out=$(run_accounts "$dir" list); rc=$?
  expect_code 0 "$rc" "list should succeed on a well-formed file"
  [ "$out" = "work	$dir/logins/work	ready
spare	$dir/logins/spare	ready
later	$dir/logins/later	missing" ] || fail "list output mismatch:"$'\n'"$out"
  out=$(run_accounts "$dir" check); rc=$?
  expect_code 1 "$rc" "check should refuse a folder missing on this host"
  assert_contains "$out" "line 5: account 'later' folder does not exist: $dir/logins/later" "check should name the missing folder"
  mkdir -p "$dir/logins/later"
  out=$(run_accounts "$dir" check); rc=$?
  expect_code 0 "$rc" "check should accept a valid file"
  [ -z "$out" ] || fail "a valid file should check silently, got: $out"
  rm -f "$dir/config/claude-accounts"
  out=$(run_accounts "$dir" check); rc=$?
  expect_code 0 "$rc" "check should accept an absent file"
  [ -z "$out" ] || fail "an absent file should check silently, got: $out"
  pass "a well-formed config/claude-accounts lists every account and checks silently once each folder exists"
}

test_malformed_registry_lines_are_named() {
  local dir out rc body expect
  dir=$(new_case malformed)
  mkdir -p "$dir/logins/a" "$dir/logins/b" "$dir/home/.claude"
  ln -s "$dir/logins/a" "$dir/logins/a-link"
  while IFS='|' read -r body expect; do
    [ -n "$body" ] || continue
    body=${body//@L@/$dir/logins}
    body=${body//@H@/$dir/home}
    body=${body//\\n/$'\n'}
    expect=${expect//@L@/$dir/logins}
    expect=${expect//@H@/$dir/home}
    write_registry "$dir" "$body"
    out=$(run_accounts "$dir" check); rc=$?
    expect_code 1 "$rc" "check should refuse: $body"
    [ "$out" = "config/claude-accounts is invalid - $expect" ] \
      || fail "malformed line reported wrongly"$'\n'"file:     $body"$'\n'"expected: $expect"$'\n'"actual:   $out"
  done <<'ROWS'
work|line 1: expected '<name> <folder>'
work relative/folder|line 1: account 'work' folder must be an absolute path: relative/folder
work ~/.claude-work|line 1: account 'work' folder must be an absolute path: ~/.claude-work
work @L@/a:b|line 1: account 'work' folder must not contain ':': @L@/a:b
work @L@/a/|line 1: account 'work' folder must be written without a trailing slash or an empty, '.' or '..' segment: @L@/a/
work @L@/../logins/a|line 1: account 'work' folder must be written without a trailing slash or an empty, '.' or '..' segment: @L@/../logins/a
default @L@/a|line 1: 'default' is reserved for firstmate's own login
-work @L@/a|line 1: invalid account name '-work' (1-64 letters, digits, '.', '_' or '-', starting with a letter or digit)
wo/rk @L@/a|line 1: invalid account name 'wo/rk' (1-64 letters, digits, '.', '_' or '-', starting with a letter or digit)
work @L@/a\nwork @L@/b|line 2: account 'work' is listed twice
work @L@/a\nspare @L@/a-link|line 2: accounts 'work' and 'spare' share one folder: @L@/a-link
home @H@/.claude|line 1: account 'home' folder is the default login folder; omit the account, or name it 'default', to run on firstmate's own login: @H@/.claude
ROWS
  pass "every malformed config/claude-accounts line is refused with its line number and reason"
}

test_quota_read_follows_the_file() {
  local dir out rc
  dir=$(new_case quota)
  mkdir -p "$dir/logins/work" "$dir/logins/spare"
  out=$(run_accounts "$dir" quota --json); rc=$?
  expect_code 0 "$rc" "quota should run quota-axi without a file"
  [ "$out" = $'QUOTA_AXI_CLAUDE_PROFILES=<unset>\nargs=--json' ] \
    || fail "quota without a file must leave the environment unchanged:"$'\n'"$out"
  out=$(env QUOTA_AXI_CLAUDE_PROFILES=/captain/own HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/bin:$PATH" "$ACCOUNTS" quota --json 2>&1)
  [ "$out" = $'QUOTA_AXI_CLAUDE_PROFILES=/captain/own\nargs=--json' ] \
    || fail "quota without a file must pass a caller's own profile list through:"$'\n'"$out"

  write_registry "$dir" "spare $dir/logins/spare
work $dir/logins/work
later $dir/logins/later"
  out=$(env QUOTA_AXI_CLAUDE_PROFILES=/stale HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/config" \
    PATH="$dir/bin:$PATH" "$ACCOUNTS" quota --json --full 2>&1); rc=$?
  expect_code 0 "$rc" "quota should run quota-axi with the derived list"
  [ "$out" = "QUOTA_AXI_CLAUDE_PROFILES=$dir/logins/spare:$dir/logins/work:$dir/logins/later"$'\n'"args=--json --full" ] \
    || fail "quota must derive QUOTA_AXI_CLAUDE_PROFILES from the file and pass its arguments through:"$'\n'"$out"

  write_registry "$dir" "work relative"
  out=$(run_accounts "$dir" quota --json); rc=$?
  expect_code 2 "$rc" "quota should refuse a malformed file"
  assert_contains "$out" "config/claude-accounts is invalid" "quota should name the malformed file"
  assert_not_contains "$out" "args=" "quota must not read quota from a malformed file"
  pass "the quota read derives QUOTA_AXI_CLAUDE_PROFILES from config/claude-accounts, so the two cannot drift"
}

test_quota_read_names_a_quota_axi_too_old_for_subscriptions() {
  local dir out rc
  dir=$(new_case quota-old)
  mkdir -p "$dir/logins/work" "$dir/logins/spare"
  out=$(FM_TEST_QUOTA_AXI_VERSION=0.1.60 run_accounts "$dir" quota --json); rc=$?
  expect_code 0 "$rc" "quota without a file should read with any quota-axi"
  [ "$out" = $'QUOTA_AXI_CLAUDE_PROFILES=<unset>\nargs=--json' ] \
    || fail "a home without subscriptions must not be warned about the per-subscription floor:"$'\n'"$out"

  write_registry "$dir" "work $dir/logins/work
spare $dir/logins/spare"
  out=$(FM_TEST_QUOTA_AXI_VERSION=0.1.60 run_accounts "$dir" quota --json); rc=$?
  expect_code 0 "$rc" "quota should still read firstmate's own lane with an old quota-axi"
  [ "$out" = "warning: quota-axi is too old to report a lane per subscription, so the lanes of work, spare are unavailable; upgrade quota-axi to 0.1.61 or later
QUOTA_AXI_CLAUDE_PROFILES=$dir/logins/work:$dir/logins/spare
args=--json" ] || fail "an old quota-axi must be named, with each subscription and the upgrade, before the read:"$'\n'"$out"

  out=$(FM_TEST_QUOTA_AXI_VERSION=0.1.61 run_accounts "$dir" quota --json 2>/dev/null)
  assert_not_contains "$out" "warning:" "quota-axi 0.1.61 reports per-subscription lanes and needs no warning"
  out=$(env -u CLAUDE_CONFIG_DIR -u QUOTA_AXI_CLAUDE_PROFILES HOME="$dir/home" FM_TEST_QUOTA_AXI_VERSION=0.1.60 \
    FM_CONFIG_OVERRIDE="$dir/config" PATH="$dir/bin:$PATH" "$ACCOUNTS" quota --json 2>/dev/null)
  [ "$out" = "QUOTA_AXI_CLAUDE_PROFILES=$dir/logins/work:$dir/logins/spare"$'\n'"args=--json" ] \
    || fail "the warning must stay off stdout, so the JSON snapshot stays parseable:"$'\n'"$out"
  pass "with subscriptions listed, a quota-axi older than 0.1.61 is named on stderr with every unavailable lane and the upgrade"
}

test_share_links_only_shared_configuration() {
  local dir out rc acct src entry
  dir=$(new_case share)
  src="$dir/home/.claude"
  acct="$dir/logins/work"
  mkdir -p "$src/commands" "$src/agents" "$src/plugins/synced" "$src/projects/p" "$src/sessions" \
    "$src/skills/alpha" "$src/skills/beta" "$src/skills/synced/x" "$src/skills/.trash" "$src/skills/.hidden"
  printf '{}\n' > "$src/settings.json"
  # A dotfiles-managed file: the source entry is a link whose final file lives
  # elsewhere, so the account must link that file, not firstmate's own link.
  mkdir -p "$dir/dotfiles"
  printf '# memory\n' > "$dir/dotfiles/CLAUDE.md"
  ln -s ../../dotfiles/CLAUDE.md "$src/CLAUDE.md"
  printf 'fake\n' > "$src/.credentials.json"
  printf '{}\n' > "$src/.claude.json"
  printf 'h\n' > "$src/history.jsonl"
  # Unreadable, so any attempt to read or copy them would fail the share.
  chmod 000 "$src/.credentials.json" "$src/.claude.json"
  write_registry "$dir" "work $acct"

  out=$(run_accounts "$dir" share work); rc=$?
  chmod 600 "$src/.credentials.json" "$src/.claude.json"
  expect_code 0 "$rc" "share should succeed:"$'\n'"$out"
  assert_contains "$out" "created $acct" "share should create the missing folder"
  [ "$(stat -c %a "$acct" 2>/dev/null || stat -f %Lp "$acct")" = 700 ] || fail "the new login folder must be private (0700)"
  for entry in settings.json commands agents plugins; do
    [ -L "$acct/$entry" ] && [ "$(readlink "$acct/$entry")" = "$src/$entry" ] \
      || fail "$entry should link to the source folder's $entry"
    assert_contains "$out" "linked $entry" "share should report linking $entry"
  done
  [ -L "$acct/CLAUDE.md" ] && [ "$(readlink "$acct/CLAUDE.md")" = "$dir/dotfiles/CLAUDE.md" ] \
    || fail "a source file that is itself a link should be linked at its final file, got: $(readlink "$acct/CLAUDE.md" 2>&1)"
  [ "$(readlink "$src/CLAUDE.md")" = ../../dotfiles/CLAUDE.md ] || fail "share must leave the source folder's own link untouched"
  assert_contains "$out" "linked CLAUDE.md" "share should report linking CLAUDE.md"
  for entry in alpha beta .hidden; do
    [ -L "$acct/skills/$entry" ] && [ "$(readlink "$acct/skills/$entry")" = "$src/skills/$entry" ] \
      || fail "skill $entry should be linked one entry at a time"
  done
  [ -d "$acct/skills" ] && [ ! -L "$acct/skills" ] || fail "skills must be a real folder so synced skills stay per login"
  for entry in skills/synced skills/.trash .credentials.json .claude.json projects sessions history.jsonl keybindings.json; do
    [ ! -e "$acct/$entry" ] && [ ! -L "$acct/$entry" ] || fail "$entry must never be shared into the login folder"
  done

  out=$(run_accounts "$dir" share work); rc=$?
  expect_code 0 "$rc" "a second share should succeed"
  assert_contains "$out" "unchanged settings.json" "a second share should leave correct links unchanged"
  assert_contains "$out" "unchanged CLAUDE.md" "a second share should recognize a link made to a final file"
  assert_contains "$out" "unchanged skills/alpha" "a second share should leave skill links unchanged"
  assert_not_contains "$out" "linked " "a second share should link nothing new"

  rm "$acct/CLAUDE.md"
  printf '# this login only\n' > "$acct/CLAUDE.md"
  mkdir -p "$src/skills/gamma"
  out=$(run_accounts "$dir" share work); rc=$?
  expect_code 0 "$rc" "share should succeed beside the login's own entries"
  assert_contains "$out" "kept CLAUDE.md: the account folder has its own" "share must keep the login's own entry"
  [ "$(cat "$acct/CLAUDE.md")" = "# this login only" ] || fail "share must never replace the login's own entry"
  assert_contains "$out" "linked skills/gamma" "a re-run should pick up a newly added skill"
  assert_contains "$out" "next, if this folder has no login yet: CLAUDE_CONFIG_DIR='$acct' claude" "share should print the one manual login step"
  pass "share links only the captain's own configuration, never credentials, state, or per-login data, and is safe to re-run"
}

# A dotfiles-managed login folder: the source folder is itself a link, and its
# CLAUDE.md is a relative link through '..'. The kernel resolves '..' from the
# folder the link really sits in, dotfiles/, so the account must link
# dotfiles/CLAUDE.md, never the decoy home/CLAUDE.md that reading
# home/.claude/.. as text would reach.
test_share_follows_links_the_way_the_kernel_does() {
  local dir out rc acct
  dir=$(new_case share-physical)
  acct="$dir/logins/work"
  mkdir -p "$dir/dotfiles/claude"
  printf '# shared memory\n' > "$dir/dotfiles/CLAUDE.md"
  ln -s ../CLAUDE.md "$dir/dotfiles/claude/CLAUDE.md"
  printf '# home-folder sessions only\n' > "$dir/home/CLAUDE.md"
  rmdir "$dir/home/.claude"
  ln -s ../dotfiles/claude "$dir/home/.claude"
  write_registry "$dir" "work $acct"
  out=$(run_accounts "$dir" share work); rc=$?
  expect_code 0 "$rc" "share from a linked login folder should succeed:"$'\n'"$out"
  assert_contains "$out" "linked CLAUDE.md" "share should report linking CLAUDE.md"
  [ "$(readlink "$acct/CLAUDE.md")" = "$dir/dotfiles/CLAUDE.md" ] \
    || fail "a relative link through '..' must be followed from its real folder, got: $(readlink "$acct/CLAUDE.md" 2>&1)"
  [ "$(cat "$acct/CLAUDE.md")" = "# shared memory" ] || fail "the account must read the same CLAUDE.md as firstmate's own login"
  pass "share links the file a relative '..' link really names when the login folder is itself a link"
}

test_share_refusals() {
  local dir out rc
  dir=$(new_case share-refuse)
  mkdir -p "$dir/logins/work"
  write_registry "$dir" "work $dir/logins/work"
  out=$(run_accounts "$dir" share default); rc=$?
  expect_code 1 "$rc" "share default should refuse"
  assert_contains "$out" "'default' is firstmate's own login" "share default should explain itself"
  out=$(run_accounts "$dir" share nope); rc=$?
  expect_code 1 "$rc" "share of an unknown name should refuse"
  assert_contains "$out" "unknown account 'nope'" "share should name the unknown account"
  # Firstmate itself running on the account's folder would link it to itself.
  out=$(env HOME="$dir/home" CLAUDE_CONFIG_DIR="$dir/logins/work" FM_CONFIG_OVERRIDE="$dir/config" \
    "$ACCOUNTS" share work 2>&1); rc=$?
  expect_code 1 "$rc" "share into its own source should refuse"
  assert_contains "$out" "account 'work' folder is the source folder itself: $dir/logins/work" "share should refuse a folder linking to itself"
  [ -z "$(ls -A "$dir/logins/work")" ] || fail "a refused share must link nothing: $(ls -A "$dir/logins/work")"
  out=$(env HOME="$dir/home" CLAUDE_CONFIG_DIR=relative/claude FM_CONFIG_OVERRIDE="$dir/config" \
    "$ACCOUNTS" share work 2>&1); rc=$?
  expect_code 1 "$rc" "share from a relative login folder should refuse"
  assert_contains "$out" "firstmate's own login folder must be an absolute path: relative/claude" "share should explain the relative source"
  pass "share refuses the default login, unknown names, a folder that is firstmate's own login folder, and a relative login folder"
}

test_valid_registry_lists_and_checks
test_malformed_registry_lines_are_named
test_quota_read_follows_the_file
test_quota_read_names_a_quota_axi_too_old_for_subscriptions
test_share_links_only_shared_configuration
test_share_follows_links_the_way_the_kernel_does
test_share_refusals
