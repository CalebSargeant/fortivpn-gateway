#!/bin/bash

echo "VPN Container Starting..."

# Configuration
VPN_GATEWAY="${VPN_GATEWAY}"
VPN_PORT="${VPN_PORT:-443}"
TRUSTED_CERT="${TRUSTED_CERT}"
COOKIE_FILE="/shared/vpn_cookie.txt"
CONFIG_FILE="/tmp/openfortivpn.conf"

# Reconnection settings
MIN_BACKOFF=30        # Start with 30 seconds
MAX_BACKOFF=900       # Max 15 minutes between retries
BACKOFF_MULTIPLIER=2  # Double the wait time on each failure
MAX_RETRIES=0         # 0 = infinite retries
STABLE_SESSION_SECONDS=300  # A session that lasted this long ended, it did not fail
RETRY_COUNT=0
CURRENT_BACKOFF=$MIN_BACKOFF

# VPN interface wait timeout (in seconds)
VPN_INTERFACE_WAIT_TIMEOUT=30

# NAT setup tracking flag
NAT_CONFIGURED=false

# Validate required environment variables
if [ -z "$VPN_GATEWAY" ]; then
    echo "ERROR: VPN_GATEWAY environment variable is required"
    exit 1
fi

echo "VPN Gateway: ${VPN_GATEWAY}:${VPN_PORT}"

# Create openfortivpn configuration file
create_config() {
    cat > "$CONFIG_FILE" << EOF
host = ${VPN_GATEWAY}
port = ${VPN_PORT}
set-routes = 1
set-dns = 1
pppd-use-peerdns = 1
EOF

    # Add trusted cert if provided
    if [ -n "$TRUSTED_CERT" ]; then
        echo "trusted-cert = ${TRUSTED_CERT}" >> "$CONFIG_FILE"
    fi
}

# Wait for a fresh cookie file
wait_for_cookie() {
    echo "Waiting for cookie file..."
    while [ ! -f "$COOKIE_FILE" ]; do
        sleep 2
    done
    echo "Cookie file found!"
}

# Detect active VPN interface
get_active_vpn_interface() {
    # Check for any ppp interface that is UP (ppp0, ppp1, ppp2, etc.)
    # Use 'ip link show up' to list only UP interfaces, then filter for ppp
    # Example matching line: "3: ppp1: <POINTOPOINT,MULTICAST,NOARP,UP,LOWER_UP>"
    local ppp_interface=$(ip link show up | awk '/^[0-9]+: ppp[0-9]+:/ {sub(/:/, "", $2); print $2; exit}')
    if [ -n "$ppp_interface" ]; then
        echo "$ppp_interface"
        return 0
    fi
    
    # Fallback to tun0 if no ppp interface found
    if ip link show tun0 2>/dev/null | grep -q "UP"; then
        echo "tun0"
        return 0
    fi
    return 1
}

# Add a rule at the top of raw PREROUTING unless it is there already.
add_raw_rule() {
    iptables -t raw -C PREROUTING "$@" 2>/dev/null || iptables -t raw -I PREROUTING "$@"
}

# Let hosts bridged on this node's LAN bridge use the tunnel. A VM or pod with a leg on the
# bridge reaches the tunnel through the router, so its packets cross this node twice: bridged
# out to the router, then routed back in and into the tunnel. br_netfilter (k3s turns it on)
# runs conntrack on the bridged pass, and the routed pass reuses that entry, whose NAT was
# settled when nothing matched: MASQUERADE never runs, and the packets leave the tunnel with
# their LAN address. Not tracking the bridged pass, both ways, lets the routed pass be tracked
# and NATed on its own. Only between allowed sources and the tunnel's routes, so the rest of
# the bridge's traffic is tracked as before.
setup_bridge_hairpin() {
    local vpn_interface=$1
    local bridge=$VPN_LAN_BRIDGE

    if [ ! -d "/sys/class/net/$bridge/bridge" ]; then
        echo "WARNING: $bridge is not a bridge on this node, skipping the bridged hairpin rules"
        return 0
    fi

    # openfortivpn adds its routes just after the interface comes up: wait until they settle.
    # The ppp peer's route (proto kernel) is there before them, so it doesn't count.
    local previous=-1 current tries=0
    while [ $tries -lt 30 ]; do
        current=$(ip -4 route show dev "$vpn_interface" | grep -vc -e '^default' -e ' proto kernel ')
        if [ "$current" -gt 0 ] && [ "$current" -eq "$previous" ]; then
            break
        fi
        previous=$current
        sleep 1
        tries=$((tries + 1))
    done

    if ! ipset create fortivpn-sources hash:net -exist; then
        echo "WARNING: ipset is not usable here (ip_set module not loaded?), skipping the bridged hairpin rules"
        return 0
    fi
    ipset flush fortivpn-sources
    for src in $VPN_ALLOWED_SOURCES; do
        ipset add fortivpn-sources "$src" -exist
    done

    ipset create fortivpn-routes hash:net -exist
    ipset flush fortivpn-routes
    ip -4 route show dev "$vpn_interface" \
        | awk '$1 != "default" && !/ proto kernel / {print $1}' \
        | while read -r net; do ipset add fortivpn-routes "$net" -exist; done

    # Out: from a VM's port (the bridge CNI names them veth*) towards the router.
    # Back: from the uplink to the VM, for flows the router sends somewhere else.
    local out=(-i "$bridge" -m physdev --physdev-in "veth+"
        -m set --match-set fortivpn-sources src -m set --match-set fortivpn-routes dst
        -m addrtype ! --dst-type LOCAL -j CT --notrack)
    local back=(-i "$bridge" -m physdev ! --physdev-in "veth+"
        -m set --match-set fortivpn-routes src -m set --match-set fortivpn-sources dst
        -m addrtype ! --dst-type LOCAL -j CT --notrack)
    if ! add_raw_rule "${out[@]}" || ! add_raw_rule "${back[@]}"; then
        echo "WARNING: could not add the bridged hairpin rules, the fix is not active"
        return 0
    fi

    local routes
    routes=$(ipset list -t fortivpn-routes | awk -F': ' '/^Number of entries/ {print $2}')
    echo "Bridged hairpin on $bridge: $routes routes of $vpn_interface, sources $VPN_ALLOWED_SOURCES"
}

# Remove every FORWARD jump to VPN_SOURCES whose output interface is not listed in the arguments.
prune_vpn_sources_jumps() {
    local rule keep
    local -a parts
    while IFS= read -r rule; do
        read -ra parts <<< "$rule"
        # Only the form this script creates: -A FORWARD -o <iface> -j VPN_SOURCES
        [ "${#parts[@]}" -eq 6 ] && [ "${parts[0]}" = "-A" ] && [ "${parts[1]}" = "FORWARD" ] \
            && [ "${parts[2]}" = "-o" ] && [ "${parts[4]}" = "-j" ] && [ "${parts[5]}" = "VPN_SOURCES" ] || continue
        for keep in "$@"; do
            [ "$keep" = "${parts[3]}" ] && continue 2
        done
        iptables -t mangle -D FORWARD -o "${parts[3]}" -j VPN_SOURCES 2>/dev/null
    done < <(iptables -t mangle -S FORWARD 2>/dev/null)
}

# Drop the VPN_SOURCES chain and its jumps, left by a previous run (the host mangle table outlives the pod).
remove_vpn_sources_chain() {
    prune_vpn_sources_jumps
    iptables -t mangle -F VPN_SOURCES 2>/dev/null && iptables -t mangle -X VPN_SOURCES 2>/dev/null || true
}

# Empty VPN_SOURCES down to its trailing DROP without ever leaving it empty: an empty chain
# returns to FORWARD, and the jumps into it may already be in place from a previous run.
reset_vpn_sources_chain() {
    iptables -t mangle -N VPN_SOURCES 2>/dev/null
    iptables -t mangle -C VPN_SOURCES -j DROP 2>/dev/null || iptables -t mangle -A VPN_SOURCES -j DROP
    while [ "$(iptables -t mangle -S VPN_SOURCES | grep -c '^-A')" -gt 1 ]; do
        iptables -t mangle -D VPN_SOURCES 1 || break
    done
}

# Setup NAT/masquerading for VPN traffic
setup_nat() {
    # Check if NAT has already been configured
    if [ "$NAT_CONFIGURED" = true ]; then
        echo "NAT already configured, skipping setup"
        return 0
    fi
    
    echo "Setting up NAT/masquerading for VPN traffic..."
    
    # Wait for VPN interface to be up
    local count=0
    local vpn_interface=""
    
    while [ $count -lt $VPN_INTERFACE_WAIT_TIMEOUT ]; do
        vpn_interface=$(get_active_vpn_interface)
        if [ $? -eq 0 ]; then
            echo "VPN interface $vpn_interface is up"
            break
        fi
        sleep 1
        count=$((count + 1))
    done
    
    if [ -z "$vpn_interface" ]; then
        echo "ERROR: VPN interface did not come up within ${VPN_INTERFACE_WAIT_TIMEOUT} seconds"
        return 1
    fi
    
    # Enable IP forwarding
    echo 1 > /proc/sys/net/ipv4/ip_forward
    echo "IP forwarding enabled"
    
    # Check if masquerading rule already exists for this interface
    if iptables -t nat -C POSTROUTING -o "$vpn_interface" -j MASQUERADE 2>/dev/null; then
        echo "Masquerading rule for $vpn_interface already exists"
    else
        # Add masquerading rule for the active VPN interface
        # This allows return traffic to work properly
        iptables -t nat -A POSTROUTING -o "$vpn_interface" -j MASQUERADE
        echo "Added masquerading rule for $vpn_interface"
    fi

    # Clamp the TCP MSS of connections forwarded into the tunnel to the tunnel's MTU.
    # Clients on the LAN advertise an MSS for a 1500-byte link, so servers behind the VPN
    # send full-size segments that do not fit the ppp interface (~1350 bytes). The ICMP
    # that should shrink them never reaches those servers, so the segments are dropped
    # until the server's TCP gives up and retries smaller: every TLS handshake stalls for
    # ~10 seconds, and clients with shorter timeouts (MCP, Go's 10 s TLS limit) fail.
    # clamp-mss-to-pmtu rewrites the MSS in the SYN from the outgoing interface's MTU.
    if iptables -t mangle -C FORWARD -o "$vpn_interface" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; then
        echo "MSS clamping for $vpn_interface already exists"
    else
        iptables -t mangle -A FORWARD -o "$vpn_interface" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
        echo "Added MSS clamping for $vpn_interface (MTU $(cat /sys/class/net/"$vpn_interface"/mtu 2>/dev/null))"
    fi

    # Only VPN_ALLOWED_SOURCES may send traffic into the tunnel. In mangle, so no ACCEPT in the
    # filter table (k3s adds its own) can let other sources through, and on ppp+ so it holds
    # whichever ppp interface comes up.
    if [ -n "${VPN_ALLOWED_SOURCES:-}" ]; then
        # Leaves only the trailing DROP, so the chain is never empty and never falls through to RETURN.
        reset_vpn_sources_chain
        for src in $VPN_ALLOWED_SOURCES; do
            iptables -t mangle -I VPN_SOURCES 1 -s "$src" -j RETURN
        done
        # A source outside the list reaches only the destination its flow names.
        for flow in ${VPN_ALLOWED_FLOWS:-}; do
            flow_src=${flow%%>*}
            flow_dst=${flow#*>}
            if [ "$flow_src" = "$flow" ] || [ -z "$flow_src" ] || [ -z "$flow_dst" ] \
                || [ "${flow_dst#*>}" != "$flow_dst" ]; then
                echo "WARNING: skipping VPN_ALLOWED_FLOWS entry '$flow', expected source>destination"
                continue
            fi
            iptables -t mangle -I VPN_SOURCES 1 -s "$flow_src" -d "$flow_dst" -j RETURN \
                || echo "WARNING: could not add VPN_ALLOWED_FLOWS entry '$flow'"
        done
        # ppp+ covers whichever ppp interface comes up; the tun0 fallback is matched by name, so
        # another tun-based VPN on the node is left alone.
        iptables -t mangle -C FORWARD -o ppp+ -j VPN_SOURCES 2>/dev/null \
            || iptables -t mangle -I FORWARD -o ppp+ -j VPN_SOURCES
        case "$vpn_interface" in
            tun*)
                iptables -t mangle -C FORWARD -o "$vpn_interface" -j VPN_SOURCES 2>/dev/null \
                    || iptables -t mangle -I FORWARD -o "$vpn_interface" -j VPN_SOURCES
                prune_vpn_sources_jumps ppp+ "$vpn_interface"
                ;;
            *)
                prune_vpn_sources_jumps ppp+
                ;;
        esac
        echo "Tunnel limited to: $VPN_ALLOWED_SOURCES${VPN_ALLOWED_FLOWS:+, flows: $VPN_ALLOWED_FLOWS}"
    elif [ -n "${VPN_ALLOWED_FLOWS:-}" ]; then
        remove_vpn_sources_chain
        echo "WARNING: VPN_ALLOWED_FLOWS needs VPN_ALLOWED_SOURCES, ignoring it (tunnel is unrestricted)"
    else
        remove_vpn_sources_chain
    fi

    if [ -n "${VPN_LAN_BRIDGE:-}" ]; then
        if [ -n "${VPN_ALLOWED_SOURCES:-}" ]; then
            setup_bridge_hairpin "$vpn_interface"
        else
            echo "WARNING: VPN_LAN_BRIDGE needs VPN_ALLOWED_SOURCES, skipping the bridged hairpin rules"
        fi
    fi

    # Mark NAT as configured
    NAT_CONFIGURED=true
    
    # Show current NAT rules (suppress warning about legacy tables)
    echo "Current NAT rules:"
    iptables -t nat -L POSTROUTING -n -v 2>/dev/null
}

# Connect to VPN
connect_vpn() {
    echo "Starting OpenFortiVPN..."
    
    # Setup NAT in background to run once VPN is established
    setup_nat &
    
    cat "$COOKIE_FILE" | openfortivpn --cookie-on-stdin -c "$CONFIG_FILE"
    return $?
}

# Main loop with exponential backoff
create_config

while true; do
    wait_for_cookie

    echo "Attempting VPN connection (attempt $((RETRY_COUNT + 1)))..."
    STARTED_AT=$(date +%s)
    connect_vpn
    EXIT_CODE=$?
    UPTIME=$(( $(date +%s) - STARTED_AT ))

    # The gateway ends every session at its lifetime limit with a hangup (exit 1), so skip the backoff
    if [ $UPTIME -ge $STABLE_SESSION_SECONDS ]; then
        echo "VPN session ended after ${UPTIME}s (exit code: $EXIT_CODE), reconnecting with fresh authentication..."
        CURRENT_BACKOFF=$MIN_BACKOFF
        RETRY_COUNT=0
        rm -f "$COOKIE_FILE"
        continue
    fi

    if [ $EXIT_CODE -eq 0 ]; then
        echo "VPN disconnected cleanly"
        CURRENT_BACKOFF=$MIN_BACKOFF  # Reset backoff on clean disconnect
    else
        echo "VPN connection failed with exit code: $EXIT_CODE"
        RETRY_COUNT=$((RETRY_COUNT + 1))

        if [ $MAX_RETRIES -gt 0 ] && [ $RETRY_COUNT -ge $MAX_RETRIES ]; then
            echo "Max retries ($MAX_RETRIES) reached. Exiting."
            exit 1
        fi
    fi

    echo "Waiting ${CURRENT_BACKOFF} seconds before reconnecting..."
    sleep $CURRENT_BACKOFF

    # Increase backoff for next failure (exponential backoff)
    CURRENT_BACKOFF=$((CURRENT_BACKOFF * BACKOFF_MULTIPLIER))
    if [ $CURRENT_BACKOFF -gt $MAX_BACKOFF ]; then
        CURRENT_BACKOFF=$MAX_BACKOFF
    fi

    # Delete old cookie to trigger refresh from cookie container
    echo "Removing old cookie to request fresh authentication..."
    rm -f "$COOKIE_FILE"
done
