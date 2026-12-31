"""Find candidate mesh entry points using local names, without router access."""

import socket
from concurrent.futures import ThreadPoolExecutor
from ipaddress import IPv4Address
from pathlib import Path

NAMES = ("deco-w6000", "deco-be63", "deco", "tplinkdeco")
SUFFIXES = ("", ".lan", ".local", ".home.arpa")


def _resolve(name: str) -> list[str]:
    try:
        return socket.gethostbyname_ex(name)[2]
    except OSError:
        return []


def _neighbor(address: str) -> list[str]:
    try:
        label = socket.gethostbyaddr(address)[0].lower().split(".")[0]
    except OSError:
        return []
    return [address] if label.startswith(("deco-", "tplinkdeco")) or label == "deco" else []


def _neighbors() -> list[str]:
    try:
        lines = Path("/proc/net/arp").read_text().splitlines()[1:]
    except OSError:
        return []
    return [line.split()[0] for line in lines if line.strip()]


def candidates() -> list[str]:
    names = [name + suffix for name in NAMES for suffix in SUFFIXES]
    with ThreadPoolExecutor(max_workers=12) as pool:
        answers = list(pool.map(_resolve, names))
        answers.extend(pool.map(_neighbor, _neighbors()))
    addresses = {IPv4Address(ip) for answer in answers for ip in answer}
    return [str(ip) for ip in sorted(addresses) if ip.is_private and not ip.is_loopback]
