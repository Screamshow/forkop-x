#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
version=1.106.7
source_dir=${1:-$root/artifacts/tailscale-lite-source}
output=${2:-$root/artifacts/tailscale-lite/$version}
mkdir -p -- "$output"
output=$(CDPATH= cd -- "$output" && pwd -P)
cd "$source_dir"
test "$(git rev-parse HEAD)" = d2641f8fb86254fe12d145ff57e6846603ef0257
changes=$(git status --porcelain --untracked-files=all)
if [ -n "$changes" ]; then echo 'Use a clean Tailscale checkout' >&2; exit 1; fi
tags=$(./tool/go run ./cmd/featuretags --min --add=cli,netstack,unixsocketidentity,ipnbus,health,osrouter,portlist,portmapper,tailnetlock)
for arch in amd64 arm64; do
    CGO_ENABLED=0 GOOS=linux GOARCH=$arch ./tool/go build -trimpath -tags "$tags" \
        -ldflags "-s -w -X tailscale.com/version.shortStamp=$version -X tailscale.com/version.longStamp=$version-forkop-lite" \
        -o "$output/tailscale-lite-linux-$arch" ./cmd/tailscaled
done
sha256sum "$output"/tailscale-lite-linux-*
wc -c "$output"/tailscale-lite-linux-*
# Stage the matching metadata beside the binaries. The packaged manifest is
# switched separately, after both immutable downloads have been verified.
python3 "$root/scripts/tailscale-lite-manifest.py" "$output" "$version"
