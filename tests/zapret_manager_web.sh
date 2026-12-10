#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
ACTION="$ROOT/forkop/files/usr/lib/components/action.uc"
ucode -e '
let fs=require("fs"),s=fs.readfile(ARGV[0]);
let a=index(s,"function zapret_manager_launcher_owned("),t=substr(s,a);
let f=substr(t,0,index(t,"\n}")+2);
let cron=substr(s,index(s,"function zapret_manager_owns_cron_job("));
let code="const ZAPRET_MANAGER_WEB_SCRIPT = \"/opt/zapret-manager-luci/backend.sh\";\n"+
    f+substr(cron,0,index(cron,"\n}")+2)+`
assert(zapret_manager_launcher_owned("sh <(wget https://raw.githubusercontent.com/StressOzz/Zapret-Manager/main/Zapret-Manager.sh)"),"historical upstream");
assert(zapret_manager_launcher_owned("https://raw.githubusercontent.com/Screamshow/Zapret-Manager/main/ZapretManager_LuCI.sh"),"our web launcher");
assert(zapret_manager_launcher_owned("https://mirror.test/zapret-manager/proxy/raw.githubusercontent.com/Screamshow/Zapret-Manager/main/Zapret-Manager.sh"),"mirror");
assert(!zapret_manager_launcher_owned("echo my own zms"),"foreign launcher");
assert(!zapret_manager_launcher_owned("https://raw.githubusercontent.com/other/Zapret-Manager/main/Zapret-Manager.sh"),"foreign repository");
assert(!zapret_manager_launcher_owned("https://raw.githubusercontent.com/StressOzz/Zapret-Manager/main/Zapret-Manager.sh.backup"),"wrong script");
let prefix = "*/2 * * * * ", command = "/opt/zapret-manager-luci/backend.sh ";
assert(zapret_manager_owns_cron_job(prefix + command + "zm_watch >/dev/null 2>&1 # zm-rpcd-watch"),"manager watcher");
assert(zapret_manager_owns_cron_job(prefix + command + "versions_cron >/dev/null 2>&1 # zm-versions"),"scheduled version checks");
assert(zapret_manager_owns_cron_job(prefix + command + "zapret_excl_tick >/dev/null 2>&1 # zm-excl-auto=15"),"old manager task");
assert(!zapret_manager_owns_cron_job(prefix + "/usr/bin/other zm_watch # zm-rpcd-watch"),"other command with same tag");
assert(!zapret_manager_owns_cron_job(prefix + command + "zm_watch # manually added"),"manually added job");
`;
let path="/tmp/forkop-zm-ownership."+fs.readlink("/proc/self")+".uc";
fs.writefile(path,code);let status=system(["ucode",path]);fs.unlink(path);exit(status);
' "$ACTION"
# Removal must reject foreign launchers before touching panel files.
awk '
/^function remove_zapret_manager\(/ { f=1 }
f && /zapret_manager_launcher_owned/ && !own { own=NR }
f && /remove_zapret_manager_web\(\)/ && !web { web=NR }
f && /remove_file\(path\)/ && !rm { rm=NR }
f && /^}/ { exit }
END { exit !(own && web>own && rm>web) }
' "$ACTION"
grep -q 'zapret-manager-migrate.sh' "$ACTION"
grep -q 'zapret-manager-upgrade.sh' "$ROOT/forkop/files/usr/lib/service/package.uc"
echo 'PASS: historical/our ownership, foreign protection, transactional installation, upgrade hook'
