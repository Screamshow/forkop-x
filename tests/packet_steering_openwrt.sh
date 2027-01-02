#!/bin/sh
# Native ash, UCI, ucode and Forkop in a disposable root. No live mounts.
set -eu
[ "$(id -u)" = 0 ] && grep -qi VMware /tmp/sysinfo/model || exit 1
repo=$(cd "$(dirname "$0")/.." && pwd)
root=$(mktemp -d /tmp/fkp-steering-root.XXXXXX)
trap 'rm -rf "$root"' EXIT
sh "$repo/tests/packet_steering_topology.sh" --fixture "$root"
cd "$root"
mkdir -p bin dev lib sbin usr/bin usr/lib usr/share/forkop var/run etc/config etc/init.d etc/rc.d tmp/.uci
# Rebase the synthetic sysfs links for the chroot.
ln -sfn /sys/bus/platform/drivers/mtk_soc_eth sys/devices/platform/15100000.ethernet/driver
for port in eth0 eth1; do
    ln -sfn /sys/devices/platform/15100000.ethernet "sys/class/net/$port/device"
done
cp -a /lib/*.so* lib/
cp -a /usr/lib/*.so* /usr/lib/ucode usr/lib/
cp /bin/busybox bin/
for cmd in sh cat mkdir rm awk grep readlink mv chmod sed touch head cut tr mktemp date sleep rmdir basename dirname; do
    ln -s busybox "bin/$cmd"
done
cp /sbin/uci sbin/
cp /usr/bin/ucode usr/bin/
cp "$repo/forkop/files/usr/bin/forkop" usr/bin/
chmod +x usr/bin/forkop
cp "$(readlink -f "$(command -v flock)")" usr/bin/flock
: > dev/null
mkdir -p proc/self
printf '901 (ucode) R 1 0 0 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 40000\n' > proc/self/stat
printf '1000.00 800.00\n' > proc/uptime
cp -R "$repo/forkop/files/usr/lib" usr/lib/forkop
# Exercise the report formatter without running network diagnostics.
cat > pci-info.uc <<'EOF'
let detected = "pci eth0 18 eth1 16\n";
function command_output_from_args(args) {
    assert(length(args) == 2 && args[0] == "/usr/share/forkop/steering-topology" && args[1] == "--discover");
    return detected;
}
EOF
sed -n '/^function steering_pci_info(/,/^}/p' usr/lib/forkop/diagnostics/runtime.uc >> pci-info.uc
cat >> pci-info.uc <<'EOF'
assert(steering_pci_info("masked") == "Packet Steering: PCI Ethernet, IRQ 18/16 (detection only)");
assert(steering_pci_info("raw") == "Packet Steering: PCI Ethernet (eth0, eth1), IRQ 18/16 (detection only)");
detected = "";
assert(steering_pci_info("raw") == "");
EOF
ucode pci-info.uc
cp "$repo/forkop/files/usr/share/forkop"/steering* usr/share/forkop/
printf "config settings 'settings'\n\toption enabled '0'\n" > etc/config/forkop
printf "config globals 'globals'\n\toption keep 'untouched'\n" > etc/config/network
cat > etc/init.d/packet_steering <<'EOF'
#!/bin/sh
[ "$1" = restart ] || exit 1
uci -q get 'network.@globals[0].packet_steering' >> /tmp/restarts
EOF
cat > bin/taskset <<'EOF'
#!/bin/sh
[ "$1" = -pc ] && [ "$3" = 733 ] && [ ! -e /tmp/reject ] || exit 1
echo "$2" >> /tmp/writes
sed -i "s/^Cpus_allowed_list:.*/Cpus_allowed_list: $2/" /proc/733/status
EOF
printf '%s\n' '#!/bin/sh' '[ "$*" = "list tables" ]' > bin/nft
printf '%s\n' '#!/bin/sh' 'echo "{}"' > bin/ubus
chmod +x usr/share/forkop/steering* etc/init.d/packet_steering bin/taskset bin/nft bin/ubus
cat > verify <<'EOF'
set -eu
export PATH=/bin:/sbin:/usr/bin
export FORKOP_LIB=/usr/lib/forkop
unset FORKOP_PACKAGE_TEST_MODE IPKG_INSTROOT FORKOP_UCI_CONFIG_DIR FORKOP_UCI_STATE_FILE UCI_STATE
key='network.@globals[0].packet_steering'
helper=/usr/share/forkop/steering
button() { forkop component_action packet_steering "$1"; }
upgrade() { forkop package_postinst; }
cpu() { [ "$(awk '/Cpus_allowed_list:/{print $2}' /proc/733/status)" = "$1" ]; }
mode() { [ "$(uci -q get "$key" || :)" = "$1" ]; }
info() {
    forkop get_system_info > /tmp/info
    ucode -e 'let s = json(require("fs").readfile("/tmp/info"));
        assert(s.packet_steering_mode === ARGV[0]);
        assert(s.packet_steering_optimized === (ARGV[1] == "yes"));
        assert(s.packet_steering_restore_pending === (ARGV[2] == "pending"));' "$1" "$2" "${3:-no}"
}
for value in '' 0 1 2; do
    if [ -n "$value" ]; then uci set "$key=$value"; uci commit network; fi
    upgrade
    upgrade
    mode "$value"
    if [ "$value" = 2 ]; then
        cpu 1
        "$helper" status
        info 2 yes
        echo d > /sys/class/net/eth1/queues/rx-0/rps_cpus
        info 2 no
        echo f > /sys/class/net/eth1/queues/rx-0/rps_cpus
        info 2 yes
        [ "$(cat /tmp/writes)" = 1 ]
    else
        cpu 0
        [ ! -e /tmp/writes ]
    fi
    [ ! -e /tmp/restarts ]
    echo "postinst x2 mode=$value OK"
done
# A platform hook takes precedence, including on an already optimized router.
mkdir -p /usr/libexec/platform
touch /usr/libexec/platform/packet-steering.sh
upgrade
mode 2
cpu 0
info 2 no
rm /usr/libexec/platform/packet-steering.sh
upgrade
cpu 1
info 2 yes
button restore
mode 1
info 1 no
cpu 0
button enable
mode 2
cpu 1
info 2 yes
"$helper" status
touch /tmp/reject
if button restore >/tmp/failed; then exit 1; fi
grep -q 'original NAPI affinity' /tmp/failed
mode 1
cpu 1
info 1 no pending
if forkop package_prerm remove 2>/tmp/remove-error; then exit 1; fi
grep -q 'original NAPI affinity' /tmp/remove-error
rm /tmp/reject
button restore
cpu 0
info 1 no
[ ! -e /var/run/forkop-steering.state ]
echo 0-1 >/sys/devices/system/cpu/online
button enable
upgrade
mode 2
cpu 0
info 2 no
if "$helper" status; then exit 1; fi
[ "$(cat /tmp/restarts)" = "$(printf '1\n2\n1\n1\n2')" ]
[ "$(uci get network.globals.keep)" = untouched ]
for port in eth0 eth1; do
    [ "$(cat /sys/class/net/$port/queues/rx-0/rps_cpus)" = f ]
done
echo 'Packet Steering native UCI, button, upgrade and rollback passed'
EOF
chroot "$root" /bin/sh /verify
