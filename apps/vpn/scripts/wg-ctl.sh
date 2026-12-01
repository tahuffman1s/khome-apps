#!/bin/sh
set -eu

ACTION="${1:-status}"
WG_BIN="${2:-}"
CONF_PATH="${3:-}"
PRIV_DIR="${4:-/var/local/khome}"
IFACE="${5:-wg0}"

STATE_DIR="$PRIV_DIR/vpn_state"
PID_FILE="$STATE_DIR/${IFACE}.pid"
LOG_FILE="$STATE_DIR/${IFACE}.log"
RESOLV_BACKUP="$STATE_DIR/resolv.conf.pre-wg"
ADDED_ROUTES="$STATE_DIR/${IFACE}.routes"
TRACE_FILE="$STATE_DIR/${IFACE}.trace"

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

# BusyBox on PocketBook (and some Kindles) has no `ip` and no fractional sleep:
# stick to ifconfig/route, /sys and /proc.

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
add_route() {
    if route add "$@" 2>/dev/null; then
        printf "%s\n" "$*" >> "$ADDED_ROUTES"
    else
        step "could not add route: $*"
    fi
}

is_running() {
    if [ -f "$PID_FILE" ]; then
        pid=$(cat "$PID_FILE" 2>/dev/null || true)
        pid_alive "$pid" && return 0
    fi
    return 1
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

fail_up() {
    step "FAILED: $1"
    echo "$1" >&2
    if [ -s "$LOG_FILE" ]; then
        echo "--- wireguard-go log ---" >&2
        tail -n 15 "$LOG_FILE" >&2
    fi
    bring_down >/dev/null 2>&1 || true
    exit 1
}

bring_up() {
    [ -f "$CONF_PATH" ] || { echo "Missing config file: $CONF_PATH" >&2; exit 1; }

    mkdir -p "$STATE_DIR"
    chmod 0700 "$STATE_DIR"

    : > "$TRACE_FILE"
    step "start $IFACE"

    if is_running; then
        step "already running"
        echo "UP"
        exit 0
    fi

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

    step "applying keys and peers (resolves the server name)"
    # Keys, peers, endpoint, allowed IPs
    conf_err_file="$STATE_DIR/${IFACE}.conferr"
    endpoint_ips=$("$WG_CONF_BIN" "$IFACE" "$CONF_PATH" 2>"$conf_err_file") || {
        conf_err=$(cat "$conf_err_file" 2>/dev/null)
        rm -f "$conf_err_file"
        fail_up "Applying config failed: $conf_err"
    }
    rm -f "$conf_err_file"

    # Remember the current default route before we add tunnel routes
    default_line=$(route -n 2>/dev/null | awk '$1 == "0.0.0.0" && $3 == "0.0.0.0" {print; exit}')
    default_gw=$(printf "%s" "$default_line" | awk '{print $2}')
    default_dev=$(printf "%s" "$default_line" | awk '{print $8}')
    [ "$default_gw" = "0.0.0.0" ] && default_gw=""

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

    # Add routes for AllowedIPs (split 0.0.0.0/0 into 0.0.0.0/1 + 128.0.0.0/1 to avoid clobbering default route)
    : > "$ADDED_ROUTES"
    step "adding routes (default: ${default_line:-none})"

    # Keep the encrypted traffic to each endpoint on the real network, or it
    # would be routed back into the tunnel.
    if [ -n "$default_dev" ]; then
        for ep_ip in $endpoint_ips; do
            case "$ep_ip" in *:*) continue ;; esac
            if [ -n "$default_gw" ]; then
                add_route -host "$ep_ip" gw "$default_gw" dev "$default_dev"
            else
                add_route -host "$ep_ip" dev "$default_dev"
            fi
        done
    fi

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

    step "setting DNS: ${dns_list:-unchanged}"
    apply_dns "$dns_list" || step "could not write /etc/resolv.conf (DNS unchanged)"
    step "up"
    echo "UP"
}

bring_down() {
    if [ -f "$ADDED_ROUTES" ]; then
        while IFS= read -r r || [ -n "$r" ]; do
            # Each line holds the `route add` arguments; unquoted so it splits into args
            [ -n "$r" ] && route del $r 2>/dev/null || true
        done < "$ADDED_ROUTES"
        rm -f "$ADDED_ROUTES"
    fi

    restore_dns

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
    echo "DOWN"
}

status() {
    if is_running && iface_exists; then
        echo "UP"
    else
        echo "DOWN"
    fi
}

case "$ACTION" in
    up) bring_up ;;
    down) bring_down ;;
    status) status ;;
    *) echo "Usage: $0 {up|down|status} <wg_bin> <conf_path> <priv_dir> [iface]" >&2; exit 2 ;;
esac
