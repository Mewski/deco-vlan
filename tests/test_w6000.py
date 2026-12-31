"""The watcher on a Deco W6000, firmware 1.6.12: kernel 4.4 and a Realtek switch.

The hyctl output is captured from real units. swconfig and ebtables are small stand-ins that
keep their state in files.
"""

import pytest
from test_payload import run  # noqa: F401, a fixture

SWCONFIG = r"""#!/bin/sh
# swconfig list | dev D vlan V get ports | dev D vlan V set ports P | dev D port N get|set pvid
D=$(dirname "$0")/sw; mkdir -p "$D"
[ -e "$D/v2" ] || { echo "0 6t" >"$D/v2"; echo "1 6t" >"$D/v3"; echo 2 >"$D/p0"; echo 1 >"$D/p6"; }
[ "$1" = list ] && { echo "Found: switch0 - QCA MP"; echo "Found: switch1 - RTL8367SC"; exit; }
[ "$2" = switch1 ] || exit 1
case $3:$5 in
    vlan:get) cat "$D/v$4" 2>/dev/null; echo ;;
    vlan:set) [ -e "$D/refuse" ] && exit 1
        echo "$7" >"$D/v$4"; for p in $7; do echo "$4" >"$D/p${p%t}"; done ;;
    port:get) cat "$D/p$4" ;;
    port:set) echo "$7" >"$D/p$4" ;;
esac
"""

EBTABLES = r"""#!/bin/sh
D=$(dirname "$0")/eb; mkdir -p "$D"; touch "$D/FORWARD"
[ -e "$D/broken" ] && exit 1
c=$2 op=$1; shift 2
case $op in
    -N) [ -e "$D/$c" ] && exit 1; : >"$D/$c"; echo ACCEPT >"$D/$c.policy" ;;
    -P) [ -e "$D/$c" ] || exit 1; echo "$1" >"$D/$c.policy" ;;
    -F) : >"$D/$c" ;;
    -X) rm "$D/$c" "$D/$c.policy" ;;
    -A|-I) echo "$*" >>"$D/$c" ;;
    -D) grep -qxF -e "$*" "$D/$c" || exit 1; grep -vxF -e "$*" "$D/$c" >"$D/t"; mv "$D/t" "$D/$c" ;;
    -L) [ -e "$D/$c" ] || exit 1
        n=$(grep -c . "$D/$c") p=$(cat "$D/$c.policy" 2>/dev/null)
        echo "Bridge chain: $c, entries: $n, policy: $p"
        cat "$D/$c" ;;
esac
"""


@pytest.fixture
def unit(run, tmp_path):  # noqa: F811
    for name, text in (
        ("swconfig", SWCONFIG),
        ("ebtables", EBTABLES),
        ("ssdk_sh", "#!/bin/sh\necho ' SSDK Init OK!'; echo 'This request is not support'\n"),
        ("insmod", "#!/bin/sh\n"),
        ("logger", "#!/bin/sh\n"),
    ):
        (tmp_path / name).write_text(text)
        (tmp_path / name).chmod(0o755)
    (tmp_path / "gw").write_text("02:00:00:AA:BB:01\n")
    return run


def test_main_unit(unit):
    out = unit('sort_backhaul; echo "$uplink|$children"', hyctl="hyctl-show-w6000-main.txt")
    assert out == "| ath02 ath12"


def test_satellite(unit):
    out = unit('sort_backhaul; echo "$uplink|$children"', hyctl="hyctl-show-w6000-satellite.txt")
    assert out == "ath13| ath02 ath12"


def test_switch_vlan_is_added_and_removed_and_the_lan_stays(unit):
    code = """
        VID=70; switch_vlan eth1.2 || echo failed
        echo "$(sw_ports switch1 70)|$(sw_ports switch1 2)|$(swconfig dev switch1 port 0 get pvid)"
        switch_vlan ath13; echo "[$(sw_ports switch1 70)]$(sw_ports switch1 2)"
    """
    assert unit(code).splitlines() == ["0t 6t|0 6t|2", "[]0 6t"]


def test_vlan_of_the_firmware_is_not_touched(unit):
    code = "VID=3; switch_vlan eth1.2 || echo refused; sw_ports switch1 3"
    assert unit(code).splitlines() == ["refused", "1 6t"]


def test_switch_that_refuses_is_noticed(unit):
    code = 'swconfig list >/dev/null; touch "$(dirname "$(command -v swconfig)")/sw/refuse"'
    assert unit(f"{code}; VID=70; switch_vlan eth1.2 || echo refused") == "refused"


WALL = """
ROUTER={gw} BR=br-guest VID=80
cat() {{ case $1 in */port_no) echo 0x3 ;; *) command cat "$@" ;; esac; }}
brctl() {{ printf '  {port}\\t02:00:00:aa:bb:01\\tno\\t   0.11\\n'; }}
wall_up || echo failed
"""
SHOW = 'ebtables -L FORWARD | tail -n +2; ebtables -L "$CHAIN"'


@pytest.mark.parametrize(("port", "source"), [(3, " -s 02:00:00:aa:bb:01"), (5, "")])
def test_guests_reach_only_the_uplink(unit, tmp_path, port, source):
    code = WALL.format(gw=tmp_path / "gw", port=port) + "wall eth1.80; wall_up; wall eth1.80\n"
    assert unit(code + SHOW).splitlines() == [
        "--logical-in br-guest -j deco_vlan_guest",
        "Bridge chain: deco_vlan_guest, entries: 2, policy: DROP",
        "-o eth1.80 -j ACCEPT",
        f"-i eth1.80{source} -j ACCEPT",
    ]


def test_chain_follows_the_uplink_and_goes_away(unit, tmp_path):
    code = WALL.format(gw=tmp_path / "gw", port=3)
    code += 'wall ath13.80; wall ath03.80; ebtables -L "$CHAIN" | grep -c ath13; '
    code += (
        'wall_down; ebtables -L "$CHAIN" || echo gone; ebtables -L FORWARD | grep -c br-guest; :'
    )
    assert unit(code).splitlines() == ["0", "gone", "0"]


def test_guests_stay_in_the_lan_when_they_cannot_be_kept_apart(unit, tmp_path):
    (tmp_path / "eb").mkdir()
    (tmp_path / "eb" / "broken").touch()
    code = """
        NETWORKS=guest GUEST_VLAN=80 GUEST_RADIOS=ath01 MODE=AP ROLE=FAP TICK=5
        legacy() { :; }; links() { uplink=eth1.2; }; report() { :; }
        bridge_up() { echo bridge; }; move() { echo move; }; attach() { echo attach; }
        ensure
    """
    assert unit(code) == ""


def test_one_pass_builds_the_guest_network_behind_the_chain(unit, tmp_path):
    code = (
        WALL.format(gw=tmp_path / "gw", port=3)
        + """
        WALL='' NETWORKS=guest GUEST_VLAN=80 GUEST_RADIOS=ath01 MODE=AP ROLE=FAP TICK=5
        legacy() { :; }; links() { uplink=eth1.2 children=' ath02 ath12'; }; report() { :; }
        bridge_up() { :; }; prune() { :; }; isolate() { :; }
        move() { echo "move $WALL $*"; }; attach() { echo "attach $1"; }
        ensure; echo "$WALL"; sw_ports switch1 80
    """
    )
    assert unit(code).splitlines() == [
        "move ready ath01 br-lan br-guest",
        "attach eth1.2",
        "attach ath02",
        "attach ath12",
        "eth1.80 02:00:00:aa:bb:01",
        "0t 6t",
    ]
