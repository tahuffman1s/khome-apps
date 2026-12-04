#!/bin/sh
# WireGuard tunnel control for khome's VPN app (userspace wireguard-go).
#
#   wg-ctl.sh <action> <wg_bin> <conf_path> <priv_dir> [iface] [killswitch]
#
# Actions:
#   up      start the tunnel (and the watchdog); prints UP
#   down    stop everything, lift the kill switch, restore DNS; prints DOWN
#   status  prints UP, RECONNECTING (wanted on, watchdog restarting it) or DOWN
#   check   prints key=value lines describing how traffic leaves the device
#   ks      turn the kill switch on/off (killswitch arg) while running
#   watch   the watchdog loop (started by `up`; not for direct use)
#
# Kill switch: there is no iptables on these devices, so it is two "reject"
# routes (0.0.0.0/1 and 128.0.0.0/1, metric 50) under the tunnel's own routes
# (metric 0). While the tunnel is up its routes win; if wireguard-go dies its
# routes vanish with the interface and the reject routes block the internet.
# The local network and the VPN server's host route stay reachable.
#
# Firewall: a Kindle does have iptables, and its rules only let traffic in on
# the interfaces Amazon knows (INPUT policy DROP, accept on wlan0/ppp0). The
# tunnel's interface gets its own accept rules while it is up, or every reply
# coming back through the VPN is dropped and the internet looks unreachable.
set -eu

ACTION="${1:-status}"
WG_BIN="${2:-}"
CONF_PATH="${3:-}"
PRIV_DIR="${4:-/var/local/khome}"
IFACE="${5:-wg0}"
KILLSWITCH="${6:-1}"
RECOVER="${WG_RECOVER:-0}"   # 1 when the watchdog restarts the tunnel

STATE_DIR="$PRIV_DIR/vpn_state"
PID_FILE="$STATE_DIR/${IFACE}.pid"
LOG_FILE="$STATE_DIR/${IFACE}.log"
RESOLV_BACKUP="$STATE_DIR/resolv.conf.pre-wg"
ADDED_ROUTES="$STATE_DIR/${IFACE}.routes"
TRACE_FILE="$STATE_DIR/${IFACE}.trace"
WANT_FILE="$STATE_DIR/${IFACE}.want"          # exists while the tunnel should be on
WATCH_PID_FILE="$STATE_DIR/${IFACE}.watch.pid"
ENDPOINTS_FILE="$STATE_DIR/${IFACE}.endpoints"
READY_FILE="$STATE_DIR/${IFACE}.ready"        # exists once up has finished
KS_METRIC=50
WATCH_INTERVAL=15

# One line per step, so "Show log" in the app tells where a start stopped.
step() {
    printf "%s %s\n" "$(date +%H:%M:%S 2>/dev/null)" "$*" >> "$TRACE_FILE" 2>/dev/null || true
}

ensure_tun() {
    if [ ! -e /dev/net/tun ]; then
        mkdir -p /dev/net
        mknod /dev/net/tun c 10 200
        chmod 0666 /dev/net/tun
    fi
}

# BusyBox on PocketBook (and some Kindles) has no `ip`, no iptables and no
# fractional sleep: stick to ifconfig/route, /sys and /proc.

nap() {
    usleep 100000 2>/dev/null || sleep 1
}

# Alive and not a zombie (an exited child stays in /proc until it is reaped).
pid_alive() {
    [ -n "$1" ] && [ -r "/proc/$1/stat" ] || return 1
    state=$(sed 's/^.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f1)
    [ -n "$state" ] && [ "$state" != "Z" ]
}

iface_exists() {
    [ -e "/sys/class/net/$IFACE" ]
}

# 24 -> 255.255.255.0
cidr_mask() {
    bits="$1"
    mask=""
    for _octet in 1 2 3 4; do
        if [ "$bits" -ge 8 ]; then
            part=255
            bits=$((bits - 8))
        elif [ "$bits" -gt 0 ]; then
            part=$((256 - (1 << (8 - bits))))
            bits=0
        else
            part=0
        fi
        mask="${mask:+$mask.}$part"
    done
    printf "%s" "$mask"
}

# route add <args>, remembering <args> so bring_down can delete it again.
# A leftover identical route (from a crashed run) is replaced, not duplicated.
add_route() {
    route del "$@" 2>/dev/null || true
    if route add "$@" 2>/dev/null; then
        # Callers may have IFS=',' set; record the args space-separated.
        _ifs="$IFS"; IFS=' '; _line="$*"; IFS="$_ifs"
        printf "%s\n" "$_line" >> "$ADDED_ROUTES"
    else
        step "could not add route: $*"
    fi
}

remove_added_routes() {
    if [ -f "$ADDED_ROUTES" ]; then
        while IFS= read -r r || [ -n "$r" ]; do
            # Each line holds the `route add` arguments; unquoted so it splits into args
            [ -n "$r" ] && route del $r 2>/dev/null || true
        done < "$ADDED_ROUTES"
        rm -f "$ADDED_ROUTES"
    fi
}

default_route() {
    route -n 2>/dev/null | awk '$1 == "0.0.0.0" && $3 == "0.0.0.0" && $8 != "'"$IFACE"'" {print $2, $8; exit}'
}

# Route each VPN server address over the real network, or its encrypted packets
# would be sent into the tunnel itself.
add_endpoint_routes() {
    set -- $(default_route)
    gw="${1:-}"
    dev="${2:-}"
    [ -n "$dev" ] || { step "no default route: VPN server route not added"; return 0; }
    [ "$gw" = "0.0.0.0" ] && gw=""
    [ -f "$ENDPOINTS_FILE" ] || return 0
    for ep_ip in $(cat "$ENDPOINTS_FILE"); do
        case "$ep_ip" in *:*) continue ;; esac
        if [ -n "$gw" ]; then
            add_route -host "$ep_ip" gw "$gw" dev "$dev"
        else
            add_route -host "$ep_ip" dev "$dev"
        fi
    done
}

endpoint_routes_ok() {
    [ -f "$ENDPOINTS_FILE" ] || return 0
    for ep_ip in $(cat "$ENDPOINTS_FILE"); do
        case "$ep_ip" in *:*) continue ;; esac
        route -n 2>/dev/null | awk -v ip="$ep_ip" '$1 == ip && $3 == "255.255.255.255" {found = 1} END {exit !found}' || return 1
    done
    return 0
}

find_iptables() {
    for ipt in "$(command -v iptables 2>/dev/null || true)" /usr/sbin/iptables /sbin/iptables; do
        [ -n "$ipt" ] && [ -x "$ipt" ] && { printf "%s" "$ipt"; return 0; }
    done
    return 1
}

# Delete every copy of our two rules (a crashed run may have left some).
fw_close() {
    ipt=$(find_iptables) || return 0
    n=0
    while [ "$n" -lt 5 ] && "$ipt" -D INPUT -i "$IFACE" -j ACCEPT 2>/dev/null; do n=$((n + 1)); done
    n=0
    while [ "$n" -lt 5 ] && "$ipt" -D OUTPUT -o "$IFACE" -j ACCEPT 2>/dev/null; do n=$((n + 1)); done
    return 0
}

fw_open() {
    ipt=$(find_iptables) || { step "firewall: no iptables here, nothing to open"; return 0; }
    fw_close
    if "$ipt" -I INPUT -i "$IFACE" -j ACCEPT 2>/dev/null && "$ipt" -I OUTPUT -o "$IFACE" -j ACCEPT 2>/dev/null; then
        step "firewall: $IFACE allowed in and out"
    else
        step "firewall: could not add rules for $IFACE (replies through the VPN may be dropped)"
    fi
}

ks_on() {
    for net in 0.0.0.0 128.0.0.0; do
        route del -net "$net" netmask 128.0.0.0 metric "$KS_METRIC" reject 2>/dev/null || true
        route add -net "$net" netmask 128.0.0.0 metric "$KS_METRIC" reject 2>/dev/null \
            || step "could not add kill switch route for $net/1"
    done
}

ks_off() {
    for net in 0.0.0.0 128.0.0.0; do
        route del -net "$net" netmask 128.0.0.0 metric "$KS_METRIC" reject 2>/dev/null || true
    done
}

ks_active() {
    [ "$(route -n 2>/dev/null | awk '$3 == "128.0.0.0" && $4 ~ /!/' | wc -l)" -ge 2 ]
}

tunnel_routes_ok() {
    [ "$(route -n 2>/dev/null | awk '$3 == "128.0.0.0" && $8 == "'"$IFACE"'"' | wc -l)" -ge 2 ]
}

is_running() {
    if [ -f "$PID_FILE" ]; then
        pid=$(cat "$PID_FILE" 2>/dev/null || true)
        pid_alive "$pid" && return 0
    fi
    return 1
}

watchdog_alive() {
    [ -f "$WATCH_PID_FILE" ] && pid_alive "$(cat "$WATCH_PID_FILE" 2>/dev/null)"
}

apply_dns() {
    dns_csv="$1"
    [ -z "$dns_csv" ] && return 0
    if [ -f /etc/resolv.conf ] && [ ! -f "$RESOLV_BACKUP" ]; then
        cat /etc/resolv.conf > "$RESOLV_BACKUP" 2>/dev/null || return 1
    fi
    : > /etc/resolv.conf
    old_ifs="$IFS"
    IFS=','
    for ns in $dns_csv; do
        ns_trimmed=$(printf "%s" "$ns" | tr -d ' ')
        [ -n "$ns_trimmed" ] && printf "nameserver %s\n" "$ns_trimmed" >> /etc/resolv.conf
    done
    IFS="$old_ifs"
}

restore_dns() {
    if [ -f "$RESOLV_BACKUP" ]; then
        # cat, not cp: BusyBox cp won't write through a symlink, and
        # /etc/resolv.conf is one on PocketBook. Keep the backup if it fails.
        if cat "$RESOLV_BACKUP" > /etc/resolv.conf 2>/dev/null; then
            rm -f "$RESOLV_BACKUP"
        else
            step "could not restore /etc/resolv.conf from $RESOLV_BACKUP"
        fi
    fi
}

# Zip installs drop the exec bit and the app folder may be on FAT, so copy the
# binaries into private storage and run them from there.
stage_bin() {
    src="$1"
    dst="$STATE_DIR/bin/$(basename "$src")"
    [ -f "$src" ] || { echo "Missing binary: $src" >&2; exit 1; }
    mkdir -p "$STATE_DIR/bin"
    if ! cmp -s "$src" "$dst" 2>/dev/null; then
        cp "$src" "$dst.tmp" && mv "$dst.tmp" "$dst"
    fi
    chmod 0755 "$dst"
    printf "%s" "$dst"
}

# Stop wireguard-go and remove the routes this run added. Leaves the kill
# switch, the VPN's DNS and the watchdog alone.
stop_tunnel() {
    rm -f "$READY_FILE"
    remove_added_routes
    if [ -f "$PID_FILE" ]; then
        pid=$(cat "$PID_FILE" 2>/dev/null || true)
        if [ -n "$pid" ]; then
            kill "$pid" 2>/dev/null || true
            nap
            pid_alive "$pid" && kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
    fi
    # wireguard-go removes its TUN interface when it exits.
}

fail_up() {
    step "FAILED: $1"
    echo "$1" >&2
    if [ -s "$LOG_FILE" ]; then
        echo "--- wireguard-go log ---" >&2
        tail -n 15 "$LOG_FILE" >&2
    fi
    if [ "$RECOVER" = "1" ]; then
        # The watchdog tries again; keep the kill switch and DNS meanwhile.
        stop_tunnel >/dev/null 2>&1 || true
    else
        bring_down >/dev/null 2>&1 || true
    fi
    exit 1
}

bring_up() {
    [ -f "$CONF_PATH" ] || { echo "Missing config file: $CONF_PATH" >&2; exit 1; }

    mkdir -p "$STATE_DIR"
    chmod 0700 "$STATE_DIR"

    if [ "$RECOVER" = "1" ]; then
        step "watchdog: restarting the tunnel"
    else
        : > "$TRACE_FILE"
        step "start $IFACE (kill switch: $([ "$KILLSWITCH" = "1" ] && echo on || echo off))"
    fi

    if is_running && iface_exists; then
        step "already running"
        echo "UP"
        exit 0
    fi
    stop_tunnel   # clear a half-dead previous run

    step "copying binaries"
    WG_GO=$(stage_bin "$WG_BIN")
    WG_CONF_BIN=$(stage_bin "$(dirname "$WG_BIN")/wgconf-arm")

    step "checking /dev/net/tun"
    ensure_tun || fail_up "No /dev/net/tun and it could not be created"

    addresses=""
    mtu="1420"
    dns_list=""
    all_allowed=""

    section=""
    while IFS= read -r raw_line || [ -n "$raw_line" ]; do
        line=$(printf "%s" "$raw_line" | sed 's/#.*$//; s/^[[:space:]]*//; s/[[:space:]]*$//')
        [ -z "$line" ] && continue
        case "$line" in
            "[Interface]") section="interface"; continue ;;
            "[Peer]") section="peer"; continue ;;
        esac

        key=$(printf "%s" "$line" | cut -d'=' -f1 | tr -d ' ')
        val=$(printf "%s" "$line" | cut -d'=' -f2- | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')

        if [ "$section" = "interface" ]; then
            case "$key" in
                Address) addresses="${addresses:+$addresses,}$val" ;;
                MTU) mtu="$val" ;;
                DNS) dns_list="${dns_list:+$dns_list,}$val" ;;
            esac
        elif [ "$section" = "peer" ]; then
            case "$key" in
                AllowedIPs) all_allowed="${all_allowed:+$all_allowed,}$val" ;;
            esac
        fi
    done < "$CONF_PATH"

    full_tunnel=0
    case ",$(printf "%s" "$all_allowed" | tr -d ' ')," in
        *,0.0.0.0/0,*) full_tunnel=1 ;;
    esac

    # Clear leftovers from a crashed run.
    rm -f "/var/run/wireguard/${IFACE}.sock"

    step "launching wireguard-go"
    # Launch userspace wireguard-go (-f keeps foreground so PID tracks daemon)
    WG_I_PREFER_BUGGY_USERSPACE_TO_POLISHED_KMOD=1 "$WG_GO" -f "$IFACE" >"$LOG_FILE" 2>&1 </dev/null &
    wg_pid=$!
    printf "%s\n" "$wg_pid" > "$PID_FILE"

    # Wait for the interface and the UAPI socket
    i=0
    while [ "$i" -lt 50 ]; do
        if iface_exists && [ -S "/var/run/wireguard/${IFACE}.sock" ]; then
            break
        fi
        pid_alive "$wg_pid" || fail_up "wireguard-go exited during startup (is TUN supported by this kernel?)"
        i=$((i + 1))
        nap
    done
    iface_exists || fail_up "Interface $IFACE failed to appear"
    [ -S "/var/run/wireguard/${IFACE}.sock" ] || fail_up "wireguard-go control socket did not appear"

    # The server's name is resolved here, before the kill switch could block DNS.
    step "applying keys and peers (resolves the server name)"
    conf_err_file="$STATE_DIR/${IFACE}.conferr"
    apply_conf="$CONF_PATH"
    recover_conf="$STATE_DIR/${IFACE}.recover.conf"
    # A restart by the watchdog happens under the kill switch, with the VPN's
    # DNS server out of reach: the server's name can't be resolved then. Use
    # the address found at the first start instead.
    if [ "$RECOVER" = "1" ] && [ -s "$ENDPOINTS_FILE" ] \
        && [ "$(wc -l < "$ENDPOINTS_FILE")" -eq 1 ] \
        && [ "$(grep -c '^[[:space:]]*Endpoint[[:space:]]*=' "$CONF_PATH")" -eq 1 ]; then
        saved_ip=$(cat "$ENDPOINTS_FILE")
        case "$saved_ip" in
            *[!0-9.]*|"") ;;
            *)
                if (umask 077; sed "s/^\([[:space:]]*Endpoint[[:space:]]*=[[:space:]]*\)[^:]*\(:[0-9]*[[:space:]]*\)\$/\1$saved_ip\2/" \
                    "$CONF_PATH" > "$recover_conf"); then
                    apply_conf="$recover_conf"
                    step "using the server address from the last start: $saved_ip"
                fi
                ;;
        esac
    fi
    endpoint_ips=$("$WG_CONF_BIN" "$IFACE" "$apply_conf" 2>"$conf_err_file") || {
        conf_err=$(cat "$conf_err_file" 2>/dev/null)
        rm -f "$conf_err_file" "$recover_conf"
        fail_up "Applying config failed: $conf_err"
    }
    rm -f "$conf_err_file" "$recover_conf"
    printf "%s\n" $endpoint_ips > "$ENDPOINTS_FILE"

    step "config applied; server: $(echo $endpoint_ips)"
    step "adding addresses: $addresses"
    # Assign the IPv4 address (ifconfig takes one per interface; IPv6 is skipped)
    v4_addr=""
    old_ifs="$IFS"
    IFS=','
    for addr in $addresses; do
        addr_clean=$(printf "%s" "$addr" | tr -d ' ')
        case "$addr_clean" in
            ""|*:*) continue ;;
        esac
        v4_addr="$addr_clean"
        break
    done
    IFS="$old_ifs"
    [ -n "$v4_addr" ] || fail_up "No IPv4 Address in [Interface]"
    case "$v4_addr" in
        */*) v4_ip="${v4_addr%/*}"; v4_bits="${v4_addr#*/}" ;;
        *) v4_ip="$v4_addr"; v4_bits=32 ;;
    esac
    ifconfig "$IFACE" "$v4_ip" netmask "$(cidr_mask "$v4_bits")" mtu "$mtu" up \
        || fail_up "Could not set address $v4_addr on $IFACE"

    fw_open

    : > "$ADDED_ROUTES"
    step "adding routes (default: $(default_route))"
    add_endpoint_routes

    # AllowedIPs; 0.0.0.0/0 becomes 0.0.0.0/1 + 128.0.0.0/1 so the default route stays.
    if [ -n "$all_allowed" ]; then
        old_ifs="$IFS"
        IFS=','
        for cidr in $all_allowed; do
            cidr_clean=$(printf "%s" "$cidr" | tr -d ' ')
            [ -z "$cidr_clean" ] && continue
            case "$cidr_clean" in
                *:*) continue ;;  # IPv6 routes skipped: e-readers rarely have IPv6
            esac
            case "$cidr_clean" in
                */*) net="${cidr_clean%/*}"; bits="${cidr_clean#*/}" ;;
                *) net="$cidr_clean"; bits=32 ;;
            esac
            if [ "$bits" = "0" ]; then
                add_route -net 0.0.0.0 netmask 128.0.0.0 dev "$IFACE"
                add_route -net 128.0.0.0 netmask 128.0.0.0 dev "$IFACE"
            elif [ "$bits" = "32" ]; then
                add_route -host "$net" dev "$IFACE"
            else
                add_route -net "$net" netmask "$(cidr_mask "$bits")" dev "$IFACE"
            fi
        done
        IFS="$old_ifs"
    fi

    if [ "$KILLSWITCH" = "1" ]; then
        if [ "$full_tunnel" = "1" ]; then
            step "kill switch on"
            ks_on
        else
            step "kill switch skipped: AllowedIPs doesn't send all traffic through the VPN"
        fi
    else
        ks_off
    fi

    step "setting DNS: ${dns_list:-unchanged}"
    apply_dns "$dns_list" || step "could not write /etc/resolv.conf (DNS unchanged)"

    printf "%s\n" "$KILLSWITCH" > "$WANT_FILE"
    : > "$READY_FILE"
    if ! watchdog_alive; then
        # Not every BusyBox has setsid; without it the watchdog ignores the
        # hangup it would get when khome's shell goes away.
        detach="setsid"
        command -v setsid >/dev/null 2>&1 || detach=""
        $detach /bin/sh "$0" watch "$WG_BIN" "$CONF_PATH" "$PRIV_DIR" "$IFACE" "$KILLSWITCH" \
            </dev/null >/dev/null 2>&1 &
    fi
    step "up"
    echo "UP"
}

bring_down() {
    rm -f "$WANT_FILE"          # first, so the watchdog doesn't restart it
    if watchdog_alive; then
        wpid=$(cat "$WATCH_PID_FILE")
        kill "$wpid" 2>/dev/null || true
        i=0
        while pid_alive "$wpid" && [ "$i" -lt 20 ]; do nap; i=$((i + 1)); done
    fi
    rm -f "$WATCH_PID_FILE"

    stop_tunnel
    ks_off
    fw_close
    restore_dns
    rm -f "$ENDPOINTS_FILE"
    echo "DOWN"
}

watch_loop() {
    printf "%s\n" "$$" > "$WATCH_PID_FILE"
    # BusyBox sh only handles a signal after its foreground command ends: sleep
    # in the background and `wait`, so `down` stops the watchdog at once.
    sleep_pid=""
    trap '[ -n "$sleep_pid" ] && kill "$sleep_pid" 2>/dev/null; exit 0' TERM INT
    trap '' HUP
    fails=0
    while [ -f "$WANT_FILE" ]; do
        wait_s=$WATCH_INTERVAL
        [ "$fails" -gt 3 ] && wait_s=60
        sleep "$wait_s" &
        sleep_pid=$!
        wait "$sleep_pid" || true
        sleep_pid=""
        [ -f "$WANT_FILE" ] || break
        KILLSWITCH=$(cat "$WANT_FILE" 2>/dev/null || echo 1)
        if is_running && iface_exists; then
            fails=0
            # Wi-Fi coming back drops the VPN server's route along with eth0's.
            if ! endpoint_routes_ok; then
                step "watchdog: restoring the route to the VPN server"
                add_endpoint_routes
            fi
        else
            fails=$((fails + 1))
            WG_RECOVER=1 /bin/sh "$0" up "$WG_BIN" "$CONF_PATH" "$PRIV_DIR" "$IFACE" "$KILLSWITCH" \
                >/dev/null 2>&1 || true
        fi
    done
    rm -f "$WATCH_PID_FILE"
}

status() {
    if is_running && iface_exists && [ -f "$READY_FILE" ]; then
        echo "UP"
    elif [ -f "$WANT_FILE" ] && watchdog_alive; then
        echo "RECONNECTING"
    else
        echo "DOWN"
    fi
}

# How traffic leaves the device right now, as key=value lines for the app.
check() {
    echo "state=$(status)"
    ks_active && echo "killswitch=on" || echo "killswitch=off"
    tunnel_routes_ok && echo "tunnel_routes=yes" || echo "tunnel_routes=no"
    if is_running && [ -x "$STATE_DIR/bin/wgconf-arm" ]; then
        "$STATE_DIR/bin/wgconf-arm" get "$IFACE" 2>/dev/null || true
    fi
    echo "dns=$(awk '/^nameserver/ {printf "%s%s", sep, $2; sep = ", "}' /etc/resolv.conf 2>/dev/null)"
    # whoami.akamai.net answers with the address of the DNS server asking it:
    # with the VPN on that is the VPN provider's, not your ISP's.
    seen=$( (timeout -t 8 nslookup whoami.akamai.net 2>/dev/null || timeout 8 nslookup whoami.akamai.net 2>/dev/null) \
        | awk '/^Name:/ {n = 1} n && /^Address/ {print $3; exit}')
    echo "dns_seen_as=${seen:-unknown}"
}

case "$ACTION" in
    up) bring_up ;;
    down) bring_down ;;
    status) status ;;
    check) check ;;
    ks)
        if [ "$KILLSWITCH" = "1" ]; then
            if is_running && tunnel_routes_ok; then ks_on; fi
        else
            ks_off
        fi
        [ -f "$WANT_FILE" ] && printf "%s\n" "$KILLSWITCH" > "$WANT_FILE"
        echo "OK"
        ;;
    watch) watch_loop ;;
    *) echo "Usage: $0 {up|down|status|check|ks} <wg_bin> <conf_path> <priv_dir> [iface] [killswitch]" >&2; exit 2 ;;
esac
