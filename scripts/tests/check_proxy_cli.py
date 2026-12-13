"""OpenWrt ucode/ash, real host curl and a local controller fixture."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
from urllib.parse import parse_qs, urlsplit
import json
import os
import socket
import time
from pathlib import Path
import hashlib
import shlex
import subprocess as sp
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
TOOLS = ROOT / 'forkop/files/usr/lib'
QEMU = Path.home() / '.cache/forkop-wrt1900acs/tools/qemu/usr/bin/qemu-mips'


def verified(path, digest):
    data = path.read_bytes()
    assert hashlib.sha256(data).hexdigest() == digest, path
    return data


def prepare(tmp, version, audit):
    rom = tmp / version
    base = audit / 'flash'
    if version == '24':
        base /= 'ipk'
        verified(base / 'official.bin', 'b3a2f410e4e6cf45fcd1ae854cc0a17e860e80b598897b651b46a32e13f2da26')
        offset = 2686976
    else:
        verified(base / 'official.bin', 'e480550e2ebfed49250ae22c8fb16cf1e5400f10cef501f3675b081e784eeb5a')
        offset = 2752512
    sp.run(['unsquashfs', '-processors', '1', '-no-xattrs', '-d', rom, '-o', str(offset),
            base / 'official.bin', 'bin/busybox', 'lib/libc.so', 'lib/ld-musl-mips*', 'lib/libgcc_s.so.1',
            'lib/libubox*', 'usr/bin/ucode', 'usr/lib/libucode*', 'usr/lib/libjson-c*',
            'usr/lib/ucode/fs.so'], check=True, stdout=sp.DEVNULL)
    prefix = [QEMU, '-cpu', '24Kc', '-L', rom, '-E',
              f'LD_LIBRARY_PATH={rom}/lib:{rom}/usr/lib', rom / 'usr/bin/ucode',
              '-L', rom / 'usr/lib/ucode', '-L', TOOLS]
    return prefix


def harness(tmp):
    source = (TOOLS / 'diagnostics/runtime.uc').read_text()
    functions = ['as_string', 'shell_quote', 'command_from_args', 'normalize_status',
                 'command_capture', 'read_json_file', 'parse_json_or_null', 'check_proxy',
                 'show_xrust_config']
    code = """
let fs = require("fs");
let core_ip = require("core.ip");
let xrust = { PATH: "xrust", APPLIED_CONFIG_PATH_FILE: ARGV[3] };
let SERVICE_STATE_UC = "state", SB_CLASH_API_CONTROLLER_PORT = ARGV[4];
function module_output() { return sprintf("%J", { pid: int(ARGV[5]) }); }
"""
    helpers = """function command_output_from_args(args) { return command_capture(ARGV[6] + " " + command_from_args(args)).output; }
let CHECK_PROXY_IP_DOMAIN = "probe.invalid";
function settings() { return {}; }
function option() { return ARGV[0]; }
function file_executable() { return true; }
function file_exists() { return true; }
function command_success_from_args() { return true; }
function status_output(args, response) {
    let cmd = ARGV[1] + " " + command_from_args(args);
    if (response != null)
        cmd = "printf '%s' " + shell_quote(response) + " | " + cmd;
    return command_capture(cmd).output;
}
"""
    for name in functions:
        if name == 'check_proxy':
            code += helpers
        if name == 'show_xrust_config':
            # The informational heading is suppressed for a pipe.
            code += 'function nolog(message) {}\n'
        start = source.index('function ' + name + '(')
        code += source[start:source.index('\n}', start) + 2] + '\n'
    code = code.replace('fs.popen(command, "r")',
                        'fs.popen(ARGV[2] + " " + shell_quote(command), "r")')
    path = tmp / 'test.uc'
    path.write_text(code + 'if (ARGV[7] == "show") exit(show_xrust_config(ARGV[8]));\n'
                           'exit(check_proxy());\n')
    return path


class Controller(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        target = urlsplit(self.path)
        self.server.calls.append((target.path, parse_qs(target.query)))
        status, body = self.server.response
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def test(cmd, tmp, server, core):
    rom = cmd[cmd.index('-L') + 1]
    shell = shlex.join(map(str, [QEMU, '-cpu', '24Kc', '-L', rom, rom / 'bin/busybox', 'sh', '-c']))
    status = shlex.join(map(str, cmd + [TOOLS / 'diagnostics/status.uc']))
    tag = "selected proxy's tag + #&%"
    config = tmp / "config.json"
    applied = tmp / "applied"
    applied.write_text(str(config))
    # /proc/net is supplied by the x86_64 kernel. A big-endian QEMU
    # netstat would reverse every IPv4 address, unlike native OpenWrt.
    native = core.parent / "calls/ipcompare" / ("root24" if rom.name == "24" else "root")
    busybox = shlex.join(map(str, [native / "lib/libc.so", "--library-path",
                                  f"{native}/lib:{native}/usr/lib", native / "bin/busybox"]))
    app = cmd + [harness(tmp), config, status, shell, applied, str(server.server_port), str(os.getpid()), busybox]
    bind = server.server_address[0] + ":" + str(server.server_port)
    # A default curl config and environment proxy must never intercept the probe.
    (tmp / ".curlrc").write_text("proxy = http://127.0.0.1:1\n")
    env = dict(os.environ, CURL_HOME=str(tmp), http_proxy="http://127.0.0.1:1", no_proxy="", NO_PROXY="")

    fixture = {"outbounds": [{"type": "socks", "password": "sensitive-password"}],
               "experimental": {"clash_api": {"secret": "sensitive-secret"}}}
    config.write_text(json.dumps(fixture))
    for mode in ([], ["masked"], ["raw"]):
        r = sp.run(app + ["show"] + mode, text=True, capture_output=True, timeout=14, env=env)
        assert r.returncode == 0 and r.stdout.strip(), ("empty show_xrust_config", mode)
        assert "sensitive" not in r.stderr
        if mode == ["raw"]:
            assert json.loads(r.stdout) == fixture
        else:
            assert "sensitive" not in r.stdout
            assert json.loads(r.stdout) == {"outbounds": [{"type": "socks", "password": "MASKED"}],
                                            "experimental": {"clash_api": {"secret": "MASKED"}}}

    def check(code, body, rc, text, domain="probe.invalid", controller=bind, calls=1, secret=""):
        server.calls = []
        server.response = (code, body)
        config.write_text(json.dumps({
            "experimental": {"clash_api": {"external_controller": controller, "secret": secret}},
            "route": {"rules": [
                {"action": "resolve", "domain": domain},
                {"action": "route", "domain": domain, "outbound": tag}
            ]}
        }))
        r = sp.run(app, text=True, capture_output=True, timeout=14, env=env)
        logs = r.stdout + r.stderr
        # Pipes must carry the actual CLI result, including on failure.
        assert r.returncode == rc and text in r.stdout, (rc, text, logs)
        assert not any(x in logs for x in ("sensitive", "192.0.2.7", "2001:db8::1", tag)), logs
        assert server.calls == [("/rust-x/check-proxy", {"tag": [tag]})] * calls, server.calls

    check(200, b"192.0.2.7", 0, "X.X.X.7")
    check(200, b"2001:db8::1", 0, "2001:db8:0:XXXX", domain=["probe.invalid"])
    check(404, b"404 page not found\n", 1, "does not support proxy IP checks")
    check(401, b"sensitive", 1, "Failed to get")
    check(502, b"192.0.2.7", 1, "Failed to get")
    check(200, b"sensitive\n192.0.2.7", 1, "Failed to get")
    check(200, b"sensitive", 1, "Failed to get")
    check(200, b"", 1, "No proxy outbound", domain="other.invalid", calls=0)
    check(200, b"", 1, "requires the local", controller=None, calls=0)
    check(200, b"", 1, "Cannot verify", controller="192.0.2.2:" + str(server.server_port), calls=0)
    applied.write_text("stale")
    check(200, b"", 1, "Cannot verify", calls=0)
    applied.write_text(str(config))
    check(200, b"", 1, "requires the local", secret="sensitive", calls=0)
    check(200, b"", 1, "requires the local", controller="example.invalid:9090", calls=0)
    for edition, sha in [('full', '0434cdd91488b0964473dcca8991e84eb060b241ea3fd12f82938dd4785a371c'),
                         ('lite', '0e9340b96cdca380111e0870e4158eb17a296cb88cc427be805f1a513fb56b8a')]:
        binary = core / edition / 'apk/usr/bin/xrust'
        verified(binary, sha)
        with socket.socket() as reserve:
            reserve.bind(("127.0.0.1", 0))
            addr = reserve.getsockname()
        config.write_text(json.dumps({
            "experimental": {"clash_api": {"external_controller": "127.0.0.1:" + str(addr[1])}},
            "outbounds": [{"type": "block", "tag": "reject"}],
            "route": {"rules": [{"action": "route", "domain": "probe.invalid", "outbound": "reject"}]}
        }))
        with sp.Popen([QEMU, "-cpu", "24Kc", "-L", core / "sysroot", binary, "run", "-c", config],
                      cwd=tmp, stdout=sp.DEVNULL, stderr=sp.PIPE, text=True,
                      env=dict(os.environ, XRUST_WORKERS="1")) as process:
            try:
                for _ in range(100):
                    if process.poll() is not None:
                        raise AssertionError(process.stderr.read()[:512])
                    try:
                        with socket.create_connection(addr, .1):
                            break
                    except OSError:
                        time.sleep(.1)
                else:
                    raise AssertionError("MIPS controller did not start")
                r = sp.run(app[:-3] + [str(addr[1]), str(process.pid), busybox],
                           text=True, capture_output=True, timeout=14, env=env)
                assert r.returncode == 1 and "does not support proxy IP checks" in r.stdout, (r.stdout, r.stderr)
            finally:
                process.terminate()
                try:
                    process.wait(3)
                except sp.TimeoutExpired:
                    process.kill()
                    process.wait()


def main():
    audit = Path(sys.argv[1]).resolve()
    if len(sys.argv) == 2:
        sp.run(["unshare", "-Urn", sys.executable, "-B", __file__, audit,
                os.readlink("/proc/self/ns/net")], check=True)
        return
    if os.readlink("/proc/self/ns/net") == sys.argv[2] or socket.if_nameindex() != [(1, "lo")]:
        raise RuntimeError("expected an isolated network namespace")
    for args in ["link set lo up", "link add testlan type dummy",
                 "addr add 192.0.2.1/24 dev testlan", "link set testlan up"]:
        sp.run(["ip"] + args.split(), check=True)
    with tempfile.TemporaryDirectory() as root, HTTPServer(("192.0.2.1", 0), Controller) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            for version in ["24", "25"]:
                test(prepare(Path(root), version, audit), Path(root), server, audit / "core")
                print("OpenWrt", version, "check_proxy controls passed")
        finally:
            server.shutdown()


if __name__ == '__main__':
    main()
