#!/bin/sh
# Run against OpenWrt ucode or its host build. Only temporary key files are used.
set -eu
umask 077
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
worker=${1:-"$script_dir/../../forkop/files/usr/lib/support/ssh-access.uc"}
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
export FORKOP_SUPPORT_AUTHORIZED_KEYS="$test_dir/authorized_keys"
export FORKOP_SUPPORT_PUBLIC_KEY="$test_dir/operator.pub"
keyfile=$FORKOP_SUPPORT_AUTHORIZED_KEYS
printf 'ssh-ed25519 AAAA fixture\n' > "$FORKOP_SUPPORT_PUBLIC_KEY"

fail() { printf '%s\n' "$*" >&2; exit 1; }
assert_no_stage() {
    for path in "$test_dir"/.forkop-ssh.*; do
        [ ! -e "$path" ] || fail 'Temporary SSH key staging directory leaked'
    done
}

# Make both add and remove need more than the constrained process can write.
awk 'BEGIN { for (i = 0; i < 256; i++) print "# owner authorization data" }' > "$test_dir/owner"
for op in add remove; do
    cp "$test_dir/owner" "$keyfile"
    if [ "$op" = remove ]; then ucode "$worker" add; fi
    cp "$keyfile" "$test_dir/expected"
    if (
        trap '' XFSZ
        ulimit -f 1
        exec ucode "$worker" "$op"
    ) > "$test_dir/errors" 2>&1; then
        fail "Short write unexpectedly succeeded during $op"
    fi
    grep -q 'Cannot write complete temporary SSH authorization' "$test_dir/errors"
    cmp "$test_dir/expected" "$keyfile"
    assert_no_stage
done

# Simulate an administrator's atomic replacement between preparing the update
# and rechecking the file. Exercise both publishing a revised file and unlink.
awk '
    /let current = snapshot\(\);/ {
        print "        if (!fs.rename(path + \".admin\", path)) die(\"Cannot run concurrent replacement fixture\");"
    }
    { print }
' "$worker" > "$test_dir/race.uc"
for op in add remove; do
    if [ "$op" = add ]; then
        cp "$test_dir/owner" "$keyfile"
    else
        rm -f "$keyfile"
        ucode "$worker" add
    fi
    printf '# edited by owner\n' > "$keyfile.admin"
    if ucode "$test_dir/race.uc" "$op" > "$test_dir/errors" 2>&1; then
        fail "Concurrent replacement unexpectedly allowed during $op"
    fi
    grep -q 'SSH authorization changed concurrently' "$test_dir/errors"
    test "$(cat "$keyfile")" = '# edited by owner'
    assert_no_stage
done

# An identical-content replacement must still be detected by the inode check.
cp "$test_dir/owner" "$keyfile"
cp "$test_dir/owner" "$keyfile.admin"
if ucode "$test_dir/race.uc" add > "$test_dir/errors" 2>&1; then
    fail 'Concurrent identical-content replacement unexpectedly allowed'
fi
grep -q 'SSH authorization changed concurrently' "$test_dir/errors"
cmp "$test_dir/owner" "$keyfile"
assert_no_stage

# Retrying when the write limit has been removed works as usual.
for state in absent empty; do
    if [ "$state" = empty ]; then : > "$test_dir/lease"; fi
    if FORKOP_SUPPORT_LEASE="$test_dir/lease" ucode "$worker" add 2>/dev/null; then
        fail 'Revoked session added an SSH key'
    fi
    cmp "$test_dir/owner" "$keyfile"
done
ucode "$worker" add
ucode "$worker" remove
cmp "$test_dir/owner" "$keyfile"
echo 'Temporary SSH key short writes, concurrent replacements and retry passed'
