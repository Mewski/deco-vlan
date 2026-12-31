"""Exercise a reversible trial without contacting real hardware."""

import subprocess
from unittest.mock import Mock

import pytest

from deco_vlan import mesh
from deco_vlan.device import DecoError


def test_trial_writes_only_to_ram_and_stops():
    deco = Mock(host="192.0.2.1")
    files = {"/proc/uptime": "100 20", mesh.STATUS_FILE: "uptime=100 state=active"}
    deco.exists.side_effect = files.__contains__
    deco.write.side_effect = files.__setitem__
    deco.read_text.side_effect = files.get
    deco.run.return_value = 0, "ok"
    unit = mesh.Unit(deco, True, 0, "test", "1", "1", False)
    assert mesh.start_trial(unit, 70, None) == "ok"
    assert unit.status().trial
    assert files[f"{mesh.TRIAL_DIR}/config"].startswith("IOT_VLAN=70\nGUEST_VLAN=\n")
    assert all(call.args[0].startswith(mesh.TRIAL_DIR + "/") for call in deco.write.call_args_list)
    mesh.stop_trial(unit)
    deco.run.assert_called_with(mesh.STOP_TRIAL, timeout=120)
    assert deco.stop_runner.call_count == 2


def test_trial_refuses_permanent_installation():
    unit = Mock()
    unit.deco.exists.return_value = True
    with pytest.raises(DecoError, match="installed"):
        mesh.start_trial(unit, 70, None)
    unit.deco.start_runner.assert_not_called()


@pytest.mark.parametrize("rc", [0, 1])
def test_cleanup_keeps_trial_files_on_release_failure(tmp_path, rc):
    trial = tmp_path / "trial"
    trial.mkdir()
    (trial / "config").write_text("IOT_VLAN=70\nGUEST_VLAN=\n")
    (trial / "deco-vlan.sh").write_text(f'[ "$*" = "release iot" ] || exit 2\nexit {rc}\n')
    command = mesh.STOP_TRIAL.replace(mesh.TRIAL_DIR, str(trial)).replace(
        mesh.STATUS_FILE, str(tmp_path / "status")
    )
    assert subprocess.run(["sh", "-c", command], check=False).returncode == rc
    assert trial.exists() == bool(rc)
