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

is_running() {
    if [ -f "$PID_FILE" ]; then
        pid=$(cat "$PID_FILE" 2>/dev/null || true)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

apply_dns() {
    dns_csv="$1"
    [ -z "$dns_csv" ] && return 0
    if [ -f /etc/resolv.conf ] && [ ! -f "$RESOLV_BACKUP" ]; then
        cp /etc/resolv.conf "$RESOLV_BACKUP" 2>/dev/null || true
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
        cp "$RESOLV_BACKUP" /etc/resolv.conf 2>/dev/null || true
        rm -f "$RESOLV_BACKUP"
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
    ip link del "$IFACE" 2>/dev/null || true
    rm -f "/var/run/wireguard/${IFACE}.sock"

    step "launching wireguard-go"
    # Launch userspace wireguard-go (-f keeps foreground so PID tracks daemon)
    WG_I_PREFER_BUGGY_USERSPACE_TO_POLISHED_KMOD=1 "$WG_GO" -f "$IFACE" >"$LOG_FILE" 2>&1 </dev/null &
    wg_pid=$!
    printf "%s\n" "$wg_pid" > "$PID_FILE"

    # Wait for the interface and the UAPI socket
    i=0
    while [ "$i" -lt 50 ]; do
        if ip link show "$IFACE" >/dev/null 2>&1 && [ -S "/var/run/wireguard/${IFACE}.sock" ]; then
            break
        fi
        kill -0 "$wg_pid" 2>/dev/null || fail_up "wireguard-go exited during startup (is TUN supported by this kernel?)"
        i=$((i + 1))
        sleep 0.1 2>/dev/null || sleep 1
    done
    ip link show "$IFACE" >/dev/null 2>&1 || fail_up "Interface $IFACE failed to appear"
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
    default_line=$(ip route show default 2>/dev/null | head -n 1)
    default_gw=$(printf "%s" "$default_line" | awk '{for (i = 1; i < NF; i++) if ($i == "via") {print $(i + 1); exit}}')
    default_dev=$(printf "%s" "$default_line" | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')

    step "config applied; server: $(echo $endpoint_ips)"
    step "adding addresses: $addresses"
    # Assign IP addresses
    if [ -n "$addresses" ]; then
        old_ifs="$IFS"
        IFS=','
        for addr in $addresses; do
            addr_clean=$(printf "%s" "$addr" | tr -d ' ')
            [ -z "$addr_clean" ] && continue
            case "$addr_clean" in
                */*) ;;
                *:*) addr_clean="$addr_clean/128" ;;
                *) addr_clean="$addr_clean/32" ;;
            esac
            ip addr add "$addr_clean" dev "$IFACE" 2>/dev/null || true
        done
        IFS="$old_ifs"
    fi

    ip link set dev "$IFACE" mtu "$mtu" || fail_up "Could not set MTU $mtu on $IFACE"
    ip link set dev "$IFACE" up || fail_up "Could not bring $IFACE up"

    # Add routes for AllowedIPs (split 0.0.0.0/0 into 0.0.0.0/1 + 128.0.0.0/1 to avoid clobbering default route)
    : > "$ADDED_ROUTES"
    step "adding routes (default: ${default_line:-none})"

    # Keep the encrypted traffic to each endpoint on the real network, or it
    # would be routed back into the tunnel.
    if [ -n "$default_dev" ]; then
        for ep_ip in $endpoint_ips; do
            case "$ep_ip" in *:*) continue ;; esac
            if [ -n "$default_gw" ]; then
                ip route add "$ep_ip/32" via "$default_gw" dev "$default_dev" 2>/dev/null && printf "%s/32 dev %s\n" "$ep_ip" "$default_dev" >> "$ADDED_ROUTES" || true
            else
                ip route add "$ep_ip/32" dev "$default_dev" 2>/dev/null && printf "%s/32 dev %s\n" "$ep_ip" "$default_dev" >> "$ADDED_ROUTES" || true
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
            if [ "$cidr_clean" = "0.0.0.0/0" ]; then
                ip route add 0.0.0.0/1 dev "$IFACE" 2>/dev/null && printf "0.0.0.0/1 dev %s\n" "$IFACE" >> "$ADDED_ROUTES" || true
                ip route add 128.0.0.0/1 dev "$IFACE" 2>/dev/null && printf "128.0.0.0/1 dev %s\n" "$IFACE" >> "$ADDED_ROUTES" || true
            else
                ip route add "$cidr_clean" dev "$IFACE" 2>/dev/null && printf "%s dev %s\n" "$cidr_clean" "$IFACE" >> "$ADDED_ROUTES" || true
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
            # Each line is "<cidr> dev <ifname>"; unquoted so it splits into args
            [ -n "$r" ] && ip route del $r 2>/dev/null || true
        done < "$ADDED_ROUTES"
        rm -f "$ADDED_ROUTES"
    fi

    restore_dns

    if [ -f "$PID_FILE" ]; then
        pid=$(cat "$PID_FILE" 2>/dev/null || true)
        if [ -n "$pid" ]; then
            kill "$pid" 2>/dev/null || true
            sleep 0.2
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
    fi

    ip link del "$IFACE" 2>/dev/null || true
    echo "DOWN"
}

status() {
    if is_running && ip link show "$IFACE" >/dev/null 2>&1; then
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
