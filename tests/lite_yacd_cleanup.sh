#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
work=$(cd -P "$work" && pwd)
cleanup="$ROOT/forkop/lite/yacd-cleanup.sh"
manifest="$work/stock.sha256"
stock="$work/stock"
mkdir -p "$stock/assets"
printf 'stock index\n' > "$stock/index.html"
printf 'stock script\n' > "$stock/assets/script.js"
printf 'stock image\n' > "$stock/icon.png"
(cd "$stock" && sha256sum index.html assets/script.js icon.png) > "$manifest"

cp -R "$stock" "$work/pure"
sh "$cleanup" "$work/pure" "$manifest"
[ ! -e "$work/pure" ]
sh "$cleanup" "$work/pure" "$manifest"

cp -R "$stock" "$work/mixed"
printf 'custom script\n' > "$work/mixed/assets/script.js"
printf 'unknown file\n' > "$work/mixed/user.css"
printf 'outside file\n' > "$work/outside.txt"
rm "$work/mixed/icon.png"
ln -s "$work/outside.txt" "$work/mixed/icon.png"
sh "$cleanup" "$work/mixed" "$manifest"
[ ! -e "$work/mixed/index.html" ]
[ "$(cat "$work/mixed/assets/script.js")" = 'custom script' ]
[ "$(cat "$work/mixed/user.css")" = 'unknown file' ]
[ -L "$work/mixed/icon.png" ] && [ "$(cat "$work/outside.txt")" = 'outside file' ]

cp -R "$stock" "$work/custom"
printf 'my own dashboard\n' > "$work/custom/index.html"
sh "$cleanup" "$work/custom" "$manifest"
[ "$(cat "$work/custom/index.html")" = 'my own dashboard' ]
[ -f "$work/custom/assets/script.js" ] && [ -f "$work/custom/icon.png" ]

ln -s "$stock" "$work/alias"
sh "$cleanup" "$work/alias" "$manifest"
[ -f "$stock/index.html" ]
cp -R "$stock" "$work/symlink-assets"
rm "$work/symlink-assets/assets/script.js"
rmdir "$work/symlink-assets/assets"
ln -s "$stock/assets" "$work/symlink-assets/assets"
sh "$cleanup" "$work/symlink-assets" "$manifest"
[ -L "$work/symlink-assets/assets" ] && [ -f "$stock/assets/script.js" ]
echo 'PASS: YACD cleanup removes exact stock files and preserves custom files and symlinks'
