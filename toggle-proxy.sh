#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config.env"

# Defaults
PORT=1080
BYPASS_DOMAINS="*.local 169.254/16"
DISABLE_IPV6=true
TAILSCALE_BIN="tailscale"
TAILSCALE_UP_TIMEOUT=30

if [ -f "$CONFIG_FILE" ]; then
    source "$CONFIG_FILE"
else
    echo "Error: $CONFIG_FILE not found"
    echo "Copy config.env.example to config.env and edit it"
    exit 1
fi

# --- Dependency check ---
dep_check() {
    local missing=()
    command -v ssh >/dev/null 2>&1 || missing+=("ssh")
    command -v lsof >/dev/null 2>&1 || missing+=("lsof")
    command -v networksetup >/dev/null 2>&1 || missing+=("networksetup")
    command -v python3 >/dev/null 2>&1 || missing+=("python3")
    command -v "$TAILSCALE_BIN" >/dev/null 2>&1 || missing+=("$TAILSCALE_BIN (TAILSCALE_BIN)")
    # Use timeout(1) if available for tailscale up guard
    command -v timeout >/dev/null 2>&1 || true

    if [ ${#missing[@]} -gt 0 ]; then
        echo "Error: missing dependencies: ${missing[*]}" >&2
        exit 1
    fi
}

# --- Config validation ---
validate_config() {
    local mode="$1"
    if [ -z "${HOST:-}" ]; then
        echo "Error: HOST is not set in config.env" >&2
        exit 1
    fi
    if [ -z "${NETWORK_SERVICE:-}" ]; then
        echo "Error: NETWORK_SERVICE is not set in config.env" >&2
        exit 1
    fi
    if [ "$mode" = "exit" ] && [ -z "${EXIT_NODE:-}" ]; then
        echo "Error: EXIT_NODE is not set in config.env (required for exit mode)" >&2
        exit 1
    fi
}

# --- Network state save/restore (file-based, survives across invocations) ---
STATE_DIR="/tmp/toggle-proxy-${NETWORK_SERVICE// /_}"
SOCKS_STATE_FILE="$STATE_DIR/socks-state.txt"
BYPASS_FILE="$STATE_DIR/bypass.txt"
NETSTATE_FILE="$STATE_DIR/network-state.env"

save_network_state() {
    mkdir -p "$STATE_DIR" || true
    # Record SOCKS proxy state (enabled/disabled + server:port)
    networksetup -getsocksfirewallproxy "$NETWORK_SERVICE" 2>/dev/null > "$SOCKS_STATE_FILE" || true
    # Record bypass domains (raw, one per line)
    networksetup -getproxybypassdomains "$NETWORK_SERVICE" 2>/dev/null > "$BYPASS_FILE" || true
    # Record IPv6 mode
    if [ "$DISABLE_IPV6" = "true" ]; then
        local ipv6_mode
        ipv6_mode=$(networksetup -getinfo "$NETWORK_SERVICE" 2>/dev/null | grep '^IPv6' | head -1 | awk '{print $2}' || echo "Automatic")
        echo "IPV6_MODE=$ipv6_mode" > "$NETSTATE_FILE"
    fi
}

restore_network_state() {
    # Restore SOCKS proxy to saved state
    if [ -f "$SOCKS_STATE_FILE" ]; then
        local socks_enabled socks_server socks_port
        socks_enabled=$(grep -i "^Enabled:" "$SOCKS_STATE_FILE" 2>/dev/null | awk '{print $2}' || true)
        socks_server=$(grep -i "^Server:" "$SOCKS_STATE_FILE" 2>/dev/null | awk '{print $2}' || true)
        socks_port=$(grep -i "^Port:" "$SOCKS_STATE_FILE" 2>/dev/null | awk '{print $2}' || true)
        if echo "$socks_enabled" | grep -qi "Yes" && [ -n "$socks_server" ] && [ -n "$socks_port" ]; then
            networksetup -setsocksfirewallproxy "$NETWORK_SERVICE" "$socks_server" "$socks_port" 2>/dev/null || true
            networksetup -setsocksfirewallproxystate "$NETWORK_SERVICE" on 2>/dev/null || true
        else
            networksetup -setsocksfirewallproxystate "$NETWORK_SERVICE" off 2>/dev/null || true
        fi
    else
        networksetup -setsocksfirewallproxystate "$NETWORK_SERVICE" off 2>/dev/null || true
    fi
    # Restore bypass domains (if saved, use them; if saved is empty, clear them)
    if [ -f "$BYPASS_FILE" ]; then
        local bypass_entries
        bypass_entries=$(tail -n +2 "$BYPASS_FILE" 2>/dev/null | grep -v '^$' || true)
        if [ -n "$bypass_entries" ]; then
            # shellcheck disable=SC2086
            networksetup -setproxybypassdomains "$NETWORK_SERVICE" $bypass_entries 2>/dev/null || true
        else
            networksetup -setproxybypassdomains "$NETWORK_SERVICE" "Empty" 2>/dev/null || true
        fi
    fi
    # Restore IPv6
    if [ "$DISABLE_IPV6" = "true" ] && [ -f "$NETSTATE_FILE" ]; then
        local saved_ipv6
        saved_ipv6=$(grep '^IPV6_MODE=' "$NETSTATE_FILE" | cut -d= -f2 || echo "")
        case "$saved_ipv6" in
            Automatic) networksetup -setv6automatic "$NETWORK_SERVICE" 2>/dev/null || true ;;
            LinkLocal)  networksetup -setv6linklocal "$NETWORK_SERVICE" 2>/dev/null || true ;;
            Off)        networksetup -setv6off "$NETWORK_SERVICE" 2>/dev/null || true ;;
            *)          networksetup -setv6automatic "$NETWORK_SERVICE" 2>/dev/null || true ;;
        esac
    fi
    # Cleanup
    rm -rf "$STATE_DIR" 2>/dev/null || true
}

usage() {
    echo "Usage: $0 [socks|exit]"
    echo "  socks  切換 SSH SOCKS proxy（TCP only，可控 bypass）"
    echo "  exit   切換 Tailscale exit node（TCP+UDP 全系統代理）"
    echo "  (無參數)  同 socks"
    exit 1
}

find_proxy_pids() {
    lsof -tiTCP:"$PORT" -sTCP:LISTEN -nP 2>/dev/null | while IFS= read -r pid; do
        command=$(ps -ww -p "$pid" -o command= 2>/dev/null)
        if [[ "$command" =~ (^|[[:space:]/])ssh([[:space:]]|$) && "$command" =~ -D[[:space:]]*"$PORT"([[:space:]]|$) ]]; then
            printf '%s\n' "$pid"
        fi
    done | sort -u
}

ensure_tailscale_up() {
    if ! $TAILSCALE_BIN status --json 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); exit(0 if d.get('BackendState')=='Running' else 1)" 2>/dev/null; then
        echo "Starting Tailscale..."
        if command -v timeout >/dev/null 2>&1; then
            timeout "$TAILSCALE_UP_TIMEOUT" $TAILSCALE_BIN up --accept-routes --accept-dns=false 2>&1 || {
                echo "Error: tailscale up timed out or failed after ${TAILSCALE_UP_TIMEOUT}s" >&2
                exit 1
            }
        else
            $TAILSCALE_BIN up --accept-routes --accept-dns=false 2>&1 || {
                echo "Error: tailscale up failed" >&2
                exit 1
            }
        fi
        local wait_seconds=0
        until $TAILSCALE_BIN status --json 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); exit(0 if d.get('BackendState')=='Running' else 1)" 2>/dev/null; do
            wait_seconds=$((wait_seconds + 1))
            if [ "$wait_seconds" -ge "$TAILSCALE_UP_TIMEOUT" ]; then
                echo "Error: Tailscale did not start within ${TAILSCALE_UP_TIMEOUT}s" >&2
                exit 1
            fi
            echo "Waiting for Tailscale (${wait_seconds}s)..."
            sleep 1
        done
        echo "Tailscale connected"
    fi
}

disable_ipv6() {
    networksetup -setv6off "$NETWORK_SERVICE" 2>/dev/null && echo "IPv6 disabled for proxy" || {
        echo "Warning: could not disable IPv6 on $NETWORK_SERVICE" >&2
    }
}

start_socks() {
    ensure_tailscale_up
    save_network_state

    echo "Starting SSH SOCKS proxy via $HOST..."
    ssh -o "RemoteCommand=none" -o "RequestTTY=no" \
        -o "ProxyJump=none" \
        -o "Compression=no" \
        -o "IPQoS=lowdelay" \
        -o "ServerAliveInterval=10" \
        -o "ServerAliveCountMax=2" \
        -o "TCPKeepAlive=yes" \
        -o "StrictHostKeyChecking=accept-new" \
        -o "LogLevel=ERROR" \
        -D "$PORT" -N -f \
        -o ExitOnForwardFailure=yes \
        -o ConnectTimeout=10 \
        -o BatchMode=yes \
        "$HOST"

    if [ $? -eq 0 ]; then
        if [ "$DISABLE_IPV6" = "true" ]; then
            disable_ipv6
        fi
        networksetup -setsocksfirewallproxy "$NETWORK_SERVICE" 127.0.0.1 "$PORT" || {
            echo "Error: failed to set SOCKS proxy" >&2
            stop_socks
            exit 1
        }
        networksetup -setproxybypassdomains "$NETWORK_SERVICE" $BYPASS_DOMAINS || {
            echo "Warning: failed to set bypass domains" >&2
        }
        networksetup -setsocksfirewallproxystate "$NETWORK_SERVICE" on || {
            echo "Error: failed to enable SOCKS proxy" >&2
            stop_socks
            exit 1
        }
        echo "Proxy ON (SOCKS5 127.0.0.1:$PORT -> $HOST)"
    else
        echo "Error: failed to connect to $HOST" >&2
        restore_network_state
        exit 1
    fi
}

stop_socks() {
    local had_process=false
    PROXY_PIDS=$(find_proxy_pids)
    if [ -n "$PROXY_PIDS" ]; then
        had_process=true
        echo "Stopping SSH SOCKS proxy..."
        for pid in $PROXY_PIDS; do
            kill "$pid" 2>/dev/null || true
            for i in {1..10}; do
                if ! kill -0 "$pid" 2>/dev/null; then
                    break
                fi
                sleep 0.5
            done
        done
    fi
    restore_network_state
    if [ "$had_process" = true ]; then
        echo "SOCKS proxy OFF"
    fi
}

clear_socks_system_proxy() {
    # 僅清理 system proxy 設定（不 kill SSH process），用於 exit 模式
    local changed=false
    if networksetup -getsocksfirewallproxy "$NETWORK_SERVICE" 2>/dev/null | grep -qi "Enabled: Yes"; then
        networksetup -setsocksfirewallproxystate "$NETWORK_SERVICE" off && changed=true
    fi
    if [ "$DISABLE_IPV6" = "true" ]; then
        networksetup -setv6automatic "$NETWORK_SERVICE" 2>/dev/null && changed=true
    fi
    if [ "$changed" = true ]; then
        echo "System proxy settings cleared for exit node mode"
    fi
}

is_socks_on() {
    [ -n "$(find_proxy_pids)" ]
}

is_socks_alive() {
    curl -s --max-time 5 --proxy socks5h://127.0.0.1:"$PORT" \
        -o /dev/null -w "%{http_code}" \
        --connect-timeout 3 https://ifconfig.co/ 2>/dev/null | grep -q '^[23]'
}

is_exit_node_active() {
    $TAILSCALE_BIN status --json 2>/dev/null | python3 -c "import sys,json; d=json.load(sys.stdin); e=d.get('ExitNodeStatus',{}); sys.exit(0 if e and e.get('ID') else 1)" 2>/dev/null
}

start_exit_node() {
    ensure_tailscale_up

    echo "Enabling Tailscale exit node: $EXIT_NODE..."
    $TAILSCALE_BIN set --exit-node="$EXIT_NODE" --exit-node-allow-lan-access=true || {
        echo "Error: failed to set exit node" >&2
        exit 1
    }
    echo "Exit node ON (all traffic -> $EXIT_NODE)"
}

stop_exit_node() {
    echo "Disabling Tailscale exit node..."
    $TAILSCALE_BIN set --exit-node= || {
        echo "Error: failed to disable exit node" >&2
        exit 1
    }
    echo "Exit node OFF"
}

dep_check
MODE="${1:-socks}"

case "$MODE" in
    socks)
        validate_config socks
        if is_socks_on; then
            if is_socks_alive; then
                stop_socks
            else
                # 行程在但已失效，先清理再重啟
                echo "SOCKS proxy stale, restarting..."
                stop_socks
                start_socks
            fi
        else
            # 如果 exit node 開著，先關掉（兩個不要同時開）
            if is_exit_node_active; then
                stop_exit_node
            fi
            start_socks
        fi
        ;;
    exit)
        validate_config exit
        if is_exit_node_active; then
            stop_exit_node
        else
            # 先清理 SOCKS 行程和 system proxy 設定
            if is_socks_on; then
                stop_socks
            else
                clear_socks_system_proxy
            fi
            start_exit_node
        fi
        ;;
    *)
        usage
        ;;
esac
