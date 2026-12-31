"""The units of one Deco mesh: finding them, reading their state, installing and uninstalling."""

import json
import re
import time
from collections.abc import Callable, Iterable
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, replace
from importlib import resources
from typing import Any

from . import __version__
from .device import Deco, DecoError

INSTALL_DIR = "/tp_data/user_data/deco-vlan"
STAGE_DIR = "/tmp/deco-vlan-stage"
STATUS_FILE = "/tmp/deco-vlan.status"
TRIAL_DIR = "/tmp/deco-vlan-trial"
# Release only configured networks and retain the trial files on failure.
STOP_TRIAL = (
    f"cd {TRIAL_DIR} || exit 1; "
    "set --; "
    "grep -q '^IOT_VLAN=[0-9]' config && set -- iot; "
    'grep -q "^GUEST_VLAN=[0-9]" config && set -- "$@" guest; '
    f'[ "$#" -gt 0 ] && sh {TRIAL_DIR}/deco-vlan.sh release "$@" && '
    f"cd / && rm -rf {TRIAL_DIR} {STATUS_FILE}"
)
MESH_LIST = "/tmp/sync-server/mesh_dev_list"

# The watcher rewrites its status file at least every 30 s and stamps it with the unit's uptime.
# A stamp older than this, in seconds, means the watcher is no longer running.
STALE = 45

# (model, hardware version) -> firmware versions this has been run on.
TESTED = {("BE63", "2"): ["1.3.5 Build 26071712 Rel. 18941"]}

Connect = Callable[[str], Deco]
Step = Callable[[str], None]


@dataclass(frozen=True)
class Network:
    """One network the watcher manages on a unit: `iot` or `guest`."""

    name: str
    vlan: int
    isolated: bool = False
    uplink: str = ""
    radios: tuple[str, ...] = ()
    members: tuple[str, ...] = ()

    @property
    def connected(self) -> bool:
        """The bridge has a path upstream."""
        device = self.uplink.partition(".")[0]  # "eth0.1" is port 1 of the switch behind eth0
        return f"{device}.{self.vlan}" in self.members


@dataclass(frozen=True)
class Status:
    """What the watcher on a unit reports about itself."""

    installed: bool = False
    alive: bool = False
    trial: bool = False  # runs from RAM, not installed
    state: str = ""
    version: str = ""
    uplink: str = ""
    networks: tuple[Network, ...] = ()

    @classmethod
    def parse(cls, text: str, uptime: float) -> "Status":
        """Read the watcher's status file: a line about itself, then a line per network."""
        head, *rest = [_fields(line) for line in text.splitlines()] or [{}]
        uplink = head.get("uplink", "")
        return cls(
            installed=True,
            alive="uptime" in head and uptime - float(head["uptime"]) < STALE,
            state=head.get("state", ""),
            version=head.get("version", ""),
            uplink=uplink,
            networks=tuple(
                Network(
                    name=fields["network"],
                    vlan=int(fields["vlan"]),
                    isolated=fields.get("isolated") == "1",
                    uplink=uplink,
                    radios=_names(fields.get("radios", "")),
                    members=_names(fields.get("members", "")),
                )
                for fields in rest
            ),
        )

    @property
    def ready(self) -> bool:
        """Every network has a path upstream."""
        active = self.alive and self.state == "active"
        return active and all(network.connected for network in self.networks)

    def network(self, name: str) -> Network | None:
        return next((network for network in self.networks if network.name == name), None)


def _fields(line: str) -> dict[str, str]:
    return dict(field.split("=", 1) for field in line.split() if "=" in field)


def _names(text: str) -> tuple[str, ...]:
    return tuple(filter(None, text.split(",")))


@dataclass
class Unit:
    """One Deco of the mesh, with what the mesh says about it."""

    deco: Deco
    main: bool
    level: int  # hops to the main unit
    model: str
    hardware: str
    firmware: str
    wired_backhaul: bool

    @classmethod
    def of(cls, deco: Deco, info: dict[str, Any]) -> "Unit":
        """Build a unit from its entry in the mesh device list."""
        work_mode = json.loads(deco.read_text("/tmp/work_mode") or "{}")
        return cls(
            deco=deco,
            main=info.get("role") == "AP",
            level=work_mode.get("level", 0),
            model=info.get("device_model", "?"),
            hardware=str(info.get("hw_ver", "?")),
            firmware=info.get("fw_version", "?"),
            wired_backhaul=bool(info.get("eth_backhual")),  # the firmware's spelling
        )

    @property
    def ip(self) -> str:
        return self.deco.host

    @property
    def tested(self) -> bool:
        return self.firmware in TESTED.get((self.model, self.hardware), [])

    def status(self) -> Status:
        """State of the watcher on this unit, from the file it publishes."""
        trial = not self.deco.exists(f"{INSTALL_DIR}/deco-vlan.sh")
        if trial and not self.deco.exists(f"{TRIAL_DIR}/deco-vlan.sh"):
            return Status()
        uptime = float((self.deco.read_text("/proc/uptime") or "0").split()[0])
        return replace(Status.parse(self.deco.read_text(STATUS_FILE) or "", uptime), trial=trial)


@dataclass(frozen=True)
class Problem:
    """A reason not to install on a unit. Only the ones that are not fatal can be forced."""

    unit: Unit
    text: str
    fatal: bool


def discover(host: str, connect: Connect, only: Iterable[str] = ()) -> list[Unit]:
    """Connect to every unit of the mesh that `host` belongs to; the main unit comes first.

    Every unit keeps the list of all mesh members, so any one of them will do as `host`.
    """
    only = set(only)
    first = connect(host)
    listing = first.read_text(MESH_LIST)
    if not listing:
        raise DecoError(f"{host}: no mesh device list; has this Deco finished starting?")
    members = [
        info
        for info in json.loads(listing).values()
        if info.get("ip") and (not only or info["ip"] in only)
    ]

    def unit(info: dict[str, Any]) -> Unit:
        return Unit.of(first if info["ip"] == host else connect(info["ip"]), info)

    # The first connection has shown that the password is right, so the rest can go in parallel
    # without risking a row of rejected logins.
    with ThreadPoolExecutor(max(len(members), 1)) as pool:
        units = list(pool.map(unit, members))
    if not any(unit.deco is first for unit in units):
        first.close()
    return sorted(units, key=lambda unit: (not unit.main, unit.level, unit.ip))


def problems(units: Iterable[Unit]) -> list[Problem]:
    """Check every unit against what the watcher needs and what has been tested."""
    found = []
    for unit in units:
        mode = re.search(r"option mode '(\w+)'", unit.deco.read_text("/etc/config/sysmode") or "")
        if not mode or mode.group(1) != "AP":
            found.append(Problem(unit, "not in access point mode", fatal=True))
        if not unit.tested:
            text = f"{unit.model} v{unit.hardware} with firmware {unit.firmware} is untested"
            found.append(Problem(unit, text, fatal=False))
    return found


def install(
    units: list[Unit], iot: int | None, guest: int | None, step: Step = lambda _: None
) -> None:
    """Install on every unit and wait for each watcher to find its uplink.

    `iot` and `guest` are the VLAN IDs; a network without one is left in the LAN. The main unit
    goes first, then the satellites outwards, so that the path upstream exists when a
    satellite's radios are moved.
    """
    payload = resources.files("deco_vlan") / "payload"
    files = {
        "deco-vlan.sh": (payload / "deco-vlan.sh").read_text(),
        "boot.sh": (payload / "boot.sh").read_text(),
        "config": f"IOT_VLAN={iot or ''}\nGUEST_VLAN={guest or ''}\nVERSION={__version__}\n",
    }
    step("Starting a command runner on each unit")
    _start_runners(units)
    for unit in units:
        step(f"Installing on {unit.ip}")
        if unit.deco.exists(f"{TRIAL_DIR}/deco-vlan.sh"):
            _run(unit, STOP_TRIAL)
        _run(unit, f"rm -rf {STAGE_DIR}; mkdir -p {STAGE_DIR}")
        for name, text in files.items():
            unit.deco.write(f"{STAGE_DIR}/{name}", text)
        _run(unit, f"sh {STAGE_DIR}/deco-vlan.sh install; rc=$?; rm -rf {STAGE_DIR}; exit $rc")
    for unit in units:
        step(f"Waiting for {unit.ip}")
        _wait_ready(unit)
        unit.deco.stop_runner()


def start_trial(unit: Unit, iot: int | None, guest: int | None, step: Step = lambda _: None) -> str:
    """Run the watcher on one unit from RAM, so that a reboot ends it. Returns a report."""
    if unit.deco.exists(f"{INSTALL_DIR}/deco-vlan.sh"):
        raise DecoError(f"{unit.ip}: deco-vlan is installed here, uninstall it first")
    step(f"Starting a command runner on {unit.ip}")
    unit.deco.start_runner()
    try:
        if unit.deco.exists(f"{TRIAL_DIR}/deco-vlan.sh"):
            _run(unit, STOP_TRIAL)
        step(f"Starting the trial on {unit.ip}")
        _run(unit, f"mkdir -p {TRIAL_DIR}")
        script = resources.files("deco_vlan") / "payload" / "deco-vlan.sh"
        config = f"IOT_VLAN={iot or ''}\nGUEST_VLAN={guest or ''}\nVERSION={__version__}\n"
        unit.deco.write(f"{TRIAL_DIR}/deco-vlan.sh", script.read_text())
        unit.deco.write(f"{TRIAL_DIR}/config", config)
        _run(unit, f"sh {TRIAL_DIR}/deco-vlan.sh boot")
        step("Waiting for the watcher")
        _wait_ready(unit)
        _, output = unit.deco.run(f"cat {STATUS_FILE}; logread | grep deco-vlan: | tail -n 20", 60)
        return output
    finally:
        unit.deco.stop_runner()


def stop_trial(unit: Unit, step: Step = lambda _: None) -> None:
    """Undo a trial without a reboot."""
    if not unit.deco.exists(f"{TRIAL_DIR}/deco-vlan.sh"):
        raise DecoError(f"{unit.ip}: no trial is running")
    step(f"Starting a command runner on {unit.ip}")
    unit.deco.start_runner()
    try:
        step(f"Undoing the trial on {unit.ip}")
        _run(unit, STOP_TRIAL)
    finally:
        unit.deco.stop_runner()


def uninstall(units: list[Unit], step: Step = lambda _: None) -> list[Unit]:
    """Uninstall from every unit, outermost first. Returns the units it was removed from."""
    step("Starting a command runner on each unit")
    _start_runners(units)
    removed = []
    for unit in reversed(units):
        if unit.deco.exists(f"{TRIAL_DIR}/deco-vlan.sh"):
            step(f"Undoing the trial on {unit.ip}")
            _run(unit, STOP_TRIAL)
            removed.append(unit)
        elif unit.deco.exists(f"{INSTALL_DIR}/deco-vlan.sh"):
            step(f"Uninstalling from {unit.ip}")
            _run(unit, f"sh {INSTALL_DIR}/deco-vlan.sh uninstall")
            removed.append(unit)
        unit.deco.stop_runner()
    return removed


def _start_runners(units: list[Unit]) -> None:
    with ThreadPoolExecutor(len(units)) as pool:
        list(pool.map(lambda unit: unit.deco.start_runner(), units))


def _run(unit: Unit, script: str) -> None:
    code, output = unit.deco.run(script, timeout=120)
    if code != 0:
        raise DecoError(f"{unit.ip}: `{script}` failed: {output.strip() or f'exit {code}'}")


def _wait_ready(unit: Unit, seconds: float = 40) -> None:
    deadline = time.monotonic() + seconds
    while not unit.status().ready and time.monotonic() < deadline:
        time.sleep(2)
