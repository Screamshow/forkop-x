#!/bin/sh
set -eu

directory=$1
manifest=$2

# Use an absolute manifest path and a real directory. In particular, never
# follow a symlink from Xrust's workdir into another dashboard's files.
case "$directory:$manifest" in /*:/*) ;; *) exit 1 ;; esac
[ -r "$manifest" ] && [ -d "$directory" ] || exit 0
cd -P -- "$directory"
[ "$(pwd -P)" = "$directory" ] || exit 0

matches() {
    local path="$1" digest="$2" actual
    [ -f "$path" ] && [ ! -L "$path" ] || return 1
    actual="$(sha256sum < "$path")" || return 1
    [ "${actual%% *}" = "$digest" ]
}

# A stock index identifies the dashboard. A customized or foreign index
# leaves the entire directory alone, even if some shared assets match.
index_digest=$(awk '$2 == "index.html" { print $1; exit }' "$manifest")
[ -n "$index_digest" ] && matches index.html "$index_digest" || exit 0

removed_asset=0
while read -r digest path; do
    case "$path" in
        ''|index.html|/*|*..*|*[!A-Za-z0-9_./-]*) continue ;;
        assets/*) [ -d assets ] && [ ! -L assets ] || continue
                  case "${path#assets/}" in */*) continue ;; esac ;;
        */*) continue ;;
    esac
    [ "${#digest}" -eq 64 ] || continue
    if matches "$path" "$digest"; then
        rm -- "$path"
        case "$path" in assets/*) removed_asset=1 ;; esac
    fi
done < "$manifest"

# Leave the marker until the other files have been processed so an interrupted
# cleanup can be retried. Removing directories succeeds only when empty.
if matches index.html "$index_digest"; then rm -- index.html; fi
if [ "$removed_asset" = 1 ]; then rmdir -- assets 2>/dev/null || true; fi
cd ..
rmdir -- "$directory" 2>/dev/null || true
