#!/bin/sh
# Run on a dedicated OpenWrt VM with an active Forkop X service. A staged dev
# CLI and library may be selected with FORKOP_TEST_FORKOP_BIN and FORKOP_LIB.
set -eu
[ "${FORKOP_TEST_VM:-}" = 1 ] && ubus call system board | grep -qi VMware || exit 1
umask 077

bin=${FORKOP_TEST_FORKOP_BIN:-/usr/bin/forkop}
lib=${FORKOP_LIB:-/usr/lib/forkop}
# The package build substitutes the version. An unpacked dev tree still has
# the template token, which is deliberately not a valid archive version.
if [ "$lib" != /usr/lib/forkop ] && grep -q '__COMPILED_VERSION_VARIABLE__' "$lib/core/constants.uc"; then
    export FORKOP_VERSION=${FORKOP_VERSION:-dev}
fi
. "$(dirname "$0")/helpers/runtime_idle.sh"
config=/etc/config/forkop
asset_base=/etc/forkop/backup-assets
lists_base=/etc/forkop/lists
work=$(mktemp -d /tmp/forkop-backup-test.XXXXXX)
test_id=${work##*.}
saved_rule=backup_saved_$test_id
file_rule=backup_file_$test_id
target_rule=backup_target_$test_id
failed_rule=backup_failed_$test_id
external_rule=backup_external_$test_id
asset_root=$asset_base/$test_id
list_dir=$lists_base/$test_id
journal=/etc/forkop/backup-test-journal.$test_id
source_asset=$list_dir/probe.lst
xrust_path_file=${FORKOP_RUNTIME_STATE_DIR:-/var/run/forkop}/xrust-config-path
dns_name=${FORKOP_TEST_DNS_NAME:-example.com}
live_changed=0
created_assets=0
created_lists=0
created_asset_base=0
created_lists_base=0
http_pid=
cold_config=/etc/xrust/forkop-backup-test.$test_id.json
cold_test_started=0

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }

forkop() { FORKOP_LIB="$lib" "$bin" "$@"; }
state() { FORKOP_LIB="$lib" ucode -L "$lib" "$lib/service/state.uc" "$@"; }
operation() {
    FORKOP_CONFIG_BACKUP_ROOT="$journal" FORKOP_CONFIG_BACKUP_ASSET_ROOT="$asset_root" forkop "$@"
}

packages() {
    if command -v apk >/dev/null; then apk list --installed; else opkg list-installed; fi | sort
}

autostart() { if /etc/init.d/forkop enabled; then printf 'enabled\n'; else printf 'disabled\n'; fi; }
json_field() { jsonfilter -i "$1" -e "@.$2"; }
metadata() {
    ucode -e 'let s = require("fs").lstat(ARGV[0]); if (!s) exit(1); print(sprintf("%o:%d:%d\n", s.mode & 0777, s.uid, s.gid));' "$1"
}

runtime_config_path() {
    if [ -s "$xrust_path_file" ]; then cat "$xrust_path_file"; else printf '/etc/xrust/config.json\n'; fi
}

runtime_log_level() { jsonfilter -i "$(runtime_config_path)" -e '@.log.level'; }

hot_generation() {
    local address pid ticks generation
    address=$(ucode -L "$lib" -e '
        let api = require("core.common").read_json_file(ARGV[0])?.experimental?.clash_api;
        if (!api?.external_controller || match(api.secret || "", /[\r\n]/)) exit(1);
        let secret = replace(replace(api.secret || "", /\\/g, "\\\\"), /"/g, "\\\"");
        if (require("core.common").write_private_file(ARGV[1], "header = \"Authorization: Bearer " + secret + "\"\n") == null) exit(1);
        print(replace(replace(api.external_controller, /^0\.0\.0\.0:/, "127.0.0.1:"), /^\[::\]:/, "[::1]:"));
    ' "$(runtime_config_path)" "$work/hot.auth") || return 1
    curl --noproxy '*' -fsS --max-time 3 --config "$work/hot.auth" \
        "http://$address/rust-x/applied-config" > "$work/hot.json" || return 1
    [ "$(json_field "$work/hot.json" ready)" = true ] && [ "$(json_field "$work/hot.json" hot_reload)" = true ] || return 1
    pid=$(json_field "$work/hot.json" pid)
    ticks=$(awk '{print $22}' "/proc/$pid/stat")
    generation=$(json_field "$work/hot.json" generation)
    [ -n "$pid" ] && [ -n "$ticks" ] && [ -n "$generation" ] || return 1
    printf '%s:%s:%s\n' "$pid" "$ticks" "$generation"
}

dns_ok() {
    if command -v dig >/dev/null; then
        dig +short +time=3 +tries=1 @127.0.0.1 "$dns_name" A > "$work/dns" && [ -s "$work/dns" ]
    else
        timeout 10 nslookup "$dns_name" 127.0.0.1 > "$work/dns" 2>&1
    fi
}

health() {
    state sing-box-single-owned-service-runtime &&
        state xrust-runtime-ports-ready &&
        state forkop-running "${RT_TABLE_NAME:-forkop}" "${NFT_TABLE_NAME:-ForkopTable}" "${NFT_FAKEIP_MARK:-0x04000000}" && dns_ok
}

replace_live_config() {
    local staged target=${2:-$config}
    staged=$(mktemp /etc/config/.forkop-backup-test.XXXXXX) || return 1
    if ! cp -p "$1" "$staged" || ! mv -f "$staged" "$target"; then
        rm -f "$staged"
        return 1
    fi
}

restore_dhcp_baseline() {
    cmp -s "$work/dhcp-before/dhcp" /etc/config/dhcp && return 0
    mkdir "$work/dhcp-after" || return 1
    cp -p /etc/config/dhcp "$work/dhcp-after/dhcp" || return 1
    # A stop and start can create a fresh Forkop DNS transaction ID and
    # reorder UCI options. Preserve external changes if any values differ.
    ucode -e '
        let uci = require("uci");
        function parse(dir) {
            let cursor = uci.cursor(dir, ARGV[2], ""), result = [];
            if (!cursor.load("dhcp")) exit(1);
            cursor.foreach("dhcp", null, section => {
                let values = [];
                for (let key in sort(keys(section)))
                    if (substr(key, 0, 1) != "." && key != "forkop_dns_transaction_id")
                        push(values, [ key, section[key] ]);
                push(result, [ section[".type"], section[".anonymous"] ? "" : section[".name"], values ]);
            });
            return sprintf("%J", result);
        }
        exit(parse(ARGV[0]) == parse(ARGV[1]) ? 0 : 1);
    ' "$work/dhcp-before" "$work/dhcp-after" "$work/dhcp-deltas" || return 1
    replace_live_config "$work/dhcp-before/dhcp" /etc/config/dhcp
}

cleanup() {
    local result=$? recovered=1
    trap - EXIT
    trap '' HUP INT TERM
    if [ -n "$http_pid" ]; then kill "$http_pid" 2>/dev/null || :; fi
    if [ "$live_changed" = 1 ]; then
        if [ -f "$journal/pending/state.json" ]; then
            operation config_backup_recover > "$work/cleanup-recovery.json" || recovered=0
        fi
        uci -q revert forkop || :
        if ! replace_live_config "$work/original"; then
            recovered=0
        elif ! forkop restart > "$work/cleanup.log" 2>&1 || ! health > "$work/cleanup-health.log" 2>&1; then
            recovered=0
        elif ! cmp -s "$work/original" "$config" || [ "$(runtime_log_level)" != "$baseline_level" ] ||
            [ "$(metadata "$config")" != "$baseline_permissions" ]; then
            recovered=0
        fi
        packages > "$work/packages.after" || recovered=0
        cmp -s "$work/packages.before" "$work/packages.after" || recovered=0
        [ "$(autostart)" = "$baseline_autostart" ] || recovered=0
        [ "$recovered" = 0 ] || restore_dhcp_baseline || recovered=0
        sha256sum -c "$work/system.before" > "$work/cleanup-system.log" 2>&1 || recovered=0
    fi
    if [ "$recovered" = 0 ]; then
        printf 'FAIL: VM baseline restoration needs attention; private evidence retained in %s\n' "$work" >&2
        exit 1
    fi
    [ "$created_assets" = 0 ] || rm -rf "$asset_root"
    [ "$created_lists" = 0 ] || rm -rf "$list_dir"
    if [ "$cold_test_started" = 1 ]; then rm -f "$cold_config"; fi
    rmdir "$journal" 2>/dev/null || :
    [ "$created_asset_base" = 0 ] || rmdir "$asset_base" 2>/dev/null || :
    [ "$created_lists_base" = 0 ] || rmdir "$lists_base" 2>/dev/null || :
    [ "$live_changed" = 0 ] || pass 'original UCI bytes, packages, autostart, system configuration and runtime health restored'
    if [ "$result" = 0 ]; then
        rm -rf "$work"
    else
        printf 'Private test evidence retained in %s\n' "$work" >&2
    fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

[ "$(id -u)" = 0 ] || fail 'run as root on the test VM'
[ -x "$bin" ] && [ -r "$lib/service/lifecycle.uc" ] && [ -f "$config" ] || fail 'Forkop X CLI, library and config required'
uci changes forkop > "$work/uci.pending"
[ ! -s "$work/uci.pending" ] || fail 'commit or discard pre-existing pending Forkop UCI changes before the test'
wait_for_idle_runtime "$lib"
health > "$work/baseline-health.log" 2>&1 || fail 'VM baseline must have active Forkop, routing and working DNS'
baseline_level=$(runtime_log_level)
[ -n "$baseline_level" ] || fail 'could not read baseline Xrust log level'
baseline_autostart=$(autostart)
baseline_permissions=$(metadata "$config")
packages > "$work/packages.before"
sha256sum /etc/config/network /etc/config/firewall /etc/config/dhcp > "$work/system.before"
cp -p "$config" "$work/original"
mkdir "$work/dhcp-before" "$work/dhcp-deltas"
cp -p /etc/config/dhcp "$work/dhcp-before/dhcp"

if [ ! -d /etc/forkop ]; then fail 'Forkop state directory is absent'; fi
if [ ! -d "$asset_base" ]; then mkdir "$asset_base"; created_asset_base=1; fi
if [ ! -d "$lists_base" ]; then mkdir "$lists_base"; created_lists_base=1; fi
[ ! -L "$asset_base" ] && [ ! -L "$lists_base" ] || fail 'test asset parent must be a directory'
mkdir "$asset_root"
created_assets=1
mkdir "$list_dir"
created_lists=1
printf 'portable-backup-file.test\n' > "$work/expected.lst"
cp "$work/expected.lst" "$source_asset"

mkdir -m 700 "$journal" "$journal/.stage.abandoned" "$journal/finished"
printf 'private abandoned fixture\n' > "$journal/.stage.abandoned/previous"
operation config_backup_recover > "$work/abandoned-recovery.json" &&
    [ ! -e "$journal/.stage.abandoned" ] && [ ! -e "$journal/finished" ] || fail 'abandoned journal data was not removed'
pass 'recovery cleaned abandoned private journal directories before a new import'

set_disabled_rule() {
    uci set "forkop.$1=section"
    uci set "forkop.$1.enabled=0"
    uci set "forkop.$1.action=block"
}

canonical_config() {
    uci -N export forkop > "$work/current-uci"
    ucode -e '
        let fs = require("fs"), data = fs.readfile(ARGV[0]);
        for (let line in split(data, "\n")) {
            if (!match(line, /^[ \t]*option[ \t]+shutdown_correctly[ \t]/))
                print(replace(line, ARGV[1], "fixture-list-path"), "\n");
        }
    ' "$work/current-uci" "$1"
}

live_changed=1
set_disabled_rule "$saved_rule"
uci add_list "forkop.$saved_rule.domain_suffix=z-first.backup.test"
uci add_list "forkop.$saved_rule.domain_suffix=a-second.backup.test"
set_disabled_rule "$file_rule"
uci set "forkop.$file_rule.enabled=1"
uci add_list "forkop.$file_rule.domain_ip_lists=$source_asset"
uci set forkop.settings.log_level=error
uci commit forkop
canonical_config "$source_asset" > "$work/source.uci"
operation config_backup_export "$work/good.forkop-backup" > "$work/export.json" || fail 'export failed'
[ "$(json_field "$work/export.json" ok)" = true ] || fail 'export returned a failure status'
[ "$(json_field "$work/good.forkop-backup" format)" = forkop-x-backup ] || fail 'archive format marker missing'
[ "$(metadata "$work/good.forkop-backup")" = 600:0:0 ] || fail 'export file is not private'
rm "$source_asset"

uci delete "forkop.$saved_rule"
uci delete "forkop.$file_rule"
set_disabled_rule "$target_rule"
uci set forkop.settings.log_level=warn
uci commit forkop
cp -p "$config" "$work/target"
operation config_backup_inspect "$work/good.forkop-backup" > "$work/inspect.json" || fail 'inspect rejected valid archive'
[ "$(json_field "$work/inspect.json" status)" = valid ] || fail 'inspect did not report a valid archive'
cmp -s "$work/target" "$config" || fail 'inspect changed live configuration'
printf '{"format":"unexpected"}\n' > "$work/bad.forkop-backup"
if operation config_backup_import "$work/bad.forkop-backup" > "$work/bad.json"; then
    fail 'invalid archive imported successfully'
fi
cmp -s "$work/target" "$config" || fail 'invalid archive changed live configuration'
pass 'private export, read-only inspection and rejection of invalid archive'

operation config_backup_import "$work/good.forkop-backup" > "$work/import.json" || fail 'valid import failed'
[ "$(json_field "$work/import.json" status)" = applied ] || fail 'active import did not report applied runtime'
if uci -q get "forkop.$target_rule" >/dev/null; then fail 'target-only section survived import'; fi
restored_asset=$(uci get "forkop.$file_rule.domain_ip_lists")
case "$restored_asset" in "$asset_root/"*) ;; *) fail 'local asset was not mapped to the managed directory';; esac
cmp -s "$work/expected.lst" "$restored_asset" || fail 'restored local asset bytes changed'
canonical_config "$restored_asset" > "$work/imported.uci"
cmp -s "$work/source.uci" "$work/imported.uci" || fail 'import changed saved configuration, section order or list order'
[ "$(runtime_log_level)" = error ] && health > "$work/import-health.log" 2>&1 || fail 'imported runtime is unhealthy or contains previous settings'
pass 'import fully replaced UCI, preserved order, restored local file and applied the running core'

cp -p "$config" "$work/before-fault"
set_disabled_rule "$failed_rule"
uci set forkop.settings.log_level=debug
printf 'different-backup-file.test\n' > "$source_asset"
uci delete "forkop.$file_rule.domain_ip_lists"
uci add_list "forkop.$file_rule.domain_ip_lists=$source_asset"
uci commit forkop
operation config_backup_export "$work/fail-after-apply.forkop-backup" > "$work/export-failure.json" || fail 'could not export the second fixture'
replace_live_config "$work/before-fault" || fail 'could not prepare previous UCI for fault test'

# Inject a failure in an owned module copy after successful candidate apply.
# The same module runs the rollback without injecting a second failure.
cp -R "$lib" "$work/fault-lib"
awk -v section="$failed_rule" -v evidence="$work/fault-hit" '
    /^exit\(status\);$/ {
        print "if (mode == \"backup-apply\" && status == 0 && index(fs.readfile(\"/etc/config/forkop\") || \"\", \"" section "\") >= 0) {";
        print "    let candidate = common.read_json_file(applied_xrust_config_path(xrust.CONFIG_PATH));";
        print "    if (candidate?.log?.level != \"debug\") die(\"Unexpected applied candidate\\n\");";
        print "    fs.writefile(\"" evidence "\", \"candidate applied\\n\");";
        print "    status = 91;";
        print "}";
        patched++;
    }
    { print }
    END { if (patched != 1) exit 1 }
' "$lib/service/lifecycle.uc" > "$work/fault-lib/service/lifecycle.uc" || fail 'could not patch the test-only lifecycle module'
if (lib=$work/fault-lib; operation config_backup_import "$work/fail-after-apply.forkop-backup") > "$work/fault.json"; then
    fail 'post-apply failure returned success'
fi
[ -s "$work/fault-hit" ] || fail 'fault injection did not reach successful candidate apply'
[ "$(json_field "$work/fault.json" status)" = rolled_back ] || fail 'import did not report a completed rollback'
cmp -s "$work/before-fault" "$config" || fail 'rollback did not restore previous UCI bytes'
cmp -s "$work/expected.lst" "$restored_asset" || fail 'rollback did not restore the previous local list'
[ "$(runtime_log_level)" = error ] && health > "$work/rollback-health.log" 2>&1 || fail 'rollback did not restore the previous runtime'
pass 'failure after candidate apply restored exact UCI bytes, local list, previous core settings, routing and DNS'

cp -p "$config" "$work/before-hot"
uci set forkop.settings.log_level=info
uci commit forkop
operation config_backup_export "$work/hot.forkop-backup" > "$work/hot-export.json" || fail 'could not export hot reload fixture'
replace_live_config "$work/before-hot" || fail 'could not prepare previous UCI for hot import'
old_hot=$(hot_generation) || fail 'Xrust does not expose a ready hot reload generation'
operation config_backup_import "$work/hot.forkop-backup" > "$work/hot-import.json" || fail 'hot-compatible import failed'
new_hot=$(hot_generation) || fail 'hot reload status unavailable after import'
[ "${old_hot%:*}" = "${new_hot%:*}" ] && [ "${new_hot##*:}" -gt "${old_hot##*:}" ] &&
    [ "$(runtime_log_level)" = info ] || fail 'hot-compatible import did not advance generation on the same core process'
pass 'hot-compatible import advanced the Xrust generation without restarting its process'

cp -R "$lib" "$work/conflict-lib"
awk -v section="$external_rule" '
    /^function backup_apply\(owner, operation, expected_path\) / {
        print;
        print "    if (operation == \"apply\" && (!command_success_from_args([ \"uci\", \"set\", \"forkop." section "=section\" ]) ||";
        print "        !command_success_from_args([ \"uci\", \"commit\", \"forkop\" ]))) die(\"could not commit external UCI fixture\");";
        patched++;
        next;
    }
    { print }
    END { if (patched != 1) exit 1 }
' "$lib/service/lifecycle.uc" > "$work/conflict-lib/service/lifecycle.uc" || fail 'could not patch native concurrent commit fixture'
cp -p "$config" "$work/before-conflict"
if (lib=$work/conflict-lib; operation config_backup_import "$work/fail-after-apply.forkop-backup") > "$work/conflict.json"; then
    fail 'import reported success after an intervening native UCI commit'
fi
[ "$(json_field "$work/conflict.json" status)" = recovery_required ] &&
    [ "$(json_field "$work/conflict.json" reason)" = configuration_changed ] &&
    [ "$(uci get "forkop.$external_rule")" = section ] && [ "$(runtime_log_level)" = info ] ||
    fail 'the intervening UCI commit was discarded or applied as the imported configuration'
cp -p "$config" "$work/external-commit"
if operation config_backup_recover > "$work/conflict-recover.json"; then fail 'recovery silently accepted conflicting UCI'; fi
cmp -s "$config" "$work/external-commit" || fail 'retry overwrote the intervening UCI commit'
replace_live_config "$journal/pending/candidate" || fail 'could not choose the candidate UCI for test recovery'
operation config_backup_recover > "$work/conflict-resolved.json" || fail 'recovery did not resume after conflict resolution'
cmp -s "$config" "$work/before-conflict" || fail 'recovery after conflict did not restore original UCI'
pass 'native commit between publication and apply survived both automatic recovery and a retry'

mkdir "$work/http"
remote_domain=previous-list.backup.test
printf '%s\n' "$remote_domain" > "$work/http/old.lst"
chmod 644 "$work/http/old.lst"
remote_url=http://127.0.0.1:39193/old.lst
uhttpd -f -p 127.0.0.1:39193 -h "$work/http" > "$work/http.log" 2>&1 &
http_pid=$!
sleep 1
kill -0 "$http_pid" && curl --noproxy '*' -fsS --max-time 3 "$remote_url" > "$work/http-probe" &&
    cmp -s "$work/http/old.lst" "$work/http-probe" || fail 'isolated remote-list source is unavailable'
uci set forkop.settings.download_lists_via_proxy=0
uci add_list "forkop.$file_rule.remote_domain_lists=$remote_url"
uci commit forkop
forkop reload > "$work/remote-reload.log" 2>&1 || fail 'could not apply source remote list'
remote_asset=$(grep -lF "$remote_domain" /tmp/xrust/rulesets/*.json | head -n 1)
[ -n "$remote_asset" ] && [ -s /etc/forkop/list-cache/manifest.json ] && health > "$work/remote-health.log" 2>&1 ||
    fail 'source remote list or runtime is unavailable'
cp -p "$config" "$work/before-cold"
cp -p "$remote_asset" "$work/remote-asset"
cp -p /etc/forkop/list-cache/manifest.json "$work/remote-manifest"
previous_path=$(runtime_config_path)
[ ! -e "$cold_config" ] || fail 'inactive cold fixture path is already occupied'
cold_test_started=1
uci delete "forkop.$file_rule.remote_domain_lists"
uci set "forkop.settings.config_path=$cold_config"
uci set forkop.settings.log_level=debug
set_disabled_rule "$failed_rule"
uci commit forkop
operation config_backup_export "$work/cold.forkop-backup" > "$work/cold-export.json" || fail 'could not export cold fixture'
replace_live_config "$work/before-cold" || fail 'could not restore the cold fixture baseline UCI'
rm "$work/http/old.lst"
if curl --noproxy '*' -fsS --max-time 3 "$remote_url" > /dev/null 2>&1; then fail 'old remote list must be unavailable during rollback'; fi
printf '{"fixture":"inactive generated config"}\n' > "$work/inactive-config"
for destination in present absent; do
    if [ "$destination" = present ]; then cp -p "$work/inactive-config" "$cold_config"; else rm -f "$cold_config"; fi
    rm -f "$work/fault-hit"
    if (lib=$work/fault-lib; operation config_backup_import "$work/cold.forkop-backup") > "$work/cold-$destination.json"; then
        fail 'cold import reported success after the injected post-apply failure'
    fi
    [ -s "$work/fault-hit" ] && [ "$(json_field "$work/cold-$destination.json" status)" = rolled_back ] &&
        [ "$(runtime_config_path)" = "$previous_path" ] && cmp -s "$config" "$work/before-cold" &&
        cmp -s "$remote_asset" "$work/remote-asset" &&
        cmp -s /etc/forkop/list-cache/manifest.json "$work/remote-manifest" && health > "$work/cold-health.log" 2>&1 ||
        fail 'cold rollback did not recover the previous runtime and its unavailable source list'
    if [ "$destination" = present ]; then
        cmp -s "$work/inactive-config" "$cold_config" || fail 'cold rollback overwrote an inactive generated config'
    else
        [ ! -e "$cold_config" ] || fail 'cold rollback retained a newly created inactive generated config'
    fi
done
pass 'cold rollback restored the prior remote list offline and recovered both present and absent alternate config files'

forkop stop > "$work/stop.log" 2>&1 || fail 'could not stop Forkop before offline import'
[ "$(state sing-box-process-count)" = 0 ] || fail 'Xrust is still running after stop'
operation config_backup_import "$work/fail-after-apply.forkop-backup" > "$work/stopped.json" || fail 'stopped import failed'
[ "$(json_field "$work/stopped.json" status)" = saved ] || fail 'stopped import did not report saved configuration'
[ "$(state sing-box-process-count)" = 0 ] || fail 'import started a stopped Xrust service'
[ "$(autostart)" = "$baseline_autostart" ] || fail 'import changed autostart'
changed_asset=$(uci get "forkop.$file_rule.domain_ip_lists")
[ "$changed_asset" != "$restored_asset" ] && cmp -s "$source_asset" "$changed_asset" || fail 'differing asset contents were not restored with a new path'
pass 'stopped import saved the changed file and configuration without starting the service'
