"""Local integration fixture for Forkop DNS health routing with a published Xrust."""
import json
import os
from pathlib import Path
import signal
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading
import time


LIB = Path(__file__).resolve().parents[1] / "forkop/files/usr/lib"
XRUST = os.environ.get("XRUST_BIN", "xrust")
QUESTION = bytes.fromhex("076578616d706c6503636f6d00")


class IPv6Resolver(socketserver.UDPServer):
    address_family = socket.AF_INET6


def question(record_type):
    return QUESTION + struct.pack("!HH", record_type, 1)


class Resolver(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        if data[12:25] != QUESTION:
            return
        self.server.requests += 1
        if self.server.delay:
            time.sleep(self.server.delay)
        record_type = int.from_bytes(data[25:27], "big")
        answer = self.server.answer6 if record_type == 28 else self.server.answer
        header = data[:2] + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0)
        record = b"\xc0\x0c" + struct.pack("!HHIH", record_type, 1, 30, len(answer)) + answer
        sock.sendto(header + question(record_type) + record, self.client_address)


def query(source, target, record_type=1):
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind((source, 0))
        sock.settimeout(0.2)
        sock.sendto(bytes.fromhex("881101000001000000000000") + question(record_type), target)
        response, address = sock.recvfrom(512)
        assert address == target and response[:2] == b"\x88\x11"
        assert response[6:8] == b"\x00\x01", response
        return response[-(16 if record_type == 28 else 4):]


def wait_answers(target, expected):
    observed = {}
    for _ in range(30):
        try:
            observed = {source: query(source, target) for source in expected}
            if observed == expected:
                return
        except TimeoutError:
            pass
        time.sleep(0.1)
    raise AssertionError(f"Expected {expected!r} at {target!r}, last complete result {observed!r}")


def render(size, port, override=None, mode="sequential"):
    env = {**os.environ, "FORKOP_DNS_HEALTH_PORT_BASE": str(port - 2000)}
    env.pop("FORKOP_DNS_HEALTH_ADDRESS", None)
    if override is not None:
        env["FORKOP_DNS_HEALTH_ADDRESS"] = override
    return json.loads(subprocess.check_output([
        "ucode", "-L", str(LIB), "-e", '''
let dns = require("xrust.dns");
let main = [], bootstrap = [];
for (let i = 0; i < int(ARGV[0]); i++) {
    push(main, "192.0.2." + (i + 1));
    push(bootstrap, "198.51.100." + (i + 1));
}
let output = dns.config({ dns_server: main, bootstrap_dns_server: bootstrap, dns_query_mode: ARGV[1] });
if (ARGV[1] == "parallel") {
    dns.add_tunnel_dns_server(output.servers, output.servers[1], "tunnel-dns", "tunnel", "", "");
    let group = output.servers[length(output.servers) - 1];
    assert(group.mode == "parallel" && length(group.servers) == 2);
    for (let tag in group.servers)
        assert(filter(output.servers, s => s.tag == tag)[0].detour == "tunnel");
    // The synthetic outbound is only needed for the generation assertion.
    splice(output.servers, length(output.servers) - 3, 3);
}
assert(dns.health_probe("main", 1, {}).port != dns.health_probe("active", 0, {}).port);
print(sprintf("%J", output));
''', str(size), *([mode] if mode else [])], env=env, text=True))


def runtime_config(generated, first, second, active):
    for resolver in generated["servers"]:
        tag = resolver["tag"]
        if resolver["type"] == "group":
            continue
        if tag.startswith("dns-server-"):
            peer = first if tag.endswith("-1") else second
        elif tag.startswith("bootstrap-dns-server-"):
            peer = second if tag.endswith("-1") else first
        elif tag == "dns-server":
            peer = active
        elif tag == "bootstrap-dns-server":
            peer = second
        else:
            _, _, kind, index, _ = tag.split("-")
            peer = first if (int(index) % 2 == 1) == (kind == "main") else second
        resolver["server"], resolver["server_port"] = peer.server_address[:2]
    return {
        "dns": {"servers": generated["servers"], "rules": generated["rules"], "final": "dns-server"},
        "inbounds": generated["inbounds"],
        "outbounds": [{"type": "direct", "tag": "direct"}],
        "route": {"final": "direct", "default_domain_resolver": "dns-server",
                  "rules": [{"action": "hijack-dns", "inbound": generated["sniff_inbounds"]}]},
    }


def main():
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.42", 0))
        target = reservation.getsockname()
    initial = render(2, target[1])
    enlarged = render(9, target[1])
    single = render(1, target[1])
    legacy = render(2, target[1], override="127.0.0.43")
    assert initial["state"]["health_probe_mode"] == "loopback-source-v1"
    assert legacy["state"]["health_probe_mode"] is None and len(legacy["inbounds"]) == 17
    assert len(initial["inbounds"]) == 1 and initial["inbounds"] == enlarged["inbounds"] == single["inbounds"]
    assert len(enlarged["rules"]) == 19
    assert render(2, target[1], mode=None) == initial
    parallel = render(2, target[1], mode="parallel")
    for resolver in parallel["servers"][:2]:
        assert resolver["type"] == "group" and resolver["mode"] == "parallel"
        assert len(resolver["servers"]) == 2
    with socketserver.UDPServer(("127.0.0.1", 0), Resolver) as first, \
            IPv6Resolver(("::1", 0), Resolver) as second, \
            tempfile.TemporaryDirectory() as directory:
        first.requests = second.requests = 0
        first.delay = second.delay = 0
        first.answer = socket.inet_aton("192.0.2.1")
        second.answer = socket.inet_aton("192.0.2.2")
        first.answer6 = socket.inet_pton(socket.AF_INET6, "2001:db8::1")
        second.answer6 = socket.inet_pton(socket.AF_INET6, "2001:db8::2")
        for server in (first, second):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        expected = {"127.0.0.1": first.answer, "127.16.0.1": first.answer, "127.16.0.2": second.answer,
                    "127.32.0.1": second.answer, "127.32.0.2": first.answer}
        path = Path(directory) / "config.json"
        path.write_text(json.dumps(runtime_config(initial, first, second, first)))
        subprocess.run([XRUST, "check", "-c", path], check=True)
        with (Path(directory) / "core.log").open("w+") as log:
            core = subprocess.Popen([XRUST, "run", "-c", path], stdout=log, stderr=log, cwd=directory)
            try:
                wait_answers(target, expected)
                replacement = path.with_suffix(".next")
                replacement.write_text(json.dumps(runtime_config(enlarged, first, second, second)))
                subprocess.run([XRUST, "check", "-c", replacement], check=True)
                replacement.replace(path)
                core.send_signal(signal.SIGHUP)
                expected.update({"127.0.0.1": second.answer, "127.16.0.9": first.answer, "127.32.0.9": second.answer})
                wait_answers(target, expected)
                replacement.write_text(json.dumps(runtime_config(single, first, second, first)))
                subprocess.run([XRUST, "check", "-c", replacement], check=True)
                replacement.replace(path)
                core.send_signal(signal.SIGHUP)
                wait_answers(target, {"127.0.0.1": first.answer, "127.32.0.1": second.answer})
                replacement.write_text(json.dumps(runtime_config(parallel, first, second, first)))
                subprocess.run([XRUST, "check", "-c", replacement], check=True)
                replacement.replace(path)
                core.send_signal(signal.SIGHUP)
                time.sleep(0.3)
                first.delay = 0.1
                for source in ("127.0.0.1", "127.32.0.1"):
                    for record_type, answer in ((1, second.answer), (28, second.answer6)):
                        counts = [first.requests, second.requests]
                        assert query(source, target, record_type) == answer
                        for _ in range(20):
                            if first.requests > counts[0] and second.requests > counts[1]:
                                break
                            time.sleep(0.02)
                        else:
                            raise AssertionError(f"{source} did not query both resolvers for type {record_type}")
                assert core.poll() is None
            except Exception:
                log.seek(0)
                print(log.read())
                raise
            finally:
                if core.poll() is None:
                    core.terminate()
                core.wait(timeout=10)
    print("One health listener (2 sockets) instead of 17 (34 sockets), both candidate pools, "
          "singleton Bootstrap, hot SIGHUP and fastest A/AAAA answers over IPv4 and IPv6 verified")


if __name__ == "__main__":
    main()
