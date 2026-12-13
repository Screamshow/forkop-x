#!/usr/bin/env python3
"""Exercise the SRS guard with real nft, TPROXY and a nested LAN peer.

Run with taskset -c 0,1 python3 scripts/tests/srs_guard_namespace.py.
Requires Python 3.12+, Linux, unprivileged user/net namespaces, nft, iproute2 and ucode.
Set FORKOP_XRUST_FULL and FORKOP_XRUST_LITE to absolute executable paths
to include guarded retries with real Xrust rule-set validation.
All addresses, routes, nft tables and forwarding settings are namespace-local.
"""
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess as sp
import sys
import tempfile
import time

LIB = Path(__file__).resolve().parents[2] / "forkop/files/usr/lib"
MARK = "0x04000000"
FAMILIES = [
    ("-4", "10.0.0.", "11.0.0.", "0.0.0.0", 24, socket.AF_INET),
    ("-6", "fd00::", "2600::", "::", 64, socket.AF_INET6),
]


def run(*cmd, **kw):
    return sp.run(cmd, check=True, text=True, stdout=sp.PIPE, timeout=10, **kw).stdout


def candidate(lib, work, mode):
    guard = work / "guard.json"
    missing = {"protected": True, "extra": True, "domains": True}
    guard.write_text(json.dumps({"sections": missing if mode == "missing" else {},
                                 "projection": mode == "projection", "unavailable": {"choose": "hash"}}))
    sections = [
        {".name": "early", "action": "bypass", "ip_cidr": ["11.0.0.2", "2600::2"]},
        {".name": "protected", "action": "block", "ports": ["443", "5000-5010"],
         "source_ip_cidr": ["10.0.0.0/28", "fd00::/124"],
         "excluded_source_ip_cidr": ["10.0.0.3", "fd00::3"],
         "rule_set_with_subnets": ["https://fixture.test/ip.srs"]},
        {".name": "late", "action": "bypass", "ip_cidr": ["11.0.0.4", "2600::4"]},
        {".name": "extra", "action": "bypass", "ports": ["8443"],
         "rule_set_with_subnets": ["https://fixture.test/extra.srs"]},
        {".name": "domains", "action": "block", "source_ip_cidr": ["10.0.0.21", "fd00::21"],
         "rule_set": ["https://fixture.test/domains.srs"]},
    ]
    fixture = work / "fixture.json"
    fixture.write_text(json.dumps({"section": sections}))
    batch = work / "rules.nft"
    batch.write_text("")
    # Use the same section array for priority and element generation, without UCI.
    driver = work / "fixture.uc"
    source = (lib / "nft/apply.uc").read_text().split("let mode = ARGV[0]")[0]
    driver.write_text(source + """
let sections = fixture_section_list(common_read_json_file(ARGV[0]), "section");
assert(nft_create_runtime_base("test", "local4", "ips", "ports", "pairs", "interfaces",
    "br-lan", "0x04000000", "0x08000000", "198.18.0.0/15", "1602", "0",
    "local6", "ips6", "pairs6", "2001:2::/112", "::1"));
assert(nft_add_section_priority_rules_from_sections(sections, "test", "interfaces",
    "local4", "local6", "0x04000000", "198.18.0.0/15", "2001:2::/112"));
assert(nft_create_runtime_output_rules("test", "local4", "ips", "ports", "pairs",
    "0x04000000", "198.18.0.0/15", "local6", "ips6", "pairs6", "2001:2::/112"));
assert(nft_populate_runtime_sets_from_sections(sections, "1", "", "test", "ips",
    "ports", "pairs", "interfaces", "local4", "0x04000000", "ips6", "pairs6", "local6"));
""")
    if mode == "cold":
        sections.append({".name": "plain", "action": "block",
                         "remote_domain_lists": ["https://fixture.test/plain.txt"]})
        fixture.write_text(json.dumps({"section": sections}))
        driver.write_text(source + """
let sections = fixture_section_list(common_read_json_file(ARGV[0]), "section");
assert(nft_guard_cold_lists("test", sections, {}));
""")
    env = dict(os.environ, FORKOP_LIB=str(lib), FORKOP_NFT_BATCH_FILE=str(batch),
               FORKOP_RULESET_GUARD_FILE=str(guard) if mode in ("missing", "projection") else "")
    run("ucode", "-L", lib, driver, fixture, env=env)
    if mode == "healthy":
        restored = work / "restored.json"
        restored.write_text(json.dumps({"version": 3, "rules": [{"ip_cidr": ["11.0.0.5/32", "2600::5/128"]}]}))
        run("ucode", "-L", lib, lib / "nft/apply.uc", "nft-add-json-ruleset-subnets-for-section-fixture",
            fixture, "protected", restored, "restored", "test", "ips", "pairs", work / "cidrs",
            work / "scoped", "100", "ips6", "pairs6", env=env)
    rules = batch.read_text()
    if run("nft", "list", "tables").strip():
        rules = "delete table inet test\n" + rules
    rules += """
add chain inet test sent { type filter hook output priority 0; policy accept; }
add chain inet test received { type filter hook input priority 0; policy accept; }
add chain inet test escaped { type filter hook forward priority 0; policy accept; }
add chain inet test marked { type filter hook prerouting priority -148; policy accept; }
add rule inet test marked iifname "br-lan" meta mark 0x04000000 counter
add rule inet test sent oifname "wan" meta mark 0 meta l4proto { tcp, udp } counter
add rule inet test received iifname "br-lan" meta mark 0 meta l4proto { tcp, udp } counter
add rule inet test received iifname "br-lan" meta mark 0x04000000 meta l4proto { tcp, udp } counter
add rule inet test escaped oifname "wan" meta l4proto { tcp, udp } counter
"""
    run("nft", "-c", "-f", "-", input=rules)
    run("nft", "-f", "-", input=rules)


def counters():
    result = {}
    for entry in json.loads(run("nft", "-j", "list", "table", "inet", "test"))["nftables"]:
        rule = entry.get("rule", {})
        chain = rule.get("chain")
        if chain in {"sent", "received", "escaped", "guard_forward", "marked", "priority_rules"}:
            for expr in rule["expr"]:
                if "counter" in expr:
                    name = chain
                    if chain == "priority_rules":
                        if not any("drop" in item for item in rule["expr"]):
                            continue
                        name = "cold_drop"
                        result[name] = result.get(name, 0) + expr["counter"]["packets"]
                        continue
                    if chain == "received":
                        name = "capture" if "local" in result else "local"
                    result[name] = expr["counter"]["packets"]
    return result


def send(proto, source, destination, port):
    family = socket.AF_INET6 if ":" in destination else socket.AF_INET
    with socket.socket(family, socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM) as sock:
        sock.bind((source, 0))
        sock.setblocking(False)
        if proto == "tcp":
            sock.connect_ex((destination, int(port)))
        else:
            sock.sendto(b"probe", (destination, int(port)))


def exercise(peer, mode, family):
    flag, lan, wan, any_ip, _, af = family
    route = ["ip", flag, "route", "add", "local", "default", "dev", "lo", "table", "103"]
    run(*route)

    def check(expected, src="2", dest="3", port=443, proto="udp"):
        before = counters()
        if expected == "sent":
            send(proto, any_ip, wan + dest, port)
        else:
            run(*peer, sys.executable, __file__, "send", proto, lan + src, wan + dest, str(port))
        for _ in range(20):
            changed = {k for k, v in counters().items() if v > before[k]}
            if changed - {"marked"}:
                break
            time.sleep(.01)
        want = {expected}
        if expected in {"capture", "guard_forward"}:
            want.add("marked")
        # A TPROXY socket can cause the stack to discard the packet before
        # the forward hook. Either way no packet may reach WAN.
        if expected == "marked" and changed == {"marked", "guard_forward"}:
            return
        if changed != want:
            print(run("nft", "list", "chain", "inet", "test", "priority_rules"))
            print(run("ip", flag, "route", "get", wan + dest, "from", lan + src, "iif", "br-lan", "mark", MARK))
            raise AssertionError((mode, flag, proto, src, dest, port, expected, changed))

    if mode == "cold":
        check("cold_drop")
        check("cold_drop", dest="4", proto="tcp")
        check("cold_drop", src="21", port=65535)
        check("escaped", dest="2")
        check("escaped", src="3")
        check("escaped", port=5011)
        check("sent", port=8443)
        run("ip", flag, "route", "del", *route[4:])
        return
    with socket.socket(af, socket.SOCK_DGRAM) as udp, socket.socket(af, socket.SOCK_STREAM) as tcp:
        for sock in (udp, tcp):
            if af == socket.AF_INET6:
                sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            sock.setsockopt(socket.SOL_IP, 19, 1)  # IP_TRANSPARENT
            sock.bind((any_ip, 1602))
        tcp.listen()
        check("capture" if mode == "missing" else "escaped", src="21", port=65535)
        if mode == "healthy":
            check("escaped")
            check("capture", dest="5")
            check("escaped", dest="5", port=5011)
        else:
            check("capture")
            udp.settimeout(1)
            if udp.recv(16) != b"probe":
                raise AssertionError("TPROXY payload")
            check("capture", dest="4", proto="tcp")
            check("capture", port=5010)
            check("escaped", dest="2")
            check("escaped", src="3")
            check("escaped", src="20")
            check("escaped", port=5011)
            check("local", dest="1", proto="tcp")
            check("capture", port=8443, src="20")
            check("sent", port=8443)
        run("ip", flag, "route", "del", *route[4:])
        if mode != "healthy":
            check("marked")
            udp.close()
            tcp.close()
            check("guard_forward")
            check("guard_forward", proto="tcp")
            check("escaped", dest="2")


def setup(peer, pid):
    run("ip", "link", "set", "lo", "up")
    run("ip", "link", "add", "br-lan", "type", "veth", "peer", "name", "client")
    run("ip", "link", "set", "client", "netns", str(pid))
    run("ip", "link", "add", "wan", "type", "dummy")
    for dev in ("br-lan", "wan"):
        run("ip", "link", "set", dev, "up")
    run(*peer, "ip", "link", "set", "client", "up")
    for flag, lan, wan, _, prefix, _ in FAMILIES:
        extra = ["nodad"] if flag == "-6" else []
        run("ip", "addr", "add", lan + f"1/{prefix}", "dev", "br-lan", *extra)
        run("ip", "addr", "add", wan + f"1/{prefix}", "dev", "wan", *extra)
        for src in ("2", "3", "20", "21"):
            run(*peer, "ip", "addr", "add", lan + f"{src}/{prefix}", "dev", "client", *extra)
        run(*peer, "ip", flag, "route", "add", "default", "via", lan + "1")
        run("ip", flag, "rule", "add", "fwmark", f"{MARK}/{MARK}", "lookup", "103")
    Path("/proc/sys/net/ipv4/ip_forward").write_text("1")
    Path("/proc/sys/net/ipv6/conf/all/forwarding").write_text("1")


def retry(lib, work, binary):
    """Run the real lifecycle retry + cache. Simulate curl, health and init."""
    work.mkdir()
    env = dict(PATH=str(work) + ":" + os.environ["PATH"], XRUST_WORKERS="1",
               LD_LIBRARY_PATH=os.environ.get("LD_LIBRARY_PATH", ""),
               FORKOP_LIB=str(lib), FORKOP_XRUST_BIN=binary,
               FORKOP_RULESET_CACHE_DIR=str(work / "flash"),
               FORKOP_RULESET_RUNTIME_CACHE_DIR=str(work / "cache"),
               FORKOP_RULESET_RUNTIME_MANIFEST=str(work / "manifest"),
               FORKOP_PERSISTENT_LIST_CACHE_DIR=str(work / "lists"),
               FORKOP_RUNTIME_STATE_DIR=str(work), FORKOP_UCI_STATE_FILE=str(work / "uci"),
               FORKOP_SING_BOX_CONFIG_PATH=str(work / "config"))
    (work / "uci").write_text("forkop.settings=settings\nforkop.settings.download_lists_via_proxy=1\n")
    (work / "curl").write_text("""#!/bin/sh
echo "$@" >> requests
while [ "$#" -gt 0 ]; do
    case "$1" in --output) cp "${3##*/}" "$2"; exit $?;; *) shift;; esac
done
exit 1
""")
    (work / "curl").chmod(0o700)
    tags = ["one", "two"]
    remote = json.dumps({"route": {"rule_set": [
        {"type": "remote", "url": f"https://fixture.test/{tag}.json", "tag": tag, "format": "source"}
        for tag in tags], "rules": [{"rule_set": tag, "outbound": "via"} for tag in tags]}})
    (work / "config").write_text(remote)
    cache = lib / "xrust/ruleset_cache.uc"
    run("ucode", "-L", lib, cache, "materialize-config", "config", "cache-only", cwd=work, env=env)
    guard = work / "cache/guard.json"
    before = guard.read_bytes()
    if set(json.loads(before)["unavailable"]) != set(tags):
        raise AssertionError("incomplete cold guard")
    lifecycle = (lib / "service/lifecycle.uc").read_text()
    parts = [re.search(rf"^function {name}\(.*?^}}", lifecycle, re.M | re.S)[0]
             for name in ("owner_pid", "bool_text", "setting_bool", "refresh_rulesets_after_start",
                          "retry_guarded_rulesets")]
    (work / "retry.uc").write_text("""
let fs = require("fs"), as_string = require("core.common").as_string;
let config_get = require("core.uci").get, CONFIG_NAME = "forkop";
let RULESET_GUARD = "cache/guard.json", WATCHDOG_READY_FILE = "ready";
let RELOAD_STOPPED_FILE = "stopped", RELOAD_LOCK_DIR = "reload.lock";
let UI_UC = "ui", STATE_UC = "state", SERVICE_INIT = "init", RULESET_CACHE_UC = ARGV[0];
let SB_SERVICE_MIXED_INBOUND_ADDRESS = "127.0.0.1", SB_SERVICE_MIXED_INBOUND_PORT = "4534";
function module_success() { return false; }
function module_output() { return "current"; }
function log_message() {}
function module_status(path, args) {
    assert(args[0] == "refresh-if-due" && args[1] == "127.0.0.1:4534");
    return system("ucode -L '" + getenv("FORKOP_LIB") + "' '" + path + "' " + join(" ", args));
}
function command_status_from_args(args) {
    assert(join(" ", args) == "init reload ruleset-cache");
    print("reload");
    return 1;
}
""" + "\n".join(parts) + "\nretry_guarded_rulesets();\n")

    def attempt(want):
        output = run("ucode", "-L", lib, "retry.uc", cache, cwd=work, env=env)
        if output != want or guard.read_bytes() != before or (work / "cache/guard.json.retry").exists():
            raise AssertionError((output, want, "unexpected retry or early guard removal"))

    attempt("")  # watchdog not yet ready
    (work / "ready").touch()
    (work / "stopped").touch()
    attempt("")
    (work / "stopped").unlink()
    if (work / "requests").exists():
        raise AssertionError("inactive watchdog made requests")
    for tag in tags:
        (work / f"{tag}.json").write_text(json.dumps({"version": 1, "rules": [{"domain_suffix": [tag + ".test"]}]}))
        attempt("" if tag == "one" else "reload")
    requests = (work / "requests").read_text().splitlines()
    if len(requests) != 3 or any("--proxy http://127.0.0.1:4534" not in line or "--resolve" in line for line in requests):
        raise AssertionError(requests)
    attempt("reload")  # rejected reload retried with cached bytes
    if (work / "requests").read_text().splitlines() != requests:
        raise AssertionError("unnecessary redownload")
    print("guarded retries, partial recovery and proxy passed", flush=True)


def isolated():
    with tempfile.TemporaryDirectory() as tmp, sp.Popen(["unshare", "-n", "sleep", "90"]) as child:
        try:
            for _ in range(100):
                if os.readlink(f"/proc/{child.pid}/ns/net") != os.readlink("/proc/self/ns/net"):
                    break
                time.sleep(.01)
            else:
                raise RuntimeError("no isolated LAN peer")
            peer = ["nsenter", "-t", str(child.pid), "-n", "--"]
            setup(peer, child.pid)
            work = Path(tmp)
            lib = work / "lib"
            shutil.copytree(LIB, lib)
            constants = lib / "core/constants.uc"
            template = constants.read_text()
            for edition in ("full", "lite"):
                constants.write_text(template.replace("__COMPILED_EDITION_VARIABLE__", edition))
                binary = os.environ.get("FORKOP_XRUST_" + edition.upper())
                if binary:
                    retry(lib, work / edition, binary)
                else:
                    print("SKIP watchdog retry, set FORKOP_XRUST_" + edition.upper())
                for mode in ("cold", "missing", "projection", "healthy"):
                    if mode == "cold" and run("nft", "list", "tables").strip():
                        run("nft", "delete", "table", "inet", "test")
                    candidate(lib, work, mode)
                    for family in FAMILIES:
                        exercise(peer, mode, family)
                    print(edition, mode, "IPv4/IPv6 passed", flush=True)
        finally:
            child.terminate()


if __name__ == "__main__":
    if sys.argv[1:] and sys.argv[1] == "send":
        send(*sys.argv[2:])
    elif len(sys.argv) == 1:
        # Always create fresh user + net namespaces before changing anything.
        ns = os.readlink("/proc/self/ns/net")
        os.execvp("unshare", ["unshare", "-Urn", sys.executable, __file__, ns])
    elif sys.argv[1] != os.readlink("/proc/self/ns/net"):
        os.unshare(os.CLONE_NEWNET)
        isolated()
    else:
        raise SystemExit("refusing to alter a shared network namespace")
