"""Offline tests for the standalone setup workflow."""

from unittest.mock import Mock

import pytest
from typer.testing import CliRunner

from deco_vlan import cli, lan, mesh


def test_discovery(monkeypatch):
    monkeypatch.setattr(lan, "_neighbors", lambda: ["192.168.1.3", "192.168.1.4"])
    monkeypatch.setattr(
        lan.socket, "gethostbyaddr", lambda ip: ("deco-be63.lan" if ip.endswith("3") else "pc",)
    )
    monkeypatch.setattr(
        lan.socket, "gethostbyname_ex", lambda _: ("", [], ["192.168.1.2", "127.0.0.1"])
    )
    assert lan.candidates() == ["192.168.1.2", "192.168.1.3"]


def active():
    return mesh.Status(
        installed=True,
        alive=True,
        state="active",
        networks=tuple(
            mesh.Network(
                name, vid, uplink="eth1.3", radios=(radio,), members=(radio, f"eth1.{vid}")
            )
            for name, vid, radio in [("iot", 100, "ath08"), ("guest", 200, "ath01")]
        ),
    )


@pytest.fixture
def setup_mesh(monkeypatch):
    units = []
    model, hw = next(iter(mesh.TESTED))
    for i in range(2):
        deco = Mock(host=f"192.168.1.{i + 2}")
        deco.read_text.return_value = "option mode 'AP'"
        deco.exists.return_value = False
        units.append(mesh.Unit(deco, i == 0, i, model, hw, mesh.TESTED[model, hw][0], False))
    monkeypatch.setattr(cli, "discover", lambda *_: units)
    monkeypatch.setattr(lan, "candidates", lambda: [units[0].ip])
    monkeypatch.setattr(mesh, "install", Mock())
    return units


def test_setup_discovers_and_previews(setup_mesh):
    result = CliRunner().invoke(cli.app, ["setup", "--dry-run"], input="\n")
    assert result.exit_code == 0, result.output
    assert "IoT 100, Guest 200" in result.output
    mesh.install.assert_not_called()


def test_setup_only_changes_pending_units(setup_mesh):
    setup_mesh[0].status = Mock(return_value=active())
    setup_mesh[1].status = Mock(return_value=mesh.Status())

    def apply(units, iot, guest, step):
        assert units == setup_mesh[1:]
        assert (iot, guest) == (100, 200)
        units[0].status.return_value = active()

    mesh.install.side_effect = apply
    for _ in range(2):
        result = CliRunner().invoke(cli.app, ["setup", "--host", setup_mesh[0].ip], input="y\n")
        assert result.exit_code == 0, result.output
    mesh.install.assert_called_once()


def test_unknown_firmware_stops_setup(setup_mesh):
    setup_mesh[0].firmware = "unknown"
    result = CliRunner().invoke(cli.app, ["setup", "--host", setup_mesh[0].ip])
    assert result.exit_code == 1
    mesh.install.assert_not_called()
