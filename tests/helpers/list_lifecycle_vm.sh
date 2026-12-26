#!/bin/sh
# Shared fixture for tests that exercise the installed Forkop X lifecycle.

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

initd() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/initd.uc" "$@"; }
state() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/state.uc" "$@"; }
updates() { ucode -L "$FORKOP_LIB" "$FORKOP_LIB/components/updates.uc" "$@"; }

packages() {
    if command -v apk >/dev/null; then apk list --installed; else opkg list-installed; fi | sort
}

wait_for() {
    local remaining=$1
    shift
    while ! "$@"; do
        [ "$remaining" -gt 0 ] || return 1
        sleep 1
        remaining=$((remaining - 1))
    done
}

core_ready() {
    test -s "$runtime_state/watchdog.ready" &&
        state sing-box-single-owned-service-runtime &&
        state xrust-runtime-ports-ready &&
        state forkop-running forkop ForkopTable 0x04000000
}

core_absent() {
    ! /etc/init.d/forkop-xrust running && ! pidof xrust >/dev/null
}

start_forkop() {
    initd start-service lifecycle-fixture "$$"
}

stop_forkop() {
    /etc/init.d/forkop stop
    initd cancel-scheduled-start-retry
    core_absent || fail 'Xrust is still running after stop'
}

stage() {
    fixture_stage=$*
    printf 'CASE: %s\n' "$fixture_stage"
}

assert_ready() {
    wait_for 20 core_ready || fail 'Forkop did not start its managed Xrust and install its policy'
    test "$(cat "$runtime_state/xrust-config-path")" = "$work/config.json" ||
        fail 'managed Xrust did not use the fixture config'
    test -s "$work/config.json" || fail 'managed Xrust fixture config is missing'
}

assert_list_clean() {
    test ! -e "$FORKOP_LIST_UPDATE_PID_FILE" || fail 'list worker identity leaked'
    test -z "$(find "$runtime_state" -maxdepth 1 -name 'list-download-transport.*')" ||
        fail 'temporary list transport leaked'
}

clear_list_cache() {
    rm -rf "$FORKOP_PERSISTENT_LIST_CACHE_DIR" "$TMP_XRUST_FOLDER/list-generation" "$TMP_XRUST_FOLDER/rulesets"
    mkdir -p "$FORKOP_PERSISTENT_LIST_CACHE_DIR"
}

dns_fixture_ok() {
    dig +short +time=2 +tries=1 @127.0.0.42 local.fixture. A | grep -Fxq '192.0.2.42'
}

fixture_dns_upstream_ok() {
    dig +short +time=2 +tries=1 @127.0.0.1 -p 19094 local.fixture. A | grep -Fxq '192.0.2.42'
}

fixture_diagnostics() {
    printf 'Fixture stage: %s\n' "${fixture_stage:-setup}"
    if [ -f "$work/requests" ]; then
        # Report only synthetic resource names and their direct/proxy mode.
        awk '$1 ~ /^[a-z0-9._-]+$/ { print $1, ($2 == "direct" ? "direct" : "proxy") }' "$work/requests" |
            sort | uniq -c
    fi
    if [ -s "$work/config.json" ]; then
        printf 'Applied DNS final server: '
        jsonfilter -i "$work/config.json" -e '@.dns.final'
        printf 'Applied DNS server ports: '
        jsonfilter -i "$work/config.json" -e '@.dns.servers[*].server_port'
    fi
    if [ "$xrust_tmp_stashed" = 1 ]; then
        if [ -s "$xrust_tmp/ruleset-cache/guard.json" ]; then
            echo 'Rule-set guard present'
        else
            echo 'Rule-set guard absent'
        fi
    fi
    if [ -n "${dns_pid:-}" ]; then
        echo 'Synthetic DNS through Xrust:'
        dig +noall +comments +answer +time=2 +tries=1 @127.0.0.42 local.fixture. A
        echo 'Synthetic DNS queried directly:'
        dig +noall +comments +answer +time=2 +tries=1 @127.0.0.1 -p 19094 local.fixture. A
    fi
}

fixture_process() {
    [ "$1" != "$$" ] && (tr '\000' '\n' < "/proc/$1/environ") 2>/dev/null |
        grep -Fxq "LIST_FIXTURE_WORK=$work"
}

fixture_workers_absent() {
    local path pid
    for path in /proc/[0-9]*/environ; do
        pid=${path%/environ}
        fixture_process "${pid##*/}" && return 1
    done
    return 0
}

drain_fixture_workers() {
    local path pid
    wait_for 4 fixture_workers_absent && return 0
    # A worker may have been queued before Stop and started after it. Use the
    # unique inherited environment marker to signal only this fixture's jobs.
    for path in /proc/[0-9]*/environ; do
        pid=${path%/environ}
        pid=${pid##*/}
        if fixture_process "$pid"; then kill "$pid" 2>/dev/null || true; fi
    done
    wait_for 5 fixture_workers_absent
}

select_lists_proxy() {
    uci set forkop.settings.download_lists_via_proxy=1
    uci set forkop.settings.download_lists_via_proxy_section=voice
}

add_discord_fixture() {
    cat > "$work/discord.json" <<'JSON'
{"version":3,"rules":[{"domain_suffix":["discord.fixture"]}]}
JSON
    /usr/bin/xrust rule-set compile "$work/discord.json" -o "$work/www/discord.srs"
    printf '66.22.192.0/18\n162.158.0.0/15\n' > "$work/www/discord4.lst"
    printf '2606:4700::/32\n' > "$work/www/discord6.lst"
    chmod 644 "$work/www/discord.srs" "$work/www/discord4.lst" "$work/www/discord6.lst"
    export SUBNETS_DISCORD="$fixture_url/discord4.lst" SUBNETS_DISCORD6="$fixture_url/discord6.lst"
    export SRS_MAIN_URL="$fixture_url" SRS_FALLBACK_MAIN_URL="$fixture_url"
    uci add_list forkop.voice.community_lists=discord
}

add_plain_lists() {
    printf 'domain.fixture\n' > "$work/www/domains.lst"
    printf '203.0.113.0/24\n' > "$work/www/subnets.lst"
    chmod 644 "$work/www/domains.lst" "$work/www/subnets.lst"
    uci add_list forkop.voice.remote_domain_lists="$fixture_url/domains.lst"
    uci add_list forkop.voice.remote_subnet_lists="$fixture_url/subnets.lst"
}

add_subscription_fixture() {
    cat > "$work/peer.json" <<'JSON'
{"inbounds":[{"type":"mixed","tag":"a","listen":"127.0.0.1","listen_port":19092},{"type":"mixed","tag":"b","listen":"127.0.0.1","listen_port":19093}],"outbounds":[{"type":"direct","tag":"fixture-direct"}],"route":{"final":"fixture-direct"}}
JSON
    # Give the fixture process a separate executable path. The lifecycle
    # recognizes the managed package executable by /proc/<pid>/exe.
    cp /usr/bin/xrust "$work/fixture-peer"
    "$work/fixture-peer" run -c "$work/peer.json" -D "$work" > "$work/peer.log" 2>&1 &
    peer_pid=$!
    printf 'socks5://127.0.0.1:19092#Fixture-A\n' > "$work/www/subscription.txt"
    chmod 644 "$work/www/subscription.txt"
    wait_for 12 "$real_curl" -fsS --noproxy '' --proxy socks5h://127.0.0.1:19092 \
        --max-time 1 -o /dev/null "$fixture_url/subscription.txt" ||
        fail 'the loopback SOCKS fixture did not start'
    uci delete forkop.voice.outbound_jsons
    uci add_list forkop.voice.subscription_urls="$LIST_FIXTURE_FEED"
}

list_fixture_cleanup() {
    saved_status=$?
    trap - EXIT HUP INT TERM
    set +e
    if [ "$saved_status" != 0 ]; then fixture_diagnostics >&2; fi
    rm -f "$work/hold"
    if [ -n "${update_pid:-}" ]; then wait "$update_pid"; fi
    if [ -n "${reload_pid:-}" ]; then wait "$reload_pid"; fi
    if [ -n "${ui_job:-}" ]; then wait_for 60 ui_job_finished; fi
    cleanup_status=0
    if [ "$fixture_installed" = 1 ]; then
        /etc/init.d/forkop stop || cleanup_status=1
        initd cancel-scheduled-start-retry || cleanup_status=1
        core_absent || cleanup_status=1
    fi
    for pid in "${peer_pid:-}" "${http_pid:-}" "${dns_pid:-}"; do
        if [ -n "$pid" ]; then kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fi
    done
    drain_fixture_workers || cleanup_status=1
    if [ "$fixture_installed" = 1 ]; then core_absent || cleanup_status=1; fi
    if [ "$cleanup_status" != 0 ]; then
        printf 'FAIL: could not stop the fixture runtime. Recovery files in %s\n' "$work" >&2
        exit 1
    fi
    if [ "$fixture_installed" = 1 ]; then
        uci -q revert forkop || true
        cp -p "$work/original-forkop" /etc/config/forkop || cleanup_status=1
    fi
    if [ "$runtime_stashed" = 1 ]; then
        rm -rf "$runtime_state" || cleanup_status=1
        if [ -e "$work/original-runtime" ]; then
            mv "$work/original-runtime" "$runtime_state" || cleanup_status=1
        fi
    fi
    if [ "$xrust_tmp_stashed" = 1 ]; then
        rm -rf "$xrust_tmp" || cleanup_status=1
        if [ -e "$work/original-xrust-tmp" ]; then
            mv "$work/original-xrust-tmp" "$xrust_tmp" || cleanup_status=1
        fi
    fi
    if [ "$baseline_stopped" = 1 ] && [ "$was_running" = 1 ]; then
        (
            unset FORKOP_LIB TMP_XRUST_FOLDER TMP_SING_BOX_FOLDER TMP_RULESET_FOLDER \
                TMP_SUBSCRIPTION_FOLDER FORKOP_PERSISTENT_LIST_CACHE_DIR FORKOP_RULESET_CACHE_DIR \
                FORKOP_RULESET_RUNTIME_CACHE_DIR FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR \
                FORKOP_LIST_UPDATE_PID_FILE FORKOP_AUTOMATIC_LATENCY_PENDING_FILE \
                SUBNETS_DISCORD SUBNETS_DISCORD6 SRS_MAIN_URL SRS_FALLBACK_MAIN_URL
            PATH="$original_path" /etc/init.d/forkop start
        ) || cleanup_status=1
        wait_for 30 core_ready || cleanup_status=1
    fi
    [ "$(/etc/init.d/forkop enabled && printf enabled)" = "$was_enabled" ] || cleanup_status=1
    packages > "$work/packages-after"
    cmp -s "$work/packages-before" "$work/packages-after" || cleanup_status=1
    cmp -s "$work/original-forkop" /etc/config/forkop || cleanup_status=1
    if [ "$cleanup_status" != 0 ]; then
        printf 'FAIL: fixture restoration incomplete. Recovery files in %s\n' "$work" >&2
        rmdir "$fixture_lock"
        exit 1
    fi
    rm -rf "$work"
    rmdir "$fixture_lock"
    exit "$saved_status"
}

list_fixture_begin() {
    [ "${FORKOP_TEST_VM:-}" = 1 ] || fail 'set FORKOP_TEST_VM=1 on a dedicated OpenWrt VM'
    ubus call system board | grep -qi VMware || fail 'this test requires an OpenWrt VMware guest'
    [ -x /usr/bin/xrust ] && [ -x /etc/init.d/forkop-xrust ] ||
        fail 'install the Forkop X candidate and its native Xrust first'
    test -r /usr/share/forkop/defaults/forkop || fail 'packaged UCI defaults are missing'
    test -z "$(uci changes forkop)" && test -z "$(uci changes dhcp)" ||
        fail 'commit or revert pending Forkop/dhcp UCI changes before the test'
    for dependency in curl dig dnsmasq uhttpd jsonfilter; do
        command -v "$dependency" >/dev/null || fail "missing dependency: $dependency"
    done
    umask 077
    export FORKOP_LIB=${FORKOP_LIB:-/usr/lib/forkop}
    runtime_state=/var/run/forkop
    xrust_tmp=/tmp/xrust
    original_path=$PATH
    real_curl=$(command -v curl)
    fixture_lock=/var/run/forkop-list-lifecycle-test.lock
    work=$(mktemp -d /tmp/forkop-list-lifecycle.XXXXXX)
    if ! mkdir "$fixture_lock"; then
        rmdir "$work"
        fail 'another list lifecycle fixture is active'
    fi
    fixture_installed=0
    baseline_stopped=0
    runtime_stashed=0
    xrust_tmp_stashed=0
    was_running=0
    if core_ready; then
        was_running=1
    elif ! core_absent; then
        rmdir "$work" "$fixture_lock"
        fail 'the baseline Xrust is running without a fully ready Forkop'
    fi
    was_enabled=$(/etc/init.d/forkop enabled && printf enabled) || true
    if ! packages > "$work/packages-before" || ! cp -p /etc/config/forkop "$work/original-forkop"; then
        rmdir "$fixture_lock"
        fail "cannot record the original VM state in $work"
    fi
    trap list_fixture_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' HUP TERM
    baseline_stopped=1
    stop_forkop
    if [ -e "$runtime_state" ]; then mv "$runtime_state" "$work/original-runtime"; fi
    runtime_stashed=1
    # The generator uses xrust.constants.TMP_RULESET_FOLDER. Keep the
    # downloader and generator on the same installed runtime paths.
    if [ -e "$xrust_tmp" ]; then mv "$xrust_tmp" "$work/original-xrust-tmp"; fi
    xrust_tmp_stashed=1
    mkdir -p "$work/bin" "$work/www" "$runtime_state"
    chmod 755 "$work/www"
    export TMP_XRUST_FOLDER="$xrust_tmp" TMP_SING_BOX_FOLDER="$xrust_tmp"
    export TMP_RULESET_FOLDER="$xrust_tmp/rulesets" TMP_SUBSCRIPTION_FOLDER="$xrust_tmp/subscriptions"
    export FORKOP_LIST_UPDATE_PID_FILE="$work/list-update.pid"
    export FORKOP_PERSISTENT_LIST_CACHE_DIR="$work/list-cache"
    export FORKOP_RULESET_CACHE_DIR="$work/ruleset-cache"
    export FORKOP_RULESET_RUNTIME_CACHE_DIR="$xrust_tmp/ruleset-cache"
    export FORKOP_PERSISTENT_SUBSCRIPTION_CACHE_DIR="$work/subscription-cache"
    export FORKOP_AUTOMATIC_LATENCY_PENDING_FILE="$work/automatic-latency-test.pending"
    fixture_url=http://127.0.0.1:19091
    export LIST_FIXTURE_WORK="$work" LIST_FIXTURE_URL="$fixture_url" LIST_FIXTURE_CURL="$real_curl"
    export LIST_FIXTURE_FEED=https://subscription.fixture/subscription.txt
    cp -p /usr/share/forkop/defaults/forkop /etc/config/forkop
    fixture_installed=1
    uci -q delete forkop.settings.dns_server
    uci -q delete forkop.settings.bootstrap_dns_server
    uci add_list forkop.settings.dns_server=127.0.0.1:19094
    uci add_list forkop.settings.bootstrap_dns_server=127.0.0.1:19094
    uci set forkop.settings.config_path="$work/config.json"
    uci set forkop.settings.cache_path="$work/cache.db"
    uci set forkop.settings.xrust_workdir="$work"
    uci set forkop.settings.list_update_enabled=0
    uci set forkop.settings.component_update_check_enabled=0
    uci set forkop.voice=section
    uci set forkop.voice.enabled=1
    uci set forkop.voice.action=connection
    uci add_list forkop.voice.outbound_jsons='{"type":"direct","tag":"fixture-direct"}'
    uci commit forkop

    cat > "$work/bin/curl" <<'CURL'
#!/bin/sh
proxy=direct
resource=
want=
config_file=
for arg do
    case "$want" in
        proxy) proxy=$arg; want=; continue ;;
        config)
            config_file=$arg
            resource=$(sed -n '1s/^url = "\(.*\)"$/\1/p' "$arg")
            want=
            continue ;;
    esac
    case "$arg" in
        -x|--proxy) want=proxy ;;
        --config) want=config ;;
        http://*|https://*) resource=$arg ;;
    esac
done
case "$resource" in
    "$LIST_FIXTURE_FEED"|"$LIST_FIXTURE_URL"/*)
        name=${resource##*/}
        printf '%s %s\n' "$name" "$proxy" >> "$LIST_FIXTURE_WORK/requests"
        if [ -e "$LIST_FIXTURE_WORK/offline" ]; then exit 7; fi
        if [ -s "$LIST_FIXTURE_WORK/hold" ] && [ "$name" = "$(cat "$LIST_FIXTURE_WORK/hold")" ]; then
            printf '%s\n' "$name" > "$LIST_FIXTURE_WORK/reached"
            for attempt in $(seq 1 45); do
                [ -e "$LIST_FIXTURE_WORK/hold" ] || break
                sleep 1
            done
            [ ! -e "$LIST_FIXTURE_WORK/hold" ] || exit 28
        fi
        if [ "$resource" = "$LIST_FIXTURE_FEED" ]; then
            # Keep UCI's HTTPS contract. Only the exact synthetic feed
            # goes to the local HTTP server. Leave curl's TLS flags intact.
            if [ -n "$config_file" ]; then
                umask 077
                local_config=$(mktemp "$LIST_FIXTURE_WORK/feed-curl.XXXXXX") || exit 1
                trap 'rm -f "$local_config"' EXIT
                {
                    printf 'url = "%s/subscription.txt"\n' "$LIST_FIXTURE_URL"
                    sed '1d' "$config_file"
                } > "$local_config" || exit 1
            fi
            for arg do
                shift
                if [ -n "$config_file" ] && [ "$arg" = "$config_file" ]; then
                    arg=$local_config
                elif [ "$arg" = "$LIST_FIXTURE_FEED" ]; then
                    arg="$LIST_FIXTURE_URL/subscription.txt"
                fi
                set -- "$@" "$arg"
            done
            "$LIST_FIXTURE_CURL" --noproxy '' "$@"
            exit "$?"
        fi
        if [ "$proxy" != direct ]; then
            exec "$LIST_FIXTURE_CURL" --noproxy '' "$@"
        fi
        ;;
    ''|http://127.0.0.1:*) ;;
    *) exit 7 ;;
esac
exec "$LIST_FIXTURE_CURL" "$@"
CURL
    chmod 700 "$work/bin/curl"
    export PATH="$work/bin:$PATH"
    printf 'ready\n' > "$work/www/health"
    chmod 644 "$work/www/health"
    uhttpd -f -p 127.0.0.1:19091 -h "$work/www" > "$work/http.log" 2>&1 &
    http_pid=$!
    dnsmasq --keep-in-foreground --conf-file=/dev/null --no-resolv --no-hosts \
        --bind-interfaces --listen-address=127.0.0.1 --port=19094 --pid-file= \
        --address=/local.fixture/192.0.2.42 --address=/openwrt.org/192.0.2.43 > "$work/dns.log" 2>&1 &
    dns_pid=$!
    wait_for 10 "$real_curl" -fsS --max-time 1 -o /dev/null "$fixture_url/health" ||
        fail 'the loopback HTTP fixture did not start'
    kill -0 "$http_pid" && kill -0 "$dns_pid" || fail 'fixture listeners exited'
    wait_for 4 fixture_dns_upstream_ok || fail 'the loopback DNS fixture did not return its record'
}
