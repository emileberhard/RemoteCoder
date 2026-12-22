import os
import shutil
import subprocess
import sys
from pathlib import Path

from hang_guard import HANG_SECONDS

SERVER = Path(__file__).resolve().parents[2] / "relay/server"


def require(test, *needs, namespace=False):
    missing = [need for need in needs if not (shutil.which(need) or Path(need).is_file())]
    if sys.platform != "linux":
        missing = ["Linux"]
    elif namespace and subprocess.run(["unshare", "-Urn", "true"], capture_output=True, check=False).returncode:
        missing.append("user network namespaces")
    if missing:
        message = f"The relay lab needs {', '.join(missing)}"
        if os.environ.get("RC_RELAY_REQUIRE_LAB") == "1":
            test.fail(message)
        test.skipTest(message)


def run_in_namespace(test, script, *arguments):
    parent = os.open("/proc/self/ns/net", os.O_RDONLY)
    try:
        result = subprocess.run(
            ["unshare", "-Urn", sys.executable, script, str(parent), *arguments],
            pass_fds=(parent,), capture_output=True, text=True, timeout=HANG_SECONDS, check=False,
        )
    finally:
        os.close(parent)
    test.assertEqual(result.returncode, 0, result.stdout + result.stderr)


def enter_namespace(parent):
    if os.path.samestat(os.fstat(parent), os.stat("/proc/self/ns/net")):
        raise RuntimeError("the relay lab requires a separate network namespace")
    subprocess.run(["ip", "link", "set", "lo", "up"], check=True)
    sys.path.insert(0, str(SERVER))
