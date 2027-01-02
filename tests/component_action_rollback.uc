#!/usr/bin/env ucode
// Parse the live functions with only fixture state and no device commands.
let fs = require("fs");
let source = fs.readfile(ARGV[0]);
let fixture = '
const SYSTEM_INFO_CACHE_FILE = "/fixture/cache";
const packet_path = "network.@globals[0].packet_steering";
let options = {};
let packet_restarts = [];
let tuning = [], fail_mode = "2", completed = 0, reject_restore = false;
let archive_inode = 1, adbdumps = 0;
let fs = { stat: () => ({ inode: archive_inode, size: 100, mtime: 5, ctime: 5 }) };
let staged_package_metadata_cache = {};
function as_string(value) { return value == null ? "" : "" + value; }
function is_apk() { return true; }
function file_nonempty() { return true; }
function shell_quote(value) { return value; }
function command_from_args(args) { return join(" ", args); }
function command_output(command) {
    assert(command == "apk --allow-untrusted adbdump package.apk", "unexpected metadata command");
    adbdumps++;
    return "  name: forkop\\n  version: 3.0.3\\n  arch: noarch\\n        size: 900\\n        size: 50\\n";
}
let uci_core = {
    get: path => options[path] || "",
    available: () => true,
    set: (path, value) => { options[path] = value; return true; },
    exists: path => options[path] != null,
    delete: path => { delete options[path]; return true; },
    commit: () => true
};
function file_exists() { return true; }
function remove_file() {}
function command_success_from_args(args) {
    if (args[0] == "/usr/share/forkop/steering") {
        push(tuning, args[1]);
        return !(reject_restore && args[1] == "restore");
    }
    assert(join(" ", args) == "/etc/init.d/packet_steering restart", "unexpected fixture command");
    push(packet_restarts, options[packet_path] || "unset");
    return options[packet_path] != fail_mode;
}
function action_fail(component, action, message) { die(message); }
function action_success() { completed++; }
';
for (let name in [ "restore_component_option", "set_packet_steering",
    "staged_package_metadata", "staged_package_field", "staged_package_info" ]) {
    let start = index(source, "function " + name + "(");
    assert(start >= 0, "missing fixture function");
    let tail = substr(source, start);
    fixture += substr(tail, 0, index(tail, "\n}") + 2) + "\n";
}
fixture += '
try { set_packet_steering("enable"); } catch (e) {}
assert(options[packet_path] == null && join(",", packet_restarts) == "2,unset", "Packet Steering rollback");
assert(!completed && !length(tuning));
fail_mode = "none";
set_packet_steering("enable");
assert(options[packet_path] == "2" && completed == 1 && join(",", tuning) == "apply");
fail_mode = "1";
try { set_packet_steering("restore"); } catch (e) {}
assert(options[packet_path] == "2" && completed == 1 && join(",", tuning) == "apply,event");
fail_mode = "none";
set_packet_steering("restore");
assert(options[packet_path] == "1" && completed == 2 && join(",", tuning) == "apply,event,restore");
set_packet_steering("enable");
reject_restore = true;
try { set_packet_steering("restore"); } catch (e) {}
assert(options[packet_path] == "1" && completed == 3, "partial restore must not report success");
assert(staged_package_field("package.apk", "arch") == "noarch", "incorrect APK architecture");
assert(staged_package_info("package.apk", "forkop", "3.0.3").size == 950, "incorrect APK payload size");
assert(staged_package_info("package.apk", "forkop", "3.0.4") == null && adbdumps == 1, "repeated APK metadata extraction");
archive_inode++;
assert(staged_package_info("package.apk", "forkop", "3.0.3").size == 950 && adbdumps == 2, "replaced archive reused stale metadata");
print("Packet Steering rollback fixture passed\\n");
print("APK metadata uses 1 subprocess per staged inode and checks package identity and packed payload size\\n");
';
let path = "/tmp/forkop-component-rollback." + fs.readlink("/proc/self") + ".uc";
assert(fs.writefile(path, fixture) != null);
let status = system("ucode " + path);
fs.unlink(path);
exit(status);
