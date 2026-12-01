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

ensure_tun() {
    if [ ! -e /dev/net/tun ]; then
        mkdir -p /dev/net
        mknod /dev/net/tun c 10 200
        chmod 0666 /dev/net/tun
    fi
}

resolve_host() {
    host="$1"
    case "$host" in
        *[!0-9.]*)
            if command -v getent >/dev/null 2>&1; then
                ip_addr=$(getent ahosts "$host" 2>/dev/null | awk '/STREAM/ {print $1; exit}')
                [ -n "$ip_addr" ] && { printf "%s" "$ip_addr"; return 0; }
            fi
            if command -v nslookup >/dev/null 2>&1; then
                ip_addr=$(nslookup "$host" 2>/dev/null | awk '/^Address [0-9]*:/ {print $NF}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1)
                [ -n "$ip_addr" ] && { printf "%s" "$ip_addr"; return 0; }
            fi
            printf "%s" "$host"
            ;;
        *)
            printf "%s" "$host"
            ;;
    esac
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

bring_up() {
    [ -x "$WG_BIN" ] || { echo "Missing executable wireguard-go: $WG_BIN" >&2; exit 1; }
    [ -f "$CONF_PATH" ] || { echo "Missing config file: $CONF_PATH" >&2; exit 1; }

    mkdir -p "$STATE_DIR"
    chmod 0700 "$STATE_DIR"

    if is_running; then
        echo "Tunnel $IFACE is already running"
        exit 0
    fi

    ensure_tun

    priv_key=""
    listen_port=""
    addresses=""
    mtu="1420"
    dns_list=""
    peer_pub=""
    peer_psk=""
    peer_endpoint=""
    peer_allowed=""
    peer_keepalive=""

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
                PrivateKey) priv_key="$val" ;;
                ListenPort) listen_port="$val" ;;
                Address) addresses="$val" ;;
                MTU) mtu="$val" ;;
                DNS) dns_list="$val" ;;
            esac
        elif [ "$section" = "peer" ]; then
            case "$key" in
                PublicKey) peer_pub="$val" ;;
                PresharedKey) peer_psk="$val" ;;
                Endpoint) peer_endpoint="$val" ;;
                AllowedIPs) peer_allowed="$val" ;;
                PersistentKeepalive) peer_keepalive="$val" ;;
            esac
        fi
    done < "$CONF_PATH"

    [ -n "$priv_key" ] || { echo "PrivateKey missing in config" >&2; exit 1; }
    [ -n "$peer_pub" ] || { echo "PublicKey missing in config" >&2; exit 1; }

    # Launch userspace wireguard-go (-f keeps foreground so PID tracks daemon)
    "$WG_BIN" -f "$IFACE" >"$LOG_FILE" 2>&1 &
    wg_pid=$!
    printf "%s\n" "$wg_pid" > "$PID_FILE"

    # Wait briefly for interface creation
    i=0
    while [ "$i" -lt 30 ]; do
        if ip link show "$IFACE" >/dev/null 2>&1; then
            break
        fi
        i=$((i + 1))
        sleep 0.1
    done

    ip link show "$IFACE" >/dev/null 2>&1 || { echo "Interface $IFACE failed to appear" >&2; exit 1; }

    # Configure WireGuard parameters via UAPI over stdin
    {
        printf "set=1\n"
        printf "private_key=%s\n" "$priv_key"
        [ -n "$listen_port" ] && printf "listen_port=%s\n" "$listen_port"
        printf "replace_peers=true\n"
        printf "public_key=%s\n" "$peer_pub"
        [ -n "$peer_psk" ] && printf "preshared_key=%s\n" "$peer_psk"
        if [ -n "$peer_endpoint" ]; then
            ep_host="${peer_endpoint%:*}"
            ep_port="${peer_endpoint##*:}"
            ep_host=$(printf "%s" "$ep_host" | tr -d '[]')
            resolved_host=$(resolve_host "$ep_host")
            printf "endpoint=%s:%s\n" "$resolved_host" "$ep_port"
        fi
        [ -n "$peer_keepalive" ] && printf "persistent_keepalive_interval=%s\n" "$peer_keepalive"
        printf "replace_allowed_ips=true\n"
        if [ -n "$peer_allowed" ]; then
            old_ifs="$IFS"
            IFS=','
            for cidr in $peer_allowed; do
                cidr_clean=$(printf "%s" "$cidr" | tr -d ' ')
                [ -n "$cidr_clean" ] && printf "allowed_ip=%s\n" "$cidr_clean"
            done
            IFS="$old_ifs"
        fi
        printf "\n"
    } | "$WG_BIN" setconf "$IFACE" /dev/stdin 2>/dev/null || {
        # Fallback if wireguard-go uses uapi directly via /var/run/wireguard/<iface>.sock
        sock_path="/var/run/wireguard/${IFACE}.sock"
        if [ -S "$sock_path" ] && command -v socat >/dev/null 2>&1; then
            {
                printf "set=1\n"
                printf "private_key=%s\n" "$priv_key"
                [ -n "$listen_port" ] && printf "listen_port=%s\n" "$listen_port"
                printf "replace_peers=true\n"
                printf "public_key=%s\n" "$peer_pub"
                [ -n "$peer_psk" ] && printf "preshared_key=%s\n" "$peer_psk"
                if [ -n "$peer_endpoint" ]; then
                    ep_host="${peer_endpoint%:*}"
                    ep_port="${peer_endpoint##*:}"
                    ep_host=$(printf "%s" "$ep_host" | tr -d '[]')
                    resolved_host=$(resolve_host "$ep_host")
                    printf "endpoint=%s:%s\n" "$resolved_host" "$ep_port"
                fi
                [ -n "$peer_keepalive" ] && printf "persistent_keepalive_interval=%s\n" "$peer_keepalive"
                printf "replace_allowed_ips=true\n"
                if [ -n "$peer_allowed" ]; then
                    old_ifs="$IFS"
                    IFS=','
                    for cidr in $peer_allowed; do
                        cidr_clean=$(printf "%s" "$cidr" | tr -d ' ')
                        [ -n "$cidr_clean" ] && printf "allowed_ip=%s\n" "$cidr_clean"
                    done
                    IFS="$old_ifs"
                fi
                printf "\n"
            } | socat - "UNIX-CONNECT:$sock_path" >/dev/null
        fi
    }

    # Assign IP addresses
    if [ -n "$addresses" ]; then
        old_ifs="$IFS"
        IFS=','
        for addr in $addresses; do
            addr_clean=$(printf "%s" "$addr" | tr -d ' ')
            [ -n "$addr_clean" ] && ip addr add "$addr_clean" dev "$IFACE" 2>/dev/null || true
        done
        IFS="$old_ifs"
    fi

    ip link set mtu "$mtu" up dev "$IFACE"

    # Add routes for AllowedIPs (split 0.0.0.0/0 into 0.0.0.0/1 + 128.0.0.0/1 to avoid clobbering default route)
    : > "$ADDED_ROUTES"
    if [ -n "$peer_allowed" ]; then
        old_ifs="$IFS"
        IFS=','
        for cidr in $peer_allowed; do
            cidr_clean=$(printf "%s" "$cidr" | tr -d ' ')
            [ -z "$cidr_clean" ] && continue
            if [ "$cidr_clean" = "0.0.0.0/0" ]; then
                ip route add 0.0.0.0/1 dev "$IFACE" 2>/dev/null && printf "0.0.0.0/1\n" >> "$ADDED_ROUTES" || true
                ip route add 128.0.0.0/1 dev "$IFACE" 2>/dev/null && printf "128.0.0.0/1\n" >> "$ADDED_ROUTES" || true
            else
                ip route add "$cidr_clean" dev "$IFACE" 2>/dev/null && printf "%s\n" "$cidr_clean" >> "$ADDED_ROUTES" || true
            fi
        done
        IFS="$old_ifs"
    fi

    apply_dns "$dns_list"
    echo "UP"
}

bring_down() {
    if [ -f "$ADDED_ROUTES" ]; then
        while IFS= read -r r || [ -n "$r" ]; do
            [ -n "$r" ] && ip route del "$r" dev "$IFACE" 2>/dev/null || true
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
