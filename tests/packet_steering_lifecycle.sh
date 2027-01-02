#!/bin/sh
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export work
sh "$repo/tests/packet_steering_topology.sh" --fixture "$work"
mkdir -p "$work/bin" "$work/var/run" "$work/usr/share/forkop" "$work/etc/init.d"
src=$repo/forkop/files/usr/share/forkop
sed "s|^root=$|root=$work|" "$src/steering" > "$work/steering"
grep -Fxq "root=$work" "$work/steering"
cp "$src/steering-topology" "$work/usr/share/forkop/"
cat > "$work/bin/uci" <<'EOF'
#!/bin/sh
cat "$work/mode"
EOF
cat > "$work/etc/init.d/forkop" <<'EOF'
#!/bin/sh
[ "$1" = status ] && [ -f "$work/running" ]
EOF
cat > "$work/bin/taskset" <<'EOF'
#!/bin/sh
[ "$1" = -pc ] && [ "$3" = 733 ] || exit 1
echo "$2" >> "$work/writes"
[ ! -f "$work/reject" ] || exit 1
sed -i "s/^Cpus_allowed_list:.*/Cpus_allowed_list: $2/" "$work/proc/$3/status"
[ ! -f "$work/partial" ] || [ "$2" = 0 ]
EOF
chmod +x "$work/bin/"* "$work/steering" "$work/etc/init.d/forkop" "$work/usr/share/forkop/steering-topology"
export PATH="$work/bin:$PATH"
steer() { "$work/steering" "$1"; }
inactive() { if steer status; then echo 'unexpected active profile' >&2; exit 1; fi; }
cpu() { [ "$(awk '/Cpus_allowed_list/{print $2}' "$work/proc/733/status")" = "$1" ]; }
state=$work/var/run/forkop-steering.state
touch "$work/running"
for mode in '' 0 1; do
    echo "$mode" > "$work/mode"
    steer event
    steer apply
    inactive
    [ ! -e "$work/writes" ]
done
echo 2 > "$work/mode"
steer event
steer status
cpu 1
steer apply & first=$!
steer event
wait "$first"
[ "$(cat "$work/writes")" = 1 ]
# Failed reads and failed writes must leave a retryable rollback record.
for file in status stat; do
    mv "$work/proc/733/$file" "$work/saved"
    if steer restore; then exit 1; fi
    [ -s "$state" ]
    mv "$work/saved" "$work/proc/733/$file"
done
echo 1 > "$work/mode"
touch "$work/reject"
if steer restore; then exit 1; fi
cpu 1
[ -s "$state" ]
rm "$work/reject"
steer event
cpu 0
[ ! -e "$state" ]
echo 2 > "$work/mode"
steer apply
# Simulate a stock reload, a manual affinity change and a mode change.
taskset -pc 0 733
inactive
steer event
cpu 1
taskset -pc 3 733
inactive
steer restore
cpu 3
[ ! -e "$state" ]
taskset -pc 0 733
steer apply
echo 1 > "$work/mode"
steer event
cpu 0
inactive
echo 2 > "$work/mode"
steer apply
rm "$work/running"
steer restore
steer event
cpu 0
# A successful package upgrade or an explicit button press can apply mode 2
# without starting Forkop. A late interface event after stop cannot do so.
steer apply
steer status
steer restore
steer event
cpu 0
touch "$work/running"
# A platform hook takes precedence. Do not retain our own optimization.
steer apply
mkdir -p "$work/usr/libexec/platform"
touch "$work/usr/libexec/platform/packet-steering.sh"
inactive
steer event
cpu 0
steer apply
cpu 0
rm "$work/usr/libexec/platform/packet-steering.sh"
for failure in reject partial; do
    touch "$work/$failure"
    if steer apply; then exit 1; fi
    cpu 0
    [ ! -e "$state" ]
    rm "$work/$failure"
done
steer apply
sed -i 's/10001$/10002/' "$work/proc/733/stat"
inactive
steer restore
cpu 1
[ ! -e "$state" ]
[ "$(cat "$work/sys/class/net/eth1/queues/rx-0/rps_cpus")" = f ]
echo 'Packet Steering lifecycle checks passed'
