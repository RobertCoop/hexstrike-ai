#!/usr/bin/env bash
###############################################################################
# vpn-up.sh — route the container's OUTBOUND traffic through a WireGuard tunnel
# while keeping the published front-end port reachable (split / policy routing).
#
# Two providers are supported, chosen automatically:
#
#   * Mullvad  (MULLVAD_ACCOUNT / MULLVAD_PRIVATE_KEY): registers or reuses a
#     WireGuard key via the Mullvad API and selects a relay by location.
#   * Generic WireGuard (WIREGUARD_CONF / WG_* vars): any provider. Point it at
#     a standard wg-quick .conf file, or pass the fields directly as env vars.
#
# Called by entrypoint.sh before the app starts. No-op if no VPN is configured
# (container then runs with normal, untunneled egress).
#
# Selection precedence:  generic WireGuard  >  Mullvad  >  no VPN.
#
# --- Generic WireGuard env --------------------------------------------------
#   WIREGUARD_CONF     Path to a wg-quick .conf (e.g. /config/wireguard/wg0.conf).
#                      [Interface] PrivateKey/Address/DNS/MTU and [Peer]
#                      PublicKey/Endpoint/AllowedIPs/PersistentKeepalive are read.
#   WG_PRIVATE_KEY     Client private key            (overrides conf Interface.PrivateKey)
#   WG_ADDRESS         Client tunnel address w/ CIDR (overrides conf Interface.Address)
#   WG_PEER_PUBLIC_KEY Server public key             (overrides conf Peer.PublicKey)
#   WG_ENDPOINT        host:port of the server       (overrides conf Peer.Endpoint)
#   WG_DNS             In-tunnel DNS server          (overrides conf Interface.DNS)
#   WG_MTU             Interface MTU (default 1380)
#   WG_KEEPALIVE       PersistentKeepalive seconds (default 25)
#   WG_ALLOWED_IPS     Peer AllowedIPs (default 0.0.0.0/0 = full tunnel)
#   NOTE: IPv4-only. IPv6 Address/AllowedIPs lines are ignored and v6 egress is
#         blocked by the kill switch to avoid leaks.
#
# --- Mullvad env ------------------------------------------------------------
#   MULLVAD_ACCOUNT     Mullvad account number. Required to register a key.
#   MULLVAD_LOCATION    Country code (default "ca"), city code, or relay hostname.
#   MULLVAD_PRIVATE_KEY / MULLVAD_ADDRESS
#                       Reuse a pre-registered key + tunnel address.
#   MULLVAD_DNS         In-tunnel DNS (default 10.64.0.1 = Mullvad).
#
# --- Common env -------------------------------------------------------------
#   VPN_KILLSWITCH      1 (default) = drop any egress not via the tunnel.
#                       (MULLVAD_KILLSWITCH still honored for back-compat.)
#   MCPO_PORT           Published port whose inbound replies bypass the VPN
#                       (default 8000; read from the environment).
#   VPN_WATCHDOG / VPN_WATCHDOG_INTERVAL   auto-reconnect (on / 30s).
#
# Requires: NET_ADMIN, the host's wireguard kernel module, wireguard-tools,
#           iproute2, iptables, curl, jq.
###############################################################################
set -euo pipefail
log() { echo "[vpn] $*"; }

# --- Mode selection ---------------------------------------------------------
if [ -n "${WIREGUARD_CONF:-}" ] || [ -n "${WG_PRIVATE_KEY:-}" ]; then
    MODE="wireguard"
elif [ -n "${MULLVAD_ACCOUNT:-}" ] || [ -n "${MULLVAD_PRIVATE_KEY:-}" ]; then
    MODE="mullvad"
else
    log "no VPN configured (set MULLVAD_ACCOUNT, or WIREGUARD_CONF / WG_*) — running WITHOUT VPN (outbound traffic is NOT tunneled)"
    exit 0
fi
log "provider: $MODE"

# Common tunables (some overridden per provider below).
MCPO_PORT="${MCPO_PORT:-8000}"
KILLSWITCH="${VPN_KILLSWITCH:-${MULLVAD_KILLSWITCH:-1}}"
MTU="${WG_MTU:-1380}"
KEEPALIVE="${WG_KEEPALIVE:-25}"
ALLOWED="${WG_ALLOWED_IPS:-0.0.0.0/0}"
MARK="0x1"
TABLE="100"

# Globals set by the setup/resolve steps and consumed by apply_tunnel:
#   PRIV ADDR4 DNS                 (credentials/interface)
#   RHOST RIP RPORT RPUB           (peer)
#   ORIG_GW ORIG_IF DOCKER_NET     (original egress, discovered in apply_tunnel)
PRIV=""; ADDR4=""; DNS=""; RHOST=""; RIP=""; RPORT=""; RPUB=""
WG_RESOLVED_IP=""    # cached endpoint IP (resolved once, before the kill switch)

# ---------------------------------------------------------------------------
# wg-quick .conf reader: wg_conf_get SECTION KEY FILE -> trimmed value (or empty)
# ---------------------------------------------------------------------------
wg_conf_get() {
    [ -f "$3" ] || return 0
    awk -v sect="[$1]" -v key="$2" '
        /^[[:space:]]*\[/ { s=$0; gsub(/[[:space:]]/,"",s); insect=(s==sect)?1:0; next }
        insect {
            line=$0; sub(/#.*/,"",line)
            n=index(line,"=")
            if (n>0) {
                k=substr(line,1,n-1); v=substr(line,n+1)
                gsub(/^[[:space:]]+|[[:space:]]+$/,"",k)
                gsub(/^[[:space:]]+|[[:space:]]+$/,"",v)
                if (tolower(k)==tolower(key)) { print v; exit }
            }
        }' "$3"
}

# first IPv4 (keeps /CIDR) out of a comma-separated address/list, else empty
first_ipv4() { printf '%s' "$1" | tr ',' '\n' | sed 's/^[[:space:]]*//' | grep -E '^[0-9]+\.' | head -1 || true; }

# ===========================================================================
# SETUP (once, before the kill switch): obtain credentials + fixed peer info.
# Needs normal egress, so it runs before any routing/kill-switch changes.
# ===========================================================================
if [ "$MODE" = "mullvad" ]; then
    ACCOUNT="${MULLVAD_ACCOUNT:-}"
    LOCATION="${MULLVAD_LOCATION:-ca}"
    DNS="${MULLVAD_DNS:-10.64.0.1}"
    RPORT="51820"
    API="https://api.mullvad.net"

    # Precedence: explicit env (MULLVAD_PRIVATE_KEY/ADDRESS) > persisted state
    # file > fresh registration. Mullvad caps WireGuard keys per account, so
    # registering a NEW key on every start eventually fails ("too many keys").
    STATE_DIR="${MULLVAD_STATE_DIR:-/var/lib/hexstrike/mullvad}"
    KEY_FILE="$STATE_DIR/private.key"
    ADDR_FILE="$STATE_DIR/address"
    if [ -n "${MULLVAD_PRIVATE_KEY:-}" ] && [ -n "${MULLVAD_ADDRESS:-}" ]; then
        PRIV="$MULLVAD_PRIVATE_KEY"; ADDR="$MULLVAD_ADDRESS"
        log "using provided WireGuard key + address from env (no registration)"
    elif [ -s "$KEY_FILE" ] && [ -s "$ADDR_FILE" ]; then
        PRIV="$(cat "$KEY_FILE")"; ADDR="$(cat "$ADDR_FILE")"
        log "reusing persisted WireGuard key + address from $STATE_DIR (no registration)"
    else
        [ -n "$ACCOUNT" ] || { log "ERROR: MULLVAD_ACCOUNT required to register a key"; exit 1; }
        PRIV="$(wg genkey)"; PUB="$(printf '%s' "$PRIV" | wg pubkey)"
        log "registering new WireGuard key with Mullvad..."
        ADDR="$(curl -sSf --retry 3 --retry-delay 2 --max-time 30 \
                     "$API/wg" -d account="$ACCOUNT" --data-urlencode pubkey="$PUB")" \
            || { log "ERROR: Mullvad key registration failed (bad/expired account?)"; exit 1; }
        if mkdir -p "$STATE_DIR" 2>/dev/null; then
            if ( umask 077; printf '%s' "$PRIV" > "$KEY_FILE" && printf '%s' "$ADDR" > "$ADDR_FILE" ); then
                log "persisted WireGuard key to $STATE_DIR (will be reused on restart)"
            else
                log "WARN: could not write WireGuard key to $STATE_DIR — will re-register next start"
            fi
        else
            log "WARN: $STATE_DIR not writable — mount a volume there to persist the key across restarts"
        fi
    fi
    ADDR4="$(first_ipv4 "$ADDR")"
    [ -n "$ADDR4" ] || { log "ERROR: no IPv4 tunnel address from Mullvad (got: $ADDR)"; exit 1; }

else  # generic WireGuard
    CONF="${WIREGUARD_CONF:-}"
    [ -z "$CONF" ] || [ -f "$CONF" ] || { log "ERROR: WIREGUARD_CONF=$CONF not found"; exit 1; }
    PRIV="${WG_PRIVATE_KEY:-$(wg_conf_get Interface PrivateKey "$CONF")}"
    ADDR_RAW="${WG_ADDRESS:-$(wg_conf_get Interface Address "$CONF")}"
    RPUB="${WG_PEER_PUBLIC_KEY:-$(wg_conf_get Peer PublicKey "$CONF")}"
    EP="${WG_ENDPOINT:-$(wg_conf_get Peer Endpoint "$CONF")}"
    DNS="${WG_DNS:-$(wg_conf_get Interface DNS "$CONF")}"
    DNS="$(first_ipv4 "${DNS:-}")"   # keep only a v4 DNS (may be empty)
    # conf-provided MTU/keepalive/allowed-ips as fallbacks (env already applied)
    [ -n "${WG_MTU:-}" ]         || { v="$(wg_conf_get Interface MTU "$CONF")";              [ -n "$v" ] && MTU="$v"; }
    [ -n "${WG_KEEPALIVE:-}" ]   || { v="$(wg_conf_get Peer PersistentKeepalive "$CONF")";    [ -n "$v" ] && KEEPALIVE="$v"; }
    [ -n "${WG_ALLOWED_IPS:-}" ] || { v="$(wg_conf_get Peer AllowedIPs "$CONF")";             [ -n "$v" ] && ALLOWED="$v"; }

    [ -n "$PRIV" ] || { log "ERROR: WireGuard PrivateKey missing (set WG_PRIVATE_KEY or Interface.PrivateKey)"; exit 1; }
    [ -n "$RPUB" ] || { log "ERROR: WireGuard peer PublicKey missing (set WG_PEER_PUBLIC_KEY or Peer.PublicKey)"; exit 1; }
    [ -n "$EP" ]   || { log "ERROR: WireGuard Endpoint missing (set WG_ENDPOINT or Peer.Endpoint)"; exit 1; }
    ADDR4="$(first_ipv4 "$ADDR_RAW")"
    [ -n "$ADDR4" ] || { log "ERROR: no IPv4 in WireGuard Address ($ADDR_RAW)"; exit 1; }
    # Full tunnel: AllowedIPs is honored, but the split-routing below assumes
    # everything-via-tunnel; keep only the v4 default unless the user narrowed it.
    case "$ALLOWED" in *0.0.0.0/0*) ALLOWED="0.0.0.0/0";; esac

    # Endpoint host:port. Resolve a hostname to an IP ONCE, now (before the kill
    # switch cuts DNS). The routing pin + kill switch need a literal IP.
    RPORT="${EP##*:}"; RHOST="${EP%:*}"
    case "$RHOST" in
        *[a-zA-Z]*) RIP="$(getent ahostsv4 "$RHOST" 2>/dev/null | awk '{print $1; exit}')" ;;
        *)          RIP="$RHOST" ;;
    esac
    [ -n "$RIP" ] || { log "ERROR: cannot resolve WireGuard endpoint host '$RHOST'"; exit 1; }
    WG_RESOLVED_IP="$RIP"
    log "endpoint $RHOST:$RPORT -> $RIP ; allowed-ips $ALLOWED"
fi

# ---------------------------------------------------------------------------
# resolve_peer — (re)select the peer for this attempt. Mullvad picks a relay by
# location each time (so reconnects can move to a working relay); generic mode
# reuses the fixed, already-resolved endpoint. Sets RHOST/RIP/RPORT/RPUB.
# ---------------------------------------------------------------------------
resolve_peer() {
    if [ "$MODE" = "mullvad" ]; then
        # Effective location: a persisted runtime choice (set by `newip <loc>`)
        # overrides the baseline MULLVAD_LOCATION, so a location change requested
        # at runtime also sticks for the watchdog's later reconnects.
        local _loc
        _loc="$(cat "$STATE_DIR/current_location" 2>/dev/null || true)"
        [ -n "$_loc" ] || _loc="$LOCATION"
        log "selecting Mullvad WireGuard relay for location '$_loc'..."
        curl -sSf --retry 3 --retry-delay 2 --max-time 30 \
             "$API/public/relays/wireguard/v1/" -o /tmp/mullvad-relays.json \
            || { log "ERROR: could not fetch Mullvad relay list"; return 1; }
        # All relays matching the location (hostname > country > city), deduped.
        mapfile -t _relays < <(jq -r --arg loc "$_loc" '
            [ .countries[] as $c | $c.cities[] as $ci | $ci.relays[]
              | {hostname, ip: .ipv4_addr_in, pub: .public_key, cc: $c.code, city: $ci.code} ]
            | ( map(select(.hostname == $loc))
              + map(select(.cc      == $loc))
              + map(select(.city    == $loc)) )
            | unique_by(.hostname)
            | .[] | "\(.hostname) \(.ip) \(.pub)"' /tmp/mullvad-relays.json)
        [ "${#_relays[@]}" -gt 0 ] || { log "ERROR: no Mullvad relay matches location '$_loc'"; return 1; }
        # Rotate the exit IP: pick a relay DIFFERENT from the current one, at
        # random. This makes every reconnect / `newip` land on a fresh Mullvad
        # exit IP. The current relay is persisted so rotation holds across
        # restarts too. If only one relay matches the location, reuse it.
        local _cur _pool=() _line _h
        _cur="$(cat "$STATE_DIR/current_relay" 2>/dev/null || true)"
        for _line in "${_relays[@]}"; do
            [ -n "$_line" ] || continue
            _h="${_line%% *}"
            [ "$_h" = "$_cur" ] || _pool+=("$_line")
        done
        [ "${#_pool[@]}" -gt 0 ] || _pool=("${_relays[@]}")
        SEL="${_pool[$((RANDOM % ${#_pool[@]}))]}"
        RHOST="${SEL%% *}"; _r="${SEL#* }"; RIP="${_r%% *}"; RPUB="${_r#* }"; RPORT="51820"
        ( umask 077; printf '%s' "$RHOST" > "$STATE_DIR/current_relay" ) 2>/dev/null || true
        log "relay: $RHOST ($RIP)  [${#_relays[@]} candidate(s) for '$_loc']"
    else
        # Fixed endpoint; reuse the IP resolved during setup (DNS is gone once
        # the kill switch is up, so never re-resolve here).
        RIP="$WG_RESOLVED_IP"
        log "peer: $RHOST ($RIP:$RPORT)"
    fi
}

# ---------------------------------------------------------------------------
# apply_tunnel — provider-agnostic: (re)establish wg0 + split routing + kill
# switch using the globals above. Idempotent; safe to call at start AND from
# the watchdog. Discovers/refreshes ORIG_GW/ORIG_IF/DOCKER_NET.
#
# The public entry point holds a lock so a manual `newip`/`reconnect` can't
# tear down wg0 at the same instant the watchdog does (which could otherwise
# leave egress kill-switched). Globals set by _apply_tunnel persist (it is a
# function, not a subshell).
# ---------------------------------------------------------------------------
apply_tunnel() {
    exec 8>/run/vpn-up.lock
    flock -w 30 8 2>/dev/null || log "WARN: proceeding without vpn lock"
    _apply_tunnel; local _rc=$?
    flock -u 8 2>/dev/null || true
    return "$_rc"
}
_apply_tunnel() {
    resolve_peer || return 1

    # Discover the original (docker bridge) egress. Read the fwmark table first
    # (survives after default -> wg0), then fall back to the live default route.
    ORIG_GW="$(ip route show default table "$TABLE" 2>/dev/null | awk '/default/{print $3; exit}')"
    ORIG_IF="$(ip route show default table "$TABLE" 2>/dev/null | awk '/default/{print $5; exit}')"
    [ -n "$ORIG_GW" ] || ORIG_GW="$(ip route show default | awk '/default/{print $3; exit}')"
    [ -n "$ORIG_IF" ] || ORIG_IF="$(ip route show default | awk '/default/{print $5; exit}')"
    DOCKER_NET="$(ip -o -4 route show scope link dev "$ORIG_IF" | awk '{print $1; exit}')"
    [ -n "$ORIG_GW" ] && [ -n "$ORIG_IF" ] || { log "ERROR: cannot determine original gateway"; return 1; }
    log "original egress: gw=$ORIG_GW dev=$ORIG_IF subnet=$DOCKER_NET"

    sysctl -w net.ipv4.conf.all.src_valid_mark=1 >/dev/null 2>&1 || true
    sysctl -w net.ipv4.conf.all.rp_filter=2      >/dev/null 2>&1 || true

    # WireGuard interface (manual = no wg-quick hijack of routes).
    ip link del wg0 2>/dev/null || true
    ip link add wg0 type wireguard
    wg set wg0 private-key <(printf '%s' "$PRIV") \
        peer "$RPUB" endpoint "$RIP:$RPORT" allowed-ips "$ALLOWED" persistent-keepalive "$KEEPALIVE"
    ip -4 address add "$ADDR4" dev wg0
    ip link set mtu "$MTU" up dev wg0

    # Routing: pin the encrypted outer packets to the real iface (no recursion),
    # send everything else through wg0, and route replies to inbound connections
    # on the published port back out the original gateway (marked conntrack).
    ip route replace "$RIP/32" via "$ORIG_GW" dev "$ORIG_IF"
    ip route replace default dev wg0
    ip route replace default via "$ORIG_GW" dev "$ORIG_IF" table "$TABLE"
    ip rule add fwmark "$MARK" table "$TABLE" priority 100 2>/dev/null || true
    ip rule add to "$DOCKER_NET" table "$TABLE" priority 90 2>/dev/null || true
    iptables -t mangle -C PREROUTING -i "$ORIG_IF" -p tcp --dport "$MCPO_PORT" -j CONNMARK --set-mark "$MARK" 2>/dev/null \
        || iptables -t mangle -A PREROUTING -i "$ORIG_IF" -p tcp --dport "$MCPO_PORT" -j CONNMARK --set-mark "$MARK"
    iptables -t mangle -C OUTPUT -j CONNMARK --restore-mark 2>/dev/null \
        || iptables -t mangle -A OUTPUT -j CONNMARK --restore-mark

    # DNS through the tunnel (prevent using the host/embedded resolver). Only
    # override when we have an in-tunnel DNS; otherwise leave resolv.conf (all
    # queries still traverse wg0 under a full tunnel).
    if [ -n "$DNS" ]; then
        cp -f /etc/resolv.conf /etc/resolv.conf.orig 2>/dev/null || true
        printf 'nameserver %s\n' "$DNS" > /etc/resolv.conf
    fi

    # Kill switch: block any egress that is not the tunnel.
    if [ "$KILLSWITCH" = "1" ]; then
        iptables -C OUTPUT -o lo -j ACCEPT 2>/dev/null || iptables -A OUTPUT -o lo -j ACCEPT
        iptables -C OUTPUT -o wg0 -j ACCEPT 2>/dev/null || iptables -A OUTPUT -o wg0 -j ACCEPT
        iptables -C OUTPUT -d "$DOCKER_NET" -j ACCEPT 2>/dev/null || iptables -A OUTPUT -d "$DOCKER_NET" -j ACCEPT
        iptables -C OUTPUT -p udp -d "$RIP" --dport "$RPORT" -j ACCEPT 2>/dev/null || iptables -A OUTPUT -p udp -d "$RIP" --dport "$RPORT" -j ACCEPT
        iptables -C OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || iptables -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
        iptables -C OUTPUT -j DROP 2>/dev/null || iptables -A OUTPUT -j DROP
        if command -v ip6tables >/dev/null 2>&1; then
            ip6tables -C OUTPUT -o lo -j ACCEPT 2>/dev/null || ip6tables -A OUTPUT -o lo -j ACCEPT 2>/dev/null || true
            ip6tables -C OUTPUT -j DROP 2>/dev/null || ip6tables -A OUTPUT -j DROP 2>/dev/null || true
        fi
        log "kill switch enabled (non-tunnel egress blocked)"
    fi

    # Wait for the handshake.
    for _ in $(seq 1 15); do
        hs="$(wg show wg0 latest-handshakes 2>/dev/null | awk '{print $2}')"
        [ -n "${hs:-}" ] && [ "$hs" != "0" ] && { log "handshake established"; break; }
        sleep 1
    done
    log "VPN up — outbound egress via $RHOST ($RIP:$RPORT). Tunnel addr $ADDR4."
}

# "reconnect" mode: only (re)establish, no watchdog (for an external watchdog).
# "newip" mode: request a fresh Mullvad exit IP — re-establish onto a different
# relay (resolve_peer rotates) and report the before/after exit IP. Both run the
# setup above first, so the persisted key is reused (no new key registration).
#   docker exec <container> vpn-newip
if [ "${1:-}" = "reconnect" ] || [ "${1:-}" = "newip" ]; then
    if [ "${1:-}" = "newip" ]; then
        [ "$MODE" = "mullvad" ] || { log "newip: relay rotation is Mullvad-only (a generic WireGuard tunnel has one fixed endpoint)"; exit 1; }
        # Optional location override ($2): a country code (e.g. "us"), city code,
        # or relay hostname. Persisted so it also holds for later reconnects.
        if [ -n "${2:-}" ]; then
            mkdir -p "$STATE_DIR" 2>/dev/null || true
            ( umask 077; printf '%s' "$2" > "$STATE_DIR/current_location" ) 2>/dev/null || true
            log "newip: exit location set to '$2'"
        fi
        _old_ip="$(curl -sf --max-time 8 https://am.i.mullvad.net/ip 2>/dev/null || true)"
    fi
    apply_tunnel || { log "ERROR: ${1} failed"; exit 1; }
    if [ "${1:-}" = "newip" ]; then
        _new_ip="$(curl -sf --max-time 8 https://am.i.mullvad.net/ip 2>/dev/null || true)"
        _eff_loc="$(cat "$STATE_DIR/current_location" 2>/dev/null || echo "$LOCATION")"
        log "🔄 new exit IP: ${_old_ip:-unknown} -> ${_new_ip:-unknown}  (relay $RHOST, location $_eff_loc)"
        printf 'old_ip=%s\nnew_ip=%s\nrelay=%s\nlocation=%s\n' "${_old_ip:-unknown}" "${_new_ip:-unknown}" "$RHOST" "$_eff_loc"
    fi
    exit 0
fi

apply_tunnel || { log "ERROR: initial tunnel bring-up failed"; exit 1; }

# ---------------------------------------------------------------------------
# Watchdog: auto-reconnect if the tunnel goes stale. A dead tunnel + kill
# switch means zero egress, so recovery here keeps a long-lived pentest alive.
#   VPN_WATCHDOG           1 (default) = on, 0 = off
#   VPN_WATCHDOG_INTERVAL  seconds between checks (default 30)
# ---------------------------------------------------------------------------
watchdog_loop() {
    local interval="${VPN_WATCHDOG_INTERVAL:-30}"
    local stale_after=150 fails=0
    while sleep "$interval"; do
        local now newest age
        now="$(date +%s)"
        newest="$(wg show wg0 latest-handshakes 2>/dev/null | awk '{print $2}' | sort -rn | head -1)"
        age=$(( now - ${newest:-0} ))
        if [ "${newest:-0}" != "0" ] && [ "$age" -lt "$stale_after" ]; then
            fails=0; continue
        fi
        fails=$((fails + 1))
        log "watchdog: tunnel stale (handshake age=${age}s, strike ${fails})"
        if [ "$fails" -le 2 ]; then
            wg set wg0 peer "$RPUB" endpoint "$RIP:$RPORT" 2>/dev/null || true
            [ -n "$DNS" ] && ping -c1 -W3 -I wg0 "$DNS" >/dev/null 2>&1 || true
        else
            log "watchdog: full re-establish"
            apply_tunnel && fails=0 || log "watchdog: re-establish failed, will retry"
        fi
    done
}
if [ "${VPN_WATCHDOG:-1}" = "1" ]; then
    watchdog_loop &
    log "watchdog started (interval ${VPN_WATCHDOG_INTERVAL:-30}s)"
fi
