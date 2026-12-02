#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: only sshd and WireGuard listen on a non-loopback address.
# The DHCP client's UDP 68 is tolerated: some providers configure the
# network that way, and the firewall drops unsolicited traffic to it anyway.
run_check() {
	local netid local_addr addr port
	need ss
	while read -r netid _ _ _ local_addr _; do
		[ -n "${netid:-}" ] || continue
		port="${local_addr##*:}"
		addr="${local_addr%:*}"
		case "$addr" in
		127.* | "[::1]" | *%lo) continue ;;
		esac
		case "$netid:$port" in
		tcp:22) continue ;;
		udp:"$HOSTIT_WG_PORT") continue ;;
		udp:68) continue ;;
		esac
		problem "$netid $local_addr"
	done < <(ss -H -tuln 2>/dev/null)
	if [ -n "$PROBLEMS" ]; then
		fail "unexpected listeners: $PROBLEMS"
	fi
	pass "only SSH (tcp 22) and WireGuard (udp $HOSTIT_WG_PORT) listen beyond loopback"
}
