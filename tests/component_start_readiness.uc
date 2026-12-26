#!/usr/bin/env ucode
// Exercise the actual component readiness waits with a simulated clock.
// No packages, services or router configuration are changed.
let fs = require("fs");
let source = fs.readfile(ARGV[0]);
function extract(start_text) {
    let start = index(source, start_text);
    assert(start >= 0, "readiness function exists");
    let tail = substr(source, start);
    let end = index(tail, "\n}");
    return substr(tail, 0, end + 2);
}
let wait_function = extract("function wait_for_forkop_restore(");
let rollback_function = extract("function start_rollback_service(");
let cases = [
    { name: "rollback clears the rejected candidate marker before procd queues start", rollback: true, failure: true, ready_at: 4, expected: true, max_time: 5, max_checks: 3 },
    { name: "rollback still rejects a fresh failure marker", rollback: true, failure: true, reject: true, expected: false, max_time: 0, max_checks: 0 },
    { name: "rollback does not launch with an uncleared marker", rollback: true, failure: true, readonly: true, expected: false, max_time: 0, max_checks: 0 },
    { name: "rollback accepts a scheduled retry after transient init failure", rollback: true, failure: true, launch_error: true, ready_at: 31, expected: true, max_time: 32, max_checks: 16 },
    { name: "rollback times out on persistent init failure", rollback: true, failure: true, launch_error: true, expected: false, max_time: 181, max_checks: 90 },
    { name: "terminal config failure ends package restore wait immediately", failure: true, expected: false, max_time: 0, max_checks: 0 },
    { name: "failure after owned start triggers rollback", failure: true, starting_until: 4, expected: false, max_time: 4, max_checks: 0 },
    { name: "stale failure marker does not reject an owned successful start", starting_until: 4, failure_until: 4, ready_at: 4, expected: true, max_time: 14, max_checks: 2 },
    { name: "only a pending package transition extends an implicit wait", implicit: true, expected: false, max_time: 1, max_checks: 1 },
    { name: "pending postinst can finish without a second restart", implicit: true, pending: true, ready_at: 4, expected: true, max_time: 5, max_checks: 3 },
    { name: "package restore timeout includes slow readiness checks", probe_seconds: 6, expected: false, max_time: 186, max_checks: 27 },
    { name: "owned start is bounded without readiness probes", starting_until: 1000, expected: false, max_time: 180, max_checks: 0 }
];
for (let c in cases) {
    let code = 'let c=' + sprintf("%J", c) + ';\n' +
        'let time=0, checks=0, launches=0; const SERVICE_INIT="/etc/init.d/forkop";\n' +
        'const START_FAILURE_FILE="/run/start.failure", PACKAGE_UPGRADE_STATE="/run/upgrade";\n' +
        'function clock(monotonic) { assert(monotonic, "the clock may change during NTP sync"); return [time, 0]; }\n' +
        'function forkop_starting() { return time < (c.starting_until || 0); }\n' +
        'function file_exists(path) { return path == SERVICE_INIT || (path == START_FAILURE_FILE ? (c.failure || time < (c.failure_until || 0)) : c.pending); }\n' +
        'function remove_file(path) { assert(path == START_FAILURE_FILE && !launches); if (!c.readonly) c.failure=false; }\n' +
        'function forkop_status_running_with_timeout() { checks++; time += c.probe_seconds || 1; return c.ready_at != null && time >= c.ready_at; }\n' +
        'function command_success_from_args(args) {\n' +
        '  if (args[0]==SERVICE_INIT) { assert(args[1]=="start" && !c.failure); launches++; c.failure=c.reject; return !c.launch_error; }\n' +
        '  assert(args[0]=="sleep"); time += int(args[1]); return true; }\n' +
        wait_function + '\n' + rollback_function + '\n' +
        'let ok=c.rollback ? start_rollback_service() : wait_for_forkop_restore(!c.implicit);\n' +
        'assert(launches == (c.rollback && !c.readonly ? 1 : 0));\n' +
        'assert(ok === c.expected, "readiness outcome");\n' +
        'assert(time <= c.max_time, "bounded wall time includes probes");\n' +
        'assert(checks <= c.max_checks, "bounded probe count");\n';
    let path = "/tmp/forkop-readiness-case." + fs.readlink("/proc/self") + ".uc";
    fs.writefile(path, code);
    let status = system("ucode " + path);
    fs.unlink(path);
    if (status != 0) die(c.name, "\n");
    print("PASS: ", c.name, "\n");
}
