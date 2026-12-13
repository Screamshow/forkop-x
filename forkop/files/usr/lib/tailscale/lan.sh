#!/bin/sh
# Owned native Tailscale forwarding. No global routes, UCI or system tailscaled changes.
set -eu
umask 077
mkdir -p /var/lock /var/run/forkop/ui-state
exec 9>/var/lock/forkop-tailscale-network.lock
# OpenWrt BusyBox provides flock; a firmware built without it must say so.
command -v flock >/dev/null 2>&1 || { echo "flock is required (BusyBox flock applet)" >&2; exit 1; }
flock -x 9
state=/etc/forkop-tailscale
owned=/var/run/forkop/ui-state/tailscale-lan-owned
mode=${1:-setup}
exit_icmp_request=${2:-}
exit_icmp_lan_routes=${3:-}
exit_icmp_guard_ready=0
# One ucode run for all constants; shell-env quotes every value.
constants=$(ucode /usr/lib/forkop/core/constants.uc shell-env)
eval "$constants"
table=$NFT_TABLE_NAME
interfaces=$NFT_INTERFACE_SET_NAME
mark=$NFT_FAKEIP_MARK
tproxy=$SB_TPROXY_INBOUND_PORT
private_lan='{ 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 }'
exit_probe_chain=forkop_ts_exit_probe
# A transient bit on public TUN ingress only; cleared before mangle or routing.
exit_probe_mark=0x01000000
exit_probe_clear=0xfeffffff
case "$table:$interfaces" in *[!a-zA-Z0-9_:]*) exit 1;; esac
case "$mark" in 0x*[!0-9a-fA-F]*) exit 1;; esac
case "$tproxy" in ''|*[!0-9]*) exit 1;; esac

# /sbin/ip can resolve to BusyBox even when the ip-full package is installed.
# A fresh IPv4 routing table may not exist yet, which iproute2 reports as an error.
supports_route_table() {
    for family in -4 -6; do
        if output=$(LC_ALL=C "$1" "$family" route show table 52743 2>&1); then
            continue
        fi
        case "$output" in
            'Error: ipv4: FIB table does not exist.'*|'Error: ipv6: FIB table does not exist.'*) ;;
            *) return 1;;
        esac
    done
}

ip_command=/usr/libexec/ip-full
if [ ! -x "$ip_command" ] || ! supports_route_table "$ip_command"; then
    ip_command=$(command -v ip)
    if [ -z "$ip_command" ] || ! supports_route_table "$ip_command"; then
        echo "Tailscale LAN and Exit Node require ip with IPv4 and IPv6 routing table 52743 support (ip-full)." >&2
        exit 1
    fi
fi
ip() { "$ip_command" "$@"; }

remove_exit_probe() {
    nft flush chain inet "$table" "$exit_probe_chain" 2>/dev/null || true
    nft delete chain inet "$table" "$exit_probe_chain" 2>/dev/null || true
}

# Keep in sync with Xrust cleanup_network. Retry routes without claiming nft ownership.
cleanup_owned_routes() {
    pending="$owned.routes"
    if [ -r "$owned" ]; then
        generation=legacy
        if grep -q '^p243 ' "$owned"; then
            generation=p243
        fi
        claims='rule-4 route-4 rule-6 route-6'
    elif [ ! -f "$owned" ] && [ -r "$pending" ]; then
        read -r generation claims < "$pending" || return 1
    else
        return 0
    fi
    case "$generation" in
        p243) rule_proto=243; route_proto=243;;
        legacy) rule_proto=0; route_proto=3;;
        *) return 1;;
    esac
    retry=''
    for family in -4 -6; do
        case " $claims " in *" rule$family "*)
            expected="104: from all fwmark 0x880000/0xff0000 lookup 52743 proto $rule_proto"
            if rows=$(ip "$family" -N -details rule show 2>/dev/null); then
                rule=$(printf '%s\n' "$rows" | awk '$1=="104:" {$1=$1; print}')
                if [ "$rule" = "$expected" ]; then
                    ip "$family" rule del priority 104 from all fwmark 0x880000/0xff0000 table 52743 protocol "$rule_proto" 2>/dev/null ||
                        retry="$retry rule$family"
                elif printf '%s\n' "$rule" | grep -Fxq "$expected"; then
                    retry="$retry rule$family"
                fi
            else
                retry="$retry rule$family"
            fi;;
        esac
        case " $claims " in *" route$family "*) ;; *) continue;; esac
        prefix=100.64.0.0/10
        attrs='scope 253'
        metric=0
        if [ "$family" = -6 ]; then
            prefix=fd7a:115c:a1e0::/48
            attrs='scope 0 metric 1024 pref medium'
            metric=1024
        fi
        expected="1 $prefix dev forkop-tslan proto $route_proto $attrs"
        if rows=$(LC_ALL=C ip "$family" -N -details route show table 52743 exact "$prefix" 2>&1); then
            route=$(printf '%s\n' "$rows" | awk '{sub(/ linkdown( |$)/," "); $1=$1; print}')
            if [ "$route" = "$expected" ]; then
                ip "$family" route del table 52743 "$prefix" dev forkop-tslan proto "$route_proto" metric "$metric" 2>/dev/null ||
                    retry="$retry route$family"
            elif printf '%s\n' "$route" | grep -Fxq "$expected"; then
                retry="$retry route$family"
            fi
        else
            case "$rows" in
                'Error: ipv4: FIB table does not exist.'*|'Error: ipv6: FIB table does not exist.'*) ;;
                *) retry="$retry route$family";;
            esac
        fi
    done
    if [ -n "$retry" ]; then
        printf '%s\n' "$generation$retry" > "$pending.new" && mv "$pending.new" "$pending"
    else
        rm -f "$pending"
    fi
}
# End owned route cleanup

cleanup() {
    cleanup_owned_routes
    remove_exit_probe
    for chain in forward input; do
        nft -a list chain inet fw4 "$chain" 2>/dev/null | sed -n '/comment "forkop-native-tailscale"/s/.*# handle \([0-9][0-9]*\).*/\1/p' | while read -r handle; do
            nft delete rule inet fw4 "$chain" handle "$handle" 2>/dev/null || true
        done
    done
    nft flush chain inet fw4 forkop_native_ts_input 2>/dev/null || true
    nft delete chain inet fw4 forkop_native_ts_input 2>/dev/null || true
    if [ -f "$owned" ]; then
        nft delete table inet forkop_native_tailscale 2>/dev/null || true
        configured=$(uci -q get forkop.settings.source_network_interfaces || true)
        case " $configured " in *' forkop-tslan '*) ;; *)
            nft delete element inet "$table" "$interfaces" '{ "forkop-tslan" }' 2>/dev/null || true;;
        esac
        rm -f "$owned"
    fi
}
[ "$mode" = cleanup ] && { cleanup; exit 0; }
if [ "$mode" = prepare-upgrade ]; then
    # Run this trusted helper BEFORE the old init script or Xrust is stopped.
    # Legacy cleanup uses the presence of the active marker as permission to
    # flush table 52743. Keep periodic setup out until init takes over.
    # Keep a separate claim across stop failures and interrupted attempts.
    # The old handlers must never see this as permission to flush the table.
    claim="$owned.upgrade"
    [ -f "$owned" ] || [ -f "$claim" ] || exit 0
    exec 8>/var/lock/forkop-tailscale-upgrade.lock
    flock -xn 8 || exit 1
    if [ -e "$owned" ]; then
        [ -f "$owned" ] && [ -r "$owned" ] && [ ! -L "$owned" ] || exit 1
    fi
    init=/etc/init.d/forkop-tailscale
    [ -x "$init" ] || exit 1
    stopping=/var/run/forkop/ui-state/tailscale-stopping
    if [ ! -f "$claim" ]; then
        [ ! -e "$stopping" ] || exit 1
        (set -C; : > "$claim") || exit 1
    fi
    [ -f "$stopping" ] || (set -C; : > "$stopping") || exit 1
    if [ -f "$owned" ]; then cleanup; fi
    [ ! -e "$owned" ] || exit 1
    # The stop hook calls lan.sh and transport.sh under this same lock.
    exec 9>&-
    "$init" stop || exit 1
    # rc.common can report success before the process has actually exited.
    # Require both removal from procd and disappearance of the native worker.
    stopped() {
        services=$(ubus -t 2 call service list '{"name":"forkop-tailscale"}') || return 1
        [ "$(printf '%s' "$services" | tr -d ' \t\r\n')" = '{}' ] || return 1
        ucode -e '
            let fs = require("fs");
            let paths = fs.glob("/proc/[0-9]*/cmdline");
            if (!length(paths)) exit(1);
            for (let path in paths) {
                let raw = fs.readfile(path);
                if (raw == null && fs.stat(path)) exit(1);
                let args = split(raw || "", chr(0));
                if (args[1] == "tailscale-luci") exit(1);
            }
        '
    }
    tries=0
    until stopped; do
        [ "$tries" -lt 5 ] || exit 1
        tries=$((tries+1))
        sleep 1
    done
    exec 9>/var/lock/forkop-tailscale-network.lock
    flock -x 9
    [ ! -e "$owned" ] && [ -f "$stopping" ] || exit 1
    rm -f "$claim"
    exit 0
fi
[ ! -f /var/run/forkop/ui-state/tailscale-stopping ] || exit 1
[ ! -e "$owned.upgrade" ] || exit 1
[ -e /sys/class/net/forkop-tslan ] || exit 1
[ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] || exit 1
lan_requested=0
lan_candidate=0
lan_device=''
local_ports_have_address=1
if [ -f "$state/lan.json" ]; then
    lan_requested=1
    lan_device=$(jsonfilter -i "$state/lan.json" -e '@.device' 2>/dev/null || true)
    case "$lan_device" in
        ''|forkop-tslan|lo|*[!a-zA-Z0-9_.-]*) ;;
        *) [ ! -e "/sys/class/net/$lan_device" ] || lan_candidate=1;;
    esac
fi
exit_requested=0
exit_candidate=0
wan=''
if [ -f "$state/exit-enabled" ]; then
    exit_requested=1
    wan=$( { ip -4 route show default; ip -6 route show default; } | awk '
        { for(i=1;i<NF;i++) if($i=="dev" && $(i+1) !~ /[^a-zA-Z0-9_.-]/ &&
          $(i+1) != "forkop-tslan" && $(i+1) != "lo") print $(i+1) }' | sort -u)
    if [ -n "$wan" ] && nft list set inet "$table" "$interfaces" >/dev/null 2>&1 &&
        nft list chain inet "$table" mangle >/dev/null 2>&1 &&
        nft list chain inet "$table" proxy >/dev/null 2>&1; then
        exit_candidate=1
    fi
fi

report() {
    case "$mode" in
        setup-status)
            if [ "$exit_icmp_guard_ready" = 1 ] && [ "$2" = 1 ]; then
                printf 'lan=%s exit=1 exit_icmp=1\n' "$1"
            else
                printf 'lan=%s exit=%s\n' "$1" "$2"
            fi;;
        setup-lan)
            [ "$1" = 1 ] || return 1
            [ "$local_ports_have_address" = 1 ] || return 2;;
        check-lan) [ "$1" = 1 ];;
        *) # The previous Xrust uses the exit status for both modes.
            [ "$lan_requested$exit_requested" != 00 ] &&
                [ "$lan_requested$exit_requested" = "$1$2" ];;
    esac
}

# Leave a previous installation guarded even if both modes lost prerequisites.
if [ "$lan_candidate$exit_candidate" = 00 ] && [ ! -f "$owned" ]; then
    report 0 0
    exit $?
fi
# Retry only the unresolved entries before a new session. Check modes are read-only.
if [ ! -f "$owned" ] && [ -f "$owned.routes" ]; then
    case "$mode" in check|check-lan) ;; *)
        cleanup_owned_routes
        [ ! -f "$owned.routes" ] || exit 1;;
    esac
fi
# Preserve an active pre-tagging session until cleanup, including partial repairs.
tag='p243 '
rule_protocol=243
route_protocol=243
rule_suffix=' proto 243'
if [ -f "$owned" ] && ! grep -q '^p243 ' "$owned"; then
    tag=''
    rule_protocol=0
    route_protocol=3
    rule_suffix=''
fi

ensure_routes() {
    for family in -4 -6; do
        prefix=100.64.0.0/10
        [ "$family" = -4 ] || prefix=fd7a:115c:a1e0::/48
        [ -n "$(ip "$family" route show table 52743 2>/dev/null)" ] ||
            ip "$family" route add table 52743 "$prefix" dev forkop-tslan proto "$route_protocol"
        ip "$family" rule show | grep -q '^104:' ||
            ip "$family" rule add priority 104 fwmark 0x880000/0xff0000 table 52743 protocol "$rule_protocol"
    done
}

# Refuse another owner's table, priority or overlapping policy selector.
for family in -4 -6; do
    rules=$(ip "$family" rule show)
    if printf '%s\n' "$rules" | grep -q '^104:'; then
        [ -f "$owned" ] || exit 1
        [ "$(printf '%s\n' "$rules" | grep -c '^104:')" = 1 ] || exit 1
        [ "$(printf '%s\n' "$rules" | awk '$1=="104:" {$1=$1; print}')" = "104: from all fwmark 0x880000/0xff0000 lookup 52743$rule_suffix" ] || exit 1
    fi
    while read -r priority selector; do
        [ -n "$selector" ] || continue
        [ "$priority" != 104: ] || continue
        value=${selector%/*}; mask=${selector#*/}
        [ "$mask" != "$selector" ] || mask=0xffffffff
        case "$value:$mask" in *[!0-9a-fA-Fx:]*) exit 1;; esac
        [ $((mask & 0xff0000)) = 0 ] || [ $(((value ^ 0x880000) & mask & 0xff0000)) != 0 ] || exit 1
    done <<EOF
$(printf '%s\n' "$rules" | awk '{for(i=1;i<NF;i++) if($i=="fwmark") print $1, $(i+1)}')
EOF
    routes=$(ip "$family" route show table 52743 2>/dev/null || true)
    if [ -n "$routes" ]; then
        [ -f "$owned" ] || exit 1
        expected=100.64.0.0/10
        [ "$family" = -4 ] || expected=fd7a:115c:a1e0::/48
        [ "$(printf '%s\n' "$routes" | wc -l)" = 1 ] || exit 1
        route=$(printf '%s\n' "$routes" | awk '{sub(/ linkdown( |$)/," "); $1=$1; print}')
        base="$expected dev forkop-tslan$rule_suffix"
        case "$family:$route" in
            "-4:$base"|"-4:$base scope link"|"-6:$base"|"-6:$base metric 1024 pref medium") ;;
            *) exit 1;;
        esac
    fi
done
if nft list table inet forkop_native_tailscale >/dev/null 2>&1; then
    [ -f "$owned" ] || exit 1
fi
case "$mode" in
    check|check-lan) report "$lan_candidate" "$exit_candidate"; exit $?;;
esac
local_rules=''
local_ports=''
local_ports_read=1
if [ "$lan_candidate" = 1 ] && [ -f "$state/local-ports" ]; then
    local_ports=$(cat "$state/local-ports") || local_ports_read=0
fi
if [ "$local_ports_read" = 1 ] && [ -n "$local_ports" ]; then
    # Use only private addresses currently assigned to the LAN device.
    # The advertised subnet and tailnet policy are checked before TUN ingress.
    addresses=$(ip -o -4 addr show dev "$lan_device" scope global) || local_ports_read=0
fi
if [ "$local_ports_read" = 0 ] && [ "$mode" = setup-lan ]; then
    exit 1
fi
if [ "$local_ports_read" = 1 ] && [ -n "$local_ports" ]; then
    addresses=$(printf '%s\n' "$addresses" | awk '
        $3 == "inet" {
            split($4, cidr, "/")
            split(cidr[1], ip, ".")
            if (ip[1] == 10 || (ip[1] == 172 && ip[2] >= 16 && ip[2] <= 31) ||
                (ip[1] == 192 && ip[2] == 168)) {
                printf "%s%s", delimiter, cidr[1]
                delimiter = ", "
            }
        }')
    if [ -n "$addresses" ]; then
        local_rules=$(printf '%s\n' "$local_ports" | awk -F ',' -v addresses="$addresses" '
            function rule(proto) {
                if (ports[proto] != "")
                    printf "add rule inet fw4 forkop_native_ts_input ip daddr { %s } %s dport { %s } accept\n",
                        addresses, proto, ports[proto]
            }
            NR == 1 && NF <= 128 {
                for (i = 1; i <= NF; i++) {
                    if ($i !~ /^(tcp|udp):[1-9][0-9]*$/)
                        exit
                    split($i, entry, ":")
                    proto = entry[1]
                    port = entry[2]
                    if (port + 0 > 65535)
                        exit
                    if (!seen[$i]++)
                        ports[proto] = ports[proto] (ports[proto] ? ", " : "") port
                }
                valid = 1
            }
            END {
                if (NR != 1 || !valid) exit
                rule("tcp")
                rule("udp")
            }
        ')
    else
        # A successful query with no private address removes obsolete rules.
        local_ports_have_address=0
    fi
fi
# Tailscale assigns IPv6 tailnet addresses even with an IPv4-only WAN.
# A router-wide default can disable IPv6 on this newly created owned TUN.
# Enable only this interface so its required tailnet route can be installed.
ipv6_disabled=/proc/sys/net/ipv6/conf/forkop-tslan/disable_ipv6
if [ -f "$ipv6_disabled" ] && [ "$(cat "$ipv6_disabled")" != 0 ]; then
    printf '0\n' > "$ipv6_disabled"
fi
created=0
if ! owned_ruleset=$(nft -j list table inet forkop_native_tailscale 2>/dev/null); then
    ip link set forkop-tslan mtu 1280 up
    if [ ! -f "$owned" ]; then
        printf '%s\n' "$tag" > "$owned"
        trap 'cleanup' EXIT
    fi
    ensure_routes
    nft -f - <<EOF
table inet forkop_native_tailscale {
    set egress { type ifname; }
    chain mark_reply { type filter hook prerouting priority -151; policy accept;
        iifname "forkop-tslan" ct mark set (ct mark & 0xff00ffff) | 0x880000
        ct direction reply ct mark & 0xff0000 == 0x880000 meta mark set (meta mark & 0xfb00ffff) | 0x880000
    }
    chain route_reply { type route hook output priority -149; policy accept;
        ct direction reply ct mark & 0xff0000 == 0x880000 meta mark set (meta mark & 0xfb00ffff) | 0x880000
    }
    chain nat { type nat hook postrouting priority srcnat; policy accept;
        iifname "forkop-tslan" oifname @egress masquerade
    }
    chain guard { type filter hook forward priority -2; policy accept;
        iifname "forkop-tslan" oifname != @egress drop
    }
}
EOF
    trap - EXIT
    created=1
fi
[ -f "$owned" ] || exit 1
# Routes can be lost on interface/network reconfiguration while nftables survives.
ensure_routes
batch=/tmp/forkop-ts-lan.$$.nft
trap 'rm -f "$batch"' EXIT
forwarding_sets_match() {
    printf '%s\n' "$owned_ruleset" | ucode -e '
        let expected = {
            egress: json("[" + ARGV[0] + "]"),
            lan_egress: ARGV[1] == "1" ? [ARGV[2]] : [],
            exit_ingress: ARGV[3] == "1" ? ["forkop-tslan"] : []
        };
        let actual = {};
        for (let entry in json(require("fs").stdin.read("all"))?.nftables || [])
            if (entry.set != null)
                actual[entry.set.name] = entry.set.elem || [];
        for (let name in keys(expected))
            if (actual[name] == null || sprintf("%J", sort(actual[name])) != sprintf("%J", sort(expected[name])))
                exit(1);
    ' "$elements" "$lan_candidate" "$lan_device" "$active_exit"
}

write_exit_icmp_guard() {
    guard=$(nft list chain inet forkop_native_tailscale guard_exit_icmp 2>/dev/null || true)
    # Guard negotiation is limited to the owned IPv4 route through this TUN.
    # Losing the owned table then also removes its reply mark and the TUN path.
    negotiate=0
    if { [ "$exit_icmp_request" = exit-icmp ] || [ "$exit_icmp_request" = exit-icmp-v2 ]; } &&
        [ "$active_exit" = 1 ] &&
        tun_routes=$(ip -4 route show table all dev forkop-tslan) &&
        [ "$(printf '%s\n' "$tun_routes" | wc -l)" = 1 ]; then
        case "$tun_routes" in
            '100.64.0.0/10 table 52743'|'100.64.0.0/10 table 52743 '*|\
            '100.64.0.0/10 dev forkop-tslan table 52743'|'100.64.0.0/10 dev forkop-tslan table 52743 '*) negotiate=1;;
        esac
    fi
    if [ "$negotiate" = 0 ]; then
        if [ -n "$guard" ]; then
            printf 'flush chain inet forkop_native_tailscale guard_exit_icmp\n'
            printf 'delete chain inet forkop_native_tailscale guard_exit_icmp\n'
        fi
        return
    fi

    # Older cores classify replies from advertised LAN addresses separately.
    # V2 permits verified exit errors from an overlapping upstream address,
    # so it must run the conntrack guard for every private source.
    if [ "$exit_icmp_request" = exit-icmp-v2 ]; then
        exit_icmp_lan_routes=''
    fi
    if [ -n "$exit_icmp_lan_routes" ]; then
        # Match the running core's advertisements, even during a LAN config change.
        printf '%s\n' "$exit_icmp_lan_routes" | awk -F ', ' '
            NR != 1 { exit 1 }
            { for (i = 1; i <= NF; i++)
                if ($i !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) exit 1 }
        ' || return 1
    fi
    digest=$(printf '%s' "$exit_icmp_lan_routes" | sha256sum) || return 1
    comment="forkop-native-tailscale-icmp:${digest%% *}"
    count=5
    [ -z "$exit_icmp_lan_routes" ] || count=6
    if [ "$(printf '%s\n' "$guard" | grep -Fc "comment \"$comment\"")" != "$count" ]; then
        if [ -n "$guard" ]; then
            printf 'flush chain inet forkop_native_tailscale guard_exit_icmp\n'
        else
            printf 'add chain inet forkop_native_tailscale guard_exit_icmp { type filter hook postrouting priority -2; policy accept; }\n'
        fi
        # Only the conntrack reply of an owned flow may carry errors from
        # these sources to the TUN. The core also checks the quoted route and grant.
        printf 'add rule inet forkop_native_tailscale guard_exit_icmp oifname != "forkop-tslan" return comment "%s"\n' "$comment"
        if [ -n "$exit_icmp_lan_routes" ]; then
            printf 'add rule inet forkop_native_tailscale guard_exit_icmp ip saddr { %s } return comment "%s"\n' "$exit_icmp_lan_routes" "$comment"
        fi
        printf 'add rule inet forkop_native_tailscale guard_exit_icmp ip saddr != { 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16 } return comment "%s"\n' "$comment"
        printf 'add rule inet forkop_native_tailscale guard_exit_icmp ct state related ct direction reply ct mark & 0xff0000 == 0x880000 return comment "%s"\n' "$comment"
        printf 'add rule inet forkop_native_tailscale guard_exit_icmp icmp type destination-unreachable icmp code 4 drop comment "%s"\n' "$comment"
        printf 'add rule inet forkop_native_tailscale guard_exit_icmp icmp type time-exceeded icmp code 0 drop comment "%s"\n' "$comment"
    fi
    exit_icmp_guard_ready=1
}

apply_rules() {
    active_exit=$1
    elements=''
    if [ "$lan_candidate" = 1 ]; then
        elements="\"$lan_device\""
    fi
    if [ "$active_exit" = 1 ]; then
        for device in $wan; do
            [ "$lan_candidate" != 1 ] || [ "$device" != "$lan_device" ] || continue
            elements="${elements}${elements:+, }\"$device\""
        done
    fi
    signature="${tag}$lan_candidate $active_exit $lan_device $elements $mark $tproxy $local_rules"
    refresh=$created
    if [ "$local_ports_read" = 1 ] && [ "$(cat "$owned")" != "$signature" ]; then
        refresh=1
    fi
    # The saved signature can survive a partial nftables reset.
    if [ "$refresh" = 0 ] && ! forwarding_sets_match; then
        refresh=1
    fi
    input_hook=0
    input_chain_missing=0
    nft list chain inet fw4 input | grep -q 'comment "forkop-native-tailscale"' && input_hook=1
    {
        if ! nft list chain inet forkop_native_tailscale guard_ingress >/dev/null 2>&1; then
            # Migrate an existing owned table in the same transaction as the modes.
            printf 'add set inet forkop_native_tailscale lan_egress { type ifname; }\n'
            printf 'add set inet forkop_native_tailscale exit_ingress { type ifname; }\n'
            printf 'add chain inet forkop_native_tailscale guard_ingress { type filter hook prerouting priority -152; policy accept; }\n'
            printf 'add rule inet forkop_native_tailscale guard_ingress iifname != "forkop-tslan" return\n'
            printf 'add rule inet forkop_native_tailscale guard_ingress ip daddr %s return\n' "$private_lan"
            printf 'add rule inet forkop_native_tailscale guard_ingress iifname != @exit_ingress drop\n'
            printf 'insert rule inet forkop_native_tailscale guard iifname "forkop-tslan" ip daddr %s oifname != @lan_egress drop\n' "$private_lan"
            refresh=1
        fi
        if ! nft list chain inet forkop_native_tailscale guard_exit_proxy >/dev/null 2>&1; then
            # A public packet must see the current proxy table in this traversal.
            # Use two hooks around its probe and consume the bit before classification.
            printf 'add chain inet forkop_native_tailscale reset_exit_probe { type filter hook prerouting priority -154; policy accept; }\n'
            printf 'add rule inet forkop_native_tailscale reset_exit_probe iifname != "forkop-tslan" return\n'
            printf 'add rule inet forkop_native_tailscale reset_exit_probe ip daddr %s return\n' "$private_lan"
            printf 'add rule inet forkop_native_tailscale reset_exit_probe meta mark set meta mark & %s\n' "$exit_probe_clear"
            printf 'add chain inet forkop_native_tailscale guard_exit_proxy { type filter hook prerouting priority -152; policy accept; }\n'
            printf 'add rule inet forkop_native_tailscale guard_exit_proxy iifname != "forkop-tslan" return\n'
            printf 'add rule inet forkop_native_tailscale guard_exit_proxy ip daddr %s return\n' "$private_lan"
            printf 'add rule inet forkop_native_tailscale guard_exit_proxy meta mark & %s == 0 drop\n' "$exit_probe_mark"
            printf 'add rule inet forkop_native_tailscale guard_exit_proxy meta mark set meta mark & %s\n' "$exit_probe_clear"
        fi
        if [ "$mode" = setup-status ]; then
            exit_icmp_guard_ready=0
            write_exit_icmp_guard || return 1
        fi
        if [ "$refresh" = 1 ]; then
            printf 'flush set inet forkop_native_tailscale egress\n'
            [ -z "$elements" ] || printf 'add element inet forkop_native_tailscale egress { %s }\n' "$elements"
            printf 'flush set inet forkop_native_tailscale lan_egress\n'
            [ "$lan_candidate" != 1 ] ||
                printf 'add element inet forkop_native_tailscale lan_egress { "%s" }\n' "$lan_device"
            printf 'flush set inet forkop_native_tailscale exit_ingress\n'
            [ "$active_exit" != 1 ] ||
                printf 'add element inet forkop_native_tailscale exit_ingress { "forkop-tslan" }\n'
        fi
        if [ "$active_exit" = 1 ]; then
            probe=$(nft list chain inet "$table" "$exit_probe_chain" 2>/dev/null || true)
            if ! printf '%s\n' "$probe" | grep -q 'comment "forkop-native-tailscale-exit-probe"'; then
                # This chain is intentionally absent from a freshly rebuilt proxy table.
                if [ -n "$probe" ]; then
                    printf 'flush chain inet %s %s\n' "$table" "$exit_probe_chain"
                else
                    printf 'add chain inet %s %s { type filter hook prerouting priority -153; policy accept; }\n' "$table" "$exit_probe_chain"
                fi
                printf 'add rule inet %s %s iifname != "forkop-tslan" return\n' "$table" "$exit_probe_chain"
                printf 'add rule inet %s %s ip daddr %s return\n' "$table" "$exit_probe_chain" "$private_lan"
                printf 'add rule inet %s %s iifname @%s meta mark set meta mark | %s comment "forkop-native-tailscale-exit-probe"\n' "$table" "$exit_probe_chain" "$interfaces" "$exit_probe_mark"
                refresh=1
            fi
            if [ "$refresh" = 1 ] ||
                ! nft get element inet "$table" "$interfaces" '{ "forkop-tslan" }' >/dev/null 2>&1; then
                printf 'add element inet %s %s { "forkop-tslan" }\n' "$table" "$interfaces"
            fi
        fi
        if ! nft list chain inet fw4 forward | grep -q 'comment "forkop-native-tailscale"'; then
            printf 'insert rule inet fw4 forward iifname "forkop-tslan" accept comment "forkop-native-tailscale"\n'
        fi
        # fw4 can retain the jump while losing individual ACL rules. Reinstall
        # the small owned chain atomically at each periodic reconciliation.
        if [ "$input_hook" = 0 ] || [ "$refresh" = 1 ] || [ "$mode" = setup-lan ] || [ "$mode" = setup-status ]; then
            if ! input_chain=$(nft list chain inet fw4 forkop_native_ts_input 2>/dev/null); then
                input_chain_missing=1
                printf 'add chain inet fw4 forkop_native_ts_input\n'
            fi
            # Periodic reconciliation can repair forwarding while retaining the
            # previous local-port ACL if its addresses are temporarily unreadable.
            if [ "$local_ports_read" = 1 ] || [ "$input_chain_missing" = 1 ] ||
                ! printf '%s\n' "$input_chain" | grep -Eq '^[[:space:]]*drop[[:space:]]*$'; then
                printf 'flush chain inet fw4 forkop_native_ts_input\n'
                printf 'add rule inet fw4 forkop_native_ts_input meta mark & %s == %s meta l4proto { tcp, udp } accept\n' "$mark" "$mark"
                [ -z "$local_rules" ] || printf '%s\n' "$local_rules"
                printf 'add rule inet fw4 forkop_native_ts_input drop\n'
            fi
            [ "$input_hook" = 1 ] ||
                printf 'insert rule inet fw4 input iifname "forkop-tslan" jump forkop_native_ts_input comment "forkop-native-tailscale"\n'
        fi
    } > "$batch" || return 1
    [ ! -f /var/run/forkop/ui-state/tailscale-stopping ] || return 1
    [ ! -s "$batch" ] || nft -f "$batch" || return 1
    if [ "$local_ports_read" = 1 ]; then
        printf '%s\n' "$signature" > "$owned.new" && mv "$owned.new" "$owned" || return 1
    elif [ "$input_chain_missing" = 1 ]; then
        # Input exceptions now need restoring even if the old signature matches.
        printf '%s\n' "$tag" > "$owned" || return 1
    fi
    if [ "$active_exit" = 0 ]; then
        # A concurrent proxy-table rebuild must not invalidate committed LAN rules.
        remove_exit_probe
        if nft get element inet "$table" "$interfaces" '{ "forkop-tslan" }' >/dev/null 2>&1; then
            configured=$(uci -q get forkop.settings.source_network_interfaces || true)
            case " $configured " in
                *' forkop-tslan '*) ;;
                *) nft delete element inet "$table" "$interfaces" '{ "forkop-tslan" }' 2>/dev/null || true;;
            esac
        fi
    fi
}

if apply_rules "$exit_candidate"; then
    report "$lan_candidate" "$exit_candidate"
elif [ "$exit_candidate" = 1 ] && apply_rules 0; then
    # The proxy set can vanish between the readiness check and the nft transaction.
    report "$lan_candidate" 0
else
    report 0 0
fi
