import errno
import select
import socket
import subprocess
import sys
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from relay_lab import SERVER, enter_namespace, require, run_in_namespace


def wait_until(predicate, seconds):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.02)
    raise TimeoutError("conntrack state did not arrive")


def run_lab(parent_fd, mode, version):
    enter_namespace(parent_fd)
    import maintenance_drain

    family = socket.AF_INET if version == "4" else socket.AF_INET6
    host = "127.0.0.1" if version == "4" else "::1"
    Path("/proc/sys/net/ipv4/tcp_syncookies").write_text("2")
    if mode == "expire":
        Path("/proc/sys/net/netfilter/nf_conntrack_tcp_timeout_syn_recv").write_text(
            "1"
        )
    subprocess.run(["nft", "-f", str(SERVER / "nftables.conf")], check=True)
    subprocess.run(
        [
            "tc",
            "qdisc",
            "add",
            "dev",
            "lo",
            "root",
            "netem",
            "delay",
            "1500ms" if mode == "expire" else "500ms",
        ],
        check=True,
    )

    def state():
        return subprocess.run(
            [
                "conntrack",
                "-L",
                "-f",
                "ipv4" if version == "4" else "ipv6",
                "-p",
                "tcp",
                "--dport",
                "443",
            ],
            capture_output=True,
            text=True,
            check=True,
        ).stdout

    with socket.socket(family) as listener, socket.socket(family) as client:
        if family == socket.AF_INET6:
            listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        listener.bind((host, 443))
        listener.listen(16)
        listener.settimeout(7)
        client.setblocking(False)
        assert client.connect_ex((host, 443)) in (0, errno.EINPROGRESS)
        wait_until(lambda: "SYN_RECV" in state(), 5)
        assert not maintenance_drain.active_conntrack({443})
        half_open = subprocess.run(
            [
                "ss",
                "-H",
                "-n",
                "-t",
                "-4" if version == "4" else "-6",
                "state",
                "syn-recv",
                "( sport = :443 )",
            ],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        assert not half_open.strip()
        subprocess.run(
            ["nft", "-f", str(SERVER / "maintenance-firewall.nft")], check=True
        )
        if mode == "expire":
            wait_until(lambda: "SYN_RECV" not in state(), 4)
            assert not maintenance_drain.active_conntrack({443})
        _, writable, _ = select.select([], [client], [], 8)
        assert writable and client.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR) == 0
        client.setblocking(True)
        client.settimeout(8)
        if mode == "keep":
            wait_until(lambda: "ESTABLISHED" in state(), 4)
            assert maintenance_drain.active_conntrack({443})
            accepted, _ = listener.accept()
            with accepted:
                accepted.settimeout(4)
                client.sendall(b"test")
                assert accepted.recv(4) == b"test"
            print(f"IPv{version}: cookie handshake remains tracked and completes")
        else:
            try:
                client.sendall(b"test")
                client.recv(1)
            except (ConnectionResetError, BrokenPipeError):
                pass
            else:
                raise AssertionError("the expired handshake was not reset")
            try:
                accepted, _ = listener.accept()
            except TimeoutError:
                pass
            else:
                accepted.close()
                raise AssertionError("the expired handshake was accepted")
            print(f"IPv{version}: expired cookie handshake was reset")


class RelayConntrackTests(unittest.TestCase):
    def test_cookie_handshakes_are_tracked_and_expiry_is_fenced(self):
        require(self, "ip", "ss", "tc", "nft", "conntrack", namespace=True)
        with ThreadPoolExecutor() as pool:
            for lab in [
                pool.submit(run_in_namespace, self, __file__, mode, version)
                for mode in ("keep", "expire")
                for version in ("4", "6")
            ]:
                lab.result()


if __name__ == "__main__":
    run_lab(int(sys.argv[1]), *sys.argv[2:])
