#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
view=luci-static/resources/view/forkop
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
package="$work/luci-app-forkop"
cp -r "$root/luci-app-forkop" "$package"
printf 'stale generated artifact\n' > "$package/generated/$view/stale-renamed.js"

for layout in htdocs www; do
    mkdir -p "$work/$layout"
    cp -r "$package/htdocs/." "$work/$layout/"
    sh "$package/stage-compact-assets.sh" "$package" "$work/$layout"
    [ ! -e "$work/$layout/$view/stale-renamed.js" ]
    cmp "$work/$layout/$view/section.js" "$package/generated/$view/section.js"
    sed 's/__FORKOP_EDITION_VARIABLE__/full/g' "$package/htdocs/$view/main.js" | \
        cmp "$work/$layout/$view/main.js" -
    cmp "$work/$layout/$view/tailscale.js" "$package/generated/$view/tailscale.js"
done
diff -r "$work/htdocs" "$work/www"
mkdir -p "$work/lite"
cp -r "$package/htdocs/." "$work/lite/"
sh "$package/stage-compact-assets.sh" "$package" "$work/lite" lite
[ ! -e "$work/lite/$view/tailscale.js" ]
sed 's/__FORKOP_EDITION_VARIABLE__/lite/g' "$package/htdocs/$view/main.js" | \
    cmp "$work/lite/$view/main.js" -

cp "$package/htdocs/$view/section.js" "$package/htdocs/$view/additional.js"
if sh "$package/stage-compact-assets.sh" "$package" "$work/www" > "$work/unlisted.log" 2>&1; then
    printf 'Unlisted handwritten LuCI view accepted\n' >&2
    exit 1
fi
grep -Fq 'Missing compact LuCI asset in manifest: additional.js' "$work/unlisted.log"
printf 'PASS: SDK and standalone LuCI overlays match and reject stale/unlisted entries\n'
