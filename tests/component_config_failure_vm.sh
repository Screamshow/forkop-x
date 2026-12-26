#!/bin/sh
# Existing OpenWrt VMware VM only. Real Xrust startup rejection and UI recovery
# with the package transaction replaced in a private copy of the backend.
set -eu
[ "${FORKOP_TEST_VM:-}" = 1 ] || { echo 'FORKOP_TEST_VM=1 required' >&2; exit 1; }
ubus call system board | grep -qi VMware || { echo 'VMware VM required' >&2; exit 1; }
/usr/bin/xrust version | head -n 1 | grep -Eq '^xrust version [0-9]+\.[0-9]+\.[0-9]+$' ||
    { echo 'Native Xrust baseline required' >&2; exit 1; }
source_action=${1:-/usr/lib/forkop/components/action.uc}
failure_marker=/var/run/forkop/start.failure
[ -z "$(uci changes forkop)" ] && [ ! -e "$failure_marker" ] ||
    { echo 'Clean Forkop UCI and startup state required' >&2; exit 1; }
umask 077
work=$(mktemp -d /tmp/forkop-config-failure-vm.XXXXXX)
export work
echo "Evidence: $work"
packages() {
    if command -v apk >/dev/null 2>&1; then
        apk list --installed
    else
        opkg list-installed
    fi
}
cp -p /etc/config/forkop "$work/forkop.before"
sha256sum /usr/bin/xrust > "$work/core.before.sha256"
packages > "$work/packages.before"
forkop get_ui_state > "$work/ui.before.json"
ucode -e 'let fs=require("fs"); let s=json(fs.readfile(getenv("work")+"/ui.before.json"));
assert(s.service.forkop.running == 1 && s.service.forkop.dns_configured == 1, "running baseline required");
for(let kind in ["service","component"]) for(let a in s.actions[kind]) assert(a.running !== true,"active operation");'
changed=0
restore() {
    if [ "$changed" = 1 ]; then
        uci revert forkop || true
        cp -p "$work/forkop.before" /etc/config/forkop
        (unset FORKOP_LIB FORKOP_UI_STATE_DIR FORKOP_UI_COMPONENT_ACTION_DIR UPDATES_JOB_DIR UPDATES_LOCK_DIR
         /etc/init.d/forkop restart) > "$work/emergency-restore.log" 2>&1 ||
            echo "Baseline restart failed. See $work/emergency-restore.log" >&2
    fi
}
trap restore EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$work/lib"
for entry in /usr/lib/forkop/*; do
    case "$entry" in
        */components) cp -R "$entry" "$work/lib/" ;;
        *) ln -s "$entry" "$work/lib/" ;;
    esac
done
cp "$source_action" "$work/lib/components/action.uc"
# Exercise the real async component worker, response, lock cleanup and UI state.
# Only package dispatch is replaced in this private copy; it calls the actual
# readiness wait after the VM's real lifecycle has rejected the configuration.
ucode -e 'let fs=require("fs"); let p=getenv("work")+"/lib/components/action.uc";
let s=fs.readfile(p), needle="        install_forkop(version);";
assert(length(split(s, needle)) == 2, "component dispatch boundary");
s=replace(s,needle,"        {\n"+
"            if (wait_for_forkop_restore(true))\n"+
"                action_success(component, action, \"unexpected readiness\");\n"+
"            action_fail(component, action, \"VM fixture: startup config rejected\");\n"+
"        }");
assert(fs.writefile(p,s) == length(s), "private action fixture write");'
changed=1
/etc/init.d/forkop stop > "$work/stop.log" 2>&1
test ! -e "$failure_marker"
uci set forkop.vm_rejected_vmess=section
uci set forkop.vm_rejected_vmess.enabled=1
uci set forkop.vm_rejected_vmess.action=connection
uci add_list 'forkop.vm_rejected_vmess.outbound_jsons={"type":"vmess","tag":"vm-vmess","server":"127.0.0.1","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001","security":"auto"}'
uci commit forkop
/etc/init.d/forkop start > "$work/rejected-start.log" 2>&1 || true
for attempt in $(seq 1 45); do
    [ -s "$failure_marker" ] && break
    sleep 1
done
[ "$(cat "$failure_marker")" = sing_box_config ] || { echo 'FAIL: expected startup configuration failure marker'; exit 1; }
logread -e forkop > "$work/failure.log"
grep -Fq "JSON outbound 'vm-vmess' uses protocol vmess, which is not included in Xrust" "$work/failure.log" ||
    { echo 'FAIL: expected config rejection absent'; exit 1; }
echo 'PASS: real Xrust startup rejected the unsupported VMess configuration'
export FORKOP_LIB="$work/lib" UPDATES_JOB_DIR="$work/jobs" UPDATES_LOCK_DIR="$work/component.lock"
export FORKOP_UI_COMPONENT_ACTION_DIR="$work/jobs" FORKOP_UI_STATE_DIR="$work/ui"
export FORKOP_START_FAILURE_FILE="$failure_marker"
started=$(cut -d. -f1 /proc/uptime)
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/components/updates.uc" component-action-async forkop install > "$work/job-start.json"
for attempt in $(seq 1 20); do
    if ucode -e 'let fs=require("fs");let paths=fs.glob(getenv("work")+"/jobs/*.json");
if (length(paths) != 1) exit(1);
let a=json(fs.readfile(paths[0]));exit(a.running === false ? 0 : 1);'; then break; fi
    sleep 1
done
elapsed=$(( $(cut -d. -f1 /proc/uptime) - started ))
[ "$elapsed" -lt 20 ] || { echo 'FAIL: readiness wait did not fail promptly'; exit 1; }
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/ui.uc" get-ui-state > "$work/ui.failed.json"
ucode -e 'let fs=require("fs");let s=json(fs.readfile(getenv("work")+"/ui.failed.json"));
assert(length(s.actions.component)==1,"component result retained");let a=s.actions.component[0];
assert(a.running === false && a.success === false,"terminal failure visible to LuCI");
assert(index(a.message,"startup config rejected")>=0,"failure reason retained");'
[ ! -d "$work/component.lock" ] || { echo 'FAIL: component lock leaked'; exit 1; }
echo "PASS: async component operation failed in ${elapsed}s; UI result terminal and lock released"
cp -p "$work/forkop.before" /etc/config/forkop
# Use the same tracked service-action backend invoked by LuCI's Start button.
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/ui.uc" service-action-async start > "$work/start-action.json"
ucode -e 'let fs=require("fs");assert(json(fs.readfile(getenv("work")+"/start-action.json")).success === true,"Start allowed after failed component action");'
for attempt in $(seq 1 60); do
    forkop get_status > "$work/status.after.json"
    if ucode -e 'let fs=require("fs");let s=json(fs.readfile(getenv("work")+"/status.after.json"));exit(s.running==1 && s.dns_configured==1 ? 0 : 1);'; then break; fi
    sleep 1
done
ucode -L "$FORKOP_LIB" "$FORKOP_LIB/service/ui.uc" get-ui-state > "$work/ui.after.json"
ucode -e 'let fs=require("fs");let s=json(fs.readfile(getenv("work")+"/ui.after.json"));
assert(s.service.forkop.running==1 && s.service.forkop.dns_configured==1,"service and DNS recovered");
for(let kind in ["service","component"]) for(let a in s.actions[kind]) assert(a.running !== true,"UI no longer transitioning");'
nslookup example.com 127.0.0.1 > "$work/dns.after.txt" 2>&1
sha256sum -c "$work/core.before.sha256"
packages > "$work/packages.after"
cmp "$work/packages.before" "$work/packages.after"
cmp "$work/forkop.before" /etc/config/forkop
[ ! -e "$failure_marker" ] || { echo 'FAIL: stale failure marker after recovery'; exit 1; }
changed=0
echo 'PASS: Start accepted via LuCI backend; runtime and DNS recovered; core/packages/UCI preserved'
