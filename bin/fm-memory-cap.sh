#!/usr/bin/env bash
# fm-memory-cap.sh - single owner of the per-worker memory cap: how
# config/worker-memory-max is read, and how a worker's terminal is put under it.
# docs/configuration.md "Worker memory cap" owns what the captain can set and
# what the cap does not reach.
#
# Usage: fm-memory-cap.sh limit <config-dir>
#        fm-memory-cap.sh attach <task-id> <bytes|off> <result-file>
#
# limit prints the home's cap in bytes, or `off`. An absent file means 16G; any
# content but <n>G, <n>M, or off is refused. FM_WORKER_MEMORY_MAX=off is a switch
# for the test suite only, because a stand-in terminal never runs the attach line
# and the spawn would wait for it; any other value of it is refused.
#
# attach is the line bin/fm-spawn.sh types into a ship or scout worker's
# terminal before the agent launches. It caps the shell that ran it, so the
# agent, its shells, background commands, and MCP servers all inherit the cap.
# Running inside the terminal is what makes it work alike on every backend: no
# backend has to report its shell's pid. The result file gets `ok`, or the rest
# of a sentence that starts with the worker's name.
#
# The shell is moved into a systemd user scope of its own,
# fm-cap-<task-id>-<shell pid>.scope:
#   - MemorySwapMax=0, so a capped worker cannot fill the swap instead.
#   - OOMPolicy=continue, so only the process the kernel picks, the largest one,
#     ends; the default, stop, ends everything in the scope with it. A systemd that
#     does not know the property refuses the whole scope, which leaves the
#     worker uncapped rather than fragile.
#   - CollectMode=inactive-or-failed, so a scope that saw a kill is not kept.
# A relaunch or revive in a shell already in its own scope only resizes that
# scope, so what the previous agent left running keeps counting. Every other
# scope, including one this shell merely inherited, is left alone.
#
# An agent-view pilot worker gets no cap: Claude Code's shared background service
# starts its agent, not the worker's terminal, and bin/fm-spawn.sh warns of it.
#
# A secondmate gets no cap. It hands project work to workers, whom its own
# spawns cap with that same exception, and it can be the first to start the
# session server its whole fleet runs in, which would put every worker under one
# worker's limit.
set -u

NO_LIMIT=18446744073709551615

limit() {  # <config-dir>
  local file="$1/worker-memory-max" value=16G
  if [ -n "${FM_WORKER_MEMORY_MAX:-}" ]; then
    [ "$FM_WORKER_MEMORY_MAX" != off ] || { echo off; return; }
    echo "error: the FM_WORKER_MEMORY_MAX environment variable is a test switch that can only be off; it says '$FM_WORKER_MEMORY_MAX'" >&2
    return 1
  fi
  if [ -e "$file" ] || [ -L "$file" ]; then
    value=$(cat "$file") || value=
  fi
  if [ "$value" = off ]; then
    echo off
  elif [[ $value =~ ^([1-9][0-9]{0,5})G$ ]]; then
    echo $((BASH_REMATCH[1] << 30))
  elif [[ $value =~ ^([1-9][0-9]{0,5})M$ ]]; then
    echo $((BASH_REMATCH[1] << 20))
  else
    echo "error: config/worker-memory-max must be a whole number of gigabytes or megabytes such as 16G or 800M, or off; it says '$value'" >&2
    return 1
  fi
}

report() {  # <result>
  printf '%s\n' "$1" > "$RESULT.tmp" && mv -f "$RESULT.tmp" "$RESULT"
  exit
}

user_manager() {  # <method> <signature> <args...>: prints only a refusal
  {
    busctl --user --timeout=5 call org.freedesktop.systemd1 /org/freedesktop/systemd1 \
      org.freedesktop.systemd1.Manager "$@" >/dev/null
  } 2>&1
}

shell_cgroup() {
  sed -n 's/^0:://p' "/proc/$PPID/cgroup" 2>/dev/null
}

attach() {  # <task-id> <bytes|off>
  local unit="fm-cap-$1-$PPID.scope" max=$2 swap=0 refusal path
  local uncapped='runs without a memory cap:'
  path=$(shell_cgroup)
  if [ "${path##*/}" = "$unit" ] && [ "$(cat "/sys/fs/cgroup$path/memory.swap.max" 2>/dev/null)" = 0 ]; then
    uncapped='keeps its earlier memory cap:'
  fi
  if [ "$max" = off ]; then
    [ "${path##*/}" = "$unit" ] || report ok
    max=$NO_LIMIT swap=$NO_LIMIT
  fi
  [ "$(uname -s)" = Linux ] || report "$uncapped only Linux can enforce one"
  command -v busctl >/dev/null 2>&1 || report "$uncapped this machine has no systemd"
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  if [ "${path##*/}" = "$unit" ]; then
    refusal=$(user_manager SetUnitProperties 'sba(sv)' "$unit" true \
      2 MemoryMax t "$max" MemorySwapMax t "$swap") || report "$uncapped systemd refused it ($refusal)"
  else
    refusal=$(user_manager StartTransientUnit 'ssa(sv)a(sa(sv))' "$unit" fail \
      5 PIDs au 1 "$PPID" MemoryMax t "$max" MemorySwapMax t "$swap" \
      OOMPolicy s continue CollectMode s inactive-or-failed 0) || report "$uncapped systemd refused it ($refusal)"
  fi
  [ "$2" != off ] || report ok
  # systemd accepts a limit it has no controller for, so only the kernel's own
  # files prove the cap.
  for _ in $(seq 1 30); do
    path=/sys/fs/cgroup$(shell_cgroup)
    if [ "${path##*/}" = "$unit" ] \
       && [ "$(cat "$path/memory.max" 2>/dev/null)" = "$max" ] \
       && [ "$(cat "$path/memory.swap.max" 2>/dev/null)" = "$swap" ]; then
      report ok
    fi
    sleep 0.1
  done
  report "$uncapped systemd accepted the memory and swap limit, but the kernel does not enforce it"
}

case "${1:-}" in
  limit) [ $# -eq 2 ] && { limit "$2"; exit; } ;;
  attach) [ $# -eq 4 ] && { RESULT=$4; attach "$2" "$3"; } ;;
esac
sed -n '2,${/^#/!q;s/^# \{0,1\}//p;}' "$0" >&2
exit 2
