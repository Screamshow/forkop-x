#!/bin/sh
set -eu
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
LIB="$ROOT/forkop/files/usr/lib"
RUNTIME="$LIB/diagnostics/runtime.uc"

extract() {
  sed -n '/^function latency_probe_targets(/,/^}/p;
          /^function latency_probe_concurrency() {/,/^}/p;
          /^function latency_probe_command(/,/^}/p;
          /^function probe_proxy_latencies(/,/^}/p' "$RUNTIME"
}

mocks() {
cat <<'UCODE'
let clash_api_network = require("xrust.clash_api");
let probed = [];
let scripts = [];
let temps = {};
let unlinked = [];
let updates = [];
let temp_fail = false;
let temp_serial = 0;
let bodies = {};
const SERVICE_UI_UC = "service/ui.uc";
function as_string(value) { return value == null ? "" : "" + value; }
function shell_quote(value) { return "'" + as_string(value) + "'"; }
function command_from_args(args) { return join(" ", args); }
function clash_latency_endpoint(base_url, proxy_tag, proxy_type) {
    return as_string(base_url) + (lc(as_string(proxy_type)) == "urltest" ? "/group/" : "/proxies/") +
        as_string(proxy_tag) + "/delay";
}
function body_for(tag) {
    return bodies[tag] != null ? bodies[tag] : (tag == "group" ? '{"a":42}' : '{"delay":42}');
}
function tag_of(command) {
    for (let part in split(as_string(command), " "))
        if (index(part, "/delay") >= 0)
            return replace(replace(part, /^https?:\/\/[^/]+\/(proxies|group)\//, ""), /\/delay.*/, "");
    return "";
}
// A batch runs its probes through the shell; a lone probe is captured directly.
function command_output(command) {
    let tag = tag_of(command);
    push(probed, tag);
    return body_for(tag);
}
function command_output_from_args(args) {
    if (args[0] == "mktemp")
        return temp_fail ? "" : "/tmp/probe." + (++temp_serial);
    return "";
}
function command_status(script) {
    push(scripts, script);
    for (let part in split(as_string(script), " & ")) {
        let tag = tag_of(part);
        if (tag == "")
            continue;
        push(probed, tag);
        let path = replace(replace(part, /.*>'/, ""), /'.*/, "");
        temps[path] = body_for(tag);
    }
    return 0;
}
function module_success(module_path, args) {
    push(updates, as_string(args[2]) + "/" + as_string(args[3]) + " failed=" + as_string(args[4]));
    return true;
}
let fs = {
    readfile: (path) => temps[path] != null ? temps[path] : null,
    unlink: (path) => { push(unlinked, path); return true; }
};
function new_progress(total) { return { completed: 0, failed: 0, total, path: "job.json" }; }
const PLAN = {
    base_url: "http://127.0.0.1:9090",
    proxy_types: { a: "vless", b: "vless", c: "vless", d: "vless", group: "urltest" },
    test_url: "http://example.invalid/generate_204",
    timeout: "5000"
};
UCODE
}

# A group and its members can all arrive from the same dashboard action.
{ mocks; extract; cat <<'UCODE'
let targets = latency_probe_targets({
    a: {type:"VLESS"}, b: {type:"Trojan"},
    group: {type:"URLTest", all:["a","b"]},
    other: {type:"Selector", all:["group","b","native"]},
    native: {type:"XrayBalancer", all:["a","b"]}
}, ["a","group","other","a"]);
let progress = probe_proxy_latencies(PLAN, targets.leaves, new_progress(length(targets.leaves)));
assert(join(",",probed) == "a,b,native", "duplicate or missing latency targets: " + join(",",probed));
assert(progress.completed == 3 && targets.proxy_types.b == "trojan", "unexpected group progress or type");
print("shared latency members probed once\n");
UCODE
} | FORKOP_LATENCY_PROBE_CONCURRENCY=1 ucode -L "$LIB" -

# The configured batch size is bounded, and anything unusable means the default.
case_file=$(mktemp)
trap 'rm -f "$case_file"' EXIT
{ mocks; extract; cat <<'UCODE'
assert(latency_probe_concurrency() == int(getenv("EXPECT_CONCURRENCY")), "unexpected batch size");
print("concurrency ", latency_probe_concurrency(), " ok\n");
UCODE
} >"$case_file"

for pair in ":4" "2:2" "1:1" "0:1" "99:8" "abc:4"; do
  value="${pair%%:*}"
  expect="${pair##*:}"
  if [ -z "$value" ]; then
    EXPECT_CONCURRENCY="$expect" ucode -L "$LIB" "$case_file" >/dev/null
  else
    FORKOP_LATENCY_PROBE_CONCURRENCY="$value" EXPECT_CONCURRENCY="$expect" \
      ucode -L "$LIB" "$case_file" >/dev/null
  fi
done

# Every proxy is probed exactly once, in order, and progress counts each answer.
{ mocks; extract; cat <<'UCODE'
bodies = { b: "not json" };
assert(index(latency_probe_command(PLAN.base_url, "a", "vless", PLAN.test_url, "5000"),
    "--max-time 8") >= 0, "curl deadline must include the core timeout and HTTP grace");
let progress = probe_proxy_latencies(PLAN, [ "a", "b", "c", "d" ], new_progress(5));
assert(length(probed) == 4, "probe count is wrong");
assert(join(",", probed) == "a,b,c,d", "probe order changed: " + join(",", probed));
assert(progress.completed == 4 && progress.failed == 1, "progress accounting is wrong");
assert(length(scripts) == 2, "batches of two were not used: " + length(scripts));
assert(length(unlinked) == 4, "temporary files were left behind");
assert(join(" ", updates) == "1/5 failed=0 2/5 failed=1 3/5 failed=1 4/5 failed=1",
    "progress was not reported per answer: " + join(" ", updates));

// A phase that ends on an odd probe captures the last one directly.
probed = []; scripts = []; unlinked = [];
progress = probe_proxy_latencies(PLAN, [ "a", "b", "c" ], new_progress(3));
assert(length(scripts) == 1 && length(probed) == 3 && length(unlinked) == 2,
    "the trailing probe was not captured directly");
print("batched probing ok\n");
UCODE
} | FORKOP_LATENCY_PROBE_CONCURRENCY=2 ucode -L "$LIB" -

# Concurrency 1 keeps the sequential sweep, and so does a failing mktemp.
{ mocks; extract; cat <<'UCODE'
let progress = probe_proxy_latencies(PLAN, [ "a", "b", "c" ], new_progress(3));
assert(length(scripts) == 0 && temp_serial == 0, "sequential sweep used the shell");
assert(length(probed) == 3 && progress.completed == 3 && progress.failed == 0, "sequential sweep lost probes");
print("sequential sweep ok\n");
UCODE
} | FORKOP_LATENCY_PROBE_CONCURRENCY=1 ucode -L "$LIB" -

{ mocks; extract; cat <<'UCODE'
temp_fail = true;
let progress = probe_proxy_latencies(PLAN, [ "a", "b", "c" ], new_progress(3));
assert(length(scripts) == 0, "a batch ran without temporary files");
assert(length(probed) == 3 && progress.completed == 3 && progress.failed == 0,
    "probes were lost when mktemp failed");
print("mktemp fallback ok\n");
UCODE
} | FORKOP_LATENCY_PROBE_CONCURRENCY=4 ucode -L "$LIB" -

printf 'latency probe batch tests passed\n'

# Xrust group replies are maps of responding member tags to positive delays.
{ mocks; extract; cat <<'UCODE'
for (let invalid in [ "{}", "[]", '"ok"', '{"delay":0}', '{"message":"timeout"}' ])
    assert(clash_api_network.parse_latency(invalid, false) == null, "accepted invalid proxy delay");
for (let invalid in [ "{}", "[]", '{"a":0}', '{"a":"42"}', '{"error":"failed"}' ])
    assert(clash_api_network.parse_latency(invalid, true) == null, "accepted empty or invalid group delay");
assert(clash_api_network.parse_latency('{"a":42}', true).a == 42, "lost valid member delay");
bodies = { group: "{}" };
let progress = probe_proxy_latencies(PLAN, [ "a", "group" ], new_progress(2));
assert(progress.completed == 2 && progress.failed == 1, "unexpected URLTest mixed-batch progress: " +
    sprintf("%J", { progress, probed }));
bodies = {};
progress = probe_proxy_latencies(PLAN, [ "group" ], new_progress(1));
assert(progress.completed == 1 && progress.failed == 0, "valid URLTest reply did not pass");
print("latency API response validation passed\n");
UCODE
} | FORKOP_LATENCY_PROBE_CONCURRENCY=2 ucode -L "$LIB" -
