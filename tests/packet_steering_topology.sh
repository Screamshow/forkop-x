#!/bin/sh
set -eu

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

make_named_thread() {
    fixture="$1"
    thread_pid="$2"
    thread_name="$3"
    thread_cpu="$4"
    thread_start="$5"
    mkdir -p "$fixture/proc/$thread_pid"
    printf '%s\n' "$thread_name" >"$fixture/proc/$thread_pid/comm"
    printf 'Kthread:\t1\nCpus_allowed_list:\t%s\n' "$thread_cpu" >"$fixture/proc/$thread_pid/status"
    printf '%s (%s) S 2 0 0 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 %s\n' \
        "$thread_pid" "$thread_name" "$thread_start" >"$fixture/proc/$thread_pid/stat"
}

make_thread() {
    make_named_thread "$1" "$2" "napi/mtk_eth-$3" "$4" "$5"
}

make_fixture() {
    fixture="$1"
    mkdir -p "$fixture"
    [ -z "$(ls -A "$fixture")" ] || fail "Fixture directory is not empty: $fixture"
    fixture="$(CDPATH= cd -- "$fixture" && pwd -P)"

    cpu_dir="$fixture/sys/devices/system/cpu"
    mkdir -p "$cpu_dir"
    printf '0-3\n' >"$cpu_dir/online"
    for cpu in 0 1 2 3; do
        mkdir -p "$cpu_dir/cpu$cpu/topology"
        printf '%s\n' "$cpu" >"$cpu_dir/cpu$cpu/topology/thread_siblings_list"
    done
    mkdir -p "$fixture/sys/bus/platform/drivers/mtk_soc_eth" \
        "$fixture/sys/devices/platform/15100000.ethernet"
    ln -s "$fixture/sys/bus/platform/drivers/mtk_soc_eth" \
        "$fixture/sys/devices/platform/15100000.ethernet/driver"
    for netdev in eth0 eth1; do
        device_dir="$fixture/sys/class/net/$netdev"
        mkdir -p "$device_dir/queues/rx-0" "$device_dir/queues/tx-0"
        ln -s "$fixture/sys/devices/platform/15100000.ethernet" "$device_dir/device"
        printf 'f\n' >"$device_dir/queues/rx-0/rps_cpus"
    done

    make_thread "$fixture" 732 5 0 10000
    make_thread "$fixture" 733 6 0 10001
    printf '           CPU0       CPU1       CPU2       CPU3\n' >"$fixture/proc/interrupts"
    for irq in 120 121; do
        mkdir -p "$fixture/proc/irq/$irq"
        printf ' %s:  100  0  0  0  GICv3  229  Level  15100000.ethernet\n' "$irq" \
            >>"$fixture/proc/interrupts"
        printf '0\n' >"$fixture/proc/irq/$irq/effective_affinity_list"
        printf '0-3\n' >"$fixture/proc/irq/$irq/smp_affinity_list"
    done
    mkdir -p "$fixture/tmp/sysinfo"
    printf 'glinet,gl-mt6000\n' >"$fixture/tmp/sysinfo/board_name"
    printf 'GL.iNet GL-MT6000\n' >"$fixture/tmp/sysinfo/model"
}

if [ "${1:-}" = --fixture ]; then
    [ "$#" -eq 2 ] || fail "Usage: $0 --fixture DIRECTORY"
    make_fixture "$2"
    exit
fi

[ "$#" -le 1 ] || fail "Usage: $0 [STEERING_TOPOLOGY_SCRIPT]"
repo="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
topology="${1:-$repo/forkop/files/usr/share/forkop/steering-topology}"
[ -f "$topology" ] || fail "Missing topology script: $topology"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

expect() {
    description="$1"
    expected="$2"
    shift 2
    output="$(sh "$topology" "$@")" || fail "$description returned an error"
    [ "$output" = "$expected" ] || fail "$description produced [$output], expected [$expected]"
}

new_case() {
    case_dir="$work/$1"
    make_fixture "$case_dir"
}

new_case baseline
expect 'Four separate cores' '733 1 0' "$case_dir"
printf 'another-vendor,another-board\n' >"$case_dir/tmp/sysinfo/board_name"
printf 'Another board\n' >"$case_dir/tmp/sysinfo/model"
expect 'Model name is irrelevant' '733 1 0' "$case_dir"
expect 'Stock reload reset the managed thread' '733 1 0' "$case_dir" 733 1

# Regular fixture files hide short-read behavior of real sysfs on OpenWrt.
# Use a read-only link for one known single-thread core where available.
native=/sys/devices/system/cpu/cpu0/topology/thread_siblings_list
if [ "$(cat "$native" 2>/dev/null || :)" = 0 ]; then
    new_case native-siblings
    ln -sf "$native" "$case_dir/sys/devices/system/cpu/cpu0/topology/thread_siblings_list"
    expect 'Read a native sysfs sibling list' '733 1 0' "$case_dir"
fi

new_case renamed-ports
net_dir="$case_dir/sys/class/net"
mv "$net_dir/eth0" "$net_dir/lan-cpu"
mv "$net_dir/eth1" "$net_dir/wan-cpu"
mkdir -p "$net_dir/br-lan" "$net_dir/pppoe-wan"
expect 'The strategy follows the physical controller after netdev renames' '733 1 0' "$case_dir"

new_case managed
make_thread "$case_dir" 733 6 1 10001
expect 'Managed split stays eligible' '733 1 0' "$case_dir" 733 1
expect 'Existing unmanaged split stays untouched' '' "$case_dir"
expect 'Managed state with the wrong PID is ignored' '' "$case_dir" 732 1

new_case sparse-cpus
printf '0,2,4,6\n' >"$case_dir/sys/devices/system/cpu/online"
for cpu in 4 6; do
    cpu_topology="$case_dir/sys/devices/system/cpu/cpu$cpu/topology"
    mkdir -p "$cpu_topology"
    printf '%s\n' "$cpu" >"$cpu_topology/thread_siblings_list"
done
for netdev in eth0 eth1; do
    printf '55\n' >"$case_dir/sys/class/net/$netdev/queues/rx-0/rps_cpus"
done
expect 'Sparse online CPU IDs' '733 2 0' "$case_dir"

new_case distinct-irq-cpu
printf '1\n' >"$case_dir/proc/irq/121/effective_affinity_list"
expect 'Destination avoids effective IRQ CPUs' '733 2 0' "$case_dir"

new_case thread-names
make_thread "$case_dir" 732 11 0 10000
make_thread "$case_dir" 733 9 0 10001
expect 'Compare NAPI thread suffixes numerically' '732 1 0' "$case_dir"

for online in 0 0-1 0-2 0-7; do
    new_case "cpu-count-$online"
    printf '%s\n' "$online" >"$case_dir/sys/devices/system/cpu/online"
    expect "No validated strategy for CPU set $online" '' "$case_dir"
done

new_case smt
for cpu in 0 1; do
    printf '0-1\n' >"$case_dir/sys/devices/system/cpu/cpu$cpu/topology/thread_siblings_list"
done
for cpu in 2 3; do
    printf '2-3\n' >"$case_dir/sys/devices/system/cpu/cpu$cpu/topology/thread_siblings_list"
done
expect 'Four logical CPUs on two physical cores' '' "$case_dir"

new_case missing-cpu-topology
rm "$case_dir/sys/devices/system/cpu/cpu3/topology/thread_siblings_list"
expect 'Unknown CPU topology' '' "$case_dir"

new_case no-napi
rm "$case_dir/proc/732/comm" "$case_dir/proc/733/comm"
expect 'No eligible NAPI threads' '' "$case_dir"

new_case extra-napi
make_thread "$case_dir" 734 7 0 10002
expect 'Additional NAPI thread makes mapping ambiguous' '' "$case_dir"

new_case duplicate-napi
make_thread "$case_dir" 732 6 0 10000
expect 'Duplicate NAPI thread names' '' "$case_dir"

new_case userspace
printf 'Kthread:\t0\nCpus_allowed_list:\t0\n' >"$case_dir/proc/733/status"
expect 'Userspace process with a matching name' '' "$case_dir"
printf 'Cpus_allowed_list:\t0\n' >"$case_dir/proc/733/status"
expect 'Unconfirmed thread identity' '' "$case_dir"

new_case manual-pinning
make_thread "$case_dir" 732 5 3 10000
make_thread "$case_dir" 733 6 3 10001
expect 'Both workers already pinned away from IRQs' '' "$case_dir"

new_case irqbalance
mkdir -p "$case_dir/proc/60"
printf 'irqbalance\n' >"$case_dir/proc/60/comm"
expect 'irqbalance manages affinity' '' "$case_dir"

new_case platform-hook
mkdir -p "$case_dir/usr/libexec/platform"
printf '#!/bin/sh\n' >"$case_dir/usr/libexec/platform/packet-steering.sh"
expect 'Existing platform hook' '' "$case_dir"
rm "$case_dir/usr/libexec/platform/packet-steering.sh"
ln -s "$case_dir/missing-hook" "$case_dir/usr/libexec/platform/packet-steering.sh"
expect 'Dangling platform hook' '' "$case_dir"

new_case unknown-driver
mkdir -p "$case_dir/sys/bus/platform/drivers/other"
driver="$case_dir/sys/devices/platform/15100000.ethernet/driver"
rm "$driver"
ln -s "$case_dir/sys/bus/platform/drivers/other" "$driver"
expect 'Unknown Ethernet driver' '' "$case_dir"

new_case separate-controllers
other_controller="$case_dir/sys/devices/platform/15200000.ethernet"
mkdir -p "$other_controller"
ln -s "$case_dir/sys/bus/platform/drivers/mtk_soc_eth" "$other_controller/driver"
rm "$case_dir/sys/class/net/eth1/device"
ln -s "$other_controller" "$case_dir/sys/class/net/eth1/device"
expect 'Ambiguous NAPI ownership with separate MAC controllers' '' "$case_dir"

new_case extra-rx
mkdir -p "$case_dir/sys/class/net/eth1/queues/rx-1"
printf 'f\n' >"$case_dir/sys/class/net/eth1/queues/rx-1/rps_cpus"
expect 'Multiple RX queues' '' "$case_dir"

new_case custom-rps
printf 'd\n' >"$case_dir/sys/class/net/eth1/queues/rx-0/rps_cpus"
expect 'Custom RPS affinity' '' "$case_dir"

new_case missing-irq
rm "$case_dir/proc/irq/120/effective_affinity_list"
expect 'Unknown effective IRQ affinity' '' "$case_dir"

make_cpu_fixture() {
    cpu_dir="$case_dir/sys/devices/system/cpu"
    mkdir -p "$cpu_dir"
    printf '0-%s\n' "$last_cpu" >"$cpu_dir/online"
    cpu=0
    while [ "$cpu" -le "$last_cpu" ]; do
        cpu_topology="$cpu_dir/cpu$cpu/topology"
        mkdir -p "$cpu_topology"
        printf '%s\n' "$cpu" >"$cpu_topology/thread_siblings_list"
        cpu=$((cpu + 1))
    done
}

new_veth_case() {
    case_dir="$work/$1"
    last_cpu="$2"
    make_cpu_fixture
    for netdev in fkl123 fkw123; do
        device_dir="$case_dir/sys/class/net/$netdev"
        mkdir -p "$device_dir/queues/rx-0" "$device_dir/queues/tx-0"
        printf '1\n' >"$device_dir/threaded"
        printf '%x\n' "$(((1 << (last_cpu + 1)) - 1))" >"$device_dir/queues/rx-0/rps_cpus"
    done
    make_named_thread "$case_dir" 832 napi/fkl123-1 0 20000
    make_named_thread "$case_dir" 833 napi/fkw123-2 0 20001
}

expect_veth() {
    expect "$1" "$2" --lab-veth fkl123 fkw123 "$case_dir"
}

new_veth_case veth-four 3
expect_veth 'Four separate cores with two lab veth workers' '833 1 0'
expect 'The automatic path skips lab veth devices' '' "$case_dir"
make_named_thread "$case_dir" 832 napi/fkl123-1 2 20000
make_named_thread "$case_dir" 833 napi/fkw123-2 2 20001
expect_veth 'The target differs from the original CPU' '833 0 2'

new_veth_case veth-eight 7
expect_veth 'Eight separate cores with two lab veth workers' '833 1 0'

for last in 1 2 8; do
    new_veth_case "veth-cpu-count-$last" "$last"
    expect_veth "No lab strategy for $((last + 1)) cores" ''
done

new_veth_case veth-smt 3
printf '0-1\n' >"$cpu_dir/cpu0/topology/thread_siblings_list"
printf '0-1\n' >"$cpu_dir/cpu1/topology/thread_siblings_list"
expect_veth 'Lab strategy skips SMT topology' ''

new_veth_case veth-already-split 3
make_named_thread "$case_dir" 833 napi/fkw123-2 3 20001
expect_veth 'Lab strategy skips already split workers' ''

new_veth_case veth-extra-worker 3
make_named_thread "$case_dir" 834 napi/fkw123-3 0 20002
expect_veth 'Additional NAPI worker makes the queue mapping ambiguous' ''

new_veth_case veth-worker-mismatch 3
make_named_thread "$case_dir" 833 napi/fkw1234-2 0 20001
expect_veth 'A worker must match the complete interface name' ''

new_veth_case veth-userspace 3
printf 'Kthread:\t0\nCpus_allowed_list:\t0\n' >"$case_dir/proc/833/status"
expect_veth 'Lab strategy requires kernel workers' ''

new_veth_case veth-rps 3
printf 'd\n' >"$case_dir/sys/class/net/fkl123/queues/rx-0/rps_cpus"
expect_veth 'Lab strategy skips custom RPS affinity' ''

new_veth_case veth-threaded 3
printf '0\n' >"$case_dir/sys/class/net/fkw123/threaded"
expect_veth 'Lab strategy requires threaded interfaces' ''

new_veth_case veth-unknown-queue 3
mkdir -p "$case_dir/sys/class/net/fkw123/queues/rx-1"
expect_veth 'Lab strategy skips multiple RX queues' ''

new_veth_case veth-device-backed 3
ln -s "$case_dir/missing-device" "$case_dir/sys/class/net/fkw123/device"
expect_veth 'Lab strategy skips a port with a backing device link' ''

make_pci_port() {
    pci_port=$1
    pci_slot=$2
    pci_irq=$3
    pci_driver=$4
    pci_irq_cpu=$5
    pci_bus="$case_dir/sys/bus/pci"
    pci_device="$case_dir/sys/devices/pci0000:00/0000:00:11.0/$pci_slot"
    pci_net="$pci_device/net/$pci_port"
    mkdir -p "$pci_net/queues/rx-0" "$pci_net/queues/tx-0" \
        "$pci_bus/drivers/$pci_driver" "$case_dir/sys/class/net" \
        "$case_dir/proc/irq/$pci_irq"
    ln -s "$pci_device" "$pci_net/device"
    ln -s "$pci_net" "$case_dir/sys/class/net/$pci_port"
    ln -s "$pci_bus" "$pci_device/subsystem"
    ln -s "$pci_bus/drivers/$pci_driver" "$pci_device/driver"
    printf '1\n' >"$pci_net/type"
    printf '1\n' >"$pci_net/threaded"
    printf '0x020000\n' >"$pci_device/class"
    printf '%s\n' "$pci_irq" >"$pci_device/irq"
    printf '%x\n' "$(((1 << (last_cpu + 1)) - 1))" >"$pci_net/queues/rx-0/rps_cpus"
    printf '%s\n' "$pci_irq_cpu" >"$case_dir/proc/irq/$pci_irq/effective_affinity_list"
    printf ' %s:  100  0  0  0  IO-APIC  %s-fasteoi  %s\n' \
        "$pci_irq" "$pci_irq" "$pci_port" >>"$case_dir/proc/interrupts"
}

new_pci_case() {
    case_dir="$work/$1"
    last_cpu="$2"
    make_cpu_fixture
    mkdir -p "$case_dir/proc"
    printf '           CPU0       CPU1       CPU2       CPU3\n' >"$case_dir/proc/interrupts"
    make_pci_port eth0 0000:02:00.0 18 e1000 0
    make_pci_port eth1 0000:02:02.0 16 other_driver 1
    mkdir -p "$case_dir/sys/class/net/lo" "$case_dir/sys/class/net/br-lan"
    make_named_thread "$case_dir" 942 napi/eth0-123 0 30000
    make_named_thread "$case_dir" 943 napi/eth1-245 0 30001
}

expect_discover() {
    expect "$1" "$2" --discover "$case_dir"
}

expect_pci_plan() {
    expect "$1" "$2" --plan-pci "$case_dir"
}

new_pci_case pci-four 3
expect_discover 'Recognize two PCI Ethernet devices independent of driver names' 'pci eth0 18 eth1 16'
expect_pci_plan 'Move the second worker away from both effective IRQ CPUs' '943 2 0'
expect 'The automatic path keeps the PCI pair untouched' '' "$case_dir"

new_pci_case pci-eight 7
printf '000000ff\n' >"$case_dir/sys/class/net/eth1/queues/rx-0/rps_cpus"
expect_pci_plan 'Plan placement on eight separate cores' '943 2 0'

new_pci_case pci-two 1
expect_discover 'Discovery includes a pair on a two-core system' 'pci eth0 18 eth1 16'
expect_pci_plan 'No placement plan on two cores' ''

new_pci_case pci-unthreaded 3
printf '0\n' >"$case_dir/sys/class/net/eth1/threaded"
rm "$case_dir/proc/943/comm"
expect_discover 'Discover a pair without threaded NAPI' 'pci eth0 18 eth1 16'
expect_pci_plan 'Require threaded NAPI for placement' ''

new_pci_case pci-unknown-rps 3
printf '3\n' >"$case_dir/sys/class/net/eth1/queues/rx-0/rps_cpus"
expect_pci_plan 'Preserve nonstandard RPS masks' ''

new_pci_case pci-shared-irq 3
sed 's/eth1$/eth1, audio/' "$case_dir/proc/interrupts" >"$case_dir/shared"
mv "$case_dir/shared" "$case_dir/proc/interrupts"
expect_discover 'Reject the shared IRQ even with an exact port action' ''

new_pci_case pci-incorrect-action 3
sed 's/eth1$/eth10/' "$case_dir/proc/interrupts" >"$case_dir/renamed"
mv "$case_dir/renamed" "$case_dir/proc/interrupts"
expect_discover 'Reject a nonmatching IRQ action' ''

new_pci_case pci-extra-action 3
printf ' 20:  100  0  0  0  IO-APIC  20-fasteoi  eth0\n' >>"$case_dir/proc/interrupts"
expect_discover 'Reject the same port action on multiple interrupt lines' ''

new_pci_case pci-unknown-irq-affinity 3
printf '0-1\n' >"$case_dir/proc/irq/16/effective_affinity_list"
expect_pci_plan 'Require an unambiguous effective IRQ CPU' ''

new_pci_case pci-extra-queue 3
mkdir -p "$case_dir/sys/class/net/eth1/queues/rx-1"
expect_discover 'Reject hardware with multiple RX queues' ''

new_pci_case pci-third-port 3
make_pci_port eth2 0000:02:03.0 17 third_driver 2
expect_discover 'Reject a PCI Ethernet topology with three candidate ports' ''

new_pci_case pci-msi 3
msi_dir="$case_dir/sys/class/net/eth0/device/msi_irqs"
mkdir -p "$msi_dir"
printf 'msi\n' >"$msi_dir/18"
expect_discover 'Recognize a device with a single matching MSI IRQ' 'pci eth0 18 eth1 16'
printf 'msi\n' >"$msi_dir/19"
expect_discover 'Reject multiple MSI IRQs' ''
rm "$msi_dir/18"
expect_discover 'Reject a mismatched MSI IRQ' ''

new_pci_case pci-same-device 3
endpoint="$case_dir/sys/class/net/eth1/device"
rm "$endpoint"
ln -s "$(readlink "$case_dir/sys/class/net/eth0/device")" "$endpoint"
expect_discover 'Require separate backing controllers' ''

new_pci_case pci-ambiguous-worker 3
make_named_thread "$case_dir" 944 napi/eth1-246 0 30002
expect_pci_plan 'Reject a port with multiple matching NAPI workers' ''

new_pci_case pci-incorrect-worker 3
make_named_thread "$case_dir" 943 napi/eth10-245 0 30001
expect_pci_plan 'Require a complete interface name in the worker identity' ''

new_pci_case pci-userspace-worker 3
printf 'Kthread:\t0\nCpus_allowed_list:\t0\n' >"$case_dir/proc/943/status"
expect_pci_plan 'Require the PCI worker to be a kernel thread' ''

new_pci_case pci-preexisting-split 3
make_named_thread "$case_dir" 943 napi/eth1-245 2 30001
expect_pci_plan 'Preserve the existing affinity of a split pair' ''

printf 'Packet Steering topology checks passed\n'
