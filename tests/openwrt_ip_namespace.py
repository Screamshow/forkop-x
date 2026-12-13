"""Linux x86_64: python3 tests/openwrt_ip_namespace.py /path/to/extracted-openwrt"""
import ctypes
import errno
import fcntl
import json
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import sys
import tempfile


LIB = Path(__file__).resolve().parents[1] / "forkop/files/usr/lib"
ROOT = Path(sys.argv[1]).resolve()
LOADER = [ROOT / "lib/libc.so", "--library-path", f"{ROOT}/lib:{ROOT}/usr/lib"]
LAN = (LIB / "tailscale/lan.sh").read_text()
INSTALL = (Path(__file__).resolve().parents[1] / "install.sh").read_text()


def run(*args, expected=True):
    p = subprocess.run(args, text=True, capture_output=True, timeout=5)
    if (p.returncode == 0) != expected:
        raise RuntimeError((args, p.returncode, p.stdout, p.stderr))
    return p.stdout if expected else p.stderr


def ip(args, expected=True):
    return run(*LOADER, ROOT / "usr/libexec" / variant, *args.split(), expected=expected)


def ucode(code):
    return run(*LOADER, ROOT / "usr/bin/ucode", "-e", code)


def deny_diag():
    # Block only socket(AF_NETLINK, *, NETLINK_SOCK_DIAG) for this process tree.
    sec = ctypes.CDLL("libseccomp.so.2")
    sec.seccomp_init.restype = ctypes.c_void_p
    ctx = ctypes.c_void_p(sec.seccomp_init(0x7fff0000))
    assert ctx
    # scmp_arg_cmp: argument, SCMP_CMP_EQ, datum_a, datum_b.
    args = ctypes.create_string_buffer(struct.pack("IIQQIIQQ", 0, 4, socket.AF_NETLINK, 0,
                                                   2, 4, 4, 0))
    syscall = sec.seccomp_syscall_resolve_name(b"socket")
    assert syscall >= 0
    assert sec.seccomp_rule_add_array(ctx, 0x50000 | errno.EPERM, syscall, 2, args) == 0
    assert sec.seccomp_load(ctx) == 0
    sec.seccomp_release(ctx)
    try:
        socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 4).close()
    except PermissionError as e:
        assert e.errno == errno.EPERM
    else:
        raise AssertionError("SOCK_DIAG allowed")


def owners():
    listeners = []
    for host, port in [("127.0.0.1", 53), ("127.0.0.1", 15123), ("::1", 15123)]:
        for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
            s = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET, kind)
            s.bind((host, port))
            if kind == socket.SOCK_STREAM:
                s.listen()
            listeners.append(s)
            proto = "tcp" if kind == socket.SOCK_STREAM else "udp"
            path = Path("/proc/net") / (proto + ("6" if ":" in host else ""))
            inode = str(os.fstat(s.fileno()).st_ino)
            assert os.readlink(f"/proc/self/fd/{s.fileno()}") == f"socket:[{inode}]"
            assert any(row.split()[9] == inode and row.split()[1].endswith(f":{port:04X}")
                       for row in path.read_text().splitlines()[1:])
    code = (LIB / "core/netstat.uc").read_text().split("return { xrust_standard_ports_owned")[0]
    for active in (True, False):
        if not active:
            listeners.pop().close()
        data = run(*LOADER, ROOT / "bin/busybox", "netstat", "-lnptu")
        for pid in (os.getpid(), 999999):
            call = f'xrust_standard_ports_owned({json.dumps(data)}, {pid}, "127.0.0.1", 15123, "127.0.0.1", "::1")'
            assert ucode(code + f"print({call} ? 1 : 0);") == str(int(active and pid == os.getpid())), data
    for s in listeners:
        s.close()


def tun(name):
    fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
    fcntl.ioctl(fd, 0x400454ca, struct.pack("16sH22x", name.encode(), 0x9001))
    ip(f"link set {name} mtu 1280 up")
    return fd


def packets(fd, host, mark):
    v6 = ":" in host
    for kind, proto in [(socket.SOCK_STREAM, 6), (socket.SOCK_DGRAM, 17)]:
        with socket.socket(socket.AF_INET6 if v6 else socket.AF_INET, kind) as s:
            s.setblocking(False)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_MARK, mark)
            if proto == 6:
                assert s.connect_ex((host, 443)) == errno.EINPROGRESS
            else:
                s.sendto(b"probe", (host, 53))
            for _ in range(32):
                assert select.select([fd], [], [], 1)[0], host
                p = os.read(fd, 2048)
                dest = p[24:40] if v6 else p[16:20]
                if (p[0] >> 4 == (6 if v6 else 4) and p[6 if v6 else 9] == proto and
                        dest == socket.inet_pton(s.family, host)):
                    break
            else:
                raise AssertionError(host)


def routes(f, target, addr, fd):
    ip(f"{f} addr add {addr} dev fk-tun" + (" nodad" if f == "-6" else ""))
    assert addr.split("/")[0] in ip(f"{f} -details address show dev fk-tun")
    ip(f"{f} rule add iif fk-wan table 101 pref 2001")
    ip(f"{f} rule add fwmark 0x100/0x3f00 table 101 pref 2002")
    rules = ip(f"{f} -j rule show")
    code = (LIB / "xrust/provider_dns.uc").read_text()
    parser = code[code.index("function interface_mark"):code.index("function select_candidates")]
    assert ucode(parser + f'print(interface_mark({rules}, "fk-wan"));') == "256"
    saved = ip(f"-N {f} rule list")
    prefix = "::/0" if f == "-6" else "0.0.0.0/0"
    entries = [f"route @ local {prefix} dev lo table 4105"]
    for mark in ("0x04000000", "0x10000000"):
        entries.append(f"rule @ fwmark {mark}/{mark} table 4105 priority 105")
    if f == "-4":
        entries.append("rule @ iif lo fwmark 0x04000000/0x04000000 lookup main priority 103")
    metric = " metric 1024" if f == "-6" else ""
    entries += [f"route @ default dev fk-tun table 4200{metric} proto 242",
                f"route @ blackhole default table 4200 metric {32767 if f == '-6' else 1024} proto 242",
                "rule @ table main suppress_prefixlength 0 pref 8999 protocol 242",
                "rule @ not fwmark 0x2022 lookup 4200 pref 9000 protocol 242"]
    for _ in range(2):
        for entry in entries:
            ip(f + " " + entry.replace("@", "add"))
        assert "local default dev lo" in ip(f"{f} route list table 4105")
        assert ip(f"-N {f} rule list").count("lookup 4105") == 2
        assert "dev lo" in ip(f"{f} route get {target} mark 0x10000000")
        assert "dev fk-tun" in ip(f"{f} route get {target}")
        assert "dev fk-wan" in ip(f"{f} route get {target} mark 0x2022")
        packets(fd, target, 0)
        ip(f + " " + entries[-4].replace("@", "add"), False)
        for entry in reversed(entries):
            ip(f + " " + entry.replace("@", "del"))
        assert saved == ip(f"-N {f} rule list")
        assert "dev fk-wan" in ip(f"{f} route get {target}")
        assert "table 4200" not in ip(f"-N {f} route show table all")
    print(variant, f, "provider DNS, TPROXY, TUN TCP SYN/UDP, restore OK", flush=True)


def tailscale(fd):
    # Run real routing code and marker cleanup, isolating unrelated fw4/UCI calls.
    def block(source):
        return source[source.index("cleanup_owned_routes()"):source.index("# End owned route cleanup")]

    defs = block(LAN) + LAN[LAN.index("# Retry only"):LAN.index("# Refuse another owner")]
    guard = defs + LAN[LAN.index("# Refuse another owner"):LAN.index("if nft list table inet forkop_native_tailscale")]
    cleanup = block(LAN) + "cleanup_owned_routes\n"
    mocks = "nft() { :; }; ucode() { :; }; uci() { :; }; table=test; interfaces=test; exit_probe_chain=test\n"
    stop = mocks + LAN[LAN.index("remove_exit_probe()"):LAN.index('[ "$mode" = cleanup ]')] + "cleanup\n"
    handlers = {"Forkop": stop}
    if "XRUST_TREE" in os.environ:
        rs = Path(os.environ["XRUST_TREE"]) / "crates/core-runtime/src/outbound/tailscale/service.rs"
        script = rs.read_text().split('fn cleanup_network()')[1].split('r#"')[1].split('"#;')[0]
        run("sh", "-n", "-c", script)
        assert block(script) == block(LAN)
        script = script.replace("/var/run/forkop/ui-state", "$sandbox").replace("/var/lock", "$sandbox")
        script = script.replace("/usr/libexec/ip-full", "$sandbox/ip-full")
        # A fresh open must be locked out for the whole cleanup. PATH ip is
        # deliberately broken so only the explicit ip-full wrapper works.
        handlers["Xrust"] = mocks + r"""
ip() { exit 87; }
nft() {
    if flock -xn "$sandbox/forkop-tailscale-network.lock" true; then
        touch "$sandbox/unlocked"
    fi
}
""" + script
    old_handlers = {}
    if "TS_BASELINE" in os.environ:
        baseline = Path(os.environ["TS_BASELINE"])
        old = (baseline / "lan.sh").read_text()
        old_handlers["Forkop"] = mocks + old[old.index("remove_exit_probe()"):old.index('[ "$mode" = cleanup ]')] + "cleanup\n"
        old = (baseline / "service.rs").read_text().split('fn cleanup_network()')[1].split('r#"')[1].split('"#;')[0]
        old_handlers["Xrust"] = mocks + old.replace("/var/run/forkop/ui-state", "$sandbox")
        assert all("route flush table 52743" in script for script in old_handlers.values())
    with tempfile.TemporaryDirectory() as d:
        owned = Path(d) / "tailscale-lan-owned"
        ip_full = Path(d) / "ip-full"
        ip_full.write_text('#!/bin/sh\nexec "$loader" --library-path "$libs" "$exe" "$@"\n')
        ip_full.chmod(0o700)
        def fragment(script, ok=True):
            return run("sh", "-ec", 'owned=$1; sandbox=$(dirname "$owned"); shift; mode=setup; ip() { "$loader" --library-path "$libs" "$exe" "$@"; }\n' + script,
                       "test", owned, expected=ok)
        os.environ.update(loader=str(LOADER[0]), libs=LOADER[2], exe=str(ROOT / "usr/libexec" / variant),
                          busybox=str(ROOT / "bin/busybox"))
        def sandbox(script):
            return (script.replace("/var/run/forkop/ui-state", "$sandbox")
                    .replace("/var/lock", "$sandbox")
                    .replace("/usr/libexec/ip-full", "$sandbox/ip-full")
                    .replace("/etc/init.d/forkop-tailscale", "$sandbox/init"))
        preflight = sandbox(INSTALL[INSTALL.index("tailscale_upgrade_safe()"):INSTALL.index("check_tailscale_upgrade()")]) + "tailscale_upgrade_safe"
        prepare = sandbox(LAN[LAN.index('if [ "$mode" = prepare-upgrade ];'):LAN.index('[ ! -f /var/run/forkop/ui-state/tailscale-stopping ]')])
        prepare = stop.removesuffix("cleanup\n") + """
mode=prepare-upgrade
exec 9>"$sandbox/forkop-tailscale-network.lock"
flock -x 9
sleep() { :; }
tr() { "$loader" --library-path "$libs" "$busybox" tr "$@"; }
ucode() { command ucode "$@"; }
ubus() { cat "$sandbox/procd"; }
""" + prepare.replace("/proc/[0-9]*/cmdline", d + "/proc/[0-9]*/cmdline")
        init = Path(d) / "init"
        stopping = Path(d) / "tailscale-stopping"
        claim = Path(str(owned) + ".upgrade")
        procd = Path(d) / "procd"
        worker = Path(d) / "proc/42/cmdline"
        worker.parent.mkdir(parents=True)
        worker.write_bytes(b"/usr/bin/xrust\0run\0")
        procd.write_text("{\n\t\n}\n")
        cases = [("-4", "100.64.0.0/10", "100.64.0.2", "192.0.2.0/24"),
                 ("-6", "fd7a:115c:a1e0::/48", "fd7a:115c:a1e0::2", "2001:db8:55::/64")]
        for signature in ("old signature", "p243 "):
            fragment(guard)
            owned.write_text(signature + "\n")
            fragment(guard + "ensure_routes")
            fragment(guard + "ensure_routes")
            fragment(preflight)
            fragment('exec 8>"$sandbox/forkop-tailscale-network.lock"; flock -x 8; ' + preflight, False)
            fragment('exec 8>"$sandbox/forkop-tailscale-network.lock"; flock -x 8; FORKOP_EDITION=lite; ' + preflight)
            for f, prefix, host, foreign in cases:
                assert prefix in ip(f"{f} route show table all dev forkop-tslan")
                packets(fd, host, 0x880000)
            owned.unlink()
            fragment(guard, False)
            fragment(cleanup)
            owned.write_text(signature + "\n")
            for f, prefix, _, foreign in cases:
                assert prefix in ip(f"{f} route show table 52743")
                ip(f"{f} route add table 52743 {foreign} dev fk-wan")
                fragment(preflight, False)
            fragment(prepare, False)  # No init script yet. Nothing may change.
            assert owned.exists() and not stopping.exists()
            fragment(guard, False)
            fragment(cleanup)
            for f, prefix, _, foreign in cases:
                rows = ip(f"{f} route show table 52743")
                assert prefix not in rows and "104:" not in ip(f"{f} rule show"), rows
                assert foreign in rows
                ip(f"{f} route del table 52743 {foreign} dev fk-wan")
            fragment(guard + "ensure_routes")
            for f, prefix, _, _ in cases:
                ip(f"{f} route del table 52743 {prefix} dev forkop-tslan")
                proto = "243" if signature.startswith("p243") else "3"
                ip(f"{f} route add table 52743 {prefix} dev forkop-tslan metric 77 proto {proto}")
            fragment(guard, False)
            for f, prefix, _, _ in cases:
                ip(f"{f} rule del priority 104")
                ip(f"{f} rule add priority 104 iif fk-wan fwmark 0x880000/0xff0000 table 52743 protocol 243")
            fragment(preflight, False)
            fragment(guard, False)
            fragment(cleanup)
            for f, prefix, _, _ in cases:
                assert "metric 77" in ip(f"{f} route show table 52743")
                assert "104:" in ip(f"{f} rule show")
                ip(f"{f} rule del priority 104")
                ip(f"{f} route del table 52743 {prefix} dev forkop-tslan metric 77")
            owned.unlink()
            pending = Path(str(owned) + ".routes")
            for first, handler in handlers.items():
                # Either component can be updated first and handle a legacy session.
                # A stop handled by the old binary still flushes the entire table.
                owned.write_text(signature + "\n")
                fragment(guard + "ensure_routes")
                for f, _, _, foreign in cases:
                    ip(f"{f} route add table 52743 {foreign} dev fk-wan")
                fragment(handler)
                assert not owned.exists() and not pending.exists()
                for f, _, _, foreign in cases:
                    assert foreign in ip(f"{f} route show table all dev fk-wan")
                    assert "104:" not in ip(f"{f} rule show")
                    ip(f"{f} route del table 52743 {foreign} dev fk-wan")

                owned.write_text(signature + "\n")
                fragment(guard + "ensure_routes")
                for f, prefix, _, _ in cases:
                    ip(f"{f} rule add priority 104 fwmark 0x880000/0xff0000 table 52743 protocol 78")
                    ip(f"{f} route add table 52743 {prefix} dev fk-wan metric 77 proto 78")
                fragment(guard, False)
                fragment(handler)
                assert not owned.exists() and pending.exists()
                # Legacy handlers must not consider the pending file nft ownership.
                for old_stop in old_handlers.values():
                    fragment(old_stop)
                    assert not owned.exists() and pending.exists()
                fragment(guard, False)
                for f, prefix, _, _ in cases:
                    assert ip(f"{f} rule show").count("104:") == 2
                    assert ip(f"{f} route show table 52743").count(prefix) == 2
                    ip(f"{f} rule del priority 104 protocol 78")
                    ip(f"{f} route del table 52743 {prefix} dev fk-wan metric 77 proto 78")
                # No synthetic ownership before retry. A fresh setup must pass.
                fragment(guard + 'printf "%s\\n" "$tag" > "$owned"\nensure_routes')
                assert not pending.exists() and owned.read_text() == "p243 \n"
                for f, prefix, host, _ in cases:
                    assert ip(f"{f} rule show").count("104:") == 1
                    packets(fd, host, 0x880000)
                fragment(handlers.get("Xrust" if first == "Forkop" else "Forkop", stop))
                assert not owned.exists() and not pending.exists()
                for f, prefix, _, _ in cases:
                    assert "104:" not in ip(f"{f} rule show")
                    assert prefix not in ip(f"{f} route show table all")
            assert not (Path(d) / "unlocked").exists()
            print(variant, signature, "Tailscale guard, TCP SYN/UDP, cleanup, foreign entries OK", flush=True)
        for old_name, old_stop in old_handlers.items():
            first = "Xrust" if old_name == "Forkop" else "Forkop"
            # New Forkop may already have tagged a session. Old Forkop
            # always starts an untagged session after a core-only upgrade.
            signature = "p243 " if first == "Forkop" else "old signature"
            for old_first in (True, False):
                owned.write_text(signature + "\n")
                fragment(guard + "ensure_routes")
                for f, _, _, foreign in cases:
                    ip(f"{f} route add table 52743 {foreign} dev fk-wan")
                new_stop = handlers[first]
                for handler in ((old_stop, new_stop) if old_first else (new_stop, old_stop)):
                    fragment(handler)
                assert not owned.exists()
                for f, _, _, foreign in cases:
                    rows = ip(f"{f} route show table all dev fk-wan")
                    assert (foreign in rows) == (not old_first), rows
                    if not old_first:
                        ip(f"{f} route del table 52743 {foreign} dev fk-wan")
            print(first, "updated first: old-first flush reproduced, new-first preservation OK", flush=True)
            for use_rules in (False, True):
                owned.write_text(signature + "\n")
                fragment(guard + "ensure_routes")
                for f, _, _, foreign in cases:
                    ip(f"{f} route add table 52743 {foreign} dev fk-wan")
                    if use_rules:
                        ip(f"{f} rule add priority 104 fwmark 0x880000/0xff0000 table 52743 protocol 78")
                fragment(preflight, False)
                assert owned.exists()
                init.write_text("""#!/bin/sh
set -eu
sandbox=$(dirname "$0")
owned="$sandbox/tailscale-lan-owned"
ip() { "$loader" --library-path "$libs" "$exe" "$@"; }
test "$1" = stop
test ! -e "$owned"
test -f "$sandbox/tailscale-stopping"
flock -xn "$sandbox/forkop-tailscale-network.lock" true
touch "$sandbox/called"
test ! -e "$sandbox/stop-error"
""" + old_stop)
                init.chmod(0o700)
                stopping.touch()
                fragment(prepare, False)
                assert owned.exists() and stopping.exists()
                stopping.unlink()
                error = Path(d) / "stop-error"
                error.touch()
                fragment(prepare, False)
                assert claim.exists() and stopping.exists() and not owned.exists()
                fragment(preflight, False)
                error.unlink()
                procd.write_text('{"forkop-tailscale":{"instances":{"ts":{"running":true}}}}')
                fragment(prepare, False)
                assert claim.exists() and stopping.exists()
                fragment(preflight, False)
                procd.write_text("{\n\t\n}\n")
                worker.write_bytes(b"/usr/bin/xrust\0tailscale-luci\0")
                fragment(prepare, False)
                assert claim.exists() and stopping.exists()
                fragment(preflight, False)
                worker.write_bytes(b"/usr/bin/xrust\0run\0")
                (Path(d) / "called").unlink()
                fragment(prepare)
                assert not claim.exists()
                assert (Path(d) / "called").exists()
                (Path(d) / "called").unlink()
                fragment(prepare)  # No marker and no second stop on retry.
                assert not (Path(d) / "called").exists()
                fragment(preflight)
                fragment(new_stop)
                for f, _, _, foreign in cases:
                    assert foreign in ip(f"{f} route show table 52743")
                    ip(f"{f} route del table 52743 {foreign} dev fk-wan")
                    if use_rules:
                        assert ip(f"{f} rule show").count("104:") == 2
                        ip(f"{f} rule del priority 104 protocol 78")
                fragment(new_stop)
                assert not pending.exists()
                for f, _, _, _ in cases:
                    assert "104:" not in ip(f"{f} rule show")
                stopping.unlink()
            print(old_name, "legacy first after prepare-upgrade: foreign rules and routes preserved", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Run without -O")
    if len(sys.argv) == 2:
        for name in ("ip-full", "ip-tiny"):
            subprocess.run(["unshare", "-Urnpf", "--mount-proc", sys.executable, __file__,
                            ROOT, name, os.readlink("/proc/self/ns/net")], check=True)
        sys.exit()
    variant = sys.argv[2]
    assert os.getpid() == 1 and os.readlink("/proc/self/ns/net") != sys.argv[3]
    assert socket.if_nameindex() == [(1, "lo")]
    print(ip("-V").strip(), flush=True)
    ip("link set lo up")
    owners()
    deny_diag()
    owners()
    print("BusyBox + Forkop owners and procfs with/without SOCK_DIAG permission OK", flush=True)
    wan, tunnel, ts = map(tun, ["fk-wan", "fk-tun", "forkop-tslan"])
    ip("-4 addr add 198.51.100.1/24 dev fk-wan")
    ip("-6 addr add 2001:db8:1::1/64 dev fk-wan nodad")
    assert "198.51.100.1" in ip("-o -4 addr show dev fk-wan scope global")
    for family in ("-4", "-6"):
        ip(f"{family} route add default dev fk-wan")
    routes("-4", "203.0.113.1", "192.0.2.1/32", tunnel)
    routes("-6", "2001:db8:2::1", "2001:db8:3::1/128", tunnel)
    tailscale(ts)
