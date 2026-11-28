#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: a full TCP scan of the server's public address finds nothing open.
run_check() {
	local out open
	need nmap "apt install nmap"
	if [ "$QUICK" -eq 1 ]; then
		note "scanning the 1000 most common TCP ports on $HOSTIT_VPS_PUBLIC_IP"
		out="$(nmap -Pn -n -sT --top-ports 1000 --open -T4 --max-retries 1 -oG - "$HOSTIT_VPS_PUBLIC_IP" 2>/dev/null)"
	else
		note "scanning all 65535 TCP ports on $HOSTIT_VPS_PUBLIC_IP (several minutes)"
		out="$(nmap -Pn -n -sT -p- --open -T4 --max-retries 1 --host-timeout 45m -oG - "$HOSTIT_VPS_PUBLIC_IP" 2>/dev/null)"
	fi
	if ! grep '^# Nmap done' <<<"$out" >/dev/null; then
		fail "the scan did not finish; run it again"
	fi
	open="$(grep -oE '[0-9]+/open/tcp' <<<"$out" | cut -d/ -f1 | sort -n | tr '\n' ' ' || true)"
	if [ -n "${open// /}" ]; then
		fail "open TCP ports on $HOSTIT_VPS_PUBLIC_IP: $open"
	fi
	if [ "$QUICK" -eq 1 ]; then
		skip "nothing open in the 1000 most common ports; run without --quick for the real gate"
	fi
	pass "no open TCP ports on $HOSTIT_VPS_PUBLIC_IP (all 65535 scanned)"
}
