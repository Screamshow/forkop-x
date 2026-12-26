#!/usr/bin/env python3
"""Verify the prerm decision with a private support state and Linux process argv."""

import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
import uuid


KEEP_SESSION = Path(__file__).resolve().parents[2] / "forkop/files/usr/lib/support/keep-session.uc"


def check(session, description, action, executable, arguments, expected, **extra_env):
    env = {**os.environ, "FORKOP_SUPPORT_DIR": str(session)}
    for name in ("FORKOP_OPKG_ROLLBACK", "PKG_UPGRADE"):
        env.pop(name, None)
    env.update(extra_env)

    # Give a waiting shell the package manager's argv prefix so /proc has
    # real NUL-separated arguments. This fixture never launches opkg.
    command = [executable, "-c", "read -r unused || :", "fixture", *arguments]
    with subprocess.Popen(command, executable="/bin/sh", stdin=subprocess.PIPE) as manager:
        try:
            result = subprocess.run(
                ["ucode", str(KEEP_SESSION), action, str(manager.pid)],
                env=env,
                timeout=10,
                check=False,
            )
        finally:
            manager.stdin.close()
    if result.returncode != expected:
        raise AssertionError(f"{description}: expected {expected}, got {result.returncode}")


def main():
    with tempfile.TemporaryDirectory(prefix="forkop-support-") as directory:
        session = Path(directory)
        sid = str(uuid.uuid4())
        now = int(time.clock_gettime(time.CLOCK_BOOTTIME))
        status = {
            "schema": 2,
            "operation": "start",
            "phase": "connected",
            "session_id": sid,
            "deadline": now + 90,
        }
        (session / "lock").mkdir()
        (session / "operation").write_text("start\n")
        (session / "lite-session").write_text(sid + "\n")
        (session / "status.json").write_text(json.dumps(status))
        (session / "health.uc").touch()
        (session / "ssh-access.uc").touch()
        force = ["install", "--force-overwrite", "--force-reinstall", "--force-downgrade", "/tmp/forkop.ipk"]
        rollback = {"FORKOP_OPKG_ROLLBACK": "1"}
        opkg = "/bin/opkg"

        with socket.socket(socket.AF_UNIX) as daemon_socket:
            daemon_socket.bind(str(session / "socket"))
            daemon_socket.listen(1)
            check(session, "normal upgrade", "upgrade", opkg, ["upgrade", "forkop"], 0)
            check(session, "opkg omits action for install", "", opkg, ["install", "/tmp/forkop.ipk"], 0)
            check(session, "automatic downgrade", "remove", opkg, force, 0, **rollback)
            check(session, "opkg-cl alias", "remove", "/bin/opkg-cl", force, 0, **rollback)
            check(session, "forced install without a rollback flag", "remove", opkg, force, 1)
            check(session, "explicit uninstall", "remove", opkg, ["remove", "forkop"], 1)
            check(session, "flag leaked into uninstall", "remove", opkg, ["remove", "forkop"], 1, **rollback)
            check(session, "uninstall without action", "", opkg, ["remove", "forkop"], 1, PKG_UPGRADE="1")
            check(session, "ordinary install", "remove", opkg, ["install", "/tmp/forkop.ipk"], 1, **rollback)
            check(session, "unrelated executable", "remove", "/tmp/other", force, 1, **rollback)

            (session / "cancelled").touch()
            check(session, "cancelled session during rollback", "remove", opkg, force, 1, **rollback)
            (session / "cancelled").unlink()
            status["deadline"] = now - 1
            (session / "status.json").write_text(json.dumps(status))
            check(session, "expired session during rollback", "remove", opkg, force, 1, **rollback)
            status["deadline"] = now + 90
            (session / "status.json").write_text(json.dumps(status))
            (session / "lite-session").write_text(str(uuid.uuid4()))
            check(session, "unowned session during rollback", "remove", opkg, force, 1, **rollback)

    print("Support prerm keeps only active Lite sessions during opkg replacement")


if __name__ == "__main__":
    main()
