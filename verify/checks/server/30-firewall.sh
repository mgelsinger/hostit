#!/usr/bin/env bash
# shellcheck shell=bash
# Gate: the hostit firewall table is loaded, drops by default, opens only
# WireGuard and SSH on the tunnel, and will come back after a reboot.
run_check() {
	local rules extra
	need nft
	rules="$(nft list table inet hostit 2>/dev/null)" || fail "the firewall table is not loaded; run lockdown"
	grep -E 'hook input priority [a-z0-9 +-]+; policy drop;' <<<"$rules" >/dev/null || problem "input policy is not drop"
	grep -F "udp dport $HOSTIT_WG_PORT accept" <<<"$rules" >/dev/null || problem "WireGuard port rule missing"
	grep -F 'iifname "wg0" tcp dport 22 accept' <<<"$rules" >/dev/null || problem "SSH-on-tunnel rule missing"
	grep -E 'iifname "wg0" counter packets [0-9]+ bytes [0-9]+ drop' <<<"$rules" >/dev/null || problem "fence rule (into containers) missing"
	grep -E 'oifname "wg0" counter packets [0-9]+ bytes [0-9]+ drop' <<<"$rules" >/dev/null || problem "fence rule (out of containers) missing"
	grep -E 'ct status dnat counter packets [0-9]+ bytes [0-9]+ drop' <<<"$rules" >/dev/null || problem "published-port block missing"
	extra="$(grep -E '(tcp|udp) dport .* accept' <<<"$rules" |
		grep -vF "udp dport $HOSTIT_WG_PORT accept" |
		grep -vF 'iifname "wg0" tcp dport 22 accept' | tr -s '\t ' ' ' | tr '\n' ';' || true)"
	[ -z "$extra" ] || problem "unexpected open port rule(s):$extra"
	systemctl is-enabled -q hostit-firewall.service 2>/dev/null || problem "hostit-firewall.service is not enabled at boot"
	if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep '^Status: active' >/dev/null; then
		problem "ufw is active as well"
	fi
	finish "default drop; open: WireGuard udp $HOSTIT_WG_PORT, SSH on wg0; fence and published-port block in place; enabled at boot"
}
