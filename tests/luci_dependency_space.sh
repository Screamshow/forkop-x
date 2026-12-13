#!/bin/sh
set -eu
# No arguments: exercise both managers with local fixtures.
# On OpenWrt: sh luci_dependency_space.sh /path/to/action.uc EXPECTED_IP_FULL_KIB
# Only simulation output and installed state are mocked in this mode. Read the
# actual repository indexes, never install or remove a package.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [ "$#" = 2 ]; then
    action=$1
    expected=$2
    if command -v apk >/dev/null; then
        managers=apk
        version="$(apk --no-network query --from repositories --format json --fields name,version ip-full |
            ucode -e 'print(json(require("fs").open("/dev/stdin").read("all"))[0].version)')"
    else
        managers=opkg
        version="$(opkg list ip-full | awk '$1 == "ip-full" { print $3; exit }')"
    fi
    test -n "$version"
else
    action="$(dirname "$0")/../forkop/files/usr/lib/components/action.uc"
    managers="apk opkg"
    version=1.2-3
    expected=500
    mkdir "$work/lists"
    printf 'Package: ip-full\nVersion: 1.2-3\nInstalled-Size: 1024\n\nPackage: ip-full\nVersion: 2\nInstalled-Size: 900000\n' >"$work/lists/plain"
    printf 'Package: ip-full\nVersion: 1.2-3\nSize: 512\nInstalled-Size: 511999\n' | gzip >"$work/lists/compressed"
    printf 'Package: ip-full\nVersion: 1.2-3\nInstalled-Size: 999999\n' >"$work/lists/test.sig"
    echo "lists_dir ext $work/lists" >"$work/opkg.conf"
    cat >"$work/apk" <<'EOF'
#!/bin/sh
test "$*" = '--no-network query --from repositories --format json --fields name,version,installed-size ip-full' || exit 1
echo '[{"name":"ip-full","version":"2","installed-size":900000},{"name":"ip-full","version":"1.2-3","installed-size":511999}]'
EOF
    chmod +x "$work/apk"
    export PATH="$work:$PATH"
fi

echo 'let fs = require("fs");' >"$work/test.uc"
awk '
 /^function (as_string|shell_quote|command_from_args|command_output|command_output_from_args|read_file|array_has|forkop_package_space_error|forkop_package_preflight_space|release_dependencies_to_preinstall|opkg_dependency_kib|release_dependency_kib|preinstall_release_dependencies)\(/ { copy=1 }
 copy { print }
 /^}/ { copy=0 }
' "$action" >"$work/functions"
cat >>"$work/test.uc" <<'EOF'
let constants = { FORKOP_PACKAGE:"forkop", FORKOP_LUCI_PACKAGE:"luci-app-forkop",
    FORKOP_I18N_PACKAGE:"luci-i18n-forkop-ru", XRUST_PACKAGE:"rust-x" };
let forkop_configuration_backup = "", last_logged_output = "", installed = [], flash = 0;
function is_apk() { return ARGV[0] == "apk"; }
function pkg_is_installed(name) { return name == "already-there"; }
function pkg_install_name_command(name) { return "install " + name; }
function run_logged(description, command) {
    if (index(command, "install ") == 0) push(installed, substr(command, 8));
    return true;
}
function updates_log(msg) {}
function available_kib(path) { return flash; }
function temporary_available_kib() { return 8192; }
function file_bytes(path) { return 1024; }
EOF
if [ "$#" = 0 ]; then
    sed "s|/etc/opkg.conf|$work/opkg.conf|g" "$work/functions" >>"$work/test.uc"
else
    cat "$work/functions" >>"$work/test.uc"
fi
cat >>"$work/test.uc" <<'EOF'
let row = (is_apk() ? "( 1/12) " : "") + "Installing ip-full (" + ARGV[1] + ")" + (is_apk() ? "" : " to root...");
last_logged_output = join("\n", [row, row, "Installing already-there (1)", "Installing forkop (1)",
    "Installing luci-app-forkop (1)", "Installing luci-i18n-forkop-ru (1)", "Installing rust-x (1)"]);
let dependencies = release_dependencies_to_preinstall(["/tmp/backend"]);
assert(length(dependencies) == 1 && dependencies[0].name == "ip-full", "shared and installed package filter");
for (let output in ["", row + "\nInstalling truncated (", row + "\nInstalling ip-full (other-version)"]) {
    last_logged_output = output;
    assert(release_dependencies_to_preinstall(["/tmp/backend"]) == null, "incomplete simulation accepted");
}
let extra = release_dependency_kib(dependencies);
assert(extra == int(ARGV[2]), sprintf("unexpected size %J", extra));
assert(release_dependency_kib([]) == 0, "empty transaction");
let plan = { target_bytes: 4096, rollback_bytes: 8192 };
// 8 rollback + 256 reserve + 1 backup + 1 recovery, plus the dependency.
flash = 266 + extra - 1;
let err = forkop_package_preflight_space(plan, [{path:"archive"}], extra);
assert(index(err, "Not enough flash space") == 0 && !length(installed), err);
flash++;
assert(!forkop_package_preflight_space(plan, [{path:"archive"}], extra), "exact threshold");
assert(preinstall_release_dependencies(dependencies) && join(",", installed) == "ip-full", "install exactly once");
flash -= extra;
assert(!forkop_package_preflight_space(plan, [{path:"archive"}]), "second check double counted dependency");
dependencies[0].version = "missing-version";
assert(release_dependency_kib(dependencies) == null, "unknown size must not become zero");
printf("%s ip-full %d KiB, preflight and recheck OK\n", ARGV[0], extra);
EOF
for manager in $managers; do
    ucode "$work/test.uc" "$manager" "$version" "$expected"
done
