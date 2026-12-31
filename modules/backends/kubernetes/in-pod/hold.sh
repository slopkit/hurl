#!/bin/sh
# The first process of a preview with `previewFiles`: runs COMMAND in the files
# that take.sh put here, and again when it puts others. Works in any image with
# `sh` and `tar`, and knows nothing about what it runs.
#
# Usage: hold.sh COMMAND
#
#   now              the version that should run
#   versions/<v>/    its files
#   state/running    the version that runs
#   state/ended      a version, and how often it ended by itself
#   state/log        what it said since it was started
command="${1:?which command}"
dir="${PUSH_FILES_DIR:-/push-files}"
state="${dir:?}/state"
mkdir -p "$state" "$dir/versions"
rm -f "${state:?}"/*
# A group of its own, so that all it started ends with it.
session=''
if command -v setsid >/dev/null 2>&1; then session=setsid; fi
shown='' job='' ended=0

start() {
  rm -f "${state:?}/pid" "${state:?}/exit" "${state:?}/said"
  mkfifo "$state/said"
  tee "$state/log" <"$state/said" &
  (
    cd "$dir/versions/$shown" || exit 1
    # shellcheck disable=SC2016
    PUSH_VERSION="$shown" $session sh -c 'echo $$ >"$0"; eval "$1"' "$state/pid" "$command" >"$state/said" 2>&1
    echo $? >"$state/exit"
  ) &
  job=$!
  echo "$shown" >"$state/running"
}

stop() {
  [ -n "$job" ] || return 0
  rm -f "${state:?}/running"
  pid="$(cat "$state/pid" 2>/dev/null)"
  if [ -n "$pid" ]; then
    # Without `--`, which the `kill` of dash and BusyBox does not know here.
    whole="$pid"
    if [ -n "$session" ]; then whole="-$pid"; fi
    kill -TERM "$whole" 2>/dev/null
    (sleep "${PUSH_FILES_GRACE:-5}"; kill -KILL "$whole") >/dev/null 2>&1 &
    late=$!
    wait "$job" 2>/dev/null
    kill "$late" 2>/dev/null
    if [ -n "$session" ]; then kill -KILL "$whole" 2>/dev/null; fi
  else
    kill "$job" 2>/dev/null
  fi
  job=''
}
trap 'stop; exit 0' TERM INT

while :; do
  now="$(cat "$dir/now" 2>/dev/null)"
  if [ "$now" != "$shown" ]; then
    stop
    shown="$now" ended=0
    rm -f "${state:?}/ended"
    start
  elif [ -n "$job" ] && [ -e "$state/exit" ]; then
    # It should not end. Whoever waits for it hears of it, and it gets another try.
    stop
    ended=$((ended + 1))
    echo "$shown $ended" >"$state/ended"
    sleep 1
    start
  fi
  sleep 0.2
done
