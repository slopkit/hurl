#!/bin/sh
# Takes files while a preview with `previewFiles` runs. ci/lib/preview-files.sh
# calls it from outside, with `kubectl exec`.
#
# Usage: take.sh has VERSION                     are its files here already?
#        take.sh get VERSION BYTES <TAR          puts them here
#        take.sh show VERSION PORT PATH SECONDS  runs it, and waits until it
#                                                answers at PATH ("": is there)
dir="${PUSH_FILES_DIR:-/push-files}"
state="${dir:?}/state"
version="${2:?which version}"
case "$version" in *[!0-9a-f]*) echo "$version is no version" >&2; exit 2 ;; esac

answers() {
  # Not every image has something to ask with. The cluster asks too.
  if [ -n "$2" ] && command -v curl >/dev/null 2>&1; then
    curl -fsS -m 5 -o /dev/null "http://127.0.0.1:$1$2" 2>/dev/null
  elif [ -n "$2" ] && command -v wget >/dev/null 2>&1; then
    wget -q -T 5 -O /dev/null "http://127.0.0.1:$1$2" 2>/dev/null
  else
    sleep 2
    [ ! -e "$state/exit" ]
  fi
}

case "$1" in
  has) [ -d "$dir/versions/$version" ] ;;
  get)
    new="$dir/versions/new.$$"
    trap 'rm -rf "${dir:?}/versions/new.$$" "${dir:?}/versions/new.$$.tar"' EXIT
    mkdir -p "$new"
    cat >"$new.tar" || exit 1
    # A connection that breaks looks like the end of the files.
    if [ "$(wc -c <"$new.tar" | tr -d ' ')" != "${3:?how many bytes}" ]; then
      echo "Not all files of $version arrived." >&2
      exit 1
    fi
    tar -C "$new" -xof "$new.tar" || exit 1
    rm -rf "${dir:?}/versions/${version:?}"
    mv "$new" "$dir/versions/$version"
    ;;
  show)
    if [ "$(cat "$dir/now" 2>/dev/null)" != "$version" ]; then
      echo "$version" >"$dir/now.new" && mv "$dir/now.new" "$dir/now" || exit 1
    fi
    end=$(($(date +%s) + ${5:-180}))
    while [ "$(date +%s)" -lt "$end" ]; do
      case "$(cat "$state/ended" 2>/dev/null)" in "$version "[3-9]*) break ;; esac
      if [ "$(cat "$state/running" 2>/dev/null)" = "$version" ] && answers "$3" "$4"; then
        find "${dir:?}/versions" -mindepth 1 -maxdepth 1 ! -name "$version" -exec rm -rf {} +
        exit 0
      fi
      sleep 0.2
    done
    echo "This version does not come up. It says:" >&2
    tail -n 60 "$state/log" >&2
    exit 1
    ;;
  *) echo "usage: take.sh has|get|show" >&2; exit 2 ;;
esac
