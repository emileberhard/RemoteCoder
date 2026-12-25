import socket
import subprocess
import sys
import time
import unittest

from relay_lab import SERVER, enter_namespace, require, run_in_namespace


def run_lab(parent_fd):
    enter_namespace(parent_fd)
    import maintenance_drain

    maintenance_drain.LEGACY = ("/bin/true", "/bin/true")
    subprocess.run(["nft", "-c", "-f", str(SERVER / "nftables.conf")], check=True)
    subprocess.run(["nft", "-f", str(SERVER / "nftables.conf")], check=True)
    maintenance_drain.tracking_is_configured()
    maintenance_drain.fence_is_absent(time.monotonic() + 5)
    subprocess.run(["nft", "add", "table", "inet", "test_notrack"], check=True)
    subprocess.run(
        [
            "nft",
            "add",
            "chain",
            "inet",
            "test_notrack",
            "prerouting",
            "{",
            "type",
            "filter",
            "hook",
            "prerouting",
            "priority",
            "-300;",
            "}",
        ],
        check=True,
    )
    subprocess.run(
        ["nft", "add", "rule", "inet", "test_notrack", "prerouting", "notrack"],
        check=True,
    )
    try:
        maintenance_drain.tracking_is_configured()
    except RuntimeError:
        pass
    else:
        raise AssertionError("a notrack rule was accepted")
    subprocess.run(["nft", "delete", "table", "inet", "test_notrack"], check=True)
    subprocess.run(["nft", "-c", "-f", str(SERVER / "nftables.conf")], check=True)
    listeners = []
    clients = []
    servers = []
    auxiliary = []
    families = [(socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")]

    def connect(family, host):
        client = socket.socket(family)
        client.settimeout(1)
        try:
            client.connect((host, 443))
        except BaseException:
            client.close()
            raise
        clients.append(client)
        return client

    try:
        for port in (8888, 20001):
            listener = socket.socket()
            listener.bind(("127.0.0.1", port))
            listener.listen(16)
            auxiliary.append(listener)
        for family, host in families:
            listener = socket.socket(family)
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listeners.append(listener)
            listener.settimeout(2)
            if family == socket.AF_INET6:
                listener.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            listener.bind(("0.0.0.0" if family == socket.AF_INET else "::", 443))
            listener.listen(16)
            connect(family, host)
            accepted, _ = listener.accept()
            accepted.settimeout(1)
            servers.append(accepted)
            connect(family, host)

        subprocess.run(
            ["nft", "-f", str(SERVER / "maintenance-firewall.nft")], check=True
        )
        maintenance_drain.fence_is_configured()
        try:
            maintenance_drain.fence_is_absent(time.monotonic() + 5)
        except RuntimeError:
            pass
        else:
            raise AssertionError("a fenced candidate was accepted")
        subprocess.run(
            [
                "nft",
                "add",
                "rule",
                "inet",
                "remote_coder_relay_maintenance",
                "input",
                "counter",
            ],
            check=True,
        )
        try:
            maintenance_drain.fence_is_configured()
        except RuntimeError:
            pass
        else:
            raise AssertionError("an extra firewall rule was accepted")
        subprocess.run(
            ["nft", "-f", str(SERVER / "maintenance-firewall.nft")], check=True
        )
        maintenance_drain.fence_is_configured()
        assert maintenance_drain.listener_queues({443, 8888, 20001})
        subprocess.run(["nft", "-f", str(SERVER / "nftables.conf")], check=True)
        for index, (family, host) in enumerate(families):
            active, queued = clients[index * 2 : index * 2 + 2]
            active.sendall(b"active")
            assert servers[index].recv(6) == b"active"
            servers[index].sendall(b"kept")
            assert active.recv(4) == b"kept"
            queued_server, _ = listeners[index].accept()
            servers.append(queued_server)
            queued.sendall(b"queued")
            assert queued_server.recv(6) == b"queued"
            started = time.monotonic()
            try:
                connect(family, host)
            except ConnectionRefusedError:
                assert time.monotonic() - started < 1
            else:
                raise AssertionError("a new connection was admitted")

        subprocess.run(
            ["nft", "delete", "table", "inet", "remote_coder_relay_maintenance"],
            check=True,
        )
        for family, host in families:
            connect(family, host)
    finally:
        for stream in clients + servers + listeners + auxiliary:
            stream.close()


class RelayMaintenanceFirewallTests(unittest.TestCase):

    def test_fence_preserves_existing_and_queued_connections(self):
        require(self, "ip", "nft", namespace=True)
        run_in_namespace(self, __file__)


if __name__ == "__main__":
    run_lab(int(sys.argv[1]))
