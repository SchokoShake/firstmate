#!/usr/bin/env bash
# fm-claude-accounts.sh - the named Claude subscriptions (logins) a crewmate or
# scout can run on. ONE owner for config/claude-accounts: its format, its
# validation, name resolution, the quota-axi profile list derived from it, and
# the helper that shares the default login folder's settings with a new one.
#
# config/claude-accounts (LOCAL, gitignored, inherited by secondmate homes)
# lists one account per line:
#   <name> <folder>
# Blank lines and lines starting with # are ignored.
#   <name>    1-64 of letters, digits, '.', '_' or '-', starting with a letter
#             or digit. `default` is reserved: it means firstmate's own login,
#             exactly as if no account were named.
#   <folder>  the rest of the line: the Claude config folder, written exactly as
#             the captain logged in with CLAUDE_CONFIG_DIR=<folder>. Claude Code
#             names the login's macOS Keychain item after that exact string, so
#             it must be absolute and normalized (no trailing slash, no empty,
#             '.' or '..' segment) and must not contain ':', the separator of
#             quota-axi's profile list. It is never the default ~/.claude folder:
#             naming that folder explicitly moves Claude Code's state file and
#             Keychain item, so it would act as a separate, logged-out login.
#             Each folder must exist, and two names never share one folder.
# A crew-dispatch profile names an account with its optional "account" field,
# and bin/fm-spawn.sh --account launches claude with CLAUDE_CONFIG_DIR=<folder>
# (docs/configuration.md "Claude subscriptions").
#
# Usage:
#   fm-claude-accounts.sh list
#       One line per account: name, folder, and `ready` or `missing` (the folder
#       does not exist yet). Exits 1 when the file is malformed.
#   fm-claude-accounts.sh check
#       Validates the file, including that every folder exists. Silent with exit
#       0 when it is valid or absent; prints the reason and exits 1 otherwise.
#   fm-claude-accounts.sh resolve <name>
#       Prints the account's folder. `default` prints nothing and exits 0. An
#       unknown name, a malformed file, or a missing folder for THAT account
#       prints the reason and exits 1; another account's missing folder does not
#       block it.
#   fm-claude-accounts.sh quota-profiles
#       Prints the QUOTA_AXI_CLAUDE_PROFILES value derived from the file (every
#       listed folder joined by ':'), or nothing when no account is configured.
#   fm-claude-accounts.sh quota [quota-axi args...]
#       Runs quota-axi with QUOTA_AXI_CLAUDE_PROFILES derived from the file, so
#       one read reports a lane per subscription (quota-axi 0.1.61 or later).
#       With no accounts it runs quota-axi with the environment unchanged. An
#       invalid file prints the reason and exits 2 without reading.
#   fm-claude-accounts.sh share <name> [--from <folder>]
#       Shares the default login folder's own configuration with the account's
#       folder by symbolic links, creating the folder (mode 0700) when absent.
#       --from names another source folder; the default is firstmate's own
#       login folder, ${CLAUDE_CONFIG_DIR:-$HOME/.claude}. Linked whole:
#       settings.json, CLAUDE.md, keybindings.json, commands, agents,
#       output-styles, rules, themes, workflows, hooks, and plugins. skills is
#       linked one entry at a time, skipping `synced` and `.trash`, so each login
#       keeps the skills its own claude.ai account syncs. Only entries the
#       source has are linked; an entry the account folder already has is never
#       replaced. A source file that is itself a link is linked at the file it
#       finally names, because Claude Code saves a linked settings file by
#       replacing the file one link away; re-point that account link by hand if
#       the source link later moves. Nothing else is touched: no credential, no
#       .claude.json, no conversation, history, or session data, and no file is
#       read, copied, or printed - only names are listed and links created.
#       Re-run it after adding a skill to the source folder. Prints one line
#       per entry: `linked`, `unchanged`, or `kept` with the reason.
#
# The config folder is ${FM_CONFIG_OVERRIDE:-$FM_HOME/config}, with FM_HOME
# defaulting to this checkout, like every other firstmate script.
#
# Source-safe: sourcing defines the functions below and runs nothing.

# Entries `share` links whole; skills is handled entry by entry.
FM_CLAUDE_ACCOUNT_SHARED_ITEMS="settings.json CLAUDE.md keybindings.json commands agents output-styles rules themes workflows hooks plugins"

fm_claude_account_name_valid() {  # <name>
  [[ "${1-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]
}

# The symlink-resolved form of an existing directory, else the input unchanged.
fm_claude_account_canonical() {  # <path>
  (cd "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
}

# The reason a folder string cannot name a login, or nothing when it can.
fm_claude_account_folder_problem() {  # <folder>
  local dir=$1 home_default
  case "$dir" in
    /*) ;;
    *) printf 'must be an absolute path'; return 0 ;;
  esac
  case "$dir" in
    *:*) printf "must not contain ':'"; return 0 ;;
  esac
  case "$dir" in
    */|*//*|*/./*|*/../*|*/.|*/..)
      printf "must be written without a trailing slash or an empty, '.' or '..' segment"
      return 0
      ;;
  esac
  if [ -n "${HOME:-}" ]; then
    home_default="${HOME%/}/.claude"
    if [ "$dir" = "$home_default" ] ||
      [ "$(fm_claude_account_canonical "$dir")" = "$(fm_claude_account_canonical "$home_default")" ]; then
      printf "is the default login folder; omit the account, or name it 'default', to run on firstmate's own login"
      return 0
    fi
  fi
  return 0
}

# Loads config/claude-accounts into FM_CLAUDE_ACCOUNT_NAMES and
# FM_CLAUDE_ACCOUNT_DIRS (parallel arrays, file order). FM_CLAUDE_ACCOUNTS_PRESENT
# says whether the file exists. Returns 1 with FM_CLAUDE_ACCOUNTS_ERROR set when
# it is invalid. --syntax-only skips the folder-exists check, for `list` and for
# `share`, which creates the folder.
fm_claude_accounts_load() {  # <config-dir> [--syntax-only]
  local config=$1 mode=${2-} file line name dir rest lineno=0 i problem canon
  local -a canons=()
  FM_CLAUDE_ACCOUNT_NAMES=()
  FM_CLAUDE_ACCOUNT_DIRS=()
  FM_CLAUDE_ACCOUNTS_ERROR=
  FM_CLAUDE_ACCOUNTS_PRESENT=0
  file="$config/claude-accounts"
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    return 0
  fi
  FM_CLAUDE_ACCOUNTS_PRESENT=1
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    FM_CLAUDE_ACCOUNTS_ERROR="not a readable file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    line=${line%$'\r'}
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in
      ''|'#'*) continue ;;
    esac
    name=${line%%[[:space:]]*}
    rest=${line#"$name"}
    dir="${rest#"${rest%%[![:space:]]*}"}"
    if [ -z "$dir" ]; then
      FM_CLAUDE_ACCOUNTS_ERROR="line $lineno: expected '<name> <folder>'"
      return 1
    fi
    if ! fm_claude_account_name_valid "$name"; then
      FM_CLAUDE_ACCOUNTS_ERROR="line $lineno: invalid account name '$name' (1-64 letters, digits, '.', '_' or '-', starting with a letter or digit)"
      return 1
    fi
    if [ "$name" = default ]; then
      FM_CLAUDE_ACCOUNTS_ERROR="line $lineno: 'default' is reserved for firstmate's own login"
      return 1
    fi
    problem=$(fm_claude_account_folder_problem "$dir")
    if [ -n "$problem" ]; then
      FM_CLAUDE_ACCOUNTS_ERROR="line $lineno: account '$name' folder $problem: $dir"
      return 1
    fi
    if [ "$mode" != --syntax-only ] && [ ! -d "$dir" ]; then
      FM_CLAUDE_ACCOUNTS_ERROR="line $lineno: account '$name' folder does not exist: $dir"
      return 1
    fi
    canon=$(fm_claude_account_canonical "$dir")
    i=0
    while [ "$i" -lt "${#FM_CLAUDE_ACCOUNT_NAMES[@]}" ]; do
      if [ "${FM_CLAUDE_ACCOUNT_NAMES[$i]}" = "$name" ]; then
        FM_CLAUDE_ACCOUNTS_ERROR="line $lineno: account '$name' is listed twice"
        return 1
      fi
      if [ "${canons[$i]}" = "$canon" ]; then
        FM_CLAUDE_ACCOUNTS_ERROR="line $lineno: accounts '${FM_CLAUDE_ACCOUNT_NAMES[$i]}' and '$name' share one folder: $dir"
        return 1
      fi
      i=$((i + 1))
    done
    FM_CLAUDE_ACCOUNT_NAMES+=("$name")
    FM_CLAUDE_ACCOUNT_DIRS+=("$dir")
    canons+=("$canon")
  done < "$file"
  return 0
}

# Sets FM_CLAUDE_ACCOUNT_DIR to the named account's folder, empty for
# `default`. Returns 1 with FM_CLAUDE_ACCOUNTS_ERROR set when the name is
# malformed or unknown, the file is malformed, or that account's folder does not
# exist. Another account's missing folder does not block this one: `check`
# reports it. --allow-missing skips the folder check, for `share`, which creates
# the folder.
fm_claude_account_resolve() {  # <config-dir> <name> [--allow-missing]
  local config=$1 name=$2 mode=${3-} i
  FM_CLAUDE_ACCOUNT_DIR=
  if [ "$name" = default ]; then
    FM_CLAUDE_ACCOUNTS_ERROR=
    return 0
  fi
  if ! fm_claude_account_name_valid "$name"; then
    FM_CLAUDE_ACCOUNTS_ERROR="invalid account name '$name'"
    return 1
  fi
  if ! fm_claude_accounts_load "$config" --syntax-only; then
    FM_CLAUDE_ACCOUNTS_ERROR="config/claude-accounts is invalid - $FM_CLAUDE_ACCOUNTS_ERROR"
    return 1
  fi
  if [ "$FM_CLAUDE_ACCOUNTS_PRESENT" != 1 ]; then
    FM_CLAUDE_ACCOUNTS_ERROR="unknown account '$name': config/claude-accounts is absent"
    return 1
  fi
  i=0
  while [ "$i" -lt "${#FM_CLAUDE_ACCOUNT_NAMES[@]}" ]; do
    if [ "${FM_CLAUDE_ACCOUNT_NAMES[$i]}" = "$name" ]; then
      if [ "$mode" != --allow-missing ] && [ ! -d "${FM_CLAUDE_ACCOUNT_DIRS[$i]}" ]; then
        FM_CLAUDE_ACCOUNTS_ERROR="account '$name' folder does not exist: ${FM_CLAUDE_ACCOUNT_DIRS[$i]}"
        return 1
      fi
      FM_CLAUDE_ACCOUNT_DIR=${FM_CLAUDE_ACCOUNT_DIRS[$i]}
      return 0
    fi
    i=$((i + 1))
  done
  FM_CLAUDE_ACCOUNTS_ERROR="unknown account '$name' (not listed in config/claude-accounts)"
  return 1
}

# Sets FM_CLAUDE_QUOTA_PROFILES to the loaded folders joined by ':'.
fm_claude_accounts_quota_profiles() {
  local i=0
  FM_CLAUDE_QUOTA_PROFILES=
  while [ "$i" -lt "${#FM_CLAUDE_ACCOUNT_DIRS[@]}" ]; do
    if [ -n "$FM_CLAUDE_QUOTA_PROFILES" ]; then
      FM_CLAUDE_QUOTA_PROFILES="$FM_CLAUDE_QUOTA_PROFILES:${FM_CLAUDE_ACCOUNT_DIRS[$i]}"
    else
      FM_CLAUDE_QUOTA_PROFILES=${FM_CLAUDE_ACCOUNT_DIRS[$i]}
    fi
    i=$((i + 1))
  done
}

# The file a chain of symbolic links finally names, as an absolute path whose
# folder part is canonical; fails when the chain cannot be followed.
fm_claude_account_link_target() {  # <path>
  local path=$1 link dir hops=0
  while [ -L "$path" ]; do
    hops=$((hops + 1))
    [ "$hops" -le 40 ] || return 1
    link=$(readlink "$path") || return 1
    case "$link" in
      /*) path=$link ;;
      *) path="${path%/*}/$link" ;;
    esac
  done
  dir=$(cd "${path%/*}/" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s\n' "${dir%/}" "${path##*/}"
}

# Links <src> to <dst> unless <dst> already exists. Reads no file content.
fm_claude_account_share_link() {  # <src> <dst> <label>
  local src=$1 dst=$2 label=$3 target=$1
  [ -e "$src" ] || [ -L "$src" ] || return 0
  # Claude Code saves a linked settings file by following one link and
  # replacing the file it names, so linking to a source file that is itself a
  # link would turn that link into a plain copy; link the final file instead.
  if [ -L "$src" ] && [ -f "$src" ]; then
    target=$(fm_claude_account_link_target "$src") || target=$src
  fi
  if [ -L "$dst" ]; then
    if [ "$(readlink "$dst")" = "$target" ]; then
      printf 'unchanged %s\n' "$label"
    else
      printf 'kept %s: it already links somewhere else\n' "$label"
    fi
  elif [ -e "$dst" ]; then
    printf 'kept %s: the account folder has its own\n' "$label"
  elif ln -s "$target" "$dst"; then
    printf 'linked %s\n' "$label"
  else
    printf 'error: could not link %s\n' "$label" >&2
    return 1
  fi
}

fm_claude_accounts_share() {  # <config-dir> <name> <source-folder>
  local config=$1 name=$2 from=$3 dir item entry base rc=0
  if [ "$name" = default ]; then
    echo "error: 'default' is firstmate's own login; name an account from config/claude-accounts" >&2
    return 1
  fi
  if ! fm_claude_account_resolve "$config" "$name" --allow-missing; then
    echo "error: $FM_CLAUDE_ACCOUNTS_ERROR" >&2
    return 1
  fi
  dir=$FM_CLAUDE_ACCOUNT_DIR
  case "$from" in
    /*) ;;
    *) echo "error: the source folder must be an absolute path: $from" >&2; return 1 ;;
  esac
  [ -d "$from" ] || { echo "error: the source folder does not exist: $from" >&2; return 1; }
  if [ "$(fm_claude_account_canonical "$from")" = "$(fm_claude_account_canonical "$dir")" ]; then
    echo "error: account '$name' folder is the source folder itself: $dir" >&2
    return 1
  fi
  if [ ! -d "$dir" ]; then
    if [ -e "$dir" ] || [ -L "$dir" ]; then
      echo "error: account '$name' folder exists but is not a directory: $dir" >&2
      return 1
    fi
    (umask 077 && mkdir -p "$dir") || { echo "error: could not create $dir" >&2; return 1; }
    printf 'created %s\n' "$dir"
  fi
  for item in $FM_CLAUDE_ACCOUNT_SHARED_ITEMS; do
    fm_claude_account_share_link "$from/$item" "$dir/$item" "$item" || rc=1
  done
  if [ -d "$from/skills" ]; then
    if [ -L "$dir/skills" ]; then
      printf 'kept skills: it is a link, so its entries are left as they are\n'
    elif [ -e "$dir/skills" ] && [ ! -d "$dir/skills" ]; then
      printf 'kept skills: the account folder has a non-folder entry there\n'
    else
      mkdir -p "$dir/skills" || { echo "error: could not create $dir/skills" >&2; return 1; }
      for entry in "$from/skills"/* "$from/skills"/.[!.]* "$from/skills"/..?*; do
        [ -e "$entry" ] || [ -L "$entry" ] || continue
        base=${entry##*/}
        case "$base" in
          synced|.trash) continue ;;
        esac
        fm_claude_account_share_link "$entry" "$dir/skills/$base" "skills/$base" || rc=1
      done
    fi
  fi
  printf "next, if this folder has no login yet: CLAUDE_CONFIG_DIR='%s' claude\n" "$dir"
  return "$rc"
}

fm_claude_accounts_main() {
  local script_dir fm_root fm_home config cmd from name i state
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  fm_root="${FM_ROOT_OVERRIDE:-$(cd "$script_dir/.." && pwd)}"
  fm_home="${FM_HOME:-${FM_ROOT_OVERRIDE:-$fm_root}}"
  config="${FM_CONFIG_OVERRIDE:-$fm_home/config}"
  cmd=${1-}
  case "$cmd" in
    -h|--help|'')
      sed -n '2,${/^#/!q;p;}' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      [ -n "$cmd" ]
      return
      ;;
    list)
      fm_claude_accounts_load "$config" --syntax-only || {
        echo "error: config/claude-accounts is invalid - $FM_CLAUDE_ACCOUNTS_ERROR" >&2
        return 1
      }
      i=0
      while [ "$i" -lt "${#FM_CLAUDE_ACCOUNT_NAMES[@]}" ]; do
        state=missing
        [ -d "${FM_CLAUDE_ACCOUNT_DIRS[$i]}" ] && state=ready
        printf '%s\t%s\t%s\n' "${FM_CLAUDE_ACCOUNT_NAMES[$i]}" "${FM_CLAUDE_ACCOUNT_DIRS[$i]}" "$state"
        i=$((i + 1))
      done
      ;;
    check)
      fm_claude_accounts_load "$config" || {
        echo "config/claude-accounts is invalid - $FM_CLAUDE_ACCOUNTS_ERROR"
        return 1
      }
      ;;
    resolve)
      [ "$#" -eq 2 ] || { echo "usage: fm-claude-accounts.sh resolve <name>" >&2; return 2; }
      fm_claude_account_resolve "$config" "$2" || { echo "error: $FM_CLAUDE_ACCOUNTS_ERROR" >&2; return 1; }
      [ -z "$FM_CLAUDE_ACCOUNT_DIR" ] || printf '%s\n' "$FM_CLAUDE_ACCOUNT_DIR"
      ;;
    quota-profiles)
      fm_claude_accounts_load "$config" --syntax-only || {
        echo "error: config/claude-accounts is invalid - $FM_CLAUDE_ACCOUNTS_ERROR" >&2
        return 1
      }
      fm_claude_accounts_quota_profiles
      [ -z "$FM_CLAUDE_QUOTA_PROFILES" ] || printf '%s\n' "$FM_CLAUDE_QUOTA_PROFILES"
      ;;
    quota)
      shift
      fm_claude_accounts_load "$config" --syntax-only || {
        echo "error: config/claude-accounts is invalid - $FM_CLAUDE_ACCOUNTS_ERROR; no quota was read" >&2
        return 2
      }
      fm_claude_accounts_quota_profiles
      if [ -n "$FM_CLAUDE_QUOTA_PROFILES" ]; then
        QUOTA_AXI_CLAUDE_PROFILES=$FM_CLAUDE_QUOTA_PROFILES exec quota-axi "$@"
      fi
      exec quota-axi "$@"
      ;;
    share)
      shift
      name=${1-}
      [ -n "$name" ] || { echo "usage: fm-claude-accounts.sh share <name> [--from <folder>]" >&2; return 2; }
      shift
      from="${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}"
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --from)
            [ "$#" -ge 2 ] || { echo "error: --from needs a folder" >&2; return 2; }
            from=$2
            shift 2
            ;;
          *) echo "error: unknown share option: $1" >&2; return 2 ;;
        esac
      done
      fm_claude_accounts_share "$config" "$name" "$from"
      ;;
    *)
      echo "error: unknown command '$cmd' (see --help)" >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  fm_claude_accounts_main "$@"
  exit $?
fi
