"""Observe released Lite or test dev with --candidate full|lite in an isolated loopback namespace."""
import argparse
import hashlib
import json
import os
import re
import shlex
import socket
import socketserver
import subprocess
import tempfile
import threading
import time
from pathlib import Path

if not __debug__ or socket.if_nameindex() != [(1, "lo")]:
    raise SystemExit("Run in an isolated network namespace with assertions enabled")
base = Path.cwd()
parser = argparse.ArgumentParser()
parser.add_argument("--candidate", choices=("full", "lite"))
edition = parser.parse_args().candidate
audit = base.parent / "storage-audit-20261212"
lib = audit / "payload/lite/apk/backend/usr/lib/forkop"
if edition:
    lib = Path(__file__).resolve().parents[2] / "forkop/files/usr/lib"
root = base / "sysroot"
core = audit / "core"
qemu = str(Path.home() / ".cache/forkop-wrt1900acs/tools/qemu/usr/bin/qemu-mips")
prefix = [qemu, "-cpu", "24Kc", "-L", str(root)]
uc = prefix + [root / "usr/bin/ucode", "-L", str(root / "usr/lib/ucode/*.so"),
               "-L", str(lib / "*.uc"), lib / "xrust/ruleset_cache.uc"]
packed = core / (edition or "lite") / "apk/usr/bin/xrust"
unpacked = core / "lite/elf"
env = dict(PATH="/usr/bin:/bin", XRUST_WORKERS="1", LC_ALL="C")
work = Path(tempfile.mkdtemp(dir=base))
os.chdir(work)
launches = work / "calls"
wrapper = work / "xrust"
wrapper.write_text('#!/bin/sh\necho "$1 $2" >> ' + shlex.quote(str(launches)) +
                   '\nexec ' + shlex.join(prefix + [str(packed)]) + ' "$@"\n')
wrapper.chmod(0o700)
(work / "uci").write_text("")
config = work / "config.json"
source = work / "source.json"
source.write_text(json.dumps(dict(version=1, rules=[dict(domain=["hit.test"])])))
subprocess.run(prefix + [packed, "rule-set", "compile", source], env=env, check=True, timeout=10)
data = source.with_suffix(".srs").read_bytes()
sha = hashlib.sha256(data).hexdigest()
print(work, sha)

class Feed(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(3)
        assert self.rfile.readline().startswith(b"GET /test.srs ")
        while self.rfile.readline().strip():
            pass
        self.wfile.write(b"HTTP/1.0 200 OK\r\nContent-Length: %d\r\n\r\n" % len(data) + data)

def serve(handler, port):
    socketserver.TCPServer.allow_reuse_address = True
    server = socketserver.TCPServer(("127.0.0.1", port), handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server

def materialize(name, mode, free=64000000, persist="p", runtime=None, fail=False):
    rt = work / (runtime or name)
    srs = dict(tag="choose", type="remote", format="binary", url="http://127.0.0.1:19876/test.srs")
    route = dict(rule_set=[srs])
    if edition:
        route["rules"] = [
            dict(inbound="in", domain=["other.test"], action="route", outbound="direct"),
            dict(_forkop_section="protected", type="logical", mode="and",
                 rules=[dict(inbound=["in"], rule_set=["choose"], port=19878, source_ip_cidr=["127.0.0.0/8"]),
                        dict(source_ip_cidr=["127.0.0.2/32"], invert=True)],
                 action="route", outbound="via")]
    template = dict(route=route)
    if edition:
        template["dns"] = dict(rules=[
            dict(domain="other.test", action="route", server="u"),
            dict(rule_set="choose", action="route", server="fakeip-server", query_type=["A", "AAAA"])])
    config.write_text(json.dumps(template))
    variables = dict(RULESET_CACHE_DIR=work / persist, RULESET_RUNTIME_CACHE_DIR=rt,
                     RULESET_RUNTIME_MANIFEST=rt / "runtime.json", PERSISTENT_LIST_CACHE_DIR=work / "lists",
                     PERSISTENT_LIST_CACHE_AVAILABLE_BYTES=str(free), UCI_STATE_FILE=work / "uci",
                     XRUST_BIN=wrapper, SING_BOX_CONFIG_PATH=config)
    launches.write_text("")
    global runtime_env
    runtime_env = {**env, **{"FORKOP_" + k: str(v) for k, v in variables.items()}}
    r = subprocess.run(uc + ["materialize-config", config, mode], env=runtime_env,
                       capture_output=True, timeout=20)
    route = json.loads(config.read_text())["route"]
    descriptor = (route["rule_set"] or [None])[0]
    print(name, r.returncode, r.stderr.decode().strip(), launches.read_text().splitlines(), descriptor)
    assert r.returncode == int(fail)
    if fail:
        assert descriptor == srs and b"Required rule-set unavailable" in r.stderr
        return
    if edition:
        assert "_forkop_section" not in config.read_text()
        route["dns_rules"] = json.loads(config.read_text())["dns"]["rules"]
        if not descriptor:
            assert route["rules"][-1]["action"] == "reject"
            assert json.loads((rt / "guard.json").read_text())["sections"] == {"protected": True}
        else:
            assert Path(descriptor["path"]).read_bytes() == data
        return route
    file = Path(descriptor["path"])
    if descriptor["format"] == "binary":
        assert file.read_bytes() == data
    else:
        assert b"empty local" in r.stderr
    return descriptor

feed = serve(Feed, 19876)
warm = materialize("warm", "required")

class Resolver(socketserver.BaseRequestHandler):
    def handle(self):
        query, sock = self.request
        question = query[12:query.index(b"\0", 12)+5]
        answer = b"\xc0\x0c\0\1\0\1\0\0\0\x1e\0\4\x7f\0\0\1"
        sock.sendto(query[:2] + b"\x81\x80\0\1\0\1\0\0\0\0" + question + answer, self.client_address)

class Exit(socketserver.StreamRequestHandler):
    def handle(self):
        hits.append(self.server.server_address[1])
        self.request.settimeout(5)
        if self.server.server_address[1] == 19877:
            assert self.rfile.read(3) == b"\5\1\0"
            self.wfile.write(b"\5\0")
            assert self.rfile.read(4) == b"\5\1\0\3"
            domain = self.rfile.read(self.rfile.read(1)[0])
            assert domain == b"hit.test" and int.from_bytes(self.rfile.read(2), "big") == 19878
            self.wfile.write(b"\5\0\0\1\x7f\0\0\1\0\0")
            output = b"socks"
        else:
            output = b"direct"
        self.wfile.write(output + b" " + self.rfile.readline())

hits = []

def request(label, source="127.0.0.1", port=19878, use_fakeip=False):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.settimeout(4)
        target = bytes([len(label)]) + label + b"\4test\0"
        s.sendto(b"\x12\x34\1\0\0\1\0\0\0\0\0\0" + target + b"\0\1\0\1", ("127.0.0.1", 19879))
        reply = s.recv(1024)
        assert reply.startswith(b"\x12\x34"), reply
        if edition and label == b"hit":
            assert reply[-4:-2] in [b"\xc6\x12", b"\xc6\x13"], reply
        elif label != b"ip":
            assert reply.endswith(b"\x7f\0\0\1"), reply
    with socket.create_connection(("127.0.0.1", 19880), timeout=5, source_address=(source, 0)) as sock:
        stream = sock.makefile("rb")
        sock.sendall(b"\5\1\0")
        assert stream.read(2) == b"\5\0"
        name = label + b".test"
        addr = b"\1\x7f\0\0\1" if label == b"ip" else b"\3" + bytes([len(name)]) + name
        if use_fakeip:
            addr = b"\1" + reply[-4:]
        sock.sendall(b"\5\1\0" + addr + port.to_bytes(2, "big"))
        response = stream.read(10)
        if edition and not response.startswith(b"\5\0\0\1"):
            return "reject"
        assert response.startswith(b"\5\0\0\1"), response
        sock.sendall(name + b"\n")
        result = stream.readline()
        if edition and not result:
            return "reject"
        assert result.endswith(b" " + name + b"\n"), result
        return result.split()[0].decode()

def traffic(name, descriptor, binary=packed):
    cfg = dict(log=dict(level="warn"),
               dns=dict(servers=[dict(type="udp", tag="u", server="127.0.0.1", server_port=19881)], final="u"),
               inbounds=[dict(type="direct", tag="dns-in", listen="127.0.0.1", listen_port=19879, network="udp"),
                         dict(type="socks", tag="in", listen="127.0.0.1", listen_port=19880)],
               outbounds=[dict(type="direct", tag="direct", domain_resolver="u"),
                          dict(type="socks", tag="via", server="127.0.0.1", server_port=19877)],
               route=dict(rule_set=[descriptor], final="direct",
                          rules=[dict(action="hijack-dns", inbound=["dns-in"]),
                                 dict(rule_set=["choose"], outbound="via")]))
    if edition:
        cfg["dns"]["servers"].append(dict(type="fakeip", tag="fakeip-server",
                                         inet4_range="198.18.0.0/15", inet6_range="2001:2::/112"))
        cfg["dns"]["rules"] = descriptor["dns_rules"]
        cfg["route"].update(rule_set=descriptor["rule_set"], default_domain_resolver="u",
                            rules=cfg["route"]["rules"][:1] + descriptor["rules"])
    config.write_text(json.dumps(cfg))
    t0 = time.monotonic()
    with subprocess.Popen(prefix + [binary, "run", "-c", config], env=env) as p:
        try:
            while True:
                assert p.poll() is None and time.monotonic() - t0 < 8
                try:
                    with socket.create_connection(("127.0.0.1", 19880), timeout=.1):
                        break
                except ConnectionRefusedError:
                    time.sleep(.005)
            ms = round(1000 * (time.monotonic() - t0))
            if edition and not descriptor["rule_set"]:
                hits.clear()
                for label, fakeip in ((b"hit", False), (b"hit", True), (b"ip", False)):
                    try:
                        assert request(label, use_fakeip=fakeip) == "reject"
                    except ConnectionResetError:
                        pass
                assert not hits, hits
                result = ["reject", request(b"other"), request(b"hit", "127.0.0.2"), request(b"hit", port=19882)]
                assert result[1:] == ["direct"] * 3 and hits == [19878, 19878, 19882]
            else:
                result = [request(label) for label in (b"hit", b"other")]
            proc = Path("/proc") / str(p.pid)
            stats = dict(re.findall(r"^(VmHWM|VmRSS|RssShmem):\s+(\d+)", (proc / "status").read_text(), re.M))
            mem = sum(int(re.search(r"^Rss:\s+(\d+)", block, re.M)[1]) for block in
                      re.split(r"(?=^[0-9a-f]+-[0-9a-f]+ )", (proc / "smaps").read_text(), flags=re.M)
                      if "memfd:" in block)
            print("traffic", name, binary.name, ms, stats, mem, result)
            if edition:
                assert result[0] == ("socks" if descriptor["rule_set"] else "reject") and result[1] == "direct"
            else:
                assert result == ["socks" if descriptor["format"] == "binary" else "direct", "direct"]
        finally:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()

dns = socketserver.UDPServer(("127.0.0.1", 19881), Resolver)
threading.Thread(target=dns.serve_forever, daemon=True).start()
proxy = serve(Exit, 19877)
direct = serve(Exit, 19878)
port_control = serve(Exit, 19882)
traffic("warm", warm)
if edition:
    subprocess.run(uc + ["prune-applied"], env=runtime_env, check=True, timeout=10)


low = materialize("low", "required", free=1, persist="small")
assert Path((low["rule_set"][0] if edition else low)["path"]).parent == work / "low"
traffic("low", low)
feed.shutdown()
feed.server_close()
for name, store, runtime in [("cached", "p", "warm"), ("cold", "p", "cold"),
                             ("volatile", "small", "low"), ("lost", "small", "lost"),
                             ("absent", "missing", "absent"), ("damaged", "p", "damaged")]:
    if name == "cold":
        (work / "warm").rename(work / "old-warm")
        runtime = "warm"
    if name == "lost":
        (work / "low").rename(work / "old-low")
        runtime = "low"
    if name == "damaged":
        Path((warm["rule_set"][0] if edition else warm)["path"]).write_bytes(b"bad")
    desc = materialize(name, "cache-only", persist=store, runtime=runtime)
    valid = name in ("cached", "cold", "volatile")
    assert (bool(desc["rule_set"]) if edition else desc["format"] == "binary") == valid
    traffic(name, desc)
    if not valid:
        materialize(name + "-apply", "required", persist=store, runtime=runtime, fail=True)
    if name == "cold":
        assert desc == warm
        for binary in [] if edition else [unpacked, packed, unpacked, packed, unpacked]:
            traffic(name, desc, binary)

feed = serve(Feed, 19876)
if edition:
    subprocess.run(uc + ["refresh-if-due"], env=runtime_env, check=True, timeout=20)
restored = materialize("restored", "required")
assert restored == warm
traffic("restored", restored)
print("PASS guarded " + edition if edition else "OBSERVED fallback to direct without usable cache")
