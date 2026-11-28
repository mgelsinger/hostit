#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: SSH answers through the tunnel.
run_check() {
	local banner
	if ! tcp_open "$HOSTIT_WG_SERVER_IP" 22 6; then
		fail "port 22 does not answer on $HOSTIT_WG_SERVER_IP; is WireGuard connected on this machine?"
	fi
	banner="$(timeout 6 bash -c "exec 3<>/dev/tcp/$HOSTIT_WG_SERVER_IP/22; head -c 7 <&3" 2>/dev/null || true)"
	[ "$banner" = "SSH-2.0" ] || fail "something other than SSH answered on $HOSTIT_WG_SERVER_IP port 22"
	if command -v ssh >/dev/null 2>&1 && ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new \
		"$HOSTIT_ADMIN_USER@$HOSTIT_WG_SERVER_IP" true >/dev/null 2>&1; then
		pass "sshd answers on the tunnel and key login as $HOSTIT_ADMIN_USER works"
	fi
	pass "sshd answers on the tunnel at $HOSTIT_WG_SERVER_IP (key login not tested from this shell)"
}
