#!/bin/sh
# shellcheck shell=dash
#
# deco-vlan: carry a Deco's IoT and guest Wi-Fi networks on their own 802.1Q VLANs in access
# point mode.
#
# Runs on the Deco as root. One copy runs on every unit of the mesh and keeps this true for each
# network it has been given a VLAN ID for:
#
#   - a bridge (br-iot, br-guest) exists next to the stock LAN bridge (br-lan);
#   - every radio of that network is a member of its bridge instead of br-lan;
#   - the bridge reaches the rest of the mesh over the backhaul radios, tagged with the VLAN ID,
#     the same way the stock firmware carries the LAN tagged with VLAN 1;
#   - a unit on a cable, which the main unit always is, reaches the wired network through that
#     Ethernet port, tagged;
#   - guests can reach the router and nothing else, unless the Deco app allows them local access.
#
# The stock firmware undoes parts of this whenever it reloads Wi-Fi or the network, so the
# script runs as a watcher and repairs the state once a second. Nothing here writes to flash
# except "install" and "uninstall".
#
# usage: deco-vlan.sh install | uninstall | boot | watch | stop | release [network...]

SELF_DIR=$(cd "$(dirname "$0")" && pwd)
INSTALL_DIR=/tp_data/user_data/deco-vlan
PIDFILE=/var/run/deco-vlan.pid
STATUS=/tmp/deco-vlan.status
WORK_MODE=/tmp/work_mode
ROUTER=/proc/hyfi_filter/gw_mac
LAN=br-lan
CHAIN=deco_vlan_guest
NETWORKS='iot guest'

# The configuration: a VLAN ID per network, empty for a network that is left alone.
IOT_VLAN='' GUEST_VLAN='' VERSION=unknown
# shellcheck source=/dev/null
[ -r "$SELF_DIR/config" ] && . "$SELF_DIR/config"

# What the watcher knows about the unit, looked up now and then.
TICK=0 ROLE='' MODE='' CABLE='' LAST=''
IOT_RADIOS='' GUEST_RADIOS='' GUEST_ISOLATE=1
# State of the ebtables chain for guests: empty, "ready", or what it was last filled with.
WALL='' WALL_FAILED=''

# The links to the rest of the mesh. A link is a backhaul radio, e.g. "ath23", or an Ethernet
# port, e.g. "eth0.1". The stock firmware gives every Ethernet port its own VLAN towards the CPU,
# so the suffix is the number of the physical port.
children='' uplink=''

# The network the functions below work on, chosen with use().
BR='' VID='' RADIOS='' ISOLATE=0

log() { logger -t deco-vlan "$*"; }
exists() { [ -e "/sys/class/net/$1" ]; }
in_bridge() { [ -e "/sys/class/net/$1/brif/$2" ]; }
is_up() { [ $(($(cat "/sys/class/net/$1/flags") & 1)) = 1 ]; }

# ---------------------------------------------------------------------------- facts

# FAP is the main unit, RE a satellite. Empty until the mesh software has started.
role() { sed -n 's/.*"work_mode":"\([A-Z]*\)".*/\1/p' "$WORK_MODE" 2>/dev/null; }

# Names of the radios the firmware has configured for the given kinds of network, switched on or
# not. A radio shares its name with its section in the wireless configuration.
radios() {
    local kind
    for kind in "$@"; do
        uci -q show wireless | sed -n "s/^wireless\.\([^.]*\)\.type='$kind'$/\1/p"
    done | tr '\n' ' '
}

# Look up what changes rarely.
refresh() {
    ROLE=$(role)
    MODE=$(uci -q get sysmode.sysmode.mode)
    IOT_RADIOS=$(radios iot)
    GUEST_RADIOS=$(radios guest owe_guest)
    # "Allow Local Access" in the Deco app. Guests are kept apart unless it is switched on.
    GUEST_ISOLATE=1
    [ "$(uci -q get wifi.guest.host_isolation)" = 0 ] && GUEST_ISOLATE=0
}

# Make one network the subject of the functions below. $VID is empty if it is not configured.
use() {
    BR=br-$1
    case $1 in
        iot) VID=$IOT_VLAN RADIOS=$IOT_RADIOS ISOLATE=0 ;;
        guest) VID=$GUEST_VLAN RADIOS=$GUEST_RADIOS ISOLATE=$GUEST_ISOLATE ;;
    esac
}

# The backhaul radios as the mesh software sees them, one "<radio> <type> <broadcast>" per radio.
# Some firmware has a column with the band before the type, so the type is found by its value.
backhaul() {
    hyctl show 2>/dev/null | awk '{
        for (i = 1; i <= NF; i++) if ($i ~ /^(ath|eth)[0-9]+\.[0-9]+$/) {
            link = $i
            if (link ~ /^ath/) sub(/\.[0-9]+$/, "", link)
            for (t = i + 1; t <= i + 2; t++)
                if ($t == "relay" || $t == "norelay") { print link, $t, $(t + 2); break }
        }
    }'
}

# Sort the backhaul links into $children and $uplink.
#
# Type "relay" faces children, "norelay" faces the parent. Several parent-facing links can be
# up at once; the mesh software sends broadcasts over exactly one of them, and that one is the
# uplink. An Ethernet port of type "relay" is an ordinary port for wired clients.
sort_backhaul() {
    # shellcheck disable=SC2046
    set -- $(backhaul)
    [ $# -ge 3 ] || return 1
    children='' uplink=''
    while [ $# -ge 3 ]; do
        case $2:$1 in
            relay:ath*) children="$children $1" ;;
            norelay:*) [ "$3" = enable ] && [ -z "$uplink" ] && uplink=$1 ;;
        esac
        shift 3
    done
}

# Tagged or untagged member mask of a VLAN, e.g. "0x20", from the VLAN table of the Ethernet
# switch on standard input. Empty if the VLAN is absent.
switch_members() {
    awk -v v="[vid]:$1" -v k="[$2_member]:" '
        $1 == v { found = 1; next }
        found { for (i = 1; i <= NF; i++) if (index($i, k) == 1) { print substr($i, length(k) + 1); exit } }'
}

# Number of the lowest port set in a member mask.
port_of() {
    local mask=$(($1)) n=0
    [ "$mask" -gt 0 ] || return 1
    while [ $((mask & 1)) = 0 ]; do
        mask=$((mask >> 1))
        n=$((n + 1))
    done
    echo "$n"
}

# The Ethernet port towards the gateway: the LAN bridge port behind which the default gateway
# is, e.g. "eth0.1".
wired_uplink() {
    local gw mac no port
    gw=$(ip route | awk '$1 == "default" { print $3; exit }')
    [ -n "$gw" ] || return 1
    mac=$(awk -v ip="$gw" '$1 == ip { print tolower($4) }' /proc/net/arp)
    [ -n "$mac" ] || return 1
    no=$(brctl showmacs $LAN | awk -v m="$mac" '$2 == m { print $1; exit }')
    [ -n "$no" ] || return 1
    for port in "/sys/class/net/$LAN/brif"/eth*; do
        [ $(($(cat "$port/port_no"))) = "$no" ] && {
            echo "${port##*/}"
            return 0
        }
    done
    return 1
}

# Find $children and $uplink. Fails while the mesh software gives no answer, and leaves both
# as they were.
#
# A unit without a parent-facing link that carries broadcasts is on a cable: the main unit
# always, and a satellite whose mesh software does not list its cable as such a link.
links() {
    local port
    sort_backhaul || return 1
    if [ -n "$uplink" ]; then
        CABLE=''
        return 0
    fi
    # A cable rarely moves to another port: look every 30 s, and until it is found.
    if [ -z "$CABLE" ] || [ $((TICK % 30)) = 1 ]; then
        port=$(wired_uplink) && CABLE=$port
    fi
    uplink=$CABLE
}

# -------------------------------------------------- actions on the network chosen with use()

bridge_up() {
    exists "$BR" && return 0
    brctl addbr "$BR" || return 1
    brctl stp "$BR" off
    brctl setfd "$BR" 0
    # The unit itself takes no address in the network.
    echo 1 >"/proc/sys/net/ipv6/conf/$BR/disable_ipv6"
    ifconfig "$BR" up
    log "created $BR for VLAN $VID"
}

# Put a link into the bridge, tagged with the VLAN ID. The member is "ath23.70" for the radio
# "ath23", and "eth0.70" for the Ethernet port "eth0.1".
attach() {
    local dev=${1%.*} port=${1%.*}.$VID
    exists "$dev" || return 1
    if ! exists "$port"; then
        vconfig add "$dev" "$VID" >/dev/null 2>&1 || return 1
        echo 1 >"/proc/sys/net/ipv6/conf/$port/disable_ipv6"
    fi
    if ! in_bridge "$BR" "$port"; then
        brctl addif "$BR" "$port" || return 1
        log "attached $port"
    fi
    is_up "$port" || ifconfig "$port" up
}

# Take out the tagged members the bridge should not have: an earlier uplink, or one left over
# from another VLAN ID.
prune() {
    local keep=" $1 " path port
    for path in "/sys/class/net/$BR/brif"/*.*; do
        [ -e "$path" ] || continue
        port=${path##*/}
        case $keep in *" $port "*) continue ;; esac
        vconfig rem "$port" >/dev/null 2>&1
        log "detached $port"
    done
}

# Make the clients of a radio reconnect, so that they ask for an address in the network the
# radio now belongs to.
kick() {
    local radio=$1 ctrl sta
    ctrl=/var/run/hostapd-$(uci -q get "wireless.$radio.device")
    for sta in $(hostapd_cli -i "$radio" -p "$ctrl" list_sta 2>/dev/null); do
        hostapd_cli -i "$radio" -p "$ctrl" deauthenticate "$sta" >/dev/null 2>&1
    done
}

# Move a radio from one bridge to the other. A radio that is switched off does not exist.
move() {
    local radio=$1 from=$2 to=$3
    exists "$radio" || return 0
    in_bridge "$to" "$radio" && return 0
    in_bridge "$from" "$radio" && brctl delif "$from" "$radio"
    brctl addif "$to" "$radio" || return 1
    kick "$radio"
    log "moved $radio to $to"
}

# Ports of a VLAN in a switch that is driven with swconfig, e.g. "0 6t".
sw_ports() {
    # The echo trims the output.
    # shellcheck disable=SC2046,SC2005
    echo $(swconfig dev "$1" vlan "$2" get ports 2>/dev/null)
}

# The swconfig switch that has a VLAN, e.g. "switch1".
sw_with() {
    local dev
    for dev in $(swconfig list 2>/dev/null | sed -n 's/^Found: \([^ ]*\) .*/\1/p'); do
        [ -n "$(sw_ports "$dev" "$1")" ] && {
            echo "$dev"
            return 0
        }
    done
    return 1
}

# switch_vlan for a switch that is driven with swconfig, such as the Realtek one in the W6000.
swconfig_vlan() {
    local dev have want='' port pvids='' pair
    case $1 in
        eth*)
            dev=$(sw_with "${1#*.}") || return 1
            for port in $(sw_ports "$dev" "${1#*.}"); do want="$want ${port%t}t"; done
            want=${want# }
            ;;
        *) dev=$(sw_with "$VID") || return 0 ;;
    esac
    have=$(sw_ports "$dev" "$VID")
    [ "$have" = "$want" ] && return 0
    # A VLAN with an untagged port is one of the firmware's own.
    for port in $have; do
        case $port in *t) ;; *)
            log "switch: VLAN $VID is used by the firmware, choose another"
            return 1
            ;;
        esac
    done
    # Some drivers change the VLAN for untagged frames along with the members. The LAN
    # depends on it, so it is put back.
    for port in $want; do
        port=${port%t}
        pvids="$pvids $port:$(swconfig dev "$dev" port "$port" get pvid 2>/dev/null)"
    done
    swconfig dev "$dev" vlan "$VID" set ports "$want" >/dev/null 2>&1
    for pair in $pvids; do
        port=${pair%%:*}
        [ -z "${pair#*:}" ] || [ "$(swconfig dev "$dev" port "$port" get pvid)" = "${pair#*:}" ] ||
            swconfig dev "$dev" port "$port" set pvid "${pair#*:}" >/dev/null 2>&1
    done
    if [ "$(sw_ports "$dev" "$VID")" != "$want" ]; then
        log "switch: $dev did not accept VLAN $VID on ports '$want'"
        return 1
    fi
    log "switch: VLAN $VID on $dev has ports '$want'"
}

# Let the VLAN through the Ethernet switch for the uplink. The switch drops tagged frames whose
# VLAN it does not know. With the uplink on an Ethernet port, the VLAN gets the two members
# that port's own VLAN has, the port and the CPU, both tagged. With the uplink on a radio the
# switch does not need the VLAN.
switch_vlan() {
    local table tagged untagged have want=''
    table=$(ssdk_sh vlan entry show 2>/dev/null)
    case $table in *'[vid]:'*) ;; *)
        swconfig_vlan "$1"
        return
        ;;
    esac
    case $1 in
        eth*)
            tagged=$(echo "$table" | switch_members "${1#*.}" tagged)
            untagged=$(echo "$table" | switch_members "${1#*.}" untagged)
            [ -n "$tagged" ] && [ -n "$untagged" ] || return 1
            want=$(printf '0x%x' $((tagged | untagged)))
            ;;
    esac
    have=$(echo "$table" | switch_members "$VID" tagged)
    [ "$have" = "$want" ] && return 0
    [ -n "$have" ] && ssdk_sh vlan entry del "$VID" >/dev/null 2>&1
    if [ -z "$want" ]; then
        log "switch: VLAN $VID removed"
        return 0
    fi
    ssdk_sh vlan entry create "$VID" >/dev/null 2>&1
    ssdk_sh vlan member add "$VID" "$(port_of "$untagged")" tagged >/dev/null 2>&1
    ssdk_sh vlan member add "$VID" "$(port_of "$tagged")" tagged >/dev/null 2>&1
    log "switch: VLAN $VID tagged on port $(port_of "$untagged") and CPU port $(port_of "$tagged")"
}

# Set the isolation flag on every member. The kernel does not forward between two isolated
# ports, so with every port isolated except the uplink, a client reaches upstream and nothing
# else.
isolate() {
    local up=$1 path want have
    for path in "/sys/class/net/$BR/brif"/*; do
        [ -e "$path/isolated" ] || continue
        want=$ISOLATE
        [ "${path##*/}" = "$up" ] && want=0
        read -r have <"$path/isolated"
        [ "$have" = "$want" ] || echo "$want" >"$path/isolated"
    done
}

# Let an isolated network hear the router and nothing else through its uplink.
#
# The isolation flag keeps the ports of one Deco apart. It cannot keep the guests of two Decos
# apart that are both on a cable. They meet in the switch, and what comes from there enters
# through the uplink, as the router's frames do. So a filter on the uplink drops every frame
# the router did not send. The stock firmware confines its guests to the router as well, and
# keeps the router's MAC address in $ROUTER.
#
# The filter goes in once the router has been heard in this network with that address, so
# that a network whose router has another address keeps working.
guard() {
    local up=$1 mac='' key no
    [ "$ISOLATE" = 1 ] && mac=$(tr 'A-F' 'a-f' 2>/dev/null <$ROUTER)
    key=$(echo "$mac" | tr -d ':')
    [ ${#key} = 12 ] || key=''
    if [ -n "$key" ] && [ "$(tc filter show dev "$up" parent ffff: 2>/dev/null |
        grep -c -e "match ${key%????}/ffffffff at -8" -e "match ${key#????????}0000/ffff0000 at -4")" = 2 ]; then
        return 0
    fi
    tc qdisc del dev "$up" ingress 2>/dev/null && log "$BR hears everything through $up"
    [ -n "$key" ] || return 0
    no=$(($(cat "/sys/class/net/$up/brport/port_no")))
    brctl showmacs "$BR" | awk -v n="$no" -v m="$mac" '$1 == n && $2 == m { heard = 1 } END { exit !heard }' ||
        return 0
    tc qdisc add dev "$up" handle ffff: ingress || return 1
    # The source address is the six bytes that end two bytes before the payload.
    if ! tc filter add dev "$up" parent ffff: prio 1 protocol all u32 \
        match u32 "0x${key%????}" 0xffffffff at -8 match u16 "0x${key#????????}" 0xffff at -4 action ok; then
        tc qdisc del dev "$up" ingress
        return 1
    fi
    tc filter add dev "$up" parent ffff: prio 2 protocol all u32 match u32 0 0 at 0 action drop
    log "$BR hears only the router, $mac, through $up"
}

# Kernels before 4.18 have no isolation flag. There a chain of ebtables rules does the work of
# both isolate() and guard(). True if this is such a kernel.
legacy() {
    local path
    for path in "/sys/class/net/$LAN/brif"/*; do
        [ -e "$path/port_no" ] && [ ! -e "$path/isolated" ] && return 0
    done
    return 1
}

# Put the chain in place. It drops everything until wall() lets the uplink through.
wall_up() {
    if ! ebtables -L FORWARD 2>/dev/null | grep -q -e "-j $CHAIN" ||
        ! ebtables -L $CHAIN 2>/dev/null | grep -q 'policy: DROP'; then
        WALL=''
        insmod ebtables >/dev/null 2>&1
        insmod ebtable_filter >/dev/null 2>&1
        ebtables -D FORWARD --logical-in "$BR" -j $CHAIN 2>/dev/null
        ebtables -N $CHAIN 2>/dev/null
        if ! ebtables -P $CHAIN DROP 2>/dev/null ||
            ! ebtables -I FORWARD --logical-in "$BR" -j $CHAIN 2>/dev/null; then
            [ -n "$WALL_FAILED" ] || log "cannot keep guests apart, leaving them in $LAN"
            WALL_FAILED=1
            return 1
        fi
    fi
    WALL_FAILED=''
    WALL=${WALL:-ready}
}

# Let guests exchange frames with the uplink only, and hear only the router through it once
# the router has been heard there. See guard().
wall() {
    local up=$1 mac key no
    mac=$(tr 'A-F' 'a-f' 2>/dev/null <$ROUTER)
    key="$up $mac"
    if [ "$WALL" != "$key" ]; then
        no=$(($(cat "/sys/class/net/$up/brport/port_no")))
        [ -n "$mac" ] && brctl showmacs "$BR" |
            awk -v n="$no" -v m="$mac" '$1 == n && $2 == m { heard = 1 } END { exit !heard }' ||
            mac='' key="$up "
    fi
    [ "$WALL" = "$key" ] && ebtables -L $CHAIN 2>/dev/null | grep -q 'entries: 2,' && return 0
    WALL=ready
    ebtables -F $CHAIN || return 1
    ebtables -A $CHAIN -o "$up" -j ACCEPT || return 1
    # shellcheck disable=SC2086
    ebtables -A $CHAIN -i "$up" ${mac:+-s $mac} -j ACCEPT || return 1
    WALL=$key
    log "$BR hears ${mac:-everything} through $up"
}

wall_down() {
    WALL=''
    ebtables -L $CHAIN >/dev/null 2>&1 || return 0
    ebtables -D FORWARD --logical-in "$BR" -j $CHAIN 2>/dev/null
    ebtables -F $CHAIN
    ebtables -X $CHAIN
}

# Undo everything for one network. Its radios go back into the LAN bridge.
release() {
    local radio path port
    for radio in $RADIOS; do move "$radio" "$BR" $LAN; done
    if exists "$BR"; then
        for path in "/sys/class/net/$BR/brif"/*; do
            [ -e "$path" ] || continue
            port=${path##*/}
            case $port in
                *.*) vconfig rem "$port" >/dev/null 2>&1 ;;
                *) brctl delif "$BR" "$port" ;;
            esac
        done
        [ "$BR" = br-guest ] && legacy && wall_down
        ifconfig "$BR" down
        brctl delbr "$BR"
        log "removed $BR"
    fi
    [ -n "$VID" ] && switch_vlan ''
}

# ------------------------------------------------------------------------ the watcher

# One pass: bring the unit to the wanted state. Cheap when nothing has changed.
ensure() {
    local network radio link want walled look=0 last=$uplink
    TICK=$((TICK + 1))
    # Every 30 s, and every second while the unit is still starting.
    if [ -z "$ROLE" ] || [ -z "$IOT_RADIOS$GUEST_RADIOS" ] || [ $((TICK % 30)) = 1 ]; then
        refresh
    fi
    if [ "$MODE" != AP ]; then
        # Router mode has its own handling of both networks.
        for network in $NETWORKS; do
            use "$network"
            exists "$BR" && release
        done
        report idle
        return
    fi

    if [ -n "$ROLE" ] && links; then
        # The Ethernet switch and the filter for guests are looked at when the uplink has
        # changed, and every 5 s.
        if [ "$uplink" != "$last" ] || [ $((TICK % 5)) = 1 ]; then look=1; fi
    fi

    for network in $NETWORKS; do
        use "$network"
        if [ -z "$VID" ]; then
            exists "$BR" && release
            continue
        fi
        walled=0
        if [ "$BR" = br-guest ] && legacy; then
            if [ "$ISOLATE" = 1 ]; then
                walled=1
                # Without the chain guests are better off in the LAN, behind the stock filter.
                if { [ $look = 1 ] || [ -z "$WALL" ]; } && ! wall_up; then
                    exists "$BR" && release
                    continue
                fi
            elif [ $look = 1 ]; then
                wall_down
            fi
        fi
        bridge_up || continue
        # Isolation first: the radios leave the LAN even while there is no path upstream.
        for radio in $RADIOS; do move "$radio" $LAN "$BR"; done
        if [ -n "$uplink" ]; then
            # One path upstream at any moment, or two would form a loop: what the bridge
            # should not have goes before the uplink comes.
            want=''
            for link in $children $uplink; do want="$want ${link%.*}.$VID"; done
            prune "$want"
            [ $look = 1 ] && switch_vlan "$uplink"
            attach "$uplink"
        fi
        for link in $children; do attach "$link"; done
        isolate "${uplink:+${uplink%.*}.$VID}"
        if [ $look = 1 ] && [ -n "$uplink" ]; then
            if [ $walled = 1 ]; then
                wall "${uplink%.*}.$VID"
            elif ! legacy; then
                guard "${uplink%.*}.$VID"
            fi
        fi
    done
    report "${ROLE:+active}"
}

# Publish the state in a file the installer can read without running anything: one line about
# the watcher, then one line per configured network.
report() {
    local network radio path list text line
    text="state=${1:-starting} role=$ROLE mode=$MODE uplink=$uplink"
    for network in $NETWORKS; do
        use "$network"
        [ -n "$VID" ] || continue
        text="$text
network=$network vlan=$VID isolated=$ISOLATE"
        list=''
        for radio in $RADIOS; do exists "$radio" && list="$list,$radio"; done
        text="$text radios=${list#,}"
        list=''
        for path in "/sys/class/net/$BR/brif"/*; do [ -e "$path" ] && list="$list,${path##*/}"; done
        text="$text members=${list#,}"
    done
    [ "$text" = "$LAST" ] && [ $((TICK % 30)) != 0 ] && return
    LAST=$text
    read -r line </proc/uptime
    echo "version=$VERSION pid=$$ uptime=${line%% *} $text" >$STATUS.tmp && mv $STATUS.tmp $STATUS
}

running() { [ -r $PIDFILE ] && grep -qs deco-vlan "/proc/$(cat $PIDFILE)/cmdline"; }

watch() {
    running && exit 0
    echo $$ >$PIDFILE
    # Two watchers started in the same moment both get here; the later one wins the file.
    sleep 1
    [ "$(cat $PIDFILE)" = $$ ] || exit 0
    trap 'exit 0' TERM INT
    log "watching (version $VERSION, IoT VLAN ${IOT_VLAN:-none}, guest VLAN ${GUEST_VLAN:-none})"
    while :; do
        ensure
        sleep 1
    done
}

# Stop the watcher and wait until it is gone, so that one started next cannot be mistaken for it.
stop() {
    local pid n=0
    running || return 0
    pid=$(cat $PIDFILE)
    kill "$pid"
    while [ -e "/proc/$pid" ] && [ $n -lt 10 ]; do
        sleep 1
        n=$((n + 1))
    done
    rm -f $PIDFILE $STATUS
}

# ------------------------------------------------------------------------- commands

# The VLAN ID a configuration file gives a network.
configured() { (
    IOT_VLAN='' GUEST_VLAN=''
    # shellcheck source=/dev/null
    . "$1"
    use "$2"
    echo "$VID"
); }

# Copy this directory to persistent storage and hook it into the firewall start-up, the one
# place where the stock firmware runs a file named in its saved configuration.
install() {
    local network old
    if [ "$SELF_DIR" != "$INSTALL_DIR" ] && [ -r $INSTALL_DIR/config ]; then
        sh $INSTALL_DIR/deco-vlan.sh stop
        # A network whose VLAN ID changes is taken down by the installation that built it, so
        # that its clients ask for new addresses. Everything else is taken over as it stands.
        for network in $NETWORKS; do
            old=$(configured $INSTALL_DIR/config "$network")
            [ -n "$old" ] && [ "$old" != "$(configured "$SELF_DIR/config" "$network")" ] &&
                sh $INSTALL_DIR/deco-vlan.sh release "$network"
        done
    fi
    mkdir -p $INSTALL_DIR || return 1
    if [ "$SELF_DIR" != "$INSTALL_DIR" ]; then
        cp "$SELF_DIR/deco-vlan.sh" "$SELF_DIR/boot.sh" "$SELF_DIR/config" $INSTALL_DIR/ || return 1
    fi
    if [ "$(uci -q get firewall.deco_vlan.path)" != "$INSTALL_DIR/boot.sh" ]; then
        uci set firewall.deco_vlan=include
        uci set firewall.deco_vlan.path=$INSTALL_DIR/boot.sh
        uci commit firewall
        saveconfig >/dev/null 2>&1
    fi
    sh $INSTALL_DIR/deco-vlan.sh stop
    sh $INSTALL_DIR/deco-vlan.sh boot
}

# Stop the watcher and undo the given networks, or all of them.
release_networks() {
    local network
    # shellcheck disable=SC2086
    [ $# -gt 0 ] || set -- $NETWORKS
    stop
    refresh
    for network in "$@"; do
        use "$network"
        release
    done
}

uninstall() {
    release_networks
    if uci -q get firewall.deco_vlan >/dev/null; then
        uci delete firewall.deco_vlan
        uci commit firewall
        saveconfig >/dev/null 2>&1
    fi
    rm -rf $INSTALL_DIR $STATUS
}

main() {
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    case $1 in
        # Called from the firewall start-up at boot and on every firewall reload.
        boot) (sh "$SELF_DIR/deco-vlan.sh" watch </dev/null >/dev/null 2>&1 &) ;;
        watch) watch ;;
        stop) stop ;;
        install) install ;;
        uninstall) uninstall ;;
        release)
            shift
            release_networks "$@"
            ;;
        *)
            echo "usage: $0 install|uninstall|boot|watch|stop|release [network...]" >&2
            return 2
            ;;
    esac
}

# The tests source this file to call single functions.
[ -n "${DECO_VLAN_LIB:-}" ] || main "$@"
